// Pure audio telemetry state for the GUI: meter ballistics, RMS history, and
// smoothed FFT bands. The library reports volatile readings at the capture
// chunk cadence; this store samples them on the UI tick.

import Foundation
import TsumugiCore

public struct PowerSample: Sendable, Equatable {
    public var atNs: Int64
    public var rmsDbfs: Double?

    public init(atNs: Int64, rmsDbfs: Double?) {
        self.atNs = atNs
        self.rmsDbfs = rmsDbfs
    }
}

public struct AudioMeterState: Sendable, Equatable {
    public var target: Double = 0
    public var display: Double = 0
    public var peak: Double = 0
    public var peakHoldUntil: Date?
    public var lastRmsDbfs: Double?
    public var clipped: Bool = false
    public var lastSampleAt: Date?
    public var lastAtNs: Int64?

    public init() {}
}

public struct SpectrumFrame: Sendable, Equatable {
    public var bins: [Double] = []
    public var display: [Double] = []
    public var peaks: [Double] = []
    public var atNs: Int64 = 0
    public var sampleRate: Double = 48_000
    public var lastUpdate: Date?

    public init() {}
}

public struct AudioTelemetryStore: Sendable {
    public static let dbfsFloor: Double = -60
    public static let staleAfter: TimeInterval = 1.0
    public static let peakHoldSeconds: TimeInterval = 0.3
    public static let attackTau: TimeInterval = 0.040
    public static let releaseTau: TimeInterval = 0.180
    public static let spectrumAttackTau: TimeInterval = 0.050
    public static let spectrumReleaseTau: TimeInterval = 0.220

    public private(set) var meters: [AudioSourceKind: AudioMeterState] = [:]
    public private(set) var power: [AudioSourceKind: [PowerSample]] = [:]
    public private(set) var spectra: [AudioSourceKind: SpectrumFrame] = [:]
    public var maxPowerSamples: Int = 600

    public init() {}

    public mutating func reset() {
        meters.removeAll()
        power.removeAll()
        spectra.removeAll()
    }

    public mutating func stopLive(now: Date) {
        for source in meters.keys {
            var meter = meters[source] ?? AudioMeterState()
            meter.target = 0
            meter.display = 0
            meter.peak = 0
            meter.lastSampleAt = now
            meters[source] = meter
        }
        for source in spectra.keys {
            var frame = spectra[source] ?? SpectrumFrame()
            for index in frame.display.indices {
                frame.display[index] = 0
                frame.peaks[index] = 0
            }
            spectra[source] = frame
        }
    }

    public mutating func ingest(
        levels: [AudioLevelReading],
        spectra readings: [SpectrumReading],
        now: Date,
        deltaTime: TimeInterval,
        reducedMotion: Bool
    ) {
        let clampedDelta = min(max(deltaTime, 0), 0.25)
        var latestLevels: [AudioSourceKind: AudioLevelReading] = [:]
        for reading in levels {
            if let previous = latestLevels[reading.source],
                previous.atNs >= reading.atNs
            {
                continue
            }
            latestLevels[reading.source] = reading
        }

        let meterSources = Set(meters.keys).union(latestLevels.keys)
        for source in meterSources {
            var meter = meters[source] ?? AudioMeterState()
            if let reading = latestLevels[source],
                meter.lastAtNs.map({ reading.atNs > $0 }) ?? true
            {
                ingestLevel(reading, into: &meter, now: now)
                appendPower(reading, source: source)
            }
            advanceMeter(&meter, now: now, deltaTime: clampedDelta, reducedMotion: reducedMotion)
            meters[source] = meter
        }

        var latestSpectra: [AudioSourceKind: SpectrumReading] = [:]
        for reading in readings {
            if let previous = latestSpectra[reading.source],
                previous.atNs >= reading.atNs
            {
                continue
            }
            latestSpectra[reading.source] = reading
        }

        let spectrumSources = Set(spectra.keys).union(latestSpectra.keys)
        for source in spectrumSources {
            var frame = spectra[source] ?? SpectrumFrame()
            if let reading = latestSpectra[source],
                frame.lastUpdate == nil || reading.atNs > frame.atNs
            {
                frame.bins = reading.bins
                frame.atNs = reading.atNs
                frame.sampleRate = reading.sampleRate
                frame.lastUpdate = now
                resize(&frame, count: reading.bins.count)
            }
            advanceSpectrum(&frame, now: now, deltaTime: clampedDelta, reducedMotion: reducedMotion)
            spectra[source] = frame
        }
    }

