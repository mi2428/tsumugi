import XCTest
@testable import TsumugiCore

final class AssemblerTests: XCTestCase {
    let sessionID = UUID()

    func makeResult(
        _ text: String, startNs: Int64, endNs: Int64, isFinal: Bool,
        source: AudioSourceKind = .remote, streamID: UUID = UUID(), epoch: Int = 0
    ) -> ASRResult {
        ASRResult(
            source: source, streamID: streamID, epoch: epoch,
            range: TimeSpan(startNs: startNs, endNs: endNs), text: text, isFinal: isFinal)
    }

    func testVolatileReplacementKeepsIDWhenSameStart() {
        let assembler = TranscriptAssembler(sessionID: sessionID, locale: "ja-JP")
        let stream = UUID()
        let first = assembler.apply(
            makeResult("こんにちは", startNs: 0, endNs: 1_000_000_000, isFinal: false, streamID: stream))
        guard case .upsert(let segment1) = first.first! else { return XCTFail() }
        let second = assembler.apply(
            makeResult(
                "こんにちは、今日は", startNs: 0, endNs: 1_500_000_000, isFinal: false, streamID: stream))
        guard case .upsert(let segment2) = second.first! else { return XCTFail() }
        XCTAssertEqual(segment1.id, segment2.id)
        XCTAssertEqual(segment2.revision, segment1.revision + 1)
        XCTAssertEqual(second.count, 1)
    }

    func testVolatileSplitEmitsRemovesAndNewSegment() {
        let assembler = TranscriptAssembler(sessionID: sessionID, locale: "ja-JP")
        let stream = UUID()
        _ = assembler.apply(
            makeResult("長い仮説テキスト", startNs: 0, endNs: 3_000_000_000, isFinal: false, streamID: stream))
        let ops = assembler.apply(
            makeResult("短い", startNs: 1_000_000_000, endNs: 2_000_000_000, isFinal: false, streamID: stream))
        XCTAssertEqual(ops.count, 2)
        guard case .remove(let removedID, _, _) = ops.first else { return XCTFail() }
        guard case .upsert(let replacement) = ops.last else { return XCTFail() }
        XCTAssertNotEqual(removedID, replacement.id)
        XCTAssertFalse(replacement.textFinal)
    }

    func testFinalFreezesTextAgainstLaterPartials() {
        let assembler = TranscriptAssembler(sessionID: sessionID, locale: "ja-JP")
        let stream = UUID()
        let finalOps = assembler.apply(
            makeResult("確定", startNs: 0, endNs: 1_000_000_000, isFinal: true, streamID: stream))
        XCTAssertEqual(finalOps.count, 1)
        let laterPartial = assembler.apply(
            makeResult("確定修正", startNs: 0, endNs: 1_000_000_000, isFinal: false, streamID: stream))
        XCTAssertTrue(laterPartial.isEmpty)
    }

    func testDuplicateFinalIsIdempotent() {
        let assembler = TranscriptAssembler(sessionID: sessionID, locale: "ja-JP")
        let stream = UUID()
        let first = assembler.apply(
            makeResult("確定", startNs: 0, endNs: 1_000_000_000, isFinal: true, streamID: stream))
        let duplicate = assembler.apply(
            makeResult("確定", startNs: 0, endNs: 1_000_000_000, isFinal: true, streamID: stream))
        XCTAssertEqual(first.count, 1)
        XCTAssertTrue(duplicate.isEmpty)
    }

    func testSpeakerUpdateBumpsRevisionWithoutTouchingText() {
        let assembler = TranscriptAssembler(sessionID: sessionID, locale: "ja-JP")
        let stream = UUID()
        let ops = assembler.apply(
            makeResult("確定テキスト", startNs: 0, endNs: 1_000_000_000, isFinal: true, streamID: stream))
        guard case .upsert(let original) = ops.first else { return XCTFail() }
        guard let update = assembler.applySpeaker(
            segmentID: original.id,
            speaker: SpeakerAttribution(kind: .identified, speakerIDs: ["S1"]),
            speakerFinal: true)
        else { return XCTFail() }
        guard case .upsert(let updated) = update else { return XCTFail() }
        XCTAssertEqual(updated.id, original.id)
        XCTAssertEqual(updated.text, original.text)
        XCTAssertEqual(updated.revision, original.revision + 1)
        XCTAssertEqual(updated.speaker.speakerIDs, ["S1"])
        XCTAssertTrue(updated.speakerFinal)
        XCTAssertTrue(updated.textFinal)
    }

    func testFinalsRetentionIsBounded() {
        let assembler = TranscriptAssembler(sessionID: sessionID, locale: "ja-JP", retentionLimit: 3)
        for i in 0..<5 {
            _ = assembler.apply(
                makeResult("t\(i)", startNs: Int64(i) * 1_000_000_000, endNs: Int64(i + 1) * 1_000_000_000, isFinal: true))
        }
        XCTAssertEqual(assembler.finals.count, 3)
        XCTAssertEqual(assembler.finals.first?.text, "t2")
    }

    func testDefaultSpeakerLabels() {
        let assembler = TranscriptAssembler(sessionID: sessionID, locale: "ja-JP")
        let micOps = assembler.apply(
            makeResult("声", startNs: 0, endNs: 1, isFinal: true, source: .microphone))
        guard case .upsert(let micSegment) = micOps.first else { return XCTFail() }
        XCTAssertEqual(micSegment.speaker.kind, .selfUser)
        XCTAssertTrue(micSegment.speakerFinal)
        let remoteOps = assembler.apply(
            makeResult("声", startNs: 0, endNs: 1, isFinal: true, source: .remote))
        guard case .upsert(let remoteSegment) = remoteOps.first else { return XCTFail() }
        XCTAssertEqual(remoteSegment.speaker.kind, .remote)
        XCTAssertTrue(remoteSegment.speakerFinal)
    }
}
