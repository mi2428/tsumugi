// Wire projection DTOs (SPEC_TUI 4, protocol/v1/schemas/wire.schema.json).
// Core Codable synthesis emits case-keyed payloads; the wire contract needs
// flat payloads with dotted event type strings, camelCase fields, Int64
// nanosecond times, and null-able dBFS. These types are the single mapping
// layer between Core types and the frozen wire schema.

import Foundation
import TsumugiCore

// MARK: - Envelope helpers

public enum WireEnvelope {
    public static let jsonrpc = "2.0"
}

func optDouble(_ value: Double?) -> JSONValue {
    guard let value, value.isFinite else { return .null }
    return .double(value)
}

func optString(_ value: String?) -> JSONValue {
    guard let value else { return .null }
    return .string(value)
}

func wireUUID(_ uuid: UUID) -> JSONValue {
    .string(uuid.uuidString.lowercased())
}

func timeSpanJSON(_ span: TsumugiCore.TimeSpan) -> JSONValue {
    .object([
        "startNs": .int(span.startNs),
        "endNs": .int(span.endNs),
    ])
}

/// RFC3339 UTC without sub-second precision, matching the fixtures.
public func rfc3339(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.string(from: date)
}

// MARK: - Capture selection / session config

public enum WireCaptureSelection: Codable, Sendable, Equatable {
    case bundleID(String)
    case processIDs([Int32])
    case systemWide
    case inputDevice(uid: String)
    case file(path: String, pace: String)

    private enum CodingKeys: String, CodingKey {
        case kind, bundleID, processIDs, uid, path, pace
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "bundleID":
            self = .bundleID(try container.decode(String.self, forKey: .bundleID))
        case "processIDs":
            self = .processIDs(try container.decode([Int32].self, forKey: .processIDs))
        case "systemWide":
            self = .systemWide
        case "inputDevice":
            self = .inputDevice(uid: try container.decode(String.self, forKey: .uid))
        case "file":
            let path = try container.decode(String.self, forKey: .path)
            let pace = try container.decodeIfPresent(String.self, forKey: .pace) ?? "realtime"
            guard pace == "realtime" || pace == "asFastAsPossible" else {
                throw DecodingError.dataCorruptedError(
                    forKey: .pace, in: container,
                    debugDescription: "pace must be realtime or asFastAsPossible")
            }
            self = .file(path: path, pace: pace)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: container, debugDescription: "unknown capture kind")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .bundleID(let bundleID):
            try container.encode("bundleID", forKey: .kind)
            try container.encode(bundleID, forKey: .bundleID)
        case .processIDs(let ids):
            try container.encode("processIDs", forKey: .kind)
            try container.encode(ids, forKey: .processIDs)
        case .systemWide:
            try container.encode("systemWide", forKey: .kind)
        case .inputDevice(let uid):
            try container.encode("inputDevice", forKey: .kind)
            try container.encode(uid, forKey: .uid)
        case .file(let path, let pace):
            try container.encode("file", forKey: .kind)
            try container.encode(path, forKey: .path)
            try container.encode(pace, forKey: .pace)
        }
    }

    public var jsonValue: JSONValue {
        switch self {
        case .bundleID(let bundleID):
            return .object(["kind": .string("bundleID"), "bundleID": .string(bundleID)])
        case .processIDs(let ids):
            return .object([
                "kind": .string("processIDs"),
                "processIDs": .array(ids.map { .int(Int64($0)) }),
            ])
        case .systemWide:
            return .object(["kind": .string("systemWide")])
        case .inputDevice(let uid):
            return .object(["kind": .string("inputDevice"), "uid": .string(uid)])
        case .file(let path, let pace):
            return .object([
                "kind": .string("file"), "path": .string(path), "pace": .string(pace),
            ])
        }
    }
}

public struct WireSessionConfig: Codable, Sendable, Equatable {
    public struct Storage: Codable, Sendable, Equatable {
        public var enabled: Bool
        public init(enabled: Bool) { self.enabled = enabled }
    }

    public var localeIdentifier: String
    public var remote: WireCaptureSelection
    public var microphoneDeviceUID: String?
    public var diarization: String
    public var requireDiarization: Bool?
    public var storage: Storage

