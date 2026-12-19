// Core Audio Process Tap capture: CATapDescription +
// AudioHardwareCreateProcessTap + tap-only private aggregate +
// AudioDeviceCreateIOProcIDWithBlock. Output is never muted
// (muteBehavior = .unmuted) and no system output device is rerouted.
// The realtime block only memcpys into the ring; chunk assembly happens on
// the session worker. Creation/teardown order follows the SDK guidance:
// IOProc -> aggregate -> tap.

import AVFoundation
import CoreAudio
import Foundation
import Synchronization
import TsumugiCore

public final class ProcessTapCapture: AudioCapture, Sendable {
    private struct Owned {
        var tapID = AudioObjectID(kAudioObjectUnknown)
        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        var ioProcID: AudioDeviceIOProcID?
        var queue: DispatchQueue?
        var streamID = UUID.zero
        var scratchAddress: UInt = 0
    }

    private let state = Mutex<Owned>(Owned())

    public init() {}

    public func listSources() async throws -> [AudioSourceInfo] {
        try AudioSystem.audioProcesses().map { process in
            AudioSourceInfo(
                id: "process-\(process.objectID)", kind: .outputProcess, pid: process.pid,
                bundleID: process.bundleID, name: process.bundleID, uid: nil)
        }
    }

    public func resolveFormat(for selection: CaptureSelection) async throws -> AudioFormat {
        switch selection {
        case .processIDs, .bundleID, .systemWide:
            // Tap format measured on this machine (48 kHz, 2 ch, Float32);
            // the actual format is re-read at start and reported via
            // sourceChanged(format:).
            AudioFormat(sampleRate: 48_000, channelCount: 2)
        case .inputDevice:
            throw TsumugiError(
                code: .invalidConfiguration,
                message: "ProcessTapCapture handles output-process selections")
        case .file:
            throw TsumugiError(
                code: .invalidConfiguration, message: "file selection belongs to FileAudioCapture")
        }
    }

    public func start(
        _ selection: CaptureSelection, source: AudioSourceKind, timeOriginNs: Int64,
        writer: any AudioChunkWriter, reporter: any AudioEventReporting
    ) async throws {
        let processObjects = try resolveProcessObjects(selection: selection)
        let description: CATapDescription
        if case .systemWide = selection {
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        } else {
            guard !processObjects.isEmpty else {
                throw TsumugiError(
                    code: .captureFailed, message: "no audio processes match the selection",
                    source: source)
            }
            description = CATapDescription(stereoMixdownOfProcesses: processObjects)
        }
        description.name = "tsumugi-\(UUID().uuidString)"
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        description.isPrivate = true
        if #available(macOS 26.0, *) {
            description.isProcessRestoreEnabled = false
        }

