// Shared fakes + in-memory transport for dispatcher/bridge tests. No real
// audio: FakeSession is a scripted RPCSession, MemorySink records every
// serialized wire line in write order.

import Foundation
import Synchronization
import TsumugiAudio
import TsumugiCore
import TsumugiRPC
import XCTest

enum TestPaths {
    static func repoRoot() -> URL {
        var url = URL(fileURLWithPath: #filePath)
        repeat {
            url = url.deletingLastPathComponent()
        } while url.path != "/" && !FileManager.default.fileExists(
            atPath: url.appendingPathComponent("Package.swift").path)
        return url
    }

    static func fixture(_ name: String) throws -> [JSONValue] {
        let url = repoRoot()
            .appendingPathComponent("protocol/v1/fixtures/\(name)")
        let raw = try String(contentsOf: url, encoding: .utf8)
        return raw.split(separator: "\n").compactMap { JSONValue.parse(String($0)) }
    }
}

func withTimeout<T: Sendable>(
    seconds: Double, _ operation: @escaping @Sendable () async -> T
) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await operation() }
        group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}

/// LineSink recording every written line. Waits are AsyncStream-backed, so
/// they respond to task cancellation and are always bounded by the caller's
/// timeout race.
final class MemorySink: LineSink, @unchecked Sendable {
    private struct State {
        var lines: [String] = []
        var streamContinuation: AsyncStream<String>.Continuation?
    }

    private let state = Mutex(State())
    private let stream: AsyncStream<String>
    private var streamIterator: AsyncStream<String>.Iterator

    init() {
        var captured: AsyncStream<String>.Continuation!
        stream = AsyncStream(bufferingPolicy: .unbounded) { captured = $0 }
        state.withLock { $0.streamContinuation = captured }
        streamIterator = stream.makeAsyncIterator()
    }

    func write(_ line: String) -> Bool {
        state.withLock { s in
            s.lines.append(line)
            s.streamContinuation?.yield(line)
        }
        return true
    }

    var current: [String] { state.withLock { $0.lines } }

    private func nextLine() async -> String? {
        await streamIterator.next()
    }