    public init(
        localeIdentifier: String, remote: WireCaptureSelection, microphoneDeviceUID: String?,
        diarization: String, requireDiarization: Bool?, storage: Storage
    ) {
        self.localeIdentifier = localeIdentifier
        self.remote = remote
        self.microphoneDeviceUID = microphoneDeviceUID
        self.diarization = diarization
        self.requireDiarization = requireDiarization
        self.storage = storage
    }

    public var jsonValue: JSONValue {
        .object([
            "localeIdentifier": .string(localeIdentifier),
            "remote": remote.jsonValue,
            "microphoneDeviceUID": optString(microphoneDeviceUID),
            "diarization": .string(diarization),
            "requireDiarization": .bool(requireDiarization ?? false),
            "storage": .object(["enabled": .bool(storage.enabled)]),
        ])
    }
}

/// Core -> wire. Lossless structural mapping (never re-decodes JSON).
public func wireConfig(from configuration: TsumugiCore.SessionConfiguration) -> WireSessionConfig {
    let remote: WireCaptureSelection
    switch configuration.remote {
    case .bundleID(let bundleID): remote = .bundleID(bundleID)
    case .processIDs(let ids): remote = .processIDs(ids)
    case .systemWide: remote = .systemWide
    case .inputDevice(let uid): remote = .inputDevice(uid: uid)
    case .file(let url): remote = .file(path: url.path, pace: "realtime")
    }
    return WireSessionConfig(
        localeIdentifier: configuration.localeIdentifier,
        remote: remote,
        microphoneDeviceUID: configuration.microphoneDeviceUID,
        diarization: configuration.diarization.rawValue,
        requireDiarization: configuration.requireDiarization,
        storage: .init(enabled: configuration.storage.mode == .journal))
}

/// Wire -> Core. `pace` asFastAsPossible is clamped to realtime: the frozen
/// Package.swift wiring gives TsumugiRPC no dependency on TsumugiAudio, so
/// the FileAudioCapture.Pace type is unreachable here (documented deviation).
public func coreCaptureSelection(_ wire: WireCaptureSelection) -> TsumugiCore.CaptureSelection {
    switch wire {
    case .bundleID(let bundleID): return .bundleID(bundleID)
    case .processIDs(let ids): return .processIDs(ids)
    case .systemWide: return .systemWide
    case .inputDevice(let uid): return .inputDevice(uid: uid)
    case .file(let path, _): return .file(URL(fileURLWithPath: path))
    }
}

// MARK: - Sources

public func wireAudioSource(_ source: TsumugiCore.AudioSourceInfo) -> JSONValue {
    let kind: String
    switch source.kind {
    case .outputProcess: kind = "application"
    case .inputDevice: kind = "inputDevice"
    case .file: kind = "file"
    }
    return .object([
        "id": .string(source.id),
        "kind": .string(kind),
        "pid": source.pid.map { .int(Int64($0)) } ?? .null,
        "bundleID": optString(source.bundleID),
        "displayName": optString(source.name),
        "deviceUID": optString(source.uid),
    ])
}

// MARK: - Segments

public func wireSegment(_ segment: TsumugiCore.TranscriptSegment) -> JSONValue {
    .object([
        "id": wireUUID(segment.id),
        "revision": .int(segment.revision),
        "sessionID": wireUUID(segment.sessionID),
        "source": .string(segment.source.rawValue),
        "streamID": wireUUID(segment.streamID),
        "streamEpoch": .int(Int64(segment.streamEpoch)),
        "time": timeSpanJSON(segment.time),
        "locale": .string(segment.locale),
        "text": .string(segment.text),
        "words": segment.words.map { words in
            .array(words.map { token in
                .object([
                    "text": .string(token.text),
                    "time": timeSpanJSON(token.time),
                    "confidence": optDouble(token.confidence),
                ])
            })
        } ?? .null,
        "speaker": .object([
            "kind": .string(segment.speaker.kind.rawValue),
            "speakerIDs": .array(segment.speaker.speakerIDs.map { .string($0) }),
            "confidence": optDouble(segment.speaker.confidence),
            "displayName": optString(segment.speaker.displayName),
        ]),
        "textFinal": .bool(segment.textFinal),
        "speakerFinal": .bool(segment.speakerFinal),
    ])
}

