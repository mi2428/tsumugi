// Microphone capture through Apple's voice-processing I/O. On macOS the
// input node subtracts the audio the output device is playing from the
// microphone signal ("taking out any of the audio that is played from the
// device", AVAudioIONode.setVoiceProcessingEnabled), so meeting audio from
// the speakers stays out of the microphone track. This is the echo canceller
// FaceTime uses. The engine renders silence; the reference is the output
// device's mix, so cancellation is route-dependent: audio played on a
// non-default output is not cancelled.
//
// Ordering matters. Selecting the microphone after voice processing is
// enabled and starting immediately fails with -10875 (the output node cannot
// initialize); selecting it before enabling starts cleanly. The processed
// input arrives on channel 0 at the node's native rate, so the tap writes
// mono chunks with the node's host time.

import AVFoundation
import CoreAudio
import Darwin
import Foundation
import Synchronization
import TsumugiCore

public final class VoiceProcessingInputCapture: AudioCapture, Sendable {
    private struct Owned {
        var engine: AVAudioEngine?
        var streamID = UUID.zero
        /// Format reported by resolveFormat; start() must deliver the same.
        var resolvedSampleRate: Double = 0
    }
    private let state = Mutex<Owned>(Owned())
    private static let tapFrames: AVAudioFrameCount = 1024

    public init() {}

    public func listSources() async throws -> [AudioSourceInfo] {
        try await DeviceInputCapture().listSources()
    }

    public func resolveFormat(for selection: CaptureSelection) async throws -> AudioFormat {
        guard case .inputDevice(let uid) = selection else {
            throw TsumugiError(
                code: .invalidConfiguration,
                message: "VoiceProcessingInputCapture requires an .inputDevice selection")
        }
        guard let device = AudioSystem.deviceObject(forUID: uid) else {
            throw TsumugiError(code: .captureFailed, message: "input device not found: \(uid)")
        }
        let (engine, format) = try Self.makeVoiceEngine(device: device)
        // Only the format is needed here; start() builds its own engine.
        _ = engine
        state.withLock { $0.resolvedSampleRate = format.sampleRate }
        return AudioFormat(sampleRate: format.sampleRate, channelCount: 1)
    }

    public func start(
        _ selection: CaptureSelection, source: AudioSourceKind, timeOriginNs: Int64,
        writer: any AudioChunkWriter, reporter: any AudioEventReporting
    ) async throws {
        guard case .inputDevice(let uid) = selection else {
            throw TsumugiError(
                code: .invalidConfiguration,
                message: "VoiceProcessingInputCapture requires an .inputDevice selection")
        }
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        guard granted else {
            throw TsumugiError(
                code: .capturePermissionDenied,
                message:
                    "audio input access denied; enable Microphone for the app in System Settings > Privacy & Security",
                fatal: true, source: source)
        }
        guard let device = AudioSystem.deviceObject(forUID: uid) else {
            throw TsumugiError(code: .captureFailed, message: "input device not found: \(uid)")
        }
        let resolvedSampleRate = state.withLock { $0.resolvedSampleRate }
        let (engine, format) = try Self.makeVoiceEngine(device: device)
        if resolvedSampleRate > 0, abs(format.sampleRate - resolvedSampleRate) > 0.5 {
            let change = "\(resolvedSampleRate) -> \(format.sampleRate)"
            throw TsumugiError(
                code: .captureFailed,
                message: "voice processing sample rate changed (\(change)); restart the session",
                source: source)
        }

        let streamID = UUID()
        let sequenceCounter = SequenceCounter()
        let sampleRate = format.sampleRate
        let input = engine.inputNode
        // Channel 0 carries the processed microphone; the remaining channels
        // of the voice-processing format duplicate it.
        input.installTap(onBus: 0, bufferSize: Self.tapFrames, format: format) { buffer, when in
            guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
            let hostTimeNs =
                when.isHostTimeValid
                ? MachTime.nanoseconds(fromHostTicks: when.hostTime)
                : MachTime.nanoseconds(fromHostTicks: mach_absolute_time())
            _ = writer.write(
                streamID: streamID, epoch: 0, sequence: sequenceCounter.next(),
                hostTimeNs: hostTimeNs, sampleRate: sampleRate, channelCount: 1,
                frames: UnsafeBufferPointer(
                    start: channels[0], count: Int(buffer.frameLength)))
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw TsumugiError(
                code: .captureFailed, message: "voice processing engine failed to start",
                source: source, underlying: String(describing: error))
        }
        state.withLock {
            $0.engine = engine
            $0.streamID = streamID
        }
        await reporter.reportSourceChanged(
            SourceChangedPayload(
                source: source, streamID: streamID, action: .attached, newEpoch: 0,
                format: AudioFormat(sampleRate: sampleRate, channelCount: 1),
                detail: "voice processing live; reference is the default output device"))
    }

    public func stop() async {
        let owned = state.withLock { current -> Owned in
            let snapshot = current
            current = Owned(resolvedSampleRate: current.resolvedSampleRate)
            return snapshot
        }
        guard let engine = owned.engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    /// Builds a stopped engine with the microphone selected and voice
    /// processing enabled. The engine must be built the same way for
    /// resolveFormat and start so the format cannot drift between them.
    private static func makeVoiceEngine(
        device: AudioObjectID
    ) throws -> (engine: AVAudioEngine, format: AVAudioFormat) {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        guard let unit = input.audioUnit else {
            throw TsumugiError(
                code: .captureFailed, message: "voice processing input has no audio unit")
        }
        // Select the microphone before enabling voice processing: switching
        // the device afterwards and starting immediately fails with -10875.
        var deviceID = device
        let setStatus = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &deviceID, UInt32(MemoryLayout<AudioObjectID>.size))
        guard setStatus == noErr else {
            throw TsumugiError(
                code: .captureFailed,
                message: "voice processing rejected the microphone selection",
                underlying: "status \(setStatus)")
        }
        // Enabling voice processing replaces this unit, so the selection can
        // only be read back before it starts; afterwards the property is gone.
        var selectedDevice = AudioObjectID(kAudioObjectUnknown)
        var selectionSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let selectionStatus = AudioUnitGetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &selectedDevice, &selectionSize)
        guard selectionStatus == noErr, selectedDevice == device else {
            throw TsumugiError(
                code: .captureFailed,
                message: "voice processing did not accept the selected microphone",
                underlying: "status \(selectionStatus)")
        }
        do {
            try input.setVoiceProcessingEnabled(true)
        } catch {
            throw TsumugiError(
                code: .captureFailed,
                message: "voice processing is unavailable for this microphone and output",
                underlying: String(describing: error))
        }
        // Keep the user's level for transcription; leave noise suppression
        // and echo cancellation as the platform tunes them.
        input.isVoiceProcessingAGCEnabled = false
        input.voiceProcessingOtherAudioDuckingConfiguration =
            AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                enableAdvancedDucking: false, duckingLevel: .min)

        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
            format.commonFormat == .pcmFormatFloat32, !format.isInterleaved
        else {
            throw TsumugiError(
                code: .captureFailed,
                message: "voice processing delivered an unusable input format",
                underlying:
                    "\(format.sampleRate) Hz, \(format.channelCount) ch, \(format.commonFormat.rawValue)")
        }
        return (engine, format)
    }
}
