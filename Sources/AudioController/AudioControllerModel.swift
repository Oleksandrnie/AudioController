import AppKit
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
    var managementID: String { "\(direction == .input ? "input" : "output"):\(id)" }
    var displaySymbol: String { symbol == "hifispeaker.fill" ? "speaker.wave.2.fill" : symbol }
}

@MainActor
final class AudioControllerModel: ObservableObject {
    @Published var section: AudioSection = .output {
        didSet { if section != oldValue { prepareKeyboardNavigation() } }
    }
    @Published private(set) var keyboardDeviceID: String?
    @Published private(set) var keyboardAppID: String?
    @Published private(set) var keyboardFocusRequest = 0
    @Published var showingSettings = false
    @Published private(set) var launchAtLoginStatus: LaunchAtLoginService.Status = .notRegistered
    @Published private(set) var launchAtLoginError: String?
    @Published private(set) var outputDevices: [AudioDevice] = []
    @Published private(set) var inputDevices: [AudioDevice] = []
    @Published private(set) var appSources: [AppAudioSource] = []
    @Published private(set) var appDiscoveryIssue: String?
    @Published private(set) var appControlError: AppAudioControlIssue?
    @Published private(set) var appPlaybackError: String?
    @Published private(set) var appAudioPermissionStatus: AppAudioPermissionState = .unknown
    @Published private(set) var controlledAppIDs = Set<String>()
    @Published private(set) var pendingAppIDs = Set<String>()
    @Published private(set) var stoppingAppIDs = Set<String>()
    @Published private(set) var manuallyDisabledAppIDs = Set<String>()
    @Published private var savedAppLevels = (UserDefaults.standard.dictionary(forKey: "appAudioLevels") as? [String: Double] ?? [:])
        .filter { !$0.key.hasPrefix("pid:") }
    @Published private var sessionAppLevels: [String: Double] = [:]
    var canControlAppVolume: Bool { appAudio.canControlVolume }

    var appVolumeUnavailableReason: String {
        AppAudioRouteError.missingUsageDescription.localizedDescription
    }
    @Published var errorMessage: String?
    @Published private(set) var hiddenDeviceKeys = Set(UserDefaults.standard.stringArray(forKey: "hiddenAudioDeviceKeys") ?? [])
    @Published private(set) var pinnedDeviceKeys = Set(UserDefaults.standard.stringArray(forKey: "pinnedAudioDeviceKeys") ?? [])

