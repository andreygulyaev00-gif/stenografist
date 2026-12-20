import AppKit
import Carbon.HIToolbox
import Foundation

@MainActor
enum VoiceTests {
    /// Simulate only the boundaries. The hotkey state, controller, audio segmentation
    /// and asynchronous drain run exactly as they do during an actual dictation.
    @MainActor private final class Devices: VoiceInput, DictationDestination {
        struct Key: Hashable {
            let code: UInt32
            let flags: UInt32
        }
        let escape = Key(code: UInt32(kVK_Escape), flags: 0)
        var callbacks = [Key: (Bool) -> Void]()
        var modifiers: ((UInt16, NSEvent.ModifierFlags) -> Void)?
        var fnHeld = false
        var safeInput = true
        var keysPressed: UInt32 = 0
        var microphone = true
        var protected = false
        var starts = 0
        var stops = 0
        var audio: ((Track, Data, Double) -> Void)?
        var delivered = [String]()

        func bind(_ code: UInt32, _ flags: UInt32, _ callback: @escaping (Bool) -> Void) throws -> HotKeyRelease {
            let key = Key(code: code, flags: flags)
            precondition(callbacks[key] == nil)
            callbacks[key] = callback
            return { [weak self] in self?.callbacks[key] = nil }
        }

        func key(_ down: Bool) {
            let keys = callbacks.filter { $0.key.code != escape.code }
            precondition(keys.count == 1)
            keys.first!.value(down)
        }

        func fn(_ down: Bool, with other: NSEvent.ModifierFlags = []) {
            guard let modifiers else { preconditionFailure("Нет наблюдателя Fn") }
            fnHeld = down
            modifiers(UInt16(kVK_Function), down ? other.union(.function) : other)
        }

        func start(call: Bool) async throws {
            precondition(!call && starts == stops)
            starts += 1
        }
        func stop() async {
            stops += 1
            precondition(starts == stops)
            audio = nil
        }
        func deliver(_ text: String) -> Delivery {
            if protected { return .protected }
            delivered.append(text)
            return .inserted
        }
    }

    private static func withVoice(recognize: @escaping (Data) throws -> String,
                                  test: (Studio, VoiceTyping, Devices) async throws -> Void) async throws {
        let name = "VoiceTests-" + UUID().uuidString
        let prefs = UserDefaults(suiteName: name)!
        defer { prefs.removePersistentDomain(forName: name) }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(name)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let studio = Studio(store: Archive(folder))
        let fake = Devices()
        var fn = FnInput()
        fn.observe = { _, callback in
            fake.modifiers = callback
            return { [weak fake] in fake?.modifiers = nil }
        }
        fn.keyCount = { fake.keysPressed }
        fn.isPressed = { fake.fnHeld }
        fn.isSafe = { _ in fake.safeInput }
        var devices = VoiceDevices()
        devices.preferences = prefs
        devices.keys = DictationHotKey(bind: fake.bind, fn: fn)
        devices.microphone = { fake.microphone ? .authorized : .denied }
        devices.accessibility = { false }
        devices.capture = { audio, _ in fake.audio = audio; return fake }
        devices.destination = { fake }
        devices.recognize = recognize
        let voice = VoiceTyping(devices: devices)
        voice.attach(studio, showHUD: false)
        precondition(!voice.enabled && fake.callbacks.isEmpty && fake.modifiers == nil)
        voice.setEnabled(true, request: false)
        precondition(voice.enabled && prefs.bool(forKey: "typingEnabled"))
        try await test(studio, voice, fake)
        precondition(!studio.busy && !voice.busy && fake.starts == fake.stops)
        precondition(studio.current == nil && studio.history.isEmpty)
        let files = try fm.contentsOfDirectory(atPath: folder.path)
        precondition(files.isEmpty, "Диктовка создала файлы в архиве")
        voice.setEnabled(false, request: false)
        precondition(fake.callbacks.isEmpty && fake.modifiers == nil && voice.lastText.isEmpty)
    }

