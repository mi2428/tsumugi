// Speaker attribution by time overlap (SPEC 8.2). Coverage is a time ratio,
// never a model probability, so `confidence` stays nil here.

import Foundation
import Synchronization

public struct SpeakerJoinConfig: Sendable, Equatable {
    /// Best speaker coverage required to commit a single speaker.
    public var coverageThreshold: Double
    /// Required margin between the best and second-best coverage.
    public var marginThreshold: Double
    /// Portion of the range covered by two or more speakers that marks the
    /// attribution as overlap.
    public var overlapThreshold: Double

    public init(
        coverageThreshold: Double = 0.60, marginThreshold: Double = 0.20,
        overlapThreshold: Double = 0.20
    ) {
        self.coverageThreshold = coverageThreshold
        self.marginThreshold = marginThreshold
        self.overlapThreshold = overlapThreshold
    }
}

public enum SpeakerJoin {
    /// Attribute one segment against committed speaker intervals. Token-level
    /// attribution runs when the segment carries usable token timings;
    /// otherwise the whole segment range decides. `labeler` maps the
    /// diarizer-internal index to a session-local label. Returns nil when
    /// there is nothing to attribute (no intervals).
    public static func attribute(
        segment: TranscriptSegment, intervals: [SpeakerInterval],
        labeler: (Int) -> String, config: SpeakerJoinConfig
    ) -> SpeakerAttribution? {
        guard !intervals.isEmpty else { return nil }
        if let tokens = segment.words, tokens.count > 1,
            tokens.allSatisfy({ $0.time.durationNs > 0 })
        {
            return attributeByTokens(
                tokens: tokens, intervals: intervals, labeler: labeler, config: config)
        }
        return attributeByRange(
            range: segment.time, intervals: intervals, labeler: labeler, config: config)
    }

    static func attributeByRange(
        range: TimeSpan, intervals: [SpeakerInterval], labeler: (Int) -> String,
        config: SpeakerJoinConfig
    ) -> SpeakerAttribution? {
        let durations = coverageBySpeaker(range: range, intervals: intervals)
        let total = range.durationNs
        guard total > 0 else { return nil }

        let multiCovered = multiSpeakerCoverageNs(range: range, intervals: intervals)
        if Double(multiCovered) / Double(total) >= config.overlapThreshold {
            let active = durations
                .filter { Double($0.value) / Double(total) >= config.overlapThreshold }
                .map(\.key)
            return SpeakerAttribution(
                kind: .overlap, speakerIDs: active.map(labeler))
        }

        let sorted = durations.sorted { $0.value > $1.value }
        guard let best = sorted.first, best.value > 0 else { return nil }
        let bestCoverage = Double(best.value) / Double(total)
        let secondCoverage = sorted.count > 1 ? Double(sorted[1].value) / Double(total) : 0
        if bestCoverage >= config.coverageThreshold,
            bestCoverage - secondCoverage >= config.marginThreshold
        {
            return SpeakerAttribution(kind: .identified, speakerIDs: [labeler(best.key)])
        }
        return SpeakerAttribution(kind: .unknown)
    }

    static func attributeByTokens(
        tokens: [TimedToken], intervals: [SpeakerInterval], labeler: (Int) -> String,
        config: SpeakerJoinConfig
    ) -> SpeakerAttribution? {
        var durations: [Int: Int64] = [:]
        var unresolvedNs: Int64 = 0
        var totalNs: Int64 = 0
        for token in tokens {
            let total = token.time.durationNs
            guard total > 0 else { continue }
            totalNs += total
            let multiCovered = multiSpeakerCoverageNs(range: token.time, intervals: intervals)
            if Double(multiCovered) / Double(total) >= config.overlapThreshold {
                unresolvedNs += total
                continue
            }
            let sorted = coverageBySpeaker(range: token.time, intervals: intervals)
                .sorted { $0.value > $1.value }
            guard let best = sorted.first, best.value > 0,
                Double(best.value) / Double(total) >= config.coverageThreshold
            else {
                unresolvedNs += total
                continue
            }
            durations[best.key, default: 0] += total
        }
        guard totalNs > 0 else { return SpeakerAttribution(kind: .unknown) }
        if Double(unresolvedNs) / Double(totalNs) >= config.overlapThreshold {
            let involved = durations.keys.map(labeler).sorted()
            return SpeakerAttribution(
                kind: .overlap,
                speakerIDs: involved.isEmpty ? [] : involved)
        }
        let sorted = durations.sorted { $0.value > $1.value }
        guard let best = sorted.first else { return SpeakerAttribution(kind: .unknown) }
        let bestCoverage = Double(best.value) / Double(totalNs)
        let secondCoverage = sorted.count > 1 ? Double(sorted[1].value) / Double(totalNs) : 0
        if bestCoverage >= config.coverageThreshold,
            bestCoverage - secondCoverage >= config.marginThreshold
        {
            return SpeakerAttribution(kind: .identified, speakerIDs: [labeler(best.key)])
        }
        return SpeakerAttribution(kind: .unknown)
    }

    /// Per-speaker covered nanoseconds inside `range`. Intervals are clamped
    /// to the range; overlapping intervals are each counted as-is (their
    /// double-count is measured separately by multiSpeakerCoverageNs).
    static func coverageBySpeaker(
        range: TimeSpan, intervals: [SpeakerInterval]
    ) -> [Int: Int64] {
        var result: [Int: Int64] = [:]
        for interval in intervals {
            guard let hit = range.intersection(with: interval.time) else { continue }
            result[interval.speakerIndex, default: 0] += hit.durationNs
        }
        return result
    }

    /// Nanoseconds of `range` covered by two or more intervals.
    static func multiSpeakerCoverageNs(
        range: TimeSpan, intervals: [SpeakerInterval]
    ) -> Int64 {
        let clipped = intervals.compactMap { range.intersection(with: $0.time) }
        guard clipped.count > 1 else { return 0 }
        let edges = clipped.flatMap { [$0.startNs, $0.endNs] }.sorted()
        var multiNs: Int64 = 0
        for i in 0..<(edges.count - 1) {
            let s = edges[i], e = edges[i + 1]
            guard e > s else { continue }
            let mid = (s + e) / 2
            let active = clipped.filter { $0.startNs <= mid && mid < $0.endNs }.count
            if active >= 2 { multiNs += e - s }
        }
        return multiNs
    }
}

/// Maps diarizer-internal speaker indices to stable session-local labels
/// ("S1", "S2", ...). Labels are never reassigned to a different person: a
/// diarizer restart gets a fresh mapping and the counter keeps increasing,
/// so old labels stay pointing at what they labeled.
public final class SpeakerLabelRegistry: Sendable {
    private struct State {
        var mapping: [Int: String] = [:]
        var nextLabel = 0
    }
    private let state = Mutex(State())

    public init() {}

    public func label(forIndex index: Int) -> String {
        state.withLock { s in
            if let existing = s.mapping[index] { return existing }
            s.nextLabel += 1
            let label = "S\(s.nextLabel)"
            s.mapping[index] = label
            return label
        }
    }

    public func resetForNewEpoch() {
        state.withLock { $0.mapping.removeAll() }
    }
}
