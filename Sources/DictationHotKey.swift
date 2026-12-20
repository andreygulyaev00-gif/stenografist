import Carbon.HIToolbox
import Foundation

typealias HotKeyRelease = @MainActor @Sendable () -> Void

enum VoiceShortcut: String, CaseIterable {
    case fn, controlShiftSpace, optionShiftSpace, controlOptionD, commandShiftPeriod

    var label: String {
        switch self {
        case .fn: return "Fn (глобус)"
        case .controlShiftSpace: return "⌃⇧Пробел"
        case .optionShiftSpace: return "⌥⇧Пробел"
        case .controlOptionD: return "⌃⌥D"
        case .commandShiftPeriod: return "⇧⌘."
        }
    }

    var accessibilityDescription: String {
        switch self {
        case .fn: return "Fn, клавиша с глобусом"
        case .controlShiftSpace: return "Control, Shift и пробел"
        case .optionShiftSpace: return "Option, Shift и пробел"
        case .controlOptionD: return "Control, Option и D"
        case .commandShiftPeriod: return "Shift, Command и точка"
        }
    }

    // Carbon may accept a combination that macOS itself handles before an app sees it.
    func conflicts(with bindings: [[String:Any]]) -> Bool {
        bindings.contains {
            $0[kHISymbolicHotKeyEnabled as String] as? Bool == true
                && $0[kHISymbolicHotKeyCode as String] as? UInt32 == code
                && $0[kHISymbolicHotKeyModifiers as String] as? UInt32 == modifiers
        }
    }

    fileprivate var code: UInt32 {
        switch self {
        case .fn: return UInt32(kVK_Function)
        case .controlShiftSpace, .optionShiftSpace: return UInt32(kVK_Space)
        case .controlOptionD: return UInt32(kVK_ANSI_D)
        case .commandShiftPeriod: return UInt32(kVK_ANSI_Period)
        }
    }

    fileprivate var modifiers: UInt32 {
        switch self {
        case .fn: return 0
        case .controlShiftSpace: return UInt32(controlKey | shiftKey)
        case .optionShiftSpace: return UInt32(optionKey | shiftKey)
        case .controlOptionD: return UInt32(controlKey | optionKey)
        case .commandShiftPeriod: return UInt32(cmdKey | shiftKey)
        }
    }
}

private struct HotKeyFailure: LocalizedError {
    let status: OSStatus
    var errorDescription: String? {
        if status == eventHotKeyExistsErr { return "Сочетание уже занято. Выбери другое." }
        return "Не удалось назначить сочетание клавиш. Код macOS \(status). Попробуй другое сочетание."
    }
}

/// Carbon handles the four combinations and temporary Escape binding.
@MainActor
private enum CarbonKeys {
    private static let signature: OSType = 0x53744772 // StGr
    private static var nextID: UInt32 = 0
    private static var handler: EventHandlerRef?
    private static var handlers: [UInt32: (Bool) -> Void] = [:]

    private static func install(_ target: EventTargetRef) throws {
        guard handler == nil else { return }
        var events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let status = InstallEventHandler(target, { _, event, _ in
            let skip = OSStatus(eventNotHandledErr)
            guard let event else { return skip }
            var key = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &key)
            guard result == noErr else { return skip }
            let pressed = GetEventKind(event) == kEventHotKeyPressed
            return MainActor.assumeIsolated {
                guard key.signature == CarbonKeys.signature, let callback = CarbonKeys.handlers[key.id] else { return skip }
                callback(pressed)
                return noErr
            }
        }, events.count, &events, nil, &handler)
        guard status == noErr else { throw HotKeyFailure(status: status) }
    }

    private static func removeIdleHandler() {
        if handlers.isEmpty, let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
    }

    static func bind(_ code: UInt32, _ flags: UInt32, _ callback: @escaping (Bool) -> Void) throws -> HotKeyRelease {
        guard let target = GetApplicationEventTarget() else { throw HotKeyFailure(status: OSStatus(paramErr)) }
        try install(target)
        nextID &+= 1
        let key = EventHotKeyID(signature: signature, id: nextID)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(code, flags, key, target, OptionBits(kEventHotKeyExclusive), &ref)
        guard status == noErr, let ref else {
            removeIdleHandler()
            throw HotKeyFailure(status: status)
        }
        handlers[key.id] = callback
        return {
            guard handlers.removeValue(forKey: key.id) != nil else { return }
            UnregisterEventHotKey(ref)
            removeIdleHandler()
        }
    }
}

