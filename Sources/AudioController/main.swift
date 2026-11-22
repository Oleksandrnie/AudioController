import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

@main
struct AudioControllerApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let controller = PopoverController()
        app.delegate = controller
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(controller) { app.run() }
    }
}

@MainActor
private final class PopoverController: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model = AudioControllerModel()
    private let shortcut = PopoverShortcut()
    private let popover = NSPopover()
    private var item: NSStatusItem?
    private var outputDeviceObservation: AnyCancellable?
    private var monitor: Any?
    private var activePopoverPresentationID: UUID?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.item = item
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        outputDeviceObservation = model.$outputDevices.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateStatusIcon() }
        }
        popover.behavior = .transient
        popover.delegate = self
        shortcut.install { [weak self] in self?.togglePopover() }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.handleKey(event) == true }
            return handled ? nil : event
        }
    }

    private func updateStatusIcon() {
        guard let button = item?.button else { return }
        let activeOutput = model.outputDevices.first(where: \.isDefault)
        let symbol: String
        let description: String
        if let activeOutput {
            symbol = activeOutput.symbol == "laptopcomputer.speaker" ? "play.circle.fill" : activeOutput.displaySymbol
            description = "Audio Controller · Output: \(activeOutput.name)"
        } else {
            symbol = "speaker.slash.fill"
            description = "Audio Controller · No output device"
        }
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        button.image?.isTemplate = true
        button.toolTip = description
    }

    @objc private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = item?.button {
            model.showingSettings = false
            model.refreshDevices()
            model.prepareKeyboardNavigation()
            let visibleFrame = (button.window?.screen ?? NSScreen.main)?.visibleFrame ?? .zero
            let anchorInWindow = button.convert(button.bounds, to: nil)
            let anchorInScreen = button.window?.convertToScreen(anchorInWindow) ?? .zero
            let availableBelowAnchor = anchorInScreen.minY - visibleFrame.minY - 24
            let maximumHeight = availableBelowAnchor.isFinite ? max(1, availableBelowAnchor) : 1
            let presentationID = UUID()
            activePopoverPresentationID = presentationID
            popover.contentViewController = NSHostingController(
                rootView: AudioControllerView(
                    model: model,
                    shortcut: shortcut,
                    maximumHeight: maximumHeight,
                    onContentHeightChange: { [weak self] height in
                        DispatchQueue.main.async { [weak self] in
                            guard let self,
                                  self.popover.isShown,
                                  self.activePopoverPresentationID == presentationID else { return }
                            self.popover.contentSize = NSSize(width: 390, height: height)
                        }
                    }
                )
                    .onExitCommand { [weak self] in self?.dismissOrCancelRecording() }
                    .frame(width: 390)
                    .preferredColorScheme(.dark)
            )
            popover.contentSize = NSSize(width: 390, height: min(440, maximumHeight))
            NSApp.activate()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.popover.isShown,
                      self.activePopoverPresentationID == presentationID,
                      let hostView = self.popover.contentViewController?.view,
                      let window = hostView.window else { return }
                NSApp.activate()
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(hostView)
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        activePopoverPresentationID = nil
        shortcut.cancelRecording()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        shortcut.uninstall()
        model.shutdown()
    }

    private func dismissOrCancelRecording() {
        guard popover.isShown else { return }
        if shortcut.isRecording {
            shortcut.cancelRecording()
        } else {
            popover.close()
        }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard popover.isShown else { return false }

        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if Int(event.keyCode) == kVK_Escape && modifiers.isEmpty {
            if !event.isARepeat { dismissOrCancelRecording() }
            return true
        }
        if shortcut.isRecording {
            if !event.isARepeat { shortcut.record(event) }
            return true
        }
        let sectionModifiers = event.modifierFlags.intersection([.command, .option, .control])
        if !model.showingSettings, Int(event.keyCode) == kVK_Tab, sectionModifiers.isEmpty {
            if !event.isARepeat {
                model.section = model.section == .output ? .input : .output
                model.requestDeviceListFocus()
            }
            return true
        }
        return false
    }
}
