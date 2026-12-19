// Dispatch / lifecycle tests against the real Dispatcher + SessionBridge +
// Operations with a scripted fake session (no real audio). Asserts the
// response-before-notifications barrier, generation/deliverySequence
// management, partial coalescing barriers, bounded reliable queue overflow,
// and snapshot resync ordering (SPEC_TUI 4.2-4.4).

import Foundation
import TsumugiCore
import TsumugiRPC
import XCTest

final class DispatchLifecycleTests: XCTestCase {
    private let timeout = Duration.seconds(10)

    private func sessionStartConfig(bundleID: String = "us.zoom.xos") -> JSONValue {
        .object([
            "config": .object([
                "localeIdentifier": .string("ja-JP"),
                "remote": .object(["kind": .string("bundleID"), "bundleID": .string(bundleID)]),
                "microphoneDeviceUID": .null,
                "diarization": .string("off"),
                "storage": .object(["enabled": .bool(true)]),
            ])
        ])
    }

    func testInitializeHandshake() async {
        let harness = TestHarness()
        await harness.request(
            "1", method: "initialize",
            params: .object([
                "protocolVersion": .int(1),
                "client": .object(["name": .string("shiina"), "version": .string("0.1.0")]),
            ]))
        let lines = await harness.sink.waitForCount(1, timeout: timeout)
        let result = JSONValue.parse(lines?.first ?? "")?["result"]
        XCTAssertEqual(result?["protocolVersion"], .int(1))
        XCTAssertEqual(result?["coreSchemaVersion"], .int(1))
        XCTAssertEqual(result?["mock"], .bool(false))
        XCTAssertEqual(
            result?["capabilities"]?["locales"], .array([.string("ja-JP"), .string("en-US")]))
        _ = await harness.shutdownWriter()
    }

    func testSessionStartResponseIsWrittenBeforeSessionEvents() async {
        let harness = TestHarness()
        await harness.request(
            "1", method: "initialize",
            params: .object(["protocolVersion": .int(1), "client": .object(["name": .string("t")])]))
        _ = await harness.sink.waitForCount(1, timeout: timeout)
        await harness.request("2", method: "session.start", params: sessionStartConfig())
        let lines = await harness.sink.waitForCount(3, timeout: timeout)
        let all = lines ?? []
        let startIndex = all.firstIndex {
            JSONValue.parse($0)?["id"] == .string("2") && JSONValue.parse($0)?["result"] != nil
        }
        let firstEventIndex = all.firstIndex {
            JSONValue.parse($0)?["method"]?.stringValue == "session.event"
        }
        XCTAssertNotNil(startIndex, "session.start must be accepted: \(all)")
        XCTAssertNotNil(firstEventIndex, "session events must arrive: \(all)")
        if let startIndex, let firstEventIndex {
            XCTAssertLessThan(
                startIndex, firstEventIndex,
                "accepted response must precede initial session notifications")
        }
        let result = startIndex.flatMap { all.indices.contains($0) ? JSONValue.parse(all[$0])?["result"] : nil }
        XCTAssertNotNil(result?["sessionId"]?.stringValue, "lines: \(all)")
        XCTAssertEqual(result?["accepted"], .bool(true))

        let events = notifications(in: all, method: "session.event")
        XCTAssertTrue(events.contains { $0["event"]?["type"] == .string("state.changed") })
        XCTAssertEqual(events.first?["generation"], .int(1))
        XCTAssertEqual(events.first?["deliverySequence"], .int(1))
        _ = await harness.shutdownWriter()
    }

    func testSecondConcurrentStartIsRejected() async {
        let harness = TestHarness()
        await harness.request(
            "i", method: "initialize", params: .object(["protocolVersion": .int(1), "client": .object([:])]))
        await harness.request("1", method: "session.start", params: sessionStartConfig())
        _ = await harness.sink.waitForCount(2, timeout: timeout)
        await harness.request("2", method: "session.start", params: sessionStartConfig())
        let lines = await harness.sink.waitForCount(3, timeout: timeout)
        let busy = (lines ?? []).compactMap { JSONValue.parse($0) }.first { $0["id"] == .string("2") }
        XCTAssertEqual(busy?["error"]?["code"], .int(-32002))
        XCTAssertEqual(busy?["error"]?["message"], .string("a session is already active"))
        XCTAssertEqual(busy?["error"]?["data"]?["code"], .string("invalidState"))
        _ = await harness.shutdownWriter()
    }

