// tsumugi-dev: non-interactive verification harness (SPEC 11). A thin
// consumer of the public API. Product CLI behavior (help quality, UX,
// compatibility) is out of scope; arguments exist only to drive verification.
// Events go to stdout as JSONL; diagnostics go to stderr.

import Foundation
import TsumugiCore
import TsumugiNative
import TsumugiStorage

struct HarnessCommand: Equatable {
    enum Verb: Equatable {
        case sources
        case install(locale: String?, diarization: Bool)
        case run(HarnessRunOptions)
    }

    var verb: Verb

    static func parse(_ arguments: [String]) -> HarnessCommand? {
        guard let rawVerb = arguments.first else { return nil }
        let rest = Array(arguments.dropFirst())
        switch rawVerb {
        case "sources":
            return HarnessCommand(verb: .sources)
        case "install":
            var locale: String?
            var diarization = false
            var index = 0
            while index < rest.count {
                switch rest[index] {
                case "--locale":
                    guard index + 1 < rest.count else { return nil }
                    locale = rest[index + 1]
                    index += 2
                case "--diarization":
                    diarization = true
                    index += 1
                default:
                    return nil
                }
            }
            return HarnessCommand(verb: .install(locale: locale, diarization: diarization))
        case "run":
            guard let options = HarnessRunOptions.parse(rest) else { return nil }
            return HarnessCommand(verb: .run(options))
        default:
            return nil
        }
    }
}

struct HarnessRunOptions: Equatable {
    var file: URL?
    var appBundleID: String?
    var inputDeviceUID: String?
    var systemWide = false
    var locale: String
    var pace: FilePace
    var diarization: Bool
    var store: Bool

    enum FilePace: String, Equatable {
        case realtime
        case asFastAsPossible
    }

    static func parse(_ arguments: [String]) -> HarnessRunOptions? {
        var options = HarnessRunOptions(
            file: nil, appBundleID: nil, inputDeviceUID: nil, locale: "ja-JP",
            pace: .realtime, diarization: false, store: true)
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            func value() -> String? {
                guard index + 1 < arguments.count else { return nil }
                index += 1
                return arguments[index]
            }
            switch argument {
            case "--file":
                guard let v = value() else { return nil }
                options.file = URL(fileURLWithPath: v)
            case "--app":
                guard let v = value() else { return nil }
                options.appBundleID = v
            case "--input-device":
                guard let v = value() else { return nil }
                options.inputDeviceUID = v
            case "--system-wide":
                options.systemWide = true
            case "--locale":
                guard let v = value() else { return nil }
                options.locale = v
            case "--pace":
                guard let v = value(), let pace = FilePace(rawValue: v) else { return nil }
                options.pace = pace
            case "--diarization":
                options.diarization = true
            case "--no-store":
                options.store = false
            default:
                return nil
            }
            index += 1
        }
        let sourceCount = [
            options.file != nil, options.appBundleID != nil, options.inputDeviceUID != nil,
            options.systemWide,
        ].filter { $0 }.count
        guard sourceCount == 1 else { return nil }
        return options
    }
}

