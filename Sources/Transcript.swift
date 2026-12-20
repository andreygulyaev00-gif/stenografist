import SwiftUI

struct Playback: View {
    @ObservedObject var model: Studio
    var body: some View {
        HStack(spacing:14) {
            Button { model.play() } label: {
                Image(systemName:model.playing ? "pause.fill" : "play.fill")
                    .font(.system(size:15)).foregroundStyle(.white)
                    .frame(width:39,height:39).background(Print.red,in:Circle())
            }.buttonStyle(.plain).help(model.playing ? "Пауза" : "Слушать")
            Text(clock(model.position)).font(Print.mono(12))
            Slider(value:Binding(get:{model.position},set:model.seek), in:0...max(0.01,model.duration))
                .tint(Print.side).accessibilityLabel("Позиция в записи")
            Text(clock(model.duration)).font(Print.mono(12))
        }.foregroundStyle(Print.paper).padding(15)
            .background(Print.ink,in:RoundedRectangle(cornerRadius:7))
    }
}

struct Transcript: View {
    @ObservedObject var model: Studio
    @State private var editing: Line?
    @State private var rename = false
    @State private var title = ""
    var complete: Bool { model.current != nil && !model.busy }
    var empty: Bool { model.current?.lines.isEmpty ?? true }
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(alignment:.center) {
                Text("Стенограмма").font(Print.title(25))
                Spacer()
                if complete {
                    Button { model.copy() } label: {
                        Label(model.copied ? "Скопировано" : "Копировать",systemImage:model.copied ? "checkmark" : "doc.on.doc")
                    }.buttonStyle(Press(tone:.plain)).disabled(empty)
                } else if model.busy {
                    if model.phase == .live {
                        Text("ЗАПИСЬ").tracking(1).font(Print.mono(11)).foregroundStyle(Print.red)
                    } else {
                        ProgressView().controlSize(.small)
                        Text(model.cancelling ? "Останавливаю…" : model.phase.rawValue).font(Print.label(13))
                        if [.decoding,.draining,.retry].contains(model.phase) && !model.cancelling {
                            Button(action:model.cancelTranscription) { Image(systemName:"xmark.circle") }
                                .buttonStyle(.plain).help("Остановить расшифровку")
                        }
                    }
                } else {
                    Text("РУС").tracking(1).font(Print.mono(12)).foregroundStyle(Print.faded)
                }
            }.frame(height:37).padding(.bottom,5)
            Rule(heavy:true)
            if empty {
                GeometryReader { geo in
                    ZStack(alignment:.topLeading) {
                        Canvas { context,size in
                            for y in stride(from:39.0,through:size.height,by:34.0) {
                                context.fill(Path(CGRect(x:0,y:y,width:size.width,height:1)),with:.color(Print.ink.opacity(0.13)))
                            }
                        }
                        HStack(spacing:8) {
                            Rectangle().fill(Print.red).frame(width:2,height:19)
                            Text(complete ? "Речь не распознана." : model.busy ? "Жду первую фразу…" : "Здесь появится текст во время записи.")
                                .font(Print.mono(14)).foregroundStyle(Print.faded)
                        }.padding(.top,13).padding(.leading,4)
                    }.frame(width:geo.size.width,height:geo.size.height)
                }
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing:0) {
                            ForEach(model.current?.lines ?? []) { line in
                                row(line).id(line.id)
                                Rule()
                            }
                            Color.clear.frame(height:4).id("tail")
                        }.padding(.trailing,8)
                    }
                    .onChange(of:model.revision) {
                        if model.busy { reader.scrollTo("tail",anchor:.bottom) }
                    }
                }
            }
            if complete {
                HStack(spacing:10) {
                    Menu {
                        Button("Переименовать…") { title = model.current?.title ?? ""; rename = true }
                        Button("К озвучке") { if let item = model.current { model.toVoice(item.plain) } }.disabled(empty)
                        Button("Расшифровать заново…") { model.retry() }
                        Button("Показать в Finder") { model.reveal() }
                        Divider()
                        Button("В Корзину…", role:.destructive) { model.trash() }
                    } label: {
                        Image(systemName:"ellipsis.circle").font(.title2).frame(width:34,height:36)
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Ещё")
                    Spacer()
                    Button { model.export("txt") } label: {
                        Label("Сохранить TXT",systemImage:"square.and.arrow.down")
                    }.buttonStyle(Press(tone:.ink)).disabled(empty)
                    Menu {
                        Button("Текст с таймкодами (.txt)…") { model.export("txt") }.disabled(empty)
                        Button("Markdown (.md)…") { model.export("md") }.disabled(empty)
                        Button("Субтитры (.srt)…") { model.export("srt") }.disabled(empty)
                        Divider()
                        if model.current?.kind == .call {
                            Button("Весь созвон (стерео WAV)…") { model.export("wav") }
                            Button("Микрофон (.wav)…") { model.export("wav",track:.mic) }
                            Button("Собеседники (.wav)…") { model.export("wav",track:.system) }
                        } else { Button("Аудиозапись (.wav)…") { model.export("wav",track:.mic) } }
                    } label: {
                        Label("Другие форматы",systemImage:"chevron.down")
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                }.padding(.top,12)
            }
        }
        .sheet(item:$editing) { line in
            EditLine(original:line) { text in
                guard var item = model.current, let i = item.lines.firstIndex(where: { $0.id == line.id }) else { return }
                item.lines[i].text = text
                model.update(item)
            }
        }
        .alert("Название записи",isPresented:$rename) {
            TextField("Название",text:$title)
            Button("Сохранить") {
                if var item = model.current {
                    item.title = String(title.trimmingCharacters(in:.whitespacesAndNewlines).prefix(120))
                    model.update(item)
                }
            }.disabled(title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            Button("Отмена",role:.cancel){}
        }
    }

    private func row(_ line:Line) -> some View {
        let active = model.playing && model.position >= line.start && model.position < line.end
        return HStack(alignment:.top,spacing:13) {
            Button { model.play(from:line.start) } label: {
                Text(clock(line.start)).font(Print.mono(12)).foregroundStyle(Print.red)
                    .padding(.vertical,4)
            }.disabled(!complete).buttonStyle(.plain).help("Слушать с этого места")
            VStack(alignment:.leading,spacing:4) {
                if model.current?.kind == .call {
                    Text(line.track.name).font(Print.label(13)).foregroundStyle(line.track == .mic ? Print.red : Print.faded)
                }
                Text(line.text).font(.system(size:16)).lineSpacing(3).textSelection(.enabled)
                    .foregroundStyle(line.draft ? Print.faded : Print.ink)
                    .italic(line.draft).fixedSize(horizontal:false, vertical:true)
            }.frame(maxWidth:.infinity,alignment:.leading)
            if complete {
                Button { editing = line } label: {
                    Image(systemName:"pencil").foregroundStyle(Print.faded).padding(3)
                }.buttonStyle(.plain).help("Исправить текст")
            }
        }.padding(.vertical,13).background(active ? Print.side : .clear)
    }
}

