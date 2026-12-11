// Query + asset operation methods (SPEC_TUI 4.2): sources.list,
// preflight.check, assets.status, assets.install, operations.cancel. Install
// runs as a cancellable task and reports operation.event notifications; the
// first events are gated until the assets.install response is written
// (SPEC_TUI 4.3: response-before-notifications). Permission probing without
// an actual capture attempt is impossible, so preflight reports honest
// "unknown" permission states (plan ADR-0009).

import Foundation
import TsumugiCore
import TsumugiNative

/// Seam over the TsumugiNative factory surface; tests inject scripted fakes.
public protocol AssetInstalling: Sendable {
    func speechSupport() async -> SpeechSupportReport
    func diarizationStatus() async -> DiarizationAssetStatus
    func installSpeech(localeIdentifier: String) async throws
    func installDiarization() async throws
    func speechProgressStream(localeIdentifier: String) -> AsyncStream<AssetInstallProgress>
    func diarizationProgressStream() -> AsyncStream<AssetInstallProgress>
}

public struct NativeAssetInstaller: AssetInstalling {
    public init() {}

    private func speechBackend() -> any SpeechRecognitionBackend {
        let configuration = TsumugiCore.SessionConfiguration(
            localeIdentifier: "ja-JP", remote: .systemWide, storage: .memoryOnly)
        return TsumugiNativeFactory.makeComponents(configuration: configuration).speech
    }

    public func speechSupport() async -> SpeechSupportReport {
        await speechBackend().support()
    }

    public func diarizationStatus() async -> DiarizationAssetStatus {
        await TsumugiNativeFactory.diarizationAssetStatus()
    }

    public func installSpeech(localeIdentifier: String) async throws {
        try await TsumugiNativeFactory.installSpeechAssets(locale: Locale(identifier: localeIdentifier))
    }

    public func installDiarization() async throws {
        try await TsumugiNativeFactory.installDiarizationAssets()
    }

    public func speechProgressStream(localeIdentifier: String) -> AsyncStream<AssetInstallProgress> {
        speechBackend().assetInstallProgress(locale: Locale(identifier: localeIdentifier))
    }

    public func diarizationProgressStream() -> AsyncStream<AssetInstallProgress> {
        TsumugiNativeFactory.makeDiarizationBackend().assetInstallProgress()
    }
}