    /// Bounded wait until at least `count` lines were written; nil on
    /// timeout or cancellation.
    func waitForCount(_ count: Int, timeout: Duration) async -> [String]? {
        await withTaskGroup(of: [String]?.self) { group in
            group.addTask { [self] in
                var snapshot = current
                while snapshot.count < count {
                    guard await nextLine() != nil else { return nil }
                    snapshot = current
                }
                return snapshot
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
actor FakeSession: RPCSession {
    let sessionID: UUID
    private var continuation: AsyncStream<SessionEvent>.Continuation?
    private var sequence: Int64 = 0
    private(set) var state: SessionState = .idle
    private(set) var prepareCount = 0
    private(set) var startCount = 0
    private(set) var stopCount = 0
    var failPrepareWith: TsumugiError?
    var levels: [AudioLevelReading] = []
    var spectra: [SpectrumReading] = []

    init(sessionID: UUID = UUID()) {
        self.sessionID = sessionID
        let (stream, continuation) = AsyncStream.makeStream(of: SessionEvent.self)
        self.continuation = continuation
        _ = stream
    }

    func emit(_ payload: SessionEvent.Payload) {
        sequence += 1
        continuation?.yield(
            SessionEvent(sessionID: sessionID, sequence: sequence, payload: payload))
    }

    func prepare() async throws {
        prepareCount += 1
        if let failPrepareWith {
            state = .failed
            emit(.error(ErrorPayload(
                code: failPrepareWith.code, message: failPrepareWith.message,
                fatal: true, source: nil, underlying: nil)))
            emit(.stateChanged(.failed, reason: .fatal))
            continuation?.finish()
            continuation = nil
            throw failPrepareWith
        }
        state = .preparing
        emit(.stateChanged(.preparing, reason: .prepareRequested))
    }

    func start() async throws {
        startCount += 1
        state = .running
        emit(.sessionStarted(SessionStartedPayload(
            configuration: SessionConfiguration(
                localeIdentifier: "ja-JP", remote: .systemWide,
                sessionID: sessionID),
            actualSources: [], startWallTime: Date())))
        emit(.stateChanged(.running, reason: .startRequested))
    }

    func stop() async {
        stopCount += 1
        state = .stopping
        emit(.stateChanged(.stopping, reason: .stopRequested))
        state = .finished
        emit(.stateChanged(.finished, reason: .finished))
        emit(.sessionEnded(SessionEndedPayload(
            reason: .consumerStop, durationNs: 1_000, finalSegmentCount: 0, gapCount: 0,
            incomplete: false, detail: nil)))
        continuation?.finish()
        continuation = nil
    }

    func snapshot() -> SessionSnapshot {
        SessionSnapshot(
            sessionID: sessionID, state: state,
            configuration: SessionConfiguration(
                localeIdentifier: "ja-JP", remote: .systemWide, sessionID: sessionID),
            lastSequence: Int64(sequence), finalSegments: [], volatileSegments: [],
            sources: [], micActive: false, diarizationActive: false,
            diarizationDegraded: false, gapCount: 0, droppedFramesTotal: 0,
            startedAt: Date(), incomplete: false)
    }

    func bridgeSubscribe(
        resumeAfter: Int64?, policy: SubscriptionPolicy
    ) -> BridgeSubscription {
        continuation?.finish()
        let (stream, continuation) = AsyncStream.makeStream(of: SessionEvent.self)
        self.continuation = continuation
        return BridgeSubscription(snapshot: snapshot(), events: stream)
    }

    func currentAudioLevels() -> [AudioLevelReading] {
        levels
    }

    func currentSpectrum() -> [SpectrumReading] {
        spectra
    }

    func setSpectra(_ readings: [SpectrumReading]) {
        spectra = readings
    }
}

final class FakeSessionMaker: SessionMaking {
    private let lock = Mutex<FakeSession?>(nil)
    let makeResult: @Sendable (UUID) -> FakeSession

    init(makeResult: @escaping @Sendable (UUID) -> FakeSession = { FakeSession(sessionID: $0) }) {
        self.makeResult = makeResult
    }

    var lastSession: FakeSession? { lock.withLock { $0 } }

    func makeSession(
        configuration: SessionConfiguration, filePace: FileAudioCapture.Pace
    ) async throws -> (session: any RPCSession, directory: URL?, journal: (any TranscriptJournal)?) {
        let session = makeResult(configuration.sessionID)
        lock.withLock { $0 = session }
        return (session, nil, nil)
    }
}

struct FakeInstaller: AssetInstalling {
    func speechSupport() async -> SpeechSupportReport {
        SpeechSupportReport(
            locales: [
                .init(
                    identifier: "ja-JP", assetsInstalled: true, assetInstallRequired: false,
                    directlySupported: true, equivalentLocales: []),
                .init(
                    identifier: "en-US", assetsInstalled: false, assetInstallRequired: true,
                    directlySupported: true, equivalentLocales: []),
            ], detail: nil)
    }

    func diarizationStatus() async -> DiarizationAssetStatus {
        DiarizationAssetStatus(installed: true, installRequired: false, detail: nil)
    }

    func installSpeech(localeIdentifier: String) async throws {}

    func installDiarization() async throws {}

    func speechProgressStream(localeIdentifier: String) -> AsyncStream<AssetInstallProgress> {
        AsyncStream { _ in }
    }

    func diarizationProgressStream() -> AsyncStream<AssetInstallProgress> {
        AsyncStream { _ in }
    }
}

struct TestHarness: @unchecked Sendable {
    let out = Outbound()
    let sink = MemorySink()
    let maker: FakeSessionMaker
    let bridge: SessionBridge
    let operations: Operations
    let dispatcher: Dispatcher
    private let writerTask: Task<Bool, Never>

    init(makeResult: @escaping @Sendable (UUID) -> FakeSession = { FakeSession(sessionID: $0) }) {
        let maker = FakeSessionMaker(makeResult: makeResult)
        self.maker = maker
        let bridge = SessionBridge(
            out: out, maker: maker, installer: FakeInstaller(),
            intervals: SessionBridge.PollIntervals(
                audioNanos: 33_333_333, metricsNanos: 3_600_000_000_000))
        self.bridge = bridge
        let operations = Operations(out: out, installer: FakeInstaller())
        self.operations = operations
        let dispatcher = Dispatcher(out: out, bridge: bridge, operations: operations)
        self.dispatcher = dispatcher
        let out = self.out
        let sink = self.sink
        self.writerTask = Task { await runWriter(out: out, sink: sink) }
    }

    func send(_ line: String) async {
        await dispatcher.handleLine(line)
    }

    func request(_ id: String, method: String, params: JSONValue? = nil) async {
        var frame: [String: JSONValue] = [
            "jsonrpc": .string("2.0"), "id": .string(id), "method": .string(method),
        ]
        if let params { frame["params"] = params }
        await send(JSONValue.object(frame).serialized())
    }

    func shutdownWriter() async -> Bool {
        await out.close()
        return await writerTask.value
    }
}

func responses(in lines: [String]) -> [(id: JSONValue, body: JSONValue)] {
    lines.compactMap { line -> (id: JSONValue, body: JSONValue)? in
        guard let frame = JSONValue.parse(line)?.objectValue,
            frame["result"] != nil || frame["error"] != nil
        else { return nil }
        return (frame["id"] ?? .null, JSONValue.object(frame))
    }
}

func notifications(in lines: [String], method: String) -> [JSONValue] {
    lines.compactMap { line in
        guard let frame = JSONValue.parse(line)?.objectValue,
            frame["method"]?.stringValue == method,
            let params = frame["params"]
        else { return nil }
        return params
    }
}
