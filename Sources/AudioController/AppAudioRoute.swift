import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import Synchronization
import os

enum AppAudioRouteError: LocalizedError {
    case missingUsageDescription
    case sourceChanged
    case sourceRouteUnavailable
    case sourceUsesOtherOutputs
    case tapSelectionMismatch
    case outputChanged
    case unsupportedOutput
    case unsupportedOutputLayout
    case unsupportedFormat
    case captureStart(OSStatus)
    case noAudio
    case idleRoute
    case interrupted
    case cleanupFailed(String)
    case operation(String, OSStatus)

    var errorDescription: String? {
        switch self {
        case .missingUsageDescription: "This build lacks the system audio usage description."
        case .sourceChanged: "The selected audio stream changed or stopped. Keep audio playing and enable its current row."
        case .sourceRouteUnavailable: "Core Audio could not verify the app’s output. Keep audio playing and try Enable again."
        case .sourceUsesOtherOutputs: "The app is using a different output or multiple outputs. Use the current system output to enable app volume."
        case .tapSelectionMismatch: "Core Audio did not confirm an isolated tap for the selected app."
        case .outputChanged: "The output device changed. Enable app volume again on the current output."
        case .unsupportedOutput: "Select a physical output device to use app volume."
        case .unsupportedOutputLayout: "App volume requires an output device with one stereo stream."
        case .unsupportedFormat: "This app and output do not share a supported stereo PCM format."
        case .captureStart(let status) where status == kAudioDevicePermissionsError:
            "macOS returned a permissions error when starting system audio capture. Check Audio Controller under System Audio Recording Only."
        case .captureStart(let status): "Core Audio could not start the app audio route (\(status))."
        case .noAudio: "No audio reached the tap during setup. Keep the selected app playing and try again."
        case .idleRoute: "App audio had no signal for 10 seconds. Audio Controller released the tap."
        case .interrupted: "The app audio route stopped responding."
        case .cleanupFailed(let detail): "Core Audio reported a cleanup error (\(detail)). If playback is interrupted, quit Audio Controller."
        case .operation(let step, let status): "Core Audio could not \(step) (\(status))."
        }
    }

    var offersPrivacySettings: Bool {
        switch self {
        case .captureStart(let status): status == kAudioDevicePermissionsError
        default: false
        }
    }
}

/// Routes one selected group of live HAL process objects through a private input-only tap and
/// an output-only Audio Unit on the existing physical output.
final class AppAudioRoute: Sendable {
    private let gain: Atomic<UInt32>

    init(level: Double) {
        gain = Atomic(Self.safeGain(level).bitPattern)
    }

    func setLevel(_ level: Double) {
        gain.store(Self.safeGain(level).bitPattern, ordering: .relaxed)
    }

    func run(processPIDs: [AudioObjectID: pid_t], activated: @Sendable () -> Void) async throws {
        let cleanup = AppAudioRouteCleanup()
        do {
            try await run(processPIDs: processPIDs, cleanup: cleanup, activated: activated)
        } catch {
            if !cleanup.failures.isEmpty { throw AppAudioRouteError.cleanupFailed(cleanup.summary) }
            throw error
        }
        if !cleanup.failures.isEmpty { throw AppAudioRouteError.cleanupFailed(cleanup.summary) }
    }

