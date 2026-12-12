// Core Audio property helpers, process enumeration, device lookup, and
// mach-time conversion. Signatures follow the installed SDK headers
// (processtap-api.md; compile- and runtime-verified by spike-tap).

import CoreAudio
import Foundation
import TsumugiCore

enum CoreAudioError: Error {
    case propertyFailure(selector: String, status: OSStatus)
    case callFailure(call: String, status: OSStatus)
}

func audioPropertyAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
        mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
}

func audioGetProperty<T: FixedWidthInteger>(
    _ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, type: T.Type
) throws -> T {
    var address = AudioObjectPropertyAddress(
        mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var value = T.zero
    var size = UInt32(MemoryLayout<T>.stride)
    let status = withUnsafeMutablePointer(to: &value) { pointer in
        AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, pointer)
    }
    guard status == noErr else {
        throw CoreAudioError.propertyFailure(selector: selectorDescription(selector), status: status)
    }
    return value
}

func audioGetPropertyArray<T: FixedWidthInteger>(
    _ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, type: T.Type
) throws -> [T] {
    var address = AudioObjectPropertyAddress(
        mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    let sizeStatus = AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size)
    guard sizeStatus == noErr, size > 0 else {
        return []
    }
    let count = Int(size) / MemoryLayout<T>.stride
    var values = [T](repeating: T.zero, count: count)
    let status = values.withUnsafeMutableBufferPointer { buffer in
        AudioObjectGetPropertyData(
            objectID, &address, 0, nil, &size, buffer.baseAddress!)
    }
    guard status == noErr else {
        throw CoreAudioError.propertyFailure(selector: selectorDescription(selector), status: status)
    }
    return values
}

private func selectorDescription(_ selector: AudioObjectPropertySelector) -> String {
    String(describing: selector)
}

struct AudioProcessInfo: Equatable, Sendable {
    var objectID: AudioObjectID
    var pid: pid_t
    var bundleID: String?
    var isRunning: Bool
}

enum AudioSystem {
    static let systemObject = AudioObjectID(kAudioObjectSystemObject)

    static func audioProcesses() throws -> [AudioProcessInfo] {
        let objectIDs = try audioGetPropertyArray(
            systemObject, kAudioHardwarePropertyProcessObjectList, type: AudioObjectID.self)
        return objectIDs.compactMap { objectID in
            guard
                let pid = try? audioGetProperty(
                    objectID, kAudioProcessPropertyPID, type: pid_t.self)
            else { return nil }
            let bundleID = try? audioStringProperty(
                objectID, kAudioProcessPropertyBundleID)
            let running = (try? audioGetProperty(
                objectID, kAudioProcessPropertyIsRunning, type: UInt32.self)) ?? 0
            return AudioProcessInfo(
                objectID: objectID, pid: pid, bundleID: bundleID, isRunning: running != 0)
        }
    }

    static func processObject(forPID pid: pid_t) throws -> AudioObjectID? {
        var address = audioPropertyAddress(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pidValue = pid
        var output = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.stride)
        let status = withUnsafeMutablePointer(to: &pidValue) { qualifier in
            AudioObjectGetPropertyData(
                systemObject, &address, UInt32(MemoryLayout<pid_t>.stride), qualifier, &size,
                &output)
        }
        guard status == noErr else { return nil }
        guard output != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return output
    }

    static func deviceObject(forUID uid: String) -> AudioObjectID? {
        if uid == "default" {
            var address = audioPropertyAddress(kAudioHardwarePropertyDefaultInputDevice)
            var output = AudioObjectID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioObjectID>.stride)
            let status = AudioObjectGetPropertyData(
                systemObject, &address, 0, nil, &size, &output)
            guard status == noErr, output != AudioObjectID(kAudioObjectUnknown) else {
                return nil
            }
            return output
        }
        var address = audioPropertyAddress(kAudioHardwarePropertyTranslateUIDToDevice)
        var cfUID = uid as CFString
        var output = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.stride)
        let status = withUnsafeMutablePointer(to: &cfUID) { qualifier in
            AudioObjectGetPropertyData(
                systemObject, &address, UInt32(MemoryLayout<CFString>.stride), qualifier, &size,
                &output)
        }
        guard status == noErr, output != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return output
    }

    static func deviceStreamFormat(objectID: AudioObjectID) throws -> AudioFormat {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.stride)
        let status = withUnsafeMutablePointer(to: &asbd) { pointer in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr else {
            throw CoreAudioError.propertyFailure(selector: "StreamFormat", status: status)
        }
        return AudioFormat(sampleRate: asbd.mSampleRate, channelCount: Int(asbd.mChannelsPerFrame))
    }

    static func audioStringProperty(
        _ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector
    ) throws -> String? {
        var address = audioPropertyAddress(selector)
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.stride)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr else { return nil }
        return value as String
    }
}

/// mach_absolute_time ticks -> nanoseconds, cached timebase.
enum MachTime {
    private static let nsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom)
    }()

    static func nanoseconds(fromHostTicks ticks: UInt64) -> Int64 {
        Int64((Double(ticks) * nsPerTick).rounded())
    }
}