    private let service = CoreAudioService()
    private let appAudio = AppAudioService()
    private let appAudioPermission = AppAudioCapturePermission()
    private var fallbackPermissionSourceID: String?
    private var defaultOutputUID: String?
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
        appAudioPermissionStatus = appAudioPermission.status
        appAudioPermission.onChange = { [weak self] status in
            guard let self else { return }
            appAudioPermissionStatus = status
            if status == .authorized {
                if appControlError?.offersPrivacySettings == true { appControlError = nil }
                appAudio.allowRetries()
                enableAppAudioForActiveSources()
            } else if status == .denied || status == .unknown {
                for id in controlledAppIDs.union(pendingAppIDs) { appAudio.disable(id) }
            }
        }
        service.onChange = { [weak self] snapshot in
            self?.apply(snapshot)
        }
        service.start()
        appAudio.onChange = { [weak self] sources in
            guard let self else { return }
            appSources = sources
            let currentIDs = Set(sources.map(\.id)).union(appAudio.runningAppIDs)
            manuallyDisabledAppIDs.formIntersection(currentIDs)
            sessionAppLevels = sessionAppLevels.filter { currentIDs.contains($0.key) }
            if let issue = appControlError, !issue.isCleanupFailure, !issue.offersPrivacySettings,
               !sources.contains(where: { $0.id == issue.sourceID }) {
                appControlError = nil
            }
            if let selected = keyboardAppID, !sources.contains(where: { $0.id == selected }) {
                prepareKeyboardNavigation()
            }
            updateAppAudioRoutes()
        }
        appAudio.onDiscoveryIssueChange = { [weak self] issue in
            self?.appDiscoveryIssue = issue
        }
        appAudio.onControlChange = { [weak self] in
            guard let self else { return }
            controlledAppIDs = appAudio.controlledIDs
            pendingAppIDs = appAudio.pendingIDs
            stoppingAppIDs = appAudio.stoppingIDs
            if let issue = appControlError, controlledAppIDs.contains(issue.sourceID) {
                appControlError = nil
            }
            if let id = fallbackPermissionSourceID, controlledAppIDs.contains(id) {
                fallbackPermissionSourceID = nil
                appAudioPermission.markAuthorized()
            }
        }
        appAudio.onControlError = { [weak self] issue in
            self?.reportAppAudioControlIssue(issue)
        }
        appAudio.onRouteFinished = { [weak self] id in
            guard let self else { return }
            if fallbackPermissionSourceID == id {
                fallbackPermissionSourceID = nil
                appAudioPermission.endCaptureRequest()
            }
            // A resumed stream may have arrived before its previous tap finished stopping.
            updateAppAudioRoutes()
        }
        appAudio.onRetryReady = { [weak self] in self?.updateAppAudioRoutes() }
        appAudio.onPlaybackError = { [weak self] message in
            self?.appPlaybackError = message
        }
        appAudio.start()
    }

    private func requestAppAudioPermission(for source: AppAudioSource) {
        guard appAudioPermissionStatus == .unknown, appAudio.canEnableCurrent(source) else { return }
        if !appAudioPermission.request() {
            fallbackPermissionSourceID = source.id
            appAudioPermission.beginCaptureRequest()
            appAudio.enableCurrent(source, level: appLevel(for: source))
        }
    }

    private func updateAppAudioRoutes() {
        if appAudioPermissionStatus == .authorized {
            enableAppAudioForActiveSources()
        } else if appAudioPermissionStatus == .unknown,
                  let source = appSources.first(where: {
                      !manuallyDisabledAppIDs.contains($0.id) && appAudio.canEnableCurrent($0)
                  }) {
            requestAppAudioPermission(for: source)
        }
    }

    private func enableAppAudioForActiveSources() {
        guard appAudioPermissionStatus == .authorized, appAudio.canControlVolume else { return }
        for source in appSources where !source.processPIDs.isEmpty && !manuallyDisabledAppIDs.contains(source.id) {
            appAudio.enableCurrent(source, level: appLevel(for: source))
        }
    }

    func enableAppVolume(for source: AppAudioSource) {
        manuallyDisabledAppIDs.remove(source.id)
        appControlError = nil
        appAudio.allowRetry(for: source.id)
        switch appAudioPermissionStatus {
        case .authorized: appAudio.enableCurrent(source, level: appLevel(for: source))
        case .unknown: requestAppAudioPermission(for: source)
        case .requesting, .denied: break
        }
    }

    private func reportAppAudioControlIssue(_ issue: AppAudioControlIssue) {
        if appControlError?.message != issue.message || appControlError?.sourceID != issue.sourceID {
            appControlError = issue
        }
        if issue.offersPrivacySettings { appAudioPermission.markDenied() }
    }

    func disableAppVolume(for source: AppAudioSource) {
        manuallyDisabledAppIDs.insert(source.id)
        appAudio.disable(source.id)
    }

    func performPlaybackAction(for source: AppAudioSource) {
        appPlaybackError = nil
        if source.playbackAction == .automationSettings {
            if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Automation") {
                NSWorkspace.shared.open(url)
            }
            return
        }
        appAudio.performPlaybackAction(for: source)
    }

    func retryAppAudioControl() {
        appAudioPermission.refresh()
        appAudioPermission.allowCaptureRetry()
        guard appAudioPermissionStatus != .denied else { return }
        appControlError = nil
        appAudio.allowRetries()
        appAudio.refresh()
        updateAppAudioRoutes()
    }

    func openAudioPrivacySettings() {
        let privacyPane = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"
        if let url = URL(string: privacyPane + "?Privacy_AudioCapture"), NSWorkspace.shared.open(url) {
            return
        }
        if let fallback = URL(string: privacyPane + "?Privacy") {
            NSWorkspace.shared.open(fallback)
        }
    }

    func appLevel(for source: AppAudioSource) -> Double {
        let level = sessionAppLevels[source.id] ?? source.persistentLevelID.flatMap { savedAppLevels[$0] } ?? 1
        return level.isFinite ? min(max(level, 0), 1) : 1
    }

    func setAppLevel(_ level: Double, for source: AppAudioSource) {
        guard level.isFinite, controlledAppIDs.contains(source.id) else { return }
        let clamped = min(max(level, 0), 1)
        sessionAppLevels[source.id] = clamped
        if let persistentID = source.persistentLevelID {
            savedAppLevels[persistentID] = clamped
            UserDefaults.standard.set(savedAppLevels, forKey: "appAudioLevels")
        }
        appAudio.setLevel(clamped, for: source.id)
    }

    func refreshLaunchAtLogin() {
        let current = LaunchAtLoginService.status
        if current != launchAtLoginStatus { launchAtLoginError = nil }
        launchAtLoginStatus = current
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            launchAtLoginStatus = try LaunchAtLoginService.setEnabled(enabled)
        } catch {
            refreshLaunchAtLogin()
            launchAtLoginError = error.localizedDescription
        }
    }

    func openLoginItemsSettings() {
        LaunchAtLoginService.openLoginItemsSettings()
    }

    var visibleDevices: [AudioDevice] {
        let devices = section == .output ? outputDevices : inputDevices
        return devices.enumerated()
            .filter { !hiddenDeviceKeys.contains(preferenceKey(for: $0.element)) }
            .sorted { lhs, rhs in
                let lhsPinned = pinnedDeviceKeys.contains(preferenceKey(for: lhs.element))
                let rhsPinned = pinnedDeviceKeys.contains(preferenceKey(for: rhs.element))
                return lhsPinned == rhsPinned ? lhs.offset < rhs.offset : lhsPinned
            }
            .map(\.element)
    }

    var managementDevices: [AudioDevice] { outputDevices + inputDevices }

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
        appAudioPermission.refresh()
        appAudio.refresh()
    }

    func shutdown() {
        appAudio.stop()
        service.stop()
    }

    func prepareKeyboardNavigation() {
        let devices = visibleDevices
        let initialDevice = devices.first(where: \.isDefault) ?? devices.first
        keyboardDeviceID = initialDevice?.id
        keyboardAppID = initialDevice == nil && section == .output ? appSources.first?.id : nil
    }

    func requestDeviceListFocus() {
        keyboardFocusRequest &+= 1
    }

    func isHidden(_ device: AudioDevice) -> Bool {
        hiddenDeviceKeys.contains(preferenceKey(for: device))
    }

    func isPinned(_ device: AudioDevice) -> Bool {
        pinnedDeviceKeys.contains(preferenceKey(for: device))
    }

    func toggleVisibility(of device: AudioDevice) {
        var next = hiddenDeviceKeys
        let key = preferenceKey(for: device)
        if next.contains(key) {
            next.remove(key)
        } else {
            next.insert(key)
        }
        hiddenDeviceKeys = next
        UserDefaults.standard.set(next.sorted(), forKey: "hiddenAudioDeviceKeys")
        if keyboardAppID == nil && !visibleDevices.contains(where: { $0.id == keyboardDeviceID }) {
            prepareKeyboardNavigation()
        }
    }

    func togglePin(of device: AudioDevice) {
        var next = pinnedDeviceKeys
        let key = preferenceKey(for: device)
        if next.contains(key) {
            next.remove(key)
        } else {
            next.insert(key)
        }
        pinnedDeviceKeys = next
        UserDefaults.standard.set(next.sorted(), forKey: "pinnedAudioDeviceKeys")
    }

    private func preferenceKey(for device: AudioDevice) -> String {
        "\(device.direction == .input ? "input" : "output"):\(device.id)"
    }

    func moveKeyboardFocus(by offset: Int) {
        let devices = visibleDevices
        let deviceCount = devices.count
        let apps = section == .output ? appSources : []
        let count = deviceCount + apps.count
        guard count > 0 else { return }
        let currentIndex: Int?
        if let keyboardAppID, let index = apps.firstIndex(where: { $0.id == keyboardAppID }) {
            currentIndex = deviceCount + index
        } else {
            currentIndex = devices.firstIndex(where: { $0.id == keyboardDeviceID })
        }
        let next = currentIndex.map { min(max($0 + offset, 0), count - 1) } ?? 0
        if next < deviceCount {
            keyboardDeviceID = devices[next].id
            keyboardAppID = nil
        } else {
            keyboardDeviceID = nil
            keyboardAppID = apps[next - deviceCount].id
        }
    }

    func selectKeyboardDevice() -> Bool {
        if let keyboardAppID {
            guard section == .output,
                  let app = appSources.first(where: { $0.id == keyboardAppID }) else { return false }
            if app.processIDs.isEmpty {
                guard app.playbackAction == .resume else { return false }
                performPlaybackAction(for: app)
                return true
            }
            guard !stoppingAppIDs.contains(app.id) else { return false }
            if controlledAppIDs.contains(app.id) || pendingAppIDs.contains(app.id) {
                disableAppVolume(for: app)
            } else if canControlAppVolume {
                enableAppVolume(for: app)
            } else {
                return false
            }
            return true
        }
        guard let device = keyboardDevice, device.canBeDefault else { return false }
        select(device)
        return true
    }

    func adjustKeyboardLevel(by offset: Double) -> Bool {
        if let keyboardAppID {
            guard section == .output,
                  let app = appSources.first(where: { $0.id == keyboardAppID }),
                  canControlAppVolume,
                  controlledAppIDs.contains(app.id) else { return false }
            setAppLevel(appLevel(for: app) + offset, for: app)
            return true
        }
        guard let device = keyboardDevice, device.supportsLevelControl, let level = device.level else { return false }
        setLevel(min(max(level + offset, 0), 1), for: device)
        return true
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
        if defaultOutputUID != snapshot.defaultOutputUID {
            defaultOutputUID = snapshot.defaultOutputUID
            appAudio.defaultOutputChanged()
            updateAppAudioRoutes()
        }
        if keyboardAppID == nil && !visibleDevices.contains(where: { $0.id == keyboardDeviceID }) {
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
        if endpoint.transportType == kAudioDeviceTransportTypeBuiltIn {
            return "laptopcomputer.speaker"
        }
        if endpoint.transportType == kAudioDeviceTransportTypeBluetooth ||
            endpoint.transportType == kAudioDeviceTransportTypeBluetoothLE {
            return "headphones"
        }
        return "hifispeaker.fill"
    }
}
