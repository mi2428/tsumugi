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

    func testVolatileGrowingWithStartMovedKeepsID() {
        let assembler = TranscriptAssembler(sessionID: sessionID, locale: "ja-JP")
        let stream = UUID()
        let first = assembler.apply(
            makeResult("こんにちは", startNs: 0, endNs: 1_000_000_000, isFinal: false, streamID: stream))
        guard case .upsert(let segment1) = first.first! else { return XCTFail() }
        // Progressive range shifted right (start moved): same growing utterance.
        let second = assembler.apply(
            makeResult(
                "んにちは、今日は", startNs: 500_000_000, endNs: 1_500_000_000, isFinal: false,
                streamID: stream))
        XCTAssertEqual(second.count, 1)
        guard case .upsert(let segment2) = second.first! else { return XCTFail() }
        XCTAssertEqual(segment2.id, segment1.id)
        XCTAssertEqual(segment2.revision, segment1.revision + 1)
        XCTAssertEqual(segment2.time.startNs, 500_000_000)
        XCTAssertEqual(segment2.text, "んにちは、今日は")
        XCTAssertFalse(segment2.textFinal)
        // Shrunken range from the recognizer is also the same utterance.
        let third = assembler.apply(
            makeResult("今日は", startNs: 1_000_000_000, endNs: 1_500_000_000, isFinal: false, streamID: stream))
        XCTAssertEqual(third.count, 1)
        guard case .upsert(let segment3) = third.first! else { return XCTFail() }
        XCTAssertEqual(segment3.id, segment1.id)
        XCTAssertEqual(segment3.revision, segment2.revision + 1)
        XCTAssertEqual(assembler.volatiles.count, 1)
    }

    func testFinalOverPartialReusesIDWithoutRemove() {
        let assembler = TranscriptAssembler(sessionID: sessionID, locale: "ja-JP")
        let stream = UUID()
        let partialOps = assembler.apply(
            makeResult("こんにちは、今日", startNs: 0, endNs: 1_000_000_000, isFinal: false, streamID: stream))
        guard case .upsert(let partial) = partialOps.first! else { return XCTFail() }
        // The final range may trim the partial's leading edge; identity follows
        // the evolving utterance, not the exact start timestamp.
        let finalOps = assembler.apply(
            makeResult(
                "こんにちは、今日はいい天気", startNs: 500_000_000, endNs: 2_000_000_000,
                isFinal: true, streamID: stream))
        XCTAssertEqual(finalOps.count, 1)
        guard case .upsert(let finalSegment) = finalOps.first! else { return XCTFail() }
        XCTAssertEqual(finalSegment.id, partial.id)
        XCTAssertEqual(finalSegment.revision, partial.revision + 1)
        XCTAssertTrue(finalSegment.textFinal)
        XCTAssertEqual(finalSegment.time, TimeSpan(startNs: 500_000_000, endNs: 2_000_000_000))
        XCTAssertFalse(finalOps.contains { ops in
            if case .remove = ops { return true }
            return false
        })
        XCTAssertEqual(assembler.volatiles.count, 0)
        XCTAssertEqual(assembler.finals.map(\.id), [partial.id])
        // The reused id is resolvable for later speaker attribution.
        XCTAssertNotNil(
            assembler.applySpeaker(
                segmentID: finalSegment.id,
                speaker: SpeakerAttribution(kind: .identified, speakerIDs: ["S1"]),
                speakerFinal: true))
    }

    func testOverlappingVolatilesMergeIntoNewest() {
        let assembler = TranscriptAssembler(sessionID: sessionID, locale: "ja-JP")
        let stream = UUID()
        let first = assembler.apply(
            makeResult("最初の部分", startNs: 0, endNs: 1_000_000_000, isFinal: false, streamID: stream))
        guard case .upsert(let oldest) = first.first! else { return XCTFail() }
        _ = assembler.apply(
            makeResult("次の部分", startNs: 2_000_000_000, endNs: 3_000_000_000, isFinal: false, streamID: stream))
        // A re-segmented range overlapping both partials merges into the newest.
        let merged = assembler.apply(
            makeResult(
                "最初の部分 次の部分", startNs: 500_000_000, endNs: 2_500_000_000, isFinal: false,
                streamID: stream))
        XCTAssertEqual(merged.count, 2)
        guard case .remove(let removedID, _, _) = merged.first else { return XCTFail() }
        XCTAssertEqual(removedID, oldest.id)
        guard case .upsert(let mergedSegment) = merged.last else { return XCTFail() }
        XCTAssertNotEqual(mergedSegment.id, oldest.id)
        XCTAssertEqual(mergedSegment.revision, 1)
        XCTAssertEqual(mergedSegment.text, "最初の部分 次の部分")
        XCTAssertEqual(assembler.volatiles.count, 1)
        XCTAssertTrue(assembler.volatiles.keys.contains(mergedSegment.id))
    }

    func testVolatileCapEvictsOldestPerStream() {
        let assembler = TranscriptAssembler(sessionID: sessionID, locale: "ja-JP")
        let stream = UUID()
        var firstID: UUID?
        for i in 0..<9 {
            let ops = assembler.apply(
                makeResult(
                    "断片\(i)", startNs: Int64(i) * 1_000_000_000, endNs: Int64(i + 1) * 1_000_000_000,
                    isFinal: false, streamID: stream))
            if i == 0, case .upsert(let segment) = ops.first! { firstID = segment.id }
        }
        XCTAssertEqual(assembler.volatiles.count, assembler.maxVolatilesPerStream)
        XCTAssertFalse(assembler.volatiles.keys.contains(firstID!))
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
