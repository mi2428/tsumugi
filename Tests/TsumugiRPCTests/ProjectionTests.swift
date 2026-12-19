// Wire projection contract tests against the frozen golden fixtures
// (protocol/v1/fixtures/*.jsonl) and the frozen schema
// (protocol/v1/schemas/wire.schema.json): flat payloads, dotted event type
// strings, camelCase fields, Int64 nanosecond times, null-able dBFS.

import Foundation
import TsumugiCore
import TsumugiRPC
import XCTest

final class ProjectionTests: XCTestCase {
    func testLifecycleFixtureShapes() throws {
        let frames = try TestPaths.fixture("lifecycle.jsonl")
        XCTAssertGreaterThanOrEqual(frames.count, 15)

        let initializeRequest = frames[0]
        XCTAssertEqual(initializeRequest["method"], .string("initialize"))
        XCTAssertEqual(initializeRequest["params"]?["protocolVersion"], .int(1))

        let initializeResult = frames[1]["result"]
        XCTAssertEqual(initializeResult?["protocolVersion"], .int(1))
        XCTAssertEqual(initializeResult?["coreSchemaVersion"], .int(1))
        XCTAssertEqual(initializeResult?["mock"], .bool(false))
        XCTAssertEqual(
            initializeResult?["capabilities"]?["locales"],
            .array([.string("ja-JP"), .string("en-US")]))

        let sourcesResult = frames[3]["result"]
        let firstSource = sourcesResult?["sources"]?.arrayValue?.first
        XCTAssertEqual(firstSource?["kind"], .string("application"))
        XCTAssertEqual(firstSource?["bundleID"], .string("us.zoom.xos"))
        XCTAssertEqual(firstSource?["pid"], .int(42))

        let startResult = frames[7]["result"]
        XCTAssertNotNil(startResult?["sessionId"]?.stringValue)
        XCTAssertEqual(startResult?["accepted"], .bool(true))

        // session.event notifications: dotted type, flat payload, Int64 ns.
        let events = frames.filter { $0["method"]?.stringValue == "session.event" }
        XCTAssertGreaterThanOrEqual(events.count, 5)
        for event in events {
            let envelope = event["params"]
            let generation = envelope?["generation"]?.intValue
            let delivery = envelope?["deliverySequence"]?.intValue
            XCTAssertNotNil(generation)
            XCTAssertNotNil(delivery)
            let inner = envelope?["event"]
            let type = inner?["type"]?.stringValue ?? ""
            XCTAssertTrue(type.contains("."), "event type must be dotted: \(type)")
            XCTAssertEqual(inner?["schemaVersion"], .int(1))
            XCTAssertNotNil(inner?["payload"]?.objectValue)
            XCTAssertNotNil(inner?["sequence"]?.intValue)
        }

        let upsertPayload = events[2]["params"]?["event"]?["payload"]
        XCTAssertNotNil(upsertPayload?["id"]?.stringValue, "segment.upsert payload must be flat")
        XCTAssertEqual(upsertPayload?["revision"], .int(1))
        XCTAssertEqual(upsertPayload?["text"], .string("お疲れ様です"))
        XCTAssertEqual(upsertPayload?["time"]?["startNs"], .int(0))
        XCTAssertEqual(upsertPayload?["time"]?["endNs"], .int(1_000_000_000))
        XCTAssertEqual(upsertPayload?["speaker"]?["kind"], .string("remote"))
        XCTAssertEqual(upsertPayload?["words"], .null)

        let finalUpsert = events[3]["params"]?["event"]?["payload"]
        XCTAssertEqual(finalUpsert?["textFinal"], .bool(true))
        XCTAssertEqual(finalUpsert?["speakerFinal"], .bool(true))
        let words = finalUpsert?["words"]?.arrayValue
        XCTAssertEqual(words?.count, 2)
        XCTAssertEqual(words?.first?["time"]?["endNs"], .int(600_000_000))
        XCTAssertEqual(words?.first?["confidence"], .double(0.94))

        let telemetry = frames.first { $0["method"]?.stringValue == "telemetry.audio" }
        let telemetryParams = telemetry?["params"]
        XCTAssertEqual(telemetryParams?["source"], .string("remote"))
        XCTAssertEqual(telemetryParams?["atNs"], .int(1_200_000_000))
        XCTAssertEqual(telemetryParams?["rmsDbfs"], .double(-18.4))
        XCTAssertEqual(telemetryParams?["peakDbfs"], .double(-6.2))

        let ended = events.last?["params"]?["event"]?["payload"]
        XCTAssertEqual(ended?["reason"], .string("consumerStop"))
        XCTAssertEqual(ended?["durationNs"], .int(90_000_000_000))
        XCTAssertEqual(ended?["incomplete"], .bool(false))

        let exportResult = frames.first { $0["id"] == .string("6") && $0["result"] != nil }?["result"]
        XCTAssertEqual(exportResult?["format"], .string("md"))
        XCTAssertNotNil(exportResult?["path"]?.stringValue)

        let shutdownResult = frames.last?["result"]
        XCTAssertEqual(shutdownResult?["accepted"], .bool(true))
    }

