// Public fake adapters (SPEC 4.1: "偽実装を注入できること"). Consumers and
// tests use them to exercise the public API without hardware, permissions,
// or models.

import Foundation
import Synchronization
import TsumugiCore

public final class FakeClock: SessionClock, Sendable {
    private let now = Mutex<Int64>(0)

    public init() {}

    public func monotonicNs() -> Int64 { now.withLock { $0 } }
    public func advance(by ns: Int64) { now.withLock { $0 += ns } }
}

/// Emits audio from in-memory bursts; drives FakeSpeechBackend results.
public final class FakeAudioCapture: AudioCapture, Sendable {
    public struct Burst: Sendable {
        public var source: AudioSourceKind
        public var sampleRate: Double
        public var channelCount: Int
        public var samples: [Float]

        public init(source: AudioSourceKind, sampleRate: Double, channelCount: Int, samples: [Float]) {
            self.source = source
            self.sampleRate = sampleRate
            self.channelCount = channelCount
            self.samples = samples
        }
    }

    private let bursts: [Burst]
    private let running = Mutex(false)

    public init(bursts: [Burst]) {
        self.bursts = bursts
    }

    public func listSources() async throws -> [AudioSourceInfo] {
        bursts.map { burst in
            AudioSourceInfo(
                id: "fake-\(burst.source.rawValue)", kind: .outputProcess,
                pid: 4242, name: "FakeSource")
        }
    }

    public func resolveFormat(for selection: CaptureSelection) async throws -> AudioFormat {
        AudioFormat(sampleRate: 48_000, channelCount: 2)
    }

    public func start(
        _ selection: CaptureSelection, source: AudioSourceKind, timeOriginNs: Int64,
        writer: any AudioChunkWriter, reporter: any AudioEventReporting
    ) async throws {
        running.withLock { $0 = true }
        let framesPerWrite = 960
        var sequence: Int64 = 0
        for burst in bursts {
            let totalFrames = burst.samples.count / max(1, burst.channelCount)
            var offset = 0
            while offset < totalFrames {
                let frames = min(framesPerWrite, totalFrames - offset)
                let start = offset * burst.channelCount
                let count = frames * burst.channelCount
                let chunk = Array(burst.samples[start..<(start + count)])
                let written = chunk.withUnsafeBufferPointer { buffer in
                    writer.write(
                        streamID: UUID(), epoch: 0, sequence: sequence, hostTimeNs: timeOriginNs,
                        sampleRate: burst.sampleRate, channelCount: burst.channelCount,
                        frames: buffer)
                }
                if !written {
                    await reporter.reportGap(
                        AudioGapPayload(
                            source: burst.source, streamID: UUID(), epoch: 0,
                            range: TimeSpan(startNs: 0, endNs: 0), reason: "fake overflow",
                            droppedFrames: frames))
                }
                sequence += 1
                offset += frames
            }
        }
    }

    public func stop() async {
        running.withLock { $0 = false }
    }
}

public final class FakeSpeechBackend: SpeechRecognitionBackend, Sendable {
    /// Results replayed in order: each entry fires after the n-th fed chunk.
    private let scriptedResults: [ASRResult]
    private let supportReport: SpeechSupportReport
    private let feedCounter = Mutex(0)

    public init(scriptedResults: [ASRResult], supportReport: SpeechSupportReport) {
        self.scriptedResults = scriptedResults
        self.supportReport = supportReport
    }

    public func support() async -> SpeechSupportReport { supportReport }

    public func installAssets(locale: Locale) async throws {}

    public func assetInstallProgress(locale: Locale) -> AsyncStream<AssetInstallProgress> {
        AsyncStream { $0.finish() }
    }

    public func preferredFormat(locale: Locale) async throws -> AudioFormat {
        AudioFormat(sampleRate: 48_000, channelCount: 1)
    }

    public func makeStream(
        locale: Locale, source: AudioSourceKind, streamID: UUID
    ) async throws -> any SpeechRecognitionStream {
        FakeSpeechStream(backend: self)
    }