@MainActor
final class DictationHotKey {
    typealias Bind = (UInt32, UInt32, @escaping (Bool) -> Void) throws -> HotKeyRelease
    private let bind: Bind
    private let fn: FnInput
    private var functionKey: FunctionKey?
    private var globalFn = false
    private var registered: VoiceShortcut?
    private var release: HotKeyRelease?
    private var changed: ((Bool) -> Void)?
    private var interrupted: (() -> Void)?
    private var isDown = false
    private var escapeReleases: [HotKeyRelease] = []
    private var cancel: (() -> Void)?

    init() {
        fn = FnInput()
        bind = { code, flags, callback in
            // Check the system map only when selecting a shortcut, never on a key press.
            if let shortcut = VoiceShortcut.allCases.first(where: { $0.code == code && $0.modifiers == flags }) {
                var raw: Unmanaged<CFArray>?
                if CopySymbolicHotKeys(&raw) == noErr,
                   let bindings = raw?.takeRetainedValue() as? [[String:Any]],
                   shortcut.conflicts(with: bindings) {
                    throw HotKeyFailure(status: OSStatus(eventHotKeyExistsErr))
                }
            }
            return try CarbonKeys.bind(code, flags, callback)
        }
    }
    init(bind: @escaping Bind, fn: FnInput) {
        self.bind = bind
        self.fn = fn
    }

    func register(_ shortcut: VoiceShortcut, global: Bool = false,
                  interrupted: @escaping () -> Void = {}, changed: @escaping (Bool) -> Void) throws {
        if shortcut != registered || (shortcut == .fn && global != globalFn) {
            // Reserve the new combination first. A conflict leaves the previous binding intact.
            let edge: (Bool) -> Void = { [weak self] down in
                guard let self, self.registered == shortcut, self.isDown != down else { return }
                self.isDown = down
                self.changed?(down)
            }
            let remove: HotKeyRelease
            var monitor: FunctionKey?
            if shortcut == .fn {
                let key = FunctionKey(fn,global:global) { [weak self] signal in
                    switch signal {
                    case .start: edge(true)
                    case .release: edge(false)
                    case .cancel:
                        guard let self, self.registered == .fn, self.isDown else { return }
                        self.isDown = false
                        self.interrupted?()
                    }
                }
                remove = try key.install()
                monitor = key
            } else {
                remove = try bind(shortcut.code, shortcut.modifiers, edge)
            }
            unregister()
            registered = shortcut
            release = remove
            functionKey = monitor
            globalFn = global
        }
        self.interrupted = interrupted
        self.changed = changed
    }

    func resetHold() {
        isDown = false
        functionKey?.reset()
    }

    @discardableResult
    func setEscape(_ cancel: (() -> Void)?) -> Bool {
        guard let cancel else {
            self.cancel = nil
            escapeReleases.forEach { $0() }
            escapeReleases.removeAll()
            return true
        }
        if escapeReleases.isEmpty {
            let press: (Bool) -> Void = { [weak self] down in
                guard down, let self else { return }
                let callback = self.cancel
                self.cancel = nil // one cancellation per dictation, even on key repeat
                callback?()
            }
            let esc = UInt32(kVK_Escape)
            guard let release = try? bind(esc, 0, press) else { return false }
            escapeReleases.append(release)
            // While holding the dictation keys the same modifiers may also be down for Esc.
            if let registered, registered != .fn, let modified = try? bind(esc, registered.modifiers, press) {
                escapeReleases.append(modified)
            }
        }
        self.cancel = cancel
        return true
    }

    func unregister() {
        setEscape(nil)
        release?()
        release = nil
        registered = nil
        functionKey = nil
        interrupted = nil
        isDown = false
        changed = nil
    }

    deinit {
        let releases = escapeReleases + [release].compactMap { $0 }
        if Thread.isMainThread { MainActor.assumeIsolated { releases.forEach { $0() } } }
        else { DispatchQueue.main.async { releases.forEach { $0() } } }
    }
}
