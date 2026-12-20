import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

enum Page: String, CaseIterable {
    case recorder = "Запись"
    case files = "Из файла"
    case voice = "Озвучка"
    case history = "Архив"
    case dictation = "Диктовка"
    var symbol: String {
        switch self {
        case .recorder: return "mic.fill"
        case .files: return "doc.badge.plus"
        case .voice: return "speaker.wave.2.fill"
        case .dictation: return "keyboard"
        case .history: return "archivebox.fill"
        }
    }
}

enum Phase: String {
    case idle = "Готов к записи"
    case starting = "Подключение…"
    case live = "Идёт запись"
    case draining = "Завершаю расшифровку…"
    case decoding = "Распознаю файл…"
    case retry = "Повторная расшифровка…"
    case synthesis = "Озвучиваю текст…"
    case saving = "Сохраняю…"
}

@MainActor
final class Studio: ObservableObject {
    @Published var page: Page = .recorder
    @Published var kind: Kind = .note
    @Published var current: Record?
    @Published var history = [Record]()
    @Published var phase: Phase = .idle
    @Published var problem: String?
    @Published var elapsed = 0.0
    @Published var micMuted = false
    @Published var heardSystem = false
    @Published var cancelling = false
    @Published var levels: [Track: Double] = [:]
    @Published var copied = false
    @Published var voice = "baya" { didSet { invalidateVoice() } }
    @Published var input = "" { didSet { invalidateVoice() } }
    @Published var speech: Data?
    @Published var playing = false
    @Published var position = 0.0
    @Published var duration = 0.0
    @Published var revision = 0

    let store: Archive
    let formats = ["wav","mp3","ogg","opus","flac","m4a","aac"]
    let voices = [("baya","Бая"), ("aidar","Айдар"), ("kseniya","Ксения"), ("xenia","Ксения (xenia)"), ("eugene","Евгений")]
    @Published var dictating = false
    var busy: Bool { phase != .idle || dictating }
    var canSpeak: Bool { !busy && input.unicodeScalars.count <= 1200 && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var capture: AudioCapture?
    private var pipeline: LivePipeline?
    private var players = [AVAudioPlayer]()
    private var timer: Timer?
    private var began = 0.0
    private var activity: NSObjectProtocol?
    private var failed = false
    private var persistTime = 0.0
    private var copyID = UUID()

    init(store: Archive = Archive()) {
        self.store = store
        do {
            let (items, broken) = try store.load()
            history = items
            if broken > 0 { problem = "Не удалось открыть записей в архиве — \(broken). Файлы сохранены." }
        } catch { problem = error.localizedDescription }
    }

    func show(_ destination: Page, record: Record? = nil) {
        guard !busy else { return }
        resetPlayer()
        problem = nil
        copied = false
        current = record
        page = destination
        elapsed = 0
        levels.removeAll()
        duration = record?.duration ?? 0
        if destination == .voice, let speech { duration = (try? AVAudioPlayer(data:speech))?.duration ?? 0 }
    }

    private func persist(_ record: Record) {
        do { try store.save(record) }
        catch { problem = "Не удалось сохранить стенограмму. " + error.localizedDescription }
    }

    func update(_ record: Record) {
        current = record
        copied = false
        persist(record)
        if let i = history.firstIndex(where: { $0.id == record.id }) { history[i] = record }
        else { history.insert(record, at: 0) }
    }

    func trash() {
        guard !busy, let current, confirm("Переместить запись в Корзину?", "Стенограмма и звуковые дорожки «\(current.title)» будут перемещены вместе.", "В Корзину") else { return }
        resetPlayer()
        do {
            try FileManager.default.trashItem(at:store.folder(current.id), resultingItemURL:nil)
            history.removeAll { $0.id == current.id }
            show(.history)
        } catch { problem = error.localizedDescription }
    }

    func reveal() {
        let path = current.map { store.folder($0.id) } ?? store.root
        NSWorkspace.shared.activateFileViewerSelecting([path])
    }

    func confirm(_ title: String, _ detail: String, _ action: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle:action)
        alert.addButton(withTitle:"Отмена")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func receive(_ line: Line, id: UUID) {
        guard var item = current, item.id == id else { return }
        if let i = item.lines.lastIndex(where: { $0.id == line.id }) { item.lines.remove(at:i) }
        if !line.text.isEmpty {
            let index = item.lines.lastIndex { Line.ordered($0, line) }.map { $0 + 1 } ?? 0
            item.lines.insert(line, at:index)
        }
        item.duration = max(item.duration, line.end)
        current = item
        revision += 1
        let now = ProcessInfo.processInfo.systemUptime
        if !line.draft && phase != .retry && now - persistTime > 2 {
            persist(item)
            persistTime = now
        }
    }

    private func prepare(_ item: Record, phase next: Phase) throws -> LivePipeline {
        problem = nil
        failed = false
        micMuted = false
        heardSystem = false
        cancelling = false
        elapsed = 0
        persistTime = 0
        resetPlayer()
        if next != .retry { try store.create(item) }
        let live = next == .starting
        let p = try LivePipeline(folder:store.folder(item.id), call:item.kind == .call,
            recognize:SpeechBridge.recognize,
            onLine: { [weak self] line in
                DispatchQueue.main.async { self?.receive(line, id:item.id) }
            }, onLevel: { [weak self] track, level in
                guard live else { return }
                DispatchQueue.main.async {
                    guard let self, self.current?.id == item.id else { return }
                    if track == .system && level > 0.02 && !self.heardSystem { self.heardSystem = true }
                    self.levels[track] = level
                }
            }, onWarning: { [weak self] message in
                DispatchQueue.main.async {
                    guard let self, self.current?.id == item.id else { return }
                    self.failed = true
                    self.problem = message
                }
            }, writeAudio: next != .retry, previews: live)
        current = item
        levels = [:]
        phase = next
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason:"Стенографист — обработка речи")
        return p
    }

