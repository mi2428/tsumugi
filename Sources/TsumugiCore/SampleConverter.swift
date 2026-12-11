// Sample conversion for pipeline fan-out (SPEC 6): mono fold-down in
// integer arithmetic, rate conversion via AVAudioConverter, passthrough when
// formats match. Channel up-mix is not supported (recorded constraint).

import AVFoundation
import Foundation

public final class SampleConverter: @unchecked Sendable {
    public let from: AudioFormat
    public let to: AudioFormat
    private let converter: AVAudioConverter?
    private let foldedInputChannels: Int

    public init(from: AudioFormat, to: AudioFormat) throws {
        guard from.sampleRate > 0, to.sampleRate > 0, from.channelCount >= 1,
            to.channelCount >= 1
        else {
            throw TsumugiError(
                code: .invalidConfiguration,
                message: "invalid audio formats: \(from) -> \(to)")
        }
        guard to.channelCount == 1 || from.channelCount == to.channelCount else {
            throw TsumugiError(
                code: .invalidConfiguration,
                message: "channel up-mix unsupported: \(from.channelCount) -> \(to.channelCount)")
        }
        self.from = from
        self.to = to
        self.foldedInputChannels = to.channelCount == 1 ? 1 : from.channelCount
        if from.sampleRate != to.sampleRate {
            guard let input = AVAudioFormat(
                standardFormatWithSampleRate: from.sampleRate,
                channels: AVAudioChannelCount(foldedInputChannels)),
                let output = AVAudioFormat(
                    standardFormatWithSampleRate: to.sampleRate,
                    channels: AVAudioChannelCount(to.channelCount)),
                let converter = AVAudioConverter(from: input, to: output)
            else {
                throw TsumugiError(
                    code: .invalidConfiguration,
                    message: "cannot build converter \(from) -> \(to)")
            }
            self.converter = converter
        } else {
            self.converter = nil
        }
    }

    /// Converts one chunk. The returned chunk keeps the source sessionTime;
    /// its frameCount reflects the converted length. Allocates on the worker
    /// thread only (never in the realtime callback).
    public func convert(_ chunk: AudioChunk) throws -> AudioChunk {
        let needsFold = chunk.format.channelCount > foldedInputChannels
        let rateMatch = chunk.format.sampleRate == to.sampleRate
        if !needsFold && rateMatch && chunk.format.channelCount == to.channelCount {
            return chunk
        }
        let inputSamples: [Float]
        let inputChannels: Int
        if needsFold {
            inputSamples = Self.foldToMono(chunk.samples, channels: chunk.format.channelCount)
            inputChannels = 1
        } else {
            inputSamples = chunk.samples
            inputChannels = chunk.format.channelCount
        }
        guard rateMatch else {
            var converted = try convertRate(
                samples: inputSamples, inputChannels: inputChannels,
                inputFrames: chunk.frameCount, original: chunk)
            converted.sessionTimeNs = chunk.sessionTimeNs
            return converted
        }
        return AudioChunk(
            source: chunk.source, streamID: chunk.streamID, epoch: chunk.epoch,
            sequence: chunk.sequence, hostTimeNs: chunk.hostTimeNs,
            sessionTimeNs: chunk.sessionTimeNs, format: to,
            frameCount: chunk.frameCount, samples: inputSamples)
    }

    private func convertRate(
        samples: [Float], inputChannels: Int, inputFrames: Int, original: AudioChunk
    ) throws -> AudioChunk {
        guard let converter = converter else {
            throw TsumugiError(code: .internalError, message: "converter unavailable")
        }
        let inputFormat = converter.inputFormat
        let outputFormat = converter.outputFormat
        guard
            let inputBuffer = AVAudioPCMBuffer(
                pcmFormat: inputFormat,
                frameCapacity: AVAudioFrameCount(inputFrames))
        else {
            throw TsumugiError(code: .internalError, message: "input buffer allocation failed")
        }
        inputBuffer.frameLength = AVAudioFrameCount(inputFrames)
        let inData = inputBuffer.floatChannelData!
        for channel in 0..<inputChannels {
            for frame in 0..<inputFrames {
                inData[channel][frame] = samples[frame * inputChannels + channel]
            }
        }

        let estimatedFrames =
            Int((Double(inputFrames) * to.sampleRate / from.sampleRate).rounded(.up)) + 1024
        guard
            let outputBuffer = AVAudioPCMBuffer(
                pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(estimatedFrames))
        else {
            throw TsumugiError(code: .internalError, message: "output buffer allocation failed")
        }

        var consumed = false
        var conversionError: NSError?
        let status = converter.convert(
            to: outputBuffer, error: &conversionError
        ) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }
        if let conversionError = conversionError {
            throw TsumugiError(
                code: .internalError, message: "rate conversion failed",
                underlying: String(describing: conversionError))
        }
        guard status != .error, let outData = outputBuffer.floatChannelData else {
            throw TsumugiError(code: .internalError, message: "rate conversion status \(status)")
        }
        let outFrames = Int(outputBuffer.frameLength)
        let outChannels = Int(outputFormat.channelCount)
        var interleaved = [Float](repeating: 0, count: outFrames * outChannels)
        for channel in 0..<outChannels {
            let base = outData[channel]
            for frame in 0..<outFrames {
                interleaved[frame * outChannels + channel] = base[frame]
            }
        }
        return AudioChunk(
            source: original.source, streamID: original.streamID, epoch: original.epoch,
            sequence: original.sequence, hostTimeNs: original.hostTimeNs,
            sessionTimeNs: original.sessionTimeNs, format: to, frameCount: outFrames,
            samples: interleaved)
    }

    /// Averages multi-channel input down to mono. Public because consumers
    /// reproducing the diarization feed path need the same fold semantics.
    public static func foldToMono(_ samples: [Float], channels: Int) -> [Float] {
        guard channels > 1 else { return samples }
        let frames = samples.count / channels
        var mono = [Float](repeating: 0, count: frames)
        let scale = 1.0 / Float(channels)
        for frame in 0..<frames {
            var sum: Float = 0
            for channel in 0..<channels {
                sum += samples[frame * channels + channel]
            }
            mono[frame] = sum * scale
        }
        return mono
    }
}
