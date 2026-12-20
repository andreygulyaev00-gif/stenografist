import SwiftUI

struct Workspace: View {
    @ObservedObject var model: Studio
    @State private var hovered = false

    var body: some View {
        HStack(spacing:0) {
            Sidebar(model:model)
            VStack(alignment:.leading,spacing:22) {
                if let message = model.problem {
                    HStack(spacing:11) {
                        Image(systemName:"exclamationmark.triangle.fill").foregroundStyle(Print.red)
                        Text(message).font(.system(size:13)).fixedSize(horizontal:false,vertical:true)
                        Spacer()
                        Button { model.problem = nil } label: { Image(systemName:"xmark") }
                            .buttonStyle(.plain)
                    }.padding(12).background(Print.side,in:RoundedRectangle(cornerRadius:4))
                }
                if let item = model.current, ![Phase.live,.starting,.draining].contains(model.phase) {
                    DocumentView(model:model,item:item)
                } else {
                    switch model.page {
                    case .recorder:
                        Top(title:model.phase == .live ? model.kind == .call ? "Запись созвона" : "Голосовая запись" : "Новая запись")
                        Deck(model:model)
                        Transcript(model:model)
                    case .dictation: DictationView()
                    case .files:
                        Top(title:"Расшифровка файла")
                        EmptyState(symbol:"waveform",title:"Перетащи сюда аудиофайл",detail:"WAV, MP3, M4A, AAC, OGG, OPUS или FLAC") {
                            Button("Выбрать файл…") { model.chooseFile() }.buttonStyle(Press(tone:.red,large:true))
                        }
                    case .history: ArchiveView(model:model)
                    case .voice: VoiceView(model:model)
                    }
                }
            }
            // Disabling an editor makes it lose its insertion point during dictation.
            .allowsHitTesting(!model.dictating || model.page == .dictation)
            .padding(.horizontal,34).padding(.top,40).padding(.bottom,28)
            .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
        }
        .frame(minWidth:870,minHeight:625)
        .foregroundStyle(Print.ink).background(Print.paper)
        .tint(Print.red).preferredColorScheme(.light)
        .ignoresSafeArea()
        .overlay {
            if hovered && !model.busy {
                RoundedRectangle(cornerRadius:12).fill(Print.red.opacity(0.08)).overlay(RoundedRectangle(cornerRadius:12).strokeBorder(Print.red,lineWidth:3)).allowsHitTesting(false)
            }
        }
        .dropDestination(for:URL.self) { urls,_ in
            guard !model.busy, urls.count == 1, let file = urls.first, file.isFileURL else { return false }
            model.open(file)
            return true
        } isTargeted: { hovered = $0 }
        .onOpenURL { model.open($0) }
    }
}

