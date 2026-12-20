// Launch options for the native GUI. The GUI is a direct library consumer:
// it never spawns tsumugi-worker, so only capture and session flags apply.

import Foundation
import TsumugiAudio
import TsumugiCore

public enum ThemeChoice: String, Sendable, CaseIterable {
    case auto
    case mocha
    case latte
}

public struct LaunchOptions: Sendable {
    public var localeIdentifier: String = "ja-JP"
    public var remote: CaptureSelection = .systemWide
    public var microphoneDeviceUID: String?
    public var diarization: DiarizationMode = .off
    public var storage: StoragePolicy = StoragePolicy()
    public var filePace: FileAudioCapture.Pace = .realtime
    public var theme: ThemeChoice = .auto
    public var fps: Int = 30
    public var reducedMotion: Bool = false
    // Set when an argument is malformed. The app still opens so the error is
    // visible instead of a silent process exit.
    public var parseError: String?

    public init() {}

    public func makeConfiguration() -> SessionConfiguration {
        SessionConfiguration(
            localeIdentifier: localeIdentifier,
            remote: remote,
            microphoneDeviceUID: microphoneDeviceUID,
            diarization: diarization,
            requireDiarization: false,
            storage: storage
        )
    }

    public enum ParseResult: Sendable {
        case run(LaunchOptions)
        case help
        case version
    }

    public static func parse(arguments: [String]) -> ParseResult {
        var parser = Parser(arguments: arguments)
        return parser.run()
    }

    public static let usage = """
        shiina-gui -- native GUI for on-device transcription

        USAGE: shiina-gui [OPTIONS]

        OPTIONS:
          --theme THEME        auto (default) | mocha | latte
          --locale LOCALE      ja-JP (default) | en-US | any supported locale
          --app BUNDLE_ID      Capture an application by bundle ID
          --system             Capture the whole system (default)
          --input-device UID   Capture an input device by UID
          --file PATH          Capture from an audio file
          --pace MODE          File input pace: realtime (default) | asFastAsPossible
          --mic UID            Microphone device UID, or "default"
          --diarization MODE   off (default) | streaming
          --no-save            Keep transcript text in memory only
          --fps N              Repaint rate: 15 | 30 | 60 (default 30)
          --reduced-motion     Disable blinking and pulsing animation
          -h, --help           Show this help
          --version            Show version

        The window starts the session immediately. Close the window to stop the
        session and terminate the process.
        """
}

private struct Parser {
    let arguments: [String]
    var index = 1
    var options = LaunchOptions()
    var sourceCount = 0

    mutating func run() -> LaunchOptions.ParseResult {
        while index < arguments.count {
            let arg = arguments[index]
            if let result = handle(arg) {
                return result
            }
            index += 1
        }
        if sourceCount > 1 {
            options.parseError =
                "choose one capture source: --system, --app, --input-device, or --file"
        }
        return .run(options)
    }

    mutating func handle(_ arg: String) -> LaunchOptions.ParseResult? {
        switch arg {
        case "-h", "--help":
            return .help
        case "--version":
            return .version
        case "--theme", "--locale", "--fps":
            return handleDisplay(arg)
        case "--app", "--system", "--input-device", "--file":
            return handleCapture(arg)
        case "--mic", "--diarization", "--no-save", "--reduced-motion":
            return handleAudio(arg)
        case "--pace":
            return handlePace(arg)
        case "--worker":
            options.parseError =
                "--worker is not supported: shiina-gui consumes TsumugiNative directly"
            return .run(options)
        default:
            options.parseError = "unknown option '\(arg)' (see --help)"
            return .run(options)
        }
    }

    mutating func handleDisplay(_ arg: String) -> LaunchOptions.ParseResult? {
        switch arg {
        case "--theme":
            guard let value = takeValue(arg) else { return .run(options) }
            guard let theme = ThemeChoice(rawValue: value) else {
                options.parseError =
                    "unsupported theme '\(value)'; choose auto, mocha, or latte"
                return .run(options)
            }
            options.theme = theme
        case "--locale":
            guard let value = takeValue(arg) else { return .run(options) }
            guard !value.isEmpty else {
                options.parseError = "--locale must not be empty"
                return .run(options)
            }
            options.localeIdentifier = value
        case "--fps":
            guard let value = takeValue(arg) else { return .run(options) }
            guard let fps = Int(value), [15, 30, 60].contains(fps) else {
                options.parseError = "--fps must be 15, 30, or 60"
                return .run(options)
            }
            options.fps = fps
        default:
            break
        }
        return nil
    }

    mutating func handleCapture(_ arg: String) -> LaunchOptions.ParseResult? {
        switch arg {
        case "--app":
            guard let value = takeValue(arg) else { return .run(options) }
            options.remote = .bundleID(value)
            sourceCount += 1
        case "--system":
            options.remote = .systemWide
            sourceCount += 1
        case "--input-device":
            guard let value = takeValue(arg) else { return .run(options) }
            options.remote = .inputDevice(uid: value)
            sourceCount += 1
        case "--file":
            guard let value = takeValue(arg) else { return .run(options) }
            options.remote = .file(URL(fileURLWithPath: value))
            sourceCount += 1
        default:
            break
        }
        return nil
    }

    mutating func handleAudio(_ arg: String) -> LaunchOptions.ParseResult? {
        switch arg {
        case "--mic":
            guard let value = takeValue(arg) else { return .run(options) }
            options.microphoneDeviceUID = value
        case "--diarization":
            guard let value = takeValue(arg) else { return .run(options) }
            guard let mode = DiarizationMode(rawValue: value) else {
                options.parseError =
                    "unsupported diarization '\(value)'; choose off or streaming"
                return .run(options)
            }
            options.diarization = mode
        case "--no-save":
            options.storage = .memoryOnly
        case "--reduced-motion":
            options.reducedMotion = true
        default:
            break
        }
        return nil
    }

    mutating func handlePace(_ arg: String) -> LaunchOptions.ParseResult? {
        guard let value = takeValue(arg) else { return .run(options) }
        guard let pace = FileAudioCapture.Pace(rawValue: value) else {
            options.parseError =
                "unsupported pace '\(value)'; choose realtime or asFastAsPossible"
            return .run(options)
        }
        options.filePace = pace
        return nil
    }

    mutating func takeValue(_ flag: String) -> String? {
        index += 1
        guard index < arguments.count else {
            options.parseError = "\(flag) requires a value"
            return nil
        }
        return arguments[index]
    }
}