    private func run(
        processPIDs: [AudioObjectID: pid_t], cleanup: AppAudioRouteCleanup, activated: @Sendable () -> Void
    ) async throws {
        try Task.checkCancellation()
        let system = AudioHardwareSystem.shared
        guard let output = try system.defaultOutputDevice else { throw AppAudioRouteError.outputChanged }
        let transportType = try output.transportType
        guard transportType != kAudioDeviceTransportTypeVirtual,
              transportType != kAudioDeviceTransportTypeAggregate else {
            throw AppAudioRouteError.unsupportedOutput
        }
        let outputUID = try output.uid
        let streamID = try Self.onlyOutputStream(on: output.id)
        let processes = try processPIDs.map { id, pid in
            guard id != kAudioObjectUnknown, pid > 0, pid != getpid() else {
                throw AppAudioRouteError.sourceChanged
            }
            return (object: AudioHardwareProcess(id: id), pid: pid)
        }
        let processIDs = processPIDs.keys.sorted()
        try await waitForInitialEndpoint(output, processes: processes)
        let bundleIDs = Set(try processes.compactMap { try $0.object.bundleID }.filter { !$0.isEmpty })
        // Capture only stream 0 of this exact output. A process that moves to another device
        // cannot feed the old playback path while the endpoint change is being detected.
        let description = CATapDescription(processes: processIDs, deviceUID: outputUID, stream: 0)
        description.name = "Audio Controller app audio"
        description.isPrivate = true
        description.isExclusive = false
        description.muteBehavior = .unmuted
        description.isProcessRestoreEnabled = false
        description.bundleIDs = []
        var tapID: AudioObjectID = kAudioObjectUnknown
        try verifyEndpoint(output, processes: processes)
        try Self.check(AudioHardwareCreateProcessTap(description, &tapID), "create the app audio tap")
        defer { cleanup.check(AudioHardwareDestroyProcessTap(tapID), "destroy the app audio tap") }

        let tap = AudioHardwareTap(id: tapID)
        try Self.verifyTap(tap, processIDs: processIDs, bundleIDs: bundleIDs, outputUID: outputUID,
                           muteBehavior: .unmuted)
        let tapUID = try tap.uid
        let format = try tap.format
        guard Self.isStereoFloatPCM(format), try output.nominalSampleRate == format.mSampleRate else {
            throw AppAudioRouteError.unsupportedFormat
        }

        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Audio Controller App Audio",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID]],
        ]
        var captureID: AudioObjectID = kAudioObjectUnknown
        try Self.check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &captureID),
                       "create the isolated tap device")
        defer { cleanup.check(AudioHardwareDestroyAggregateDevice(captureID), "destroy the isolated tap device") }

        let capture = AudioHardwareAggregateDevice(id: captureID)
        try Self.verifyCaptureTap(capture, uid: tapUID)
        let streams = try capture.streams
        guard try capture.subdevices.isEmpty,
              try capture.activeSubdevices.isEmpty,
              try capture.activeSubtaps.count == 1,
              try capture.inputStreamConfiguration.map(\.mNumberChannels) == [2],
              try capture.outputStreamConfiguration.isEmpty,
              streams.count == 1,
              Self.isStereoFloatPCM(try streams[0].virtualFormat),
              try streams[0].virtualFormat.mSampleRate == format.mSampleRate else {
            throw AppAudioRouteError.unsupportedFormat
        }
        let largestBlock = try max(capture.bufferFrameSize, output.bufferFrameSize)
        let targetFrames = max(Int(format.mSampleRate * 0.04), largestBlock * 2)
        guard targetFrames > 0, targetFrames <= AppAudioPCMBuffer.capacity / 4 else {
            throw AppAudioRouteError.unsupportedFormat
        }
        let buffer = AppAudioPCMBuffer(targetFrames: targetFrames, route: self)

        let outputUnit = try Self.openOutput(output.id, format: format, buffer: buffer, cleanup: cleanup)
        defer { Self.closeOutput(outputUnit, buffer: buffer, cleanup: cleanup) }
        try Self.verifyPlaybackFormats(outputUnit, sampleRate: format.mSampleRate)
        try Self.check(AudioUnitInitialize(outputUnit), "initialize output playback")
        defer { cleanup.check(AudioUnitUninitialize(outputUnit), "uninitialize output playback") }
        try Self.check(AudioOutputUnitStart(outputUnit), "start output playback")
        defer { cleanup.check(AudioOutputUnitStop(outputUnit), "stop output playback") }

        var inputProc: AudioDeviceIOProcID?
        try Self.check(AudioDeviceCreateIOProcIDWithBlock(&inputProc, captureID, nil) { _, input, _, _, _ in
            buffer.capture(input)
        }, "register app audio input")
        guard let inputProc else { throw AppAudioRouteError.interrupted }
        defer { cleanup.check(AudioDeviceDestroyIOProcID(captureID, inputProc), "remove the tap reader") }
        try Task.checkCancellation()
        try verifyEndpoint(output, processes: processes)
        guard try Self.onlyOutputStream(on: output.id) == streamID else { throw AppAudioRouteError.outputChanged }
        let captureStatus = AudioDeviceStart(captureID, inputProc)
        guard captureStatus == noErr else { throw AppAudioRouteError.captureStart(captureStatus) }
        defer {
            buffer.forwarding.store(false, ordering: .releasing)
            cleanup.check(AudioDeviceStop(captureID, inputProc), "stop the tap reader")
            if description.muteBehavior != .unmuted {
                do {
                    try Self.setMuteBehavior(.unmuted, on: tap, description: description)
                } catch {
                    cleanup.record("clear tap suppression (\(error.localizedDescription))")
                }
            }
        }

        // Verify both callbacks and the selected app's signal while native playback is still live.
        let clock = ContinuousClock()
        let setupDeadline = clock.now + .seconds(10)
        while !buffer.isReady {
            try await Task.sleep(for: .milliseconds(50))
            try verifyEndpoint(output, processes: processes)
            if buffer.failed.load(ordering: .acquiring) { throw AppAudioRouteError.interrupted }
            if clock.now >= setupDeadline { throw AppAudioRouteError.noAudio }
        }
        try Self.verifyPlaybackFormats(outputUnit, sampleRate: format.mSampleRate)
        try Self.verifyCaptureTap(capture, uid: tapUID)
        guard buffer.isReady else { throw AppAudioRouteError.interrupted }
        try Task.checkCancellation()
        try verifyEndpoint(output, processes: processes)
        guard try Self.onlyOutputStream(on: output.id) == streamID else { throw AppAudioRouteError.outputChanged }
        try Self.setMuteBehavior(.mutedWhenTapped, on: tap, description: description)
        try Self.verifyTap(tap, processIDs: processIDs, bundleIDs: bundleIDs, outputUID: outputUID,
                           muteBehavior: .mutedWhenTapped)
        try Task.checkCancellation()
        try verifyEndpoint(output, processes: processes)
        guard try Self.onlyOutputStream(on: output.id) == streamID else { throw AppAudioRouteError.outputChanged }
        buffer.forwarding.store(true, ordering: .releasing)
        activated()

        var lastHeartbeat = clock.now
        var lastCapture = buffer.writtenFrames.load(ordering: .acquiring)
        var lastRender = buffer.renderCycles.load(ordering: .acquiring)
        var signalWatchdog = AppAudioSignalWatchdog(
            signalCount: buffer.signalBuffers.load(ordering: .acquiring), now: clock.now
        )
        while true {
            try await Task.sleep(for: .milliseconds(100))
            try verifyEndpoint(output, processes: processes)
            guard try Self.onlyOutputStream(on: output.id) == streamID else { throw AppAudioRouteError.outputChanged }
            let currentTapFormat = try tap.format
            guard Self.isStereoFloatPCM(currentTapFormat),
                  currentTapFormat.mSampleRate == format.mSampleRate else {
                throw AppAudioRouteError.outputChanged
            }
            try Self.verifyPlaybackFormats(outputUnit, sampleRate: format.mSampleRate)
            if buffer.failed.load(ordering: .acquiring) { throw AppAudioRouteError.interrupted }
            let captured = buffer.writtenFrames.load(ordering: .acquiring)
            let rendered = buffer.renderCycles.load(ordering: .acquiring)
            if captured != lastCapture, rendered != lastRender {
                lastCapture = captured
                lastRender = rendered
                lastHeartbeat = clock.now
            } else if clock.now - lastHeartbeat > .seconds(1) {
                throw AppAudioRouteError.interrupted
            }
            if signalWatchdog.hasExpired(signalCount: buffer.signalBuffers.load(ordering: .acquiring), now: clock.now) {
                throw AppAudioRouteError.idleRoute
            }
        }
    }

    fileprivate var level: Float {
        Float(bitPattern: gain.load(ordering: .relaxed))
    }

    private static func verifyTap(
        _ tap: AudioHardwareTap, processIDs: [AudioObjectID], bundleIDs: Set<String>, outputUID: String,
        muteBehavior: CATapMuteBehavior
    ) throws {
        let configured = try tap.description
        // HAL annotates the readback with the selected processes' bundles even for an empty
        // request filter. An explicit bundle filter can select other processes with that ID.
        guard configured.isPrivate, !configured.isExclusive, !configured.isProcessRestoreEnabled,
              !configured.isMixdown, configured.deviceUID == outputUID, configured.stream == 0,
              configured.processes.sorted() == processIDs,
              Set(configured.bundleIDs).isSubset(of: bundleIDs),
              configured.muteBehavior == muteBehavior else {
            throw AppAudioRouteError.tapSelectionMismatch
        }
    }

    private static func setMuteBehavior(
        _ behavior: CATapMuteBehavior, on tap: AudioHardwareTap, description: CATapDescription
    ) throws {
        description.muteBehavior = behavior
        description.bundleIDs = []
        try tap.setDescription(description)
    }

    private static func verifyCaptureTap(_ capture: AudioHardwareAggregateDevice, uid: String) throws {
        let taps = try capture.composition[kAudioAggregateDeviceTapListKey] as? [[String: Any]]
        guard let taps, taps.count == 1, taps[0][kAudioSubTapUIDKey] as? String == uid else {
            throw AppAudioRouteError.unsupportedFormat
        }
    }

    private func waitForInitialEndpoint(
        _ output: AudioHardwareDevice, processes: [(object: AudioHardwareProcess, pid: pid_t)]
    ) async throws {
        for _ in 0..<3 {
            do {
                try verifyEndpoint(output, processes: processes)
                return
            } catch AppAudioRouteError.sourceRouteUnavailable {
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try verifyEndpoint(output, processes: processes)
    }

    private func verifyEndpoint(
        _ output: AudioHardwareDevice, processes: [(object: AudioHardwareProcess, pid: pid_t)]
    ) throws {
        guard try AudioHardwareSystem.shared.defaultOutputDevice?.id == output.id else {
            throw AppAudioRouteError.outputChanged
        }
        guard !processes.isEmpty else { throw AppAudioRouteError.sourceChanged }
        for (process, pid) in processes {
            guard (try? process.pid) == pid, (try? process.isRunningOutput) == true else {
                throw AppAudioRouteError.sourceChanged
            }
            try Self.verifyProcessOutput(process.id, outputID: output.id)
        }
    }

    private static func verifyProcessOutput(_ processID: AudioObjectID, outputID: AudioDeviceID) throws {
        // The global scope (also used by the Swift convenience API on this SDK) can return no
        // devices for an active output process. Ask HAL for the output-scoped list explicitly.
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyDevices,
            mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        let expectedSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(processID, &address, 0, nil, &size) == noErr,
              size > 0, size % expectedSize == 0 else {
            throw AppAudioRouteError.sourceRouteUnavailable
        }
        guard size == expectedSize else { throw AppAudioRouteError.sourceUsesOtherOutputs }
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        let status = AudioObjectGetPropertyData(processID, &address, 0, nil, &size, &deviceID)
        guard status == noErr, size == expectedSize, deviceID != kAudioObjectUnknown else {
            throw AppAudioRouteError.sourceRouteUnavailable
        }
        guard deviceID == outputID else { throw AppAudioRouteError.sourceUsesOtherOutputs }
    }

    private static func onlyOutputStream(on deviceID: AudioDeviceID) throws -> AudioStreamID {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        let expectedSize = UInt32(MemoryLayout<AudioStreamID>.size)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size), "read the device’s output streams")
        guard size == expectedSize else { throw AppAudioRouteError.unsupportedOutputLayout }
        var streamID = AudioStreamID(kAudioObjectUnknown)
        try check(AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &streamID), "read the device’s output stream")
        guard size == expectedSize, streamID != kAudioObjectUnknown else {
            throw AppAudioRouteError.unsupportedOutputLayout
        }
        return streamID
    }

    private static func openOutput(
        _ deviceID: AudioDeviceID, format: AudioStreamBasicDescription, buffer: AppAudioPCMBuffer,
        cleanup: AppAudioRouteCleanup
    ) throws -> AudioUnit {
        var type = AudioComponentDescription(componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &type) else { throw AppAudioRouteError.interrupted }
        var created: AudioUnit?
        try check(AudioComponentInstanceNew(component, &created), "open output playback")
        guard let unit = created else { throw AppAudioRouteError.interrupted }
        let retainedBuffer = Unmanaged.passRetained(buffer)
        do {
            var inputOff: UInt32 = 0
            var outputOn: UInt32 = 1
            let flagSize = UInt32(MemoryLayout<UInt32>.size)
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                &inputOff, flagSize), "disable the playback unit's input")
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                &outputOn, flagSize), "enable the playback unit's output")
            var outputID = deviceID
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                &outputID, UInt32(MemoryLayout<AudioDeviceID>.size)), "select the existing output for playback")
            var clientFormat = format
            try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                &clientFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "set the playback format")
            var callback = AURenderCallbackStruct(inputProc: { context, _, _, _, frames, data in
                let buffer = Unmanaged<AppAudioPCMBuffer>.fromOpaque(context).takeUnretainedValue()
                buffer.render(frames: Int(frames), into: data)
                return noErr
            }, inputProcRefCon: retainedBuffer.toOpaque())
            try check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "register the playback callback")
            return unit
        } catch {
            closeOutput(unit, buffer: buffer, cleanup: cleanup)
            throw error
        }
    }

    private static func closeOutput(_ unit: AudioUnit, buffer: AppAudioPCMBuffer, cleanup: AppAudioRouteCleanup) {
        let status = AudioComponentInstanceDispose(unit)
        if status == noErr {
            // If disposal fails, the callback may still own the pointer. Retain it until process exit.
            Unmanaged.passUnretained(buffer).release()
        }
        cleanup.check(status, "dispose output playback")
    }

    private static func verifyPlaybackFormats(_ unit: AudioUnit, sampleRate: Double) throws {
        let client = try playbackFormat(unit, scope: kAudioUnitScope_Input)
        let device = try playbackFormat(unit, scope: kAudioUnitScope_Output)
        // The AUHAL converts the callback's PCM layout to the device's layout at the same rate.
        guard isStereoFloatPCM(client), client.mSampleRate == sampleRate,
              device.mChannelsPerFrame == client.mChannelsPerFrame, device.mSampleRate == sampleRate else {
            throw AppAudioRouteError.unsupportedFormat
        }
    }

    private static func playbackFormat(_ unit: AudioUnit, scope: AudioUnitScope) throws -> AudioStreamBasicDescription {
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, scope, 0,
            &format, &size), "read the playback format")
        return format
    }

    private static func isStereoFloatPCM(_ format: AudioStreamBasicDescription) -> Bool {
        format.mFormatID == kAudioFormatLinearPCM
            && format.mFormatFlags == (kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked)
            && format.mChannelsPerFrame == 2 && format.mBitsPerChannel == 32
            && format.mFramesPerPacket == 1 && format.mBytesPerFrame == 8
            && format.mBytesPerPacket == 8 && (8_000...192_000).contains(format.mSampleRate)
    }

    private static func safeGain(_ level: Double) -> Float {
        level.isFinite ? Float(min(max(level, 0), 1)) : 1
    }

    private static func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else { throw AppAudioRouteError.operation(step, status) }
    }

}

