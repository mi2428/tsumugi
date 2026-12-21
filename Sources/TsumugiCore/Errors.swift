// Typed errors with stable machine-readable codes and typed payloads.

public struct TsumugiError: Error, Codable, Sendable, Equatable {
    public enum Code: String, Codable, Sendable, CaseIterable {
        case invalidConfiguration
        case localeUnsupported
        case assetsMissing
        case assetInstallFailed
        case assetInstallCancelled
        case capturePermissionDenied
        case captureFailed
        case captureSourceLost
        case analyzerResourceLimit
        case recognitionFailed
        case diarizationUnavailable
        case diarizationFailed
        case diarizationOverloaded
        case storageFailed
        case sessionAlreadyStarted
        case sessionNotRunning
        case internalError
    }

    public let code: Code
    public let message: String
    /// Fatal errors end the session (state.failed). Non-fatal errors are
    /// reported and the session degrades.
    public let fatal: Bool
    public let source: AudioSourceKind?
    /// Description of the underlying error, when one was captured. Never
    /// contains transcript text or audio content.
    public let underlying: String?

    public init(
        code: Code, message: String, fatal: Bool = false, source: AudioSourceKind? = nil,
        underlying: String? = nil
    ) {
        self.code = code
        self.message = message
        self.fatal = fatal
        self.source = source
        self.underlying = underlying
    }

    public static func == (lhs: TsumugiError, rhs: TsumugiError) -> Bool {
        lhs.code == rhs.code && lhs.message == rhs.message && lhs.fatal == rhs.fatal
            && lhs.source == rhs.source && lhs.underlying == rhs.underlying
    }
}

extension TsumugiError: CustomStringConvertible {
    public var description: String { "tsumugi.\(code.rawValue): \(message)" }
}

/// Warnings: session continues but the consumer should surface these.
public struct TsumugiWarningCode: RawRepresentable, Codable, Sendable, Equatable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// Captured audio contains the user's own speakers echo (no AEC).
    public static let headsetRecommended = TsumugiWarningCode(rawValue: "headset.recommended")
    /// Voice processing delivered no microphone audio (another app may hold
    /// it); the raw microphone continues without echo cancellation.
    public static let echoCancellationUnavailable = TsumugiWarningCode(
        rawValue: "echo.cancellation.unavailable")
    /// The physical microphone is live even if the meeting app is muted.
    public static let micIndependentOfAppMute = TsumugiWarningCode(
        rawValue: "mic.independent.of.app.mute")
    /// System-wide capture includes notification sounds, music, and tsumugi
    /// exclusions may not cover every helper process.
    public static let systemWideIncludesAllAudio = TsumugiWarningCode(
        rawValue: "system.wide.includes.all.audio")
    /// Bundle ID selection resolves all audio processes of the bundle; tab
    /// isolation is not guaranteed.
    public static let bundleCaptureIncludesWholeApp = TsumugiWarningCode(
        rawValue: "bundle.capture.includes.whole.app")
    /// Diarization fell back to `.remote` labels.
    public static let diarizationDegraded = TsumugiWarningCode(rawValue: "diarization.degraded")
    /// Diarization backlog exceeded the threshold; it was stopped to protect
    /// STT.
    public static let diarizationStoppedOverload = TsumugiWarningCode(
        rawValue: "diarization.stopped.overload")
    /// Ring buffer overflow; frames were dropped (never concealed).
    public static let audioOverflow = TsumugiWarningCode(rawValue: "audio.overflow")
    /// A captured source disappeared (process exit, device removal).
    public static let sourceLost = TsumugiWarningCode(rawValue: "source.lost")
    /// The capture could not follow the target (PID reuse, reconnect failed).
    public static let reconnectFailed = TsumugiWarningCode(rawValue: "reconnect.failed")
    /// Event delivery to a slow subscriber was cut; the consumer must resync.
    public static let subscriberStale = TsumugiWarningCode(rawValue: "subscriber.stale")
}
