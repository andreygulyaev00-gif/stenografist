import AppKit
import SwiftUI

struct DictationView: View {
    @EnvironmentObject var typing: VoiceTyping
    @State private var testText = ""
    private var instructions: String {
        if typing.shortcut == .fn {
            return "Поставь курсор в поле и зажми Fn (клавишу с глобусом). Когда появится микрофон, говори. Отпусти Fn, чтобы вставить текст."
        }
        let keys = typing.shortcut.accessibilityDescription
        return typing.gesture == .hold
            ? "Поставь курсор в текстовое поле, зажми \(keys) и говори. Отпусти клавиши, чтобы вставить текст."
            : "Поставь курсор в текстовое поле и нажми \(keys). Говори, затем нажми сочетание ещё раз для вставки."
    }

    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            Top(title:"Диктовка")
            VStack(alignment:.leading,spacing:11) {
                HStack(spacing:13) {
                    Image(systemName:"keyboard").font(.system(size:25)).foregroundStyle(Print.side)
                    Text("Голосовой ввод в приложениях").font(.system(size:17,weight:.semibold))
                    Spacer()
                    Text(typing.enabled ? "Вкл." : "Выкл.").font(Print.label(13)).foregroundStyle(Print.side)
                    Toggle("Включить диктовку",isOn:Binding(get:{typing.enabled},set:{typing.setEnabled($0)}))
                        .toggleStyle(.switch).labelsHidden().environment(\.colorScheme,.dark)
                        .disabled(typing.busy || typing.requesting)
                }
                Text(instructions)
                    .foregroundStyle(Print.paper.opacity(0.9)).font(.system(size:14)).lineSpacing(3)
                    .fixedSize(horizontal:false,vertical:true)
            }.foregroundStyle(Print.paper).padding(18).background(Print.ink,in:RoundedRectangle(cornerRadius:7))
            HStack(spacing:8) {
                Picker("Клавиши",selection:Binding(get:{typing.shortcut},set:typing.selectShortcut)) {
                    ForEach(VoiceShortcut.allCases,id:\.self) { key in
                        Text(key.label).tag(key).accessibilityLabel(key.accessibilityDescription)
                    }
                }.frame(width:216).help(typing.shortcut.accessibilityDescription)
                Spacer()
                if typing.shortcut == .fn {
                    Button {
                        if let url = URL(string:"x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Label("Настройки клавиатуры…",systemImage:"keyboard")
                    }.buttonStyle(Press())
                } else {
                    Picker("Режим",selection:Binding(get:{typing.gesture},set:typing.selectGesture)) {
                        ForEach(VoiceGesture.allCases,id:\.self) { mode in Text(mode.rawValue).tag(mode) }
                    }.pickerStyle(.segmented).frame(width:281)
                }
            }.controlSize(.large).disabled(typing.busy)
            if typing.shortcut == .fn {
                Text("Если Fn меняет язык или открывает эмодзи, выбери для неё «Действие не требуется».")
                    .font(.system(size:12)).foregroundStyle(Print.faded)
                    .fixedSize(horizontal:false,vertical:true).padding(.top,-7)
            }
            VStack(spacing:10) {
                permission("Микрофон",description:"Для распознавания голоса на этом Mac",granted:typing.microphoneGranted,
                           action:typing.askForMicrophone)
                Rule()
                permission("Универсальный доступ",description:typing.shortcut == .fn
                           ? "Для Fn и вставки текста в других программах"
                           : "Без него в других программах вставляй через ⌘V",granted:typing.trusted,
                           action:typing.askForAccessibility)
            }.disabled(typing.busy || typing.requesting)
            Rule(heavy:true)
            if let error = typing.error {
                Label(error,systemImage:"exclamationmark.triangle.fill")
                    .foregroundStyle(Print.red).font(.system(size:13)).lineLimit(3)
            }
            HStack(spacing:10) {
                Text("Проверка").font(Print.title(22))
                Spacer()
                if typing.busy {
                    if typing.phase == .recording {
                        Button("Вставить") { typing.stop() }.buttonStyle(Press())
                    }
                    Button("Отменить") { typing.cancel() }.buttonStyle(Press(tone:.red))
                } else if !typing.lastText.isEmpty {
                    Button { typing.copyLast() } label: { Label("Скопировать последнюю фразу",systemImage:"doc.on.doc") }
                        .buttonStyle(Press(tone:.plain))
                    Button { typing.clearText() } label: { Image(systemName:"trash") }
                        .buttonStyle(Press(tone:.plain)).help("Забыть последнюю фразу")
                }
            }.frame(height:30)
            ZStack(alignment:.topLeading) {
                if testText.isEmpty {
                    Text("Поставь курсор сюда и продиктуй фразу…")
                        .foregroundStyle(Print.faded).padding(.leading,5).allowsHitTesting(false)
                }
                TextEditor(text:$testText).scrollContentBackground(.hidden).autocorrectionDisabled()
            }.padding(12).font(.system(size:15))
                .frame(minHeight:60).background(Color.white.opacity(0.5))
                .overlay(RoundedRectangle(cornerRadius:4).strokeBorder(Print.line))
            Text(typing.message.isEmpty ? "Диктовка не попадает в архив. Последняя фраза хранится в памяти до очистки или выхода." : typing.message)
                .font(.system(size:12)).foregroundStyle(Print.faded)
                .fixedSize(horizontal:false,vertical:true)
        }
        .onAppear { typing.refreshPermissions() }
    }

    private func permission(_ title: String, description: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing:12) {
            VStack(alignment:.leading,spacing:4) {
                Text(title).font(Print.label(14))
                Text(description).font(.system(size:12)).foregroundStyle(Print.faded)
            }
            Spacer()
            if granted {
                Label("Разрешено",systemImage:"checkmark.circle.fill").font(Print.label(12))
                    .foregroundStyle(Color(red:0.16,green:0.37,blue:0.25))
            } else {
                Button("Настроить…",action:action).buttonStyle(Press())
            }
        }.frame(minHeight:43)
    }
}

struct TypingMenu: View {
    @ObservedObject var model: Studio
    @ObservedObject var typing: VoiceTyping
    @Environment(\.openWindow) var openWindow

    func reveal(_ dictation: Bool = false) {
        if dictation && !model.busy { model.show(.dictation) }
        openWindow(id:"studio")
        NSApp.activate(ignoringOtherApps:true)
    }
    var body: some View {
        Button("Открыть Стенографист") { reveal() }
        if model.phase == .live {
            Button("Остановить запись") { model.stop() }
        } else if typing.busy {
            Button("Завершить диктовку") { typing.stop() }.disabled(typing.phase == .finishing)
            Button("Отменить диктовку") { typing.cancel() }
        } else if typing.enabled {
            Text("Диктовка   " + typing.shortcut.label)
            Button("Скопировать последнюю фразу") { typing.copyLast() }.disabled(typing.lastText.isEmpty)
            Button("Настроить диктовку…") { reveal(true) }.disabled(model.busy)
        }
        Divider()
        Button("Выйти из Стенографиста") { NSApp.terminate(nil) }
    }
}
