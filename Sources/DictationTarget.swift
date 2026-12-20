import AppKit
import ApplicationServices
import Carbon.HIToolbox

enum Delivery: Equatable {
    case inserted, pasted, copied, moved, saved, protected
    var notice: String {
        switch self {
        case .inserted: return "Текст вставлен"
        case .pasted: return "Вставка через ⌘V · Текст в буфере"
        case .copied: return "Текст в буфере · Вставь через ⌘V"
        case .moved: return "Курсор переместился · Текст в буфере"
        case .saved: return "Текст доступен в разделе «Диктовка»"
        case .protected: return "Защищённое поле · Вставка отменена"
        }
    }
}

enum TargetCheck { case same, moved, absent, protected }
enum DirectWrite { case success, unavailable, uncertain }

/// Preserve a newer clipboard item and never paste into a different focus.
@MainActor
enum TextDelivery {
    static func send(check: () -> TargetCheck, direct: () -> DirectWrite,
                     copy: () -> Bool, paste: () -> Bool) -> Delivery {
        switch check() {
        case .protected: return .protected
        case .absent: return copy() ? .copied : .saved
        case .moved: return copy() ? .moved : .saved
        case .same: break
        }
        switch direct() {
        case .success: return .inserted
        // A timeout can also mean the application processed the write.
        case .uncertain: return .saved
        case .unavailable: break
        }
        let beforeCopy = check()
        guard beforeCopy != .protected else { return .protected }
        guard copy() else { return .saved }
        guard beforeCopy == .same, check() == .same else { return .moved }
        return paste() ? .pasted : .copied
    }
}

@MainActor
protocol DictationDestination {
    var protected: Bool { get }
    func deliver(_ text: String) -> Delivery
}

/// No AXValue or selected text is read from the document. Capture only the
/// focused object and the selection's numeric range, scoped to this utterance.
@MainActor
struct DictationTarget: DictationDestination {
    private enum Field {
        case native(NSTextView, NSRange, ObjectIdentifier?)
        case external(pid_t, AXUIElement, CFRange?)
        case none, secure
    }

    private let field: Field
    private let clipboardVersion: Int
    var protected: Bool { if case .secure = field { return true }; return false }

    init() {
        clipboardVersion = NSPasteboard.general.changeCount
        field = Self.focus()
    }

    private static func attribute(_ name: String, _ element: AXUIElement) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    private static func focus() -> Field {
        guard !IsSecureEventInputEnabled() else { return .secure }
        guard let app = NSWorkspace.shared.frontmostApplication else { return .none }
        let pid = app.processIdentifier
        if pid == ProcessInfo.processInfo.processIdentifier {
            guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isEditable else { return .none }
            if editor.delegate is NSSecureTextField { return .secure }
            // AppKit can reuse one field editor across multiple text fields.
            return .native(editor,editor.selectedRange(),editor.delegate.map(ObjectIdentifier.init))
        }
        guard AXIsProcessTrusted() else { return .none }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.18)
        guard let obj = attribute(kAXFocusedUIElementAttribute, application),
              CFGetTypeID(obj) == AXUIElementGetTypeID() else { return .none }
        let element = obj as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.18)
        let role = attribute(kAXRoleAttribute, element) as? String
        let subrole = attribute(kAXSubroleAttribute, element) as? String
        guard role != kAXSecureTextFieldSubrole, subrole != kAXSecureTextFieldSubrole,
              (attribute("AXProtectedContent",element) as? Bool) != true else { return .secure }
        guard let role, (attribute(kAXEnabledAttribute,element) as? Bool) != false else { return .none }
        var range: CFRange?
        if let value = attribute(kAXSelectedTextRangeAttribute, element), CFGetTypeID(value) == AXValueGetTypeID() {
            let selected = value as! AXValue
            var r = CFRange()
            if AXValueGetType(selected) == .cfRange, AXValueGetValue(selected,.cfRange,&r) { range = r }
        }
        let textRole = [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole, "AXSearchField"].contains(role)
        let editable = attribute("AXEditable",element) as? Bool
        guard editable != false, textRole || editable == true || (range != nil && canSetText(element)) else { return .none }
        return .external(pid,element,range)
    }

    private static func canSetText(_ element: AXUIElement) -> Bool {
        var writable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element,kAXSelectedTextAttribute as CFString,&writable) == .success
            && writable.boolValue
    }

    private func check() -> TargetCheck {
        let now = Self.focus()
        switch (field,now) {
        case (.secure,_), (_,.secure): return .protected
        case (.none,_): return .absent
        case let (.native(a,x,first),.native(b,y,second)):
            return a === b && first == second && x == y ? .same : .moved
        case let (.external(pid,a,x),.external(other,b,y)):
            guard pid == other, CFEqual(a,b), x?.location == y?.location,
                  x?.length == y?.length else { return .moved }
            return .same
        default: return .moved
        }
    }

    private func direct(_ text: String) -> DirectWrite {
        switch field {
        case let .native(editor,range,_):
            editor.insertText(text,replacementRange:range)
            return .success
        case let .external(_,element,_):
            guard Self.canSetText(element) else { return .unavailable }
            let result = AXUIElementSetAttributeValue(element,kAXSelectedTextAttribute as CFString,text as CFString)
            if result == .success { return .success }
            if result == .cannotComplete { return .uncertain }
            return .unavailable
        default: return .unavailable
        }
    }

    /// Keep a local copy for applications that implement paste but not AXSelectedText.
    /// No reading or retaining the old clipboard, no return/submit event.
    static func copy(_ text: String, to board: NSPasteboard = .general) -> Bool {
        board.prepareForNewContents(with:.currentHostOnly)
        return board.setString(text, forType:.string)
    }

    func deliver(_ text: String) -> Delivery {
        let board = NSPasteboard.general
        var token: Int?
        return TextDelivery.send(check:check, direct:{ direct(text) }, copy:{
            guard board.changeCount == clipboardVersion, Self.copy(text) else { return false }
            token = board.changeCount
            return true
        }, paste:{
            guard case let .external(pid,_,_) = field, AXIsProcessTrusted(),
                  let source = CGEventSource(stateID:.privateState),
                  let down = CGEvent(keyboardEventSource:source,virtualKey:CGKeyCode(kVK_ANSI_V),keyDown:true),
                  let up = CGEvent(keyboardEventSource:source,virtualKey:CGKeyCode(kVK_ANSI_V),keyDown:false),
                  !IsSecureEventInputEnabled(), board.changeCount == token,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.postToPid(pid)
            up.postToPid(pid)
            return true
        })
    }
}