private struct AppAudioSignalWatchdog {
    private var lastSignalCount: Int
    private var lastSignalTime: ContinuousClock.Instant

    init(signalCount: Int, now: ContinuousClock.Instant) {
        lastSignalCount = signalCount
        lastSignalTime = now
    }

    mutating func hasExpired(signalCount: Int, now: ContinuousClock.Instant) -> Bool {
        if signalCount != lastSignalCount {
            lastSignalCount = signalCount
            lastSignalTime = now
        }
        return now - lastSignalTime >= .seconds(10)
    }
}

private final class AppAudioRouteCleanup {
    private static let logger = Logger(subsystem: "com.oleksandr.AudioController", category: "AppAudio")
    private(set) var failures: [String] = []
    var summary: String { failures.joined(separator: ", ") }

    func check(_ status: OSStatus, _ step: String) {
        if status != noErr { record("\(step) (\(status))") }
    }

    func record(_ failure: String) {
        failures.append(failure)
        Self.logger.error("Core Audio could not \(failure, privacy: .public).")
    }
}

/// The capture callback is the sole writer and the render callback is the sole reader. Release
/// and acquire publication of the frame indices keeps the two callbacks off the same samples.
/// The callbacks allocate no memory, take no locks, and call no HAL configuration APIs.
private final class AppAudioPCMBuffer: @unchecked Sendable {
    static let capacity = 32_768
    private let storage = UnsafeMutablePointer<Float>.allocate(capacity: capacity * 2)
    private let targetFrames: Int
    private let route: AppAudioRoute
    let writtenFrames = Atomic<Int>(0)
    private let readFrames = Atomic<Int>(0)
    let renderCycles = Atomic<Int>(0)
    let signalBuffers = Atomic<Int>(0)
    let forwarding = Atomic<Bool>(false)
    let failed = Atomic<Bool>(false)
    private var fraction = 0.0
    private var renderGain: Float

