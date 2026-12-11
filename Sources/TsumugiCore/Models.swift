// Public data models for tsumugi sessions. These are the library's wire
// contracts (SPEC.md section 4). Codable representations are schemaVersion 1
// and must stay stable across revisions.

import Foundation

/// Origin of the audio a segment was recognized from.
public enum AudioSourceKind: String, Codable, Sendable {
    /// Output audio of the captured remote-side processes (or system-wide).
    case remote
    /// The local user's microphone. Off unless explicitly enabled.
    case microphone
    /// Audio read from a file (development / reproduction input).
    case file
}

/// Which audio a session captures. Resolved at session start; never silently
/// switched to another target.
public enum CaptureSelection: Codable, Sendable, Equatable {
    /// Capture the output of exactly these processes (PIDs validated at start).
    case processIDs([Int32])
    /// Resolve the audio processes belonging to this bundle ID at start.
    case bundleID(String)
    /// Capture the whole system output, excluding tsumugi's own process.
    case systemWide
    /// Capture an explicit input device by UID (BlackHole, Loopback, a mic...).
    case inputDevice(uid: String)
    /// Read audio from a file. Development and reproduction only.
    case file(URL)
}

/// Speaker diarization execution mode. `.off` is the default and must perform
/// zero model initialization, inference, or downloads.
public enum DiarizationMode: String, Codable, Sendable {
    case off
    case streaming
}

/// Session lifecycle. idle -> preparing -> running -> stopping -> finished;
/// `failed` from any state on a fatal error.
public enum SessionState: String, Codable, Sendable {
    case idle
    case preparing
    case running
    case stopping
    case finished
    case failed
}

/// Half-open time range on the session timeline in integer nanoseconds
/// relative to session start (t=0). The single time representation used
/// internally and in persisted data.
public struct TimeSpan: Codable, Sendable, Equatable {
    public var startNs: Int64
    public var endNs: Int64

    public init(startNs: Int64, endNs: Int64) {
        self.startNs = startNs
        self.endNs = endNs
    }

    /// Clamped duration; never negative.
    public var durationNs: Int64 { max(0, endNs - startNs) }

    /// Half-open intersection; nil when the ranges do not overlap.
    public func intersection(with other: TimeSpan) -> TimeSpan? {
        let s = max(startNs, other.startNs)
        let e = min(endNs, other.endNs)
        return s < e ? TimeSpan(startNs: s, endNs: e) : nil
    }

    /// Fraction of this range covered by `other` in [0, 1]. Zero-duration
    /// ranges return 0.
    public func coverage(of other: TimeSpan) -> Double {
        let d = durationNs
        guard d > 0 else { return 0 }
        return Double(intersection(with: other)?.durationNs ?? 0) / Double(d)
    }
}

/// A recognized token with its own time range. Optional on segments because
/// the recognizer may not provide usable word timings (e.g. Japanese).
public struct TimedToken: Codable, Sendable, Equatable {
    public var text: String
    public var time: TimeSpan
    public var confidence: Double?

    public init(text: String, time: TimeSpan, confidence: Double? = nil) {
        self.text = text
        self.time = time
        self.confidence = confidence
    }
}

/// Speaker attribution class. Wire values are fixed (schemaVersion 1):
/// `self` is spelled `selfUser` in Swift because `self` is a keyword, but
/// encodes as `"self"`.
public enum SpeakerKind: String, Codable, Sendable {
    /// Audio from the local user's microphone. Route-derived, not verified
    /// by voiceprint.
    case selfUser = "self"
    /// Remote-side audio without (yet) a diarization label.
    case remote = "remote"
    /// Session-local anonymous speaker label(s) assigned by the diarizer.
    case identified = "identified"
    /// Diarization ran but attribution is inconclusive.
    case unknown = "unknown"
    /// Multiple speakers active over a significant part of the range.
    case overlap = "overlap"
}

/// Speaker attribution attached to a segment. Updates independently of the
/// segment text (`speakerFinal` vs `textFinal`).
public struct SpeakerAttribution: Codable, Sendable, Equatable {
    public var kind: SpeakerKind
    /// Session-local anonymous speaker labels, e.g. ["S1"]. Not real names.
    public var speakerIDs: [String]
    public var confidence: Double?
    public var displayName: String?

