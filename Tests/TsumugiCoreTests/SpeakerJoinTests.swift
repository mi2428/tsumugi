import XCTest
@testable import TsumugiCore

final class SpeakerJoinTests: XCTestCase {
    func seconds(_ value: Double) -> Int64 { Int64(value * 1_000_000_000) }

    func makeSegment(start: Double, end: Double, tokens: [TimedToken]? = nil) -> TranscriptSegment {
        TranscriptSegment(
            sessionID: UUID(), source: .remote, streamID: UUID(), time: TimeSpan(
                startNs: seconds(start), endNs: seconds(end)),
            locale: "ja-JP", text: "x", words: tokens,
            speaker: SpeakerAttribution(kind: .remote), textFinal: true, speakerFinal: false)
    }

    func testDominantSingleSpeakerIdentified() {
        let intervals = [
            SpeakerInterval(time: TimeSpan(startNs: 0, endNs: seconds(8)), speakerIndex: 0)
        ]
        let attribution = SpeakerJoin.attribute(
            segment: makeSegment(start: 0, end: 10), intervals: intervals,
            labeler: { "S\($0 + 1)" }, config: SpeakerJoinConfig())
        XCTAssertEqual(attribution?.kind, .identified)
        XCTAssertEqual(attribution?.speakerIDs, ["S1"])
    }

    func testLowCoverageIsUnknown() {
        let intervals = [
            SpeakerInterval(
                time: TimeSpan(startNs: 0, endNs: seconds(3)), speakerIndex: 0)
        ]
        let attribution = SpeakerJoin.attribute(
            segment: makeSegment(start: 0, end: 10), intervals: intervals,
            labeler: { "S\($0 + 1)" }, config: SpeakerJoinConfig())
        XCTAssertEqual(attribution?.kind, .unknown)
    }

    func testOverlapDetectedWhenMultiCovered() {
        let intervals = [
            SpeakerInterval(time: TimeSpan(startNs: 0, endNs: seconds(6)), speakerIndex: 0),
            SpeakerInterval(time: TimeSpan(startNs: seconds(4), endNs: seconds(10)), speakerIndex: 1),
        ]
        let attribution = SpeakerJoin.attribute(
            segment: makeSegment(start: 0, end: 10), intervals: intervals,
            labeler: { "S\($0 + 1)" }, config: SpeakerJoinConfig())
        XCTAssertEqual(attribution?.kind, .overlap)
        XCTAssertEqual(Set(attribution?.speakerIDs ?? []), ["S1", "S2"])
    }

    func testNoIntervalsReturnsNil() {
        let attribution = SpeakerJoin.attribute(
            segment: makeSegment(start: 0, end: 10), intervals: [],
            labeler: { "S\($0 + 1)" }, config: SpeakerJoinConfig())
        XCTAssertNil(attribution)
    }

    func testTokenLevelAttributionGroupsConsecutiveTokens() {
        let tokens = [
            TimedToken(text: "A", time: TimeSpan(startNs: 0, endNs: seconds(2))),
            TimedToken(text: "B", time: TimeSpan(startNs: seconds(2), endNs: seconds(4))),
            TimedToken(text: "C", time: TimeSpan(startNs: seconds(6), endNs: seconds(8))),
        ]
        let intervals = [
            SpeakerInterval(time: TimeSpan(startNs: 0, endNs: seconds(5)), speakerIndex: 0),
            SpeakerInterval(time: TimeSpan(startNs: seconds(5), endNs: seconds(9)), speakerIndex: 1),
        ]
        let attribution = SpeakerJoin.attribute(
            segment: makeSegment(start: 0, end: 9, tokens: tokens), intervals: intervals,
            labeler: { "S\($0 + 1)" }, config: SpeakerJoinConfig())
        XCTAssertEqual(attribution?.kind, .identified)
        XCTAssertEqual(attribution?.speakerIDs, ["S1"])
    }

    func testSpeakerLabelRegistryNeverReusesLabelsAcrossReset() {
        let registry = SpeakerLabelRegistry()
        XCTAssertEqual(registry.label(forIndex: 0), "S1")
        XCTAssertEqual(registry.label(forIndex: 1), "S2")
        XCTAssertEqual(registry.label(forIndex: 0), "S1")
        registry.resetForNewEpoch()
        XCTAssertEqual(registry.label(forIndex: 0), "S3")
    }
}