    private func complete(previous: Record? = nil) async {
        // Drain callbacks enqueued on the main queue by the audio and recognition workers.
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
        phase = .idle
        cancelling = false
        levels = [:]
        guard var item = current else { return }
        item.duration = store.audioLength(item)
        if let previous, failed || (item.lines.isEmpty && !previous.lines.isEmpty) {
            current = previous
            duration = previous.duration
            if problem == nil { problem = "Новых реплик нет. Прежняя стенограмма сохранена." }
            return
        }
        if item.duration == 0 && item.lines.isEmpty {
            // Only empty, newly created sessions, e.g. a declined permission request.
            if previous == nil { try? FileManager.default.removeItem(at: store.folder(item.id)) }
            current = previous
            if problem == nil { problem = "Звук не поступил. Проверь источник и попробуй ещё раз." }
            return
        }
        item.incomplete = failed
        item.lines.removeAll { $0.draft }
        duration = item.duration
        elapsed = item.duration
        update(item)
        if item.lines.isEmpty && problem == nil { problem = "Разборчивой речи не обнаружено. Аудио сохранено в архиве." }
    }

    func start() {
        guard !busy, page == .recorder, current == nil else { return }
        let mode = kind
        let stamp = Date()
        let title = mode == .call ? "Созвон" : "Голосовая запись"
        let item = Record(id:UUID(), title:title + " · " + stamp.formatted(.dateTime.hour().minute().locale(Locale(identifier:"ru_RU"))), kind:mode, date:stamp)
        do {
            let p = try prepare(item, phase:.starting)
            pipeline = p
            let source = AudioCapture(onAudio: { track, data, time in p.feed(track, data, time) },
                                      onError: { [weak self] message in
                DispatchQueue.main.async {
                    guard let self, self.current?.id == item.id else { return }
                    self.problem = message
                    self.failed = true
                    if self.phase == .live { self.stop() }
                }
            })
            capture = source
            Task {
                do {
                    try await source.start(call:mode == .call)
                    phase = .live
                    began = ProcessInfo.processInfo.systemUptime
                    timer = Timer.scheduledTimer(withTimeInterval:0.25, repeats:true) { [weak self] _ in
                        MainActor.assumeIsolated {
                            guard let self, self.phase == .live else { return }
                            self.elapsed = ProcessInfo.processInfo.systemUptime - self.began
                        }
                    }
                    if failed { stop() }
                } catch {
                    self.problem = error.localizedDescription
                    failed = true
                    phase = .draining
                    capture = nil
                    await p.finish()
                    pipeline = nil
                    await complete()
                }
            }
        } catch { problem = error.localizedDescription }
    }

