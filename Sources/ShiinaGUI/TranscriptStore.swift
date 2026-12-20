// Client-side transcript reduction for the GUI. This mirrors the Rust TUI's
// revision/tombstone/retention rules so a partial update can never overwrite a
// newer final result or revive a removed segment.

import Foundation
import TsumugiCore

public struct GapMarker: Identifiable, Sendable, Equatable {
    public var id: String
    public var startNs: Int64
    public var source: AudioSourceKind
    public var label: String

    public init(
        id: String = UUID().uuidString, startNs: Int64, source: AudioSourceKind, label: String
    ) {
        self.id = id
        self.startNs = startNs
        self.source = source
        self.label = label
    }
}

public enum TranscriptRow: Identifiable, Sendable, Equatable {
    case segment(TranscriptSegment)
    case marker(GapMarker)

    public var id: String {
        switch self {
        case .segment(let segment): return "seg-\(segment.id.uuidString)"
        case .marker(let marker): return "gap-\(marker.id)"
        }
    }

    public var startNs: Int64 {
        switch self {
        case .segment(let segment): return segment.time.startNs
        case .marker(let marker): return marker.startNs
        }
    }
}

public struct TranscriptStore: Sendable {
    public var maxSegments: Int = 1000
    public var maxMarkers: Int = 128

    private var entries: [UUID: TranscriptSegment] = [:]
    private var tombstones: [UUID: Int64] = [:]
    private var markers: [GapMarker] = []
    public private(set) var evictions: Int = 0

    public init() {}

    public var count: Int { entries.count }

    public var segments: [TranscriptSegment] {
        entries.values.sorted(by: Self.sortSegments)
    }

    public mutating func replace(
        final finalSegments: [TranscriptSegment],
        volatile volatileSegments: [TranscriptSegment]
    ) {
        entries.removeAll()
        tombstones.removeAll()
        markers.removeAll()
        evictions = 0
        for segment in finalSegments {
            _ = upsert(segment)
        }
        for segment in volatileSegments {
            _ = upsert(segment)
        }
    }

    @discardableResult
    public mutating func upsert(_ segment: TranscriptSegment) -> Bool {
        if let tombstone = tombstones[segment.id], segment.revision <= tombstone {
            return false
        }
        if let existing = entries[segment.id], segment.revision <= existing.revision {
            return false
        }
        entries[segment.id] = segment
        enforceRetention()
        return true
    }

    @discardableResult
    public mutating func remove(id: UUID, revision: Int64) -> Bool {
        let tombstone = max(tombstones[id] ?? Int64.min, revision)
        tombstones[id] = tombstone
        return entries.removeValue(forKey: id) != nil
    }

    public mutating func addMarker(_ marker: GapMarker) {
        markers.append(marker)
        markers.sort { lhs, rhs in
            if lhs.startNs != rhs.startNs { return lhs.startNs < rhs.startNs }
            return lhs.id < rhs.id
        }
        if markers.count > maxMarkers {
            markers.removeFirst(markers.count - maxMarkers)
        }
    }

    public func rows(filter: AudioSourceKind?) -> [TranscriptRow] {
        let visibleSegments = entries.values
            .filter { filter == nil || $0.source == filter }
            .sorted(by: Self.sortSegments)
        let visibleMarkers =
            markers
            .filter { filter == nil || $0.source == filter }
            .sorted { $0.startNs < $1.startNs }

        var rows: [TranscriptRow] = []
        rows.reserveCapacity(visibleSegments.count + visibleMarkers.count)
        var segmentIndex = 0
        var markerIndex = 0
        while segmentIndex < visibleSegments.count || markerIndex < visibleMarkers.count {
            let segment =
                segmentIndex < visibleSegments.count
                ? visibleSegments[segmentIndex] : nil
            let marker =
                markerIndex < visibleMarkers.count
                ? visibleMarkers[markerIndex] : nil
            if let marker, let segment, marker.startNs < segment.time.startNs {
                rows.append(.marker(marker))
                markerIndex += 1
            } else if let marker, segment == nil {
                rows.append(.marker(marker))
                markerIndex += 1
            } else if let segment {
                rows.append(.segment(segment))
                segmentIndex += 1
            }
        }
        return rows
    }

