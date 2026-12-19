import AVFoundation
import Synchronization
import XCTest
import TsumugiAudio
@testable import TsumugiCore
@testable import TsumugiNative


private final class ImmediateEofCapture: AudioCapture, @unchecked Sendable {
    func listSources() async throws -> [AudioSourceInfo] { [] }

    func resolveFormat(for selection: CaptureSelection) async throws -> AudioFormat {
        AudioFormat(sampleRate: 48_000, channelCount: 1)
    }

    func start(
        _ selection: CaptureSelection, source: AudioSourceKind, timeOriginNs: Int64,
        writer: any AudioChunkWriter, reporter: any AudioEventReporting
    ) async throws {
        await reporter.reportSourceChanged(
            SourceChangedPayload(
                source: .file, streamID: UUID(), action: .detached, newEpoch: nil,
                format: nil, detail: "immediate EOF"))
    }

    func stop() async {}
}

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

    /// The EOF path must drain queued audio and deliver the final ASR result
    /// before sessionEnded; cancelling the worker at detach drops the tail.
    func testFileEofDrainsFinalResultBeforeSessionEnded() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tsumugi-eof-final-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSample(to: url)

        let support = SpeechSupportReport(
            locales: [
                .init(
                    identifier: "ja-JP", assetsInstalled: true, assetInstallRequired: false,
                    directlySupported: true, equivalentLocales: [])
            ], detail: nil)
        // The fake backend fires this after the 10th 50 ms chunk (0.5 s file),
        // i.e. exactly at EOF.
        let final = ASRResult(
            source: .file, streamID: UUID(), epoch: 0,
            range: TimeSpan(startNs: 180_000_000, endNs: 400_000_000),
            text: "最後の結果", isFinal: true)
        let components = SessionComponents(
            remoteCapture: FileAudioCapture(pace: .asFastAsPossible), micCapture: nil,
            speech: FakeSpeechBackend(scriptedResults: [final], supportReport: support),
            diarization: nil, journal: nil, clock: FakeClock())
        let session = TsumugiFactory.makeSession(
            components: components,
            configuration: SessionConfiguration(
                localeIdentifier: "ja-JP", remote: .file(url),
                storage: StoragePolicy(mode: .memoryOnly)))
        try await session.prepare()
        let subscription = await session.subscribe()
        try await session.start()

        let ended = await withTimeout(seconds: 5) {
            for await event in subscription.events {
                if case .sessionEnded = event.payload { return event }
            }
            return nil
        }
        XCTAssertNotNil(ended, "session did not end after file EOF")
        let snapshot = await session.snapshot()
        XCTAssertEqual(snapshot.state, .finished)
        XCTAssertTrue(
            snapshot.finalSegments.contains { $0.text == "最後の結果" },
            "final result was not drained before sessionEnded: \(snapshot.finalSegments.map(\.text))")
    }

    /// EOF can arrive while openPipelines() is still registering tasks.
    /// It must be deferred until the pipeline is complete, never turned back
    /// into a running session after teardown.
    func testEofDuringStartDoesNotResurrectRunningSession() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tsumugi-eof-start-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        FileManager.default.createFile(atPath: url.path, contents: Data())

        let support = SpeechSupportReport(
            locales: [
                .init(
                    identifier: "ja-JP", assetsInstalled: true, assetInstallRequired: false,
                    directlySupported: true, equivalentLocales: [])
            ], detail: nil)
        let components = SessionComponents(
            remoteCapture: ImmediateEofCapture(), micCapture: nil,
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

        let ended = await withTimeout(seconds: 5) {
            for await event in subscription.events {
                if case .sessionEnded = event.payload { return event }
            }
            return nil
        }
        guard let ended, case .sessionEnded(let payload) = ended.payload else {
            return XCTFail("session did not end from immediate EOF")
        }
        XCTAssertEqual(payload.reason, .fileEof)
        let snapshot = await session.snapshot()
        XCTAssertEqual(snapshot.state, .finished)
    }
}
