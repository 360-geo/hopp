import AppKit
import Carbon.HIToolbox

/// System-wide shortcuts ("Cmd+Shift+A"), through Carbon's hot keys, which
/// need no accessibility permission. Registered only during calls, as before.
@MainActor
final class HotKeys {
    private var registered: [EventHotKeyRef] = []
    private var actions: [UInt32: () -> Void] = [:]
    private var handler: EventHandlerRef?

    init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return noErr }
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let hotKeys = Unmanaged<HotKeys>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { hotKeys.actions[id.id]?() }
            return noErr
        }, 1, &spec, me, &handler)
    }

    /// Replaces the shortcuts with these; ones that don't parse are skipped.
    func register(_ shortcuts: [(String, () -> Void)]) {
        unregisterAll()
        for (index, (text, action)) in shortcuts.enumerated() {
            guard let (code, modifiers) = Self.parse(text) else { continue }
            let id = EventHotKeyID(signature: OSType(0x48_4F_50_50), id: UInt32(index + 1)) // "HOPP"
            var ref: EventHotKeyRef?
            if RegisterEventHotKey(code, modifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                registered.append(ref)
                actions[id.id] = action
            }
        }
    }

    func unregisterAll() {
        registered.forEach { UnregisterEventHotKey($0) }
        registered = []
        actions = [:]
    }

    /// "Cmd+Shift+A" → the key code and Carbon modifiers.
    static func parse(_ text: String) -> (UInt32, UInt32)? {
        var modifiers: UInt32 = 0
        var key: String?
        for part in text.split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces).lowercased() }) {
            switch part {
            case "cmd", "command", "super", "meta", "commandorcontrol", "cmdorctrl": modifiers |= UInt32(cmdKey)
            case "shift": modifiers |= UInt32(shiftKey)
            case "alt", "option": modifiers |= UInt32(optionKey)
            case "ctrl", "control": modifiers |= UInt32(controlKey)
            default: key = part
            }
        }
        guard let key, let code = keyCodes[key] else { return nil }
        return (UInt32(code), modifiers)
    }

    /// A key press as a shortcut ("Cmd+Shift+A"), if it makes one: a key we
    /// know, with Cmd, Ctrl or Option (an F-key may go alone).
    static func describe(_ event: NSEvent) -> String? {
        guard let key = keyCodes.first(where: { $0.value == Int(event.keyCode) })?.key else { return nil }
        let flags = event.modifierFlags
        var parts: [String] = []
        if flags.contains(.control) { parts.append("Ctrl") }
        if flags.contains(.option) { parts.append("Alt") }
        if flags.contains(.shift) { parts.append("Shift") }
        if flags.contains(.command) { parts.append("Cmd") }
        let isFunctionKey = key.hasPrefix("f") && key.count > 1
        guard isFunctionKey || flags.contains(.command) || flags.contains(.control) || flags.contains(.option)
        else { return nil }
        parts.append(key.count == 1 ? key.uppercased() : key.capitalized)
        return parts.joined(separator: "+")
    }

    /// "Cmd+Shift+A" as the Mac writes it: ⇧⌘A.
    static func display(_ text: String) -> String {
        var symbols = ""
        var key = ""
        let parts = text.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        if parts.contains(where: { ["ctrl", "control"].contains($0) }) { symbols += "⌃" }
        if parts.contains(where: { ["alt", "option"].contains($0) }) { symbols += "⌥" }
        if parts.contains("shift") { symbols += "⇧" }
        if parts.contains(where: { ["cmd", "command", "super", "meta", "commandorcontrol", "cmdorctrl"].contains($0) }) {
            symbols += "⌘"
        }
        for part in parts where keyCodes[part] != nil {
            key = part.count == 1 ? part.uppercased() : part.capitalized
        }
        return symbols + key
    }

    private static let keyCodes: [String: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
        "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
        "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
        "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
        "y": kVK_ANSI_Y, "z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
        "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "space": kVK_Space, "escape": kVK_Escape, "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4,
        "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10,
        "f11": kVK_F11, "f12": kVK_F12,
    ]
}

/// Whether the user is away: no keyboard or mouse for five minutes.
enum IdleClock {
    static let limit: TimeInterval = 5 * 60

    static var secondsSinceInput: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }
}
