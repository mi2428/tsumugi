// Session bridge: maps wire config -> Core session,
// owns the session directory + journal when storage is enabled, drives the
// session lifecycle, and forwards Core events to the wire. Subscribes on the
// Core atomic snapshot+subscribe boundary BEFORE the session.start response
// is written; the forwarding task only starts in afterResponse, which is the
// writer barrier. Partials coalesce by (segmentID, revision); a final or
// removal barrier flushes them and never resends stale partials. Core
// metrics events feed telemetry.metrics (never session.event delivery).

import Foundation
import Synchronization
import TsumugiCore
import TsumugiAudio
import TsumugiNative
import TsumugiStorage

/// The session actor surface the bridge consumes. Production sessions come
/// from TsumugiFactory; tests inject scripted fakes with no real audio.
public protocol RPCSession: Actor {
    func prepare() async throws
    func start() async throws
    func stop() async
    func snapshot() async -> SessionSnapshot
    func bridgeSubscribe(resumeAfter: Int64?, policy: SubscriptionPolicy) -> BridgeSubscription
    func currentAudioLevels() -> [AudioLevelReading]
    func currentSpectrum() -> [SpectrumReading]
}

/// Bridge-level view of the Core atomic snapshot+subscribe boundary
/// (SessionSubscription's own initializer is internal to TsumugiCore).
public struct BridgeSubscription: Sendable {
    public let snapshot: SessionSnapshot
    public let events: AsyncStream<SessionEvent>

    public init(snapshot: SessionSnapshot, events: AsyncStream<SessionEvent>) {
        self.snapshot = snapshot
        self.events = events
    }
}

extension Session: RPCSession {
    public func bridgeSubscribe(
        resumeAfter: Int64?, policy: SubscriptionPolicy
    ) -> BridgeSubscription {
        let subscription = self.subscribe(resumeAfter: resumeAfter, policy: policy)
        return BridgeSubscription(
            snapshot: subscription.snapshot, events: subscription.events)
    }
}

/// Seam: builds the Core session (and durable storage) for a validated
/// configuration. Production wires TsumugiNative adapters + JSONLJournal.
public protocol SessionMaking: Sendable {
    func makeSession(
        configuration: SessionConfiguration, filePace: TsumugiAudio.FileAudioCapture.Pace
    ) async throws -> (session: any RPCSession, directory: URL?, journal: (any TranscriptJournal)?)
}

public struct NativeSessionMaker: SessionMaking {
    public init() {}

    public func makeSession(
        configuration: SessionConfiguration, filePace: TsumugiAudio.FileAudioCapture.Pace
    ) async throws -> (session: any RPCSession, directory: URL?, journal: (any TranscriptJournal)?) {
        let diarization: TsumugiNativeFactory.Diarization =
            configuration.diarization == .streaming ? .fluidLSEEND() : .off
        var components = TsumugiNativeFactory.makeComponents(
            configuration: configuration, diarization: diarization)
        var directory: URL?
        var journal: (any TranscriptJournal)?
        if configuration.storage.mode == .journal {
            let created = try SessionStorage.createSessionDirectory(
                sessionID: configuration.sessionID,
                policy: configuration.storage,
                startedAt: Date())
            directory = created
            let jsonl = JSONLJournal(url: created.appendingPathComponent("events.jsonl"))
            journal = jsonl
            components.journal = jsonl
        }
        let session = TsumugiFactory.makeSession(
            components: components, configuration: configuration)
        return (session, directory, journal)
    }
}

/// Case-insensitive UUID match: the wire convention is lowercase, clients
/// may echo any case.
func matchesSessionID(_ requested: String, _ id: UUID) -> Bool {
    requested.lowercased() == id.uuidString.lowercased()
}

