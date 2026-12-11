import XCTest
@testable import TsumugiCore

final class RingTests: XCTestCase {
    func testWriteAndPopRoundTrip() {
        let ring = SPSCByteRing(capacityBytes: 4096)
        let payload = Data("hello ring".utf8)
        let written = payload.withUnsafeBytes { bytes in
            ring.writeRecord(bytes)
        }
        XCTAssertTrue(written)
        var received: Data?
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: 1024, alignment: 16)
        defer { scratch.deallocate() }
        let popped = ring.popRecord(scratch: scratch, scratchCapacity: 1024) { body in
            received = Data(body)
        }
        XCTAssertTrue(popped)
        XCTAssertEqual(received, payload)
    }

    func testWrapAroundSurvivesManyRecords() {
        let ring = SPSCByteRing(capacityBytes: 512)
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: 256, alignment: 16)
        defer { scratch.deallocate() }
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func nextByte() -> UInt8 {
            seed ^= seed << 13
            seed ^= seed >> 7
            seed ^= seed << 17
            return UInt8(truncatingIfNeeded: seed)
        }
        for i in 0..<256 {
            let size = 8 + Int(nextByte() % 24)
            let data = Data((0..<size).map { _ in nextByte() })
            let written = data.withUnsafeBytes { bytes in
                ring.writeRecord(bytes)
            }
            XCTAssertTrue(written, "record \(i) of \(size) bytes must fit (wrap cycle \(i / 10))")
            var received: Data?
            let popped = ring.popRecord(scratch: scratch, scratchCapacity: 256) { body in
                received = Data(body)
            }
            XCTAssertTrue(popped, "record \(i) must pop right after write")
            XCTAssertEqual(received, data)
        }
        XCTAssertFalse(ring.popRecord(scratch: scratch, scratchCapacity: 256) { _ in })
    }

    func testOverflowDropsAndCounts() {
        let ring = SPSCByteRing(capacityBytes: 128)
        let big = Data(repeating: 0xAB, count: 100)
        let first = big.withUnsafeBytes { ring.writeRecord($0) }
        XCTAssertTrue(first)
        let second = big.withUnsafeBytes { ring.writeRecord($0) }
        XCTAssertFalse(second)
        XCTAssertEqual(ring.totalOverflowEvents, 1)
        XCTAssertEqual(ring.totalDroppedFrames, 1)
    }

    func testRingFrameWriterRoundTripsHeaderAndSamples() {
        let ring = SPSCByteRing(capacityBytes: 1 << 16)
        let writer = RingFrameWriter(ring: ring, maxRecordBytes: 4096)
        let samples: [Float] = (0..<960).map { Float($0) * 0.001 }
        let ok = samples.withUnsafeBufferPointer { buffer in
            writer.write(
                streamID: UUID(), epoch: 2, sequence: 7, hostTimeNs: 123_456,
                sampleRate: 48_000, channelCount: 2, frames: buffer)
        }
        XCTAssertTrue(ok)
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: 8192, alignment: 64)
        defer { scratch.deallocate() }
        var decoded: (header: RingRecordHeader, samples: UnsafeBufferPointer<Float>)?
        let popped = ring.popRecord(scratch: scratch, scratchCapacity: 8192) { body in
            decoded = RingDecoder.decode(body)
        }
        XCTAssertTrue(popped)
        XCTAssertEqual(decoded?.header.epoch, 2)
        XCTAssertEqual(decoded?.header.sequence, 7)
        XCTAssertEqual(decoded?.header.sampleRate, 48_000)
        XCTAssertEqual(decoded?.header.frameCount, 480, "frameCount counts frames, not interleaved samples")
        XCTAssertEqual(decoded?.header.channelCount, 2)
        XCTAssertEqual(Array(decoded!.samples), samples)
    }
}
