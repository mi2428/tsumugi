// Apple SpeechAnalyzer adapter. Signatures are pinned to the installed SDK's
// Speech.swiftinterface (typecheck + runtime verified). The analyzer does not
// resample, so the stream converts chunks to
// SpeechAnalyzer.bestAvailableAudioFormat (typically 16 kHz mono Int16)
// before feeding.

import AVFoundation
import AppKit
import CoreMedia
import Foundation
import Speech
import Synchronization
import TsumugiCore

public final class AppleSpeechBackend: SpeechRecognitionBackend, Sendable {
    private let formatCache = Mutex<[String: AudioFormat]>([:])
    private let progressContinuations = Mutex<[String: AsyncStream<AssetInstallProgress>.Continuation]>([:])

    public init() {}

    public func support() async -> SpeechSupportReport {
        guard SpeechTranscriber.isAvailable else {
            return SpeechSupportReport(
                locales: [],
                detail: "SpeechTranscriber.isAvailable is false on this system")
        }
        let supported = await SpeechTranscriber.supportedLocales
        let installed = await SpeechTranscriber.installedLocales
        let installedKeys = Set(installed.map { Self.normalize($0.identifier) })
        let locales = supported.map { locale in
            SpeechSupportReport.LocaleSupport(
                identifier: Self.normalize(locale.identifier),
                assetsInstalled: installedKeys.contains(Self.normalize(locale.identifier)),
                assetInstallRequired: !installedKeys.contains(Self.normalize(locale.identifier)),
                directlySupported: true,
                equivalentLocales: [])
        }
        return SpeechSupportReport(
            locales: locales,
            detail: "maximumReservedLocales=\(AssetInventory.maximumReservedLocales)")
    }

