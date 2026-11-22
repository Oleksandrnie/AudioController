import SwiftUI

struct AudioControllerView: View {
    @ObservedObject var model: AudioControllerModel
    @ObservedObject var shortcut: PopoverShortcut
    let maximumHeight: CGFloat
    let onContentHeightChange: (CGFloat) -> Void
    @FocusState private var deviceListFocused: Bool
    @State private var deviceInventoryExpanded = false
    @State private var appAudioNoticesExpanded = false
    private static let keypadEnter = KeyEquivalent("\u{3}")

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    if model.showingSettings {
                        SettingsPanel(model: model, shortcut: shortcut)
                    } else {
                        header
                        sectionPicker
                        deviceList
                        if model.section == .output { appAudioList }
                        footer
                    }
                }
                .frame(width: 390)
                .fixedSize(horizontal: false, vertical: true)
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key: AudioControllerContentHeightKey.self, value: geometry.size.height)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .frame(width: 390, height: min(maximumHeight, reportedHeight))
            .onPreferenceChange(AudioControllerContentHeightKey.self) { height in
                guard height.isFinite, height > 0 else { return }
                reportedHeight = height
                onContentHeightChange(min(height, maximumHeight))
            }
            .defaultFocus($deviceListFocused, true)
            .onChange(of: model.showingSettings) { _, showingSettings in
                if !showingSettings { deviceListFocused = true }
            }
            .onChange(of: model.keyboardFocusRequest) { _, _ in
                deviceListFocused = true
            }
            .onChange(of: model.keyboardDeviceID) { _, deviceID in
                guard let deviceID else { return }
                withAnimation(.easeInOut(duration: 0.12)) {
                    proxy.scrollTo("device-\(deviceID)", anchor: .center)
                }
            }
            .onChange(of: model.keyboardAppID) { _, appID in
                guard let appID else { return }
                withAnimation(.easeInOut(duration: 0.12)) {
                    proxy.scrollTo("app-\(appID)", anchor: .center)
                }
            }
            .onChange(of: model.appControlError?.eventID) { _, _ in
                if model.appControlError != nil { appAudioNoticesExpanded = true }
            }
            .onChange(of: model.appAudioPermissionStatus) { _, status in
                if status == .denied { appAudioNoticesExpanded = true }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @State private var reportedHeight: CGFloat = 440

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "speaker.wave.2.fill")
                .foregroundStyle(.secondary)
            Text(model.activeOutputName)
                .lineLimit(1)
                .truncationMode(.tail)
            Text("·").foregroundStyle(.tertiary)
            Image(systemName: "mic.fill").foregroundStyle(.secondary)
            Text(model.activeInputName)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button { openSettings() } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Settings")
            .accessibilityLabel("Settings")
            .onKeyPress(.return) {
                guard !deviceListFocused else { return .ignored }
                openSettings()
                return .handled
            }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 15)
        .padding(.top, 13)
        .padding(.bottom, 10)
    }

    private var sectionPicker: some View {
        HStack(spacing: 8) {
            ForEach(AudioSection.allCases) { section in
                Button {
                    model.section = section
                } label: {
                    Label(section.rawValue, systemImage: section.symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background {
                            if model.section == section {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.primary.opacity(0.12))
                            }
                        }
                        .foregroundStyle(model.section == section ? .primary : .secondary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.section == section ? .isSelected : [])
            }
        }
        .padding(4)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 13)
        .padding(.bottom, 7)
    }

    private func openSettings() {
        deviceListFocused = false
        model.showingSettings = true
    }

    private var deviceList: some View {
        VStack(spacing: 2) {
            ForEach(model.visibleDevices) { device in
                DeviceRow(device: device, model: model,
                          isKeyboardTarget: deviceListFocused && model.keyboardDeviceID == device.id)
                    .id("device-\(device.id)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .focusable()
        .focused($deviceListFocused)
        .focusEffectDisabled()
        .accessibilityLabel("Audio devices")
        .accessibilityHint("Tab switches between Output and Input. Up and Down choose a device.")
        .onKeyPress(keys: [.tab, .upArrow, .downArrow, .leftArrow, .rightArrow, .return, Self.keypadEnter],
                    phases: [.down, .repeat]) { press in
            guard deviceListFocused, press.modifiers.intersection([.command, .option, .control, .shift]).isEmpty else {
                return .ignored
            }

            switch press.key {
            case .tab:
                if press.phase == .down { model.section = model.section == .output ? .input : .output }
            case .downArrow: model.moveKeyboardFocus(by: 1)
            case .upArrow: model.moveKeyboardFocus(by: -1)
            case .return, Self.keypadEnter:
                if let appID = model.keyboardAppID,
                   let source = model.appSources.first(where: { $0.id == appID }) {
                    model.enableAppVolume(for: source)
                    return .handled
                }
                return press.phase == .down && model.selectKeyboardDevice() ? .handled : .ignored
            case .leftArrow: return model.adjustKeyboardLevel(by: -0.05) ? .handled : .ignored
            case .rightArrow: return model.adjustKeyboardLevel(by: 0.05) ? .handled : .ignored
            default: return .ignored
            }
            return .handled
        }
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Divider().overlay(Color.primary.opacity(0.12))
            HStack {
                Text("AUDIO DEVICES")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .tracking(1.1)
                    .foregroundStyle(.tertiary)
                Spacer()
                Text("\(model.visibleDevices.count) available")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 15)
            .padding(.top, 10)
            .padding(.bottom, 8)

            HStack {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        deviceInventoryExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Label("CoreAudio · \(model.deviceCount) live devices", systemImage: "waveform")
                            .font(.system(size: 10))
                            .lineLimit(1)
                        Image(systemName: deviceInventoryExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(deviceInventoryExpanded ? "Hide the live audio device list" : "Show the live audio device list")
                .accessibilityLabel("\(model.deviceCount) live audio devices")
                .accessibilityHint(deviceInventoryExpanded ? "Collapse the list" : "Expand the list")
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .font(.system(size: 11, weight: .medium))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .onKeyPress(.return) {
                        NSApplication.shared.terminate(nil)
                        return .handled
                    }
            }
            .padding(.horizontal, 15)
            .padding(.bottom, 11)

            if deviceInventoryExpanded {
                liveDeviceInventory
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if let errorMessage = model.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .padding(.horizontal, 15)
                    .padding(.bottom, 8)
            }
        }
        .padding(.top, 5)
    }

    private var appAudioList: some View {
        VStack(alignment: .leading, spacing: 5) {
            Divider().overlay(Color.primary.opacity(0.12))
            HStack {
                Text("APP AUDIO")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .tracking(1.1)
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            .padding(.horizontal, 15)
            .padding(.top, 7)

            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    appAudioNoticesExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Label(appAudioSummary, systemImage: "waveform")
                        .font(.system(size: 10))
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if hasAppAudioDiagnostics {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color(red: 0.92, green: 0.38, blue: 0.40))
                            .accessibilityHidden(true)
                    }
                    Image(systemName: appAudioNoticesExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
                .padding(.horizontal, 15)
                .padding(.vertical, 5)
            }
            .buttonStyle(.plain)
            .help(appAudioNoticesExpanded ? "Hide app audio guidance and diagnostics" : "Show app audio guidance and diagnostics")
            .accessibilityLabel(appAudioSummary + (hasAppAudioDiagnostics ? ", warning details available" : ""))
            .accessibilityHint(appAudioNoticesExpanded ? "Collapse app audio guidance and diagnostics" : "Expand app audio guidance and diagnostics")

            if appAudioNoticesExpanded {
                VStack(alignment: .leading, spacing: 5) {
                    if let issue = model.appDiscoveryIssue {
                        Text(issue)
                            .font(.system(size: 9))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text(model.canControlAppVolume
                         ? "Enable app volume to adjust it separately. macOS may ask for system audio access."
                         : model.appVolumeUnavailableReason)
                        .font(.system(size: 9))
                        .foregroundStyle(model.canControlAppVolume ? Color.secondary : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)

                    if let error = model.appControlError {
                        Text(error.message)
                            .font(.system(size: 9))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if model.appAudioPermissionStatus == .denied || model.appControlError?.offersPrivacySettings == true {
                        Button("Open Audio Capture Settings") {
                            model.openAudioPrivacySettings()
                        }
                        .font(.system(size: 9, weight: .medium))
                        .buttonStyle(.link)
                    }
                    if let error = model.appPlaybackError {
                        Text(error)
                            .font(.system(size: 9))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 15)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if !model.appSources.isEmpty {
                VStack(spacing: 2) {
                    ForEach(model.appSources) { source in
                        AppAudioRow(source: source, model: model,
                                    isKeyboardTarget: deviceListFocused && model.keyboardAppID == source.id)
                            .id("app-\(source.id)")
                        }
                    .padding(.horizontal, 8)
                }
            }
        }
        .onChange(of: model.appPlaybackError) { _, error in
            if error != nil { appAudioNoticesExpanded = true }
        }
    }

    private var appAudioSummary: String {
        let processCount = model.appSources.reduce(0) { $0 + $1.processIDs.count }
        let pausedCount = model.appSources.filter { $0.processIDs.isEmpty }.count
        if pausedCount > 0 {
            let pausedLabel = pausedCount == 1 ? "1 paused source" : "\(pausedCount) paused sources"
            return processCount == 0 ? pausedLabel : "\(processCount) active processes · \(pausedLabel)"
        }
        return processCount == 0 ? "No active app audio processes" : "\(processCount) active app audio processes"
    }

    private var hasAppAudioDiagnostics: Bool {
        model.appDiscoveryIssue != nil || model.appControlError != nil || model.appPlaybackError != nil
    }

    private var liveDeviceInventory: some View {
        VStack(spacing: 0) {
            Divider().overlay(Color.primary.opacity(0.12))
            if model.managementDevices.isEmpty {
                Text("No live audio devices")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 12)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    if !model.outputDevices.isEmpty {
                        inventoryGroupLabel("OUTPUT")
                        ForEach(model.outputDevices, id: \.managementID) { device in
                            LiveDeviceRow(device: device, model: model)
                        }
                    }
                    if !model.inputDevices.isEmpty {
                        inventoryGroupLabel("INPUT")
                        ForEach(model.inputDevices, id: \.managementID) { device in
                            LiveDeviceRow(device: device, model: model)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
        }
        .background(Color.primary.opacity(0.035))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Live CoreAudio devices")
    }

    private func inventoryGroupLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 8, weight: .bold, design: .rounded))
            .tracking(0.9)
            .foregroundStyle(.tertiary)
            .padding(.top, 3)
            .padding(.leading, 5)
    }
}

private struct AudioControllerContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct AppAudioRow: View {
    let source: AppAudioSource
    @ObservedObject var model: AudioControllerModel
    let isKeyboardTarget: Bool

    private var enabled: Bool { model.controlledAppIDs.contains(source.id) }
    private var pending: Bool { model.pendingAppIDs.contains(source.id) }
    private var stopping: Bool { model.stoppingAppIDs.contains(source.id) }
    private var hasOutput: Bool { !source.processIDs.isEmpty }
    private var canAdjust: Bool { hasOutput && model.canControlAppVolume && enabled }
    private var volumeActionTitle: String {
        if stopping { return "Stopping…" }
        if pending { return "Cancel" }
        return model.canControlAppVolume ? "Enable" : "Unavailable"
    }

    var body: some View {
        HStack(spacing: 8) {
            if let action = source.playbackAction {
                playbackButton(action)
            } else {
                Image(systemName: hasOutput ? "pause.fill" : "play.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(source.name)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !hasOutput {
                    Text("Paused")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                } else if let reason = source.playbackUnavailableReason {
                    Text("Playback unavailable")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .help(reason)
                        .accessibilityHint(reason)
                }
            }
            .frame(minWidth: 85, maxWidth: .infinity, alignment: .leading)
            if canAdjust {
                Slider(value: Binding(
                    get: { model.appLevel(for: source) },
                    set: { model.setAppLevel($0, for: source) }
                ), in: 0...1)
                .tint(Color(red: 0.70, green: 0.31, blue: 0.71))
                .frame(width: 92)
                Text("\(Int((model.appLevel(for: source) * 100).rounded()))%")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .frame(width: 32, alignment: .trailing)
                Button { model.disableAppVolume(for: source) } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.plain)
                .help("Stop controlling \(source.name)")
                .accessibilityLabel("Stop controlling \(source.name)")
            } else if hasOutput {
                Button(volumeActionTitle) {
                    if pending {
                        model.disableAppVolume(for: source)
                    } else {
                        model.enableAppVolume(for: source)
                    }
                }
                    .font(.system(size: 10, weight: .medium))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(!model.canControlAppVolume || stopping)
                    .help(model.canControlAppVolume
                          ? (pending ? "Cancel app volume setup" : "macOS may request system audio access")
                          : model.appVolumeUnavailableReason)
                    .accessibilityHint(model.canControlAppVolume
                                       ? (pending ? "Cancel app volume setup" : "May request system audio access")
                                       : model.appVolumeUnavailableReason)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            if isKeyboardTarget {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(Color.accentColor.opacity(0.75), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
    }

    private func playbackButton(_ action: AppAudioPlaybackAction) -> some View {
        let symbol: String
        let help: String
        switch action {
        case .pause:
            symbol = "pause.fill"
            help = "Pause \(source.name)"
        case .resume:
            symbol = "play.fill"
            help = "Resume \(source.name)"
        case .allow:
            symbol = "lock.open"
            help = "Request Automation access for Music playback"
        case .automationSettings:
            symbol = "gearshape"
            help = "Open Automation settings for Music"
        case .busy:
            symbol = "ellipsis"
            help = "Waiting for Music to report its playback state"
        }
        return Button { model.performPlaybackAction(for: source) } label: {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .disabled(action == .busy)
            .help(help)
            .accessibilityLabel(help)
    }
}

private struct LiveDeviceRow: View {
    let device: AudioDevice
    @ObservedObject var model: AudioControllerModel

    private var directionName: String { device.direction == .input ? "Input" : "Output" }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: device.displaySymbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 17)
            Text(device.name)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(directionName)
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 37, alignment: .leading)
            Spacer(minLength: 2)

            Button { model.toggleVisibility(of: device) } label: {
                Image(systemName: model.isHidden(device) ? "eye.slash" : "eye")
                    .font(.system(size: 11))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(model.isHidden(device) ? .tertiary : .secondary)
            .help(model.isHidden(device) ? "Show this device in its tab" : "Hide this device from its tab")
            .accessibilityLabel("\(model.isHidden(device) ? "Show" : "Hide") \(directionName) \(device.name)")

            Button { model.togglePin(of: device) } label: {
                Image(systemName: model.isPinned(device) ? "pin.fill" : "pin")
                    .font(.system(size: 11))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(model.isPinned(device) ? Color.accentColor : Color.secondary)
            .help(model.isPinned(device) ? "Unpin this device" : "Pin this device to the top")
            .accessibilityLabel("\(model.isPinned(device) ? "Unpin" : "Pin") \(directionName) \(device.name)")
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
    }
}

private struct DeviceRow: View {
    let device: AudioDevice
    @ObservedObject var model: AudioControllerModel
    let isKeyboardTarget: Bool

    private var current: AudioDevice {
        model.visibleDevices.first(where: { $0.id == device.id }) ?? device
    }

    var body: some View {
        HStack(spacing: 10) {
            Button {
                if current.canBeDefault && !current.isDefault { model.select(current) }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: current.displaySymbol)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(current.accent == .gray ? Color.primary.opacity(0.82) : .white)
                        .frame(width: 38, height: 38)
                        .background {
                            Circle().fill(current.isDefault ? current.accent : Color.primary.opacity(0.11))
                        }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(current.name)
                            .font(.system(size: 13, weight: current.isDefault ? .semibold : .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if current.isDefault {
                            Text("CURRENT DEVICE")
                                .font(.system(size: 8, weight: .bold, design: .rounded))
                                .tracking(0.8)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(minWidth: 116, maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!current.canBeDefault)
            .accessibilityLabel(current.name)
            .accessibilityHint("Select as the system device")
            .accessibilityAddTraits(current.isDefault ? .isSelected : [])

            if model.section == .output {
                Button { model.toggleMute(for: current) } label: {
                    Image(systemName: current.isMuted == true ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(current.isMuted == true ? Color.accentColor : Color.secondary)
                        .frame(width: 22, height: 30)
                }
                .buttonStyle(.plain)
                .disabled(!current.canSetMute)
                .help(current.isMuted == true ? "Unmute device" : "Mute device")
            } else {
                Image(systemName: "mic.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 30)
            }

            if let level = current.level {
                Slider(value: Binding(
                    get: { current.level ?? level },
                    set: { model.setLevel($0, for: current) }
                ), in: 0...1)
                .tint(Color(red: 0.70, green: 0.31, blue: 0.71))
                .frame(minWidth: 76, maxWidth: 132)
                .disabled(!current.supportsLevelControl)
                Text("\(Int((level * 100).rounded()))%")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 36, alignment: .trailing)
            } else {
                Text("Not supported")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(width: 112, alignment: .trailing)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(current.isDefault ? Color.primary.opacity(0.045) : .clear)
        }
        .overlay {
            if isKeyboardTarget {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(Color.accentColor.opacity(0.75), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .opacity(current.canBeDefault ? 1 : 0.76)
        .accessibilityElement(children: .contain)
    }
}

private struct SettingsPanel: View {
    @ObservedObject var model: AudioControllerModel
    @ObservedObject var shortcut: PopoverShortcut

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button {
                    shortcut.cancelRecording()
                    model.showingSettings = false
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                Spacer()
                Text("Settings")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
            }
            .padding(.horizontal, 14)
            .padding(.top, 13)
            .padding(.bottom, 13)

            Divider().overlay(Color.primary.opacity(0.12))

            VStack(spacing: 0) {
                launchAtLoginRow
            }
            .padding(.horizontal, 14)

            Divider().overlay(Color.primary.opacity(0.12))
                .padding(.top, 3)

            VStack(alignment: .leading, spacing: 8) {
                Text("KEYBOARD SHORTCUTS")
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .tracking(1)
                    .foregroundStyle(.tertiary)
                shortcutRow
                if let error = shortcut.error {
                    Text(error).font(.system(size: 10)).foregroundStyle(.orange)
                }
            }
            .padding(14)

            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(installedVersion)
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
        }
        .onAppear { model.refreshLaunchAtLogin() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshLaunchAtLogin()
        }
    }

    private var launchAtLoginRow: some View {
        let status = model.launchAtLoginStatus
        let awaitsApproval = status == .requiresApproval
        return VStack(alignment: .leading, spacing: 5) {
            settingToggle(
                "Launch at Login",
                detail: awaitsApproval ? "Approval required in System Settings" : "Start AudioController when you sign in",
                isOn: Binding(
                    get: {
                        let current = model.launchAtLoginStatus
                        return current.isEnabled || current == .requiresApproval
                    },
                    set: { model.setLaunchAtLogin($0) }
                )
            )
            if awaitsApproval {
                Button("Open Login Items") { model.openLoginItemsSettings() }
                    .controlSize(.small)
                    .padding(.bottom, 8)
            }
            if let error = model.launchAtLoginError {
                Text(error)
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .padding(.bottom, 8)
            }
        }
    }

    private var installedVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "Unknown"
        let build = info["CFBundleVersion"] as? String ?? "Unknown"
        return "Version \(version) · Build \(build)"
    }

    private func settingToggle(_ title: String, detail: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(detail).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.mini)
        }
        .padding(.vertical, 9)
    }

    private var shortcutRow: some View {
        HStack {
            Text("Open / close popover").font(.system(size: 11)).foregroundStyle(.secondary)
            Spacer()
            Button {
                if shortcut.isRecording {
                    shortcut.cancelRecording()
                } else {
                    shortcut.beginRecording()
                }
            } label: {
                VStack(alignment: .trailing, spacing: 3) {
                    Text(shortcut.isRecording ? "Press shortcut…" : shortcut.label)
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                }
                .overlay(alignment: .trailing) {
                    if !shortcut.isRecording {
                        Image(systemName: "pencil")
                            .font(.system(size: 8, weight: .medium))
                            .foregroundStyle(.secondary)
                            .offset(x: 13)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.trailing, shortcut.isRecording ? 0 : 12)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(shortcut.isRecording ? "Press shortcut" : "\(shortcut.label), click to change")
            .accessibilityHint(shortcut.isRecording ? "Press a key combination or Escape to cancel" : "Record a new keyboard shortcut")
        }
    }
}
