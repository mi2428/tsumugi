// Owns one Tsumugi session and projects it into GUI state. The model is the
// only MainActor surface the views see; all library work stays on the Session
// actor and its event stream.

import AppKit
import Foundation
import Observation
import TsumugiAppleSpeech
import TsumugiAudio
import TsumugiCore
import TsumugiNative

@MainActor
@Observable
public final class ShiinaAppModel {
    public let options: LaunchOptions

    public var filter: AudioSourceKind? {
        didSet { rebuildRows() }
    }
    public var selectedSpectrumSource: AudioSourceKind = .remote
    public var selectedSegmentID: UUID?

    public internal(set) var configuration: SessionConfiguration
    public internal(set) var sessionID: UUID?
    public internal(set) var state: SessionState = .idle
    public internal(set) var rows: [TranscriptRow] = []
    public internal(set) var segmentsTotal = 0
    public internal(set) var transcriptRevision: UInt64 = 0
    public internal(set) var audio = AudioTelemetryStore()
    public internal(set) var startedAt: Date?
    public internal(set) var endedDurationNs: Int64?
    public internal(set) var now = Date()
    public internal(set) var metrics: MetricsPayload?
    public internal(set) var gapCount = 0
    public internal(set) var warnings: [String] = []
    public internal(set) var errorMessage: String?
    public internal(set) var errorCode: TsumugiError.Code?
    public internal(set) var needsAssets = false
    public internal(set) var assetProgress: Double?
    public internal(set) var isInstallingAssets = false
    public internal(set) var isBusy = false
    public internal(set) var actualSources: [AudioSourceInfo] = []
    public internal(set) var diarizationActive = false
    public internal(set) var droppedFramesTotal: Int64 = 0
    public internal(set) var audioFormats: [AudioSourceKind: AudioFormat] = [:]

    var session: Session?
    var transcript = TranscriptStore()
    var eventTask: Task<Void, Never>?
    var pollTask: Task<Void, Never>?
    var lastSequence: Int64 = 0
    var isShuttingDown = false
    var errorDismissed = false

    public init(options: LaunchOptions) {
        self.options = options
        self.configuration = options.makeConfiguration()
        self.sessionID = configuration.sessionID
        self.selectedSpectrumSource = Self.primarySource(for: configuration.remote)
        if let parseError = options.parseError {
            self.errorMessage = parseError
            self.errorCode = nil
            self.state = .failed
        }
    }

    // MARK: - Derived view state

    public var primaryAudioSource: AudioSourceKind {
        Self.primarySource(for: configuration.remote)
    }

    public var primaryAudioLabel: String {
        switch configuration.remote {
        case .systemWide: return "SYSTEM"
        case .bundleID: return "APP"
        case .processIDs: return "PIDS"
        case .inputDevice: return "DEVICE"
        case .file: return "FILE"
        }
    }

    public var spectrumSources: [AudioSourceKind] {
        var sources: [AudioSourceKind] = [primaryAudioSource, .microphone]
        if primaryAudioSource != .file, audio.spectra[.file] != nil {
            sources.append(.file)
        }
        return sources
    }

    public var filterSources: [AudioSourceKind] {
        var sources: [AudioSourceKind] = [primaryAudioSource, .microphone]
        if sources.contains(.file) == false, audio.spectra[.file] != nil {
            sources.append(.file)
        }
        return sources
    }

    public var routeLabel: String {
        switch configuration.remote {
        case .systemWide:
            return "SYSTEM AUDIO"
        case .bundleID(let bundleID):
            return "APP \(bundleID)"
        case .processIDs(let pids):
            return "PIDS \(pids.map(String.init).joined(separator: ","))"
        case .inputDevice(let uid):
            return "DEVICE \(uid)"
        case .file(let url):
            return "FILE \(url.lastPathComponent)"
        }
    }

    public var micLabel: String {
        options.microphoneDeviceUID == nil ? "NO MIC" : "MIC"
    }

    public var diarizationLabel: String {
        options.diarization == .streaming ? "DIAR" : "NO DIAR"
    }

    public var isLive: Bool { state == .running }

    public var needsGracefulShutdown: Bool { session != nil }

    public var canStart: Bool {
        session == nil && !isBusy && !isInstallingAssets
    }

    public var canStop: Bool {
        guard !isBusy, !isShuttingDown else { return false }
        return state == .running || state == .preparing || state == .stopping
    }

    public var hasErrorCard: Bool {
        guard errorMessage != nil, !errorDismissed else { return false }
        return state == .failed || needsAssets || showsPrivacyButton
    }

    public var setupTitle: String {
        if needsAssets { return "SPEECH ASSETS REQUIRED" }
        if showsPrivacyButton { return "PERMISSION REQUIRED" }
        return "SESSION ERROR"
    }

    public var setupHint: String? {
        if needsAssets {
            return
                "Install the on-device speech assets for \(options.localeIdentifier), then retry."
        }
        switch errorCode {
        case .capturePermissionDenied:
            return
                "Grant Screen & System Audio Recording, then restart the app. macOS may require a relaunch."
        case .recognitionFailed:
            return "Grant Speech Recognition, then retry."
        case .captureFailed where options.microphoneDeviceUID != nil:
            return "Grant Microphone access, then retry."
        default:
            return nil
        }
    }

    public var showsPrivacyButton: Bool {
        switch errorCode {
        case .capturePermissionDenied, .recognitionFailed, .captureFailed:
            return true
        default:
            return false
        }
    }

    public var stateLabel: String {
        switch state {
        case .idle: return "IDLE"
        case .preparing: return "PREP"
        case .running: return "REC"
        case .stopping: return "STOPPING"
        case .finished: return "ENDED"
        case .failed: return "FAILED"
        }
    }

    public var elapsed: TimeInterval {
        if let endedDurationNs {
            return Double(endedDurationNs) / 1_000_000_000
        }
        guard let startedAt else { return 0 }
        return max(0, now.timeIntervalSince(startedAt))
    }

    public var elapsedText: String {
        let total = Int(elapsed)
        let hours = total / 3600
        let minutes = (total / 60) % 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    public var errorCodeLabel: String? {
        errorCode.map { "tsumugi.\($0.rawValue)" }
    }
}
