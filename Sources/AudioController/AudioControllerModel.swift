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
    @Published var section: AudioSection = .output
    @Published var showingSettings = false
    @Published var launchAtLogin = false
    @Published var rememberLevels = true
    @Published var pinMicrophone = false
    @Published private(set) var outputDevices: [AudioDevice] = []
    @Published private(set) var inputDevices: [AudioDevice] = []
    @Published var errorMessage: String?

    private let service = CoreAudioService()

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

    func select(_ device: AudioDevice) {
        do {
            try service.setDefault(uid: device.id, direction: device.direction)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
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
        outputDevices = snapshot.outputs.map {
            makeDevice($0, direction: .output, isDefault: $0.uid == snapshot.defaultOutputUID)
        }
        inputDevices = snapshot.inputs.map {
            makeDevice($0, direction: .input, isDefault: $0.uid == snapshot.defaultInputUID)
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
