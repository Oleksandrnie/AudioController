import AudioToolbox
import CoreAudio
import Dispatch
import Foundation

enum AudioDirection: CaseIterable, Sendable {
    case input, output

    fileprivate var scope: AudioObjectPropertyScope {
        self == .input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
    }

    fileprivate var defaultSelector: AudioObjectPropertySelector {
        self == .input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
    }
}

struct AudioEndpoint: Identifiable, Equatable, Sendable {
    let uid: String
    let name: String
    let transportType: UInt32
    let canBeDefault: Bool
    let level: Double?
    let canSetLevel: Bool
    let isMuted: Bool?
    let canSetMute: Bool

    var id: String { uid }
}

struct AudioSnapshot: Equatable, Sendable {
    var inputs: [AudioEndpoint] = []
    var outputs: [AudioEndpoint] = []
    var defaultInputUID: String?
    var defaultOutputUID: String?
}

enum AudioServiceError: LocalizedError {
    case unavailable
    case unsupported
    case invalidLevel
    case coreAudio(OSStatus)

    var errorDescription: String? {
        switch self {
        case .unavailable: "The audio device is no longer available."
        case .unsupported: "The audio device does not support this operation."
        case .invalidLevel: "The audio level is invalid."
        case .coreAudio(let status): "CoreAudio could not complete the operation (\(status))."
        }
    }
}

@MainActor
final class CoreAudioService {
    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private(set) var snapshot = AudioSnapshot()
    var onChange: ((AudioSnapshot) -> Void)?

    private var running = false
    private var refreshTask: Task<Void, Never>?
    private var listeners: [Property: Listener] = [:]

    func start() {
        guard !running else { return }
        running = true
        reconcileListeners(systemProperties)
        refresh()
    }

    func stop() {
        running = false
        refreshTask?.cancel()
        refreshTask = nil
        listeners.removeAll()
    }

    func refresh() {
        var next = AudioSnapshot()
        var watched = systemProperties
        let unknown = AudioDeviceID(kAudioObjectUnknown)
        let defaultInput = Property(Self.system, AudioDirection.input.defaultSelector).read(unknown)
        let defaultOutput = Property(Self.system, AudioDirection.output.defaultSelector).read(unknown)

        for id in deviceIDs() {
            let alive = Property(id, kAudioDevicePropertyDeviceIsAlive)
            let hidden = Property(id, kAudioDevicePropertyIsHidden)
            watched.insert(alive)
            watched.insert(hidden)
            guard alive.read(UInt32(0)) == 1, hidden.read(UInt32(0)) != 1,
                  let uid = deviceUID(id) else { continue }

            for direction in AudioDirection.allCases {
                let streams = Property(id, kAudioDevicePropertyStreamConfiguration, scope: direction.scope)
                watched.insert(streams)
                let channels = channelCount(streams)
                guard channels > 0 else { continue }

                let (endpoint, properties) = describe(id, uid: uid, direction: direction, channels: channels)
                watched.formUnion(properties)
                switch direction {
                case .input:
                    next.inputs.append(endpoint)
                    if id == defaultInput { next.defaultInputUID = uid }
                case .output:
                    next.outputs.append(endpoint)
                    if id == defaultOutput { next.defaultOutputUID = uid }
                }
            }
        }

        if running { reconcileListeners(watched) }
        guard next != snapshot else { return }
        snapshot = next
        onChange?(next)
    }

    func setDefault(uid: String, direction: AudioDirection) throws {
        defer { refresh() }
        let (id, _) = try resolve(uid, direction: direction)
        let systemDefault = Property(Self.system, direction.defaultSelector)
        if systemDefault.read(AudioDeviceID(kAudioObjectUnknown)) == id { return }
        guard canBeDefault(id, direction: direction) else { throw AudioServiceError.unsupported }
        try systemDefault.write(id)
        // The write requests a change. Only the readback in refresh() updates the selection.
        scheduleRefresh()
    }

    func setLevel(_ value: Double, uid: String, direction: AudioDirection) throws {
        defer { refresh() }
        guard value.isFinite else { throw AudioServiceError.invalidLevel }
        let (id, channels) = try resolve(uid, direction: direction)
        guard let (property, _) = levelControl(id, direction: direction, channels: channels) else {
            throw AudioServiceError.unsupported
        }
        try property.write(Float32(min(max(value, 0), 1)))
    }

    func setMute(_ muted: Bool, uid: String) throws {
        defer { refresh() }
        let (id, channels) = try resolve(uid, direction: .output)
        guard let (property, _) = muteControl(id, channels: channels) else {
            throw AudioServiceError.unsupported
        }
        try property.write(UInt32(muted ? 1 : 0))
    }

