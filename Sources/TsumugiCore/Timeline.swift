// Session clock + host-time mapping (SPEC section 6).

import Foundation
import Synchronization

/// Dispatch-time backed monotonic clock. Production default.
public struct HostClock: SessionClock {
    public init() {}

    public func monotonicNs() -> Int64 {
        Int64(clamping: DispatchTime.now().uptimeNanoseconds)
    }
}

/// Fixed-offset clock for tests and file input replay.
public final class ManualClock: SessionClock, Sendable {
    private let state = Mutex<Int64>(0)

    public init(initialNs: Int64 = 0) {
        state.withLock { $0 = initialNs }
    }

    public func monotonicNs() -> Int64 {
        state.withLock { $0 }
    }

    public func advance(by ns: Int64) {
        state.withLock { $0 += ns }
    }
}

/// Maps producer host-time nanoseconds onto the session timeline
/// (sessionTime = hostTime - origin). Each capture stream owns one mapper;
/// captures supply host time that equals wall time for realtime sources and
/// sample-derived time for paced file sources, so one rule covers both.
public struct SessionTimeMapper: Sendable {
    public let originNs: Int64

    public init(originNs: Int64) {
        self.originNs = originNs
    }

    public func sessionTime(_ hostTimeNs: Int64) -> Int64 {
        hostTimeNs - originNs
    }
}

/// Frame math for integer-nanosecond sample positions. Keeps rounding
/// deterministic: sample n maps to round(n * 1e9 / rate) so successive
/// chunks never accumulate per-chunk drift (SPEC 6).
public enum SampleTimeline {
    public static func ns(forSample sample: Int64, sampleRate: Double) -> Int64 {
        Int64((Double(sample) * 1_000_000_000.0 / sampleRate).rounded())
    }

    public static func sample(forNs ns: Int64, sampleRate: Double) -> Int64 {
        Int64((Double(ns) * sampleRate / 1_000_000_000.0).rounded())
    }

    public static func span(forSampleRange range: Range<Int64>, sampleRate: Double) -> TimeSpan {
        TimeSpan(
            startNs: ns(forSample: range.lowerBound, sampleRate: sampleRate),
            endNs: ns(forSample: range.upperBound, sampleRate: sampleRate))
    }
}
