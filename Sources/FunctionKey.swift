import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Fn is a modifier. Observe only modifier transitions, and only while Fn is selected.
/// A change in the aggregate key-down count tells us about chords without reading keys.
@MainActor
struct FnInput {
    typealias Listener = (UInt16, NSEvent.ModifierFlags) -> Void
    var observe: (Bool, @escaping Listener) throws -> HotKeyRelease = { global, callback in
        let notify: (NSEvent) -> Void = { event in callback(event.keyCode, event.modifierFlags) }
        guard let local = NSEvent.addLocalMonitorForEvents(matching:.flagsChanged, handler:{ event in
            notify(event)
            return event
        }) else { throw Failure() }
        let remote = global ? NSEvent.addGlobalMonitorForEvents(matching:.flagsChanged, handler:notify) : nil
        if global && remote == nil {
            NSEvent.removeMonitor(local)
            throw Failure()
        }
        return {
            NSEvent.removeMonitor(local)
            if let remote { NSEvent.removeMonitor(remote) }
        }
    }
    var keyCount: () -> UInt32 = {
        CGEventSource.counterForEventType(.combinedSessionState,eventType:.keyDown)
    }
    var isPressed: () -> Bool = {
        CGEventSource.flagsState(.combinedSessionState).contains(.maskSecondaryFn)
    }
    var isSafe: (Bool) -> Bool = { global in
        !IsSecureEventInputEnabled() && (global ? AXIsProcessTrusted() : NSApp.isActive)
    }
    private struct Failure: LocalizedError {
        var errorDescription: String? { "Не удалось подключить Fn. Проверь «Универсальный доступ» или выбери сочетание." }
    }
}

@MainActor
final class FunctionKey {
    enum Signal { case start, release, cancel }

    private let input: FnInput
    private let global: Bool
    private let send: (Signal) -> Void
    private var watch: Task<Void,Never>?
    private var baseline: UInt32?
    private var active = false
    private static let otherFlags: NSEvent.ModifierFlags = [.shift, .control, .option, .command]

    init(_ input: FnInput, global: Bool, send: @escaping (Signal) -> Void) {
        self.input = input
        self.global = global
        self.send = send
    }

    func install() throws -> HotKeyRelease {
        let remove = try input.observe(global) { [weak self] key, flags in
            self?.changed(key, flags)
        }
        return { [self] in
            remove()
            reset()
        }
    }

    func reset() {
        watch?.cancel()
        watch = nil
        baseline = nil
        active = false
    }

    private func end(_ signal: Signal) {
        let wasActive = active
        reset()
        if wasActive { send(signal) }
    }

    private var valid: Bool {
        baseline == input.keyCount() && input.isSafe(global)
    }

    private func changed(_ code: UInt16, _ flags: NSEvent.ModifierFlags) {
        // Arrows and the F row can carry .function even without the physical Fn key.
        guard code == UInt16(kVK_Function), flags.intersection(Self.otherFlags).isEmpty else {
            if baseline != nil { end(.cancel) }
            return
        }
        guard flags.contains(.function) else {
            if baseline != nil { end(valid ? .release : .cancel) }
            return
        }
        guard baseline == nil, input.isSafe(global) else { return }
        baseline = input.keyCount()
        watch = Task { [weak self] in
            // Ignore taps and let Fn+arrow / Fn+F-key chords reach the system.
            do { try await Task.sleep(for:.milliseconds(180)) } catch { return }
            guard !Task.isCancelled, self?.begin() == true else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for:.milliseconds(80)) } catch { return }
                guard !Task.isCancelled, self?.checkHold() == true else { return }
            }
        }
    }

    private func begin() -> Bool {
        guard valid, input.isPressed() else { reset(); return false }
        active = true
        send(.start)
        return true
    }

    private func checkHold() -> Bool {
        guard valid else { end(.cancel); return false }
        // A permission change, sleep or a swallowed flagsChanged event must not
        // leave the microphone running until the five-minute recording limit.
        guard input.isPressed() else { end(.release); return false }
        return true
    }
}
