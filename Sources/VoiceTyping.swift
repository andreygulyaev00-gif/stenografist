import AppKit
import AVFoundation
import ApplicationServices
import SwiftUI

enum VoiceGesture: String, CaseIterable {
    case hold = "Удерживать"
    case toggle = "Старт и стоп"
}

enum VoicePhase { case idle, connecting, recording, finishing }

@MainActor protocol VoiceInput {
    func start(call: Bool) async throws
    func stop() async
}

extension AudioCapture: VoiceInput {}

/// These injected boundaries let the same controller run with synthetic audio,
/// a simulated hotkey and a test destination, without touching any OS permission.
@MainActor
struct VoiceDevices {
    var keys = DictationHotKey()
    var preferences = UserDefaults.standard
    var accessibility: () -> Bool = { AXIsProcessTrusted() }
    var microphone: () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for:.audio) }
    var destination: () -> DictationDestination = { DictationTarget() }
    var capture: (@escaping (Track,Data,Double) -> Void, @escaping (String) -> Void) -> VoiceInput = {
        AudioCapture(onAudio:$0, onError:$1)
    }
    var recognize: (Data) throws -> String = SpeechBridge.recognize
}

@MainActor
final class VoiceTyping: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var shortcut: VoiceShortcut
    @Published private var combinationGesture: VoiceGesture
    var gesture: VoiceGesture { shortcut == .fn ? .hold : combinationGesture }
    @Published private(set) var phase: VoicePhase = .idle
    @Published private(set) var lastText = ""
    @Published private(set) var message = ""
    @Published private(set) var error: String?
    @Published private(set) var microphoneGranted = false
    @Published private(set) var trusted = false
    @Published private(set) var level = 0.0
    @Published private(set) var seconds = 0
    @Published private(set) var requesting = false
    @Published private(set) var escapeAvailable = false

    private let devices: VoiceDevices
    private weak var studio: Studio?
    private var hud: VoiceHUD?
    private var activeID: UUID?
    private var source: VoiceInput?
    private var pipeline: LivePipeline?
    private var target: DictationDestination?
    private var lines = [Line]()
    private var issue: String?
    private var stopRequested = false
    private var cancelled = false
    private var timer: Task<Void,Never>?
    private var activity: NSObjectProtocol?
    private var observers = [NSObjectProtocol]()
    var busy: Bool { phase != .idle }

    convenience init() { self.init(devices:VoiceDevices()) }

    init(devices: VoiceDevices) {
        self.devices = devices
        shortcut = devices.preferences.string(forKey:"typingShortcut").flatMap(VoiceShortcut.init) ?? .controlShiftSpace
        combinationGesture = devices.preferences.string(forKey:"typingGesture").flatMap(VoiceGesture.init) ?? .hold
    }

    func attach(_ model: Studio, showHUD: Bool = true) {
        guard studio == nil else { return }
        studio = model
        if showHUD {
            hud = VoiceHUD()
            let nc = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.willSleepNotification,NSWorkspace.sessionDidResignActiveNotification] {
                observers.append(nc.addObserver(forName:name,object:nil,queue:.main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.devices.keys.resetHold()
                        self?.cancel()
                    }
                })
            }
            observers.append(NotificationCenter.default.addObserver(forName:NSApplication.didBecomeActiveNotification,
                object:nil,queue:.main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshPermissions() }
                })
        }
        refreshPermissions()
        if devices.preferences.bool(forKey:"typingEnabled") { setEnabled(true, request:false) }
    }

    func refreshPermissions(syncKey: Bool = true) {
        microphoneGranted = devices.microphone() == .authorized
        trusted = devices.accessibility()
        if syncKey && enabled && !busy && shortcut == .fn {
            do { try bind(.fn) }
            catch { self.error = error.localizedDescription }
        }
    }

    func askForAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String:true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refreshPermissions()
        if !trusted { showSettings("Accessibility") }
    }

    func askForMicrophone() {
        guard !requesting else { return }
        if devices.microphone() != .notDetermined { showSettings("Microphone"); return }
        requesting = true
        Task {
            _ = await AVCaptureDevice.requestAccess(for:.audio)
            requesting = false
            refreshPermissions()
        }
    }

    private func showSettings(_ section: String) {
        if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_" + section) {
            NSWorkspace.shared.open(url)
        }
    }

    private func bind(_ combination: VoiceShortcut) throws {
        try devices.keys.register(combination,global:devices.accessibility(),
            interrupted:{ [weak self] in self?.cancel() }) { [weak self] down in self?.keyChanged(down) }
    }

    func setEnabled(_ flag: Bool, request: Bool = true) {
        guard !busy else { return }
        error = nil
        message = ""
        if flag {
            do { try bind(shortcut) }
            catch { self.error = error.localizedDescription; return }
        } else {
            devices.keys.unregister()
            clearText()
        }
        enabled = flag
        devices.preferences.set(flag,forKey:"typingEnabled")
        refreshPermissions()
        if request && flag && devices.microphone() == .notDetermined { askForMicrophone() }
    }

    func selectShortcut(_ next: VoiceShortcut) {
        guard !busy else { return }
        do {
            if enabled { try bind(next) }
            shortcut = next
            devices.preferences.set(next.rawValue,forKey:"typingShortcut")
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    func selectGesture(_ next: VoiceGesture) {
        guard !busy, shortcut != .fn else { return }
        combinationGesture = next
        devices.preferences.set(next.rawValue,forKey:"typingGesture")
    }

    func clearText() { lastText = ""; message = "" }

    func copyLast() {
        guard !lastText.isEmpty else { return }
        message = DictationTarget.copy(lastText) ? "Скопировано" : "Буфер обмена недоступен"
    }

    private func warn(_ text: String) {
        error = text
        hud?.notice(text, warning:true)
    }

    private func keyChanged(_ down: Bool) {
        guard enabled else { return }
        if busy {
            if (gesture == .hold && !down) || (gesture == .toggle && down) { stop() }
            return
        }
        guard down, let studio else { return }
        guard !studio.busy else { warn("Сначала заверши запись или обработку"); return }
        refreshPermissions(syncKey:false)
        guard microphoneGranted else { warn("Разреши микрофон в разделе «Диктовка»"); return }
        let destination = devices.destination()
        guard !destination.protected else { warn("В защищённых полях диктовка отключена"); return }
        start(studio,destination)
    }

    private func start(_ studio: Studio, _ destination: DictationDestination) {
        let id = UUID()
        let pipe: LivePipeline
        do {
            // Voice typing is ephemeral. Never create a record, a folder or named WAV files.
            pipe = try LivePipeline(folder:studio.store.root,call:false,recognize:devices.recognize,
                onLine:{ [weak self] line in
                    guard !line.draft, !line.text.isEmpty else { return }
                    DispatchQueue.main.async {
                        guard let self, self.activeID == id else { return }
                        self.lines.append(line)
                    }
                }, onLevel:{ [weak self] _, level in
                    DispatchQueue.main.async {
                        guard let self, self.activeID == id, self.phase == .recording else { return }
                        self.level = level
                        self.hud?.meter(level:level,seconds:self.seconds)
                    }
                }, onWarning:{ [weak self] message in
                    DispatchQueue.main.async {
                        guard let self, self.activeID == id else { return }
                        self.issue = message
                    }
                },writeAudio:false,previews:true)
        } catch { warn(error.localizedDescription); return }
        let input = devices.capture({ track, bytes, time in
            if track == .mic { pipe.feed(.mic,bytes,time) }
        }, { [weak self] text in
            DispatchQueue.main.async {
                guard let self, self.activeID == id else { return }
                self.issue = text
                self.stop()
            }
        })
        studio.pause()
        studio.dictating = true
        activeID = id
        pipeline = pipe
        source = input
        target = destination
        activity = ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],reason:"Диктовка")
        message = ""
        error = nil
        seconds = 0
        level = 0
        issue = nil
        cancelled = false
        stopRequested = false
        lines = []
        phase = .connecting
        escapeAvailable = devices.keys.setEscape { [weak self] in self?.cancel() }
        hud?.connecting()
        Task {
            // A tap or Esc can arrive before this task even begins. Leave the mic closed.
            if stopRequested {
                cancelled = true
                phase = .finishing
                await pipe.finish()
                finish()
                return
            }
            do {
                try await input.start(call:false)
                guard activeID == id else { return }
                phase = .recording
                if stopRequested { stop(); return }
                hud?.recording(escape:escapeAvailable, gesture:gesture, shortcut:shortcut)
                let began = ProcessInfo.processInfo.systemUptime
                timer = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for:.milliseconds(500))
                        guard let self, self.activeID == id, self.phase == .recording else { return }
                        self.seconds = Int(ProcessInfo.processInfo.systemUptime - began)
                        if self.seconds >= 300 { self.stop(); return }
                    }
                }
            } catch {
                guard activeID == id else { return }
                issue = error.localizedDescription
                phase = .recording
                stop()
            }
        }
    }

    func cancel() {
        guard busy else { return }
        cancelled = true
        pipeline?.cancelRecognition()
        if phase != .finishing { stop() }
        hud?.finishing(cancelled:true)
    }

    func stop() {
        if phase == .connecting { stopRequested = true; return }
        guard phase == .recording, let input = source, let pipe = pipeline else { return }
        phase = .finishing
        timer?.cancel()
        timer = nil
        hud?.finishing(cancelled:cancelled)
        Task {
            await input.stop()
            await pipe.finish()
            // Line and error callbacks arrive on the main queue.
            await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
            finish()
        }
    }

    private func finish() {
        defer {
            devices.keys.setEscape(nil)
            if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
            level = 0
            activeID = nil
            pipeline = nil
            source = nil
            target = nil
            lines = []
            phase = .idle
            studio?.dictating = false
        }
        if cancelled {
            message = "Диктовка отменена"
            hud?.notice(message)
            return
        }
        let result = lines.sorted(by:Line.ordered).map(\.text).joined(separator:" ")
            .split(whereSeparator:{ $0.isWhitespace }).joined(separator:" ")
        if let issue {
            if !result.isEmpty { lastText = result }
            warn(result.isEmpty ? issue : "Неполный текст в разделе «Диктовка»")
            return
        }
        guard !result.isEmpty, let target else { warn("Речь не распознана. Попробуй ещё раз."); return }
        let route = target.deliver(result)
        if route != .protected { lastText = result }
        message = route.notice
        hud?.notice(message,warning:route == .protected || route == .moved || route == .saved)
    }
}
