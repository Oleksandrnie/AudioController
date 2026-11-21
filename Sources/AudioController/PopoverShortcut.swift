import AppKit
import Carbon.HIToolbox

@MainActor
final class PopoverShortcut: ObservableObject {
    private struct Binding: Codable {
        let keyCode: UInt32
        let modifiers: UInt32
        let label: String
    }

    private static let storageKey = "popoverShortcut"
    private static let defaultBinding = Binding(
        keyCode: UInt32(kVK_F10), modifiers: UInt32(controlKey | kEventKeyModifierFnMask), label: "Fn ⌃F10"
    )
    private static let functionKeys = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    ]
    private var binding = defaultBinding
    private var hotKey: EventHotKeyRef?
    private var activeID: UInt32 = 1
    private var currentRegistrationError: String?
    private var handler: EventHandlerRef?
    private var action: (() -> Void)?

    @Published private(set) var label = PopoverShortcut.defaultBinding.label
    @Published private(set) var isRecording = false
    @Published private(set) var error: String?

    func install(action: @escaping () -> Void) {
        self.action = action
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode(Binding.self, from: data) {
            binding = saved
            label = saved.label
        }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr, id.signature == 0x41754374 else { return OSStatus(eventNotHandledErr) }
            let hotKeyID = id.id
            return MainActor.assumeIsolated {
                let shortcut = Unmanaged<PopoverShortcut>.fromOpaque(context).takeUnretainedValue()
                guard hotKeyID == shortcut.activeID else { return OSStatus(eventNotHandledErr) }
                if shortcut.binding.modifiers & UInt32(kEventKeyModifierFnMask) != 0,
                   PopoverShortcut.functionKeys.contains(Int(shortcut.binding.keyCode)),
                   !PopoverShortcut.isPhysicalFnDown {
                    // F-row events can carry the function flag even without a physical Fn press.
                    return OSStatus(noErr)
                }
                if shortcut.isRecording {
                    shortcut.cancelRecording()
                } else {
                    shortcut.action?()
                }
                return OSStatus(noErr)
            }
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else {
            error = "Could not start global shortcuts."
            return
        }
        let registration = register(binding, id: activeID)
        hotKey = registration.reference
        if hotKey == nil {
            currentRegistrationError = Self.registrationMessage(for: registration.status)
            error = currentRegistrationError
        }
    }

    func uninstall() {
        unregister()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }

    func beginRecording() {
        guard handler != nil else { return }
        error = nil
        isRecording = true
    }

    func cancelRecording() {
        guard isRecording else { return }
        isRecording = false
        error = currentRegistrationError
    }

    func record(_ event: NSEvent) {
        if Int(event.keyCode) == kVK_Escape {
            cancelRecording()
            return
        }
        let functionKeyIndex = Self.functionKeys.firstIndex(of: Int(event.keyCode))
        // AppKit sets the function flag on the F-row even if the Fn key is not held.
        let physicalFn = functionKeyIndex == nil ? event.modifierFlags.contains(.function) : Self.isPhysicalFnDown
        let modifiers: [(NSEvent.ModifierFlags, Int, String)] = [
            (.control, controlKey, "⌃"), (.option, optionKey, "⌥"),
            (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘"),
        ]
        let active = modifiers.filter { event.modifierFlags.contains($0.0) }
        let fnLabel = physicalFn ? "Fn " : ""
        let fnMask = physicalFn ? UInt32(kEventKeyModifierFnMask) : 0
        guard physicalFn || active.contains(where: { $0.0 != .shift }),
              let key = Self.keyLabel(for: event, functionKeyIndex: functionKeyIndex) else {
            error = "Press a modifier with a letter, number, symbol or function key."
            return
        }
        let candidate = Binding(keyCode: UInt32(event.keyCode),
                                modifiers: active.reduce(fnMask) { $0 | UInt32($1.1) },
                                label: fnLabel + active.map { $0.2 }.joined() + key)
        let nextID: UInt32 = activeID == 1 ? 2 : 1
        let registration = register(candidate, id: nextID)
        guard let replacement = registration.reference else {
            error = Self.registrationMessage(for: registration.status)
            return
        }
        unregister()
        hotKey = replacement
        activeID = nextID
        currentRegistrationError = nil
        binding = candidate
        label = candidate.label
        if let data = try? JSONEncoder().encode(candidate) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
        isRecording = false
        error = nil
    }

    private static var isPhysicalFnDown: Bool {
        CGEventSource.keyState(.hidSystemState, key: CGKeyCode(kVK_Function))
    }

    private static func keyLabel(for event: NSEvent, functionKeyIndex: Int?) -> String? {
        if let functionKeyIndex { return "F\(functionKeyIndex + 1)" }
        guard let key = event.charactersIgnoringModifiers, key.count == 1,
              let character = key.first, character.isLetter || character.isNumber ||
                character.isPunctuation || character.isSymbol || character == " ",
              key.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .privateUse }) else { return nil }
        return character == " " ? "Space" : key.uppercased()
    }

    private static func registrationMessage(for status: OSStatus) -> String {
        if status == OSStatus(eventHotKeyExistsErr) {
            return "This shortcut is already in use. Try another combination."
        }
        return "Could not register the global shortcut. Try another combination."
    }

    private func register(_ binding: Binding, id: UInt32) -> (reference: EventHotKeyRef?, status: OSStatus) {
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(
            binding.keyCode, binding.modifiers, EventHotKeyID(signature: 0x41754374, id: id),
            GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &reference
        )
        return (status == noErr ? reference : nil, status)
    }

    private func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
    }
}
