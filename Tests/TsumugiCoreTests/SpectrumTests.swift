// Speech spectrum analyzer contract: Hann-windowed vDSP FFT folded to 64
// equal-width linear bands over 0 Hz..Nyquist, normalized to 0..1 (full-scale
// tone peaks near 1, digital silence stays at 0). Bins are latest-value
// telemetry only.

import XCTest
@testable import TsumugiCore

final class SpectrumTests: XCTestCase {
    private func withSpectrum(
        _ samples: [Float], sampleRate: Double, channels: Int = 1, _ body: ([Double]) -> Void
    ) {
        samples.withUnsafeBufferPointer { buffer in
            body(
                SpeechSpectrum.bins(
                    samples: buffer, sampleRate: sampleRate, channelCount: channels))
        }
    }

    /// Deterministic uniform pseudo-noise in [0, 0.5).
    private func pseudoNoise(count: Int) -> [Float] {
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        var samples = [Float](repeating: 0, count: count)
        for i in 0..<count {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            samples[i] =
                Float(Double(bitPattern: (seed >> 11) | 0x3FF0_0000_0000_0000) - 1.0) * 0.5
        }
        return samples
    }

    func testSine440ConcentratesEnergyInLowBins() {
        let sampleRate = 48000.0
        let count = 4096
        var samples = [Float](repeating: 0, count: count)
        let omega = Float(2 * Double.pi * 440 / sampleRate)
        for i in 0..<count { samples[i] = 0.9 * sin(omega * Float(i)) }

        withSpectrum(samples, sampleRate: sampleRate) { bins in
            XCTAssertEqual(bins.count, 64)
            for bin in bins {
                XCTAssertGreaterThanOrEqual(bin, 0)
                XCTAssertLessThanOrEqual(bin, 1)
            }
            // 440 Hz sits in band 1 (375 Hz/bin at 48 kHz); Hann leakage keeps
            // the peak within the first few low bands.
            let peak = bins.max() ?? 0
            let peakIndex = bins.firstIndex(of: peak) ?? -1
            XCTAssertLessThanOrEqual(peakIndex, 4, "440 Hz peaked in band \(peakIndex)")
            XCTAssertGreaterThan(peak, 0.5)
            // Essentially no energy above the low bands.
            XCTAssertLessThan(bins[16...].reduce(0, +), 0.01)
        }
    }

    /// Capture chunks are interleaved. A 440 Hz tone in both channels must
    /// still land in band 1 at a 48 kHz frame rate; analyzing L,R,L,R as one
    /// 48 kHz stream would place it in band 0.
    func testStereoInterleavedToneKeepsCaptureRateBands() {
        let sampleRate = 48000.0
        let frames = 4096
        var samples = [Float](repeating: 0, count: frames * 2)
        let omega = Float(2 * Double.pi * 440 / sampleRate)
        for frame in 0..<frames {
            let value = 0.9 * sin(omega * Float(frame))
            samples[frame * 2] = value
            samples[frame * 2 + 1] = value
        }

        withSpectrum(samples, sampleRate: sampleRate, channels: 2) { bins in
            XCTAssertEqual(bins.count, 64)
            let peak = bins.max() ?? 0
            let peakIndex = bins.firstIndex(of: peak) ?? -1
            XCTAssertEqual(peakIndex, 1, "440 Hz stereo peaked in band \(peakIndex)")
            XCTAssertGreaterThan(peak, 0.5)
            XCTAssertLessThan(bins[16...].reduce(0, +), 0.01)
        }
    }

    /// A tone present in only one channel is attenuated by the mono mixdown
    /// but stays in the correct band.
    func testOneSidedStereoToneStaysInBand() {
        let sampleRate = 48000.0
        let frames = 4096
        var samples = [Float](repeating: 0, count: frames * 2)
        let omega = Float(2 * Double.pi * 1000 / sampleRate)
        for frame in 0..<frames {
            samples[frame * 2] = sin(omega * Float(frame))
        }

        withSpectrum(samples, sampleRate: sampleRate, channels: 2) { bins in
            let peak = bins.max() ?? 0
            let peakIndex = bins.firstIndex(of: peak) ?? -1
            XCTAssertEqual(peakIndex, 2, "1 kHz one-sided peaked in band \(peakIndex)")
            XCTAssertEqual(peak, 0.5, accuracy: 0.05)
        }
    }

