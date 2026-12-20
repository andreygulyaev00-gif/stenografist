import Foundation

@main
struct Tests {
    static func main() async throws {
        try exports()
        try HotKeyTests.run()
        try CaptureTests.run()
        try ImportTests.run()
        try CallExportTests.run()
        try await PipelineTests.run()
        try await VoiceTests.run()
        print("OK · Диктовка, отмена, смена фокуса, защита буфера и отсутствие файлов в архиве")
        print("OK · Экспорт, архив, захват на синтетических буферах, импорт, сегментация и две дорожки")
        if CommandLine.arguments.contains("--stt") {
            let silence = Data(count:32_000)
            _ = try SpeechBridge.recognize(SpeechBridge.header(bytes:silence.count,rate:16_000) + silence)
            print("OK · GigaAM принимает WAV без установки синтеза")
        }
        if CommandLine.arguments.contains("--service") {
            try await ServiceTests.run()
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
            defer { try? FileManager.default.removeItem(at:folder) }
            let sample = folder.appendingPathComponent("sample.wav")
            try SpeechBridge.synthesize(text:"Привет. Я умею говорить и распознавать речь. Всё работает прямо на твоём компьютере.",speaker:"baya",format:"wav").write(to:sample)
            try await VoiceTests.service(sample)
            try await studio(sample)
        }
    }

    static func exports() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = Archive(path)
        defer { try? FileManager.default.removeItem(at:path) }
        let a = Line(id:UUID(),track:.mic,start:1.75,end:3.4,text:"Проверка.",draft:false)
        let b = Line(id:UUID(),track:.system,start:3600.123,end:3605,text:"Слышу.",draft:false)
        let c = Line(id:UUID(),track:.mic,start:0,end:0.1,text:"Черновик",draft:true)
        let item = Record(id:UUID(),title:"Связь",kind:.call,date:Date(),duration:3606,lines:[b,c,a])
        let expected = "1\n00:00:01,750 --> 00:00:03,400\nЯ: Проверка.\n\n2\n01:00:00,123 --> 01:00:05,000\nСобеседники: Слышу.\n"
        precondition(item.export("srt") == expected)
        precondition(item.export("txt").contains("[00:00:01] Я  Проверка."))
        precondition(item.export("md").contains("**[01:00:00] Собеседники**"))
        for ext in ["txt","md","srt"] { precondition(!item.export(ext).contains("Черновик")) }
        try store.create(item)
        let (list,bad) = try store.load()
        precondition(list.first?.lines.count == 2 && bad == 0)
        let invalid = store.folder(UUID())
        try FileManager.default.createDirectory(at:invalid,withIntermediateDirectories:false)
        let result = try store.load()
        precondition(result.1 == 1 && result.0.count == 1)
    }

    @MainActor static func studio(_ file: URL) async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:path) }
        let studio = Studio(store:Archive(path))
        studio.open(file)
        while studio.busy { try await Task.sleep(for:.milliseconds(50)) }
        guard let item = studio.current else { fatalError(studio.problem ?? "Нет записи") }
        precondition(!item.incomplete && item.plain.lowercased().contains("компьютере"))
        precondition(studio.history.count == 1 && studio.duration > 2)
        let restored = Studio(store:Archive(path))
        precondition(restored.history.first?.lines == item.lines)
        print("OK · Запись в архив из sample.wav · " + item.plain)
    }
}
