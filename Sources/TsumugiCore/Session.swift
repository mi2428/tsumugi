// The session actor: state machine, event sequencing, snapshot/resync, and
// lifecycle. Workers and pumps live in SessionRuntime /
// SessionPumps and report back here; the actor serializes all event emission
// and store mutation.

import Foundation
import Synchronization

public struct SessionSubscription: Sendable {
    public let snapshot: SessionSnapshot
    public let replay: [SessionEvent]
    public let events: AsyncStream<SessionEvent>
}

/// Volatile magnitude spectrum for one capture stream, produced by the
/// capture worker per chunk next to `AudioLevelReading`. `bins` are the
/// normalized 0..1 magnitudes of equal-width linear bands spanning
/// 0 Hz..Nyquist of the capture sample rate. Latest-value telemetry only;
/// never journaled, never part of the snapshot.
public struct SpectrumReading: Sendable, Equatable {
    public var source: AudioSourceKind
    public var streamID: UUID
    public var bins: [Double]
    /// Session-relative time of the measured chunk (last frame's timestamp).
    public var atNs: Int64
    /// Capture rate the bins span. Bins always cover 0 Hz..Nyquist; consumers
    /// use this to label the frequency axis instead of assuming 48 kHz.
    public var sampleRate: Double

    public init(
        source: AudioSourceKind, streamID: UUID, bins: [Double], atNs: Int64,
        sampleRate: Double = 48_000
    ) {
        self.source = source
        self.streamID = streamID
        self.bins = bins
        self.atNs = atNs
        self.sampleRate = sampleRate
    }
}

