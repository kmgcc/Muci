//
//  CoreAudioProcessTapEngine.swift
//  myPlayer2
//
//  Public Core Audio Process Tap (macOS 14.2+, enhanced on macOS 26.0+) engine.
//  Captures real-time PCM exclusively from the target external player process(es)
//  without altering system output routing, muting playback, or touching microphone
//  permissions.
//
//  Real-time thread contract:
//  The Core Audio IOProc is a pure `@convention(c)` function operating on an
//  unmanaged `RTContext` with a pre-allocated lock-free SPSC ring buffer and a
//  wait-free DispatchSourceUserDataOr wake signal. Zero allocations, zero locks,
//  zero logging, zero SwiftUI/Actor scheduling occur on the audio thread.
//

import CoreAudio
import Darwin
import Foundation
import MuciFoundation
import Synchronization

public nonisolated struct ExternalAudioTarget: Equatable, Sendable {
    /// Tells targets of different origin apart.
    public let sourceName: String
    public let bundleIdentifier: String?
    public let pid: pid_t?
    public let displayName: String?

    public init(sourceName: String, bundleIdentifier: String?, pid: pid_t?, displayName: String?) {
        self.sourceName = sourceName
        self.bundleIdentifier = bundleIdentifier
        self.pid = pid
        self.displayName = displayName
    }

    var normalizedBundleID: String? {
        guard let bundleIdentifier else { return nil }
        let trimmed = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public var effectiveBundleID: String? {
        normalizedBundleID
    }

    public var descriptionLabel: String {
        if let displayName, !displayName.isEmpty { return displayName }
        if let bundle = effectiveBundleID { return bundle }
        if let pid { return "pid:\(pid)" }
        return sourceName
    }
}

public nonisolated struct ProcessTapRuntimeInfo: Equatable, Sendable {
    let targetLabel: String
    public let matchedProcessObjectCount: Int
    let usesBundleIDRestore: Bool
    public let usesTapOnlyAggregate: Bool
    let sampleRate: Double
    let channelCount: UInt32
    let bitsPerChannel: UInt32
    let isFloat: Bool
    let isNonInterleaved: Bool
    let bufferFrameSize: UInt32
    let targetProcessRunningOutput: Bool
}

public nonisolated enum ProcessTapEngineError: Error, LocalizedError, Sendable {
    case unsupportedOS
    case targetNotAvailable(String)
    case tapCreationFailed(OSStatus)
    case tapUIDReadFailed(OSStatus)
    case aggregateCreationFailed(OSStatus)
    case ioProcCreationFailed(OSStatus)
    case deviceStartFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .unsupportedOS:
            return "当前 macOS 版本不支持 Core Audio Process Tap"
        case .targetNotAvailable(let target):
            return "目标播放器未运行音频进程（\(target)）"
        case .tapCreationFailed(let status):
            return "创建 Process Tap 失败（OSStatus \(status)）"
        case .tapUIDReadFailed(let status):
            return "读取 Tap UID 失败（OSStatus \(status)）"
        case .aggregateCreationFailed(let status):
            return "创建私有聚合设备失败（OSStatus \(status)）"
        case .ioProcCreationFailed(let status):
            return "注册音频 IOProc 失败（OSStatus \(status)）"
        case .deviceStartFailed(let status):
            return "启动音频捕获设备失败（OSStatus \(status)）"
        }
    }
}