    /// Explicit asset installation.
    public func installAssets(locale requested: Locale) async throws {
        guard SpeechTranscriber.isAvailable else {
            throw TsumugiError(code: .localeUnsupported, message: "SpeechTranscriber unavailable")
        }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            throw TsumugiError(
                code: .localeUnsupported,
                message: "locale \(requested.identifier) has no supported equivalent")
        }
        let key = Self.normalize(locale.identifier)
        let transcriber = Self.makeTranscriber(locale: locale)
        let status = await AssetInventory.status(forModules: [transcriber])
        if status == .installed { return }
        _ = try? await AssetInventory.reserve(locale: locale)
        guard
            let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber])
        else {
            return
        }
        let poller = Task { [weak self] in
            while !Task.isCancelled {
                guard let self = self else { break }
                let fraction = request.progress.fractionCompleted
                let phase: AssetInstallProgress.Phase =
                    fraction >= 1.0 ? .installing : .downloading
                self.progressContinuations.withLock { continuations in
                    continuations[key]?.yield(
                        AssetInstallProgress(
                            phase: phase, progress: min(1, fraction), detail: nil))
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        do {
            try await request.downloadAndInstall()
        } catch {
            poller.cancel()
            throw TsumugiError(
                code: .assetInstallFailed,
                message: "asset install failed for \(key)",
                underlying: String(describing: error))
        }
        poller.cancel()
        _ = progressContinuations.withLock { continuations in
            continuations[key]?.yield(
                AssetInstallProgress(phase: .completed, progress: 1, detail: nil))
        }
    }

    public func assetInstallProgress(locale requested: Locale) -> AsyncStream<AssetInstallProgress> {
        let key = Self.normalize(requested.identifier)
        return AsyncStream { continuation in
            self.progressContinuations.withLock { continuations in
                continuations[key] = continuation
            }
        }
    }

    public func preferredFormat(locale requested: Locale) async throws -> AudioFormat {
        let key = Self.normalize(requested.identifier)
        if let cached = formatCache.withLock({ $0[key] }) {
            return cached
        }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            throw TsumugiError(
                code: .localeUnsupported,
                message: "locale \(requested.identifier) has no supported equivalent")
        }
        let transcriber = Self.makeTranscriber(locale: locale)
        guard
            let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        else {
            throw TsumugiError(
                code: .assetsMissing,
                message: "assets missing for \(key); call installAssets first")
        }
        let audioFormat = AudioFormat(
            sampleRate: format.sampleRate, channelCount: Int(format.channelCount))
        formatCache.withLock { $0[key] = audioFormat }
        return audioFormat
    }

    public func makeStream(
        locale requested: Locale, source: AudioSourceKind, streamID: UUID
    ) async throws -> any SpeechRecognitionStream {
        try await Self.ensureSpeechAuthorization(source: source)
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            throw TsumugiError(
                code: .localeUnsupported,
                message: "locale \(requested.identifier) has no supported equivalent")
        }
        let target = try await preferredFormat(locale: locale)
        let stream = try AppleSpeechStream(
            locale: locale, source: source, streamID: streamID, target: target)
        stream.start()
        return stream
    }

    static func makeTranscriber(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale, preset: .timeIndexedProgressiveTranscription)
    }

    /// The Speech framework only prompts when authorization is requested.
    /// Probing `authorizationStatus()` alone leaves a notDetermined app failing
    /// the analyzer with no UI. Guard the request: an app without
    /// NSSpeechRecognitionUsageDescription would be terminated by TCC if
    /// it asked, so report a clear error instead.
    private static func ensureSpeechAuthorization(source: AudioSourceKind) async throws {
        if SFSpeechRecognizer.authorizationStatus() == .authorized { return }
        guard hostHasSpeechUsageDescription() else {
            throw TsumugiError(
                code: .recognitionFailed,
                message:
                    "speech recognition unavailable: the hosting terminal app does not declare NSSpeechRecognitionUsageDescription; use a compatible terminal or set SHIINA_TERMINAL_INFO_PLIST",
                fatal: true, source: source)
        }
        let granted: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation {
            continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        guard granted == .authorized else {
            throw TsumugiError(
                code: .recognitionFailed,
                message:
                    "speech recognition permission denied; enable Speech Recognition for the terminal app in System Settings > Privacy & Security",
                fatal: true, source: source)
        }
    }

    private static func hostHasSpeechUsageDescription() -> Bool {
        let environment = ProcessInfo.processInfo.environment
        if let override = environment["SHIINA_TERMINAL_INFO_PLIST"] {
            return plistHasSpeechUsageDescription(override)
        }
        // A GUI app is its own host: read the usage description from the
        // running bundle instead of only inspecting a hosting terminal.
        if let description = Bundle.main.object(
            forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") as? String,
            !description.isEmpty
        {
            return true
        }
        if let bundleInfo = Bundle.main.url(forResource: "Info", withExtension: "plist")?.path,
            plistHasSpeechUsageDescription(bundleInfo)
        {
            return true
        }

        let knownBundleIDs: [String: String] = [
            "ghostty": "com.mitchellh.ghostty",
            "iTerm.app": "com.googlecode.iterm2",
            "Apple_Terminal": "com.apple.Terminal",
            "WezTerm": "com.github.wez.wezterm",
            "vscode": "com.microsoft.VSCode",
            "kitty": "net.kovidgoyal.kitty",
            "Alacritty": "org.alacritty",
        ]
        guard let term = environment["TERM_PROGRAM"],
            let bundleID = knownBundleIDs[term],
            let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        else {
            return false
        }
        return plistHasSpeechUsageDescription(
            appURL.appendingPathComponent("Contents/Info.plist").path)
    }

    private static func plistHasSpeechUsageDescription(_ path: String) -> Bool {
        guard let info = NSDictionary(contentsOfFile: path) else { return false }
        return info["NSSpeechRecognitionUsageDescription"] is String
    }

    static func normalize(_ identifier: String) -> String {
        identifier.lowercased().replacingOccurrences(of: "_", with: "-")
    }
}
