// File input (SPEC 5.3): realtime-paced or as-fast-as-possible reading of
// WAV/CAF via AVAudioFile. Development and reproduction path; never a
// recording feature. Timestamps derive from sample positions so pacing
// jitter never shifts the timeline.

import AVFoundation
import Foundation
import Synchronization
import TsumugiCore

public final class FileAudioCapture: AudioCapture, Sendable {
    public enum Pace: String, Sendable, CaseIterable {
        case realtime
        case asFastAsPossible
    }

    private enum RunPhase {
        case idle
        case running
        case stopped
    }

    private let pace: Pace
    private let phase = Mutex<RunPhase>(.idle)
    private let readTask = Mutex<Task<Void, Never>?>(nil)

    public init(pace: Pace = .realtime) {
        self.pace = pace
    }

    public func listSources() async throws -> [AudioSourceInfo] { [] }

    public func resolveFormat(for selection: CaptureSelection) async throws -> AudioFormat {
        let file = try openFile(selection)
        return AudioFormat(
            sampleRate: file.processingFormat.sampleRate,
            channelCount: Int(file.processingFormat.channelCount))
    }

    public func start(
        _ selection: CaptureSelection, source: AudioSourceKind, timeOriginNs: Int64,
        writer: any AudioChunkWriter, reporter: any AudioEventReporting
    ) async throws {
        let file = try openFile(selection)
        let acquired = phase.withLock { phase -> Bool in
            guard phase == .idle else { return false }
            phase = .running
            return true
        }
        if !acquired {
            throw TsumugiError(
                code: .invalidConfiguration, message: "file capture already started")
        }
        let task = Task {
            await self.readFile(
                file, source: source, timeOriginNs: timeOriginNs, writer: writer,
                reporter: reporter)
        }
        readTask.withLock { $0 = task }
    }

    public func stop() async {
        let wasRunning = phase.withLock { p -> Bool in
            if p == .running {
                p = .stopped
                return true
            }
            return false
        }
        guard wasRunning else { return }
        readTask.withLock { $0?.cancel() }
    }

    private func openFile(_ selection: CaptureSelection) throws -> AVAudioFile {
        guard case .file(let url) = selection else {
            throw TsumugiError(
                code: .invalidConfiguration,
                message: "FileAudioCapture requires a .file selection")
        }
        do {
            return try AVAudioFile(forReading: url)
        } catch {
            throw TsumugiError(
                code: .invalidConfiguration, message: "cannot open \(url.path)",
                underlying: String(describing: error))
        }
    }

    private func readFile(
        _ file: AVAudioFile, source: AudioSourceKind, timeOriginNs: Int64,
        writer: any AudioChunkWriter, reporter: any AudioEventReporting
    ) async {
        let format = file.processingFormat
        let sampleRate = format.sampleRate
        let channels = Int(format.channelCount)
        let framesPerChunk = max(240, Int((sampleRate * 0.05).rounded())) // ~50 ms
        guard
            let buffer = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: AVAudioFrameCount(framesPerChunk))
        else {
            await reporter.reportWarning(
                WarningPayload(
                    code: TsumugiWarningCode.sourceLost,
                    message: "file buffer allocation failed", source: source,
                    recoverable: false))
            return
        }
        let startHostNs = DispatchTime.now().uptimeNanoseconds
        let totalFrames = file.length
        var sequence: Int64 = 0
        var samplePosition: Int64 = 0
        let chunkBytes = framesPerChunk * channels * MemoryLayout<Float>.size

        // Read exactly the file's length: AVAudioFile.read throws a spurious
        // error at EOF, which must not surface as an audio gap.
        while !Task.isCancelled, samplePosition < totalFrames {
            do {
                try file.read(into: buffer)
            } catch {
                await reporter.reportGap(
                    AudioGapPayload(
                        source: source, streamID: UUID.zero, epoch: 0,
                        range: SampleTimeline.span(
                            forSampleRange: samplePosition..<samplePosition,
                            sampleRate: sampleRate),
                        reason: "file read failed: \(error)", droppedFrames: 0))
                break
            }
            let frames = Int(buffer.frameLength)
            if frames == 0 { break }
            guard let channelData = buffer.floatChannelData else { break }
            var interleaved = [Float](repeating: 0, count: frames * channels)
            for channel in 0..<channels {
                let data = channelData[channel]
                for frame in 0..<frames {
                    interleaved[frame * channels + channel] = data[frame]
                }
            }
            let hostTimeNs = timeOriginNs + SampleTimeline.ns(
                forSample: samplePosition, sampleRate: sampleRate)
            if pace == .asFastAsPossible {
                // File input is not a realtime source: wait for ring space so
                // as-fast-as-possible means "as fast as the pipeline can
                // consume", never silent drops.
                let deadline = DispatchTime.now().uptimeNanoseconds &+ 10_000_000_000
                while writer.freeBytes < chunkBytes {
                    if Task.isCancelled { return }
                    if DispatchTime.now().uptimeNanoseconds > deadline { break }
                    try? await Task.sleep(nanoseconds: 2_000_000)
                }
            }
            _ = writer.write(
                streamID: UUID.zero, epoch: 0, sequence: sequence, hostTimeNs: hostTimeNs,
                sampleRate: sampleRate, channelCount: channels,
                frames: UnsafeBufferPointer(start: interleaved, count: interleaved.count))
            sequence += 1
            samplePosition += Int64(frames)

            if pace == .realtime {
                let targetNs = SampleTimeline.ns(
                    forSample: samplePosition, sampleRate: sampleRate)
                let elapsed = DispatchTime.now().uptimeNanoseconds - startHostNs
                let lag = Int64(targetNs) - Int64(elapsed)
                if lag > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(lag))
                }
            }
        }

        // A consumer stop cancels the reader; do not report a synthetic EOF
        // after the session is already tearing down.
        guard !Task.isCancelled else { return }
        await reporter.reportSourceChanged(
            SourceChangedPayload(
                source: source, streamID: UUID.zero, action: .detached, newEpoch: nil,
                format: nil, detail: "file EOF"))
        await reporter.reportLevel(-120)
    }
}

extension UUID {
    static let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
}