    private mutating func enforceRetention() {
        while entries.count > maxSegments {
            guard
                let oldest = entries.values.min(by: { lhs, rhs in
                    if lhs.time.startNs != rhs.time.startNs {
                        return lhs.time.startNs < rhs.time.startNs
                    }
                    if lhs.source.rawValue != rhs.source.rawValue {
                        return lhs.source.rawValue < rhs.source.rawValue
                    }
                    if lhs.streamID != rhs.streamID {
                        return lhs.streamID.uuidString < rhs.streamID.uuidString
                    }
                    return lhs.id.uuidString < rhs.id.uuidString
                })
            else { break }
            entries.removeValue(forKey: oldest.id)
            tombstones[oldest.id] = max(tombstones[oldest.id] ?? Int64.min, oldest.revision)
            evictions += 1
        }
    }

    private static func sortSegments(_ lhs: TranscriptSegment, _ rhs: TranscriptSegment) -> Bool {
        if lhs.time.startNs != rhs.time.startNs {
            return lhs.time.startNs < rhs.time.startNs
        }
        if lhs.source.rawValue != rhs.source.rawValue {
            return lhs.source.rawValue < rhs.source.rawValue
        }
        if lhs.streamID != rhs.streamID {
            return lhs.streamID.uuidString < rhs.streamID.uuidString
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }
}

public enum TranscriptText {
    // Control characters become spaces; ANSI escape sequences are dropped.
    public static func sanitize(_ text: String) -> String {
        var output = String()
        output.reserveCapacity(text.count)
        var scalars = text.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            if scalar.value == 0x1B {
                while let next = scalars.next() {
                    if (next.isASCII && next.properties.isAlphabetic) || next.value == 0x9C
                        || next.value == 0x07
                    {
                        break
                    }
                }
                continue
            }
            if scalar.properties.generalCategory == .control {
                output.append(" ")
            } else {
                output.unicodeScalars.append(scalar)
            }
        }
        return output
    }
}

extension TranscriptSegment {
    public var shiinaSpeakerDisplay: String? {
        switch speaker.kind {
        case .selfUser:
            return "Self (assumed)"
        case .overlap:
            return "Overlap"
        case .identified, .remote:
            return speaker.speakerIDs.isEmpty ? nil : shiinaSpeakerLabel
        case .unknown:
            return speaker.speakerIDs.isEmpty ? nil : shiinaSpeakerLabel
        }
    }

    public var shiinaSpeakerLabel: String {
        let ids = speaker.speakerIDs.sorted()
        guard let first = ids.first else { return "Unknown" }
        if ids.count > 1 {
            return "Speakers " + ids.joined(separator: "+")
        }
        let digits = first.filter(\.isNumber)
        if let number = Int(digits) {
            return String(format: "Speaker %02d", number)
        }
        return "Speaker \(first)"
    }

    public var shiinaTimestamp: String {
        let seconds = max(0, time.startNs / 1_000_000_000)
        let hours = seconds / 3600
        let minutes = (seconds / 60) % 60
        let remainder = seconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainder)
        }
        return String(format: "%02d:%02d", minutes, remainder)
    }

    public var shiinaDuration: String {
        let seconds = Double(max(0, time.durationNs)) / 1_000_000_000
        if seconds < 10 {
            return String(format: "%.1fs", seconds)
        }
        if seconds < 60 {
            return String(format: "%.0fs", seconds)
        }
        let whole = Int(seconds)
        return "\(whole / 60)m\(String(format: "%02d", whole % 60))s"
    }
}

/// Formats segment start times as local wall-clock text for transcript rows.
public enum TranscriptWallClock {
    /// A Gregorian calendar pinned to the current time zone, reused across rows.
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }()

    /// Returns the session start plus the segment offset as 24-hour local `HH:mm:ss`,
    /// or nil when the session start is unknown.
    public static func format(startedAt: Date?, startNs: Int64) -> String? {
        guard let startedAt else { return nil }
        let offsetNs = Double(max(0, startNs))
        let date = startedAt.addingTimeInterval(offsetNs / 1_000_000_000)
        let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
        guard let hour = parts.hour, let minute = parts.minute, let second = parts.second else {
            return nil
        }
        return String(format: "%02d:%02d:%02d", hour, minute, second)
    }
}

extension TranscriptSegment {
    /// Returns the segment's local wall-clock start as 24-hour `HH:mm:ss`, or nil
    /// when the session start is unknown.
    public func shiinaWallClock(startedAt: Date?) -> String? {
        TranscriptWallClock.format(startedAt: startedAt, startNs: time.startNs)
    }
}
