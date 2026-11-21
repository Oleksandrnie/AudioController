import AppKit
import Carbon.HIToolbox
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
    private var monitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.item = item
        item.button?.image = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: "Audio Controller")
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        popover.behavior = .transient
        popover.delegate = self
        shortcut.install { [weak self] in self?.togglePopover() }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.handleKey(event) == true }
            return handled ? nil : event
        }
    }

    @objc private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = item?.button {
            model.showingSettings = false
            model.refreshDevices()
            model.prepareKeyboardNavigation()
            popover.contentViewController = NSHostingController(
                rootView: AudioControllerView(model: model, shortcut: shortcut)
                    .frame(width: 390)
                    .preferredColorScheme(.dark)
            )
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate()
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        shortcut.cancelRecording()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        shortcut.uninstall()
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard popover.isShown, let window = popover.contentViewController?.view.window,
              event.window === window || (event.window == nil && window.isKeyWindow) else { return false }
        if shortcut.isRecording {
            if !event.isARepeat { shortcut.record(event) }
            return true
        }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard modifiers.isEmpty else { return false }
        if Int(event.keyCode) == kVK_Escape {
            popover.performClose(nil)
            return true
        }
        return false
    }
}