struct EditLine: View {
    let original: Line
    let save: (String) -> Void
    @Environment(\.dismiss) var dismiss
    @State private var text = ""
    var body: some View {
        VStack(alignment:.leading,spacing:15) {
            Text("Реплика · " + clock(original.start)).font(Print.title(22))
            TextEditor(text:$text).font(.system(size:16)).padding(8)
                .frame(width:436,height:130).scrollContentBackground(.hidden).background(Color.white)
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.buttonStyle(Press()).keyboardShortcut(.cancelAction)
                Button("Сохранить") { save(text.trimmingCharacters(in:.whitespacesAndNewlines)); dismiss() }
                    .buttonStyle(Press(tone:.ink)).keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).background(Print.paper).onAppear { text = original.text }
    }
}

struct DocumentView: View {
    @ObservedObject var model: Studio
    let item: Record
    var body: some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                Button { model.show(model.page == .history ? .history : .recorder) } label: {
                    Label(model.page == .history ? "В архив" : "Новая запись",systemImage:model.page == .history ? "chevron.left" : "plus")
                }.buttonStyle(Press()).disabled(model.busy)
                Spacer()
                Text(item.kind.rawValue + "  ·  " + item.when).font(.system(size:12)).foregroundStyle(Print.faded)
            }
            Text(item.title).font(Print.title(30)).lineLimit(1).truncationMode(.middle).help(item.title)
            if !model.busy {
                Playback(model:model)
                if item.incomplete {
                    HStack {
                        Text("Запись прервалась или часть речи не распознана.").font(.callout)
                        Spacer()
                        Button("Повторить") { model.retry() }.buttonStyle(Press())
                    }
                }
            }
            Transcript(model:model)
        }
    }
}
