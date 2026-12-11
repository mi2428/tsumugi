// Request dispatch + the single serialization point for all stdout traffic
// (SPEC_TUI 4.4). The Outbound actor separates a bounded reliable FIFO
// (256 frames / 8 MiB; durable frames are never silently dropped) from
// volatile latest-value slots (telemetry). The dedicated writer task drains
// both; queue overflow or a stdout stall is a controlled disconnect.

import Foundation
import TsumugiCore

// MARK: - Outbound queue

public actor Outbound {
    public static let maxReliableFrames = 256
    public static let maxReliableBytes = 8 << 20

    private var queue: [String] = []
    private var queueBytes = 0
    private var slots: [String: String] = [:]
    private var closed = false
    private var overflowed = false
    private var waiter: CheckedContinuation<Void, Never>?

    public init() {}

    public var isClosed: Bool { closed }
    public var hasOverflowed: Bool { overflowed }
    public var pendingReliableCount: Int { queue.count }

    /// Enqueue a never-drop frame. Returns false on overflow; the caller
    /// must treat the connection as failed (SPEC_TUI 4.4: no silent loss).
    @discardableResult
    public func enqueueReliable(_ line: String) -> Bool {
        guard !closed else { return true }
        let lineBytes = line.utf8.count + 1
        if queue.count >= Self.maxReliableFrames || queueBytes + lineBytes > Self.maxReliableBytes {
            overflowed = true
            wake()
            return false
        }
        queue.append(line)
        queueBytes += lineBytes
        wake()
        return true
    }

    /// Replace the latest volatile frame for a channel key
    /// (e.g. "audio:remote", "metrics"). At most one frame per key is held.
    public func setVolatile(key: String, _ line: String) {
        guard !closed else { return }
        slots[key] = line
        wake()
    }

    public func drainVolatile() -> [String] {
        let lines = Array(slots.values)
        slots.removeAll(keepingCapacity: true)
        return lines
    }

    public func popReliable() -> String? {
        guard !queue.isEmpty else { return nil }
        let line = queue.removeFirst()
        queueBytes -= line.utf8.count + 1
        return line
    }

    /// Suspend the writer until new work arrives (every state change wakes).
    public func waitForWork() async {
        if !queue.isEmpty || !slots.isEmpty || closed { return }
        await withCheckedContinuation { waiter = $0 }
    }

    public func close() {
        closed = true
        wake()
    }

    private func wake() {
        guard let pending = waiter else { return }
        waiter = nil
        pending.resume()
    }
}

/// The dedicated writer loop. Returns false when the sink failed or the
/// reliable queue overflowed (controlled disconnect already closed `out`).
public func runWriter(out: Outbound, sink: LineSink) async -> Bool {
    while true {
        for line in await out.drainVolatile() {
            guard sink.write(line) else {
                await out.close()
                return false
            }
        }
        if let line = await out.popReliable() {
            guard sink.write(line) else {
                await out.close()
                return false
            }
            continue
        }
        if await out.hasOverflowed {
            await out.close()
            return false
        }
        if await out.isClosed {
            return true
        }
        await out.waitForWork()
    }
}

// MARK: - RPC errors (SPEC_TUI 4.5)

public struct RPCErrorData: Sendable, Equatable {
    public var code: String
    public var recoverable: Bool
    public var userAction: String?
    public var details: JSONValue?

    public init(code: String, recoverable: Bool, userAction: String? = nil, details: JSONValue? = nil) {
        self.code = code
        self.recoverable = recoverable
        self.userAction = userAction
        self.details = details
    }

    public var jsonValue: JSONValue {
        .object([
            "code": .string(code),
            "recoverable": .bool(recoverable),
            "userAction": optString(userAction),
            "details": details ?? .null,
        ])
    }
}

public struct RPCError: Sendable, Equatable, Error {
    public var code: Int
    public var message: String
    public var data: RPCErrorData?

