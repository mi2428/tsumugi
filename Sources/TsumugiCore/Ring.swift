// Realtime-safe SPSC byte ring. Producer = audio callback thread (no
// allocation, no locks beyond the two atomics, no logging). Consumer = audio
// worker task. Records may wrap; framing survives wrap via two-part copies.

import Foundation
import Synchronization

struct RingRecordHeader {
    var epoch: Int32
    var sequence: Int64
    var hostTimeNs: Int64
    var sampleRate: Double
    var channelCount: Int32
    var frameCount: Int32
    var reserved: UInt32 = 0
}

public final class SPSCByteRing: @unchecked Sendable {
    static let lengthFieldSize = 4

    private let storage: UnsafeMutableRawPointer
    private let capacity: Int
    private let head = Atomic<UInt64>(0)
    private let tail = Atomic<UInt64>(0)
    private let droppedFrames = Atomic<UInt64>(0)
    private let overflowEvents = Atomic<UInt64>(0)

    public init(capacityBytes: Int) {
        precondition(capacityBytes > 0)
        self.capacity = capacityBytes
        self.storage = UnsafeMutableRawPointer.allocate(byteCount: capacityBytes, alignment: 64)
        self.storage.initializeMemory(as: UInt8.self, repeating: 0, count: capacityBytes)
    }

    deinit {
        storage.deallocate()
    }

    public var capacityBytes: Int { capacity }
    public var freeBytes: Int { capacity - Int(head.load(ordering: .acquiring) - tail.load(ordering: .acquiring)) }
    /// Frames dropped because a write did not fit. Read by the worker to
    /// emit audio.gap events; the count is cumulative.
    public var totalDroppedFrames: UInt64 { droppedFrames.load(ordering: .relaxed) }
    public var totalOverflowEvents: UInt64 { overflowEvents.load(ordering: .relaxed) }

    /// Called by writers on failure so the gap accounting reflects real
    /// frame counts, not write attempts.
    public func addDroppedFrames(_ frames: Int32) {
        droppedFrames.wrappingAdd(UInt64(Int64(frames)), ordering: .relaxed)
        overflowEvents.wrappingAdd(1, ordering: .relaxed)
    }

    /// Realtime-safe. Returns false and records the drop when the record
    /// does not fit. Never blocks, allocates, or logs.
    public func writeRecord(_ body: UnsafeRawBufferPointer) -> Bool {
        let need = Self.lengthFieldSize + body.count
        if need + Self.lengthFieldSize > capacity { return false }
        let h = head.load(ordering: .relaxed)
        let t = tail.load(ordering: .acquiring)
        if UInt64(need) > UInt64(capacity) - (h - t) {
            droppedFrames.wrappingAdd(1, ordering: .relaxed)
            overflowEvents.wrappingAdd(1, ordering: .relaxed)
            return false
        }
        let pos = Int(h % UInt64(capacity))
        let lenLE = UInt32(body.count).littleEndian
        withUnsafeBytes(of: lenLE) { lenBytes in
            copyInto(lenBytes, startingAt: pos)
        }
        copyInto(body, startingAt: (pos + Self.lengthFieldSize) % capacity)
        head.store(h + UInt64(need), ordering: .releasing)
        return true
    }

    /// Consumer side. Pops the next complete record into `scratch` and hands
    /// the body to `handler`. Returns false when no complete record is
    /// available. Worker-thread only.
    public func popRecord(
        scratch: UnsafeMutableRawPointer, scratchCapacity: Int,
        handler: (UnsafeRawBufferPointer) -> Void
    ) -> Bool {
        let h = head.load(ordering: .acquiring)
        let t = tail.load(ordering: .relaxed)
        let available = Int(h - t)
        guard available >= Self.lengthFieldSize else { return false }
        let pos = Int(t % UInt64(capacity))
        let len = readUInt32LE(at: pos)
        let bodyLen = Int(len)
        let need = Self.lengthFieldSize + bodyLen
        guard available >= need else { return false }
        precondition(bodyLen <= scratchCapacity, "record larger than scratch capacity")
        readInto(bodyLen, from: (pos + Self.lengthFieldSize) % capacity, to: scratch)
        handler(UnsafeRawBufferPointer(start: scratch, count: bodyLen))
        tail.store(t + UInt64(need), ordering: .releasing)
        return true
    }

    private func copyInto(_ bytes: UnsafeRawBufferPointer, startingAt offset: Int) {
        let first = min(bytes.count, capacity - offset)
        storage.advanced(by: offset).copyMemory(from: bytes.baseAddress!, byteCount: first)
        if first < bytes.count {
            storage.copyMemory(
                from: bytes.baseAddress!.advanced(by: first), byteCount: bytes.count - first)
        }
    }

    private func readUInt32LE(at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for i in 0..<Self.lengthFieldSize {
            let byte = storage.load(fromByteOffset: (offset + i) % capacity, as: UInt8.self)
            value |= UInt32(byte) << (8 * UInt32(i))
        }
        return UInt32(littleEndian: value)
    }

    private func readInto(_ count: Int, from offset: Int, to destination: UnsafeMutableRawPointer) {
        let first = min(count, capacity - offset)
        destination.copyMemory(from: storage.advanced(by: offset), byteCount: first)
        if first < count {
            destination.advanced(by: first).copyMemory(
                from: storage, byteCount: count - first)
        }
    }
}

/// AudioChunkWriter over an SPSCByteRing. Frames are written as one record
/// with a RingRecordHeader prefix.
public final class RingFrameWriter: AudioChunkWriter, @unchecked Sendable {
    private let ring: SPSCByteRing
    private let staging: UnsafeMutableRawPointer
    private let stagingCapacity: Int

    public init(ring: SPSCByteRing, maxRecordBytes: Int) {
        self.ring = ring
        self.stagingCapacity = MemoryLayout<RingRecordHeader>.stride + maxRecordBytes
        self.staging = UnsafeMutableRawPointer.allocate(byteCount: stagingCapacity, alignment: 64)
    }

    deinit {
        staging.deallocate()
    }

    public var freeBytes: Int { ring.freeBytes }

    public func write(
        streamID: UUID, epoch: Int, sequence: Int64, hostTimeNs: Int64, sampleRate: Double,
        channelCount: Int, frames: UnsafeBufferPointer<Float>
    ) -> Bool {
        precondition(channelCount > 0)
        precondition(
            frames.count % channelCount == 0,
            "interleaved sample count must be a multiple of channelCount")
        let frameCount = frames.count / channelCount
        var header = RingRecordHeader(
            epoch: Int32(epoch), sequence: sequence, hostTimeNs: hostTimeNs, sampleRate: sampleRate,
            channelCount: Int32(channelCount), frameCount: Int32(frameCount))
        let headerSize = MemoryLayout<RingRecordHeader>.stride
        let samplesBytes = frames.count * MemoryLayout<Float>.size
        let bodyLength = headerSize + samplesBytes
        precondition(bodyLength <= stagingCapacity - 8, "record exceeds negotiated max")
        withUnsafeMutableBytes(of: &header) { headerBytes in
            staging.copyMemory(from: headerBytes.baseAddress!, byteCount: headerSize)
        }
        if let base = frames.baseAddress {
            staging.advanced(by: headerSize).copyMemory(from: base, byteCount: samplesBytes)
        }
        let written = ring.writeRecord(UnsafeRawBufferPointer(start: staging, count: bodyLength))
        if !written {
            ring.addDroppedFrames(Int32(frameCount))
        }
        return written
    }
}