struct EmptyState<Actions: View>: View {
    let symbol: String
    let title: String
    let detail: String
    @ViewBuilder var actions: () -> Actions
    var body: some View {
        VStack(spacing:12) {
            Image(systemName:symbol).font(.system(size:38,weight:.medium)).foregroundStyle(Print.red).padding(.bottom,5)
            Text(title).font(Print.title(25))
            Text(detail).font(.system(size:14)).foregroundStyle(Print.faded).multilineTextAlignment(.center)
            actions().padding(.top,13)
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
            .overlay(RoundedRectangle(cornerRadius:6).strokeBorder(Print.ink.opacity(0.3),style:StrokeStyle(lineWidth:1,dash:[6,5])))
    }
}

struct ArchiveView: View {
    @ObservedObject var model: Studio
    @State private var search = ""
    var body: some View {
        let found = model.history.filter { item in
            search.isEmpty || item.title.localizedCaseInsensitiveContains(search) || item.lines.contains { $0.text.localizedCaseInsensitiveContains(search) }
        }
        Top(title:"Архив")
        if model.history.isEmpty {
            EmptyState(symbol:"archivebox",title:"В архиве пока пусто",detail:"Здесь сохраняются записи и расшифрованные файлы.") {
                Button("Новая запись") { model.show(.recorder) }.buttonStyle(Press(tone:.red,large:true))
            }
        } else {
            VStack(spacing:13) {
                HStack(spacing:12) {
                    Image(systemName:"magnifyingglass").foregroundStyle(Print.faded)
                    TextField("Найти по названию или тексту",text:$search).textFieldStyle(.plain).font(.system(size:15))
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName:"xmark.circle.fill") }.buttonStyle(.plain)
                    }
                }.padding(12).overlay(RoundedRectangle(cornerRadius:4).strokeBorder(Print.line))
                if found.isEmpty { Text("Ничего не найдено").padding() }
                ScrollView {
                    LazyVStack(spacing:0) {
                        ForEach(found) { item in
                            Button { model.show(.history,record:item) } label: {
                                HStack(spacing:15) {
                                    Image(systemName:item.kind.symbol).font(.system(size:19)).frame(width:26).foregroundStyle(Print.red)
                                    VStack(alignment:.leading,spacing:6) {
                                        Text(item.title).font(Print.label(16)).lineLimit(1)
                                        Text(item.when + (item.incomplete ? " · Не завершено" : "")).font(.system(size:12)).foregroundStyle(Print.faded)
                                    }
                                    Spacer()
                                    Text(clock(item.duration)).font(Print.mono(12))
                                    Image(systemName:"chevron.right").foregroundStyle(Print.faded)
                                }.padding(.vertical,17).padding(.trailing,10).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            Rule()
                        }
                    }
                }
                HStack {
                    Text("Аудио и текст хранятся до удаления.").font(.caption).foregroundStyle(Print.faded)
                    Spacer()
                    Button("Показать в Finder") { model.reveal() }.buttonStyle(Press())
                }
            }
        }
    }
}

struct VoiceView: View {
    @ObservedObject var model:Studio
    var body: some View {
        Top(title:"Озвучка текста")
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Picker("Голос",selection:$model.voice) {
                    ForEach(model.voices,id:\.0) { id,title in Text(title).tag(id) }
                }.fixedSize().controlSize(.large)
                Spacer()
                Button { model.chooseFile(text:true) } label: { Label("Открыть текст…",systemImage:"folder") }
                    .buttonStyle(Press())
            }
            ZStack(alignment:.topLeading) {
                if model.input.isEmpty {
                    Text("Введи или вставь текст на русском языке…").foregroundStyle(Print.faded).padding(.horizontal,5)
                }
                TextEditor(text:$model.input).scrollContentBackground(.hidden).autocorrectionDisabled().lineSpacing(5)
            }.font(.system(size:17)).padding(15)
                .background(Color.white.opacity(0.35)).overlay(RoundedRectangle(cornerRadius:5).strokeBorder(Print.line))
            HStack {
                if model.input.isEmpty {
                    Button("Вставить пример") { model.input = "Внимание, говорит Стенографист! Начинаем проверку связи. Как меня слышно?" }.buttonStyle(Press(tone:.plain))
                } else {
                    Button("Очистить") { model.input = "" }.buttonStyle(Press(tone:.plain))
                }
                Spacer()
                Text("\(model.input.unicodeScalars.count) / 1200").font(Print.mono(12))
                    .foregroundStyle(model.input.unicodeScalars.count > 1200 ? Print.red : Print.faded)
            }
            if model.speech != nil { Playback(model:model) }
            HStack(spacing:12) {
                if model.dictating {
                    Label("Диктовка",systemImage:"mic.fill")
                } else if model.busy {
                    ProgressView().controlSize(.small)
                    Text(model.phase.rawValue)
                } else if model.speech != nil {
                    Button("Сохранить WAV…") { model.export("wav") }.buttonStyle(Press())
                    Button("OGG Opus…") { model.export("ogg") }.buttonStyle(Press())
                }
                Spacer()
                Button { model.generate() } label: { Label("Озвучить",systemImage:"waveform") }
                    .buttonStyle(Press(tone:.red,large:true)).keyboardShortcut(.return,modifiers:.command).disabled(!model.canSpeak)
            }
        }.disabled(model.phase != .idle)
    }
}
