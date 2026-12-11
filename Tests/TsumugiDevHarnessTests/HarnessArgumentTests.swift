import XCTest
@testable import TsumugiDevHarness

final class HarnessArgumentTests: XCTestCase {
    func testParseRunWithFile() {
        let command = HarnessCommand.parse(
            ["run", "--file", "/tmp/a.wav", "--locale", "en-US", "--pace", "asFastAsPossible",
             "--diarization", "--no-store"])
        guard case .run(let options)? = command?.verb else {
            return XCTFail("expected run command")
        }
        XCTAssertEqual(options.file?.path, "/tmp/a.wav")
        XCTAssertEqual(options.locale, "en-US")
        XCTAssertEqual(options.pace, .asFastAsPossible)
        XCTAssertTrue(options.diarization)
        XCTAssertFalse(options.store)
    }

    func testParseInstallAndSources() {
        guard case .install(let locale, let diarization)? = HarnessCommand.parse(
            ["install", "--locale", "ja-JP", "--diarization"])?.verb
        else { return XCTFail() }
        XCTAssertEqual(locale, "ja-JP")
        XCTAssertTrue(diarization)
        guard case .sources? = HarnessCommand.parse(["sources"])?.verb else { return XCTFail() }
    }

    func testRejectsMissingSourceAndUnknownFlags() {
        XCTAssertNil(HarnessCommand.parse(["run", "--locale", "ja-JP"]))
        XCTAssertNil(HarnessCommand.parse(["run", "--file", "/a.wav", "--app", "b"]))
        XCTAssertNil(HarnessCommand.parse(["run", "--file", "/a.wav", "--unknown"]))
        XCTAssertNil(HarnessCommand.parse([]))
        XCTAssertNil(HarnessCommand.parse(["bogus"]))
    }
}
