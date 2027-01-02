//
//  AudioOutputLatencyMonitor.swift
//  myPlayer2
//
//  The selected Core Audio output's latency informs how early to supply PCM.
//  The device clock still drives the presentation timeline.
//

import CoreAudio
import CryptoKit
import Foundation

public nonisolated struct AudioOutputLatencySnapshot: Equatable, Sendable {
    let deviceID: AudioDeviceID
    /// Core Audio's stable identifier for the output device. This is the value
    /// AVSampleBufferAudioRenderer uses to bind the synchronizer to the active
    /// device clock. It is optional because Core Audio may temporarily report
    /// no default device while a route is being reconfigured.
    public let deviceUID: String?
    public let deviceName: String
    public let transportType: UInt32
    public let sampleRate: Double
    public let deviceLatencyFrames: UInt32
    public let streamLatencyFrames: UInt32
    /// Bounded HAL latency for producer timing and diagnostics.
    public let seconds: Double

    public var isBluetooth: Bool {
        transportType == kAudioDeviceTransportTypeBluetooth
            || transportType == kAudioDeviceTransportTypeBluetoothLE
    }

    public static let zero = AudioOutputLatencySnapshot(
        deviceID: kAudioObjectUnknown,
        deviceUID: nil,
        deviceName: "unknown",
        transportType: kAudioDeviceTransportTypeUnknown,
        sampleRate: 0,
        deviceLatencyFrames: 0,
        streamLatencyFrames: 0,
        seconds: 0
    )
}

public nonisolated struct AudioOutputDeviceDescriptor: Equatable, Sendable {
    public let deviceID: AudioDeviceID
    public let uniqueID: String
    public let name: String
    public let transportType: UInt32
    public let sampleRate: Double
    public let isDefault: Bool

    public var id: String {
        AudioOutputLatencyMonitor.stableDeviceID(for: uniqueID)
    }

    public var isBluetooth: Bool {
        transportType == kAudioDeviceTransportTypeBluetooth
            || transportType == kAudioDeviceTransportTypeBluetoothLE
    }
}

extension Notification.Name {
    public static let audioOutputDevicePreferenceDidChange = Notification.Name(
        "com.kmgccc.player.audioOutputDevicePreferenceDidChange"
    )
}

public enum AudioOutputLatencyMonitor {

    public static func currentSnapshot(forDeviceUID preferredUID: String? = nil) -> AudioOutputLatencySnapshot {
        guard let deviceID = outputDeviceID(forUID: preferredUID),
              let sampleRate: Double = read(
                  deviceID,
                  selector: kAudioDevicePropertyNominalSampleRate
              ),
              sampleRate.isFinite, sampleRate > 0 else {
            return .zero
        }

        let streams = outputStreamIDs(for: deviceID)
        if preferredUID != nil, streams.isEmpty { return .zero }
        let transport: UInt32 = read(
            deviceID,
            selector: kAudioDevicePropertyTransportType
        ) ?? kAudioDeviceTransportTypeUnknown
        let deviceUID = stringValue(
            deviceID,
            selector: kAudioDevicePropertyDeviceUID
        )
        if let preferredUID, deviceUID != preferredUID { return .zero }
        let deviceLatency: UInt32 = read(
            deviceID,
            selector: kAudioDevicePropertyLatency,
            scope: kAudioObjectPropertyScopeOutput
        ) ?? 0

        var streamLatency: UInt32 = 0
        for streamID in streams {
            let latency: UInt32 = read(
                streamID,
                selector: kAudioStreamPropertyLatency
            ) ?? 0
            streamLatency = max(streamLatency, latency)
        }

        // Core Audio's device and stream latency properties are not guaranteed
        // to be additive. Bound the larger component during reconfiguration.
        let observedFrames = max(deviceLatency, streamLatency)
        let seconds = min(0.25, max(0, Double(observedFrames) / sampleRate))

        return AudioOutputLatencySnapshot(
            deviceID: deviceID,
            deviceUID: deviceUID,
            deviceName: deviceName(for: deviceID),
            transportType: transport,
            sampleRate: sampleRate,
            deviceLatencyFrames: deviceLatency,
            streamLatencyFrames: streamLatency,
            seconds: seconds
        )
    }

