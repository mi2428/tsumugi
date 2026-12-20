import Foundation
import TsumugiCore
import XCTest

@testable import ShiinaGUI

final class AudioTelemetryTests: XCTestCase {
    private func level(
        _ source: AudioSourceKind = .remote,
        atNs: Int64,
        rms: Double?,
        peak: Double? = nil
    ) -> AudioLevelReading {
        AudioLevelReading(
            source: source,
            streamID: UUID(),
            rmsDbfs: rms,
            peakDbfs: peak,
            atNs: atNs
        )
    }

    private func spectrum(
        _ source: AudioSourceKind = .remote,
        atNs: Int64,
        bins: [Double],
        sampleRate: Double = 48_000
    ) -> SpectrumReading {
        SpectrumReading(
            source: source, streamID: UUID(), bins: bins, atNs: atNs,
            sampleRate: sampleRate)
    }

    func testDbfsMappingClampsAndRejectsInvalid() {
        XCTAssertEqual(AudioTelemetryStore.mapDbfs(0), 1)
        XCTAssertEqual(AudioTelemetryStore.mapDbfs(-60), 0)
        XCTAssertEqual(AudioTelemetryStore.mapDbfs(-30), 0.5)
        XCTAssertNil(AudioTelemetryStore.mapDbfs(-240))
        XCTAssertNil(AudioTelemetryStore.mapDbfs(.nan))
        XCTAssertNil(AudioTelemetryStore.mapDbfs(nil))
    }

    func testPowerHistoryDeduplicatesAndCaps() {
        var store = AudioTelemetryStore()
        store.maxPowerSamples = 3
        let start = Date()
        for index in 0..<5 {
            store.ingest(
                levels: [level(atNs: Int64(index), rms: -12)],
                spectra: [],
                now: start.addingTimeInterval(Double(index) * 0.05),
                deltaTime: 0.05,
                reducedMotion: true
            )
        }
        store.ingest(
            levels: [level(atNs: 2, rms: -3)],
            spectra: [],
            now: start.addingTimeInterval(1),
            deltaTime: 0.05,
            reducedMotion: true
        )
        let history = store.powerSamples(.remote)
        XCTAssertEqual(history.count, 3)
        XCTAssertEqual(history.first?.atNs, 2)
        XCTAssertEqual(history.last?.atNs, 4)
    }

    func testStaleMeterDecaysAndSpectrumSmoothes() {
        var store = AudioTelemetryStore()
        let start = Date()
        store.ingest(
            levels: [level(atNs: 1, rms: 0, peak: 0)],
            spectra: [spectrum(atNs: 1, bins: [1, 0.5, 0])],
            now: start,
            deltaTime: 0.05,
            reducedMotion: false
        )
        XCTAssertEqual(store.powerSamples(.remote).count, 1)
        XCTAssertGreaterThan(store.spectrum(.remote)?.display.first ?? 0, 0)
        store.ingest(
            levels: [],
            spectra: [],
            now: start.addingTimeInterval(2),
            deltaTime: 0.05,
            reducedMotion: false
        )
        XCTAssertTrue(store.isStale(.remote, now: start.addingTimeInterval(2)))
        XCTAssertLessThan(store.meter(.remote)?.display ?? 1, 1)
    }

    func testSpectrumCarriesCaptureRate() {
        var store = AudioTelemetryStore()
        store.ingest(
            levels: [],
            spectra: [spectrum(atNs: 1, bins: [0.2], sampleRate: 22_050)],
            now: Date(),
            deltaTime: 0.05,
            reducedMotion: true
        )
        XCTAssertEqual(store.spectrum(.remote)?.sampleRate, 22_050)
    }

    func testReducedMotionSnapsToTarget() {
        var store = AudioTelemetryStore()
        let start = Date()
        store.ingest(
            levels: [level(atNs: 1, rms: 0)],
            spectra: [spectrum(atNs: 1, bins: [1, 1])],
            now: start,
            deltaTime: 0.05,
            reducedMotion: true
        )
        XCTAssertEqual(store.meter(.remote)?.display, 1)
        XCTAssertEqual(store.spectrum(.remote)?.display, [1, 1])
    }
}
