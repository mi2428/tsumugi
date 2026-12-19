// Framing + dispatcher-level error contract tests. Covers the frame and
// error shapes in protocol/v1/fixtures/errors.jsonl.

import Foundation
import TsumugiRPC
import XCTest

final class FramingTests: XCTestCase {
    func testLinesSurviveArbitraryChunkSplits() throws {
        let line = #"{"jsonrpc":"2.0","id":"1","method":"initialize","params":{"note":"お疲れ様です会議を始めます"}}"#
        let bytes = Array(line.utf8) + [UInt8(ascii: "\n")]
        var framer = LineFramer()
        var received: [String] = []
        for byte in bytes {
            received += try framer.feed([byte][...])
        }
        XCTAssertEqual(received, [line])
    }

    func testCRLFIsTolerated() throws {
        var framer = LineFramer()
        let lines = try framer.feed(Data("a\r\nb\nc\r\n".utf8))
        XCTAssertEqual(lines, ["a", "b", "c"])
    }

    func testOversizedFrameThrowsAndResets() throws {
        var framer = LineFramer()
        let oversized = Array(repeating: UInt8(ascii: "a"), count: LineFramer.maxFrameBytes + 1)
        XCTAssertThrowsError(try framer.feed(oversized[...])) { error in
            XCTAssertEqual(error as? FrameError, .oversizedFrame)
        }
        XCTAssertEqual(framer.bufferedByteCount, 0)
        XCTAssertEqual(try framer.feed(Data("ok\n".utf8)), ["ok"])
    }

    func testInvalidUTF8Throws() throws {
        var framer = LineFramer()
        XCTAssertThrowsError(try framer.feed(Data([0xFF, 0x0A]))) { error in
            XCTAssertEqual(error as? FrameError, .invalidUTF8)
        }
    }

    func testMalformedJSONYieldsParseError() async {
        let harness = TestHarness()
        await harness.send("{not json")
        let lines = await harness.sink.waitForCount(1, timeout: .seconds(5))
        let parsed = JSONValue.parse(lines?.first ?? "")
        XCTAssertEqual(parsed?["id"], .null)
        XCTAssertEqual(parsed?["error"]?["code"], .int(-32700))
    }

    func testBatchAndNonObjectFramesAreInvalidRequests() async {
        let harness = TestHarness()
        await harness.send("[1,2]")
        let lines = await harness.sink.waitForCount(1, timeout: .seconds(5))
        XCTAssertEqual(JSONValue.parse(lines?.first ?? "")?["error"]?["code"], .int(-32600))
    }

    func testUnknownMethodReturnsMethodNotFound() async {
        let harness = TestHarness()
        await harness.request("20", method: "nosuch.method")
        let lines = await harness.sink.waitForCount(1, timeout: .seconds(5))
        let frame = JSONValue.parse(lines?.first ?? "")
        XCTAssertEqual(frame?["id"], .string("20"))
        XCTAssertEqual(frame?["error"]?["code"], .int(-32601))
        XCTAssertEqual(frame?["error"]?["message"], .string("method not found"))
        XCTAssertEqual(frame?["error"]?["data"]?["code"], .string("internal"))
    }

    func testVersionMismatchIsIncompatibleProtocol() async {
        let harness = TestHarness()
        await harness.request(
            "23", method: "initialize",
            params: .object([
                "protocolVersion": .int(99),
                "client": .object(["name": .string("shiina"), "version": .string("0.1.0")]),
            ]))
        let lines = await harness.sink.waitForCount(1, timeout: .seconds(5))
        let frame = JSONValue.parse(lines?.first ?? "")
        XCTAssertEqual(frame?["error"]?["code"], .int(-32001))
        XCTAssertEqual(frame?["error"]?["data"]?["code"], .string("incompatibleProtocol"))
        XCTAssertEqual(frame?["error"]?["data"]?["userAction"], .string("use protocolVersion 1"))
    }

    func testNotificationProducesNoResponse() async {
        let harness = TestHarness()
        await harness.send(
            JSONValue.object([
                "jsonrpc": .string("2.0"), "method": .string("client.note"),
                "params": .object([:]),
            ])
            .serialized())
        await harness.send(
            JSONValue.object([
                "jsonrpc": .string("2.0"), "id": .string("x"), "method": .string("worker.shutdown"),
            ])
            .serialized())
        let lines = await harness.sink.waitForCount(1, timeout: .seconds(5))
        let parsed = lines?.compactMap { JSONValue.parse($0) } ?? []
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?["id"], .string("x"))
    }

    func testNonStringRequestIDIsInvalid() async {
        let harness = TestHarness()
        await harness.send(
            JSONValue.object([
                "jsonrpc": .string("2.0"), "id": .int(7), "method": .string("sources.list"),
            ])
            .serialized())
        let lines = await harness.sink.waitForCount(1, timeout: .seconds(5))
        XCTAssertEqual(JSONValue.parse(lines?.first ?? "")?["error"]?["code"], .int(-32600))
    }

    func testMethodBeforeInitializeIsRejected() async {
        let harness = TestHarness()
        await harness.request("1", method: "session.start", params: .object([:]))
        let lines = await harness.sink.waitForCount(1, timeout: .seconds(5))
        let frame = JSONValue.parse(lines?.first ?? "")
        XCTAssertEqual(frame?["error"]?["code"], .int(-32002))
        XCTAssertEqual(frame?["error"]?["data"]?["code"], .string("invalidState"))
    }
}