    private static func wait(_ voice: VoiceTyping, _ phase: VoicePhase, seconds: Int = 5) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while voice.phase != phase {
            precondition(ContinuousClock.now < deadline, "Ожидание \(phase), сейчас \(voice.phase). \(voice.error ?? "")")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    static func run() async throws {
        delivery()
        try await functionKey()
        let first = Data(repeating: 12, count: 9_600)
        let second = Data(repeating: 25, count: 9_600)
        try await withVoice(recognize: { @Sendable wav in
            precondition(wav.prefix(44) == SpeechBridge.header(bytes: wav.count - 44, rate: 16_000))
            let pcm = wav.dropFirst(44)
            if pcm.starts(with: first) { return " Привет,\n " }
            precondition(pcm.starts(with: second))
            return "  это   тест!  "
        }) { studio, voice, fake in
            // A busy Studio, denied microphone or secure field must prevent capture.
            studio.phase = .live
            fake.key(true); fake.key(false)
            precondition(!voice.busy && voice.error != nil && studio.phase == .live)
            studio.phase = .idle
            fake.microphone = false
            fake.key(true); fake.key(false)
            precondition(!voice.microphoneGranted && !voice.busy)
            fake.microphone = true
            fake.protected = true
            fake.key(true); fake.key(false)
            precondition(!voice.busy && fake.audio == nil && fake.starts == 0 && voice.error != nil)
            fake.protected = false

            // Rebind before starting. Release in the same main actor turn, before start returns.
            voice.selectShortcut(.controlOptionD)
            precondition(fake.callbacks.count == 1 && fake.callbacks.keys.first?.code == UInt32(kVK_ANSI_D))
            fake.key(true)
            precondition(voice.phase == .connecting && studio.dictating)
            fake.key(false)
            try await wait(voice, .idle)
            precondition(fake.starts == 0 && fake.stops == 0 && fake.delivered.isEmpty && !studio.busy)
            fake.key(true)
            fake.callbacks[fake.escape]!(true)
            fake.key(false)
            try await wait(voice, .idle)
            precondition(fake.starts == 0 && fake.stops == 0 && fake.delivered.isEmpty && voice.error == nil)

            // Two phrases, with the last one pending until key-up. No interim delivery.
            fake.key(true)
            try await wait(voice, .recording)
            precondition(voice.escapeAvailable && studio.busy)
            voice.selectGesture(.toggle)
            voice.selectShortcut(.optionShiftSpace)
            precondition(voice.gesture == .hold && voice.shortcut == .controlOptionD)
            fake.audio?(.mic, first + Data(count: 16_000) + second, 0)
            let files = try FileManager.default.contentsOfDirectory(atPath: studio.store.root.path)
            precondition(files.isEmpty && fake.delivered.isEmpty)
            fake.key(false)
            precondition(voice.phase == .finishing && studio.busy)
            try await wait(voice, .idle)
            precondition(fake.delivered == ["Привет, это тест!"] && voice.lastText == fake.delivered[0])
            precondition(fake.callbacks.count == 1 && !studio.busy && voice.error == nil)

            // Toggle ignores release and keyboard repeat, then commits on the second press.
            voice.selectGesture(.toggle)
            fake.key(true); fake.key(true); fake.key(false)
            try await wait(voice, .recording)
            fake.audio?(.mic, second, 0)
            fake.key(true); fake.key(false)
            try await wait(voice, .idle)
            precondition(fake.delivered == ["Привет, это тест!", "это тест!"])
            voice.clearText()

            // Escape while recording and cancellation after release both suppress insertion.
            voice.selectGesture(.hold)
            fake.key(true)
            try await wait(voice, .recording)
            fake.audio?(.mic, first, 0)
            fake.callbacks[fake.escape]!(true)
            precondition(voice.phase == .finishing)
            fake.key(false)
            try await wait(voice, .idle)
            precondition(fake.callbacks[fake.escape] == nil && voice.lastText.isEmpty)
            fake.key(true)
            try await wait(voice, .recording)
            fake.audio?(.mic, second, 0)
            fake.key(false)
            voice.cancel()
            try await wait(voice, .idle)
            precondition(fake.delivered.count == 2 && voice.lastText.isEmpty)

            // The target may have become protected while the user was dictating.
            fake.key(true)
            try await wait(voice, .recording)
            fake.audio?(.mic, first, 0)
            fake.protected = true
            fake.key(false)
            try await wait(voice, .idle)
            precondition(voice.message == Delivery.protected.notice && voice.lastText.isEmpty)
            precondition(fake.delivered.count == 2)
        }
    }

    private static func functionKey() async throws {
        let phrase = Data(repeating: 12, count: 9_600)
        try await withVoice(recognize: { _ in "Проверка Fn." }) { studio, voice, fake in
            voice.selectGesture(.toggle)
            voice.selectShortcut(.fn)
            precondition(voice.gesture == .hold && fake.callbacks.isEmpty && fake.modifiers != nil)

            // Neither a tap nor another key carrying the function flag should arm the mic.
            fake.fn(true); fake.fn(false)
            fake.modifiers?(UInt16(kVK_LeftArrow), [.function])
            try await Task.sleep(for: .milliseconds(300))
            precondition(!studio.busy && fake.starts == 0)

            fake.fn(true, with: .option)
            try await Task.sleep(for: .milliseconds(300))
            fake.fn(false, with: .option)
            precondition(fake.starts == 0 && !voice.busy)

            // Another key pressed during the initial delay belongs to an Fn shortcut.
            fake.fn(true)
            fake.keysPressed += 1
            try await Task.sleep(for: .milliseconds(300))
            fake.fn(false)
            precondition(fake.starts == 0 && !voice.busy)

            // Switching shortcuts must cancel a pending hold and restore toggle mode.
            fake.fn(true)
            voice.selectShortcut(.controlShiftSpace)
            fake.fnHeld = false
            precondition(voice.gesture == .toggle && fake.callbacks.count == 1 && fake.modifiers == nil)
            try await Task.sleep(for: .milliseconds(300))
            precondition(fake.starts == 0 && !studio.busy)

            // A chord even after capture starts must discard the entire phrase.
            voice.selectShortcut(.fn)
            fake.fn(true)
            try await wait(voice, .recording)
            fake.audio?(.mic, phrase, 0)
            fake.keysPressed += 1
            fake.fn(false)
            try await wait(voice, .idle)
            precondition(fake.stops == 1 && fake.delivered.isEmpty && voice.lastText.isEmpty)

            // Normal hold and release should still work after an interrupted gesture.
            fake.fn(true)
            try await wait(voice, .recording)
            fake.audio?(.mic, phrase + Data(count: 20_000), 0)
            precondition(fake.delivered.isEmpty && studio.dictating)
            fake.fn(false)
            try await wait(voice, .idle)
            precondition(fake.starts == 2 && fake.stops == 2 && fake.delivered == ["Проверка Fn."])
            precondition(voice.error == nil && voice.lastText == fake.delivered[0])

            // Protected input or loss of permission during recording cancels without delivery.
            fake.fn(true)
            try await wait(voice, .recording)
            fake.audio?(.mic, phrase, 0)
            fake.safeInput = false
            try await wait(voice, .idle)
            precondition(fake.delivered.count == 1 && fake.stops == 3)
            fake.fn(false)
            fake.safeInput = true

            // No flagsChanged on release. The physical flag still stops the mic.
            fake.fn(true)
            try await wait(voice, .recording)
            fake.audio?(.mic, phrase, 0)
            fake.fnHeld = false
            try await wait(voice, .idle)
            fake.fn(false)
            precondition(fake.stops == 4 && fake.delivered.count == 2)
        }
        print("OK · Удержание Fn, короткое нажатие, комбинации и отмена")
    }

    private static func delivery() {
        enum Action { case direct, copy, paste }
        func expect(_ result: Delivery, _ expected: [Action], focus: [TargetCheck] = [.same],
                    direct: DirectWrite = .unavailable, copy: Bool = true, paste: Bool = true) {
            var checks = focus.makeIterator()
            var actions = [Action]()
            let outcome = TextDelivery.send(check: { checks.next() ?? .same },
                direct: { actions.append(.direct); return direct },
                copy: { actions.append(.copy); return copy },
                paste: { actions.append(.paste); return paste })
            precondition(outcome == result && actions == expected, "Ошибка доставки \(result) — \(actions)")
        }
        expect(.inserted, [.direct], direct: .success)
        expect(.saved, [.direct], direct: .uncertain) // AX timed out. Never duplicate a possible write.
        expect(.protected, [], focus: [.protected])
        expect(.protected, [.direct], focus: [.same, .protected])
        expect(.moved, [.copy], focus: [.moved])
        expect(.moved, [.direct, .copy], focus: [.same, .moved, .same])
        expect(.moved, [.direct, .copy], focus: [.same, .same, .moved])
        expect(.copied, [.copy], focus: [.absent])
        expect(.saved, [.direct, .copy], copy: false)
        expect(.copied, [.direct, .copy, .paste], paste: false)
        expect(.pasted, [.direct, .copy, .paste])
    }

    /// Full pipeline, using a synthetic voice in a temporary directory.
    static func service(_ file: URL) async throws {
        for shortcut in [VoiceShortcut.controlShiftSpace, .fn] {
            try await withVoice(recognize: SpeechBridge.recognize) { _, voice, fake in
                voice.selectShortcut(shortcut)
                let press: (Bool) -> Void = { down in
                    if shortcut == .fn { fake.fn(down) } else { fake.key(down) }
                }
                press(true)
                try await wait(voice, .recording)
                try AudioImport.read(file) { data, time in fake.audio?(.mic, data, time) }
                precondition(fake.delivered.isEmpty)
                press(false)
                try await wait(voice, .idle, seconds: 90)
                precondition(voice.error == nil, voice.error ?? "")
                precondition(fake.delivered == [voice.lastText] && voice.lastText.lowercased().contains("компьютере"))
                print("OK · Диктовка синтетической фразы без записи в архив · " + shortcut.label)
            }
        }
    }
}
