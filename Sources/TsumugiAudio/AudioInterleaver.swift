// Realtime HAL buffer adapter: some devices/taps deliver one buffer per
// channel (non-interleaved) instead of one interleaved buffer. The session
// ring and ASR expect interleaved Float32, so combine those buffers without
// allocating in the IOProc callback.

import CoreAudio
import Foundation
import TsumugiCore

enum AudioInterleaver {
    /// Writes one interleaved chunk. `scratch` is allocated when capture
    /// starts; the fallback preserves data if a device exceeds its capacity.
    static func write(
        buffers: UnsafeMutableAudioBufferListPointer,
        scratch: UnsafeMutableRawPointer?,
        scratchFrames: Int,
        scratchChannels: Int,
        streamID: UUID,
        sequence: Int64,
        hostTimeNs: Int64,
        sampleRate: Double,
        writer: any AudioChunkWriter
    ) {
        guard buffers.count > 0 else { return }
        if buffers.count == 1 {
            writeBuffer(
                buffers[0], streamID: streamID, sequence: sequence,
                hostTimeNs: hostTimeNs, sampleRate: sampleRate, writer: writer)
            return
        }

        let channelCount = buffers.reduce(0) { $0 + max(1, Int($1.mNumberChannels)) }
        let frames = buffers.map { buffer -> Int in
            let channels = max(1, Int(buffer.mNumberChannels))
            return Int(buffer.mDataByteSize) / (channels * MemoryLayout<Float32>.size)
        }.min() ?? 0
        guard channelCount > 0, frames > 0 else { return }

        guard let scratch, frames <= scratchFrames, channelCount <= scratchChannels else {
            // Should not happen with the fixed preallocated capacity. Keep the
            // old per-buffer behavior rather than dropping audio.
            for buffer in buffers {
                writeBuffer(
                    buffer, streamID: streamID, sequence: sequence,
                    hostTimeNs: hostTimeNs, sampleRate: sampleRate, writer: writer)
            }
            return
        }

        let output = scratch.assumingMemoryBound(to: Float.self)
        var channelOffset = 0
        for buffer in buffers {
            let channels = max(1, Int(buffer.mNumberChannels))
            guard let data = buffer.mData else { continue }
            let source = data.assumingMemoryBound(to: Float.self)
            for frame in 0..<frames {
                let sourceBase = frame * channels
                let targetBase = frame * channelCount + channelOffset
                for channel in 0..<channels {
                    output[targetBase + channel] = source[sourceBase + channel]
                }
            }
            channelOffset += channels
        }
        _ = writer.write(
            streamID: streamID, epoch: 0, sequence: sequence, hostTimeNs: hostTimeNs,
            sampleRate: sampleRate, channelCount: channelCount,
            frames: UnsafeBufferPointer(start: output, count: frames * channelCount))
    }

    private static func writeBuffer(
        _ buffer: AudioBuffer, streamID: UUID, sequence: Int64, hostTimeNs: Int64,
        sampleRate: Double, writer: any AudioChunkWriter
    ) {
        guard let data = buffer.mData, buffer.mDataByteSize > 0 else { return }
        let channels = max(1, Int(buffer.mNumberChannels))
        let bytesPerFrame = channels * MemoryLayout<Float32>.size
        let frames = Int(buffer.mDataByteSize) / bytesPerFrame
        guard frames > 0 else { return }
        let samples = data.assumingMemoryBound(to: Float.self)
        _ = writer.write(
            streamID: streamID, epoch: 0, sequence: sequence, hostTimeNs: hostTimeNs,
            sampleRate: sampleRate, channelCount: channels,
            frames: UnsafeBufferPointer(start: samples, count: frames * channels))
    }
}