    /// Normal speech is far below full scale; the analyzer must still emit
    /// non-zero bins (the TUI scales them separately).
    func testLowAmplitudeToneIsNonZero() {
        let sampleRate = 48000.0
        let frames = 4096
        var samples = [Float](repeating: 0, count: frames)
        let omega = Float(2 * Double.pi * 1000 / sampleRate)
        for frame in 0..<frames {
            samples[frame] = 0.03 * sin(omega * Float(frame))
        }

        withSpectrum(samples, sampleRate: sampleRate) { bins in
            let peak = bins.max() ?? 0
            let peakIndex = bins.firstIndex(of: peak) ?? -1
            XCTAssertEqual(peakIndex, 2, "1 kHz peaked in band \(peakIndex)")
            XCTAssertGreaterThan(peak, 0.01)
        }
    }

    func testSilenceYieldsNearZeroBins() {
        withSpectrum([Float](repeating: 0, count: 4096), sampleRate: 48000) { bins in
            XCTAssertEqual(bins.count, 64)
            for bin in bins {
                XCTAssertLessThan(bin, 0.01, "silence must stay near zero, got \(bin)")
            }
        }
    }

    func testBinsLengthAndRangeHoldForBroadbandNoise() {
        withSpectrum(pseudoNoise(count: 4096), sampleRate: 48000) { bins in
            XCTAssertEqual(bins.count, 64)
            for bin in bins {
                XCTAssertGreaterThanOrEqual(bin, 0)
                XCTAssertLessThanOrEqual(bin, 1)
            }
        }
    }

    /// Worker chunks are not power-of-two sized (max ~15k frames); the FFT
    /// must zero-pad and still localize a tone in the right band.
    func testNonPowerOfTwoChunkLocalizesTone() {
        let sampleRate = 48000.0
        let count = 15360
        var samples = [Float](repeating: 0, count: count)
        let omega = Float(2 * Double.pi * 1000 / sampleRate)
        for i in 0..<count { samples[i] = sin(omega * Float(i)) }

        withSpectrum(samples, sampleRate: sampleRate) { bins in
            XCTAssertEqual(bins.count, 64)
            for bin in bins {
                XCTAssertGreaterThanOrEqual(bin, 0)
                XCTAssertLessThanOrEqual(bin, 1)
            }
            // 1000 Hz falls into band 2 (750-1125 Hz at 48 kHz).
            let peak = bins.max() ?? 0
            let peakIndex = bins.firstIndex(of: peak) ?? -1
            XCTAssertEqual(peakIndex, 2, "1 kHz peaked in band \(peakIndex)")
            XCTAssertGreaterThan(peak, 0.5)
        }
    }

    func testTinyChunkStaysFiniteAndBounded() {
        withSpectrum(
            [Float](arrayLiteral: 0.1, 0.2, 0.1, -0.1, 0.05, 0.0, -0.05, 0.1, 0.2, -0.1),
            sampleRate: 48000
        ) { bins in
            XCTAssertEqual(bins.count, 64)
            for bin in bins {
                XCTAssertTrue(bin.isFinite)
                XCTAssertGreaterThanOrEqual(bin, 0)
                XCTAssertLessThanOrEqual(bin, 1)
            }
        }
    }

    func testDegenerateInputYieldsZeroBins() {
        withSpectrum([0.5], sampleRate: 48000) { bins in
            XCTAssertEqual(bins, [Double](repeating: 0, count: 64))
        }
        withSpectrum([Float](repeating: 0.1, count: 256), sampleRate: 0) { bins in
            XCTAssertEqual(bins, [Double](repeating: 0, count: 64))
        }
    }
}
