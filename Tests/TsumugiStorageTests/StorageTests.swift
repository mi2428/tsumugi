import XCTest
import TsumugiCore
@testable import TsumugiStorage

final class StorageTests: XCTestCase {
    private func makeEvent(sequence: Int64, text: String) -> SessionEvent {
        SessionEvent(
            sessionID: UUID(), sequence: sequence,
            payload: .segmentUpsert(
                TranscriptSegment(
                    sessionID: UUID(), source: .remote, streamID: UUID(),
                    time: TimeSpan(startNs: 0, endNs: 1), locale: "ja-JP", text: text,
                    speaker: .remoteDefault(), textFinal: true)))
    }

    func testJournalRoundTripAndRecovery() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tsumugi-journal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("events.jsonl")
        let journal = JSONLJournal(url: url)
        let events = [makeEvent(sequence: 1, text: "日本語テキスト"), makeEvent(sequence: 2, text: "second\nline")]
        for event in events {
            try await journal.append(event)
        }
        try await journal.flush()
        try await journal.close()
        let (readBack, truncated, corrupt) = try JSONLJournal.read(url: url)
        XCTAssertTrue(corrupt.isEmpty)
        XCTAssertFalse(truncated)
        XCTAssertEqual(readBack.count, 2)
        XCTAssertEqual(readBack[0].sequence, 1)
        XCTAssertEqual(readBack[1].payload, events[1].payload)
    }

    func testTruncatedTailIsSkippedAndReported() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tsumugi-journal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("events.jsonl")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let good = try encoder.encode(makeEvent(sequence: 1, text: "ok"))
        try Data(good + Data("\n{\"sequence\":2,\"trunc".utf8)).write(to: url)
        let (events, truncated, corrupt) = try JSONLJournal.read(url: url)
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(truncated)
        XCTAssertTrue(corrupt.isEmpty)
    }

    func testCorruptMiddleLineIsReportedNotSilentlySkipped() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tsumugi-journal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("events.jsonl")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let first = try encoder.encode(makeEvent(sequence: 1, text: "a"))
        let third = try encoder.encode(makeEvent(sequence: 3, text: "c"))
        try Data(first + Data("\nnot json\n".utf8) + third + Data("\n".utf8)).write(to: url)
        let (events, truncated, corrupt) = try JSONLJournal.read(url: url)
        XCTAssertEqual(events.count, 2)
        XCTAssertFalse(truncated)
        XCTAssertEqual(corrupt, [1])
    }

    func testSRTTimecodeAndExportProjections() throws {
        XCTAssertEqual(SessionStorage.srtTimecode(3_723_456_789_000), "01:02:03,456")
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tsumugi-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let segments = [
            TranscriptSegment(
                sessionID: UUID(), source: .remote, streamID: UUID(),
                time: TimeSpan(startNs: 1_500_000_000, endNs: 2_500_000_000), locale: "ja-JP",
                text: "最終テキスト", speaker: .remoteDefault(), textFinal: true),
            TranscriptSegment(
                sessionID: UUID(), source: .remote, streamID: UUID(),
                time: TimeSpan(startNs: 500_000_000, endNs: 1_000_000_000), locale: "ja-JP",
                text: "暫定テキスト", speaker: .remoteDefault(), textFinal: false),
        ]
        try SessionStorage.writeSRT(to: directory, segments: segments)
        try SessionStorage.writeMarkdown(to: directory, segments: segments, gaps: [])
        let srt = try String(contentsOf: directory.appendingPathComponent("transcript.srt"), encoding: .utf8)
        XCTAssertTrue(srt.contains("00:00:01,500 --> 00:00:02,500"))
        XCTAssertTrue(srt.contains("Remote: 最終テキスト"))
        XCTAssertFalse(srt.contains("暫定テキスト"), "volatile text must not appear in exports")
        let markdown = try String(contentsOf: directory.appendingPathComponent("transcript.md"), encoding: .utf8)
        XCTAssertTrue(markdown.contains("最終テキスト"))
        XCTAssertFalse(markdown.contains("暫定テキスト"))
    }

    func testJournalWriteFailureThrows() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tsumugi-journal-error-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = JSONLJournal(url: directory)
        do {
            try await journal.append(makeEvent(sequence: 1, text: "cannot write"))
            XCTFail("appending to a directory must throw")
        } catch {
            // Expected: storage failures are Swift errors, not ObjC exceptions.
        }
    }

    func testMarkdownWriteFailureThrows() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tsumugi-readonly-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500], ofItemAtPath: directory.path)
        XCTAssertThrowsError(
            try SessionStorage.writeMarkdown(to: directory, segments: [], gaps: [])
        )
    }

    func testSessionDirectoryIsUniqueAndPermissioned() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tsumugi-sessions-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let policy = StoragePolicy(parentDirectory: root)
        let id = UUID()
        let first = try SessionStorage.createSessionDirectory(sessionID: id, policy: policy, startedAt: Date())
        let second = try SessionStorage.createSessionDirectory(sessionID: id, policy: policy, startedAt: Date())
        XCTAssertNotEqual(first, second)
        let permissions = try FileManager.default.attributesOfItem(atPath: first.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual((permissions?.intValue ?? 0) & 0o777, 0o700)
    }
}
