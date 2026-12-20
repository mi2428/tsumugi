// The analyzer's timeline starts at the first fed buffer; bufferStartTime
// pins each buffer so result ranges map back to session time with one
// offset. Chunks arrive as Float32 and are converted to the analyzer's
// required format (see AppleSpeechBackend.preferredFormat).

import AVFoundation
import CoreMedia
import Foundation
import Speech
import Synchronization
import TsumugiCore

final class AppleSpeechStream: SpeechRecognitionStream, @unchecked Sendable {
    private let source: AudioSourceKind
    private let streamID: UUID
    private let locale: Locale
    private let targetFormat: AudioFormat
    private let avTargetFormat: AVAudioFormat
    private let transcriber: SpeechTranscriber
    private let analyzer: SpeechAnalyzer
    private let inputContinuation: AsyncStream<AnalyzerInput>.Continuation
    private let resultContinuation: AsyncThrowingStream<ASRResult, Error>.Continuation
    let results: AsyncThrowingStream<ASRResult, Error>
    private let lock = Mutex(State())
    private var pumpTask: Task<Void, Never>?

    private struct State {
        var streamStartNs: Int64?
        /// End of the previous analyzer buffer on the synthesized timeline.
        var nextStartNs: Int64 = 0
        var finished = false
        var prepared = false
    }

    init(
        locale: Locale, source: AudioSourceKind, streamID: UUID, target: AudioFormat
    ) throws {
        guard
            let avFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: target.sampleRate,
                channels: AVAudioChannelCount(target.channelCount), interleaved: true)
        else {
            throw TsumugiError(
                code: .invalidConfiguration,
                message: "cannot build analyzer format for \(target)")
        }
        self.locale = locale
        self.source = source
        self.streamID = streamID
        self.targetFormat = target
        self.avTargetFormat = avFormat
        self.transcriber = AppleSpeechBackend.makeTranscriber(locale: locale)

