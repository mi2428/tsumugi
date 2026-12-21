// Native composition root: builds SessionComponents from the
// platform's concrete adapters so external consumers never wire SDK types.

import Foundation
import TsumugiAppleSpeech
import TsumugiAudio
import TsumugiCore
import TsumugiDiarization

public enum TsumugiNativeFactory {
    public struct Diarization: Sendable {
        public var enabled: Bool
        public var backend: (any SpeakerDiarizationBackend)?

        public static let off = Diarization(enabled: false, backend: nil)

        /// FluidAudio LS-EEND streaming behind the fail-open guard.
        public static func fluidLSEEND() -> Diarization {
            Diarization(enabled: true, backend: FluidDiarizationBackend())
        }
    }

    /// Build the platform components for a configuration. The remote capture
    /// adapter follows the selection kind. The microphone uses Apple's
    /// voice-processing I/O when the remote side is live audio, because the
    /// speakers can be heard by the microphone, and the raw input-device
    /// adapter for file input, which is never played into the room.
    public static func makeComponents(
        configuration: SessionConfiguration, diarization: Diarization = .off,
        filePace: FileAudioCapture.Pace = .realtime
    ) -> SessionComponents {
        let remoteCapture: AudioCapture
        switch configuration.remote {
        case .file:
            remoteCapture = FileAudioCapture(pace: filePace)
        case .inputDevice:
            remoteCapture = DeviceInputCapture()
        case .processIDs, .bundleID, .systemWide:
            remoteCapture = ProcessTapCapture()
        }
        let micCapture: (any AudioCapture)?
        if configuration.microphoneDeviceUID == nil {
            micCapture = nil
        } else if case .file = configuration.remote {
            micCapture = DeviceInputCapture()
        } else {
            micCapture = VoiceProcessingInputCapture()
        }
        return SessionComponents(
            remoteCapture: remoteCapture, micCapture: micCapture,
            speech: AppleSpeechBackend(),
            diarization: diarization.enabled ? diarization.backend : nil,
            journal: nil, clock: HostClock())
    }

    /// Convenience: session with platform adapters wired.
    public static func makeSession(
        configuration: SessionConfiguration, diarization: Diarization = .off,
        filePace: FileAudioCapture.Pace = .realtime
    ) -> Session {
        Session(
            components: makeComponents(
                configuration: configuration, diarization: diarization, filePace: filePace),
            configuration: configuration)
    }

    /// Capturable output processes and input devices, for consumer pickers.
    public static func listAudioSources() async throws -> [AudioSourceInfo] {
        var sources = try await ProcessTapCapture().listSources()
        sources += try await DeviceInputCapture().listSources()
        return sources
    }

    public static func installSpeechAssets(locale: Locale) async throws {
        try await AppleSpeechBackend().installAssets(locale: locale)
    }

    public static func diarizationAssetStatus() async -> DiarizationAssetStatus {
        await FluidDiarizationBackend().status()
    }

    public static func installDiarizationAssets() async throws {
        try await FluidDiarizationBackend().installAssets()
    }

    /// A fresh diarization backend for consumers that want to drive the
    /// streaming surface directly (evaluation, tests).
    public static func makeDiarizationBackend() -> any SpeakerDiarizationBackend {
        FluidDiarizationBackend()
    }
}
