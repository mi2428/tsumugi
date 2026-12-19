import XCTest
@testable import TsumugiCore
@testable import TsumugiNative

final class SpectrumPipelineTests: XCTestCase {
    /// End-to-end Core path: interleaved stereo capture -> ring -> stream
    /// worker -> vDSP FFT -> volatile spectrum reading. The mono mixdown must
    /// keep a 440 Hz tone in band 1 at the 48 kHz frame rate.
    func testStereoCaptureYieldsCaptureRateBands() async throws {
        let sampleRate = 48_000.0
        let frames = 9_600
        var samples = [Float](repeating: 0, count: frames * 2)
        let omega = Float(2 * Double.pi * 440 / sampleRate)
        for frame in 0..<frames {
            let value = 0.9 * sin(omega * Float(frame))
            samples[frame * 2] = value
            samples[frame * 2 + 1] = value
        }
        let burst = FakeAudioCapture.Burst(
            source: .remote, sampleRate: sampleRate, channelCount: 2, samples: samples)
        let support = SpeechSupportReport(
            locales: [
                .init(
                    identifier: "ja-JP", assetsInstalled: true, assetInstallRequired: false,
                    directlySupported: true, equivalentLocales: [])
            ], detail: nil)
        let components = SessionComponents(
            remoteCapture: FakeAudioCapture(bursts: [burst]), micCapture: nil,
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

        let readings = await session.currentSpectrum()
        await session.stop()
        XCTAssertEqual(readings.count, 1, "one stream, one latest reading")
        guard let reading = readings.first else { return XCTFail("no spectrum reading") }
        XCTAssertEqual(reading.source, .remote)
        XCTAssertEqual(reading.bins.count, SpeechSpectrum.bandCount)
        let peak = reading.bins.max() ?? 0
        let peakIndex = reading.bins.firstIndex(of: peak) ?? -1
        XCTAssertEqual(peakIndex, 1, "440 Hz stereo peaked in band \(peakIndex)")
        XCTAssertGreaterThan(peak, 0.5)
    }
}
