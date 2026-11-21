import SwiftUI

struct AudioControllerView: View {
    @ObservedObject var model: AudioControllerModel
    @ObservedObject var shortcut: PopoverShortcut
    @FocusState private var deviceListFocused: Bool
    private static let keypadEnter = KeyEquivalent("\u{3}")

    var body: some View {
        VStack(spacing: 0) {
            if model.showingSettings {
                SettingsPanel(model: model, shortcut: shortcut)
            } else {
                header
                sectionPicker
                deviceList
                footer
            }
        }
        .defaultFocus($deviceListFocused, true)
        .onChange(of: model.showingSettings) { _, showingSettings in
            if !showingSettings { deviceListFocused = true }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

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
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .focusable()
        .focused($deviceListFocused)
        .focusEffectDisabled()
        .accessibilityLabel("Audio devices")
        .accessibilityHint("Tab switches Input and Output. Shift-Tab leaves the device list.")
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
                if press.phase == .down { model.selectKeyboardDevice() }
            case .leftArrow: model.adjustKeyboardLevel(by: -0.05)
            case .rightArrow: model.adjustKeyboardLevel(by: 0.05)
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
                Label(model.errorMessage ?? "CoreAudio · \(model.deviceCount) live devices", systemImage: model.errorMessage == nil ? "waveform" : "exclamationmark.triangle")
                    .font(.system(size: 10))
                    .foregroundStyle(model.errorMessage == nil ? Color.secondary : Color.orange)
                    .lineLimit(1)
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
        }
        .padding(.top, 5)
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
                    Image(systemName: current.symbol)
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
                settingToggle("Launch at Login", detail: "Start AudioController when you sign in", isOn: $model.launchAtLogin)
                settingToggle("Remember device levels", detail: "Restore saved levels when possible", isOn: $model.rememberLevels)
                settingToggle("Keep selected microphone", detail: "Return to it when macOS changes input", isOn: $model.pinMicrophone)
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
                    Text("Settings integration is next")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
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
                Text(shortcut.isRecording ? "Press shortcut…" : shortcut.label)
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
        }
    }
}
