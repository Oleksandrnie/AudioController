import CoreAudio
import Foundation
import SwiftUI

enum AudioSection: String, CaseIterable, Identifiable {
    case output = "Output"
    case input = "Input"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .output: "speaker.wave.2.fill"
        case .input: "mic.fill"
        }
    }

    var direction: AudioDirection {
        self == .input ? .input : .output
    }
}

struct AudioDevice: Identifiable {
    let id: String
    let direction: AudioDirection
    let name: String
    let symbol: String
    var level: Double?
    var canSetLevel: Bool
    var isDefault: Bool
    var isMuted: Bool?
    var canSetMute: Bool
    var canBeDefault: Bool
    var accent: Color

    var supportsLevelControl: Bool { level != nil && canSetLevel }
}

@MainActor
final class AudioControllerModel: ObservableObject {
    @Published var section: AudioSection = .output {
        didSet { if section != oldValue { prepareKeyboardNavigation() } }
    }
    @Published private(set) var keyboardDeviceID: String?
    @Published var showingSettings = false
    @Published var launchAtLogin = false
    @Published var rememberLevels = true
    @Published var pinMicrophone = false
    @Published private(set) var outputDevices: [AudioDevice] = []
    @Published private(set) var inputDevices: [AudioDevice] = []
    @Published var errorMessage: String?

    private let service = CoreAudioService()
    private struct DeviceSelection {
        let uid: String
        let direction: AudioDirection
        let timeoutMessage: String

        func isConfirmed(in snapshot: AudioSnapshot) -> Bool {
            let actualUID = direction == .input ? snapshot.defaultInputUID : snapshot.defaultOutputUID
            return actualUID == uid
        }
    }

    private var requestedSelections: [AudioDirection: DeviceSelection] = [:]
    private var selectionTimeouts: [AudioDirection: Task<Void, Never>] = [:]

    init() {
        service.onChange = { [weak self] snapshot in
            self?.apply(snapshot)
        }
        service.start()
    }

    var visibleDevices: [AudioDevice] {
        section == .output ? outputDevices : inputDevices
    }

    var activeOutputName: String {
        outputDevices.first(where: \.isDefault)?.name ?? "No output device"
    }

    var activeInputName: String {
        inputDevices.first(where: \.isDefault)?.name ?? "No input device"
    }

    var deviceCount: Int { inputDevices.count + outputDevices.count }

    private var keyboardDevice: AudioDevice? {
        visibleDevices.first(where: { $0.id == keyboardDeviceID })
        ?? visibleDevices.first(where: \.isDefault)
        ?? visibleDevices.first
    }

    func refreshDevices() {
        service.refresh()
    }

    func prepareKeyboardNavigation() {
        keyboardDeviceID = (visibleDevices.first(where: \.isDefault) ?? visibleDevices.first)?.id
    }

    func moveKeyboardFocus(by offset: Int) {
        guard let device = keyboardDevice,
              let index = visibleDevices.firstIndex(where: { $0.id == device.id }) else { return }
        keyboardDeviceID = visibleDevices[min(max(index + offset, 0), visibleDevices.count - 1)].id
    }

    func selectKeyboardDevice() {
        guard let device = keyboardDevice, device.canBeDefault else { return }
        select(device)
    }

    func adjustKeyboardLevel(by offset: Double) {
        guard let device = keyboardDevice, device.supportsLevelControl, let level = device.level else { return }
        setLevel(min(max(level + offset, 0), 1), for: device)
    }

    func select(_ device: AudioDevice) {
        let direction = device.direction
        if selectionTimeouts[direction] != nil {
            let snapshot = service.snapshot
            let currentUID = direction == .input ? snapshot.defaultInputUID : snapshot.defaultOutputUID
            // A no-op selection must not supersede a request still awaiting confirmation.
            if device.id == requestedSelections[direction]?.uid || device.id == currentUID { return }
        }

        do {
            try service.setDefault(uid: device.id, direction: direction)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        clearSelection(in: direction)
        if !requestedSelections.values.contains(where: { $0.timeoutMessage == errorMessage }) {
            errorMessage = nil
        }

        let role = direction == .input ? "input" : "output"
        let selection = DeviceSelection(
            uid: device.id,
            direction: device.direction,
            timeoutMessage: "macOS did not confirm switching audio \(role) to \(device.name)."
        )
        guard !selection.isConfirmed(in: service.snapshot) else { return }
        requestedSelections[direction] = selection
        selectionTimeouts[direction] = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            service.refresh()
            guard !selection.isConfirmed(in: service.snapshot) else { return }
            selectionTimeouts[direction] = nil
            errorMessage = selection.timeoutMessage
        }
    }

    func setLevel(_ level: Double, for device: AudioDevice) {
        do {
            try service.setLevel(level, uid: device.id, direction: device.direction)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func toggleMute(for device: AudioDevice) {
        guard let isMuted = device.isMuted, device.canSetMute else { return }
        do {
            try service.setMute(!isMuted, uid: device.id)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func apply(_ snapshot: AudioSnapshot) {
        for direction in AudioDirection.allCases {
            if requestedSelections[direction]?.isConfirmed(in: snapshot) == true {
                clearSelection(in: direction)
            }
        }
        outputDevices = snapshot.outputs.map {
            makeDevice($0, direction: .output, isDefault: $0.uid == snapshot.defaultOutputUID)
        }
        inputDevices = snapshot.inputs.map {
            makeDevice($0, direction: .input, isDefault: $0.uid == snapshot.defaultInputUID)
        }
        if !visibleDevices.contains(where: { $0.id == keyboardDeviceID }) {
            prepareKeyboardNavigation()
        }
    }

    private func clearSelection(in direction: AudioDirection) {
        selectionTimeouts.removeValue(forKey: direction)?.cancel()
        if let selection = requestedSelections.removeValue(forKey: direction),
           errorMessage == selection.timeoutMessage {
            errorMessage = nil
        }
    }

    private func makeDevice(_ endpoint: AudioEndpoint, direction: AudioDirection, isDefault: Bool) -> AudioDevice {
        AudioDevice(
            id: endpoint.uid,
            direction: direction,
            name: endpoint.name,
            symbol: symbol(for: endpoint, direction: direction),
            level: endpoint.level,
            canSetLevel: endpoint.canSetLevel,
            isDefault: isDefault,
            isMuted: endpoint.isMuted,
            canSetMute: endpoint.canSetMute,
            canBeDefault: endpoint.canBeDefault,
            accent: isDefault ? Color(red: 0.66, green: 0.28, blue: 0.68) : .gray
        )
    }

    private func symbol(for endpoint: AudioEndpoint, direction: AudioDirection) -> String {
        let normalizedName = endpoint.name.lowercased()
        if normalizedName.contains("airpod") { return "airpodspro" }
        if direction == .input { return "mic.fill" }
        if normalizedName.contains("speaker") || endpoint.transportType == kAudioDeviceTransportTypeBuiltIn {
            return "laptopcomputer.speaker"
        }
        if endpoint.transportType == kAudioDeviceTransportTypeBluetooth ||
            endpoint.transportType == kAudioDeviceTransportTypeBluetoothLE {
            return "headphones"
        }
        return "hifispeaker.fill"
    }
}