        var tapID = AudioObjectID(kAudioObjectUnknown)
        var createStatus = AudioHardwareCreateProcessTap(description, &tapID)
        guard createStatus == noErr, tapID != AudioObjectID(kAudioObjectUnknown) else {
            throw TsumugiError(
                code: .captureFailed, message: "AudioHardwareCreateProcessTap failed",
                source: source, underlying: "status \(createStatus)")
        }
        let tapFormat = tapStreamFormat(tapID)
        let sampleRate = tapFormat?.sampleRate ?? 48_000
        let channelCount = tapFormat?.channelCount ?? 2
        let scratchFrames = 16_384
        let scratchChannels = max(channelCount, 1)
        let scratch = UnsafeMutableRawPointer.allocate(
            byteCount: scratchFrames * scratchChannels * MemoryLayout<Float32>.size,
            alignment: 64)

        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        do {
            let tapUID = try AudioSystem.audioStringProperty(tapID, kAudioTapPropertyUID) ?? ""
            let subTap: [String: Any] = [
                kAudioSubTapUIDKey: tapUID,
                kAudioSubTapDriftCompensationKey: 1,
            ]
            let aggregate: [String: Any] = [
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceNameKey: "tsumugi-aggregate-\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: 1,
                kAudioAggregateDeviceIsStackedKey: 0,
                kAudioAggregateDeviceTapAutoStartKey: 0,
                kAudioAggregateDeviceSubDeviceListKey: [Any](),
                kAudioAggregateDeviceTapListKey: [subTap],
            ]
            createStatus = AudioHardwareCreateAggregateDevice(
                aggregate as CFDictionary, &aggregateID)
            guard createStatus == noErr, aggregateID != AudioObjectID(kAudioObjectUnknown) else {
                throw TsumugiError(
                    code: .captureFailed, message: "AudioHardwareCreateAggregateDevice failed",
                    source: source, underlying: "status \(createStatus)")
            }

            let streamID = UUID()
            let ioQueue = DispatchQueue(label: "tsumugi.tap.io.\(UUID().uuidString)")
            let sequenceCounter = SequenceCounter()
            var procID: AudioDeviceIOProcID?
            let ioStatus = AudioDeviceCreateIOProcIDWithBlock(
                &procID, aggregateID, ioQueue
            ) { now, inputData, inputTime, _, _ in
                Self.drain(
                    inputData: inputData, now: now, inputTime: inputTime, timeOriginNs: timeOriginNs,
                    streamID: streamID, source: source, sampleRate: sampleRate,
                    channelCount: channelCount, writer: writer, sequenceCounter: sequenceCounter,
                    scratch: scratch, scratchFrames: scratchFrames,
                    scratchChannels: scratchChannels
                )
            }
            guard ioStatus == noErr, procID != nil else {
                throw TsumugiError(
                    code: .captureFailed, message: "AudioDeviceCreateIOProcIDWithBlock failed",
                    source: source, underlying: "status \(ioStatus)")
            }
            let startStatus = AudioDeviceStart(aggregateID, procID)
            guard startStatus == noErr else {
                if let created = procID {
                    AudioDeviceDestroyIOProcID(aggregateID, created)
                }
                throw TsumugiError(
                    code: .captureFailed, message: "AudioDeviceStart failed", source: source,
                    underlying: "status \(startStatus)")
            }
            state.withLock { owned in
                owned.tapID = tapID
                owned.aggregateID = aggregateID
                owned.ioProcID = procID
                owned.queue = ioQueue
                owned.streamID = streamID
                owned.scratchAddress = UInt(bitPattern: scratch)
            }
        } catch {
            scratch.deallocate()
            teardownQuietly(tapID: tapID, aggregateID: aggregateID, ioProcID: nil)
            throw error
        }
        await reporter.reportSourceChanged(
            SourceChangedPayload(
                source: source, streamID: state.withLock { $0.streamID }, action: .attached,
                newEpoch: 0, format: AudioFormat(sampleRate: sampleRate, channelCount: channelCount),
                detail: "process tap live"))
    }

    public func stop() async {
        let owned = state.withLock { current -> Owned in
            let snapshot = current
            current = Owned()
            return snapshot
        }
        guard owned.aggregateID != AudioObjectID(kAudioObjectUnknown) else { return }
        if let procID = owned.ioProcID {
            AudioDeviceStop(owned.aggregateID, procID)
            AudioDeviceDestroyIOProcID(owned.aggregateID, procID)
        }
        AudioHardwareDestroyAggregateDevice(owned.aggregateID)
        if owned.tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(owned.tapID)
        }
        if let scratch = UnsafeMutableRawPointer(bitPattern: owned.scratchAddress) {
            scratch.deallocate()
        }
    }

    private func resolveProcessObjects(selection: CaptureSelection) throws -> [AudioObjectID] {
        switch selection {
        case .processIDs(let pids):
            return try pids.map { pid in
                guard let object = try AudioSystem.processObject(forPID: pid) else {
                    throw TsumugiError(
                        code: .captureFailed,
                        message: "pid \(pid) has no audio process object (not running or not playing)")
                }
                return object
            }
        case .bundleID(let bundleID):
            let processes = try AudioSystem.audioProcesses()
            let matches = processes.filter { process in
                guard let candidate = process.bundleID else { return false }
                return candidate == bundleID || candidate.hasPrefix("\(bundleID).")
            }
            guard !matches.isEmpty else {
                throw TsumugiError(
                    code: .captureFailed,
                    message: "no audio process found for bundle \(bundleID)")
            }
            return matches.map(\.objectID)
        case .systemWide:
            return []
        case .inputDevice, .file:
            throw TsumugiError(code: .invalidConfiguration, message: "unsupported selection")
        }
    }

    private func tapStreamFormat(_ tapID: AudioObjectID) -> AudioFormat? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.stride)
        let status = withUnsafeMutablePointer(to: &asbd) { pointer in
            AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr else { return nil }
        return AudioFormat(sampleRate: asbd.mSampleRate, channelCount: Int(asbd.mChannelsPerFrame))
    }

    private func teardownQuietly(tapID: AudioObjectID, aggregateID: AudioObjectID, ioProcID: AudioDeviceIOProcID?) {
        if let procID = ioProcID, aggregateID != AudioObjectID(kAudioObjectUnknown) {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        if aggregateID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
        }
    }

    /// Realtime-safe IOProc body: no allocation, no locks beyond the ring's
    /// atomics, no logging. Host time comes from `now` when valid (tap cycles
    /// always carry hostTimeValid on this platform; verified by local validation).
    private static func drain(
        inputData: UnsafePointer<AudioBufferList>, now: UnsafePointer<AudioTimeStamp>,
        inputTime: UnsafePointer<AudioTimeStamp>, timeOriginNs: Int64,
        streamID: UUID, source: AudioSourceKind, sampleRate: Double, channelCount: Int,
        writer: any AudioChunkWriter, sequenceCounter: SequenceCounter,
        scratch: UnsafeMutableRawPointer?, scratchFrames: Int, scratchChannels: Int
    ) {
        let hostTimeNs: Int64
        if now.pointee.mFlags.contains(.hostTimeValid) {
            hostTimeNs = MachTime.nanoseconds(fromHostTicks: now.pointee.mHostTime)
        } else {
            hostTimeNs = MachTime.nanoseconds(fromHostTicks: inputTime.pointee.mHostTime)
        }
        let buffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: inputData))
        let sequence = sequenceCounter.next()
        AudioInterleaver.write(
            buffers: buffers, scratch: scratch, scratchFrames: scratchFrames,
            scratchChannels: scratchChannels, streamID: streamID, sequence: sequence,
            hostTimeNs: hostTimeNs, sampleRate: sampleRate, writer: writer)
    }
}

final class SequenceCounter: Sendable {
    private let value = Atomic<Int64>(0)

    func next() -> Int64 {
        value.wrappingAdd(1, ordering: .relaxed).newValue
    }
}