    func toggleMute() {
        guard phase == .live, kind == .call else { return }
        micMuted.toggle()
        pipeline?.muteMic(micMuted)
    }

    func cancelTranscription() {
        guard [.decoding,.retry,.draining].contains(phase), let pipeline, !cancelling else { return }
        cancelling = true
        failed = true
        switch phase {
        case .retry: problem = "Прежняя стенограмма сохранена."
        case .draining: problem = "Расшифровка остановлена. Аудио сохранено."
        default: problem = "Импорт остановлен. В архиве останется только загруженная часть."
        }
        pipeline.cancelRecognition()
    }

    func stop() {
        guard phase == .live, let source = capture, let p = pipeline else { return }
        phase = .draining
        timer?.invalidate()
        timer = nil
        Task {
            await source.stop()
            if kind == .call && !heardSystem && problem == nil {
                problem = "На дорожке Mac не было слышно звука. Проверь разрешение на запись системного аудио."
            }
            capture = nil
            await p.finish()
            pipeline = nil
            await complete()
        }
    }

    func toggleRecord() {
        if phase == .live { stop() }
        else if !busy { show(.recorder); start() }
    }

    func chooseFile(text: Bool = false) {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = (text ? ["txt","md"] : formats).compactMap { UTType(filenameExtension:$0) }
        panel.resolvesAliases = false
        panel.prompt = text ? "Открыть" : "Расшифровать"
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    func open(_ url: URL) {
        guard !busy, url.isFileURL else { return }
        let ext = url.pathExtension.lowercased()
        if ["md","txt"].contains(ext) {
            do { toVoice(try SpeechBridge.readText(url:url)) }
            catch { problem = error.localizedDescription }
            return
        }
        guard formats.contains(ext) else { problem = "Выбери аудиофайл либо текст TXT или MD."; return }
        show(.files)
        let item = Record(id:UUID(), title:url.deletingPathExtension().lastPathComponent, kind:.file, date:Date())
        transcribe(item, url:url)
    }

    func retry() {
        guard !busy, let item = current else { return }
        if !item.lines.isEmpty && !confirm("Расшифровать заново?", "При успешном распознавании новый текст заменит текущий, включая ручные исправления.", "Расшифровать") { return }
        transcribe(item, url:nil)
    }

    private func transcribe(_ item: Record, url: URL?) {
        var blank = item
        blank.lines = []
        do {
            let p = try prepare(blank, phase:url == nil ? .retry : .decoding)
            pipeline = p
            let store = self.store
            Task {
                do {
                    try await Task.detached(priority:.userInitiated) {
                        for track in item.kind.tracks {
                            let file = url ?? store.audio(item.id, track)
                            if track == .system, (try? file.resourceValues(forKeys:[.fileSizeKey]).fileSize) == 44 { continue }
                            try AudioImport.read(file) { data, time in
                                guard !p.isCancelled else { throw CancellationError() }
                                p.feed(track, data, time)
                            }
                        }
                    }.value
                } catch {
                    if !p.isCancelled { self.problem = error.localizedDescription }
                    failed = true
                }
                await p.finish()
                pipeline = nil
                await complete(previous:url == nil ? item : nil)
            }
        } catch { problem = error.localizedDescription }
    }
}

extension Studio {
    func toVoice(_ text: String) {
        guard !busy else { return }
        guard input.isEmpty || input == text || confirm("Заменить текст для озвучки?", "Текущая озвучка будет сброшена.", "Заменить") else { return }
        show(.voice)
        input = text
    }

    private func invalidateVoice() {
        speech = nil
        if page == .voice { resetPlayer() }
    }

    func generate() {
        guard canSpeak else { return }
        let text = input, speaker = voice
        problem = nil
        invalidateVoice()
        phase = .synthesis
        Task {
            defer { phase = .idle }
            do {
                let output = try await Task.detached {
                    try SpeechBridge.synthesize(text:text, speaker:speaker, format:"wav")
                }.value
                duration = try AVAudioPlayer(data:output).duration
                speech = output
            } catch { problem = error.localizedDescription }
        }
    }

