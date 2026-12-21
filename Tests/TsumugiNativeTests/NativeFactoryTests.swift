import XCTest
import TsumugiAudio
import TsumugiCore

@testable import TsumugiNative

final class NativeFactoryTests: XCTestCase {
    func makeConfiguration(remote: CaptureSelection) -> SessionConfiguration {
        SessionConfiguration(
            localeIdentifier: "ja-JP", remote: remote, microphoneDeviceUID: "default",
            storage: StoragePolicy(mode: .memoryOnly))
    }

    func testMicrophoneUsesVoiceProcessingForLiveRemoteCapture() {
        let components = TsumugiNativeFactory.makeComponents(
            configuration: makeConfiguration(remote: .systemWide))
        XCTAssertTrue(components.micCapture is VoiceProcessingInputCapture)
    }

    func testMicrophoneStaysRawForFileInput() {
        let components = TsumugiNativeFactory.makeComponents(
            configuration: makeConfiguration(
                remote: .file(URL(fileURLWithPath: "/tmp/sample.m4a"))))
        XCTAssertTrue(components.micCapture is DeviceInputCapture)
    }

    func testMicrophoneIsAbsentWhenNotRequested() {
        let configuration = SessionConfiguration(
            localeIdentifier: "ja-JP", remote: .systemWide,
            storage: StoragePolicy(mode: .memoryOnly))
        let components = TsumugiNativeFactory.makeComponents(configuration: configuration)
        XCTAssertNil(components.micCapture)
    }
}