    /// Frozen spectrum.jsonl decodes with the documented camelCase shape, and
    /// wireTelemetrySpectrum emits the same shape (bins 1..64, values 0..1).
    func testTelemetrySpectrumShape() throws {
        let frames = try TestPaths.fixture("spectrum.jsonl")
        XCTAssertGreaterThanOrEqual(frames.count, 2)
        for frame in frames {
            XCTAssertEqual(frame["method"], .string("telemetry.spectrum"))
            let params = try XCTUnwrap(frame["params"])
            let keys = Set((params.objectValue ?? [:]).keys)
            XCTAssertEqual(
                keys, Set(["sessionId", "streamId", "source", "atNs", "bins"]))
            let bins = try XCTUnwrap(params["bins"]?.arrayValue)
            XCTAssertGreaterThanOrEqual(bins.count, 1)
            XCTAssertLessThanOrEqual(bins.count, 64)
            for bin in bins {
                let value: Double
                switch bin {
                case .double(let double): value = double
                case .int(let int): value = Double(int)  // schema: JSON number
                default: return XCTFail("bin must be a number: \(bin)")
                }
                XCTAssertGreaterThanOrEqual(value, 0)
                XCTAssertLessThanOrEqual(value, 1)
            }
        }

        let sessionID = UUID()
        let streamID = UUID()
        let bins = (0..<64).map { Double($0) / 64 }
        let reading = SpectrumReading(
            source: .microphone, streamID: streamID, bins: bins, atNs: 1_500_000_000)
        let line = JSONValue.object([
            "jsonrpc": .string(WireEnvelope.jsonrpc),
            "method": .string("telemetry.spectrum"),
            "params": wireTelemetrySpectrum(sessionID: sessionID, reading: reading),
        ])
        .serialized()
        let parsed = try XCTUnwrap(JSONValue.parse(line))
        XCTAssertEqual(parsed["method"], .string("telemetry.spectrum"))
        let emitted = try XCTUnwrap(parsed["params"])
        XCTAssertEqual(emitted["sessionId"], .string(sessionID.uuidString))
        XCTAssertEqual(emitted["streamId"], .string(streamID.uuidString.lowercased()))
        XCTAssertEqual(emitted["source"], .string("microphone"))
        XCTAssertEqual(emitted["atNs"], .int(1_500_000_000))
        let emittedBins = try XCTUnwrap(emitted["bins"]?.arrayValue)
        XCTAssertEqual(emittedBins.count, bins.count)
        for (emitted, expected) in zip(emittedBins, bins) {
            let value: Double
            switch emitted {
            case .double(let double): value = double
            case .int(let int): value = Double(int)  // JSON round-trip of 0.0
            default: return XCTFail("bin must be a number: \(emitted)")
            }
            XCTAssertEqual(value, expected, accuracy: 1e-12)
        }

        struct SpectrumTelemetry: Decodable {
            let sessionId: String
            let streamId: String
            let source: String
            let atNs: Int64
            let bins: [Double]
        }
        let decoded = try emitted.decoded(as: SpectrumTelemetry.self)
        XCTAssertEqual(decoded.sessionId, sessionID.uuidString)
        XCTAssertEqual(decoded.bins.count, 64)
        XCTAssertEqual(decoded.bins.first, 0)
        XCTAssertEqual(decoded.bins.last, 63.0 / 64)
    }

