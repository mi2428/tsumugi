import XCTest
@testable import TsumugiCore
@testable import TsumugiAudio

final class AudioTests: XCTestCase {
    func testFoldToMonoAveragesChannels() {
        let samples: [Float] = [0.0, 1.0, 0.5, -0.5, 1.0, -1.0]
        let mono = SampleConverter.foldToMono(samples, channels: 2)
        XCTAssertEqual(mono, [0.5, 0.0, 0.0])
    }

    func testSampleTimelineIsConsistentBothDirections() {
        let rate = 48_000.0
        for sample in stride(from: Int64(0), through: 480_000, by: 480) {
            let ns = SampleTimeline.ns(forSample: sample, sampleRate: rate)
            let back = SampleTimeline.sample(forNs: ns, sampleRate: rate)
            XCTAssertEqual(abs(back - sample) <= 1, true, "roundtrip drifted at \(sample)")
        }
        XCTAssertEqual(SampleTimeline.ns(forSample: 48_000, sampleRate: rate), 1_000_000_000)
    }

    func testSampleConverterPassthroughKeepsIdentity() throws {
        let converter = try SampleConverter(
            from: AudioFormat(sampleRate: 16_000, channelCount: 1),
            to: AudioFormat(sampleRate: 16_000, channelCount: 1))
        let chunk = AudioChunk(
            source: .remote, streamID: UUID(), epoch: 0, sequence: 3, hostTimeNs: 10,
            sessionTimeNs: 500, format: AudioFormat(sampleRate: 16_000, channelCount: 1),
            frameCount: 4, samples: [0, 0.25, -0.25, 1])
        let converted = try converter.convert(chunk)
        XCTAssertEqual(converted.format, chunk.format)
        XCTAssertEqual(converted.sequence, 3)
        XCTAssertEqual(converted.sessionTimeNs, 500)
        XCTAssertEqual(converted.samples, chunk.samples)
    }

    func testSampleConverterFoldsStereoToMono() throws {
        let converter = try SampleConverter(
            from: AudioFormat(sampleRate: 48_000, channelCount: 2),
            to: AudioFormat(sampleRate: 48_000, channelCount: 1))
        let chunk = AudioChunk(
            source: .remote, streamID: UUID(), epoch: 0, sequence: 0, hostTimeNs: 0,
            sessionTimeNs: 0, format: AudioFormat(sampleRate: 48_000, channelCount: 2),
            frameCount: 2, samples: [0.0, 1.0, 0.5, -0.5])
        let converted = try converter.convert(chunk)
        XCTAssertEqual(converted.format.channelCount, 1)
        XCTAssertEqual(converted.frameCount, 2)
        XCTAssertEqual(converted.samples, [0.5, 0.0])
    }

    func testSampleConverterRejectsUpmix() {
        XCTAssertThrowsError(
            try SampleConverter(
                from: AudioFormat(sampleRate: 48_000, channelCount: 1),
                to: AudioFormat(sampleRate: 48_000, channelCount: 2))
        )
    }
}