// MARK: - Event projection

public enum WireEventProjection {
    /// Flat payload discriminated by the returned dotted event type string.
    public static func payload(
        _ event: TsumugiCore.SessionEvent,
        configurationOverride: WireSessionConfig? = nil
    ) -> (type: String, payload: JSONValue) {
        switch event.payload {
        case .sessionStarted(let started):
            return (
                "session.started",
                .object([
                    "actualSources": .array(started.actualSources.map { wireAudioSource($0) }),
                    "startWallTime": .string(rfc3339(started.startWallTime)),
                    // Echo the accepted wire config (file pace included);
                    // Core's SessionConfiguration has no pace field.
                    "configuration": (configurationOverride
                        ?? wireConfig(from: started.configuration)).jsonValue,
                ])
            )
        case .stateChanged(let state, let reason):
            var object: [String: JSONValue] = ["state": .string(state.rawValue)]
            object["reason"] = reason.map { .string($0.rawValue) } ?? .null
            return ("state.changed", .object(object))
        case .segmentUpsert(let segment):
            return ("segment.upsert", wireSegment(segment))
        case .segmentRemove(let segmentID, let revision, let source):
            return (
                "segment.remove",
                .object([
                    "id": wireUUID(segmentID),
                    "revision": .int(revision),
                    "source": .string(source.rawValue),
                ])
            )
        case .audioGap(let gap):
            return (
                "audio.gap",
                .object([
                    "source": .string(gap.source.rawValue),
                    "streamID": wireUUID(gap.streamID),
                    "epoch": .int(Int64(gap.epoch)),
                    "range": timeSpanJSON(gap.range),
                    "reason": .string(gap.reason),
                    "droppedFrames": .int(Int64(gap.droppedFrames)),
                ])
            )
        case .sourceChanged(let change):
            var format: JSONValue = .null
            if let changeFormat = change.format {
                format = .object([
                    "sampleRate": optDouble(changeFormat.sampleRate),
                    "channelCount": .int(Int64(changeFormat.channelCount)),
                ])
            }
            return (
                "source.changed",
                .object([
                    "source": .string(change.source.rawValue),
                    "streamID": wireUUID(change.streamID),
                    "action": .string(change.action.rawValue),
                    "newEpoch": change.newEpoch.map { .int(Int64($0)) } ?? .null,
                    "format": format,
                    "detail": optString(change.detail),
                ])
            )
        case .warning(let warning):
            return (
                "warning",
                .object([
                    "code": .string(warning.code.rawValue),
                    "message": .string(warning.message),
                    "source": optString(warning.source?.rawValue),
                    "recoverable": .bool(warning.recoverable),
                ])
            )
        case .error(let error):
            return (
                "error",
                .object([
                    "code": .string(error.code.rawValue),
                    "message": .string(error.message),
                    "fatal": .bool(error.fatal),
                    "source": optString(error.source?.rawValue),
                    "underlying": optString(error.underlying),
                ])
            )
        case .metrics(let metrics):
            return (
                "metrics",
                .object([
                    "queueDepth": metrics.queueDepth.map { .int(Int64($0)) } ?? .null,
                    "queueHighWater": metrics.queueHighWater.map { .int(Int64($0)) } ?? .null,
                    "inputLevelDb": optDouble(metrics.inputLevelDb),
                    "asrLagNs": metrics.asrLagNs.map { .int($0) } ?? .null,
                    "diarizationBacklogNs": metrics.diarizationBacklogNs.map { .int($0) } ?? .null,
                    "droppedFramesTotal": .int(metrics.droppedFramesTotal),
                ])
            )
        case .sessionEnded(let ended):
            return (
                "session.ended",
                .object([
                    "reason": .string(ended.reason.rawValue),
                    "durationNs": .int(ended.durationNs),
                    "finalSegmentCount": .int(Int64(ended.finalSegmentCount)),
                    "gapCount": .int(Int64(ended.gapCount)),
                    "incomplete": .bool(ended.incomplete),
                    "detail": optString(ended.detail),
                ])
            )
        }
    }