    func testSegmentUpsertRoundTripsThroughCore() throws {
        let frames = try TestPaths.fixture("lifecycle.jsonl")
        let events = frames.filter { $0["method"]?.stringValue == "session.event" }
        let payload = events[3]["params"]?["event"]?["payload"]

        let segment = try XCTUnwrap(
            payload.flatMap { try? $0.decoded(as: TranscriptSegment.self) },
            "fixture payload must decode into the Core segment losslessly")
        XCTAssertEqual(segment.text, "お疲れ様です。会議を始めます。")
        XCTAssertEqual(segment.textFinal, true)
        XCTAssertEqual(segment.speaker.speakerIDs, ["S1"])
        // Projection must reproduce the fixture byte-shape (golden roundtrip).
        XCTAssertEqual(wireSegment(segment), payload)
    }

    func testSessionEndedPayloadRoundTrips() throws {
        let frames = try TestPaths.fixture("lifecycle.jsonl")
        let events = frames.filter { $0["method"]?.stringValue == "session.event" }
        let payload = try XCTUnwrap(events.last?["params"]?["event"]?["payload"])
        let ended = try XCTUnwrap(try? payload.decoded(as: SessionEndedPayload.self))
        XCTAssertEqual(ended.reason, .consumerStop)
        XCTAssertEqual(ended.durationNs, 90_000_000_000)
        let event = SessionEvent(
            sessionID: UUID(), sequence: 9, payload: .sessionEnded(ended),
            emittedAt: Date(timeIntervalSince1970: 0))
        let (type, projected) = WireEventProjection.payload(event)
        XCTAssertEqual(type, "session.ended")
        XCTAssertEqual(projected["reason"], payload["reason"])
        XCTAssertEqual(projected["durationNs"], payload["durationNs"])
        XCTAssertEqual(projected["finalSegmentCount"], payload["finalSegmentCount"])
        XCTAssertEqual(projected["gapCount"], payload["gapCount"])
        XCTAssertEqual(projected["incomplete"], payload["incomplete"])
        XCTAssertEqual(projected["detail"], .null)
    }

    func testSegmentRemoveProjectionMatchesSchema() {
        let event = SessionEvent(
            sessionID: UUID(), sequence: 4,
            payload: .segmentRemove(
                segmentID: UUID(), revision: 3, source: .remote))
        let (type, payload) = WireEventProjection.payload(event)
        XCTAssertEqual(type, "segment.remove")
        XCTAssertEqual(payload["revision"], .int(3))
        XCTAssertEqual(payload["source"], .string("remote"))
        XCTAssertNotNil(payload["id"]?.stringValue)
    }

    func testAudioGapAndSourceChangedProjections() {
        let gap = SessionEvent(
            sessionID: UUID(), sequence: 5,
            payload: .audioGap(AudioGapPayload(
                source: .remote, streamID: UUID(), epoch: 1,
                range: TimeSpan(startNs: 100, endNs: 500), reason: "ring overflow",
                droppedFrames: 96)))
        let (gapType, gapPayload) = WireEventProjection.payload(gap)
        XCTAssertEqual(gapType, "audio.gap")
        XCTAssertEqual(gapPayload["epoch"], .int(1))
        XCTAssertEqual(gapPayload["droppedFrames"], .int(96))
        XCTAssertEqual(gapPayload["range"]?["startNs"], .int(100))

        let change = SessionEvent(
            sessionID: UUID(), sequence: 6,
            payload: .sourceChanged(SourceChangedPayload(
                source: .remote, streamID: UUID(), action: .reconnected, newEpoch: 2,
                format: AudioFormat(sampleRate: 48_000, channelCount: 2), detail: nil)))
        let (changeType, changePayload) = WireEventProjection.payload(change)
        XCTAssertEqual(changeType, "source.changed")
        XCTAssertEqual(changePayload["action"], .string("reconnected"))
        XCTAssertEqual(changePayload["newEpoch"], .int(2))
        XCTAssertEqual(changePayload["format"]?["sampleRate"], .double(48_000))
    }