    init(targetFrames: Int, route: AppAudioRoute) {
        self.targetFrames = targetFrames
        self.route = route
        renderGain = route.level
        storage.initialize(repeating: 0, count: Self.capacity * 2)
    }

    deinit {
        storage.deinitialize(count: Self.capacity * 2)
        storage.deallocate()
    }

    var isReady: Bool {
        let available = writtenFrames.load(ordering: .acquiring) - readFrames.load(ordering: .acquiring)
        return available >= targetFrames && renderCycles.load(ordering: .acquiring) > 0
            && signalBuffers.load(ordering: .acquiring) > 0 && !failed.load(ordering: .acquiring)
    }

    func capture(_ list: UnsafePointer<AudioBufferList>) {
        guard list.pointee.mNumberBuffers == 1 else {
            failed.store(true, ordering: .releasing)
            return
        }
        let input = list.pointee.mBuffers
        let bytes = Int(input.mDataByteSize)
        guard input.mNumberChannels == 2, bytes % 8 == 0 else {
            failed.store(true, ordering: .releasing)
            return
        }
        guard bytes > 0, let data = input.mData else { return }
        let first = writtenFrames.load(ordering: .relaxed)
        let count = bytes / 8
        let occupied = first - readFrames.load(ordering: .acquiring)
        guard count <= Self.capacity - occupied else {
            failed.store(true, ordering: .releasing)
            return
        }
        let samples = data.assumingMemoryBound(to: Float.self)
        var hasSignal = false
        for frame in 0..<count {
            let destination = (first + frame) % Self.capacity * 2
            let capturedLeft = samples[frame * 2]
            let capturedRight = samples[frame * 2 + 1]
            let left = capturedLeft.isFinite ? capturedLeft : 0
            let right = capturedRight.isFinite ? capturedRight : 0
            storage[destination] = left
            storage[destination + 1] = right
            hasSignal = hasSignal || left != 0 || right != 0
        }
        writtenFrames.store(first + count, ordering: .releasing)
        if hasSignal { signalBuffers.wrappingAdd(1, ordering: .releasing) }
    }