    func resetPlayer() {
        pause()
        players = []
        position = 0
        duration = 0
    }

    func pause() {
        timer?.invalidate()
        timer = nil
        players.forEach { $0.pause() }
        playing = false
    }

    func seek(_ time: Double) {
        let resume = playing
        if playing { pause() }
        position = min(max(0,time), duration)
        if resume { play() }
    }

    func play(from: Double? = nil) {
        guard !busy else { return }
        if playing { pause(); if from == nil { return } }
        if let from { position = from }
        if position >= duration - 0.02 { position = 0 }
        do {
            if players.isEmpty {
                if page == .voice, let speech { players = [try AVAudioPlayer(data:speech)] }
                else if let item = current {
                    players = item.kind.tracks.compactMap { try? AVAudioPlayer(contentsOf:store.audio(item.id,$0)) }
                    if players.count != item.kind.tracks.count { problem = "Не все звуковые дорожки доступны." }
                }
            }
            guard !players.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            duration = players.map(\.duration).max() ?? 0
            let active = players.filter { $0.duration > position }
            for player in active { player.currentTime = position; player.prepareToPlay() }
            guard let master = active.max(by: { $0.duration < $1.duration }) else { return }
            let start = master.deviceCurrentTime + 0.08
            for player in active where !player.play(atTime:start) { throw CocoaError(.fileReadUnknown) }
            playing = true
            timer = Timer.scheduledTimer(withTimeInterval:0.1, repeats:true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.playing, let master = self.players.max(by: { $0.duration < $1.duration }), master.deviceCurrentTime >= start else { return }
                    if master.isPlaying { self.position = master.currentTime }
                    else { self.pause(); self.position = self.duration }
                }
            }
        } catch { pause(); problem = "Не удалось воспроизвести запись. Проверь файл и устройство вывода звука." }
    }

    func copy() {
        guard let item = current else { return }
        let board = NSPasteboard.general
        board.clearContents()
        copied = board.setString(item.kind == .call ? item.export("txt") : item.plain, forType:.string)
        let token = UUID()
        copyID = token
        Task {
            try? await Task.sleep(for:.seconds(2))
            if token == copyID { copied = false }
        }
    }

    func export(_ ext: String, track: Track? = nil) {
        guard !busy else { return }
        let src: URL?
        let data: Data?
        let stereo = ext == "wav" && track == nil && current?.kind == .call
        let pair = stereo ? current.map { (store.audio($0.id,.mic), store.audio($0.id,.system)) } : nil
        if let item = current, let track {
            src = store.audio(item.id,track)
            data = nil
        } else {
            src = nil
            if page == .voice { data = speech }
            else { data = stereo ? nil : current.map { Data($0.export(ext).utf8) } }
        }
        guard pair != nil || src != nil || data != nil else { return }
        let panel = NSSavePanel()
        if let type = UTType(filenameExtension:ext) { panel.allowedContentTypes = [type] }
        let suffix = (current?.kind == .call && track != nil) ? " — " + (track?.name ?? "") : ""
        panel.nameFieldStringValue = ((current?.title ?? "Озвучка") + suffix).replacingOccurrences(of:":",with:"-") + "." + ext
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard url.pathExtension.lowercased() == ext,
              !url.resolvingSymlinksInPath().path.hasPrefix(store.root.resolvingSymlinksInPath().path + "/") else {
            problem = "Выбери файл .\(ext) вне папки архива."
            return
        }
        phase = .saving
        problem = nil
        Task {
            defer { phase = .idle }
            do {
                try await Task.detached {
                    if let pair {
                        try CallExport.write(mic:pair.0, system:pair.1, to:url)
                    } else if let src {
                        let fm = FileManager.default
                        let tmp = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
                        try fm.copyItem(at:src,to:tmp)
                        defer { try? fm.removeItem(at:tmp) }
                        if fm.fileExists(atPath:url.path) { _ = try fm.replaceItemAt(url, withItemAt:tmp) }
                        else { try fm.moveItem(at:tmp,to:url) }
                    } else if let data {
                        let bytes = ext == "ogg" ? try SpeechBridge.ogg(wave:data) : data
                        try bytes.write(to:url, options:.atomic)
                    }
                }.value
            } catch { problem = error.localizedDescription }
        }
    }
}