    public init(code: Int, message: String, data: RPCErrorData? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = [
            "code": .int(Int64(code)),
            "message": .string(message),
        ]
        object["data"] = data?.jsonValue ?? .null
        return .object(object)
    }

    public static func parseError() -> RPCError {
        RPCError(code: -32700, message: "parse error")
    }

    public static func invalidRequest(_ message: String = "invalid request") -> RPCError {
        RPCError(
            code: -32600, message: message,
            data: RPCErrorData(code: "invalidParams", recoverable: false))
    }

    public static func methodNotFound() -> RPCError {
        RPCError(
            code: -32601, message: "method not found",
            data: RPCErrorData(code: "internal", recoverable: false))
    }

    public static func invalidParams(_ message: String, userAction: String? = nil) -> RPCError {
        RPCError(
            code: -32602, message: message,
            data: RPCErrorData(code: "invalidParams", recoverable: true, userAction: userAction))
    }

    public static func internalError(_ message: String) -> RPCError {
        RPCError(
            code: -32603, message: message,
            data: RPCErrorData(code: "internal", recoverable: false))
    }

    public static func incompatibleProtocol(_ version: Int64) -> RPCError {
        RPCError(
            code: -32001, message: "incompatible protocol version \(version)",
            data: RPCErrorData(
                code: "incompatibleProtocol", recoverable: false,
                userAction: "use protocolVersion 1"))
    }

    public static func invalidState(_ message: String, userAction: String? = nil) -> RPCError {
        RPCError(
            code: -32002, message: message,
            data: RPCErrorData(code: "invalidState", recoverable: true, userAction: userAction))
    }
}

/// TsumugiError -> wire error mapping (SPEC_TUI 4.5; recorded in the plan's
/// ADR notes). Unknown codes surface as internal errors, never hidden.
public func rpcError(from error: TsumugiError) -> RPCError {
    func wire(_ code: Int, _ dataCode: String, _ recoverable: Bool, _ userAction: String?) -> RPCError {
        RPCError(
            code: code, message: error.message,
            data: RPCErrorData(
                code: dataCode, recoverable: recoverable, userAction: userAction,
                details: .object(["tsumugiCode": .string(error.code.rawValue)])))
    }
    switch error.code {
    case .invalidConfiguration:
        return wire(-32602, "invalidParams", true, "check the session configuration")
    case .localeUnsupported:
        return wire(-32602, "invalidParams", true, "choose ja-JP or en-US")
    case .assetsMissing, .assetInstallFailed:
        return wire(-32004, "assetRequired", true, "install the required assets first")
    case .assetInstallCancelled:
        return wire(-32009, "cancelled", true, "retry the install")
    case .capturePermissionDenied:
        return wire(
            -32003, "permissionRequired", false, "grant the permission in System Settings")
    case .captureFailed, .captureSourceLost:
        return wire(-32005, "sourceUnavailable", true, "pick another capture source")
    case .analyzerResourceLimit, .diarizationOverloaded:
        return wire(-32008, "backpressure", true, "retry after the system load decreases")
    case .recognitionFailed:
        return wire(-32603, "internal", true, nil)
    case .diarizationUnavailable, .diarizationFailed:
        return wire(-32006, "unsupportedCapability", true, nil)
    case .storageFailed:
        return wire(-32007, "storageFailure", false, "check disk space and permissions")
    case .sessionAlreadyStarted:
        return wire(-32002, "invalidState", true, "stop the active session first")
    case .sessionNotRunning:
        return wire(-32002, "invalidState", true, nil)
    case .internalError:
        return wire(-32603, "internal", false, nil)
    }
}

// MARK: - Dispatcher

public enum RPCOutcome: Sendable {
    case result(JSONValue)
    case error(RPCError)
}