    public func isStale(_ source: AudioSourceKind, now: Date) -> Bool {
        guard let last = meters[source]?.lastSampleAt else { return true }
        return now.timeIntervalSince(last) > Self.staleAfter
    }

    public func meter(_ source: AudioSourceKind) -> AudioMeterState? {
        meters[source]
    }

    public func powerSamples(_ source: AudioSourceKind) -> [PowerSample] {
        power[source] ?? []
    }

    public func spectrum(_ source: AudioSourceKind) -> SpectrumFrame? {
        spectra[source]
    }

    public static func mapDbfs(_ decibels: Double?) -> Double? {
        guard let decibels, decibels.isFinite, decibels >= -120, decibels <= 0 else {
            return nil
        }
        return min(max((decibels - dbfsFloor) / -dbfsFloor, 0), 1)
    }

    private mutating func ingestLevel(
        _ reading: AudioLevelReading,
        into meter: inout AudioMeterState,
        now: Date
    ) {
        meter.lastAtNs = reading.atNs
        meter.lastSampleAt = now
        let level = Self.mapDbfs(reading.rmsDbfs) ?? 0
        meter.target = level
        meter.lastRmsDbfs = reading.rmsDbfs.flatMap {
            $0.isFinite && $0 >= Self.dbfsFloor ? $0 : nil
        }

        if let peak = Self.mapDbfs(reading.peakDbfs) {
            if peak >= meter.peak || meter.peakHoldUntil == nil
                || now >= (meter.peakHoldUntil ?? .distantPast)
            {
                meter.peak = peak
            }
            if peak >= 0.995 {
                meter.clipped = true
            }
            meter.peakHoldUntil = now.addingTimeInterval(Self.peakHoldSeconds)
        }
    }

    private mutating func appendPower(_ reading: AudioLevelReading, source: AudioSourceKind) {
        var samples = power[source] ?? []
        if samples.last.map({ reading.atNs > $0.atNs }) ?? true {
            samples.append(PowerSample(atNs: reading.atNs, rmsDbfs: reading.rmsDbfs))
            if samples.count > maxPowerSamples {
                samples.removeFirst(samples.count - maxPowerSamples)
            }
            power[source] = samples
        }
    }

    private func advanceMeter(
        _ meter: inout AudioMeterState,
        now: Date,
        deltaTime: TimeInterval,
        reducedMotion: Bool
    ) {
        let stale = meter.lastSampleAt.map { now.timeIntervalSince($0) > Self.staleAfter } ?? true
        let target = stale ? 0 : meter.target
        if reducedMotion {
            meter.display = target
        } else {
            let tau = target > meter.display ? Self.attackTau : Self.releaseTau
            let alpha = 1 - exp(-deltaTime / tau)
            meter.display += (target - meter.display) * alpha
        }
        if let hold = meter.peakHoldUntil, now > hold {
            meter.peak = max(meter.peak - 0.02, meter.display)
        }
        if stale {
            meter.peak = max(meter.peak - 0.02, 0)
        }
    }

    private func advanceSpectrum(
        _ frame: inout SpectrumFrame,
        now: Date,
        deltaTime: TimeInterval,
        reducedMotion: Bool
    ) {
        guard !frame.display.isEmpty else { return }
        let stale = frame.lastUpdate.map { now.timeIntervalSince($0) > Self.staleAfter } ?? true
        if stale {
            for index in frame.bins.indices {
                frame.bins[index] = 0
            }
        }
        let attack = 1 - exp(-deltaTime / Self.spectrumAttackTau)
        let release = 1 - exp(-deltaTime / Self.spectrumReleaseTau)
        for index in frame.display.indices {
            let target = index < frame.bins.count ? frame.bins[index] : 0
            if reducedMotion {
                frame.display[index] = target
            } else {
                let alpha = target > frame.display[index] ? attack : release
                frame.display[index] += (target - frame.display[index]) * alpha
            }
            frame.peaks[index] = max(frame.display[index], frame.peaks[index] - deltaTime * 0.35)
        }
    }

    private func resize(_ frame: inout SpectrumFrame, count: Int) {
        if frame.display.count != count {
            frame.display = Array(repeating: 0, count: count)
            frame.peaks = Array(repeating: 0, count: count)
        }
    }
}
