import AppKit
import SwiftUI

@MainActor
final class Delegate: NSObject, NSApplicationDelegate {
    weak var model: Studio?
    weak var typing: VoiceTyping?
    private weak var window: NSWindow?

    func connect(_ model: Studio, _ typing: VoiceTyping) {
        self.typing = typing
        typing.attach(model)
        self.model = model
        if let window = NSApp.windows.first(where:{ $0.contentView != nil && $0.canBecomeMain }) {
            self.window = window
            // Preserve SwiftUI's own window delegate; handle close through the scene.
            window.isMovableByWindowBackground = true
            window.titlebarAppearsTransparent = true
        }
    }

    func reveal() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication) -> Bool { typing?.enabled != true }
    func applicationShouldTerminate(_ sender:NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.busy else { return .terminateNow }
        if let typing, typing.busy {
            typing.cancel()
            Task {
                while typing.busy { try? await Task.sleep(for:.milliseconds(100)) }
                sender.reply(toApplicationShouldTerminate:true)
            }
            return .terminateLater
        }
        reveal()
        let alert = NSAlert()
        alert.messageText = model.phase == .live ? "Остановить запись перед выходом?" : "Идёт обработка"
        alert.informativeText = model.phase == .live ? "Стенограмма и звук сохранятся в архиве." : "Дождись завершения обработки, затем закрой приложение."
        let live = model.phase == .live
        if live { alert.addButton(withTitle:"Остановить и выйти") }
        alert.addButton(withTitle:"Вернуться")
        if alert.runModal() == .alertFirstButtonReturn && live && model.phase == .live {
            model.stop()
            Task {
                while model.busy { try? await Task.sleep(for:.milliseconds(150)) }
                sender.reply(toApplicationShouldTerminate:true)
            }
            return .terminateLater
        }
        return .terminateCancel
    }
}

@main
struct Stenografist: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    @StateObject private var model = Studio()
    @StateObject private var typing = VoiceTyping()
    var body: some Scene {
        Window("Стенографист",id:"studio") {
            Workspace(model:model)
                .environmentObject(typing)
                .interactiveDismissDisabled(model.busy)
                .task { delegate.connect(model,typing); NSApp.activate(ignoringOtherApps:true) }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width:965,height:686)
        .commands {
            CommandGroup(replacing:.newItem) {
                Button("Открыть файл…") { model.chooseFile(text:model.page == .voice) }
                    .keyboardShortcut("o").disabled(model.busy)
                Button("Сохранить результат…") { model.export(model.page == .voice ? "wav" : "txt") }
                    .keyboardShortcut("s")
                    .disabled(model.busy || (model.page == .voice ? model.speech == nil : (model.current?.lines.isEmpty ?? true)))
            }
            CommandMenu("Студия") {
                Button(model.phase == .live ? "Остановить запись" : "Начать запись") { model.toggleRecord() }
                    .keyboardShortcut("r").disabled(model.busy && model.phase != .live)
                Divider()
                ForEach(Array(Page.allCases.enumerated()),id:\.offset) { index,page in
                    Button(page.rawValue) { model.show(page) }
                        .keyboardShortcut(KeyEquivalent(Character(String(index+1)))).disabled(model.busy)
                }
            }
        }
        MenuBarExtra(isInserted: Binding(get:{
            typing.enabled || model.phase == .live || model.phase == .draining
        },set:{ _ in })) {
            TypingMenu(model:model,typing:typing)
        } label: {
            if model.phase == .live || model.phase == .draining {
                Label(clock(model.elapsed),systemImage:"record.circle.fill")
            } else {
                Label("Стенографист",systemImage:typing.busy ? "mic.fill" : "keyboard").labelStyle(.iconOnly)
            }
        }
    }
}
