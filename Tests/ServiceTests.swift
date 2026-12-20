import Foundation
import Synchronization

/// Optional integration with the installed LocalSpeech service. All sound is
/// synthesized; this test has no microphone or screen recording dependency.
enum ServiceTests {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message: message) }
    }

    static func run() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("Stenografist-" + UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }

        let now = { ProcessInfo.processInfo.systemUptime }
        let started = now()
        func voice(_ text: String, _ speaker: String) throws -> Data {
            let url = folder.appendingPathComponent(speaker + ".wav")
            try SpeechBridge.synthesize(text: text, speaker: speaker, format: "wav").write(to: url)
            var pcm = Data()
            try AudioImport.read(url) { data, _ in pcm.append(data) }
            try check((32_000...160_000).contains(pcm.count), "Неожиданная длительность реплики.")
            return pcm
        }
        let mic = try voice("Сегодня мы обсуждаем запуск нового проекта.", "aidar")
        let system = try voice("Я отправлю готовый документ завтра утром.", "baya")
        let archive = Archive(folder.appendingPathComponent("Архив"))
        var record = Record(id: UUID(), title: "Тест связи", kind: .call, date: Date())
        try archive.create(record)
        let warnings = Mutex([String]())
        let events = Mutex([Line]())
        let liveStart = now()
        let pipe = try LivePipeline(folder: archive.folder(record.id), call: true, recognize: SpeechBridge.recognize,
                                    onLine: { line in events.withLock { $0.append(line) } },
                                    onLevel: { _, _ in },
                                    onWarning: { message in warnings.withLock { $0.append(message) } })

        // Pace the first sentence like a device. Require a live transcript
        // before feeding the remainder of the simulated call.
        for byte in stride(from: 0, to: mic.count, by: 640) {
            pipe.feed(.mic, mic[byte..<min(byte + 640, mic.count)], Double(byte) / 32_000)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let speechEnd = now()
        pipe.feed(.mic, Data(count: 22_400), Double(mic.count) / 32_000)
        while !events.withLock({ $0.contains { !$0.draft } }) {
            if now() - speechEnd > 35 {
                await pipe.finish()
                throw Failure(message: "До остановки не появилась расшифровка.")
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let first = now()
        let previews = events.withLock { $0.filter(\.draft).count }
        pipe.feed(.system, system + Data(count: 22_400), 6)

        // Jump forward over silence, then interleave a second overlapping pair.
        // Leave their tails pending to check that finish drains both sources.
        let overlap = 640 * 30
        for byte in stride(from: 0, to: max(mic.count, overlap + system.count), by: 640) {
            let time = 128 + Double(byte) / 32_000
            if byte < mic.count { pipe.feed(.mic, mic[byte..<min(byte + 640, mic.count)], time) }
            let j = byte - overlap
            if j >= 0, j < system.count {
                pipe.feed(.system, system[j..<min(j + 640, system.count)], time)
            }
        }
        await pipe.finish()
        let delivered = events.withLock { $0 }
        pipe.feed(.mic, mic, 200)
        await pipe.finish()
        try check(events.withLock { $0 } == delivered, "Поступили реплики после остановки.")
        let errors = warnings.withLock { $0 }
        try check(errors.isEmpty, errors.joined(separator: " "))
        let lines = delivered.filter { !$0.draft }.sorted(by: Line.ordered)
        record.lines = lines
        record.duration = archive.audioLength(record)
        record.incomplete = false
        print(record.export("txt"))
        try check(lines.map(\.track) == [.mic, .system, .mic, .system], "Неверные метки дорожек.")
        for (line, start) in zip(lines, [0.0, 6, 128, 128.6]) {
            let keyword = line.track == .mic ? "проект" : "документ"
            try check(abs(line.start - start) < 0.6 && line.text.lowercased().contains(keyword),
                      "Ошибка распознавания или времени реплики «\(line.text)».")
        }
        try check(lines[2].end > lines[3].start, "Потеряно пересечение реплик.")
        let length = 128 * 32_000 + max(mic.count, overlap + system.count)
        try check(record.duration == Double(length) / 32_000, "Неверная общая длительность.")
        for (track, sound, start, repeatAt) in [(Track.mic, mic, 0, 128 * 32_000),
                                                (.system, system, 6 * 32_000, 128 * 32_000 + overlap)] {
            var expected = Data(count: length)
            expected.replaceSubrange(start..<(start + sound.count), with: sound)
            expected.replaceSubrange(repeatAt..<(repeatAt + sound.count), with: sound)
            let wav = try Data(contentsOf: archive.audio(record.id, track))
            try check(wav == SpeechBridge.header(bytes: length, rate: 16_000) + expected,
                      "Потеря аудио на дорожке «\(track.name)».")
        }
        try archive.save(record)
        let (records, broken) = try archive.load()
        try check(broken == 0 && records.count == 1 && records.first?.lines == lines,
                  "Стенограмма изменилась после сохранения.")
        print(String(format: "LocalSpeech OK · синтез и импорт %.2f с · черновиков %d · от конца подачи первой фразы до текста %.2f с · всего %.2f с",
                     liveStart - started, previews, first - speechEnd, now() - started))
    }
}
