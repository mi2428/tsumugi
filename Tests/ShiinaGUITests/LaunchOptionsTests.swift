import Foundation
import TsumugiAudio
import TsumugiCore
import XCTest

@testable import ShiinaGUI

final class LaunchOptionsTests: XCTestCase {
    func testDefaultsToJapaneseSystemCapture() {
        guard case .run(let options) = LaunchOptions.parse(arguments: ["shiina-gui"]) else {
            return XCTFail("expected run")
        }
        XCTAssertEqual(options.localeIdentifier, "ja-JP")
        guard case .systemWide = options.remote else {
            return XCTFail("default capture should be system-wide")
        }
        XCTAssertEqual(options.diarization, .off)
        XCTAssertEqual(options.theme, .auto)
    }

    func testParsesCaptureThemeAndMic() {
        let arguments = [
            "shiina-gui", "--app", "com.example.app", "--locale", "en-US",
            "--theme", "latte", "--mic", "default", "--diarization", "streaming",
            "--no-save", "--fps", "60", "--reduced-motion"
        ]
        guard case .run(let options) = LaunchOptions.parse(arguments: arguments) else {
            return XCTFail("expected run")
        }
        guard case .bundleID(let bundleID) = options.remote else {
            return XCTFail("expected bundle capture")
        }
        XCTAssertEqual(bundleID, "com.example.app")
        XCTAssertEqual(options.localeIdentifier, "en-US")
        XCTAssertEqual(options.theme, .latte)
        XCTAssertEqual(options.microphoneDeviceUID, "default")
        XCTAssertEqual(options.diarization, .streaming)
        XCTAssertEqual(options.storage.mode, .memoryOnly)
        XCTAssertEqual(options.fps, 60)
        XCTAssertTrue(options.reducedMotion)
    }

    func testFilePaceIsParsed() {
        guard
            case .run(let options) = LaunchOptions.parse(arguments: [
                "shiina-gui", "--file", "/tmp/sample.m4a", "--pace", "asFastAsPossible"
            ])
        else {
            return XCTFail("expected run")
        }
        XCTAssertEqual(options.filePace, .asFastAsPossible)
        guard case .file(let url) = options.remote else {
            return XCTFail("expected file capture")
        }
        XCTAssertEqual(url.lastPathComponent, "sample.m4a")
    }

    func testRejectsMultipleSourcesAndUnknownFlags() {
        guard
            case .run(let multiple) = LaunchOptions.parse(arguments: [
                "shiina-gui", "--system", "--app", "com.example.app"
            ])
        else {
            return XCTFail("expected run")
        }
        XCTAssertNotNil(multiple.parseError)

        guard
            case .run(let unknown) = LaunchOptions.parse(arguments: [
                "shiina-gui", "--nope"
            ])
        else {
            return XCTFail("expected run")
        }
        XCTAssertNotNil(unknown.parseError)
    }

    func testWorkerFlagExplainsDirectLibraryMode() {
        guard
            case .run(let options) = LaunchOptions.parse(arguments: [
                "shiina-gui", "--worker", "/tmp/tsumugi-worker"
            ])
        else {
            return XCTFail("expected run")
        }
        XCTAssertTrue(options.parseError?.contains("--worker") == true)
    }

    func testHelpAndVersionShortCircuit() {
        guard case .help = LaunchOptions.parse(arguments: ["shiina-gui", "--help"]) else {
            return XCTFail("expected help")
        }
        guard case .version = LaunchOptions.parse(arguments: ["shiina-gui", "--version"])
        else {
            return XCTFail("expected version")
        }
    }
}