    /// `session.event` params object: {generation, deliverySequence, event}.
    public static func envelope(
        _ event: TsumugiCore.SessionEvent, generation: Int, deliverySequence: Int,
        configurationOverride: WireSessionConfig? = nil
    ) -> JSONValue {
        let (type, payload) = payload(event, configurationOverride: configurationOverride)
        return .object([
            "generation": .int(Int64(generation)),
            "deliverySequence": .int(Int64(deliverySequence)),
            "event": .object([
                "schemaVersion": .int(1),
                "sessionID": wireUUID(event.sessionID),
                "sequence": .int(event.sequence),
                "type": .string(type),
                "emittedAt": .string(rfc3339(event.emittedAt)),
                "payload": payload,
            ]),
        ])
    }

    public static func notificationLine(
        _ event: TsumugiCore.SessionEvent, generation: Int, deliverySequence: Int,
        configurationOverride: WireSessionConfig? = nil
    ) -> String {
        let params = envelope(
            event, generation: generation, deliverySequence: deliverySequence,
            configurationOverride: configurationOverride)
        return JSONValue.object([
            "jsonrpc": .string(WireEnvelope.jsonrpc),
            "method": .string("session.event"),
            "params": params,
        ])
        .serialized()
    }
}

// MARK: - Telemetry

public func wireTelemetryAudio(
    sessionID: UUID, reading: TsumugiCore.AudioLevelReading
) -> JSONValue {
    .object([
        "sessionId": .string(sessionID.uuidString),
        "streamId": wireUUID(reading.streamID),
        "source": .string(reading.source.rawValue),
        "atNs": .int(reading.atNs),
        "rmsDbfs": optDouble(reading.rmsDbfs),
        "peakDbfs": optDouble(reading.peakDbfs),
    ])
}

public func wireTelemetrySpectrum(
    sessionID: UUID, reading: TsumugiCore.SpectrumReading
) -> JSONValue {
    .object([
        "sessionId": .string(sessionID.uuidString),
        "streamId": wireUUID(reading.streamID),
        "source": .string(reading.source.rawValue),
        "atNs": .int(reading.atNs),
        "bins": .array(reading.bins.map { .double($0) }),
    ])
}

public struct WireTelemetryMetrics: Sendable, Equatable {
    public var sessionID: UUID
    public var cpuPercent: Double?
    public var rssBytes: Int64?
    public var asrLagMs: Double?
    public var gapCount: Int?
    public var diarizationState: String?
    public var queueHighWater: Int?

    public init(
        sessionID: UUID, cpuPercent: Double?, rssBytes: Int64?, asrLagMs: Double?,
        gapCount: Int?, diarizationState: String?, queueHighWater: Int?
    ) {
        self.sessionID = sessionID
        self.cpuPercent = cpuPercent
        self.rssBytes = rssBytes
        self.asrLagMs = asrLagMs
        self.gapCount = gapCount
        self.diarizationState = diarizationState
        self.queueHighWater = queueHighWater
    }

    public var jsonValue: JSONValue {
        .object([
            "sessionId": .string(sessionID.uuidString),
            "cpuPercent": optDouble(cpuPercent),
            "rssBytes": rssBytes.map { .int($0) } ?? .null,
            "asrLagMs": optDouble(asrLagMs),
            "gapCount": gapCount.map { .int(Int64($0)) } ?? .null,
            "diarizationState": optString(diarizationState),
            "queueHighWater": queueHighWater.map { .int(Int64($0)) } ?? .null,
        ])
    }

    public var notificationLine: String {
        JSONValue.object([
            "jsonrpc": .string(WireEnvelope.jsonrpc),
            "method": .string("telemetry.metrics"),
            "params": jsonValue,
        ])
        .serialized()
    }
}

// MARK: - Results

public func wireInitializeResult(
    workerVersion: String, supportedLocales: [String]
) -> JSONValue {
    .object([
        "protocolVersion": .int(1),
        "workerVersion": .string(workerVersion),
        "coreSchemaVersion": .int(1),
        "mock": .bool(false),
        "capabilities": .object([
            "locales": .array(supportedLocales.map { .string($0) }),
            "diarization": .bool(true),
            "microphone": .bool(true),
            "audioLevels": .bool(true),
            "spectrum": .bool(true),
        ]),
    ])
}