    func testUnsupportedLocaleIsInvalidParams() async {
        let harness = TestHarness()
        await harness.request(
            "i", method: "initialize", params: .object(["protocolVersion": .int(1), "client": .object([:])]))
        var config = sessionStartConfig().objectValue!
        var inner = config["config"]?.objectValue ?? [:]
        inner["localeIdentifier"] = .string("fr-FR")
        config["config"] = .object(inner)
        await harness.request("21", method: "session.start", params: .object(config))
        let lines = await harness.sink.waitForCount(2, timeout: timeout)
        let frame = (lines ?? []).compactMap { JSONValue.parse($0) }.first { $0["id"] == .string("21") }
        XCTAssertEqual(frame?["error"]?["code"], .int(-32602))
        XCTAssertEqual(frame?["error"]?["message"], .string("unsupported locale fr-FR"))
        XCTAssertEqual(frame?["error"]?["data"]?["userAction"], .string("choose ja-JP or en-US"))
        _ = await harness.shutdownWriter()
    }

    func testStopDeliversEndedEventAndUnblocksNewStart() async {
        let harness = TestHarness()
        await harness.request(
            "i", method: "initialize", params: .object(["protocolVersion": .int(1), "client": .object([:])]))
        await harness.request("1", method: "session.start", params: sessionStartConfig())
        _ = await harness.sink.waitForCount(2, timeout: timeout)
        guard let firstSession = await harness.maker.lastSession else {
            return XCTFail("fake session must exist")
        }
        await harness.request("2", method: "session.stop", params: .object([
            "sessionId": .string(firstSession.sessionID.uuidString),
        ]))
        // The stop response can land after unrelated notifications; poll for
        // it instead of assuming it is the Nth line (count-based waits race
        // here and made this test intermittent).
        let stopFrame = await withTimeout(seconds: 10) { [sink = harness.sink] in
            while !Task.isCancelled {
                if let resp = sink.current.compactMap({ JSONValue.parse($0) })
                    .first(where: { $0["id"] == .string("2") }) {
                    return resp
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return .null
        }
        XCTAssertEqual(stopFrame?["result"]?["accepted"], .bool(true))
        let stopCount = await firstSession.stopCount
        XCTAssertEqual(stopCount, 1)

        // session.ended must be delivered, then a fresh start gets a fresh ID.
        let endedLines = await withTimeout(seconds: 10) { [sink = harness.sink] in
            while !Task.isCancelled {
                let current = sink.current
                let events = notifications(in: current, method: "session.event")
                if events.contains(where: { $0["event"]?["type"] == .string("session.ended") }) {
                    return current
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return []
        }
        let events = notifications(in: endedLines ?? [], method: "session.event")
        XCTAssertTrue(events.contains { $0["event"]?["type"] == .string("session.ended") })

        await harness.request("3", method: "session.start", params: sessionStartConfig())
        let secondFrame = await withTimeout(seconds: 10) { [sink = harness.sink] in
            while !Task.isCancelled {
                if let resp = sink.current.compactMap({ JSONValue.parse($0) })
                    .first(where: { $0["id"] == .string("3") }) {
                    return resp
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return .null
        }
        XCTAssertNotNil(secondFrame?["result"]?["sessionId"]?.stringValue, "new start after cleanup must succeed")
        guard let secondSession = await harness.maker.lastSession else {
            return XCTFail("second fake session must exist")
        }
        let firstID = firstSession.sessionID
        let secondID = secondSession.sessionID
        XCTAssertNotEqual(firstID, secondID, "fresh session gets a fresh Core session UUID")
        _ = await harness.shutdownWriter()
    }

    func testSnapshotAssignsNewGenerationAndBaseline() async {
        let harness = TestHarness()
        await harness.request(
            "i", method: "initialize", params: .object(["protocolVersion": .int(1), "client": .object([:])]))
        await harness.request("1", method: "session.start", params: sessionStartConfig())
        _ = await harness.sink.waitForCount(2, timeout: timeout)
        guard let session = await harness.maker.lastSession else {
            return XCTFail("fake session must exist")
        }
        await harness.request("2", method: "session.snapshot", params: .object([
            "sessionId": .string(session.sessionID.uuidString),
        ]))
        let lines = await withTimeout(seconds: 10) { [sink = harness.sink] in
            while !Task.isCancelled {
                let all = sink.current
                if all.contains(where: { JSONValue.parse($0)?["id"] == .string("2") && JSONValue.parse($0)?["result"] != nil }) {
                    return all
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return []
        }
        await session.emit(.segmentUpsert(TranscriptSegment(
            sessionID: session.sessionID, source: .remote, streamID: UUID(),
            time: TimeSpan(startNs: 0, endNs: 1_000), locale: "ja-JP", text: "テスト",
            speaker: .remoteDefault(), textFinal: true, speakerFinal: true)))
        let snapshot = (lines ?? []).compactMap { JSONValue.parse($0) }
            .first { $0["id"] == .string("2") }?["result"]
        XCTAssertEqual(snapshot?["generation"], .int(2))
        XCTAssertEqual(snapshot?["deliveryBaseline"], .int(0))
        XCTAssertEqual(snapshot?["state"], .string("running"))
        XCTAssertEqual((snapshot?["segments"]?.arrayValue ?? []).count, 0)
        let postLines = await withTimeout(seconds: 10) { [sink = harness.sink] in
            while !Task.isCancelled {
                let all = sink.current
                let events = notifications(in: all, method: "session.event")
                if events.contains(where: { $0["generation"] == .int(2) }) {
                    return all
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return []
        }
        let postEvents = notifications(in: postLines ?? [], method: "session.event")
            .filter { $0["generation"] == .int(2) }
        XCTAssertFalse(postEvents.isEmpty, "generation-2 events must be delivered")
        for event in postEvents {
            XCTAssertEqual(event["deliverySequence"]?.intValue ?? 0, 1, "delivery resets to 1 per generation")
        }
        _ = await harness.shutdownWriter()
    }

    func testPartialsCoalesceAndNeverResendPastBarriers() async {
        let harness = TestHarness()
        await harness.request(
            "i", method: "initialize", params: .object(["protocolVersion": .int(1), "client": .object([:])]))
        await harness.request("1", method: "session.start", params: sessionStartConfig())
        _ = await harness.sink.waitForCount(2, timeout: timeout)
        guard let session = await harness.maker.lastSession else {
            return XCTFail("fake session must exist")
        }
        let segmentID = UUID()
        func segment(_ revision: Int64, text: String, final: Bool) -> TranscriptSegment {
            TranscriptSegment(
                id: segmentID, revision: revision,
                sessionID: session.sessionID, source: .remote, streamID: UUID(),
                time: TimeSpan(startNs: 0, endNs: 1_000), locale: "ja-JP", text: text,
                speaker: .remoteDefault(), textFinal: final, speakerFinal: true)
        }
        await session.emit(.segmentUpsert(segment(1, text: "お疲れ", final: false)))
        await session.emit(.segmentUpsert(segment(2, text: "お疲れ様", final: false)))
        await session.emit(.segmentUpsert(segment(3, text: "お疲れ様です", final: true)))
        await session.emit(.segmentRemove(
            segmentID: segmentID, revision: 4, source: .remote))

        let lines = await withTimeout(seconds: 10) { [sink = harness.sink] in
            while !Task.isCancelled {
                let events = notifications(in: sink.current, method: "session.event")
                if events.contains(where: { $0["event"]?["type"] == .string("segment.remove") }) {
                    return sink.current
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return []
        }
        let events = notifications(in: lines ?? [], method: "session.event")
        let upserts = events.filter { $0["event"]?["type"] == .string("segment.upsert") }
            .compactMap { $0["event"]?["payload"] }
        let removal = events.first { $0["event"]?["type"] == .string("segment.remove") }
        XCTAssertNotNil(removal)
        // rev1 must be coalesced away; the newest partial survives; the final
        // and the removal are never dropped.
        let revisions = upserts.compactMap { $0["revision"]?.intValue }
        XCTAssertTrue(
            revisions.contains(3), "final rev3 must be delivered: \(upserts)")
        XCTAssertFalse(
            revisions.contains(1), "rev1 must be coalesced away: \(upserts)")
        XCTAssertTrue(
            revisions.allSatisfy { $0 >= 2 }, "only rev2-or-newer may appear: \(upserts)")
        let deliveries = events.compactMap { $0["deliverySequence"]?.intValue }
        if !deliveries.isEmpty {
            XCTAssertEqual(deliveries, Array(1...deliveries.count).map(Int64.init), "deliverySequence must be gapless")
        }
        let removeIndex = events.firstIndex { $0["event"]?["type"] == .string("segment.remove") } ?? 0
        let lastIndexAfterRemove = events.count - 1
        XCTAssertEqual(removeIndex, lastIndexAfterRemove, "no partial may follow the removal barrier")
        _ = await harness.shutdownWriter()
    }

    func testReliableQueueOverflowSignalsDisconnect() async {
        let out = Outbound()
        let sink = MemorySink()
        for index in 0..<Outbound.maxReliableFrames {
            let accepted = await out.enqueueReliable("frame-\(index)")
            XCTAssertTrue(accepted)
        }
        let overflow = await out.enqueueReliable("one-too-many")
        XCTAssertFalse(overflow, "queue must refuse to silently drop durable frames")
        let result = await runWriter(out: out, sink: sink)
        XCTAssertFalse(result, "writer must report the controlled disconnect")
        let written = sink.current.count
        XCTAssertLessThanOrEqual(written, Outbound.maxReliableFrames)
    }

    func testVolatileSlotsKeepOnlyLatestPerKey() async {
        let out = Outbound()
        await out.setVolatile(key: "audio:remote", "audio-1")
        await out.setVolatile(key: "metrics", "metrics-1")
        await out.setVolatile(key: "audio:remote", "audio-2")
        let drained = await out.drainVolatile()
        XCTAssertEqual(Set(drained), Set(["audio-2", "metrics-1"]))
        let empty = await out.drainVolatile()
        XCTAssertTrue(empty.isEmpty)
    }

    func testExportWithoutStorageIsUnsupported() async {
        let harness = TestHarness()
        await harness.request(
            "i", method: "initialize", params: .object(["protocolVersion": .int(1), "client": .object([:])]))
        var config = sessionStartConfig().objectValue!
        var inner = config["config"]?.objectValue ?? [:]
        inner["storage"] = .object(["enabled": .bool(false)])
        config["config"] = .object(inner)
        await harness.request("1", method: "session.start", params: .object(config))
        _ = await harness.sink.waitForCount(2, timeout: timeout)
        guard let session = await harness.maker.lastSession else {
            return XCTFail("fake session must exist")
        }
        await harness.request("2", method: "session.export", params: .object([
            "sessionId": .string(session.sessionID.uuidString), "format": .string("md"),
        ]))
        let lines = await harness.sink.waitForCount(3, timeout: timeout)
        let frame = (lines ?? []).compactMap { JSONValue.parse($0) }.first { $0["id"] == .string("2") }
        XCTAssertEqual(frame?["error"]?["code"], .int(-32006), "got: \(frame?.serialized() ?? "nil")")
        XCTAssertEqual(frame?["error"]?["data"]?["code"], .string("unsupportedCapability"))
        _ = await harness.shutdownWriter()
    }

    func testSessionStartedEchoesAcceptedWireConfig() async {
        let harness = TestHarness()
        await harness.request(
            "i", method: "initialize", params: .object(["protocolVersion": .int(1), "client": .object([:])]))
        _ = await harness.sink.waitForCount(1, timeout: timeout)
        var config = sessionStartConfig().objectValue!
        var inner = config["config"]?.objectValue ?? [:]
        inner["remote"] = .object([
            "kind": .string("file"),
            "path": .string("/tmp/sample.m4a"),
            "pace": .string("asFastAsPossible"),
        ])
        config["config"] = .object(inner)
        await harness.request("1", method: "session.start", params: .object(config))
        let lines = await harness.sink.waitForCount(4, timeout: timeout) ?? []
        let started = notifications(in: lines, method: "session.event").first {
            $0["event"]?["type"] == .string("session.started")
        }
        let remote = started?["event"]?["payload"]?["configuration"]?["remote"]
        XCTAssertEqual(remote?["kind"], .string("file"))
        XCTAssertEqual(remote?["path"], .string("/tmp/sample.m4a"))
        XCTAssertEqual(remote?["pace"], .string("asFastAsPossible"))
        _ = await harness.shutdownWriter()
    }

    func testSpectrumTelemetryIsEmittedOncePerFrame() async {
        let harness = TestHarness()
        await harness.request(
            "i", method: "initialize", params: .object(["protocolVersion": .int(1), "client": .object([:])]))
        _ = await harness.sink.waitForCount(1, timeout: timeout)
        await harness.request("1", method: "session.start", params: sessionStartConfig())
        _ = await harness.sink.waitForCount(2, timeout: timeout)
        guard let session = await harness.maker.lastSession else {
            return XCTFail("fake session must exist")
        }
        let streamID = UUID()
        await session.setSpectra([
            SpectrumReading(
                source: .remote, streamID: streamID, bins: [0.1, 0.9], atNs: 1_000_000_000)
        ])

        var frames: [JSONValue] = []
        for _ in 0..<100 {
            frames = notifications(in: harness.sink.current, method: "telemetry.spectrum")
            if !frames.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(frames.count, 1)
        let params = frames.first
        XCTAssertEqual(params?["streamId"], .string(streamID.uuidString.lowercased()))
        XCTAssertEqual(params?["source"], .string("remote"))
        XCTAssertEqual(params?["atNs"], .int(1_000_000_000))
        XCTAssertEqual(params?["bins"]?.arrayValue?.count, 2)

        // The bridge polls faster than chunks arrive; an unchanged frame must
        // not be resent.
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(
            notifications(in: harness.sink.current, method: "telemetry.spectrum").count, 1)

        await session.setSpectra([
            SpectrumReading(
                source: .remote, streamID: streamID, bins: [0.2, 0.8], atNs: 1_020_000_000)
        ])
        for _ in 0..<100 {
            frames = notifications(in: harness.sink.current, method: "telemetry.spectrum")
            if frames.count >= 2 { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames.last?["atNs"], .int(1_020_000_000))
        _ = await harness.shutdownWriter()
    }

    func testPreflightReportsAssetsAndUnknownPermissions() async {
        let harness = TestHarness()
        await harness.request(
            "i", method: "initialize", params: .object(["protocolVersion": .int(1), "client": .object([:])]))
        await harness.request("1", method: "preflight.check", params: sessionStartConfig())
        let lines = await harness.sink.waitForCount(2, timeout: timeout)
        let result = (lines ?? []).compactMap { JSONValue.parse($0) }
            .first { $0["id"] == .string("1") }?["result"]
        XCTAssertEqual(result?["canStart"], .bool(true))
        XCTAssertEqual(result?["blockers"], .array([]))
        let assets = result?["assetStates"]?.arrayValue ?? []
        XCTAssertTrue(assets.contains { $0["assetId"] == .string("speech:ja-JP") && $0["status"] == .string("ready") })
        let permissions = result?["permissionStates"]?.arrayValue ?? []
        XCTAssertTrue(permissions.allSatisfy { $0["status"] == .string("unknown") })
        _ = await harness.shutdownWriter()
    }
}