/// Real-time callback context passed as an unmanaged raw pointer to the C IOProc.
/// Lives strictly longer than the registered IOProc (`AudioDeviceDestroyIOProcID`
/// always completes before `Unmanaged.release()`).
private nonisolated final class ProcessTapRTContext: @unchecked Sendable {
    let ringBuffer: LockFreeAudioRingBuffer
    let wakeupSource: DispatchSourceUserDataOr

    // Double-buffered ASBD swap using an atomic sequence counter (seqlock) so
    // dynamic sample-rate/format changes can update without blocking the RT thread.
    private let formatGeneration = Atomic<UInt64>(0)
    private var formatSlotA: AudioStreamBasicDescription
    private var formatSlotB: AudioStreamBasicDescription
    private let activeSlotIsB = Atomic<Bool>(false)

    init(
        ringBuffer: LockFreeAudioRingBuffer,
        wakeupSource: DispatchSourceUserDataOr,
        initialFormat: AudioStreamBasicDescription
    ) {
        self.ringBuffer = ringBuffer
        self.wakeupSource = wakeupSource
        self.formatSlotA = initialFormat
        self.formatSlotB = initialFormat
    }

    /// Called on the control queue when Core Audio reports a stream format change.
    func updateFormat(_ newFormat: AudioStreamBasicDescription) {
        let currentlyB = activeSlotIsB.load(ordering: .relaxed)
        if currentlyB {
            formatSlotA = newFormat
            activeSlotIsB.store(false, ordering: .releasing)
        } else {
            formatSlotB = newFormat
            activeSlotIsB.store(true, ordering: .releasing)
        }
        _ = formatGeneration.wrappingAdd(1, ordering: .releasing)
    }

    /// Wait-free read on the real-time Core Audio IOProc thread.
    @inline(__always)
    func currentFormatRT() -> AudioStreamBasicDescription {
        if activeSlotIsB.load(ordering: .acquiring) {
            return formatSlotB
        } else {
            return formatSlotA
        }
    }
}

/// Pure C-convention Core Audio IOProc callback.
/// Performs ZERO allocations, ZERO locks, ZERO logging, ZERO Swift/ObjC messaging.
private nonisolated func processTapAudioIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inClientData else { return noErr }
    let context = Unmanaged<ProcessTapRTContext>.fromOpaque(inClientData).takeUnretainedValue()
    let format = context.currentFormatRT()

    let callbackMach = mach_absolute_time()
    let inputHostTime: UInt64
    if (inInputTime.pointee.mFlags.rawValue & AudioTimeStampFlags.hostTimeValid.rawValue) != 0 {
        inputHostTime = inInputTime.pointee.mHostTime
    } else if (inNow.pointee.mFlags.rawValue & AudioTimeStampFlags.hostTimeValid.rawValue) != 0 {
        inputHostTime = inNow.pointee.mHostTime
    } else {
        inputHostTime = callbackMach
    }

    let written = context.ringBuffer.write(
        bufferList: inInputData,
        format: format,
        hostTimeMach: callbackMach,
        inputSampleHostTimeMach: inputHostTime
    )

    if written > 0 {
        // Wait-free atomic OR wakeup to the dedicated drain queue.
        context.wakeupSource.or(data: 1)
    }

    return noErr
}

