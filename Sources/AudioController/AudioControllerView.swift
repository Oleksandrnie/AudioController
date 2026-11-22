import SwiftUI

struct AudioControllerView: View {
    @ObservedObject var model: AudioControllerModel
    @ObservedObject var shortcut: PopoverShortcut
    let maximumHeight: CGFloat
    let onContentHeightChange: (CGFloat) -> Void
    @FocusState private var deviceListFocused: Bool
    @State private var deviceInventoryExpanded = false
    @State private var appAudioNoticesExpanded = false
    @State private var privacyPopoverPresented = false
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
                let issue = model.appControlError
                guard let issue, issue.offersPrivacySettings else { return }
                if let source = model.appSources.first(where: { $0.id == issue.sourceID }) {
                    model.selectAppAudioPermissionSource(source)
                }
                privacyPopoverPresented = true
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
            Button {
                privacyPopoverPresented.toggle()
            } label: {
                HandFingerprintSymbol(state: model.appAudioPermissionState)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("System Audio Recording privacy")
            .accessibilityLabel(privacyAccessibilityLabel)
            .accessibilityHint("Show permission status and privacy settings")
            .popover(isPresented: $privacyPopoverPresented, arrowEdge: .top) {
                privacyCard.frame(width: 310).padding(14)
                    .onExitCommand { privacyPopoverPresented = false }
            }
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

    private var cardPrivacyTint: Color {
        model.selectedAppAudioPermissionState == .needsSettings ? .orange :
            (model.selectedAppAudioPermissionState == .verified ? .green : .secondary)
    }
    private var privacyAccessibilityLabel: String {
        switch model.appAudioPermissionState {
        case .requestOnEnable: "No app audio capture active"
        case .requesting: "App audio capture starting"
        case .verified: "App audio capture active"
        case .needsSettings: "App audio capture needs System Settings"
        }
    }
    private var selectedPrivacySource: AppAudioSource? {
        model.appAudioPermissionSource
    }
    private var selectedPrivacySourceID: String? {
        selectedPrivacySource?.id ?? model.appAudioPermissionSourceID
    }
    private var selectedPrivacySourceIsControlled: Bool {
        guard let id = selectedPrivacySourceID else { return false }
        return model.controlledAppIDs.contains(id)
    }
    private var selectedPrivacySourceIsStopping: Bool {
        guard let id = selectedPrivacySourceID else { return false }
        return model.stoppingAppIDs.contains(id)
    }
    private var selectedPrivacySourceIsPending: Bool {
        guard let id = selectedPrivacySourceID else { return false }
        return model.pendingAppIDs.contains(id)
    }

    private func showPrivacyCard(for source: AppAudioSource) {
        model.selectAppAudioPermissionSource(source)
        privacyPopoverPresented = true
    }

    private var privacyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("System Audio Recording", systemImage: "hand.raised.fill")
                .font(.system(size: 13, weight: .semibold))
            if selectedPrivacySourceIsStopping, let sourceName = selectedPrivacySource?.name ?? model.appAudioPermissionSourceName {
                Text("Stopping separate volume control for \(sourceName).")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if selectedPrivacySourceIsControlled, let sourceName = selectedPrivacySource?.name ?? model.appAudioPermissionSourceName {
                Text("Separate volume control is active for \(sourceName).")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let source = selectedPrivacySource {
                Text("Enable separate volume control for \(source.name)? This will start controlling its audio. System Audio Recording access is required; the microphone is not accessed.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let sourceName = model.appAudioPermissionSourceName {
                Text("\(sourceName) is no longer in the active app audio list. Retry is available when that source returns. The microphone is not accessed.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Needed to control a selected app's volume. Choose Enable on an app row to continue. The microphone is not accessed.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Circle().fill(selectedPrivacySourceIsControlled ? .green : cardPrivacyTint).frame(width: 7, height: 7)
                Text(privacyStateDescription).font(.system(size: 11, weight: .medium))
            }
            HStack {
                if !selectedPrivacySourceIsControlled && !selectedPrivacySourceIsStopping {
                    Button(model.selectedAppAudioPermissionState == .needsSettings ? "Retry" : "Request") {
                        if let source = selectedPrivacySource { model.requestSystemAudioPermission(for: source) }
                    }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .disabled(selectedPrivacySource == nil || !model.canControlAppVolume || selectedPrivacySourceIsPending)
                    .help(model.canControlAppVolume ? "Start controlling this app's audio" : model.appVolumeUnavailableReason)
                }
                Button("Open System Settings") { model.openAudioPrivacySettings() }
                    .buttonStyle(.bordered).controlSize(.small)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("System Audio Recording permission")
    }
    private var privacyStateDescription: String {
        if selectedPrivacySourceIsStopping { return "Stopping capture…" }
        if selectedPrivacySourceIsControlled { return "Capture active" }
        if selectedPrivacySourceIsPending { return "Starting capture…" }
        if selectedPrivacySource == nil && model.appAudioPermissionSourceName == nil {
            return "Choose an app to request access"
        }
        return switch model.selectedAppAudioPermissionState {
        case .requestOnEnable: "Ready to request"
        case .requesting: "Starting capture…"
        case .verified: "Capture active"
        case .needsSettings: "Action needed in System Settings"
        }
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
                    showPrivacyCard(for: source)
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
                                    isKeyboardTarget: deviceListFocused && model.keyboardAppID == source.id,
                                    onRequestPermission: { showPrivacyCard(for: source) })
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
    let onRequestPermission: () -> Void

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
            Image(systemName: "app.fill")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 24)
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
            if let action = source.playbackAction {
                playbackButton(action)
            }
            if canAdjust {
                Slider(value: Binding(
                    get: { model.appLevel(for: source) },
                    set: { model.setAppLevel($0, for: source) }
                ), in: 0...1)
                .tint(Color(red: 0.70, green: 0.31, blue: 0.71))
                .frame(width: source.playbackAction == nil ? 110 : 92)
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
                        onRequestPermission()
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
        let title: String
        let help: String
        switch action {
        case .pause:
            title = "Pause"
            help = "Pause \(source.name)"
        case .resume:
            title = "Play"
            help = "Resume \(source.name)"
        case .allow:
            title = "Allow"
            help = "Request Automation access for Music playback"
        case .automationSettings:
            title = "Automation"
            help = "Open Automation settings for Music"
        case .busy:
            title = "Waiting…"
            help = "Waiting for Music to report its playback state"
        }
        return Button(title) { model.performPlaybackAction(for: source) }
            .font(.system(size: 10, weight: .medium))
            .buttonStyle(.bordered)
            .controlSize(.mini)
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
                    if !shortcut.isRecording {
                        Label("Click to change", systemImage: "pencil")
                            .font(.system(size: 8, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(shortcut.isRecording ? "Press shortcut" : "\(shortcut.label), click to change")
            .accessibilityHint(shortcut.isRecording ? "Press a key combination or Escape to cancel" : "Record a new keyboard shortcut")
        }
    }
}

private struct HandFingerprintSymbol: View {
    let state: AppAudioPermissionState

    private var greenOpacity: Double {
        switch state {
        case .verified: 0.72
        case .needsSettings: 0.30
        case .requesting: 0.46
        case .requestOnEnable: 0.26
        }
    }

    private var orangeOpacity: Double {
        switch state {
        case .verified: 0.38
        case .needsSettings: 0.72
        case .requesting: 0.46
        case .requestOnEnable: 0.26
        }
    }

    var body: some View {
        ZStack {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(.secondary)
            Image(systemName: "touchid")
                .font(.system(size: 8, weight: .medium))
                .foregroundStyle(
                    LinearGradient(
                        colors: [
                            Color(red: 0.47, green: 0.75, blue: 0.58).opacity(greenOpacity),
                            Color(red: 0.91, green: 0.61, blue: 0.38).opacity(orangeOpacity)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .offset(y: 3)
        }
        .accessibilityHidden(true)
    }
}