    public static func availableOutputDevices() -> [AudioOutputDeviceDescriptor] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioDeviceID>.size) else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: kAudioObjectUnknown, count: count)
        let status = deviceIDs.withUnsafeMutableBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return kAudioHardwareBadObjectError }
            var dataSize = size
            return AudioObjectGetPropertyData(
                systemObject,
                &address,
                0,
                nil,
                &dataSize,
                baseAddress
            )
        }
        guard status == noErr else { return [] }
        let defaultID = outputDeviceID()
        return deviceIDs.compactMap { deviceID in
            guard !outputStreamIDs(for: deviceID).isEmpty,
                  let uniqueID = stringValue(deviceID, selector: kAudioDevicePropertyDeviceUID),
                  let sampleRate: Double = read(deviceID, selector: kAudioDevicePropertyNominalSampleRate),
                  sampleRate > 0 else { return nil }
            return AudioOutputDeviceDescriptor(
                deviceID: deviceID,
                uniqueID: uniqueID,
                name: deviceName(for: deviceID),
                transportType: read(deviceID, selector: kAudioDevicePropertyTransportType)
                    ?? kAudioDeviceTransportTypeUnknown,
                sampleRate: sampleRate,
                isDefault: deviceID == defaultID
            )
        }
        .sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.uniqueID < rhs.uniqueID
        }
    }

    public nonisolated static func stableDeviceID(for uniqueID: String) -> String {
        let digest = SHA256.hash(data: Data(uniqueID.utf8))
            .prefix(12)
            .map { String(format: "%02x", $0) }
            .joined()
        return "audio-device-\(digest)"
    }

    /// Resolve a pinned route directly on each refresh. A disconnected device
    /// must not inherit the system default's latency or device profile.
    private static func outputDeviceID(forUID uid: String? = nil) -> AudioDeviceID? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: uid == nil
                ? kAudioHardwarePropertyDefaultOutputDevice
                : kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status: OSStatus
        if let uid {
            var qualifier = uid as CFString
            status = withUnsafePointer(to: &qualifier) { pointer in
                AudioObjectGetPropertyData(
                    system, &address, UInt32(MemoryLayout<CFString>.size), pointer, &size, &deviceID
                )
            }
        } else {
            status = AudioObjectGetPropertyData(system, &address, 0, nil, &size, &deviceID)
        }
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private static func outputStreamIDs(for deviceID: AudioDeviceID) -> [AudioStreamID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            deviceID,
            &address,
            0,
            nil,
            &size
        ) == noErr else { return [] }

        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        guard count > 0 else { return [] }
        var streams = [AudioStreamID](repeating: 0, count: count)
        let status = streams.withUnsafeMutableBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return kAudioHardwareBadObjectError }
            var dataSize = size
            return AudioObjectGetPropertyData(
                deviceID,
                &address,
                0,
                nil,
                &dataSize,
                baseAddress
            )
        }
        return status == noErr ? streams : []
    }

    private static func deviceName(for deviceID: AudioDeviceID) -> String {
        stringValue(deviceID, selector: kAudioObjectPropertyName)
            ?? "device#\(deviceID)"
    }

    private static func stringValue(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) -> String? {
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<CFString?>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            objectID,
            &address,
            0,
            nil,
            &size,
            &name
        ) == noErr else {
            return nil
        }
        // Core Audio transfers ownership of device name and UID CFStrings to the caller.
        return name?.takeRetainedValue() as String?
    }

    private static func read<T>(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> T? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: element
        )
        var size = UInt32(MemoryLayout<T>.size)
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<T>.size,
            alignment: MemoryLayout<T>.alignment
        )
        defer { storage.deallocate() }
        let status = AudioObjectGetPropertyData(
            objectID,
            &address,
            0,
            nil,
            &size,
            storage
        )
        return status == noErr ? storage.load(as: T.self) : nil
    }
}