        var continuationRef: AsyncStream<AnalyzerInput>.Continuation!
        let input = AsyncStream<AnalyzerInput> { continuationRef = $0 }
        self.inputContinuation = continuationRef
        // The system's default simultaneous-analysis budget is conservative
        // and can leave a second source (e.g. MIC while SYSTEM is speaking)
        // without resources. Two local transcribers with the same locale share
        // model assets, so ask macOS 27+ to ignore that budget.
        let options: SpeechAnalyzer.Options?
        if #available(macOS 27.0, *) {
            options = SpeechAnalyzer.Options(
                priority: .userInitiated, modelRetention: .whileInUse,
                ignoresResourceLimits: true)
        } else {
            options = nil
        }
        self.analyzer = SpeechAnalyzer(
            inputSequence: input, modules: [transcriber], options: options)

        var resultRef: AsyncThrowingStream<ASRResult, Error>.Continuation!
        self.results = AsyncThrowingStream { resultRef = $0 }
        self.resultContinuation = resultRef
    }

    /// Starts prepare-to-analyze and the result pump. Must be called once,
    /// after init, by the factory.
    func start() {
        startPublic()
    }

    /// Diagnostic entry point (same contract as start()).
    public func startPublic() {
        pumpTask = Task { await pumpResults() }
    }

    deinit {
        pumpTask?.cancel()
    }

    private func pumpResults() async {
        do {
            try await analyzer.prepareToAnalyze(in: avTargetFormat)
            lock.withLock { $0.prepared = true }
            for try await result in transcriber.results {
                let streamStartNs = lock.withLock { $0.streamStartNs }
                if let update = Self.translate(
                    result, source: source, streamID: streamID, streamStartNs: streamStartNs)
                {
                    resultContinuation.yield(update)
                }
            }
            resultContinuation.finish()
        } catch is CancellationError {
            resultContinuation.finish()
        } catch {
            resultContinuation.finish(throwing: error)
        }
    }

    func feed(_ chunk: AudioChunk) async throws {
        // Buffers fed before prepareToAnalyze completes are discarded by the
        // analyzer; wait (bounded) so file input at any pace keeps its head.
        let waitDeadline = DispatchTime.now().uptimeNanoseconds &+ 10_000_000_000
        while !lock.withLock({ $0.prepared }) {
            if Task.isCancelled { throw CancellationError() }
            if DispatchTime.now().uptimeNanoseconds > waitDeadline {
                throw TsumugiError(
                    code: .recognitionFailed,
                    message: "analyzer preparation did not complete in time")
            }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        guard let buffer = Self.makeBuffer(chunk: chunk, format: avTargetFormat, frameCount: chunk.frameCount) else {
            throw TsumugiError(
                code: .internalError, message: "chunk conversion failed for \(chunk.format)")
        }
        // Rate conversion (96 kHz input -> 16 kHz analyzer) can round the
        // output length up, so the next input chunk's capture timestamp can be
        // earlier than the previous output buffer's end. SpeechAnalyzer treats
        // that as "timestamp overlaps or precedes prior audio" and fails the
        // stream. Synthesize a contiguous, monotonic timeline from the first
        // captured timestamp and the actual output buffer durations.
        let durationNs = Int64(
            (Double(chunk.frameCount) / chunk.format.sampleRate * 1_000_000_000.0).rounded())
        let startNs = lock.withLock { state -> Int64 in
            if state.streamStartNs == nil {
                state.streamStartNs = chunk.sessionTimeNs
            }
            let streamStart = state.streamStartNs ?? chunk.sessionTimeNs
            let capturedRelative = max(0, chunk.sessionTimeNs - streamStart)
            let start = max(capturedRelative, state.nextStartNs)
            state.nextStartNs = start + durationNs
            return start
        }
        let startTime = CMTime(value: CMTimeValue(startNs), timescale: 1_000_000_000)
        inputContinuation.yield(AnalyzerInput(buffer: buffer, bufferStartTime: startTime))
    }

    func finish() async {
        let alreadyFinished = lock.withLock { state -> Bool in
            if state.finished {
                return true
            }
            state.finished = true
            return false
        }
        guard !alreadyFinished else { return }
        inputContinuation.finish()
        do {
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            resultContinuation.finish(throwing: error)
            return
        }
    }

    /// Float32 interleaved chunk -> Int16 AVAudioPCMBuffer.
    static func makeBuffer(
        chunk: AudioChunk, format: AVAudioFormat, frameCount: Int
    ) -> AVAudioPCMBuffer? {
        guard
            let buffer = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        guard let int16Data = buffer.int16ChannelData else { return nil }
        let channels = Int(format.channelCount)
        for frame in 0..<frameCount {
            for channel in 0..<channels {
                let sample = chunk.samples[frame * channels + channel]
                let clamped = max(-1.0, min(1.0, sample))
                int16Data[channel][frame] = Int16(clamped * 32767.0)
            }
        }
        return buffer
    }

    static func translate(
        _ result: SpeechTranscriber.Result, source: AudioSourceKind, streamID: UUID,
        streamStartNs: Int64?
    ) -> ASRResult? {
        guard let streamStartNs = streamStartNs else { return nil }
        let offset = streamStartNs
        let startNs = offset + nsFromCM(result.range.start)
        let endNs = offset + nsFromCM(result.range.end)
        var tokens: [TimedToken] = []
        var audioStartNs: Int64?
        var audioEndNs: Int64?
        for run in result.text.runs {
            let word = String(result.text[run.range].characters)
            let confidence = run.transcriptionConfidence
            if let range = run.audioTimeRange {
                let tokenStart = offset + nsFromCM(range.start)
                let tokenEnd = offset + nsFromCM(range.end)
                audioStartNs = min(audioStartNs ?? tokenStart, tokenStart)
                audioEndNs = max(audioEndNs ?? tokenEnd, tokenEnd)
                tokens.append(
                    TimedToken(
                        text: word, time: TimeSpan(startNs: tokenStart, endNs: tokenEnd),
                        confidence: confidence))
            } else if let confidence = confidence {
                tokens.append(
                    TimedToken(
                        text: word, time: TimeSpan(startNs: startNs, endNs: endNs),
                        confidence: confidence))
            }
        }
        // Volatile ranges start at the last committed point and can cover preceding silence.
        // Per-word audio ranges mark the actual speech, so use their span when it is non-empty.
        var range = TimeSpan(startNs: startNs, endNs: endNs)
        if let audioStartNs, let audioEndNs, audioEndNs > audioStartNs {
            range = TimeSpan(startNs: audioStartNs, endNs: audioEndNs)
        }
        return ASRResult(
            source: source, streamID: streamID, epoch: 0,
            range: range,
            text: String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines),
            isFinal: result.isFinal,
            tokens: tokens.isEmpty ? nil : tokens)
    }

    static func nsFromCM(_ time: CMTime) -> Int64 {
        guard time.isNumeric, time.isValid else { return 0 }
        return Int64((time.seconds * 1_000_000_000).rounded())
    }
}
