import XCTest
@testable import TsumugiCore

final class SampleConverterRateTests: XCTestCase {
    /// 48 kHz stereo -> 16 kHz mono (the diarization path) must convert
    /// without crashing and keep the session identity.
    func testRateConversionStereoToMono() throws {
        let converter = try SampleConverter(
            from: AudioFormat(sampleRate: 48_000, channelCount: 2),
            to: AudioFormat(sampleRate: 16_000, channelCount: 1))
        let frames = 960
        var samples = [Float]()
        samples.reserveCapacity(frames * 2)
        for frame in 0..<frames {
            samples.append(Float(frame % 7) * 0.01)
            samples.append(-Float(frame % 5) * 0.01)
        }
        let chunk = AudioChunk(
            source: .remote, streamID: UUID(), epoch: 0, sequence: 4, hostTimeNs: 1,
            sessionTimeNs: 42, format: AudioFormat(sampleRate: 48_000, channelCount: 2),
            frameCount: frames, samples: samples)
        let converted = try converter.convert(chunk)
        XCTAssertEqual(converted.format.sampleRate, 16_000)
        XCTAssertEqual(converted.format.channelCount, 1)
        XCTAssertEqual(converted.sequence, 4)
        XCTAssertEqual(converted.sessionTimeNs, 42)
        XCTAssertGreaterThan(converted.frameCount, 200)
        XCTAssertLessThan(converted.frameCount, 400)
    }

    /// The live pipeline converts every chunk through the same stateful
    /// AVAudioConverter; 100 sequential conversions must stay in range.
    func testSequentialRateConversionsMatchLivePipeline() throws {
        let converter = try SampleConverter(
            from: AudioFormat(sampleRate: 48_000, channelCount: 2),
            to: AudioFormat(sampleRate: 16_000, channelCount: 1))
        let frames = 960
        var samples = [Float]()
        samples.reserveCapacity(frames * 2)
        for frame in 0..<frames {
            samples.append(Float(frame % 7) * 0.01)
            samples.append(-Float(frame % 5) * 0.01)
        }
        for sequence in 0..<100 {
            let chunk = AudioChunk(
                source: .remote, streamID: UUID(), epoch: 0, sequence: Int64(sequence),
                hostTimeNs: 1, sessionTimeNs: Int64(sequence) * 20_000_000,
                format: AudioFormat(sampleRate: 48_000, channelCount: 2),
                frameCount: frames, samples: samples)
            let converted = try converter.convert(chunk)
            XCTAssertEqual(converted.format, AudioFormat(sampleRate: 16_000, channelCount: 1))
            XCTAssertGreaterThan(converted.frameCount, 100)
        }
    }
}