    private var systemProperties: Set<Property> {
        [
            Property(Self.system, kAudioHardwarePropertyDevices),
            Property(Self.system, kAudioHardwarePropertyDefaultInputDevice),
            Property(Self.system, kAudioHardwarePropertyDefaultOutputDevice),
        ]
    }

    private func reconcileListeners(_ desired: Set<Property>) {
        for property in Array(listeners.keys) where !desired.contains(property) {
            listeners.removeValue(forKey: property)
        }
        for property in desired where listeners[property] == nil && property.exists {
            listeners[property] = Listener(property: property) { [weak self] in
                Task { @MainActor [weak self] in self?.scheduleRefresh() }
            }
        }
    }

    private func scheduleRefresh() {
        guard running, refreshTask == nil else { return }
        refreshTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(30))
            } catch {
                return
            }
            guard let self, running else { return }
            refreshTask = nil
            refresh()
        }
    }

    private func describe(
        _ id: AudioDeviceID, uid: String, direction: AudioDirection, channels: Int
    ) -> (AudioEndpoint, Set<Property>) {
        let level = levelControl(id, direction: direction, channels: channels)
        let mute = direction == .output ? muteControl(id, channels: channels) : nil
        let name = Property(id, kAudioObjectPropertyName)
        let transport = Property(id, kAudioDevicePropertyTransportType)
        let defaultEligibility = Property(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, scope: direction.scope)
        var observed: Set<Property> = [name, transport, defaultEligibility]
        observed.formUnion(levelProperties(id, direction: direction, channels: channels))
        // A device can change its jack route without leaving the system device list.
        observed.insert(Property(id, kAudioDevicePropertyDataSource, scope: direction.scope))
        if direction == .output && channels == 2 {
            // Some devices report external changes on their physical channels.
            for element: AudioObjectPropertyElement in [1, 2] {
                observed.insert(Property(id, kAudioDevicePropertyVolumeScalar, scope: direction.scope, element: element))
            }
        }
        for channel in 0...(channels == 1 ? 1 : 0) {
            let element = AudioObjectPropertyElement(channel)
            if direction == .output {
                observed.insert(Property(id, kAudioDevicePropertyMute, scope: direction.scope, element: element))
            }
        }

        return (
            AudioEndpoint(
                uid: uid,
                name: name.string ?? "Unknown Audio Device",
                transportType: transport.read(UInt32(0)) ?? 0,
                canBeDefault: canBeDefault(id, direction: direction),
                level: level.map { Double($0.1) },
                canSetLevel: level?.0.isSettable ?? false,
                isMuted: mute.map { $0.1 != 0 },
                canSetMute: mute?.0.isSettable ?? false
            ),
            observed
        )
    }

    private func levelProperties(
        _ id: AudioDeviceID, direction: AudioDirection, channels: Int
    ) -> [Property] {
        let scope = direction.scope
        var candidates: [Property] = []
        if direction == .output {
            candidates.append(Property(id, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: scope))
        }
        candidates.append(Property(id, kAudioDevicePropertyVolumeScalar, scope: scope))
        if channels == 1 {
            candidates.append(Property(id, kAudioDevicePropertyVolumeScalar, scope: scope, element: 1))
        }
        return candidates
    }

    private func levelControl(
        _ id: AudioDeviceID, direction: AudioDirection, channels: Int
    ) -> (Property, Float32)? {
        let readable = levelProperties(id, direction: direction, channels: channels).compactMap { property -> (Property, Float32)? in
            guard let value = property.read(Float32(0)), value.isFinite, (0...1).contains(value) else { return nil }
            return (property, value)
        }
        return readable.first { $0.0.isSettable } ?? readable.first
    }

    private func muteControl(_ id: AudioDeviceID, channels: Int) -> (Property, UInt32)? {
        let scope = AudioDirection.output.scope
        var candidates = [Property(id, kAudioDevicePropertyMute, scope: scope)]
        if channels == 1 {
            candidates.append(Property(id, kAudioDevicePropertyMute, scope: scope, element: 1))
        }
        let readable = candidates.compactMap { property -> (Property, UInt32)? in
            property.read(UInt32(0)).map { (property, $0) }
        }
        return readable.first { $0.0.isSettable } ?? readable.first
    }

    private func canBeDefault(_ id: AudioDeviceID, direction: AudioDirection) -> Bool {
        Property(Self.system, direction.defaultSelector).isSettable &&
            Property(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, scope: direction.scope).read(UInt32(0)) == 1
    }

    private func resolve(_ uid: String, direction: AudioDirection) throws -> (AudioDeviceID, Int) {
        for id in deviceIDs() where deviceUID(id) == uid {
            guard Property(id, kAudioDevicePropertyDeviceIsAlive).read(UInt32(0)) == 1,
                  Property(id, kAudioDevicePropertyIsHidden).read(UInt32(0)) != 1 else { continue }
            let channels = channelCount(Property(id, kAudioDevicePropertyStreamConfiguration, scope: direction.scope))
            if channels > 0 { return (id, channels) }
        }
        throw AudioServiceError.unavailable
    }

    private func deviceUID(_ id: AudioDeviceID) -> String? {
        Property(id, kAudioDevicePropertyDeviceUID).string
    }

    private func deviceIDs() -> [AudioDeviceID] {
        let property = Property(Self.system, kAudioHardwarePropertyDevices)
        let stride = MemoryLayout<AudioDeviceID>.stride
        guard let size = property.dataSize, size > 0, Int(size).isMultiple(of: stride) else { return [] }
        var ids = [AudioDeviceID](repeating: AudioDeviceID(kAudioObjectUnknown), count: Int(size) / stride)
        var actualSize = size
        let status = ids.withUnsafeMutableBytes { bytes in
            property.readBytes(size: &actualSize, into: bytes.baseAddress!)
        }
        guard status == noErr, actualSize <= size, Int(actualSize).isMultiple(of: stride) else { return [] }
        return ids.prefix(Int(actualSize) / stride).filter { !isPrivateAggregate($0) }
    }

    private func isPrivateAggregate(_ id: AudioDeviceID) -> Bool {
        // Core Audio exposes private tap aggregates to their creator. Exclude only
        // aggregates explicitly marked private so public virtual devices remain selectable.
        guard Property(id, kAudioObjectPropertyClass).read(AudioClassID(0)) == kAudioAggregateDeviceClassID,
              let result = Property(id, kAudioAggregateDevicePropertyComposition)
                .read(nil as Unmanaged<CFDictionary>?),
              let composition = result else { return false }
        let dictionary = composition.takeRetainedValue() as NSDictionary
        return (dictionary[kAudioAggregateDeviceIsPrivateKey] as? NSNumber)?.intValue == 1
    }

    private func channelCount(_ property: Property) -> Int {
        guard let size = property.dataSize, size >= MemoryLayout<AudioBufferList>.size else { return 0 }
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { storage.deallocate() }
        var actualSize = size
        guard property.readBytes(size: &actualSize, into: storage) == noErr,
              actualSize <= size, actualSize >= MemoryLayout<AudioBufferList>.size else { return 0 }
        let buffers = UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self))
        let maxBuffers = 1 + (Int(actualSize) - MemoryLayout<AudioBufferList>.size) / MemoryLayout<AudioBuffer>.stride
        guard buffers.count <= maxBuffers else { return 0 }
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