    fileprivate func onChunkFed(_ chunk: AudioChunk) -> [ASRResult] {
        let counter = feedCounter.withLock { c -> Int in
            c += 1
            return c
        }
        return scriptedResults.filter { result in
            let triggerChunk = Int(result.range.startNs / 20_000_000) + 1
            return triggerChunk == counter
        }
    }
}

public final class FakeSpeechStream: SpeechRecognitionStream, Sendable {
    private let backend: FakeSpeechBackend
    private let continuation: AsyncThrowingStream<ASRResult, Error>.Continuation
    public let results: AsyncThrowingStream<ASRResult, Error>

    init(backend: FakeSpeechBackend) {
        self.backend = backend
        var continuationRef: AsyncThrowingStream<ASRResult, Error>.Continuation!
        self.results = AsyncThrowingStream { continuationRef = $0 }
        self.continuation = continuationRef
    }

    public func feed(_ chunk: AudioChunk) async throws {
        for result in backend.onChunkFed(chunk) {
            continuation.yield(result)
        }
    }

    public func finish() async {
        continuation.finish()
    }
}

public final class FakeDiarizationBackend: SpeakerDiarizationBackend, Sendable {
    public enum Behavior: Sendable {
        case normal
        case failsToStart
        /// Updates: (intervals, watermark) emitted per fed chunk.
        case updatesPerChunk([(intervals: [SpeakerInterval], watermarkNs: Int64)])
    }

    public let behavior: Behavior
    public let installedStatus: DiarizationAssetStatus

    public init(behavior: Behavior = .normal, installedStatus: DiarizationAssetStatus) {
        self.behavior = behavior
        self.installedStatus = installedStatus
    }

    public func status() async -> DiarizationAssetStatus { installedStatus }
    public func installAssets() async throws {}
    public func assetInstallProgress() -> AsyncStream<AssetInstallProgress> {
        AsyncStream { $0.finish() }
    }

    public func makeStream(streamID: UUID) async throws -> any DiarizationStream {
        switch behavior {
        case .failsToStart:
            throw TsumugiError(code: .diarizationUnavailable, message: "fake failure")
        case .normal, .updatesPerChunk:
            return FakeDiarizationStream(behavior: behavior)
        }
    }
}

public final class FakeDiarizationStream: DiarizationStream, Sendable {
    private let behavior: FakeDiarizationBackend.Behavior
    private let continuation: AsyncThrowingStream<DiarizationUpdate, Error>.Continuation
    public let updates: AsyncThrowingStream<DiarizationUpdate, Error>
    private let counter = Mutex(0)

    init(behavior: FakeDiarizationBackend.Behavior) {
        self.behavior = behavior
        var continuationRef: AsyncThrowingStream<DiarizationUpdate, Error>.Continuation!
        self.updates = AsyncThrowingStream { continuationRef = $0 }
        self.continuation = continuationRef
    }

    public func feed(_ chunk: AudioChunk) async throws {
        guard case .updatesPerChunk(let updates) = behavior else { return }
        let index = counter.withLock { c -> Int in
            c += 1
            return c
        }
        guard index <= updates.count else { return }
        let entry = updates[index - 1]
        continuation.yield(
            DiarizationUpdate(
                streamID: chunk.streamID, epoch: chunk.epoch, intervals: entry.intervals,
                watermarkNs: entry.watermarkNs))
    }

    public func finish() async {
        continuation.finish()
    }
}

public final class MemoryJournal: TranscriptJournal, Sendable {
    private struct State {
        var events: [SessionEvent] = []
        var flushCount = 0
    }
    private let state = Mutex(State())

    public init() {}

    public var recordedEvents: [SessionEvent] { state.withLock { $0.events } }
    public var flushCount: Int { state.withLock { $0.flushCount } }

    public func append(_ event: SessionEvent) async throws {
        state.withLock { $0.events.append(event) }
    }

    public func flush() async throws {
        state.withLock { $0.flushCount += 1 }
    }

    public func close() async throws {}
}