public actor Dispatcher {
    public static let maxInflight = 32

    private let out: Outbound
    private let bridge: SessionBridge
    private let operations: Operations
    private var initialized = false
    private var inflight: Set<String> = []

    public init(out: Outbound, bridge: SessionBridge, operations: Operations) {
        self.out = out
        self.bridge = bridge
        self.operations = operations
    }

    public func handleLine(_ line: String) async {
        guard let value = JSONValue.parse(line) else {
            await respond(id: .null, .error(.parseError()))
            return
        }
        guard let frame = value.objectValue else {
            await respond(
                id: .null, .error(.invalidRequest("batch and non-object frames are not supported")))
            return
        }
        guard frame["jsonrpc"]?.stringValue == WireEnvelope.jsonrpc else {
            await respond(id: .null, .error(.invalidRequest("jsonrpc must be \"2.0\"")))
            return
        }
        let id = frame["id"]
        guard let method = frame["method"]?.stringValue else {
            await respond(id: id ?? .null, .error(.invalidRequest("missing method")))
            return
        }
        guard let id else {
            // v1 defines no client -> worker notifications; ignore them.
            return
        }
        guard let idString = id.stringValue, (1...64).contains(idString.count) else {
            await respond(id: .null, .error(.invalidRequest("request id must be a string")))
            return
        }
        guard inflight.insert(idString).inserted else {
            await respond(
                id: id, .error(.invalidRequest("duplicate in-flight request id \(idString)")))
            return
        }
        defer { inflight.remove(idString) }
        guard inflight.count <= Self.maxInflight else {
            await respond(
                id: id,
                .error(.invalidState("too many concurrent requests", userAction: "retry later")))
            return
        }
        let params = frame["params"]

        let outcome: RPCOutcome
        switch method {
        case "initialize":
            outcome = await handleInitialize(params)
        case "worker.shutdown":
            outcome = await bridge.requestShutdown()
        case "sources.list", "preflight.check", "assets.status", "assets.install",
            "operations.cancel", "session.start", "session.stop", "session.snapshot",
            "session.export":
            guard initialized else {
                outcome = .error(
                    .invalidState("not initialized", userAction: "send initialize first"))
                break
            }
            switch method {
            case "sources.list":
                outcome = await operations.sourcesList()
            case "preflight.check":
                outcome = await operations.preflight(params: params)
            case "assets.status":
                outcome = await operations.assetsStatus()
            case "assets.install":
                outcome = await operations.install(params: params)
            case "operations.cancel":
                outcome = await operations.cancel(params: params)
            case "session.start":
                outcome = await bridge.startSession(params: params)
            case "session.stop":
                outcome = await bridge.stopSession(params: params)
            case "session.snapshot":
                outcome = await bridge.snapshotSession(params: params)
            case "session.export":
                outcome = await bridge.exportSession(params: params)
            default:
                outcome = .error(.methodNotFound())
            }
        default:
            outcome = .error(.methodNotFound())
        }
        await respond(id: id, outcome)
        await bridge.afterResponse(method: method)
        await operations.afterResponse(method: method)
    }

    private func handleInitialize(_ params: JSONValue?) async -> RPCOutcome {
        guard let paramsObject = params?.objectValue,
            let version = paramsObject["protocolVersion"]?.intValue
        else {
            return .error(.invalidParams("initialize requires protocolVersion and client"))
        }
        guard version == TsumugiRPC.protocolVersion else {
            return .error(.incompatibleProtocol(version))
        }
        initialized = true
        return .result(
            wireInitializeResult(
                workerVersion: TsumugiRPC.workerVersion,
                supportedLocales: TsumugiRPC.supportedLocales))
    }

    private func respond(id: JSONValue, _ outcome: RPCOutcome) async {
        let frame: JSONValue
        switch outcome {
        case .result(let result):
            frame = .object([
                "jsonrpc": .string(WireEnvelope.jsonrpc),
                "id": id,
                "result": result,
            ])
        case .error(let error):
            frame = .object([
                "jsonrpc": .string(WireEnvelope.jsonrpc),
                "id": id,
                "error": error.jsonValue,
            ])
        }
        if await !out.enqueueReliable(frame.serialized()) {
            await out.close()
        }
    }
}