public actor Session {
    public let sessionID: UUID

    let configuration: SessionConfiguration
    let components: SessionComponents
    private(set) var state: SessionState = .idle
    private var sequence: Int64 = 0
    let hub = EventHub()
    var assembler: TranscriptAssembler
    let registry = SpeakerLabelRegistry()
    var pipelines: [StreamPipelineBox] = []
    var workerTasks: [Task<Void, Never>] = []
    var pumpTasks: [Task<Void, Never>] = []
    var runState = RunState()
    var originNs: Int64 = 0
    private var startedAt: Date?
    private var gapCount = 0
    private var lastMetrics = MetricsPayload(
        queueDepth: nil, queueHighWater: nil, inputLevelDb: nil, asrLagNs: nil,
        diarizationBacklogNs: nil, droppedFramesTotal: 0)
    private var journalHealthy = true
    var micActive = false
    var diarizationDegraded = false
    var diarizationActive = false
    var actualSources: [AudioSourceInfo] = []
    private var ended = false
    private var pendingFileEof = false
    private var latestAudioLevels: [UUID: AudioLevelReading] = [:]
    private var latestSpectrum: [UUID: SpectrumReading] = [:]
    var committedIntervals: [SpeakerInterval] = []
    var committedWatermarkNs: Int64 = 0

    public init(components: SessionComponents, configuration: SessionConfiguration) {
        self.components = components
        self.configuration = configuration
        self.sessionID = configuration.sessionID
        self.assembler = TranscriptAssembler(
            sessionID: configuration.sessionID, locale: configuration.localeIdentifier,
            speakersFinalByDefault: configuration.diarization == .off)
    }

    // MARK: - Lifecycle

    /// Validate configuration, assets, and selection resolvability. Never
    /// installs assets and never starts capture.
    public func prepare() async throws {
        guard state == .idle else {
            throw TsumugiError(
                code: .invalidConfiguration, message: "prepare() called in state \(state)")
        }
        state = .preparing
        await emit(.stateChanged(.preparing, reason: .prepareRequested))
        do {
            try await validate()
        } catch let error as TsumugiError {
            state = .failed
            await emit(
                .error(
                    ErrorPayload(
                        code: error.code, message: error.message, fatal: true,
                        source: error.source, underlying: error.underlying)))
            await emit(.stateChanged(.failed, reason: .fatal))
            hub.finishAll()
            throw error
        } catch {
            state = .failed
            await emit(
                .error(
                    ErrorPayload(
                        code: .internalError, message: String(describing: error), fatal: true,
                        source: nil, underlying: nil)))
            await emit(.stateChanged(.failed, reason: .fatal))
            hub.finishAll()
            throw error
        }
    }

    private func validate() async throws {
        let support = await components.speech.support()
        func normalized(_ identifier: String) -> String {
            identifier.lowercased().replacingOccurrences(of: "_", with: "-")
        }
        let requested = normalized(configuration.localeIdentifier)
        guard
            let match = support.locales.first(where: { normalized($0.identifier) == requested })
        else {
            throw TsumugiError(
                code: .localeUnsupported,
                message:
                    "locale \(configuration.localeIdentifier) is not supported; supported: \(support.locales.map(\.identifier))"
            )
        }
        guard match.assetsInstalled else {
            throw TsumugiError(
                code: .assetsMissing,
                message:
                    "speech assets for \(configuration.localeIdentifier) are not installed; call the install API first"
            )
        }
        if configuration.diarization == .streaming {
            guard let diarization = components.diarization else {
                throw TsumugiError(
                    code: .invalidConfiguration,
                    message: "diarization mode .streaming requires a diarization backend")
            }
            let status = await diarization.status()
            if !status.installed {
                if configuration.requireDiarization {
                    throw TsumugiError(
                        code: .assetsMissing,
                        message:
                            "diarization assets are not installed and requireDiarization is set")
                }
                diarizationDegraded = true
            }
        }
        if case .file(let url) = configuration.remote {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw TsumugiError(
                    code: .invalidConfiguration, message: "input file not found: \(url.path)")
            }
        }
        if configuration.microphoneDeviceUID != nil {
            guard components.micCapture != nil else {
                throw TsumugiError(
                    code: .invalidConfiguration,
                    message: "microphone requested but no mic capture adapter is configured")
            }
        }
    }

    public func start() async throws {
        guard state == .preparing else {
            throw TsumugiError(
                code: state == .idle ? .sessionNotRunning : .sessionAlreadyStarted,
                message: "start() requires prepare(); state is \(state)")
        }
        originNs = components.clock.monotonicNs()
        startedAt = Date()
        await emit(
            .sessionStarted(
                SessionStartedPayload(
                    configuration: configuration, actualSources: actualSources,
                    startWallTime: startedAt!)))

        do {
            try await openPipelines()
        } catch {
            await fail(with: error)
            throw error
        }
        // A consumer stop or an immediate EOF may have torn the session down
        // while openPipelines() was suspended; never revive it as running.
        guard state == .preparing else { return }
        state = .running
        await emit(.stateChanged(.running, reason: .startRequested))
        if pendingFileEof {
            pendingFileEof = false
            await stop(reason: .fileEof)
        }
    }

    public func stop() async {
        await stop(reason: .consumerStop)
    }

    /// File input reaches EOF on its own; end the session instead of waiting
    /// for a consumer stop that never comes.
    func stopAfterFileEof() async {
        // The file reader can reach EOF while openPipelines() is still
        // registering workers/pumps. Defer the stop until start() has a
        // complete pipeline, otherwise the final ASR result is dropped.
        if state == .preparing {
            pendingFileEof = true
            return
        }
        await stop(reason: .fileEof)
    }

    private func stop(reason: EndReason) async {
        guard state == .running || state == .preparing else { return }
        state = .stopping
        await emit(.stateChanged(.stopping, reason: .stopRequested))
        // File EOF must drain the ring and emit the final ASR results before
        // the session ends; a consumer stop can discard the tail immediately.
        await teardown(reason: reason, incomplete: false, graceful: reason == .fileEof)
        state = .finished
        await emit(.stateChanged(.finished, reason: .finished))
        hub.finishAll()
    }

    // MARK: - Subscription

    /// Atomic snapshot + replay + live stream. `resumeAfter` replays retained
    /// durable events with a greater sequence; events older than the
    /// retention horizon are represented by the snapshot instead.
    public func subscribe(
        resumeAfter: Int64? = nil, policy: SubscriptionPolicy = SubscriptionPolicy()
    ) -> SessionSubscription {
        let (replay, stream, _) = hub.resync(
            sessionID: sessionID, resumeAfter: resumeAfter, policy: policy)
        return SessionSubscription(
            snapshot: makeSnapshot(), replay: replay, events: stream)
    }

    public func snapshot() -> SessionSnapshot {
        makeSnapshot()
    }

    private func makeSnapshot() -> SessionSnapshot {
        SessionSnapshot(
            sessionID: sessionID, state: state, configuration: configuration,
            lastSequence: sequence, finalSegments: assembler.finals,
            volatileSegments: Array(assembler.volatiles.values), sources: actualSources,
            micActive: micActive, diarizationActive: diarizationActive,
            diarizationDegraded: diarizationDegraded, gapCount: gapCount,
            droppedFramesTotal: lastMetrics.droppedFramesTotal, startedAt: startedAt,
            incomplete: ended)
    }

    // MARK: - Event emission (async; workers/pumps call via actor)

    func emit(_ payload: SessionEvent.Payload) async {
        sequence += 1
        let event = SessionEvent(sessionID: sessionID, sequence: sequence, payload: payload)
        if journalHealthy, let journal = components.journal, shouldJournal(event) {
            do {
                try await journal.append(event)
            } catch {
                journalHealthy = false
                hub.publish(event, sessionID: sessionID)
                await fail(
                    with: TsumugiError(
                        code: .storageFailed,
                        message: "journal append failed; stopping session per storage policy",
                        fatal: true, underlying: String(describing: error)))
                return
            }
        }
        hub.publish(event, sessionID: sessionID)
    }

    private func shouldJournal(_ event: SessionEvent) -> Bool {
        switch event.payload {
        case .metrics:
            return false
        case .segmentUpsert(let segment):
            return segment.textFinal || configuration.storage.persistPartials
        default:
            return true
        }
    }

    func reportGap(
        source: AudioSourceKind, streamID: UUID, epoch: Int, range: TimeSpan, reason: String,
        droppedFrames: Int
    ) async {
        gapCount += 1
        await emit(
            .audioGap(
                AudioGapPayload(
                    source: source, streamID: streamID, epoch: epoch, range: range,
                    reason: reason, droppedFrames: droppedFrames)))
    }

    func reportMetrics(_ metrics: MetricsPayload) async {
        lastMetrics = metrics
        await emit(.metrics(metrics))
    }

    func reportWorkerError(source: AudioSourceKind, error: Error) async {
        await emit(
            .warning(
                WarningPayload(
                    code: TsumugiWarningCode.sourceLost, message: "worker error: \(error)",
                    source: source, recoverable: true)))
    }

    /// Volatile latest-value audio level for the stream (per-chunk cadence,
    /// ~20-50 Hz). Never journaled; read by RPC clients through the session.
    func reportAudioLevel(_ reading: AudioLevelReading) async {
        latestAudioLevels[reading.streamID] = reading
    }

    /// Latest volatile audio level per active stream. Telemetry only; not
    /// journaled and not part of the snapshot.
    public func currentAudioLevels() -> [AudioLevelReading] {
        Array(latestAudioLevels.values).sorted { $0.atNs < $1.atNs }
    }

    /// Volatile latest-value magnitude spectrum for the stream (per-chunk
    /// cadence, ~20-50 Hz). Never journaled; read by RPC clients through the
    /// session.
    func reportSpectrum(
        source: AudioSourceKind, streamID: UUID, bins: [Double], atNs: Int64,
        sampleRate: Double
    ) async {
        latestSpectrum[streamID] = SpectrumReading(
            source: source, streamID: streamID, bins: bins, atNs: atNs,
            sampleRate: sampleRate)
    }

    /// Latest volatile spectrum per active stream. Telemetry only; not
    /// journaled and not part of the snapshot.
    public func currentSpectrum() -> [SpectrumReading] {
        Array(latestSpectrum.values).sorted { $0.atNs < $1.atNs }
    }

    func diarizationFailed(source: AudioSourceKind, reason: String) async {
        guard !diarizationDegraded || configuration.requireDiarization else { return }
        let alreadyDegraded = diarizationDegraded
        diarizationDegraded = true
        diarizationActive = false
        if alreadyDegraded { return }
        await emit(
            .warning(
                WarningPayload(
                    code: TsumugiWarningCode.diarizationDegraded,
                    message: "diarization stopped; continuing with remote labels: \(reason)",
                    source: source, recoverable: !configuration.requireDiarization)))
        if configuration.requireDiarization {
            await fail(
                with: TsumugiError(
                    code: .diarizationFailed, message: reason, fatal: true, source: source))
        }
    }

    func fail(with error: Error) async {
        let tsumugiError =
            error as? TsumugiError
            ?? TsumugiError(code: .internalError, message: String(describing: error), fatal: true)
        state = .failed
        await emit(
            .error(
                ErrorPayload(
                    code: tsumugiError.code, message: tsumugiError.message, fatal: true,
                    source: tsumugiError.source, underlying: tsumugiError.underlying)))
        await teardown(reason: .fatal, incomplete: true)
        await emit(.stateChanged(.failed, reason: .fatal))
        hub.finishAll()
    }

    private func teardown(
        reason: EndReason, incomplete: Bool, graceful: Bool = false
    ) async {
        guard !ended else { return }
        ended = incomplete
        runState.beginDrain()
        for box in pipelines { await box.pipeline.capture.stop() }
        // Pump tasks are NOT cancelled: they drain their streams (final
        // diarization updates arrive via stream.finish during the worker
        // drain) and end on their own; the withTimeout guards below bound
        // pathological cases.
        if graceful {
            // Let each worker empty its ring and finish the ASR stream so the
            // final transcript is emitted before sessionEnded.
            for task in workerTasks {
                let drained = await withTimeout(seconds: 5) {
                    await task.value
                    return true
                }
                if drained == nil { task.cancel() }
            }
        } else {
            for task in workerTasks { task.cancel() }
            for task in workerTasks { _ = await withTimeout(seconds: 5) { await task.value } }
        }
        for task in pumpTasks {
            let finished = await withTimeout(seconds: 8) {
                await task.value
                return true
            }
            if finished == nil { task.cancel() }
        }
        if let journal = components.journal, journalHealthy {
            try? await journal.flush()
            try? await journal.close()
        }
        let info = SessionEndedPayload(
            reason: reason,
            durationNs: components.clock.monotonicNs() - originNs,
            finalSegmentCount: assembler.finals.count, gapCount: gapCount,
            incomplete: incomplete, detail: nil)
        await emit(.sessionEnded(info))
    }
}

public func withTimeout<T: Sendable>(
    seconds: Double, _ operation: @escaping @Sendable () async -> T
) async -> T? {
    let completed = Mutex(false)
    let operationTask = Mutex<Task<Void, Never>?>(nil)
    let timeoutTask = Mutex<Task<Void, Never>?>(nil)

    return await withCheckedContinuation { continuation in
        let task = Task.detached {
            let value = await operation()
            let shouldResume = completed.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            if shouldResume {
                timeoutTask.withLock { $0?.cancel() }
                continuation.resume(returning: value)
            }
        }
        operationTask.withLock { $0 = task }

        let timeout = Task.detached {
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            let shouldResume = completed.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            if shouldResume {
                operationTask.withLock { $0?.cancel() }
                continuation.resume(returning: nil)
            }
        }
        timeoutTask.withLock { $0 = timeout }
    }
}