@main
struct TsumugiDevHarness {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let command = HarnessCommand.parse(arguments) else {
            FileHandle.standardError.write(
                Data(
                    "usage: tsumugi-dev sources | install [--locale <id>] [--diarization] | run (--file <path> | --app <bundle-id> | --input-device <uid> | --system-wide) [--locale <id>] [--pace realtime|asFastAsPossible] [--diarization] [--no-store]\n"
                        .utf8))
            exit(2)
        }
        do {
            switch command.verb {
            case .sources:
                try await runSources()
            case .install(let locale, let diarization):
                try await runInstall(locale: locale, diarization: diarization)
            case .run(let options):
                try await runSession(options: options)
            }
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("harness error: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func runSources() async throws {
        for source in try await TsumugiNativeFactory.listAudioSources() where source.kind == .outputProcess {
            print(
                "{\"kind\":\"outputProcess\",\"pid\":\(source.pid ?? -1),\"bundleID\":\(jsonString(source.bundleID)),\"id\":\(jsonString(source.id))}")
        }
        for source in try await TsumugiNativeFactory.listAudioSources() where source.kind == .inputDevice {
            print(
                "{\"kind\":\"inputDevice\",\"uid\":\(jsonString(source.uid)),\"name\":\(jsonString(source.name)),\"id\":\(jsonString(source.id))}")
        }
    }

    private static func runInstall(locale: String?, diarization: Bool) async throws {
        if let locale = locale {
            FileHandle.standardError.write(Data("installing speech assets for \(locale)...\n".utf8))
            try await TsumugiNativeFactory.installSpeechAssets(locale: Locale(identifier: locale))
            FileHandle.standardError.write(Data("speech assets installed\n".utf8))
        }
        if diarization {
            FileHandle.standardError.write(Data("installing diarization assets...\n".utf8))
            let status = await TsumugiNativeFactory.diarizationAssetStatus()
            FileHandle.standardError.write(Data("status: \(status)\n".utf8))
            try await TsumugiNativeFactory.installDiarizationAssets()
            FileHandle.standardError.write(Data("diarization assets installed\n".utf8))
        }
    }

    private static func runSession(options: HarnessRunOptions) async throws {
        let remote: CaptureSelection
        if let file = options.file {
            remote = .file(file)
        } else if let bundleID = options.appBundleID {
            remote = .bundleID(bundleID)
        } else if let uid = options.inputDeviceUID {
            remote = .inputDevice(uid: uid)
        } else {
            remote = .systemWide
        }
        let configuration = SessionConfiguration(
            localeIdentifier: options.locale, remote: remote,
            diarization: options.diarization ? .streaming : .off,
            storage: options.store ? StoragePolicy() : StoragePolicy.memoryOnly)
        var components = TsumugiNativeFactory.makeComponents(
            configuration: configuration,
            diarization: options.diarization ? .fluidLSEEND() : .off,
            filePace: options.pace == .asFastAsPossible ? .asFastAsPossible : .realtime)
        var sessionDirectory: URL?
        if options.store {
            let directory = try SessionStorage.createSessionDirectory(
                sessionID: configuration.sessionID, policy: configuration.storage,
                startedAt: Date())
            components.journal = JSONLJournal(url: directory.appendingPathComponent("events.jsonl"))
            sessionDirectory = directory
            FileHandle.standardError.write(Data("session dir: \(directory.path)\n".utf8))
        }
        let session = TsumugiFactory.makeSession(
            components: components, configuration: configuration)
        try await session.prepare()
        let subscription = await session.subscribe()
        try await session.start()

        installSignalHandlers()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // Drain until the session ends (graceful stop, file EOF via a
        // detached sourceChanged, or signal). Then stop idempotently.
        await drainEvents(subscription: subscription, encoder: encoder, session: session)
        FileHandle.standardError.write(Data("stopping...\n".utf8))
        await session.stop()
        let snapshot = await session.snapshot()
        FileHandle.standardError.write(
            Data(
                "session finished: state=\(snapshot.state.rawValue) finals=\(snapshot.finalSegments.count) gaps=\(snapshot.gapCount)\n"
                    .utf8))
        if let directory = sessionDirectory {
            try SessionStorage.writeMetadata(
                to: directory, configuration: configuration, state: snapshot.state,
                startedAt: snapshot.startedAt, endedAt: Date(), incomplete: snapshot.incomplete)
            try SessionStorage.writeMarkdown(
                to: directory, segments: snapshot.finalSegments, gaps: [])
            try SessionStorage.writeSRT(to: directory, segments: snapshot.finalSegments)
            FileHandle.standardError.write(Data("exports regenerated in \(directory.path)\n".utf8))
        }
    }

    /// Prints events until the stream ends. A detached sourceChanged on a
    /// file source (file EOF) triggers the graceful stop here — finals keep
    /// flowing while stop() drains the pipeline, and the sessionEnded event
    /// terminates the drain naturally.
    private static func drainEvents(
        subscription: SessionSubscription, encoder: JSONEncoder, session: Session
    ) async {
        var stopped = false
        var iterator = subscription.events.makeAsyncIterator()
        while let event = await iterator.next() {
            if let data = try? encoder.encode(event),
                let line = String(data: data, encoding: .utf8)
            {
                print(line)
                FileHandle.standardOutput.synchronizeFile()
            }
            if !stopped, case .sourceChanged(let change) = event.payload,
                change.action == .detached, change.detail == "file EOF"
            {
                stopped = true
                FileHandle.standardError.write(Data("file EOF; stopping...\n".utf8))
                await session.stop()
            }
        }
    }

    private static func installSignalHandlers() {
        signal(SIGINT) { _ in
            exit(0)
        }
        signal(SIGTERM) { _ in
            exit(0)
        }
    }

    static func jsonString(_ value: String?) -> String {
        guard let value = value else { return "null" }
        let encoded = try? JSONEncoder().encode(value)
        return encoded.flatMap { String(data: $0, encoding: .utf8) } ?? "\"\(value)\""
    }
}
