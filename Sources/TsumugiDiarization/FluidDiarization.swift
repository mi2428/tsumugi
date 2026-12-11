// FluidAudio LS-EEND streaming diarization adapter (SPEC 8). One diarizer
// instance per stream keeps the recurrent model state across chunks; the
// model is loaded explicitly via installAssets and reused. Speaker indices
// are surfaced raw - the session's label registry owns session-local names.
// Final segments come from process() updates; the tail segment is flushed
// from the timeline at finish (FluidAudio only promotes it there).

import AVFoundation
import CoreML
import FluidAudio
import Foundation
import Synchronization
import TsumugiCore

public final class FluidDiarizationBackend: SpeakerDiarizationBackend, Sendable {
    public struct Configuration: Sendable {
        public var variant: LSEENDVariant
        public var stepSize: LSEENDStepSize
        public var computeUnits: MLComputeUnits
        public var minDurationOnSeconds: Float
        public var minDurationOffSeconds: Float
        public var frameDurationSeconds: Double
        /// Diarization falling behind live audio by more than this,
        /// sustained, stops the fan-out with diarizationOverloaded (SPEC 13).
        public var overloadNs: Int64
        public var overloadStreakLimit: Int

        public init(
            variant: LSEENDVariant = .dihard3, stepSize: LSEENDStepSize = .step100ms,
            computeUnits: MLComputeUnits = .cpuOnly, minDurationOnSeconds: Float = 0.1,
            minDurationOffSeconds: Float = 0.25, frameDurationSeconds: Double = 0.1,
            overloadNs: Int64 = 5_000_000_000, overloadStreakLimit: Int = 3
        ) {
            self.variant = variant
            self.stepSize = stepSize
            self.computeUnits = computeUnits
            self.minDurationOnSeconds = minDurationOnSeconds
            self.minDurationOffSeconds = minDurationOffSeconds
            self.frameDurationSeconds = frameDurationSeconds
            self.overloadNs = overloadNs
            self.overloadStreakLimit = overloadStreakLimit
        }
    }

    private let configuration: Configuration
    private let modelBox = ModelBox()

    /// LSEENDModel is not Sendable; the box confines access behind a lock.
    private final class ModelBox: @unchecked Sendable {
        private let lock = NSLock()
        private var model: LSEENDModel?

        func get() -> LSEENDModel? { lock.withLock { model } }
        func set(_ newModel: LSEENDModel) { lock.withLock { model = newModel } }
    }

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    static func modelURL(for configuration: Configuration) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let variant = configuration.variant
        let repo = variant.repo
        let repoPath = base.appendingPathComponent("FluidAudio/Models")
            .appendingPathComponent(repo.folderName)
        let modelRelPath = variant.fileName(forStep: configuration.stepSize)
        let fullRelPath = repo.subPath.map { "\($0)/\(modelRelPath)" } ?? modelRelPath
        return repoPath.appendingPathComponent(fullRelPath)
    }

    public func status() async -> DiarizationAssetStatus {
        let url = Self.modelURL(for: configuration)
        let installed = FileManager.default.fileExists(atPath: url.path)
        return DiarizationAssetStatus(
            installed: installed,
            installRequired: !installed,
            detail: installed ? nil : "model bundle missing: \(url.path)")
    }

    /// Explicit install (SPEC 8.1): downloads the pinned variant when absent;
    /// warm loads cost milliseconds. The loaded model is reused by streams.
    public func installAssets() async throws {
        if let existing = modelBox.get() { return }
        let model = try await LSEENDModel.loadFromHuggingFace(
            variant: configuration.variant,
            stepSize: configuration.stepSize,
            cacheDirectory: nil,
            computeUnits: configuration.computeUnits
        )
        modelBox.set(model)
    }

    public func assetInstallProgress() -> AsyncStream<AssetInstallProgress> {
        AsyncStream { continuation in
            Task {
                continuation.yield(AssetInstallProgress(phase: .waiting, progress: nil, detail: nil))
                do {
                    try await self.installAssets()
                    continuation.yield(
                        AssetInstallProgress(phase: .completed, progress: 1, detail: nil))
                } catch {
                    continuation.yield(
                        AssetInstallProgress(
                            phase: .failed, progress: nil, detail: String(describing: error)))
                }
                continuation.finish()
            }
        }
    }

    public func makeStream(streamID: UUID) async throws -> any DiarizationStream {
        try await installAssets()
        guard let model = modelBox.get() else {
            throw TsumugiError(code: .diarizationUnavailable, message: "model load failed")
        }
        let timelineConfig = DiarizerTimelineConfig(
            onsetThreshold: 0.5,
            offsetThreshold: 0.5,
            onsetPadSeconds: 0,
            offsetPadSeconds: 0,
            minDurationOn: configuration.minDurationOnSeconds,
            minDurationOff: configuration.minDurationOffSeconds
        )
        let diarizer = try LSEENDDiarizer(model: model, timelineConfig: timelineConfig)
        return FluidDiarizationStream(diarizer: diarizer, streamID: streamID, configuration: configuration)
    }
}

