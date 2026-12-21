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
// mono chunks with the node's host time. A start that delivers no input
// falls back to the raw input device with a warning.

import AVFoundation
import CoreAudio
import Darwin
import Foundation
import Synchronization
import TsumugiCore

public final class VoiceProcessingInputCapture: AudioCapture, Sendable {
    private struct Owned {
        var engine: AVAudioEngine?
        /// Built by resolveFormat and handed to start(): creating a second
        /// voice-processing engine right after releasing the first leaves the
        /// input intermittently silent, so there is exactly one engine.
        var pendingEngine: AVAudioEngine?
        var pendingFormat: AVAudioFormat?
        var pendingDeviceUID: String?
        /// Raw capture used when voice processing starts but delivers nothing.
        var fallback: DeviceInputCapture?
        var streamID = UUID.zero
        /// Format reported by resolveFormat; start() must deliver the same.
        var resolvedSampleRate: Double = 0
    }
    private let state = Mutex<Owned>(Owned())
    private static let tapFrames: AVAudioFrameCount = 1024
    private static let firstBufferTimeoutNs: UInt64 = 1_200_000_000

    /// Counts the first buffer so start() can tell a silent engine from a
    /// working one.
    private final class FirstWriteWriter: AudioChunkWriter, @unchecked Sendable {
        private let inner: any AudioChunkWriter
        private let wrote = Mutex<Bool>(false)

        init(_ inner: any AudioChunkWriter) { self.inner = inner }

        var hasWritten: Bool { wrote.withLock { $0 } }

        func write(
            streamID: UUID, epoch: Int, sequence: Int64, hostTimeNs: Int64, sampleRate: Double,
            channelCount: Int, frames: UnsafeBufferPointer<Float>
        ) -> Bool {
            wrote.withLock { if !$0 { $0 = true } }
            return inner.write(
                streamID: streamID, epoch: epoch, sequence: sequence, hostTimeNs: hostTimeNs,
                sampleRate: sampleRate, channelCount: channelCount, frames: frames)
        }

        var freeBytes: Int { inner.freeBytes }
    }

    /// Keeps the session stream identity when the raw fallback reports its
    /// own source change.
    private final class FallbackReporter: AudioEventReporting, Sendable {
        private let inner: any AudioEventReporting
        private let streamID: UUID

        init(inner: any AudioEventReporting, streamID: UUID) {
            self.inner = inner
            self.streamID = streamID
        }

        func reportGap(_ gap: AudioGapPayload) async { await inner.reportGap(gap) }

        func reportSourceChanged(_ change: SourceChangedPayload) async {
            await inner.reportSourceChanged(
                SourceChangedPayload(
                    source: change.source, streamID: streamID, action: change.action,
                    newEpoch: change.newEpoch, format: change.format,
                    detail: "raw microphone fallback: \(change.detail ?? "")"))
        }

        func reportWarning(_ warning: WarningPayload) async { await inner.reportWarning(warning) }
        func reportLevel(_ levelDb: Double) async { await inner.reportLevel(levelDb) }
    }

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
        state.withLock {
            $0.pendingEngine = engine
            $0.pendingFormat = format
            $0.pendingDeviceUID = uid
            $0.resolvedSampleRate = format.sampleRate
        }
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
        let pending = state.withLock {
            current -> (engine: AVAudioEngine, format: AVAudioFormat)? in
            guard current.pendingDeviceUID == uid, let engine = current.pendingEngine,
                let format = current.pendingFormat
            else {
                current.pendingEngine = nil
                current.pendingFormat = nil
                current.pendingDeviceUID = nil
                return nil
            }
            current.pendingEngine = nil
            current.pendingFormat = nil
            current.pendingDeviceUID = nil
            return (engine, format)
        }
        let (engine, format) = try pending ?? Self.makeVoiceEngine(device: device)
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
        let gated = FirstWriteWriter(writer)
        // Channel 0 carries the processed microphone; the remaining channels
        // of the voice-processing format duplicate it.
        input.installTap(onBus: 0, bufferSize: Self.tapFrames, format: format) { buffer, when in
            guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
            let hostTimeNs =
                when.isHostTimeValid
                ? MachTime.nanoseconds(fromHostTicks: when.hostTime)
                : MachTime.nanoseconds(fromHostTicks: mach_absolute_time())
            _ = gated.write(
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
        // Voice processing can start and still deliver nothing when another
        // client holds it (Zoom, FaceTime). Prefer a working raw microphone
        // over a silent stream.
        let deadline = ContinuousClock.now + .nanoseconds(Int(Self.firstBufferTimeoutNs))
        while !gated.hasWritten, ContinuousClock.now < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard gated.hasWritten else {
            input.removeTap(onBus: 0)
            engine.stop()
            try await startRawFallback(
                selection, source: source, timeOriginNs: timeOriginNs, writer: writer,
                reporter: reporter, sampleRate: sampleRate, streamID: streamID)
            return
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
        if let fallback = owned.fallback {
            await fallback.stop()
        }
        guard let engine = owned.engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    /// Starts the HAL input-device capture with the same writer when voice
    /// processing cannot deliver audio. The raw format must already match
    /// what resolveFormat promised, otherwise the session fails instead of
    /// feeding the pipeline wrongly formatted audio.
    private func startRawFallback(
        _ selection: CaptureSelection, source: AudioSourceKind, timeOriginNs: Int64,
        writer: any AudioChunkWriter, reporter: any AudioEventReporting,
        sampleRate: Double, streamID: UUID
    ) async throws {
        let raw = DeviceInputCapture()
        let rawFormat = try await raw.resolveFormat(for: selection)
        guard abs(rawFormat.sampleRate - sampleRate) < 0.5, rawFormat.channelCount == 1 else {
            throw TsumugiError(
                code: .captureFailed,
                message:
                    "voice processing delivered no audio and the raw microphone format does not match",
                source: source,
                underlying:
                    "\(rawFormat.sampleRate) Hz, \(rawFormat.channelCount) ch vs \(sampleRate) Hz, 1 ch")
        }
        try await raw.start(
            selection, source: source, timeOriginNs: timeOriginNs, writer: writer,
            reporter: FallbackReporter(inner: reporter, streamID: streamID))
        state.withLock { $0.fallback = raw }
        await reporter.reportWarning(
            WarningPayload(
                code: TsumugiWarningCode.echoCancellationUnavailable,
                message:
                    "voice processing delivered no microphone audio; continuing with the raw microphone (transcript echo removal stays active)",
                source: source, recoverable: true))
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
