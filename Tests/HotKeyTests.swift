import Carbon.HIToolbox
import Foundation

enum HotKeyTests {
    /// An isolated stand-in for Carbon. Never reserves a shortcut or posts keyboard events.
    @MainActor private final class Keyboard {
        struct Key: Hashable {
            let code: UInt32
            let flags: UInt32
        }
        var callbacks: [Key: (Bool) -> Void] = [:]
        var conflicts = Set<Key>()
        var attempts = 0

        func bind(_ code: UInt32, _ flags: UInt32, _ callback: @escaping (Bool) -> Void) throws -> HotKeyRelease {
            let key = Key(code: code, flags: flags)
            attempts += 1
            if conflicts.contains(key) || callbacks[key] != nil { throw CocoaError(.featureUnsupported) }
            callbacks[key] = callback
            return { [weak self] in self?.callbacks[key] = nil }
        }
    }

    @MainActor static func run() throws {
        let keyboard = Keyboard()
        let space = Keyboard.Key(code: UInt32(kVK_Space), flags: UInt32(controlKey | shiftKey))
        let letter = Keyboard.Key(code: UInt32(kVK_ANSI_D), flags: UInt32(controlKey | optionKey))
        let esc = Keyboard.Key(code: UInt32(kVK_Escape), flags: 0)
        let modified = Keyboard.Key(code: UInt32(kVK_Escape), flags: space.flags)
        let enabled = [kHISymbolicHotKeyCode as String: NSNumber(value:space.code),
                       kHISymbolicHotKeyModifiers as String: NSNumber(value:space.flags),
                       kHISymbolicHotKeyEnabled as String: NSNumber(value:true)]
        var disabled = enabled
        disabled[kHISymbolicHotKeyEnabled as String] = NSNumber(value:false)
        precondition(VoiceShortcut.controlShiftSpace.conflicts(with:[enabled]))
        precondition(!VoiceShortcut.controlShiftSpace.conflicts(with:[disabled]))
        precondition(!VoiceShortcut.optionShiftSpace.conflicts(with:[enabled]))
        precondition(!VoiceShortcut.controlOptionD.conflicts(with:[enabled]))
        var edges = [Bool]()
        var cancellations = 0
        do {
            var input = FnInput()
            input.observe = { _,_ in preconditionFailure("Fn should not bind via Carbon") }
            let hotkey = DictationHotKey(bind: keyboard.bind, fn:input)
            try hotkey.register(.controlShiftSpace) { _ in preconditionFailure("Replaced callback") }
            try hotkey.register(.controlShiftSpace) { edges.append($0) }
            precondition(keyboard.attempts == 1)
            let send = keyboard.callbacks[space]!
            [false, true, true, true, false, false].forEach(send)
            precondition(edges == [true, false])

            keyboard.conflicts.insert(letter)
            do {
                try hotkey.register(.controlOptionD) { _ in preconditionFailure("Conflict") }
                preconditionFailure("Expected a registration error.")
            } catch { precondition(keyboard.callbacks.count == 1) }
            send(true)
            precondition(edges == [true, false, true])
            keyboard.conflicts.insert(esc)
            precondition(!hotkey.setEscape { cancellations += 1 })
            keyboard.conflicts.remove(esc)
            precondition(hotkey.setEscape { cancellations += 1 })
            keyboard.callbacks[modified]?(true)
            keyboard.callbacks[esc]?(true)
            keyboard.callbacks[esc]?(false)
            precondition(cancellations == 1)
            hotkey.setEscape(nil)
            precondition(keyboard.callbacks.count == 1)
            send(false)

            keyboard.conflicts.removeAll()
            try hotkey.register(.controlOptionD) { edges.append($0) }
            send(true) // late event belonging to the former registration
            precondition(keyboard.callbacks.count == 1 && edges.count == 4)
            keyboard.callbacks[letter]?(true)
            keyboard.callbacks[letter]?(false)
            precondition(edges == [true, false, true, false, true, false])
            hotkey.unregister()
            hotkey.unregister()
            precondition(keyboard.callbacks.isEmpty)
            for shortcut in VoiceShortcut.allCases where shortcut != .fn {
                try hotkey.register(shortcut) { _ in }
                precondition(keyboard.callbacks.count == 1)
                precondition(!shortcut.label.isEmpty && !shortcut.accessibilityDescription.isEmpty)
            }
            precondition(hotkey.setEscape { cancellations += 1 })
        }
        precondition(keyboard.callbacks.isEmpty, "A registration outlived its owner")

        // A permission change must replace the local-only observer, not stack a second one.
        var registrations = [UUID:Bool]()
        var fn = FnInput()
        fn.observe = { global,_ in
            let id = UUID()
            registrations[id] = global
            return { registrations.removeValue(forKey:id) }
        }
        let keys = DictationHotKey(bind: keyboard.bind,fn:fn)
        try keys.register(.fn) { _ in }
        precondition(Array(registrations.values) == [false] && keyboard.callbacks.isEmpty)
        try keys.register(.fn,global:true) { _ in }
        precondition(Array(registrations.values) == [true])
        precondition(keys.setEscape({}) && keyboard.callbacks.count == 1)
        keys.setEscape(nil)
        keyboard.conflicts.insert(space)
        do {
            try keys.register(.controlShiftSpace) { _ in }
            preconditionFailure("An occupied shortcut should leave Fn selected")
        } catch { precondition(Array(registrations.values) == [true]) }
        try keys.register(.fn,global:false) { _ in }
        precondition(Array(registrations.values) == [false])
        keys.unregister()
        precondition(registrations.isEmpty && keyboard.callbacks.isEmpty)
    }
}