    public init(
        kind: SpeakerKind, speakerIDs: [String] = [], confidence: Double? = nil,
        displayName: String? = nil
    ) {
        self.kind = kind
        self.speakerIDs = speakerIDs
        self.confidence = confidence
        self.displayName = displayName
    }

    public static func selfDefault() -> SpeakerAttribution { SpeakerAttribution(kind: .selfUser) }
    public static func remoteDefault() -> SpeakerAttribution { SpeakerAttribution(kind: .remote) }
}

/// One transcript entry. `revision` increases monotonically per segment id;
/// upserts with an equal or older revision are idempotent no-ops.
public struct TranscriptSegment: Identifiable, Codable, Sendable, Equatable {
    public var id: UUID
    public var revision: Int64
    public var sessionID: UUID
    public var source: AudioSourceKind
    public var streamID: UUID
    /// Increments when the audio path for this stream reconnects (gap, device
    /// change). Recorded per SPEC 4 so consumers can detect discontinuities.
    public var streamEpoch: Int
    public var time: TimeSpan
    public var locale: String
    public var text: String
    public var words: [TimedToken]?
    public var speaker: SpeakerAttribution
    public var textFinal: Bool
    public var speakerFinal: Bool

    public init(
        id: UUID = UUID(),
        revision: Int64 = 0,
        sessionID: UUID,
        source: AudioSourceKind,
        streamID: UUID,
        streamEpoch: Int = 0,
        time: TimeSpan,
        locale: String,
        text: String,
        words: [TimedToken]? = nil,
        speaker: SpeakerAttribution,
        textFinal: Bool,
        speakerFinal: Bool = false
    ) {
        self.id = id
        self.revision = revision
        self.sessionID = sessionID
        self.source = source
        self.streamID = streamID
        self.streamEpoch = streamEpoch
        self.time = time
        self.locale = locale
        self.text = text
        self.words = words
        self.speaker = speaker
        self.textFinal = textFinal
        self.speakerFinal = speakerFinal
    }
}

/// Where the journal is written. Default persists under
/// `~/Library/Application Support/Tsumugi/Sessions/`.
public struct StoragePolicy: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable {
        /// Journal + exports on disk (default).
        case journal
        /// No transcript text persisted anywhere by the library. Events are
        /// still delivered in-memory.
        case memoryOnly
    }
    public var mode: Mode
    /// Override the default parent directory. Existing sessions are never
    /// overwritten.
    public var parentDirectory: URL?
    /// Persist volatile (partial) segments to the journal. Off by default;
    /// live subscribers always receive partials regardless.
    public var persistPartials: Bool

    public init(mode: Mode = .journal, parentDirectory: URL? = nil, persistPartials: Bool = false) {
        self.mode = mode
        self.parentDirectory = parentDirectory
        self.persistPartials = persistPartials
    }

    /// Explicit no-storage policy (SPEC 12: memory operation only).
    public static let memoryOnly = StoragePolicy(mode: .memoryOnly)
}

/// Full session configuration supplied by the consumer before prepare().
public struct SessionConfiguration: Codable, Sendable, Equatable {
    /// BCP-47 locale of the session, e.g. "ja-JP" or "en-US". One locale per
    /// session; changing locale ends the current session first.
    public var localeIdentifier: String
    public var remote: CaptureSelection
    /// nil (default) = microphone disabled.
    public var microphoneDeviceUID: String?
    public var diarization: DiarizationMode
    /// When true, diarization failure is fatal instead of degrading to
    /// `.remote`. Default false.
    public var requireDiarization: Bool
    public var storage: StoragePolicy
    /// Consumer-chosen unique session id. Must differ per session.
    public var sessionID: UUID

    public init(
        localeIdentifier: String,
        remote: CaptureSelection,
        microphoneDeviceUID: String? = nil,
        diarization: DiarizationMode = .off,
        requireDiarization: Bool = false,
        storage: StoragePolicy = StoragePolicy(),
        sessionID: UUID = UUID()
    ) {
        self.localeIdentifier = localeIdentifier
        self.remote = remote
        self.microphoneDeviceUID = microphoneDeviceUID
        self.diarization = diarization
        self.requireDiarization = requireDiarization
        self.storage = storage
        self.sessionID = sessionID
    }
}
