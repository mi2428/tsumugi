import CoreAudio
import Foundation
import Synchronization
import XCTest
@testable import TsumugiAudio
import TsumugiCore

final class AudioInterleaverTests: XCTestCase {
    private final class RecordingWriter: AudioChunkWriter, @unchecked Sendable {
        struct Chunk {
            var channels: Int
            var samples: [Float]
        }
        let chunks = Mutex<[Chunk]>([])
        var freeBytes: Int { 1 << 20 }

        func write(
            streamID: UUID, epoch: Int, sequence: Int64, hostTimeNs: Int64, sampleRate: Double,
            channelCount: Int, frames: UnsafeBufferPointer<Float>
        ) -> Bool {
            chunks.withLock { $0.append(Chunk(channels: channelCount, samples: Array(frames))) }
            return true
        }
    }

    func testNonInterleavedBuffersBecomeOneInterleavedChunk() throws {
        let frames = 3
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        let left = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        defer {
            left.deallocate()
            right.deallocate()
        }
        left.initialize(from: [1, 3, 5], count: frames)
        right.initialize(from: [2, 4, 6], count: frames)
        list.count = 2
        list[0] = AudioBuffer(
            mNumberChannels: 1, mDataByteSize: UInt32(frames * MemoryLayout<Float>.size),
            mData: UnsafeMutableRawPointer(left))
        list[1] = AudioBuffer(
            mNumberChannels: 1, mDataByteSize: UInt32(frames * MemoryLayout<Float>.size),
            mData: UnsafeMutableRawPointer(right))

        let scratch = UnsafeMutableRawPointer.allocate(
            byteCount: frames * 2 * MemoryLayout<Float>.size, alignment: 64)
        defer { scratch.deallocate() }
        let writer = RecordingWriter()
        AudioInterleaver.write(
            buffers: list, scratch: scratch, scratchFrames: frames, scratchChannels: 2,
            streamID: UUID(), sequence: 1, hostTimeNs: 2, sampleRate: 48_000, writer: writer)

        let chunks = writer.chunks.withLock { $0 }
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks.first?.channels, 2)
        XCTAssertEqual(chunks.first?.samples, [1, 2, 3, 4, 5, 6])
    }
}
