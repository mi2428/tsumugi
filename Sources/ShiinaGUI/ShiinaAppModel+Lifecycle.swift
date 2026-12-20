// Session lifecycle and setup actions for the GUI model.

import AppKit
import Foundation
import TsumugiAppleSpeech
import TsumugiAudio
import TsumugiCore
import TsumugiNative

extension ShiinaAppModel {
    // MARK: - Lifecycle

    public func startSession() async {
        guard !isBusy, !isShuttingDown, session == nil else { return }
        if let parseError = options.parseError {
            errorMessage = parseError
            errorDismissed = false
            return
        }
        isBusy = true
        defer { isBusy = false }

        resetForNewSession()
        errorMessage = nil
        errorCode = nil
        errorDismissed = false
        needsAssets = false
        assetProgress = nil

        let configuration = options.makeConfiguration()
        self.configuration = configuration
        self.sessionID = configuration.sessionID
        selectedSpectrumSource = Self.primarySource(for: configuration.remote)
        let diarization: TsumugiNativeFactory.Diarization =
            options.diarization == .streaming ? .fluidLSEEND() : .off
        let newSession = TsumugiNativeFactory.makeSession(
            configuration: configuration,
            diarization: diarization,
            filePace: options.filePace
        )
        session = newSession

        let subscription = await newSession.subscribe()
        apply(snapshot: subscription.snapshot)
        for event in subscription.replay {
            apply(event: event)
        }
        runEventTask(subscription.events)
        runPollTask(newSession)

        do {
            try await newSession.prepare()
            try await newSession.start()
        } catch {
            handleStartError(error)
        }
    }

    public func stopSession() async {
        guard !isBusy, !isShuttingDown, let session else { return }
        isBusy = true
        isShuttingDown = true
        defer { isBusy = false }
        await session.stop()
        pollTask?.cancel()
        pollTask = nil
        eventTask?.cancel()
        eventTask = nil
        self.session = nil
        if state != .failed, state != .finished { state = .finished }
        audio.stopLive(now: Date())
        isShuttingDown = false
    }

    public func restartSession() async {
        if session != nil {
            await stopSession()
        }
        errorDismissed = false
        await startSession()
    }

    public func retry() async {
        errorDismissed = false
        if needsAssets {
            await installAssets()
        } else {
            await restartSession()
        }
    }

    public func shutdown() async {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        pollTask?.cancel()
        pollTask = nil
        if let session {
            await session.stop()
        }
        eventTask?.cancel()
        eventTask = nil
        session = nil
    }

    // MARK: - Setup actions

    public func installAssets() async {
        guard !isInstallingAssets else { return }
        isInstallingAssets = true
        assetProgress = 0
        errorDismissed = false
        let locale = Locale(identifier: options.localeIdentifier)
        let backend = AppleSpeechBackend()
        let progressTask = Task { [weak self] in
            for await progress in backend.assetInstallProgress(locale: locale) {
                guard let self else { return }
                if let value = progress.progress {
                    self.assetProgress = value
                }
            }
        }
        do {
            try await backend.installAssets(locale: locale)
            needsAssets = false
            errorMessage = nil
            errorCode = nil
            assetProgress = 1
        } catch {
            let tsumugi = error as? TsumugiError
            errorMessage = tsumugi?.message ?? String(describing: error)
            errorCode = tsumugi?.code
        }
        progressTask.cancel()
        isInstallingAssets = false
        if errorMessage == nil {
            await startSession()
        }
    }

    public func dismissErrorCard() {
        errorDismissed = true
    }

    public func openPrivacySettings() {
        let anchor: String
        switch errorCode {
        case .capturePermissionDenied:
            anchor = "Privacy_ScreenCapture"
        case .recognitionFailed:
            anchor = "Privacy_SpeechRecognition"
        case .captureFailed where options.microphoneDeviceUID != nil:
            anchor = "Privacy_Microphone"
        default:
            anchor = "Privacy"
        }
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
        {
            NSWorkspace.shared.open(url)
        }
    }
}
