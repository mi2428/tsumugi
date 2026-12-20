import Foundation
import TsumugiCore
import XCTest

@testable import ShiinaGUI

final class TranscriptStoreTests: XCTestCase {
    private func segment(
        _ id: UUID,
        revision: Int64 = 1,
        startNs: Int64,
        text: String,
        source: AudioSourceKind = .remote,
        speaker: SpeakerAttribution = SpeakerAttribution(kind: .remote)
    ) -> TranscriptSegment {
        TranscriptSegment(
            id: id,
            revision: revision,
            sessionID: UUID(),
            source: source,
            streamID: UUID(),
            time: TimeSpan(startNs: startNs, endNs: startNs + 1_000_000_000),
            locale: "ja-JP",
            text: text,
            speaker: speaker,
            textFinal: true
        )
    }

    func testNewerRevisionReplacesAndStaleRevisionIsIgnored() {
        var store = TranscriptStore()
        let id = UUID()
        XCTAssertTrue(store.upsert(segment(id, revision: 1, startNs: 0, text: "one")))
        XCTAssertTrue(store.upsert(segment(id, revision: 2, startNs: 0, text: "one two")))
        XCTAssertFalse(store.upsert(segment(id, revision: 1, startNs: 0, text: "stale")))
        XCTAssertEqual(store.segments.first?.text, "one two")
    }

    func testTombstoneBlocksOldPartialRevival() {
        var store = TranscriptStore()
        let id = UUID()
        XCTAssertTrue(store.upsert(segment(id, revision: 1, startNs: 0, text: "partial")))
        XCTAssertTrue(store.remove(id: id, revision: 2))
        XCTAssertFalse(store.upsert(segment(id, revision: 2, startNs: 0, text: "late")))
        XCTAssertTrue(store.upsert(segment(id, revision: 3, startNs: 0, text: "newer")))
        XCTAssertEqual(store.segments.first?.text, "newer")
    }

    func testRowsInterleaveMarkersAndFilterBySource() {
        var store = TranscriptStore()
        let mic = segment(
            UUID(), startNs: 3_000_000_000, text: "mic", source: .microphone)
        let remote = segment(UUID(), startNs: 1_000_000_000, text: "remote")
        store.upsert(remote)
        store.upsert(mic)
        store.addMarker(
            GapMarker(startNs: 2_000_000_000, source: .remote, label: "gap")
        )
        let all = store.rows(filter: nil)
        XCTAssertEqual(all.count, 3)
        guard case .segment(let first) = all.first else {
            return XCTFail("first row should be a segment")
        }
        XCTAssertEqual(first.id, remote.id)
        guard case .marker = all[1] else {
            return XCTFail("marker should sort between segments")
        }
        XCTAssertEqual(store.rows(filter: .microphone).count, 1)
    }

    func testRetentionDropsOldest() {
        var store = TranscriptStore()
        store.maxSegments = 3
        for index in 0..<5 {
            store.upsert(segment(UUID(), startNs: Int64(index), text: "t\(index)"))
        }
        XCTAssertEqual(store.count, 3)
        XCTAssertEqual(store.segments.first?.text, "t2")
        XCTAssertEqual(store.evictions, 2)
    }

    func testSanitizeRemovesAnsiAndControls() {
        XCTAssertEqual(TranscriptText.sanitize("a\u{1b}[31mb\u{7}c\nd"), "ab c d")
    }

    func testSpeakerLabelUsesAnonymousIdsNotDisplayNames() {
        let attributed = SpeakerAttribution(
            kind: .identified,
            speakerIDs: ["S2"],
            displayName: "Alice"
        )
        let row = segment(UUID(), startNs: 0, text: "hello", speaker: attributed)
        XCTAssertEqual(row.shiinaSpeakerLabel, "Speaker 02")
        XCTAssertEqual(row.shiinaSpeakerDisplay, "Speaker 02")
        let plain = segment(UUID(), startNs: 0, text: "hello")
        XCTAssertNil(plain.shiinaSpeakerDisplay)
    }
}
