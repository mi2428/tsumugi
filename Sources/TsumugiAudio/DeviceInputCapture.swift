// Input-device capture: binds to an explicit device UID via the
// HAL (microphone, BlackHole, Loopback). The literal UID "default" resolves
// to the system default input device. The device is not owned beyond this
// session's IOProc; disappearing devices surface as gaps (Phase 3 lifecycle).

import AVFoundation
import CoreAudio
import Foundation
import Synchronization
import TsumugiCore

public final class DeviceInputCapture: AudioCapture, Sendable {
    private struct Owned {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var ioProcID: AudioDeviceIOProcID?
        var queue: DispatchQueue?
        var streamID = UUID.zero
        var scratchAddress: UInt = 0
    }

    private let state = Mutex<Owned>(Owned())

    public init() {}

    public func listSources() async throws -> [AudioSourceInfo] {
        let deviceIDs = try audioGetPropertyArray(
            AudioSystem.systemObject, kAudioHardwarePropertyDevices, type: AudioObjectID.self)
        return deviceIDs.compactMap { deviceID in
            let inputStreams = (try? audioGetProperty(
                deviceID, kAudioDevicePropertyStreams,
                scope: kAudioObjectPropertyScopeInput, type: UInt32.self)) ?? 0
            guard inputStreams > 0 else { return nil }
            let uid = (try? AudioSystem.audioStringProperty(
                deviceID, kAudioDevicePropertyDeviceUID)) ?? nil
            let name = (try? AudioSystem.audioStringProperty(
                deviceID, kAudioObjectPropertyName)) ?? nil
            guard let uid = uid else { return nil }
            return AudioSourceInfo(
                id: uid, kind: .inputDevice, pid: nil, bundleID: nil, name: name, uid: uid)
        }
    }

    public func resolveFormat(for selection: CaptureSelection) async throws -> AudioFormat {
        guard case .inputDevice(let uid) = selection else {
            throw TsumugiError(
                code: .invalidConfiguration,
                message: "DeviceInputCapture requires an .inputDevice selection")
        }
        guard let device = AudioSystem.deviceObject(forUID: uid) else {
            throw TsumugiError(code: .captureFailed, message: "input device not found: \(uid)")
        }
        return try AudioSystem.deviceStreamFormat(objectID: device)
    }

    public func start(
        _ selection: CaptureSelection, source: AudioSourceKind, timeOriginNs: Int64,
        writer: any AudioChunkWriter, reporter: any AudioEventReporting
    ) async throws {
        guard case .inputDevice(let uid) = selection else {
            throw TsumugiError(
                code: .invalidConfiguration,
                message: "DeviceInputCapture requires an .inputDevice selection")
        }
        // Core Audio does not surface the TCC prompt by itself. Request audio
        // input access before starting the IOProc; otherwise the OS may hand
        // back silence with no prompt. The hosting terminal app supplies the
        // microphone usage description.
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        guard granted else {
            throw TsumugiError(
                code: .capturePermissionDenied,
                message:
                    "audio input access denied; enable Microphone for the terminal app in System Settings > Privacy & Security",
                fatal: true, source: source)
        }
        guard let deviceID = AudioSystem.deviceObject(forUID: uid) else {
            throw TsumugiError(code: .captureFailed, message: "input device not found: \(uid)")
        }
        let format = try AudioSystem.deviceStreamFormat(objectID: deviceID)
        let streamID = UUID()
        let ioQueue = DispatchQueue(label: "tsumugi.device.io.\(UUID().uuidString)")
        let sequenceCounter = SequenceCounter()
        let scratchFrames = 16_384
        let scratchChannels = max(format.channelCount, 1)
        let scratch = UnsafeMutableRawPointer.allocate(
            byteCount: scratchFrames * scratchChannels * MemoryLayout<Float32>.size,
            alignment: 64)
        var procID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(
            &procID, deviceID, ioQueue
        ) { now, inputData, inputTime, _, _ in
            DeviceInputCapture.drain(
                inputData: inputData, now: now, inputTime: inputTime, timeOriginNs: timeOriginNs,
                streamID: streamID, source: source, format: format, writer: writer,
                sequenceCounter: sequenceCounter, scratch: scratch,
                scratchFrames: scratchFrames, scratchChannels: scratchChannels)
        }
        guard ioStatus == noErr, procID != nil else {
            scratch.deallocate()
            throw TsumugiError(
                code: .captureFailed, message: "AudioDeviceCreateIOProcIDWithBlock failed",
                source: source, underlying: "status \(ioStatus)")
        }
        let startStatus = AudioDeviceStart(deviceID, procID)
        guard startStatus == noErr else {
            if let created = procID {
                AudioDeviceDestroyIOProcID(deviceID, created)
            }
            scratch.deallocate()
            throw TsumugiError(
                code: .capturePermissionDenied,
                message: "AudioDeviceStart failed for \(uid) (permission denied or device busy)",
                source: source, underlying: "status \(startStatus)")
        }
        state.withLock { owned in
            owned.deviceID = deviceID
            owned.ioProcID = procID
            owned.queue = ioQueue
            owned.streamID = streamID
            owned.scratchAddress = UInt(bitPattern: scratch)
        }
        await reporter.reportSourceChanged(
            SourceChangedPayload(
                source: source, streamID: streamID, action: .attached, newEpoch: 0, format: format,
                detail: "input device \(uid) live"))
    }

    public func stop() async {
        let owned = state.withLock { current -> Owned in
            let snapshot = current
            current = Owned()
            return snapshot
        }
        guard owned.deviceID != AudioObjectID(kAudioObjectUnknown) else { return }
        if let procID = owned.ioProcID {
            AudioDeviceStop(owned.deviceID, procID)
            AudioDeviceDestroyIOProcID(owned.deviceID, procID)
        }
        if let scratch = UnsafeMutableRawPointer(bitPattern: owned.scratchAddress) {
            scratch.deallocate()
        }
    }

    private static func drain(
        inputData: UnsafePointer<AudioBufferList>, now: UnsafePointer<AudioTimeStamp>,
        inputTime: UnsafePointer<AudioTimeStamp>, timeOriginNs: Int64, streamID: UUID,
        source: AudioSourceKind, format: AudioFormat, writer: any AudioChunkWriter,
        sequenceCounter: SequenceCounter, scratch: UnsafeMutableRawPointer?,
        scratchFrames: Int, scratchChannels: Int
    ) {
        // inputTime is the time of the first sample in the input buffer; now is
        // when the callback happened. The former keeps chunk starts monotonic
        // when the IO thread is late, which the speech analyzer requires.
        let hostTimeNs: Int64
        if inputTime.pointee.mFlags.contains(.hostTimeValid) {
            hostTimeNs = MachTime.nanoseconds(fromHostTicks: inputTime.pointee.mHostTime)
        } else {
            hostTimeNs = MachTime.nanoseconds(fromHostTicks: now.pointee.mHostTime)
        }
        let buffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: inputData))
        let sequence = sequenceCounter.next()
        AudioInterleaver.write(
            buffers: buffers, scratch: scratch, scratchFrames: scratchFrames,
            scratchChannels: scratchChannels, streamID: streamID, sequence: sequence,
            hostTimeNs: hostTimeNs, sampleRate: format.sampleRate, writer: writer)
    }
}