/// Cheap worker-process metrics for telemetry.metrics; nil when the OS call
/// fails (unmeasured values are null on the wire, never fabricated).
enum ProcessMetrics {
    static func residentFootprintBytes() -> Int64? {
        var info = task_vm_info_data_t()
        var count =
            mach_msg_type_number_t(
                MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPointer in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPointer, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Int64(info.phys_footprint)
    }

    static func cumulativeCPUSeconds() -> Double? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
        let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
        return user + system
    }
}

/// Wire capture selection -> Core selection + file pace (pace lives on the
/// capture adapter, not on Core's CaptureSelection; the stdio JSON-RPC profile 4.2).
public func coreCaptureSelectionWithPace(
    _ wire: WireCaptureSelection
) -> (selection: TsumugiCore.CaptureSelection, filePace: FileAudioCapture.Pace) {
    switch wire {
    case .bundleID(let bundleID): return (.bundleID(bundleID), .realtime)
    case .processIDs(let ids): return (.processIDs(ids), .realtime)
    case .systemWide: return (.systemWide, .realtime)
    case .inputDevice(let uid): return (.inputDevice(uid: uid), .realtime)
    case .file(let path, let pace):
        return (
            .file(URL(fileURLWithPath: path)),
            pace == "asFastAsPossible" ? .asFastAsPossible : .realtime
        )
    }
}