    func testEnvelopeCarriesGenerationAndDeliverySequence() {
        let event = SessionEvent(
            sessionID: UUID(), sequence: 7,
            payload: .stateChanged(.running, reason: .startRequested))
        let envelope = WireEventProjection.envelope(
            event, generation: 3, deliverySequence: 12)
        XCTAssertEqual(envelope["generation"], .int(3))
        XCTAssertEqual(envelope["deliverySequence"], .int(12))
        XCTAssertEqual(envelope["event"]?["type"], .string("state.changed"))
        XCTAssertEqual(envelope["event"]?["payload"]?["state"], .string("running"))
        XCTAssertEqual(envelope["event"]?["payload"]?["reason"], .string("startRequested"))
    }

    func testResyncFixtureSnapshotShapes() throws {
        let frames = try TestPaths.fixture("resync.jsonl")
        let snapshotResult = frames[1]["result"]
        XCTAssertEqual(snapshotResult?["generation"], .int(2))
        XCTAssertEqual(snapshotResult?["deliveryBaseline"], .int(0))
        XCTAssertEqual(snapshotResult?["state"], .string("running"))
        XCTAssertEqual(snapshotResult?["lastSequence"], .int(12))
        XCTAssertEqual(snapshotResult?["truncated"], .bool(false))
        XCTAssertEqual(snapshotResult?["truncatedBeforeNs"], .null)
        XCTAssertEqual(snapshotResult?["storage"]?["enabled"], .bool(true))
        XCTAssertNotNil(snapshotResult?["configuration"]?["remote"]?["kind"])
        let segments = snapshotResult?["segments"]?.arrayValue ?? []
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?["textFinal"], .bool(true))

        let resyncEvent = frames[2]["params"]
        XCTAssertEqual(resyncEvent?["generation"], .int(2))
        XCTAssertEqual(resyncEvent?["deliverySequence"], .int(1))
        XCTAssertEqual(resyncEvent?["event"]?["type"], .string("segment.upsert"))
    }

    func testErrorsFixtureMatchesErrorConstructors() throws {
        let frames = try TestPaths.fixture("errors.jsonl")
        let methodNotFound = frames[1]["error"]
        XCTAssertEqual(
            methodNotFound, RPCError.methodNotFound().jsonValue,
            "worker's -32601 shape must equal the golden fixture")

        let invalidLocale = frames[3]["error"]
        XCTAssertEqual(invalidLocale?["code"], .int(-32602))
        XCTAssertEqual(invalidLocale?["data"]?["code"], .string("invalidParams"))
        XCTAssertEqual(invalidLocale?["data"]?["recoverable"], .bool(true))
        XCTAssertEqual(invalidLocale?["data"]?["userAction"], .string("choose ja-JP or en-US"))

        let busy = frames[5]["error"]
        XCTAssertEqual(busy?["code"], .int(-32002))
        XCTAssertEqual(busy?["data"]?["code"], .string("invalidState"))
        XCTAssertEqual(busy?["message"], .string("a session is already active"))

        let version = frames[7]["error"]
        XCTAssertEqual(version?["code"], .int(-32001))
        XCTAssertEqual(version?["data"]?["code"], .string("incompatibleProtocol"))
        XCTAssertEqual(version?["data"]?["recoverable"], .bool(false))
    }

    func testWireConfigRoundTripsThroughCore() throws {
        let config = WireSessionConfig(
            localeIdentifier: "ja-JP",
            remote: .bundleID("us.zoom.xos"),
            microphoneDeviceUID: nil,
            diarization: "off",
            requireDiarization: false,
            storage: .init(enabled: true))
        let core = SessionConfiguration(
            localeIdentifier: config.localeIdentifier,
            remote: coreCaptureSelection(config.remote),
            diarization: .off,
            requireDiarization: config.requireDiarization ?? false,
            storage: StoragePolicy(mode: .journal))
        let projected = wireConfig(from: core)
        XCTAssertEqual(projected, config)
    }

    func testTelemetryMetricsNullsForUnmeasured() {
        let telemetry = WireTelemetryMetrics(
            sessionID: UUID(), cpuPercent: nil, rssBytes: nil, asrLagMs: nil,
            gapCount: 2, diarizationState: "off", queueHighWater: nil)
        let json = telemetry.jsonValue
        XCTAssertEqual(json["cpuPercent"], .null)
        XCTAssertEqual(json["rssBytes"], .null)
        XCTAssertEqual(json["gapCount"], .int(2))
        XCTAssertEqual(json["diarizationState"], .string("off"))
    }
}