/// Low-level Core Audio Process Tap engine.
/// All lifecycle operations execute on `controlQueue`; audio draining runs on
/// `drainQueue` (`.userInitiated` QoS) so control work never delays audio delivery.
public nonisolated final class CoreAudioProcessTapEngine: @unchecked Sendable {
    public typealias PCMDeliveryHandler = @Sendable (
        _ samples: UnsafePointer<Float>,
        _ count: Int,
        _ sampleRate: Float,
        _ callbackHostTimeMach: UInt64,
        _ inputSampleHostTimeMach: UInt64,
        _ peak: Float,
        _ overrunDrops: UInt64,
        _ staleSkippedFrames: UInt64
    ) -> Void

    public enum EngineEvent: Sendable {
        case started(ProcessTapRuntimeInfo)
        case stopped
        case routeOrFormatChanged(String)
        case processListChanged
        case failed(ProcessTapEngineError)
    }

    private let controlQueue = DispatchQueue(
        label: "com.kmgccc.player.ExternalAudioTap.control",
        qos: .userInitiated
    )
    private let drainQueue = DispatchQueue(
        label: "com.kmgccc.player.ExternalAudioTap.drain",
        qos: .userInitiated
    )

    private let ringBuffer = LockFreeAudioRingBuffer(minimumCapacity: 16_384)
    private let drainScratchCapacity = 4096
    private let drainScratch: UnsafeMutablePointer<Float>

    private var wakeupSource: DispatchSourceUserDataOr?
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var rtContextRef: Unmanaged<ProcessTapRTContext>?
    private var isDeviceRunning = false
    private var usesTapOnlyAggregate = true
    private var activeTarget: ExternalAudioTarget?
    private var currentSampleRate: Float = 48_000
    private var currentFormat = AudioStreamBasicDescription()

    // Core Audio property listener blocks retained for clean removal.
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var processListListener: AudioObjectPropertyListenerBlock?
    private var tapFormatListener: AudioObjectPropertyListenerBlock?
    private var deviceRateListener: AudioObjectPropertyListenerBlock?
    private var listenedTapID: AudioObjectID = kAudioObjectUnknown
    private var listenedAggregateID: AudioObjectID = kAudioObjectUnknown

    private let onPCM: PCMDeliveryHandler
    private let onEvent: @Sendable (EngineEvent) -> Void

    public init(
        onPCM: @escaping PCMDeliveryHandler,
        onEvent: @escaping @Sendable (EngineEvent) -> Void
    ) {
        self.onPCM = onPCM
        self.onEvent = onEvent
        let scratch = UnsafeMutablePointer<Float>.allocate(capacity: drainScratchCapacity)
        scratch.initialize(repeating: 0, count: drainScratchCapacity)
        self.drainScratch = scratch
    }

    deinit {
        stopSync()
        drainScratch.deinitialize(count: drainScratchCapacity)
        drainScratch.deallocate()
    }

    public static var isSupportedOS: Bool {
        if #available(macOS 14.2, *) {
            return true
        }
        return false
    }

    public func start(target: ExternalAudioTarget) {
        controlQueue.async { [weak self] in
            self?.startLocked(target: target)
        }
    }

    public func stop() {
        controlQueue.async { [weak self] in
            self?.stopLocked(emitEvent: true)
        }
    }

    public func stopSync() {
        controlQueue.sync {
            stopLocked(emitEvent: false)
        }
    }

    public func telemetrySnapshot() -> TapRingTelemetrySnapshot {
        ringBuffer.telemetrySnapshot()
    }

    /// Queries whether any HAL process object matching `target` is actively outputting audio.
    public func isTargetProcessRunningOutput(_ target: ExternalAudioTarget) -> Bool {
        let ids = Self.resolveProcessObjectIDs(for: target)
        return ids.contains { Self.readUInt32Property($0, selector: kAudioProcessPropertyIsRunningOutput) == 1 }
    }

    // MARK: - Control Queue Implementation

    private func startLocked(target: ExternalAudioTarget) {
        guard #available(macOS 14.2, *) else {
            onEvent(.failed(.unsupportedOS))
            return
        }

        // Tear down any previous session cleanly before starting a new tap.
        stopLocked(emitEvent: false)
        activeTarget = target

        let processIDs = Self.resolveProcessObjectIDs(for: target)
        let bundleID = target.effectiveBundleID
        let canUseBundleIDRestore: Bool
        if #available(macOS 26.0, *), bundleID != nil {
            canUseBundleIDRestore = true
        } else {
            canUseBundleIDRestore = false
        }

        if processIDs.isEmpty && !canUseBundleIDRestore {
            installSystemListenersLocked()
            onEvent(.failed(.targetNotAvailable(target.descriptionLabel)))
            return
        }

        // 1. Build CATapDescription targeting ONLY the external player (unmuted, private, non-exclusive).
        let tapDescription: CATapDescription
        if !processIDs.isEmpty {
            tapDescription = CATapDescription(monoMixdownOfProcesses: processIDs)
        } else {
            tapDescription = CATapDescription()
            tapDescription.isMono = true
            tapDescription.isMixdown = true
        }
        tapDescription.name = "Muci External Audio Tap"
        tapDescription.isPrivate = true
        tapDescription.isExclusive = false
        tapDescription.muteBehavior = .unmuted

        if #available(macOS 26.0, *), let bundleID {
            tapDescription.bundleIDs = [bundleID]
            tapDescription.isProcessRestoreEnabled = true
        }

        var createdTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &createdTapID)
        guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
            Log.warning("[ExternalAudioTap] AudioHardwareCreateProcessTap failed status=\(tapStatus) target=\(target.descriptionLabel)", category: .audio)
            onEvent(.failed(.tapCreationFailed(tapStatus)))
            return
        }
        self.tapID = createdTapID

        // 2. Read the Tap's persistent UID and initial stream format.
        guard let tapUID = Self.readCFStringProperty(createdTapID, selector: kAudioTapPropertyUID) else {
            stopLocked(emitEvent: false)
            onEvent(.failed(.tapUIDReadFailed(kAudioHardwareUnspecifiedError)))
            return
        }
        let tapFormat = Self.readASBDProperty(createdTapID, selector: kAudioTapPropertyFormat)

        // 3. Create private Aggregate Device (prefer tap-only to keep Bluetooth A2DP untouched).
        var createdAggregateID: AudioObjectID = kAudioObjectUnknown
        var tapOnlySucceeded = false

        let tapEntry: [String: Any] = [
            kAudioSubTapUIDKey: tapUID,
            kAudioSubTapDriftCompensationKey: true,
        ]
        let tapOnlyDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Muci External Tap",
            kAudioAggregateDeviceUIDKey: "com.kmgccc.player.tap-agg.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [tapEntry],
        ]

        var aggStatus = AudioHardwareCreateAggregateDevice(
            tapOnlyDescription as CFDictionary,
            &createdAggregateID
        )
        if aggStatus == noErr, createdAggregateID != kAudioObjectUnknown {
            tapOnlySucceeded = true
        } else {
            // Fallback: anchor to current default output device UID, restricting IOProc to input only.
            Log.info("[ExternalAudioTap] tap-only aggregate returned status=\(aggStatus); falling back to output-anchored private aggregate", category: .audio)
            let outputUID = Self.defaultOutputDeviceSummary().uid
            if let outputUID, !outputUID.isEmpty {
                let anchoredDescription: [String: Any] = [
                    kAudioAggregateDeviceNameKey: "Muci External Tap",
                    kAudioAggregateDeviceUIDKey: "com.kmgccc.player.tap-agg.\(UUID().uuidString)",
                    kAudioAggregateDeviceIsPrivateKey: true,
                    kAudioAggregateDeviceIsStackedKey: false,
                    kAudioAggregateDeviceTapAutoStartKey: true,
                    kAudioAggregateDeviceMainSubDeviceKey: outputUID,
                    kAudioAggregateDeviceSubDeviceListKey: [
                        [
                            kAudioSubDeviceUIDKey: outputUID,
                            kAudioSubDeviceDriftCompensationKey: false,
                        ]
                    ],
                    kAudioAggregateDeviceTapListKey: [tapEntry],
                ]
                aggStatus = AudioHardwareCreateAggregateDevice(
                    anchoredDescription as CFDictionary,
                    &createdAggregateID
                )
            }
        }

        guard aggStatus == noErr, createdAggregateID != kAudioObjectUnknown else {
            Log.warning("[ExternalAudioTap] AudioHardwareCreateAggregateDevice failed status=\(aggStatus)", category: .audio)
            stopLocked(emitEvent: false)
            onEvent(.failed(.aggregateCreationFailed(aggStatus)))
            return
        }
        self.aggregateDeviceID = createdAggregateID
        self.usesTapOnlyAggregate = tapOnlySucceeded

        // 4. Request low-latency buffer frame size (clamped to supported hardware range).
        let appliedBufferFrames = Self.requestLowLatencyBufferFrameSize(
            on: createdAggregateID,
            desiredFrames: 256
        )

        // 5. Determine actual input stream format (never assume fixed sample rate / channel layout).
        let inputStreamFormat = Self.readASBDProperty(
            createdAggregateID,
            selector: kAudioDevicePropertyStreamFormat,
            scope: kAudioObjectPropertyScopeInput
        )
        let resolvedFormat = Self.pickValidFormat(primary: inputStreamFormat, fallback: tapFormat)
        self.currentFormat = resolvedFormat
        let resolvedSampleRate = resolvedFormat.mSampleRate > 0
            ? resolvedFormat.mSampleRate
            : (Self.readFloat64Property(createdAggregateID, selector: kAudioDevicePropertyNominalSampleRate) ?? 48_000)
        self.currentSampleRate = Float(resolvedSampleRate)

        // 6. Prepare ring buffer and wait-free drain wakeup source.
        ringBuffer.reset()
        let wakeup = DispatchSource.makeUserDataOrSource(queue: drainQueue)
        wakeup.setEventHandler { [weak self] in
            self?.drainAvailablePCM()
        }
        wakeup.resume()
        self.wakeupSource = wakeup

        let rtContext = ProcessTapRTContext(
            ringBuffer: ringBuffer,
            wakeupSource: wakeup,
            initialFormat: resolvedFormat
        )
        let retainedContext = Unmanaged.passRetained(rtContext)
        self.rtContextRef = retainedContext

        // 7. Register pure C IOProc and restrict stream usage to input streams only if output-anchored.
        var createdIOProcID: AudioDeviceIOProcID?
        let ioProcStatus = AudioDeviceCreateIOProcID(
            createdAggregateID,
            processTapAudioIOProc,
            retainedContext.toOpaque(),
            &createdIOProcID
        )
        guard ioProcStatus == noErr, let createdIOProcID else {
            Log.warning("[ExternalAudioTap] AudioDeviceCreateIOProcID failed status=\(ioProcStatus)", category: .audio)
            stopLocked(emitEvent: false)
            onEvent(.failed(.ioProcCreationFailed(ioProcStatus)))
            return
        }
        self.ioProcID = createdIOProcID

        if !tapOnlySucceeded {
            Self.disableOutputStreamsForIOProc(deviceID: createdAggregateID, ioProcID: createdIOProcID)
        }

        // 8. Install dynamic listeners before starting IO.
        installSystemListenersLocked()
        installTapAndDeviceListenersLocked(tapID: createdTapID, aggregateID: createdAggregateID)

        // 9. Start capturing!
        let startStatus = AudioDeviceStart(createdAggregateID, createdIOProcID)
        guard startStatus == noErr else {
            Log.warning("[ExternalAudioTap] AudioDeviceStart failed status=\(startStatus)", category: .audio)
            stopLocked(emitEvent: false)
            onEvent(.failed(.deviceStartFailed(startStatus)))
            return
        }
        self.isDeviceRunning = true

        let runningOutput = processIDs.contains {
            Self.readUInt32Property($0, selector: kAudioProcessPropertyIsRunningOutput) == 1
        }
        let info = ProcessTapRuntimeInfo(
            targetLabel: target.descriptionLabel,
            matchedProcessObjectCount: processIDs.count,
            usesBundleIDRestore: canUseBundleIDRestore,
            usesTapOnlyAggregate: tapOnlySucceeded,
            sampleRate: resolvedSampleRate,
            channelCount: resolvedFormat.mChannelsPerFrame,
            bitsPerChannel: resolvedFormat.mBitsPerChannel,
            isFloat: (resolvedFormat.mFormatFlags & kAudioFormatFlagIsFloat) != 0,
            isNonInterleaved: (resolvedFormat.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0,
            bufferFrameSize: appliedBufferFrames,
            targetProcessRunningOutput: runningOutput
        )
        Log.info(
            "[ExternalAudioTap] started target=\(info.targetLabel) procs=\(info.matchedProcessObjectCount) bundleRestore=\(info.usesBundleIDRestore) tapOnly=\(info.usesTapOnlyAggregate) fs=\(Int(info.sampleRate))Hz ch=\(info.channelCount) bits=\(info.bitsPerChannel) float=\(info.isFloat) nonInterleaved=\(info.isNonInterleaved) buf=\(info.bufferFrameSize) runningOut=\(info.targetProcessRunningOutput)",
            category: .audio
        )
        onEvent(.started(info))
    }

    private func stopLocked(emitEvent: Bool) {
        removeTapAndDeviceListenersLocked()
        removeSystemListenersLocked()

        if isDeviceRunning, aggregateDeviceID != kAudioObjectUnknown, let ioProcID {
            _ = AudioDeviceStop(aggregateDeviceID, ioProcID)
        }
        isDeviceRunning = false

        if aggregateDeviceID != kAudioObjectUnknown, let ioProcID {
            _ = AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
        }
        ioProcID = nil

        // Safe to cancel wakeup and release unmanaged RT context ONLY after AudioDeviceDestroyIOProcID.
        wakeupSource?.cancel()
        wakeupSource = nil
        rtContextRef?.release()
        rtContextRef = nil

        if aggregateDeviceID != kAudioObjectUnknown {
            _ = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }

        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) {
                _ = AudioHardwareDestroyProcessTap(tapID)
            }
            tapID = kAudioObjectUnknown
        }

        activeTarget = nil

        if emitEvent {
            Log.info("[ExternalAudioTap] stopped", category: .audio)
            onEvent(.stopped)
        }
    }

    // MARK: - Drain Queue

    private func drainAvailablePCM() {
        let result = ringBuffer.drainLatest(into: drainScratch, maxFrames: drainScratchCapacity)
        guard result.framesRead > 0 else { return }
        let sampleRate = currentSampleRate
        let snapshot = ringBuffer.telemetrySnapshot()
        onPCM(
            drainScratch,
            result.framesRead,
            sampleRate,
            result.callbackHostTimeMach,
            result.inputSampleHostTimeMach,
            result.peak,
            snapshot.overrunDrops,
            result.skippedFrames
        )
    }

    // MARK: - Dynamic HAL Property Listeners

    private func installSystemListenersLocked() {
        let systemObject = AudioObjectID(kAudioObjectSystemObject)

        if defaultOutputListener == nil {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.handleDefaultOutputChanged()
            }
            var addr = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
            if AudioObjectAddPropertyListenerBlock(systemObject, &addr, controlQueue, block) == noErr {
                defaultOutputListener = block
            }
        }

        if processListListener == nil {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.onEvent(.processListChanged)
            }
            var addr = Self.address(kAudioHardwarePropertyProcessObjectList)
            if AudioObjectAddPropertyListenerBlock(systemObject, &addr, controlQueue, block) == noErr {
                processListListener = block
            }
        }
    }

    private func removeSystemListenersLocked() {
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        if let block = defaultOutputListener {
            var addr = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
            _ = AudioObjectRemovePropertyListenerBlock(systemObject, &addr, controlQueue, block)
            defaultOutputListener = nil
        }
        if let block = processListListener {
            var addr = Self.address(kAudioHardwarePropertyProcessObjectList)
            _ = AudioObjectRemovePropertyListenerBlock(systemObject, &addr, controlQueue, block)
            processListListener = nil
        }
    }

    private func installTapAndDeviceListenersLocked(tapID: AudioObjectID, aggregateID: AudioObjectID) {
        let tapBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleFormatChanged(reason: "tap_format_changed")
        }
        var tapAddr = Self.address(kAudioTapPropertyFormat)
        if AudioObjectAddPropertyListenerBlock(tapID, &tapAddr, controlQueue, tapBlock) == noErr {
            tapFormatListener = tapBlock
            listenedTapID = tapID
        }

        let rateBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleFormatChanged(reason: "device_sample_rate_changed")
        }
        var rateAddr = Self.address(kAudioDevicePropertyNominalSampleRate)
        if AudioObjectAddPropertyListenerBlock(aggregateID, &rateAddr, controlQueue, rateBlock) == noErr {
            deviceRateListener = rateBlock
            listenedAggregateID = aggregateID
        }
    }

    private func removeTapAndDeviceListenersLocked() {
        if let block = tapFormatListener, listenedTapID != kAudioObjectUnknown {
            var addr = Self.address(kAudioTapPropertyFormat)
            _ = AudioObjectRemovePropertyListenerBlock(listenedTapID, &addr, controlQueue, block)
            tapFormatListener = nil
            listenedTapID = kAudioObjectUnknown
        }
        if let block = deviceRateListener, listenedAggregateID != kAudioObjectUnknown {
            var addr = Self.address(kAudioDevicePropertyNominalSampleRate)
            _ = AudioObjectRemovePropertyListenerBlock(listenedAggregateID, &addr, controlQueue, block)
            deviceRateListener = nil
            listenedAggregateID = kAudioObjectUnknown
        }
    }

    private func handleDefaultOutputChanged() {
        guard isDeviceRunning else { return }
        Log.info("[ExternalAudioTap] default output device changed; notifying coordinator", category: .audio)
        onEvent(.routeOrFormatChanged("default_output_changed"))
    }

    private func handleFormatChanged(reason: String) {
        guard isDeviceRunning, aggregateDeviceID != kAudioObjectUnknown else { return }
        let inputStreamFormat = Self.readASBDProperty(
            aggregateDeviceID,
            selector: kAudioDevicePropertyStreamFormat,
            scope: kAudioObjectPropertyScopeInput
        )
        let tapFormat = tapID != kAudioObjectUnknown
            ? Self.readASBDProperty(tapID, selector: kAudioTapPropertyFormat)
            : nil
        let updated = Self.pickValidFormat(primary: inputStreamFormat, fallback: tapFormat)
        let previous = currentFormat

        if updated.mSampleRate > 0 {
            currentFormat = updated
            currentSampleRate = Float(updated.mSampleRate)
            rtContextRef?.takeUnretainedValue().updateFormat(updated)
        }

        let formatSignificantlyChanged =
            abs(updated.mSampleRate - previous.mSampleRate) > 1.0
            || updated.mChannelsPerFrame != previous.mChannelsPerFrame
            || updated.mBitsPerChannel != previous.mBitsPerChannel
            || updated.mFormatFlags != previous.mFormatFlags

        if formatSignificantlyChanged {
            Log.info(
                "[ExternalAudioTap] format changed (\(reason)): \(Int(previous.mSampleRate))Hz/\(previous.mChannelsPerFrame)ch -> \(Int(updated.mSampleRate))Hz/\(updated.mChannelsPerFrame)ch",
                category: .audio
            )
            onEvent(.routeOrFormatChanged(reason))
        }
    }

    // MARK: - Core Audio Process & Property Helpers

    static func defaultOutputDeviceSummary() -> (uid: String?, name: String, latencyMs: Double) {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            return (nil, "unknown", 0)
        }
        let uid = readCFStringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID)
        let name = readCFStringProperty(deviceID, selector: kAudioObjectPropertyName) ?? "device#\(deviceID)"
        let sampleRate = readFloat64Property(deviceID, selector: kAudioDevicePropertyNominalSampleRate) ?? 0
        let devLatency = readUInt32Property(
            deviceID,
            selector: kAudioDevicePropertyLatency,
            scope: kAudioObjectPropertyScopeOutput
        ) ?? 0
        let safetyOffset = readUInt32Property(
            deviceID,
            selector: kAudioDevicePropertySafetyOffset,
            scope: kAudioObjectPropertyScopeOutput
        ) ?? 0
        let latencyMs = sampleRate > 0
            ? Double(devLatency + safetyOffset) / sampleRate * 1000.0
            : 0
        return (uid, name, latencyMs)
    }

    static func resolveProcessObjectIDs(for target: ExternalAudioTarget) -> [AudioObjectID] {
        var matched: [AudioObjectID] = []
        var seen = Set<AudioObjectID>()

        // 1. Direct PID translation if known.
        if let pid = target.pid, pid > 0 {
            if let objID = translatePIDToProcessObject(pid), objID != kAudioObjectUnknown {
                if seen.insert(objID).inserted {
                    matched.append(objID)
                }
            }
        }

        // 2. Scan all Core Audio HAL process objects to match bundle ID (catches helper processes too).
        let targetBundleLower = target.effectiveBundleID?.lowercased()
        let allProcessObjects = readProcessObjectList()
        for objID in allProcessObjects {
            if let pid = target.pid, pid > 0,
               let objPID = readPIDProperty(objID),
               objPID == pid,
               seen.insert(objID).inserted
            {
                matched.append(objID)
                continue
            }

            if let targetBundleLower,
               let objBundle = readCFStringProperty(objID, selector: kAudioProcessPropertyBundleID)?.lowercased(),
               !objBundle.isEmpty
            {
                if objBundle == targetBundleLower || matchesAppleMusicProcessBundle(target: targetBundleLower, candidate: objBundle) {
                    if seen.insert(objID).inserted {
                        matched.append(objID)
                    }
                }
            }
        }

        return matched
    }

    /// Apple Music on macOS renders from `com.apple.Music` (and occasionally companion media agents).
    private static func matchesAppleMusicProcessBundle(target: String, candidate: String) -> Bool {
        guard target == "com.apple.music" else { return false }
        return candidate == "com.apple.music" || candidate == "com.apple.itunes"
    }

    private static func translatePIDToProcessObject(_ pid: pid_t) -> AudioObjectID? {
        var mutablePID = pid
        var processObjectID: AudioObjectID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            UInt32(MemoryLayout<pid_t>.size),
            &mutablePID,
            &size,
            &processObjectID
        )
        guard status == noErr, processObjectID != kAudioObjectUnknown else { return nil }
        return processObjectID
    }

    private static func readProcessObjectList() -> [AudioObjectID] {
        var addr = address(kAudioHardwarePropertyProcessObjectList)
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &addr, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioObjectID>.size) else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        let status = ids.withUnsafeMutableBufferPointer { buf -> OSStatus in
            guard let base = buf.baseAddress else { return kAudioHardwareBadObjectError }
            var dataSize = size
            return AudioObjectGetPropertyData(systemObject, &addr, 0, nil, &dataSize, base)
        }
        return status == noErr ? ids : []
    }

    private static func requestLowLatencyBufferFrameSize(
        on deviceID: AudioObjectID,
        desiredFrames: UInt32
    ) -> UInt32 {
        let current = readUInt32Property(deviceID, selector: kAudioDevicePropertyBufferFrameSize) ?? 512

        var range = AudioValueRange(mMinimum: 64, mMaximum: 4096)
        var rangeSize = UInt32(MemoryLayout<AudioValueRange>.size)
        var rangeAddr = address(kAudioDevicePropertyBufferFrameSizeRange)
        let hasRange = AudioObjectGetPropertyData(deviceID, &rangeAddr, 0, nil, &rangeSize, &range) == noErr

        let clampedTarget: UInt32
        if hasRange {
            let minF = max(UInt32(128), UInt32(range.mMinimum.rounded(.up)))
            let maxF = max(minF, UInt32(range.mMaximum.rounded(.down)))
            clampedTarget = min(maxF, max(minF, desiredFrames))
        } else {
            clampedTarget = desiredFrames
        }

        if current > clampedTarget {
            var mutableTarget = clampedTarget
            var addr = address(kAudioDevicePropertyBufferFrameSize)
            let status = AudioObjectSetPropertyData(
                deviceID,
                &addr,
                0,
                nil,
                UInt32(MemoryLayout<UInt32>.size),
                &mutableTarget
            )
            if status == noErr {
                return readUInt32Property(deviceID, selector: kAudioDevicePropertyBufferFrameSize) ?? clampedTarget
            }
        }
        return current
    }

    /// For output-anchored fallback aggregate devices, disable all output streams
    /// on our IOProc so we never open or interfere with output playback / Bluetooth A2DP.
    private static func disableOutputStreamsForIOProc(
        deviceID: AudioObjectID,
        ioProcID: AudioDeviceIOProcID
    ) {
        var streamAddr = address(
            kAudioDevicePropertyStreams,
            scope: kAudioObjectPropertyScopeOutput
        )
        var streamSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &streamAddr, 0, nil, &streamSize) == noErr else {
            return
        }
        let outputStreamCount = Int(streamSize) / MemoryLayout<AudioStreamID>.size
        guard outputStreamCount > 0 else { return }

        let byteCount = MemoryLayout<AudioHardwareIOProcStreamUsage>.size
            + max(0, outputStreamCount - 1) * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: byteCount,
            alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment
        )
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)

        let usage = raw.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        usage.pointee.mIOProc = unsafeBitCast(ioProcID, to: UnsafeMutableRawPointer.self)
        usage.pointee.mNumberStreams = UInt32(outputStreamCount)
        // All mStreamIsOn entries remain 0 (disabled).

        var usageAddr = address(
            kAudioDevicePropertyIOProcStreamUsage,
            scope: kAudioObjectPropertyScopeOutput
        )
        _ = AudioObjectSetPropertyData(deviceID, &usageAddr, 0, nil, UInt32(byteCount), raw)
    }

    private static func pickValidFormat(
        primary: AudioStreamBasicDescription?,
        fallback: AudioStreamBasicDescription?
    ) -> AudioStreamBasicDescription {
        if let primary, primary.mSampleRate > 0, primary.mBitsPerChannel > 0, primary.mChannelsPerFrame > 0 {
            return primary
        }
        if let fallback, fallback.mSampleRate > 0, fallback.mBitsPerChannel > 0, fallback.mChannelsPerFrame > 0 {
            return fallback
        }
        return AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    private static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: element
        )
    }

    private static func readCFStringProperty(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) -> String? {
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<CFString?>.size)
        var addr = address(selector)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &value)
        guard status == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func readPIDProperty(_ objectID: AudioObjectID) -> pid_t? {
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        var addr = address(kAudioProcessPropertyPID)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &pid)
        return status == noErr ? pid : nil
    }

    private static func readUInt32Property(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = address(selector, scope: scope)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private static func readFloat64Property(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) -> Float64? {
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        var addr = address(selector)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private static func readASBDProperty(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioStreamBasicDescription? {
        var value = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = address(selector, scope: scope)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }
}