public actor SessionBridge {
    public struct PollIntervals: Sendable {
        public var audioNanos: UInt64 = 33_333_333
        public var metricsNanos: UInt64 = 1_000_000_000

        public init(audioNanos: UInt64 = 33_333_333, metricsNanos: UInt64 = 1_000_000_000) {
            self.audioNanos = audioNanos
            self.metricsNanos = metricsNanos
        }
    }

    private struct ActiveSession {
        let id: UUID
        let session: any RPCSession
        let wireConfig: WireSessionConfig
        let coreConfig: SessionConfiguration
        let directory: URL?
        let journal: (any TranscriptJournal)?
        var generation: Int
        var subscription: BridgeSubscription
        var forwardingStarted = false
        var stopping = false
        var stopTask: Task<Void, Never>?
        var forwardTask: Task<Void, Never>?
        var audioTask: Task<Void, Never>?
        var metricsTask: Task<Void, Never>?
    }

    private struct FinishedSession {
        let id: UUID
        let directory: URL?
        let journal: (any TranscriptJournal)?
        let incomplete: Bool
    }

    private let out: Outbound
    private let maker: SessionMaking
    private let installer: AssetInstalling
    private let intervals: PollIntervals
    private var active: ActiveSession?
    private var finished: FinishedSession?

    private struct ForwardState {
        var deliverySequence = 0
        var pending: [(id: UUID, revision: Int64, event: SessionEvent)] = []
    }

    private var forwardStates: [Int: ForwardState] = [:]
    private var flushTasks: [Int: Task<Void, Never>] = [:]
    private let lastMetrics = Mutex<MetricsPayload?>(nil)
    private var shutdownRequested = false
    private var shutdownWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        out: Outbound, maker: SessionMaking, installer: AssetInstalling,
        intervals: PollIntervals = PollIntervals()
    ) {
        self.out = out
        self.maker = maker
        self.installer = installer
        self.intervals = intervals
    }

    // MARK: - session.start

    public func startSession(params: JSONValue?) async -> RPCOutcome {
        if active != nil {
            return .error(
                .invalidState("a session is already active", userAction: "stop the active session first"))
        }
        guard let config = decodeConfig(params) else {
            return .error(.invalidParams("session.start requires a config object"))
        }
        if let failure = validate(config: config) {
            return .error(failure)
        }
        let sessionID = UUID()
        let paced = coreCaptureSelectionWithPace(config.remote)
        let coreConfig = SessionConfiguration(
            localeIdentifier: config.localeIdentifier,
            remote: paced.selection,
            microphoneDeviceUID: config.microphoneDeviceUID,
            diarization: config.diarization == "streaming" ? .streaming : .off,
            requireDiarization: config.requireDiarization ?? false,
            storage: config.storage.enabled
                ? StoragePolicy(mode: .journal) : .memoryOnly,
            sessionID: sessionID)
        let made: (session: any RPCSession, directory: URL?, journal: (any TranscriptJournal)?)
        do {
            made = try await maker.makeSession(configuration: coreConfig, filePace: paced.filePace)
        } catch {
            return .error(rpcError(from: toTsumugiError(error)))
        }
        // Atomic subscribe before the start response is written; events
        // emitted before afterResponse buffer inside the subscription box.
        let subscription = await made.session.bridgeSubscribe(
            resumeAfter: nil, policy: SubscriptionPolicy())
        var state = ActiveSession(
            id: sessionID, session: made.session, wireConfig: config, coreConfig: coreConfig,
            directory: made.directory, journal: made.journal, generation: 1,
            subscription: subscription)
        state.audioTask = spawnAudioTask(session: made.session, id: sessionID)
        state.metricsTask = spawnMetricsTask(session: made.session, id: sessionID)
        active = state
        let session = made.session
        Task {
            do {
                try await session.prepare()
                try await session.start()
            } catch {
                // The session emitted its fatal error + failed state events;
                // terminal cleanup runs when the subscription stream ends.
            }
        }
        return .result(.object([
            "sessionId": wireUUID(sessionID),
            "accepted": .bool(true),
        ]))
    }

    private func validate(config: WireSessionConfig) -> RPCError? {
        let normalized = config.localeIdentifier.lowercased()
            .replacingOccurrences(of: "_", with: "-")
        guard TsumugiRPC.supportedLocales.contains(where: { $0.lowercased() == normalized }) else {
            return .invalidParams(
                "unsupported locale \(config.localeIdentifier)",
                userAction: "choose \(TsumugiRPC.supportedLocales.joined(separator: " or "))")
        }
        if config.requireDiarization == true, config.diarization != "streaming" {
            return .invalidParams(
                "requireDiarization is only allowed with diarization streaming",
                userAction: "set diarization to streaming or drop requireDiarization")
        }
        return nil
    }

    // MARK: - session.stop

    public func stopSession(params: JSONValue?) async -> RPCOutcome {
        guard let active else {
            return .error(.invalidState("no active session"))
        }
        guard let requested = params?["sessionId"]?.stringValue else {
            return .error(.invalidParams("session.stop requires sessionId"))
        }
        guard matchesSessionID(requested, active.id) else {
            return .error(.invalidState("session ID mismatch"))
        }
        if active.stopping {
            return .result(.object([
                "sessionId": wireUUID(active.id),
                "accepted": .bool(true),
            ]))
        }
        self.active?.stopping = true
        let session = active.session
        self.active?.stopTask = Task { await session.stop() }
        return .result(.object([
            "sessionId": wireUUID(active.id),
            "accepted": .bool(true),
        ]))
    }

    // MARK: - session.snapshot (resync boundary)

    public func snapshotSession(params: JSONValue?) async -> RPCOutcome {
        guard var state = active else {
            return .error(.invalidState("no active session"))
        }
        guard let requested = params?["sessionId"]?.stringValue else {
            return .error(.invalidParams("session.snapshot requires sessionId"))
        }
        guard matchesSessionID(requested, state.id) else {
            return .error(.invalidState("session ID mismatch"))
        }
        state.forwardTask?.cancel()
        for (_, task) in flushTasks { task.cancel() }
        flushTasks.removeAll()
        forwardStates.removeAll()
        state.generation += 1
        let generation = state.generation
        let subscription = await state.session.bridgeSubscribe(
            resumeAfter: nil, policy: SubscriptionPolicy())
        state.subscription = subscription
        state.forwardingStarted = false
        active = state
        let snapshot = subscription.snapshot
        return .result(snapshotResult(from: snapshot, active: state, generation: generation))
    }

    private func snapshotResult(
        from snapshot: SessionSnapshot, active: ActiveSession, generation: Int
    ) -> JSONValue {
        var merged: [UUID: TranscriptSegment] = [:]
        for segment in snapshot.finalSegments { merged[segment.id] = segment }
        for segment in snapshot.volatileSegments {
            if let existing = merged[segment.id] {
                if segment.revision >= existing.revision { merged[segment.id] = segment }
            } else {
                merged[segment.id] = segment
            }
        }
        let ordered = merged.values.sorted { lhs, rhs in
            if lhs.time.startNs != rhs.time.startNs { return lhs.time.startNs < rhs.time.startNs }
            if lhs.source != rhs.source { return lhs.source.rawValue < rhs.source.rawValue }
            if lhs.streamID != rhs.streamID { return lhs.streamID.uuidString < rhs.streamID.uuidString }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        // Live retained tail: newest-first selection, then time order,
        // max 1000 segments / 4 MiB.
        var kept = Array(ordered.suffix(1000))
        var truncated = kept.count < ordered.count
        var truncatedBeforeNs: Int64?
        var totalBytes = kept.reduce(0) { $0 + wireSegment($1).serialized().utf8.count }
        while totalBytes > 4 * 1024 * 1024, kept.count > 1 {
            let dropped = kept.removeFirst()
            truncated = true
            truncatedBeforeNs = dropped.time.startNs
            totalBytes -= wireSegment(dropped).serialized().utf8.count
        }
        return .object([
            "sessionId": wireUUID(snapshot.sessionID),
            "generation": .int(Int64(generation)),
            "state": .string(snapshot.state.rawValue),
            "configuration": active.wireConfig.jsonValue,
            "sources": .array(snapshot.sources.map { wireAudioSource($0) }),
            "micActive": .bool(snapshot.micActive),
            "diarizationActive": .bool(snapshot.diarizationActive),
            "diarizationDegraded": .bool(snapshot.diarizationDegraded),
            "gapCount": .int(Int64(snapshot.gapCount)),
            "droppedFramesTotal": .int(snapshot.droppedFramesTotal),
            "lastSequence": .int(snapshot.lastSequence),
            "startedAt": snapshot.startedAt.map { .string(rfc3339($0)) } ?? .null,
            "incomplete": .bool(snapshot.incomplete),
            "deliveryBaseline": .int(0),
            "segments": .array(kept.map { wireSegment($0) }),
            "truncated": .bool(truncated),
            "truncatedBeforeNs": truncatedBeforeNs.map { .int($0) } ?? .null,
            "warnings": .array([]),
            "storage": .object([
                "enabled": .bool(active.coreConfig.storage.mode == .journal),
                "directory": active.directory.map { .string($0.path) } ?? .null,
            ]),
        ])
    }

    // MARK: - session.export

    public func exportSession(params: JSONValue?) async -> RPCOutcome {
        guard let requested = params?["sessionId"]?.stringValue,
            let rawFormat = params?["format"]?.stringValue,
            ["md", "srt", "jsonl"].contains(rawFormat)
        else {
            return .error(.invalidParams("session.export requires sessionId and format md|srt|jsonl"))
        }
        let target: (id: UUID, directory: URL?, journal: (any TranscriptJournal)?, incomplete: Bool)?
        if let active, matchesSessionID(requested, active.id) {
            target = (active.id, active.directory, active.journal, false)
        } else if let finished, matchesSessionID(requested, finished.id) {
            target = (finished.id, finished.directory, finished.journal, finished.incomplete)
        } else {
            return .error(.invalidState("unknown session \(requested)"))
        }
        guard let target, let directory = target.directory, let journal = target.journal else {
            return .error(
                RPCError(
                    code: -32006, message: "session was started with storage disabled",
                    data: RPCErrorData(
                        code: "unsupportedCapability", recoverable: true,
                        userAction: "start a session with storage enabled")))
        }
        do {
            try await journal.flush()
        } catch {
            return .error(storageFailure("journal flush failed"))
        }
        guard case let events = (try? JSONLJournal.read(url: directory.appendingPathComponent("events.jsonl")))
            ?? ([], false, []),
            !events.0.isEmpty
        else {
            return .error(
                RPCError(
                    code: -32007, message: "journal is empty or unreadable",
                    data: RPCErrorData(code: "storageFailure", recoverable: false)))
        }
        var segments: [TranscriptSegment] = []
        var gaps: [AudioGapPayload] = []
        for event in events.0 {
            switch event.payload {
            case .segmentUpsert(let segment) where segment.textFinal:
                if let index = segments.firstIndex(where: { $0.id == segment.id }) {
                    segments[index] = segment
                } else {
                    segments.append(segment)
                }
            case .segmentRemove(let id, _, _):
                segments.removeAll { $0.id == id }
            case .audioGap(let gap):
                gaps.append(gap)
            default:
                break
            }
        }
        let path: URL
        do {
            switch rawFormat {
            case "md":
                path = directory.appendingPathComponent("transcript.md")
                try SessionStorage.writeMarkdown(to: directory, segments: segments, gaps: gaps)
            case "srt":
                path = directory.appendingPathComponent("transcript.srt")
                try SessionStorage.writeSRT(to: directory, segments: segments)
            default:
                path = directory.appendingPathComponent("events.jsonl")
            }
        } catch {
            return .error(storageFailure("export write failed: \(error)"))
        }
        return .result(.object([
            "sessionId": wireUUID(target.id),
            "format": .string(rawFormat),
            "path": .string(path.path),
            "incomplete": .bool(target.incomplete),
        ]))
    }

    // MARK: - Writer barrier + forwarding

    /// Called by the dispatcher after the response for `method` was written.
    /// Starts the forwarding task, which is what orders the response before
    /// the initial session notifications.
    public func afterResponse(method: String) async {
        guard method == "session.start" || method == "session.snapshot" else { return }
        guard var active else { return }
        guard !active.forwardingStarted else { return }
        active.forwardingStarted = true
        let generation = active.generation
        let subscription = active.subscription
        let id = active.id
        let wireConfig = active.wireConfig
        active.forwardTask = Task {
            await forward(
                subscription, sessionID: id, generation: generation, wireConfig: wireConfig)
        }
        self.active = active
    }

    private func forward(
        _ subscription: BridgeSubscription, sessionID: UUID, generation: Int,
        wireConfig: WireSessionConfig
    ) async {
        forwardStates[generation] = ForwardState()
        // Periodic partial flush: coalesced partials must still reach the
        // client when no durable event arrives (bounded staleness).
        let flushTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                await self.flushPartials(generation: generation)
            }
        }
        flushTasks[generation] = flushTask

        for await event in subscription.events {
            guard event.sessionID == sessionID else { continue }
            switch event.payload {
            case .segmentUpsert(let segment) where !segment.textFinal:
                offerPartial(segment.id, revision: segment.revision, event: event,
                             generation: generation)
            case .metrics(let metrics):
                lastMetrics.withLock { $0 = metrics }
            case .segmentUpsert(let segment):
                dropPartial(segment.id, generation: generation)
                await flushPartials(generation: generation)
                await emitSessionEvent(
                    event, generation: generation, wireConfig: wireConfig)
            case .segmentRemove(let segmentID, _, _):
                dropPartial(segmentID, generation: generation)
                await flushPartials(generation: generation)
                await emitSessionEvent(
                    event, generation: generation, wireConfig: wireConfig)
            default:
                await flushPartials(generation: generation)
                await emitSessionEvent(
                    event, generation: generation, wireConfig: wireConfig)
            }
        }
        flushTask.cancel()
        await flushPartials(generation: generation)
        forwardStates[generation] = nil
        flushTasks[generation] = nil
        await terminalCleanup(sessionID: sessionID, generation: generation)
    }

    /// Synchronous state transition; delivery counters and pending partials
    /// all live on the actor, so the flush timer and the forwarding loop
    /// share one serialized view.
    private func offerPartial(_ id: UUID, revision: Int64, event: SessionEvent, generation: Int) {
        guard var state = forwardStates[generation] else { return }
        if let index = state.pending.firstIndex(where: { $0.id == id }) {
            if state.pending[index].revision < revision {
                state.pending[index] = (id, revision, event)
            }
        } else {
            state.pending.append((id, revision, event))
        }
        forwardStates[generation] = state
    }

    private func dropPartial(_ id: UUID, generation: Int) {
        guard var state = forwardStates[generation] else { return }
        state.pending.removeAll { $0.id == id }
        forwardStates[generation] = state
    }

    private func flushPartials(generation: Int) async {
        guard var state = forwardStates[generation], !state.pending.isEmpty else { return }
        for entry in state.pending {
            state.deliverySequence += 1
            await enqueue(
                WireEventProjection.notificationLine(
                    entry.event, generation: generation,
                    deliverySequence: state.deliverySequence))
        }
        state.pending.removeAll(keepingCapacity: true)
        forwardStates[generation] = state
    }

    private func emitSessionEvent(
        _ event: SessionEvent, generation: Int, wireConfig: WireSessionConfig
    ) async {
        guard var state = forwardStates[generation] else { return }
        state.deliverySequence += 1
        forwardStates[generation] = state
        await enqueue(
            WireEventProjection.notificationLine(
                event, generation: generation,
                deliverySequence: state.deliverySequence,
                configurationOverride: wireConfig))
    }

    private func enqueue(_ line: String) async {
        if await !out.enqueueReliable(line) {
            await out.close()
        }
    }

    /// Only the ACTIVE generation's stream ending means the session reached a
    /// terminal state; a superseded generation's task ending (after a
    /// snapshot resync) must not tear the session down.
    private func terminalCleanup(sessionID: UUID, generation: Int) async {
        guard let active, active.id == sessionID, active.generation == generation else { return }
        active.audioTask?.cancel()
        active.metricsTask?.cancel()
        let snapshot = await active.session.snapshot()
        if let directory = active.directory {
            try? SessionStorage.writeMetadata(
                to: directory, configuration: active.coreConfig, state: snapshot.state,
                startedAt: snapshot.startedAt, endedAt: Date(), incomplete: snapshot.incomplete)
        }
        finished = FinishedSession(
            id: sessionID, directory: active.directory, journal: active.journal,
            incomplete: snapshot.incomplete)
        self.active = nil
    }

    // MARK: - Telemetry tasks

    private func spawnAudioTask(session: any RPCSession, id: UUID) -> Task<Void, Never> {
        let interval = intervals.audioNanos
        return Task {
            // The poll cadence is faster than the chunk cadence; never resend
            // an unchanged spectrum frame or clients cannot tell live data
            // from a frozen capture.
            var lastSpectrumAt: [String: Int64] = [:]
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard self.isActive(id: id) else { return }
                for reading in await session.currentAudioLevels() {
                    await self.setVolatile(
                        key: "audio:\(reading.source.rawValue)",
                        params: wireTelemetryAudio(sessionID: id, reading: reading),
                        method: "telemetry.audio")
                }
                for reading in await session.currentSpectrum() {
                    let key = "spectrum:\(reading.source.rawValue)"
                    guard lastSpectrumAt[key] != reading.atNs else { continue }
                    lastSpectrumAt[key] = reading.atNs
                    await self.setVolatile(
                        key: key,
                        params: wireTelemetrySpectrum(sessionID: id, reading: reading),
                        method: "telemetry.spectrum")
                }
            }
        }
    }

    private func spawnMetricsTask(session: any RPCSession, id: UUID) -> Task<Void, Never> {
        let interval = intervals.metricsNanos
        return Task {
            var lastCPUSeconds: Double?
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard self.isActive(id: id) else { return }
                let snapshot = await session.snapshot()
                let metrics = lastMetrics.withLock { $0 }
                var cpuPercent: Double?
                if let cumulative = ProcessMetrics.cumulativeCPUSeconds(), let lastCPUSeconds {
                    let delta = cumulative - lastCPUSeconds
                    if delta >= 0 {
                        cpuPercent = min(delta / (Double(interval) / 1e9) * 100, 100)
                    }
                }
                lastCPUSeconds = ProcessMetrics.cumulativeCPUSeconds()
                var diarizationState: String?
                if snapshot.configuration.diarization == .streaming {
                    diarizationState = snapshot.diarizationDegraded
                        ? "degraded" : (snapshot.diarizationActive ? "active" : nil)
                } else {
                    diarizationState = "off"
                }
                let telemetry = WireTelemetryMetrics(
                    sessionID: id,
                    cpuPercent: cpuPercent,
                    rssBytes: ProcessMetrics.residentFootprintBytes(),
                    asrLagMs: metrics?.asrLagNs.map { Double($0) / 1e6 },
                    gapCount: snapshot.gapCount,
                    diarizationState: diarizationState,
                    queueHighWater: metrics?.queueHighWater)
                await setVolatile(
                    key: "metrics", params: telemetry.jsonValue, method: "telemetry.metrics")
            }
        }
    }

    private func isActive(id: UUID) -> Bool {
        active?.id == id
    }

    private func setVolatile(key: String, params: JSONValue, method: String) async {
        let line = JSONValue.object([
            "jsonrpc": .string(WireEnvelope.jsonrpc),
            "method": .string(method),
            "params": params,
        ])
        .serialized()
        await out.setVolatile(key: key, line)
    }

    // MARK: - Shutdown

    public func requestShutdown() async -> RPCOutcome {
        shutdownRequested = true
        for waiter in shutdownWaiters { waiter.resume() }
        shutdownWaiters.removeAll(keepingCapacity: true)
        return .result(.object(["accepted": .bool(true)]))
    }

    public func stdinClosed() async {
        _ = await requestShutdown()
    }

    /// Resolves when a shutdown was requested (worker.shutdown, EOF, signal).
    public func waitShutdown() async {
        if shutdownRequested { return }
        await withCheckedContinuation { shutdownWaiters.append($0) }
    }

    /// Stop the active session and flush durable state within the deadline.
    /// Returns false when the deadline expired (caller exits 3).
    public func gracefulShutdown(deadlineSeconds: Double = 10) async -> Bool {
        guard let active else { return true }
        active.forwardTask?.cancel()
        active.audioTask?.cancel()
        active.metricsTask?.cancel()
        for (_, task) in flushTasks { task.cancel() }
        flushTasks.removeAll()
        forwardStates.removeAll()
        let session = active.session
        let stopOperation: @Sendable () async -> Bool = {
            if let stopTask = active.stopTask {
                await stopTask.value
            } else {
                await session.stop()
            }
            return true
        }
        let completed = await withTimeout(seconds: deadlineSeconds, stopOperation)
        guard completed == true else { return false }
        if let journal = active.journal {
            try? await journal.flush()
            try? await journal.close()
        }
        if let directory = active.directory {
            let snapshot = await session.snapshot()
            try? SessionStorage.writeMetadata(
                to: directory, configuration: active.coreConfig, state: snapshot.state,
                startedAt: snapshot.startedAt, endedAt: Date(), incomplete: snapshot.incomplete)
        }
        return true
    }

    private func decodeConfig(_ params: JSONValue?) -> WireSessionConfig? {
        guard let configValue = params?["config"] else { return nil }
        return try? configValue.decoded(as: WireSessionConfig.self)
    }

    private func storageFailure(_ message: String) -> RPCError {
        RPCError(
            code: -32007, message: message,
            data: RPCErrorData(code: "storageFailure", recoverable: false))
    }

    private func toTsumugiError(_ error: Error) -> TsumugiError {
        error as? TsumugiError
            ?? TsumugiError(code: .internalError, message: String(describing: error))
    }
}
