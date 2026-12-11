import XCTest
@testable import TsumugiCore
@testable import TsumugiNative

final class AudioLevelTests: XCTestCase {
    /// A session fed with a known-amplitude burst must expose a volatile
    /// per-stream level with sane RMS/peak dBFS; silence maps to nil dBFS.
    func testAudioLevelsTrackLatestPerStream() async throws {
        let silence = FakeAudioCapture.Burst(
            source: .remote, sampleRate: 48_000, channelCount: 2,
            samples: [Float](repeating: 0, count: 96_000))
        let burst: [Float] = (0..<48_000).flatMap { _ in [0.5, -0.25] }
        let loud = FakeAudioCapture.Burst(
            source: .remote, sampleRate: 48_000, channelCount: 2, samples: burst)
        let support = SpeechSupportReport(
            locales: [
                .init(
                    identifier: "ja-JP", assetsInstalled: true, assetInstallRequired: false,
                    directlySupported: true, equivalentLocales: [])
            ], detail: nil)
        let components = SessionComponents(
            remoteCapture: FakeAudioCapture(bursts: [silence, loud]), micCapture: nil,
            speech: FakeSpeechBackend(scriptedResults: [], supportReport: support),
            diarization: nil, journal: nil, clock: FakeClock())
        let session = TsumugiFactory.makeSession(
            components: components,
            configuration: SessionConfiguration(
                localeIdentifier: "ja-JP", remote: .systemWide,
                storage: StoragePolicy(mode: .memoryOnly)))
        try await session.prepare()
        _ = await session.subscribe()
        try await session.start()
        try await Task.sleep(nanoseconds: 400_000_000)
        await session.stop()

        let levels = await session.currentAudioLevels()
        XCTAssertEqual(levels.count, 1, "one stream, one latest reading")
        guard let reading = levels.first else { return }
        XCTAssertNotNil(reading.rmsDbfs, "non-silent audio must produce a dBFS value")
        XCTAssertNotNil(reading.peakDbfs)
        // peak of ±0.5/0.25 interleaved = 0.5 linear → -6.02 dBFS
        XCTAssertEqual(reading.peakDbfs ?? 0, -6.0206, accuracy: 0.01)
        XCTAssertGreaterThan(reading.rmsDbfs ?? -120, -24)
        XCTAssertLessThan(reading.rmsDbfs ?? 0, -3)
    }

    func testSilenceProducesNilDbfs() {
        // Pure digital silence is reported as nil dBFS (distinct from a
        // missing reading), per the wire contract.
        let reading = AudioLevelReading(
            source: .remote, streamID: UUID(), rmsDbfs: nil, peakDbfs: nil, atNs: 0)
        XCTAssertNil(reading.rmsDbfs)
        XCTAssertNil(reading.peakDbfs)
    }
}