public actor Operations {
    private struct RunningOperation {
        let id: String
        let assetId: String
        var task: Task<Void, Never>?
        var state: String
        var progress: Double?
        var error: RPCErrorData?
        var responseWritten = false
        var gatedLines: [String] = []
    }

    private let out: Outbound
    private let installer: AssetInstalling
    private var operations: [String: RunningOperation] = [:]

    public init(out: Outbound, installer: AssetInstalling) {
        self.out = out
        self.installer = installer
    }

    // MARK: - Queries

    public func sourcesList() async -> RPCOutcome {
        do {
            let sources = try await TsumugiNativeFactory.listAudioSources()
            return .result(.object([
                "sources": .array(sources.map { wireAudioSource($0) }),
            ]))
        } catch {
            return .error(rpcError(from: toTsumugiError(error)))
        }
    }

    public func preflight(params: JSONValue?) async -> RPCOutcome {
        guard let config = decodeConfig(params) else {
            return .error(.invalidParams("preflight.check requires a config object"))
        }
        return .result(await preflightResult(for: config))
    }

    public func assetsStatus() async -> RPCOutcome {
        return .result(.object([
            "assets": .array(await assetStates()),
        ]))
    }

    // MARK: - Install operations

    public func install(params: JSONValue?) async -> RPCOutcome {
        guard let assetId = params?["assetId"]?.stringValue, !assetId.isEmpty else {
            return .error(.invalidParams("assets.install requires assetId"))
        }
        let parts = assetId.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else {
            return .error(.invalidParams("unknown assetId \(assetId)"))
        }
        let kind = String(parts[0])
        let identifier = String(parts[1])
        guard kind == "speech" || kind == "diarization" else {
            return .error(.invalidParams("unknown assetId \(assetId)"))
        }
        if let running = operations.values.first(where: { $0.assetId == assetId && $0.state == "running" }) {
            return .error(
                .invalidState(
                    "an install for \(assetId) is already running",
                    userAction: "cancel operation \(running.id) first"))
        }
        let operationId = UUID().uuidString
        var operation = RunningOperation(id: operationId, assetId: assetId, task: nil, state: "running")
        operations[operationId] = operation
        let isSpeech = kind == "speech"
        operation.task = Task { [weak self] in
            await self?.runInstall(
                operationId: operationId, assetId: assetId, isSpeech: isSpeech,
                identifier: identifier)
        }
        operations[operationId]?.task = operation.task
        return .result(.object([
            "operationId": .string(operationId),
            "accepted": .bool(true),
        ]))
    }

    private func runInstall(operationId: String, assetId: String, isSpeech: Bool, identifier: String) async {
        emitOperationEvent(operationId: operationId, state: "running", progress: nil, error: nil)
        let progressStream = isSpeech
            ? installer.speechProgressStream(localeIdentifier: identifier)
            : installer.diarizationProgressStream()
        let pump = Task { [weak self] in
            for await progress in progressStream {
                guard let self else { return }
                await self.reportProgress(
                    operationId: operationId, phase: progress.phase.rawValue,
                    progress: progress.progress)
                if Task.isCancelled { return }
            }
        }
        do {
            if isSpeech {
                try await installer.installSpeech(localeIdentifier: identifier)
            } else {
                try await installer.installDiarization()
            }
            pump.cancel()
            finishOperation(operationId: operationId, state: "completed", progress: 1, error: nil)
        } catch is CancellationError {
            pump.cancel()
            finishOperation(
                operationId: operationId, state: "cancelled", progress: nil,
                error: RPCErrorData(code: "cancelled", recoverable: true, userAction: "retry the install"))
        } catch {
            pump.cancel()
            let wire = rpcError(from: toTsumugiError(error))
            finishOperation(
                operationId: operationId, state: "failed", progress: nil, error: wire.data)
        }
    }

    private func reportProgress(operationId: String, phase: String, progress: Double?) async {
        guard var operation = operations[operationId], operation.state == "running" else { return }
        let clamped = progress.map { min(max($0, 0), 1) }
        let changed = operation.progress != clamped
        operation.progress = clamped
        operations[operationId] = operation
        if changed {
            emitOperationEvent(operationId: operationId, state: "running", progress: clamped, error: nil)
        }
        _ = phase
    }

    private func finishOperation(operationId: String, state: String, progress: Double?, error: RPCErrorData?) {
        guard var operation = operations[operationId] else { return }
        operation.state = state
        operation.progress = progress
        operation.error = error
        operations[operationId] = operation
        emitOperationEvent(operationId: operationId, state: state, progress: progress, error: error)
    }

    public func cancel(params: JSONValue?) async -> RPCOutcome {
        guard let operationId = params?["operationId"]?.stringValue else {
            return .error(.invalidParams("operations.cancel requires operationId"))
        }
        guard var operation = operations[operationId] else {
            return .error(.invalidParams("unknown operationId \(operationId)"))
        }
        guard operation.state == "running" else {
            return .result(.object([
                "accepted": .bool(false),
                "state": .string(operation.state),
            ]))
        }
        operation.task?.cancel()
        operation.state = "cancelled"
        operations[operationId] = operation
        emitOperationEvent(operationId: operationId, state: "cancelled", progress: nil, error: nil)
        return .result(.object([
            "accepted": .bool(true),
            "state": .string("cancelled"),
        ]))
    }

    /// Open the notification gate after the assets.install response is
    /// written (called by the dispatcher).
    public func afterResponse(method: String) async {
        guard method == "assets.install" else { return }
        for id in operations.keys.sorted() {
            guard var operation = operations[id], !operation.responseWritten else { continue }
            operation.responseWritten = true
            let gated = operation.gatedLines
            operation.gatedLines = []
            operations[id] = operation
            for line in gated {
                await enqueueOperationLine(line)
            }
        }
    }

    private func emitOperationEvent(
        operationId: String, state: String, progress: Double?, error: RPCErrorData?
    ) {
        var params: [String: JSONValue] = [
            "operationId": .string(operationId),
            "kind": .string("assetInstall"),
            "state": .string(state),
        ]
        params["progress"] = progress.map { optDouble($0) } ?? .null
        params["error"] = error?.jsonValue ?? .null
        let line = JSONValue.object([
            "jsonrpc": .string(WireEnvelope.jsonrpc),
            "method": .string("operation.event"),
            "params": JSONValue.object(params),
        ])
        .serialized()
        if let operation = operations[operationId], !operation.responseWritten {
            operations[operationId]?.gatedLines.append(line)
        } else {
            Task { await enqueueOperationLine(line) }
        }
    }

    private func enqueueOperationLine(_ line: String) async {
        if await !out.enqueueReliable(line) {
            await out.close()
        }
    }

    // MARK: - Preflight / status internals

    private func preflightResult(for config: WireSessionConfig) async -> JSONValue {
        var blockers: [JSONValue] = []
        let support = await installer.speechSupport()
        let requested = normalizeLocale(config.localeIdentifier)
        let match = support.locales.first { normalizeLocale($0.identifier) == requested }
        if match == nil {
            blockers.append(blocker(
                kind: "locale", status: "unsupported",
                message: "locale \(config.localeIdentifier) is not supported",
                userAction: "choose \(TsumugiRPC.supportedLocales.joined(separator: " or "))"))
        } else if match?.assetsInstalled != true {
            blockers.append(blocker(
                kind: "speechAssets", status: "missing",
                message: "speech assets for \(config.localeIdentifier) are not installed",
                userAction: "run assets.install for speech:\(config.localeIdentifier)"))
        }
        if config.diarization == "streaming", config.requireDiarization == true {
            let diarization = await installer.diarizationStatus()
            if !diarization.installed {
                blockers.append(blocker(
                    kind: "diarizationAssets", status: "missing",
                    message: "diarization assets are not installed and requireDiarization is set",
                    userAction: "run assets.install for the diarization model"))
            }
        }
        let diarization = await installer.diarizationStatus()
        return .object([
            "canStart": .bool(blockers.isEmpty),
            "blockers": .array(blockers),
            "assetStates": .array(await assetStates(support: support, diarization: diarization)),
            "permissionStates": .array([
                permissionState("systemAudio"), permissionState("microphone"),
                permissionState("speechRecognition"),
            ]),
        ])
    }

    private func assetStates(
        support: SpeechSupportReport? = nil, diarization: DiarizationAssetStatus? = nil
    ) async -> [JSONValue] {
        let resolvedSupport: SpeechSupportReport
        if let support {
            resolvedSupport = support
        } else {
            resolvedSupport = await installer.speechSupport()
        }
        let resolvedDiarization: DiarizationAssetStatus
        if let diarization {
            resolvedDiarization = diarization
        } else {
            resolvedDiarization = await installer.diarizationStatus()
        }
        var states: [JSONValue] = []
        for locale in TsumugiRPC.supportedLocales {
            let installed = resolvedSupport.locales.first {
                normalizeLocale($0.identifier) == normalizeLocale(locale)
            }?.assetsInstalled ?? false
            states.append(assetState(
                assetId: "speech:\(locale)", status: installed ? "ready" : "missing",
                progress: nil, detail: nil))
        }
        states.append(assetState(
            assetId: "diarization:ls-eend-dihard3",
            status: resolvedDiarization.installed ? "ready" : "missing",
            progress: nil, detail: resolvedDiarization.detail))
        return states
    }

    private func normalizeLocale(_ identifier: String) -> String {
        identifier.lowercased().replacingOccurrences(of: "_", with: "-")
    }

    private func blocker(kind: String, status: String, message: String, userAction: String?) -> JSONValue {
        .object([
            "kind": .string(kind),
            "status": .string(status),
            "message": .string(message),
            "userAction": optString(userAction),
        ])
    }

    private func assetState(assetId: String, status: String, progress: Double?, detail: String?)
        -> JSONValue
    {
        .object([
            "assetId": .string(assetId),
            "status": .string(status),
            "progress": progress.map { optDouble($0) } ?? .null,
            "detail": optString(detail),
        ])
    }

    private func permissionState(_ kind: String) -> JSONValue {
        .object(["kind": .string(kind), "status": .string("unknown")])
    }

    private func decodeConfig(_ params: JSONValue?) -> WireSessionConfig? {
        guard let configValue = params?["config"] else { return nil }
        return try? configValue.decoded(as: WireSessionConfig.self)
    }

    private func toTsumugiError(_ error: Error) -> TsumugiError {
        error as? TsumugiError
            ?? TsumugiError(code: .internalError, message: String(describing: error))
    }
}
