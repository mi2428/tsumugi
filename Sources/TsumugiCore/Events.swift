// Session event envelope + payloads (SPEC section 9). schemaVersion 1.

import Foundation

public enum SessionEventType: String, Codable, Sendable, CaseIterable {
    case sessionStarted = "session.started"
    case stateChanged = "state.changed"
    case segmentUpsert = "segment.upsert"
    case segmentRemove = "segment.remove"
    case audioGap = "audio.gap"
    case sourceChanged = "source.changed"
    case warning
    case error
    case metrics
    case sessionEnded = "session.ended"
}

public enum StateChangeReason: String, Codable, Sendable {
    case prepareRequested
    case startRequested
    case stopRequested
    case fatal
    case finished
}

public struct SessionStartedPayload: Codable, Sendable, Equatable {
    public var configuration: SessionConfiguration
    /// Actually captured sources after resolution (may differ from the
    /// requested selection, e.g. resolved PIDs).
    public var actualSources: [AudioSourceInfo]
    public var startWallTime: Date

    public init(
        configuration: SessionConfiguration, actualSources: [AudioSourceInfo],
        startWallTime: Date
    ) {
        self.configuration = configuration
        self.actualSources = actualSources
        self.startWallTime = startWallTime
    }
}

public struct AudioGapPayload: Codable, Sendable, Equatable {
    public var source: AudioSourceKind
    public var streamID: UUID
    public var epoch: Int
    public var range: TimeSpan
    public var reason: String
    public var droppedFrames: Int

    public init(
        source: AudioSourceKind, streamID: UUID, epoch: Int, range: TimeSpan, reason: String,
        droppedFrames: Int
    ) {
        self.source = source
        self.streamID = streamID
        self.epoch = epoch
        self.range = range
        self.reason = reason
        self.droppedFrames = droppedFrames
    }
}

public enum SourceChangeAction: String, Codable, Sendable {
    case attached
    case detached
    case reconnected
    case formatChanged
}

public struct SourceChangedPayload: Codable, Sendable, Equatable {
    public var source: AudioSourceKind
    public var streamID: UUID
    public var action: SourceChangeAction
    public var newEpoch: Int?
    public var format: AudioFormat?
    public var detail: String?

    public init(
        source: AudioSourceKind, streamID: UUID, action: SourceChangeAction, newEpoch: Int?,
        format: AudioFormat?, detail: String?
    ) {
        self.source = source
        self.streamID = streamID
        self.action = action
        self.newEpoch = newEpoch
        self.format = format
        self.detail = detail
    }
}

public struct WarningPayload: Codable, Sendable, Equatable {
    public var code: TsumugiWarningCode
    public var message: String
    public var source: AudioSourceKind?
    /// true = the session continues without consumer action.
    public var recoverable: Bool

    public init(
        code: TsumugiWarningCode, message: String, source: AudioSourceKind?, recoverable: Bool
    ) {
        self.code = code
        self.message = message
        self.source = source
        self.recoverable = recoverable
    }
}

public struct ErrorPayload: Codable, Sendable, Equatable {
    public var code: TsumugiError.Code
    public var message: String
    public var fatal: Bool
    public var source: AudioSourceKind?
    public var underlying: String?

    public init(
        code: TsumugiError.Code, message: String, fatal: Bool, source: AudioSourceKind?,
        underlying: String?
    ) {
        self.code = code
        self.message = message
        self.fatal = fatal
        self.source = source
        self.underlying = underlying
    }
}

public struct MetricsPayload: Codable, Sendable, Equatable {
    public var queueDepth: Int?
    public var queueHighWater: Int?
    public var inputLevelDb: Double?
    public var asrLagNs: Int64?
    public var diarizationBacklogNs: Int64?
    public var droppedFramesTotal: Int64

    public init(
        queueDepth: Int?, queueHighWater: Int?, inputLevelDb: Double?, asrLagNs: Int64?,
        diarizationBacklogNs: Int64?, droppedFramesTotal: Int64
    ) {
        self.queueDepth = queueDepth
        self.queueHighWater = queueHighWater
        self.inputLevelDb = inputLevelDb
        self.asrLagNs = asrLagNs
        self.diarizationBacklogNs = diarizationBacklogNs
        self.droppedFramesTotal = droppedFramesTotal
    }
}

public enum EndReason: String, Codable, Sendable {
    case consumerStop
    case signal
    case fileEof
    case targetGone
    case fatal
}

public struct SessionEndedPayload: Codable, Sendable, Equatable {
    public var reason: EndReason
    public var durationNs: Int64
    public var finalSegmentCount: Int
    public var gapCount: Int
    /// true when the stop was not graceful (timeout, flush failure...).
    public var incomplete: Bool
    public var detail: String?

    public init(
        reason: EndReason, durationNs: Int64, finalSegmentCount: Int, gapCount: Int,
        incomplete: Bool, detail: String?
    ) {
        self.reason = reason
        self.durationNs = durationNs
        self.finalSegmentCount = finalSegmentCount
        self.gapCount = gapCount
        self.incomplete = incomplete
        self.detail = detail
    }
}

/// The event envelope. Every durable event carries schemaVersion, sessionID,
/// a monotonic sequence, the event type, the UTC emission time, and a typed
/// payload. Payloads use Codable synthesis: each case encodes as
/// `{"caseName": {fields}}` (stable since Swift 5.5; pinned by schemaVersion).
public struct SessionEvent: Codable, Sendable, Equatable {
    public static let schemaVersion: Int = 1

    public var schemaVersion: Int
    public var sessionID: UUID
    public var sequence: Int64
    public var type: SessionEventType
    /// UTC wall-clock emission time. Ordering authority is `sequence`, not
    /// this timestamp.
    public var emittedAt: Date
    public var payload: Payload

    public enum Payload: Codable, Sendable, Equatable {
        case sessionStarted(SessionStartedPayload)
        case stateChanged(SessionState, reason: StateChangeReason?)
        case segmentUpsert(TranscriptSegment)
        case segmentRemove(segmentID: UUID, revision: Int64, source: AudioSourceKind)
        case audioGap(AudioGapPayload)
        case sourceChanged(SourceChangedPayload)
        case warning(WarningPayload)
        case error(ErrorPayload)
        case metrics(MetricsPayload)
        case sessionEnded(SessionEndedPayload)
    }

    public init(
        sessionID: UUID, sequence: Int64, payload: Payload, emittedAt: Date = Date()
    ) {
        self.schemaVersion = Self.schemaVersion
        self.sessionID = sessionID
        self.sequence = sequence
        self.type = SessionEventType(from: payload)
        self.emittedAt = emittedAt
        self.payload = payload
    }
}

extension SessionEventType {
    init(from payload: SessionEvent.Payload) {
        switch payload {
        case .sessionStarted: self = .sessionStarted
        case .stateChanged: self = .stateChanged
        case .segmentUpsert: self = .segmentUpsert
        case .segmentRemove: self = .segmentRemove
        case .audioGap: self = .audioGap
        case .sourceChanged: self = .sourceChanged
        case .warning: self = .warning
        case .error: self = .error
        case .metrics: self = .metrics
        case .sessionEnded: self = .sessionEnded
        }
    }
}

extension SessionEvent {
    /// Durable events must never be dropped from a live subscriber's queue;
    /// volatile events may be coalesced/dropped under pressure (SPEC 9).
    public var isVolatile: Bool {
        switch payload {
        case .segmentUpsert(let segment): return !segment.textFinal
        case .metrics: return true
        default: return false
        }
    }
}