private struct Property: Hashable {
    let id: AudioObjectID
    let selector: AudioObjectPropertySelector
    let scope: AudioObjectPropertyScope
    let element: AudioObjectPropertyElement

    init(
        _ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) {
        self.id = id
        self.selector = selector
        self.scope = scope
        self.element = element
    }

    var address: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    var exists: Bool {
        var address = address
        return AudioObjectHasProperty(id, &address)
    }

    var isSettable: Bool {
        guard exists else { return false }
        var address = address
        var settable: DarwinBoolean = false
        let status = AudioObjectIsPropertySettable(id, &address, &settable)
        return status == noErr && settable.boolValue
    }

    var dataSize: UInt32? {
        var address = address
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr ? size : nil
    }

    var string: String? {
        // HAL returns a +1 CFString for these device properties.
        guard let result = read(nil as Unmanaged<CFString>?), let string = result else { return nil }
        return string.takeRetainedValue() as String
    }

    func read<T>(_ initial: T) -> T? {
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutableBytes(of: &value) { bytes in
            readBytes(size: &size, into: bytes.baseAddress!)
        }
        return status == noErr && size == MemoryLayout<T>.size ? value : nil
    }

    func readBytes(size: inout UInt32, into buffer: UnsafeMutableRawPointer) -> OSStatus {
        var address = address
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, buffer)
    }

    func write<T>(_ newValue: T) throws {
        guard isSettable else { throw AudioServiceError.unsupported }
        var address = address
        var value = newValue
        let status = withUnsafeBytes(of: &value) { bytes in
            let size = UInt32(bytes.count)
            let data = bytes.baseAddress!
            return AudioObjectSetPropertyData(id, &address, 0, nil, size, data)
        }
        guard status == noErr else { throw AudioServiceError.coreAudio(status) }
    }
}

private final class Listener {
    private let property: Property
    private let block: AudioObjectPropertyListenerBlock

    init?(property: Property, changed: @escaping @Sendable () -> Void) {
        let block: AudioObjectPropertyListenerBlock = { _, _ in changed() }
        var address = property.address
        guard AudioObjectAddPropertyListenerBlock(property.id, &address, .main, block) == noErr else {
            return nil
        }
        self.property = property
        self.block = block
    }

    deinit {
        var address = property.address
        AudioObjectRemovePropertyListenerBlock(property.id, &address, .main, block)
    }
}