    func render(frames: Int, into list: UnsafeMutablePointer<AudioBufferList>?) {
        guard let list, list.pointee.mNumberBuffers == 1 else {
            if let list {
                for buffer in UnsafeMutableAudioBufferListPointer(list) {
                    if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
                }
            }
            failed.store(true, ordering: .releasing)
            return
        }
        let output = list.pointee.mBuffers
        guard output.mNumberChannels == 2,
              frames > 0, frames * 8 <= Int(output.mDataByteSize), let data = output.mData else {
            if let data = output.mData { memset(data, 0, Int(output.mDataByteSize)) }
            failed.store(true, ordering: .releasing)
            return
        }
        memset(data, 0, Int(output.mDataByteSize))
        renderCycles.wrappingAdd(1, ordering: .releasing)
        let written = writtenFrames.load(ordering: .acquiring)
        let first = readFrames.load(ordering: .relaxed)
        guard forwarding.load(ordering: .acquiring), !failed.load(ordering: .acquiring) else {
            readFrames.store(max(first, written - targetFrames), ordering: .releasing)
            return
        }

        let available = written - first
        // Keep the tap and hardware clocks aligned by making small read-rate corrections.
        let error = Double(available - targetFrames) / Double(targetFrames)
        let step = 1 + min(max(error * 0.002, -0.003), 0.003)
        let last = fraction + Double(frames - 1) * step
        let advanced = fraction + Double(frames) * step
        guard Int(last) + 1 < available, Int(advanced) <= available else {
            failed.store(true, ordering: .releasing)
            return
        }
        let destination = data.assumingMemoryBound(to: Float.self)
        let targetGain = route.level
        let gainStep = (targetGain - renderGain) / Float(frames)
        var position = fraction
        var currentGain = renderGain
        for frame in 0..<frames {
            currentGain += gainStep
            let index = Int(position)
            let weight = Float(position - Double(index))
            let earlier = (first + index) % Self.capacity * 2
            let later = (first + index + 1) % Self.capacity * 2
            destination[frame * 2] = (storage[earlier] * (1 - weight) + storage[later] * weight) * currentGain
            destination[frame * 2 + 1] = (storage[earlier + 1] * (1 - weight) + storage[later + 1] * weight) * currentGain
            position += step
        }
        renderGain = targetGain
        let consumed = Int(advanced)
        fraction = advanced - Double(consumed)
        readFrames.store(first + consumed, ordering: .releasing)
    }
}
