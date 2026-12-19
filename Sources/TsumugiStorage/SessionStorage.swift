// Session storage layout + export projections: session.json,
// events.jsonl, transcript.md, transcript.srt. Exports are regenerated from
// the journal; volatile text never appears in the default export.

import Foundation
import TsumugiCore

public enum SessionStorage {
    /// Default root: ~/Library/Application Support/Tsumugi/Sessions/.
    public static func defaultSessionsRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("Tsumugi", isDirectory: true)
            .appendingPathComponent("Sessions", isDirectory: true)
    }

    /// Creates a unique session directory `<UTC timestamp>-<UUID>` under
    /// `parent` with 0700 permissions. Never overwrites an existing session.
    public static func createSessionDirectory(
        sessionID: UUID, policy: StoragePolicy, startedAt: Date
    ) throws -> URL {
        let parent = policy.parentDirectory ?? defaultSessionsRoot()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let stamp = formatter.string(from: startedAt)
            .replacingOccurrences(of: ":", with: "-")
        var url = parent.appendingPathComponent("\(stamp)-\(sessionID.uuidString)")
        var attempt = 0
        while FileManager.default.fileExists(atPath: url.path) {
            attempt += 1
            url = parent.appendingPathComponent("\(stamp)-\(sessionID.uuidString)-\(attempt)")
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    public static func writeMetadata(
        to directory: URL, configuration: SessionConfiguration, state: SessionState,
        startedAt: Date?, endedAt: Date?, incomplete: Bool
    ) throws {
        var metadata: [String: Any] = [
            "schemaVersion": 1,
            "sessionID": configuration.sessionID.uuidString,
            "locale": configuration.localeIdentifier,
            "diarization": configuration.diarization.rawValue,
            "state": state.rawValue,
            "incomplete": incomplete,
        ]
        if let startedAt = startedAt {
            metadata["startedAt"] = ISO8601DateFormatter().string(from: startedAt)
        }
        if let endedAt = endedAt {
            metadata["endedAt"] = ISO8601DateFormatter().string(from: endedAt)
        }
        let data = try JSONSerialization.data(
            withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
        try atomicWrite(data, to: directory.appendingPathComponent("session.json"))
    }

    // MARK: - Export projections

    public static func writeMarkdown(
        to directory: URL, segments: [TranscriptSegment], gaps: [AudioGapPayload]
    ) throws {
        var lines = ["# Transcript", ""]
        let ordered = segments.filter(\.textFinal).sorted { lhs, rhs in
            if lhs.time.startNs != rhs.time.startNs { return lhs.time.startNs < rhs.time.startNs }
            if lhs.source != rhs.source { return lhs.source.rawValue < rhs.source.rawValue }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        var gapIterator = gaps.sorted { $0.range.startNs < $1.range.startNs }.makeIterator()
        var nextGap = gapIterator.next()
        for segment in ordered {
            while let gap = nextGap, gap.range.startNs < segment.time.startNs {
                lines.append(markdownGap(gap))
                nextGap = gapIterator.next()
            }
            let label = speakerLabel(segment)
            let time = formatSeconds(Double(segment.time.startNs) / 1_000_000_000)
            lines.append("[\(time)] \(label): \(segment.text)")
        }
        while let gap = nextGap {
            lines.append(markdownGap(gap))
            nextGap = gapIterator.next()
        }
        let payload = lines.joined(separator: "\n") + "\n"
        try atomicWrite(Data(payload.utf8), to: directory.appendingPathComponent("transcript.md"))
    }

    public static func writeSRT(
        to directory: URL, segments: [TranscriptSegment]
    ) throws {
        // Original times are never rewritten to hide overlap;
        // players may render overlapping cues differently.
        let ordered = segments.filter(\.textFinal).sorted { $0.time.startNs < $1.time.startNs }
        var payload = ""
        for (index, segment) in ordered.enumerated() {
            let start = srtTimecode(segment.time.startNs)
            let end = srtTimecode(max(segment.time.endNs, segment.time.startNs + 1_000_000))
            payload += "\(index + 1)\n\(start) --> \(end)\n\(speakerLabel(segment)): \(segment.text)\n\n"
        }
        try atomicWrite(Data(payload.utf8), to: directory.appendingPathComponent("transcript.srt"))
    }

    static func speakerLabel(_ segment: TranscriptSegment) -> String {
        switch segment.speaker.kind {
        case .selfUser: return "Me"
        case .remote: return "Remote"
        case .identified, .overlap, .unknown:
            let ids = segment.speaker.speakerIDs.joined(separator: "+")
            return ids.isEmpty ? "Unknown" : ids
        }
    }

    static func markdownGap(_ gap: AudioGapPayload) -> String {
        let time = formatSeconds(Double(gap.range.startNs) / 1_000_000_000)
        let duration = Double(gap.range.durationNs) / 1_000_000_000
        return "[\(time)] [gap \(String(format: "%.2f", duration))s: \(gap.reason)]"
    }

    public static func formatSeconds(_ value: Double) -> String {
        let minutes = Int(value) / 60
        let seconds = value.truncatingRemainder(dividingBy: 60)
        return String(format: "%02d:%06.3f", minutes, seconds)
    }

    public static func srtTimecode(_ ns: Int64) -> String {
        let totalMs = max(0, ns) / 1_000_000
        let hours = totalMs / 3_600_000
        let minutes = (totalMs % 3_600_000) / 60_000
        let seconds = (totalMs % 60_000) / 1000
        let ms = totalMs % 1000
        return String(format: "%02d:%02d:%02d,%03d", hours, minutes, seconds, ms)
    }

    static func atomicWrite(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        try data.write(to: temp, options: [.atomic])
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: temp)
        if FileManager.default.fileExists(atPath: url.path) == false {
            try FileManager.default.moveItem(at: temp, to: url)
        }
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
