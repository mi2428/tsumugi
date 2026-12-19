import AVFoundation
import Synchronization
import XCTest
import TsumugiAudio
@testable import TsumugiCore
@testable import TsumugiNative

final class FileEofTests: XCTestCase {
    private func withTimeout(
        seconds: Double, _ operation: @escaping @Sendable () async -> SessionEvent?
    ) async -> SessionEvent? {
        await withTaskGroup(of: SessionEvent?.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func writeSample(to url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = 24_000  // 0.5 s
        guard
            let buffer = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
        else { return XCTFail("buffer allocation failed") }
        buffer.frameLength = AVAudioFrameCount(frames)
        guard let data = buffer.floatChannelData?[0] else { return XCTFail("no channel data") }
        for frame in 0..<frames {
            data[frame] = 0.1
        }
        try file.write(from: buffer)
    }

    /// File input reaches EOF on its own; the session must drain and end with
    /// reason .fileEof instead of staying running forever.
    func testFileEofEndsSessionWithFileEofReason() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tsumugi-eof-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSample(to: url)

        let support = SpeechSupportReport(
            locales: [
                .init(
                    identifier: "ja-JP", assetsInstalled: true, assetInstallRequired: false,
                    directlySupported: true, equivalentLocales: [])
            ], detail: nil)
        let components = SessionComponents(
            remoteCapture: FileAudioCapture(pace: .asFastAsPossible), micCapture: nil,
            speech: FakeSpeechBackend(scriptedResults: [], supportReport: support),
            diarization: nil, journal: nil, clock: FakeClock())
        let session = TsumugiFactory.makeSession(
            components: components,
            configuration: SessionConfiguration(
                localeIdentifier: "ja-JP", remote: .file(url),
                storage: StoragePolicy(mode: .memoryOnly)))
        try await session.prepare()
        let subscription = await session.subscribe()
        try await session.start()

        let gaps = Mutex(0)
        let ended = await withTimeout(seconds: 5) {
            for await event in subscription.events {
                if case .audioGap = event.payload {
                    gaps.withLock { $0 += 1 }
                }
                if case .sessionEnded = event.payload { return event }
            }
            return nil
        }
        guard let ended, case .sessionEnded(let payload) = ended.payload else {
            return XCTFail("session did not end after file EOF")
        }
        XCTAssertEqual(payload.reason, .fileEof)
        XCTAssertFalse(payload.incomplete)
        XCTAssertEqual(gaps.withLock { $0 }, 0, "normal file EOF must not report an audio gap")
        let snapshot = await session.snapshot()
        XCTAssertEqual(snapshot.state, .finished)
    }
}
