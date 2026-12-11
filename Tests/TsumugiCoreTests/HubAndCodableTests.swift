import XCTest
@testable import TsumugiCore

final class HubAndCodableTests: XCTestCase {
    func makeEvent(sessionID: UUID, sequence: Int64, finalText: String) -> SessionEvent {
        SessionEvent(
            sessionID: sessionID, sequence: sequence,
            payload: .segmentUpsert(
                TranscriptSegment(
                    sessionID: sessionID, source: .remote, streamID: UUID(),
                    time: TimeSpan(startNs: 0, endNs: 1), locale: "ja-JP", text: finalText,
                    speaker: .remoteDefault(), textFinal: true, speakerFinal: false)))
    }

    func testPublishDeliversInSequenceOrder() async {
        let hub = EventHub()
        let sessionID = UUID()
        let (_, stream, _) = hub.resync(sessionID: sessionID, resumeAfter: nil, policy: SubscriptionPolicy(capacity: 16))
        var iterator = stream.makeAsyncIterator()
        for seq in 1...5 {
            hub.publish(makeEvent(sessionID: sessionID, sequence: Int64(seq), finalText: "t\(seq)"), sessionID: sessionID)
        }
        for seq in 1...5 {
            let event = await iterator.next()
            XCTAssertEqual(event?.sequence, Int64(seq))
        }
        hub.finishAll()
        let end = await iterator.next()
        XCTAssertNil(end)
    }

    func testSlowSubscriberGetsStaleNotSilentDrop() async {
        let hub = EventHub()
        let sessionID = UUID()
        let (_, stream, _) = hub.resync(sessionID: sessionID, resumeAfter: nil, policy: SubscriptionPolicy(capacity: 16))
        var iterator = stream.makeAsyncIterator()
        for seq in 1...40 {
            hub.publish(makeEvent(sessionID: sessionID, sequence: Int64(seq), finalText: "t\(seq)"), sessionID: sessionID)
        }
        var collected: [SessionEvent] = []
        while let event = await iterator.next() {
            collected.append(event)
        }
        XCTAssertEqual(collected.count, 17, "16 buffered durable events + stale warning; nothing silently dropped")
        for (index, event) in collected.prefix(16).enumerated() {
            XCTAssertEqual(event.sequence, Int64(index + 1))
        }
        guard case .warning(let payload) = collected.last?.payload else {
            return XCTFail("expected stale warning, got \(String(describing: collected.last))")
        }
        XCTAssertEqual(payload.code, TsumugiWarningCode.subscriberStale)
    }

    func testResyncReplaysRetainedDurableEvents() {
        let hub = EventHub()
        let sessionID = UUID()
        for seq in 1...3 {
            hub.publish(makeEvent(sessionID: sessionID, sequence: Int64(seq), finalText: "t\(seq)"), sessionID: sessionID)
        }
        let (replay, _, _) = hub.resync(sessionID: sessionID, resumeAfter: 1, policy: SubscriptionPolicy())
        XCTAssertEqual(replay.map(\.sequence), [2, 3])
    }

    func testSessionEventJSONRoundTrip() throws {
        let sessionID = UUID()
        let event = SessionEvent(
            sessionID: sessionID, sequence: 42,
            payload: .segmentUpsert(
                TranscriptSegment(
                    id: UUID(), revision: 3, sessionID: sessionID, source: .microphone,
                    streamID: UUID(), streamEpoch: 1,
                    time: TimeSpan(startNs: 1_000, endNs: 2_000), locale: "ja-JP",
                    text: "テキスト",
                    words: [TimedToken(text: "テ", time: TimeSpan(startNs: 1_000, endNs: 1_500), confidence: 0.9)],
                    speaker: SpeakerAttribution(kind: .selfUser, speakerIDs: [], confidence: nil, displayName: nil),
                    textFinal: false, speakerFinal: false)),
            emittedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(event)
        let json = try XCTUnlockJSON(data)
        XCTAssertTrue(json.contains("\"self\""), "wire value for .selfUser must be \"self\"")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(SessionEvent.self, from: data)
        XCTAssertEqual(decoded, event)
        XCTAssertEqual(decoded.type, SessionEventType.segmentUpsert)
        XCTAssertEqual(decoded.schemaVersion, 1)
    }

    func testAllPayloadCasesRoundTrip() throws {
        let sessionID = UUID()
        let payloads: [SessionEvent.Payload] = [
            .sessionStarted(
                SessionStartedPayload(
                    configuration: SessionConfiguration(localeIdentifier: "ja-JP", remote: .systemWide),
                    actualSources: [], startWallTime: Date(timeIntervalSince1970: 0))),
            .stateChanged(.running, reason: .startRequested),
            .segmentRemove(segmentID: UUID(), revision: 2, source: .remote),
            .audioGap(
                AudioGapPayload(
                    source: .remote, streamID: UUID(), epoch: 1,
                    range: TimeSpan(startNs: 0, endNs: 5), reason: "overflow", droppedFrames: 9)),
            .sourceChanged(
                SourceChangedPayload(
                    source: .remote, streamID: UUID(), action: .reconnected, newEpoch: 2,
                    format: AudioFormat(sampleRate: 48_000, channelCount: 2), detail: nil)),
            .warning(
                WarningPayload(
                    code: TsumugiWarningCode.headsetRecommended, message: "m", source: .microphone,
                    recoverable: true)),
            .error(ErrorPayload(code: .captureFailed, message: "m", fatal: true, source: nil, underlying: "u")),
            .metrics(MetricsPayload(queueDepth: 3, queueHighWater: 5, inputLevelDb: -12.5, asrLagNs: 7, diarizationBacklogNs: nil, droppedFramesTotal: 1)),
            .sessionEnded(
                SessionEndedPayload(
                    reason: .consumerStop, durationNs: 1, finalSegmentCount: 2, gapCount: 0,
                    incomplete: false, detail: nil)),
        ]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for payload in payloads {
            let event = SessionEvent(sessionID: sessionID, sequence: 1, payload: payload)
            let decoded = try decoder.decode(SessionEvent.self, from: try encoder.encode(event))
            XCTAssertEqual(decoded.payload, payload)
        }
    }
}

private func XCTUnlockJSON(_ data: Data) throws -> String {
    String(decoding: data, as: UTF8.self)
}