/// Actor-confined diarizer state; feed() runs inference synchronously inside
/// the actor, so the worker never blocks the ASR path (feeds await).
actor FluidDiarizationStream: DiarizationStream {
    private let diarizer: LSEENDDiarizer
    private let streamID: UUID
    private let continuation: AsyncThrowingStream<DiarizationUpdate, Error>.Continuation
    public let updates: AsyncThrowingStream<DiarizationUpdate, Error>

    private var originNs: Int64?
    private var lastChunkEndNs: Int64?
    private var finished = false
    private let frameDurationSeconds: Double
    /// LS-EEND advances in fixed model steps (100 ms at 16 kHz); the stream
    /// accumulates incoming chunks to whole steps before addAudio+process,
    /// because sub-step chunks stall the model's recurrent predict loop.
    private let stepSamples: Int
    private var pending: [Float] = []
    private var stoppedOverloaded = false
    private var overloadStreak = 0

    private let configuration: FluidDiarizationBackend.Configuration

    init(
        diarizer: LSEENDDiarizer, streamID: UUID,
        configuration: FluidDiarizationBackend.Configuration
    ) {
        self.diarizer = diarizer
        self.streamID = streamID
        self.configuration = configuration
        self.frameDurationSeconds = configuration.frameDurationSeconds
        self.stepSamples = max(
            1, Int((16_000.0 * configuration.frameDurationSeconds).rounded()))
        var continuationRef: AsyncThrowingStream<DiarizationUpdate, Error>.Continuation!
        self.updates = AsyncThrowingStream { continuationRef = $0 }
        self.continuation = continuationRef
    }

    func feed(_ chunk: AudioChunk) async throws {
        if stoppedOverloaded {
            // Fail-open (SPEC 13): drop audio instead of blocking STT; the
            // session already degraded after the overload error.
            return
        }
        if originNs == nil {
            originNs = chunk.sessionTimeNs
        }
        let mono: [Float]
        if chunk.format.channelCount > 1 {
            mono = SampleConverter.foldToMono(chunk.samples, channels: chunk.format.channelCount)
        } else {
            mono = chunk.samples
        }
        lastChunkEndNs = chunk.sessionTimeNs + chunk.time.durationNs
        pending.append(contentsOf: mono)
        while pending.count >= stepSamples {
            let step = Array(pending.prefix(stepSamples))
            pending.removeFirst(stepSamples)
            try diarizer.addAudio(step, sourceSampleRate: 16_000)
            if let update = try diarizer.process() {
                emit(update: update)
            }
        }
        try checkOverload()
    }

    /// Backlog = audio frontier minus the model's processed position on the
    /// session timeline. Sustained overload stops the fan-out with a typed
    /// error; STT is untouched (the session degrades on this error).
    private func checkOverload() throws {
        guard let originNs = originNs, let lastChunkEndNs = lastChunkEndNs else { return }
        let processedNs = originNs
            + Int64(diarizer.timeline.numFinalizedFrames) * Int64(
                (Double(configuration.frameDurationSeconds) * 1_000_000_000).rounded())
        let backlogNs = lastChunkEndNs - processedNs
        if backlogNs > configuration.overloadNs {
            overloadStreak += 1
            if overloadStreak >= configuration.overloadStreakLimit {
                stoppedOverloaded = true
                pending = []
                throw TsumugiError(
                    code: .diarizationOverloaded,
                    message: "diarization backlog \(backlogNs / 1_000_000_000)s exceeded threshold; stopping diarization, STT continues",
                    source: .remote)
            }
        } else {
            overloadStreak = 0
        }
    }

    func finish() async {
        guard !finished else { return }
        finished = true
        // Flush the sub-step remainder so the tail speech reaches the model.
        if !pending.isEmpty {
            let remainder = pending
            pending = []
            try? diarizer.addAudio(remainder, sourceSampleRate: 16_000)
        }
        if let finalUpdate = try? diarizer.finalizeSession() {
            emit(update: finalUpdate)
        }
        // FluidAudio promotes the final open segment only into the timeline
        // during finalizeSession(); drain it here (spike finding #1).
        let timeline = diarizer.timeline
        let frameNs = Int64((Double(frameDurationSeconds) * 1_000_000_000).rounded())
        let audioDurationNs = max(0, (lastChunkEndNs ?? 0) - (originNs ?? 0))
        let segments = timeline.speakers.values.flatMap { speaker in
            speaker.finalizedSegments.map { segment in
                SpeakerInterval(
                    time: TimeSpan(
                        startNs: (originNs ?? 0) + Int64(segment.startTime * 1_000_000_000),
                        endNs: (originNs ?? 0)
                            + min(Int64(segment.endTime * 1_000_000_000), audioDurationNs)),
                    speakerIndex: segment.speakerIndex)
            }
        }
        let watermarkNs = (originNs ?? 0) + Int64(timeline.numFinalizedFrames) * frameNs
        if !segments.isEmpty {
            continuation.yield(
                DiarizationUpdate(
                    streamID: streamID, epoch: 0, intervals: segments,
                    watermarkNs: max(watermarkNs, audioDurationNs)))
        }
        continuation.finish()
        diarizer.cleanup()
    }

    private func emit(update: DiarizerTimelineUpdate) {
        guard let originNs = originNs else { return }
        let frameNs = Int64((Double(frameDurationSeconds) * 1_000_000_000).rounded())
        let intervals = update.finalizedSegments.map { segment in
            SpeakerInterval(
                time: TimeSpan(
                    startNs: originNs + Int64(segment.startTime * 1_000_000_000),
                    endNs: originNs + Int64(segment.endTime * 1_000_000_000)),
                speakerIndex: segment.speakerIndex)
        }
        let watermarkNs = (originNs ?? 0)
            + Int64(diarizer.timeline.numFinalizedFrames) * frameNs
        guard !intervals.isEmpty || watermarkNs > 0 else { return }
        continuation.yield(
            DiarizationUpdate(
                streamID: streamID, epoch: 0, intervals: intervals, watermarkNs: watermarkNs))
    }
}
