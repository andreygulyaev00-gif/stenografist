import Darwin
import Foundation

/// Blocking calls. Invoke on a background queue, never on the SwiftUI main actor.
enum SpeechBridge {
    private static let client = "/usr/local/bin/localspeech"
    private static let useService = PortableSpeech.overridePath == nil &&
        FileManager.default.isExecutableFile(atPath: client)
    static let ffmpegPath: String = {
        var choices = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
        if PortableSpeech.overridePath == nil { choices.insert("/Library/LocalSpeech/bin/ffmpeg", at: 0) }
        return choices.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) ?? choices[0]
    }()
    static let missingFFmpeg = "Не удалось запустить FFmpeg. Установи его через brew install ffmpeg и перезапусти приложение."
    private static let maxReply = 12 * 1024 * 1024
    private static let maxPCM = 120 * 16_000 * 2

    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private static let badAudio = Failure("Не удалось прочитать аудио. Проверь формат, целостность файла и длительность от 0,1 до 120 секунд.")
    private static let badFile = Failure("Не удалось открыть файл. Выбери обычный локальный файл без ссылок.")
    private static let longText = Failure("Сократи текст до 1200 знаков.")
    private static let busy = Failure("Служба не ответила вовремя. Повтори попытку через минуту.")
    private static let offline = Failure("Не удалось подключиться к LocalSpeech. Проверь службу на Mac.")
    private static let temporary = Failure("Не удалось подготовить временные данные. Проверь свободное место на Mac.")

    static func synthesize(text: String, speaker: String, format: String) throws -> Data {
        guard ["baya", "aidar", "kseniya", "xenia", "eugene"].contains(speaker),
              ["wav", "ogg"].contains(format) else { throw Failure("Выбери голос и звуковой формат.") }
        try checkText(text)
        let result: Data
        if useService {
            result = try run(client, ["tts", "--format", format, "--speaker", speaker], input: Data(text.utf8))
        } else {
            var body = Data("t\(speaker)\0".utf8)
            body.append(contentsOf: text.utf8)
            let wave = try PortableSpeech.shared.request(body, timeout: 180)
            result = format == "ogg" ? try ogg(wave: wave) : wave
        }
        guard format == "wav" ? isVoiceWave(result) : isOpus(result) else {
            throw Failure("Служба вернула некорректную аудиозапись.")
        }
        return result
    }

    static func recognize(_ wav: Data) throws -> String {
        guard wav.count > 44, wav.count <= 44 + maxPCM else { throw badAudio }
        let result = useService
            ? try run(client, ["stt"], input: wav, timeout: 25)
            : try PortableSpeech.shared.request(Data("s".utf8) + wav, timeout: 60)
        guard let text = String(data: result, encoding: .utf8) else {
            throw Failure("Некорректный ответ от модели распознавания.")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func readText(url: URL) throws -> String {
        guard ["txt", "md"].contains(url.pathExtension.lowercased()) else {
            throw Failure("Выбери текстовый файл TXT или MD в кодировке UTF-8.")
        }
        let bytes = try load(url, limit: 4803, tooLarge: longText)
        let offset = bytes.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
        guard let text = String(data: bytes.dropFirst(offset), encoding: .utf8) else {
            throw Failure("Не удалось прочитать текст. Сохрани файл в кодировке UTF-8.")
        }
        try checkText(text)
        return text
    }

    /// Convert exactly the PCM returned by Silero. No second synthesis.
    static func ogg(wave: Data) throws -> Data {
        guard isVoiceWave(wave) else { throw Failure("Для экспорта сначала озвучь текст.") }
        let result = try run(ffmpegPath, [
            "-nostdin", "-v", "error", "-xerror", "-max_alloc", "33554432",
            "-filter_threads", "1", "-threads", "1", "-protocol_whitelist", "pipe",
            "-f", "s16le", "-ar", "48000", "-ac", "1", "-i", "pipe:0",
            "-c:a", "libopus", "-b:a", "48k", "-f", "ogg", "pipe:1"
        ], input: wave.dropFirst(44), timeout: 20)
        guard isOpus(result) else { throw Failure("Не удалось создать файл OGG Opus.") }
        return result
    }

    private static func checkText(_ text: String) throws {
        guard text.unicodeScalars.count <= 1200 else { throw longText }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !text.utf8.contains(0) else { throw Failure("Введи непустой текст для озвучки.") }
    }

    private static func isOpus(_ data: Data) -> Bool {
        data.starts(with: "OggS".utf8) && data.prefix(160).range(of: Data("OpusHead".utf8)) != nil
    }

    private static func isVoiceWave(_ data: Data) -> Bool {
        data.count > 44 && data.count <= 44 + 120 * 48_000 * 2 && data.count.isMultiple(of: 2)
            && data.starts(with: header(bytes: data.count - 44, rate: 48_000))
    }

    // Standard mono signed 16-bit little-endian PCM. Matches Python's wave writer.
    static func header(bytes: Int, rate: Int) -> Data {
        var wav = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ x: T) {
            var value = x.littleEndian
            withUnsafeBytes(of: &value) { wav.append(contentsOf: $0) }
        }
        append(UInt32(36 + bytes))
        wav.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(rate))
        append(UInt32(rate * 2))
        append(UInt16(2))
        append(UInt16(16))
        wav.append(contentsOf: "data".utf8)
        append(UInt32(bytes))
        return wav
    }

    private static func load(_ url: URL, limit: Int, tooLarge: Failure) throws -> Data {
        guard url.isFileURL, ["", "localhost"].contains(url.host ?? ""),
              !url.path.utf8.contains(0) else { throw badFile }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let localURL = url.path.hasPrefix("/tmp/") ? URL(fileURLWithPath:"/private" + url.path) : url
        let fd = localURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        }
        guard fd >= 0 else { throw badFile }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { throw badFile }
        guard st.st_size <= limit else { throw tooLarge }
        let data = try? file.read(upToCount: limit + 1)
        guard let data, !data.isEmpty else { throw Failure("Файл пуст или недоступен для чтения.") }
        guard data.count <= limit else { throw tooLarge }
        guard data.count == st.st_size else { throw badFile }
        return data
    }

    // Private regular file descriptors avoid pipe deadlocks, even for long output.
    // Unlink before writing any user data so an interrupted call leaves no named file.
    private static func scratch() throws -> FileHandle {
        var path = FileManager.default.temporaryDirectory.appendingPathComponent("LocalSpeech.XXXXXX").path.utf8CString
        return try path.withUnsafeMutableBufferPointer { buf -> FileHandle in
            guard let ptr = buf.baseAddress else { throw temporary }
            let fd = mkstemp(ptr)
            guard fd >= 0 else { throw temporary }
            guard unlink(ptr) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
                Darwin.close(fd)
                throw temporary
            }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
    }

    private static func run(_ tool: String, _ args: [String], input: Data, timeout: Int = 180) throws -> Data {
        let source = try scratch(), output = try scratch(), errors = try scratch()
        defer { try? source.close(); try? output.close(); try? errors.close() }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: tool)
        child.arguments = args
        child.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        child.currentDirectoryURL = URL(fileURLWithPath: "/")
        child.standardInput = source
        child.standardOutput = output
        child.standardError = errors
        let done = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in done.signal() }
        do {
            try source.write(contentsOf: input)
            try source.seek(toOffset: 0)
        } catch { throw temporary }
        do { try child.run() } catch {
            if tool == ffmpegPath { throw Failure(missingFFmpeg) }
            throw offline
        }
        if done.wait(timeout: .now() + .seconds(timeout)) == .timedOut {
            if child.isRunning { child.terminate() }
            if done.wait(timeout: .now() + 2) == .timedOut && child.isRunning {
                _ = Darwin.kill(child.processIdentifier, SIGKILL)
            }
            throw busy
        }
        guard child.terminationStatus == 0 else {
            if tool == ffmpegPath { throw Failure("Не удалось создать файл OGG Opus.") }
            try? errors.seek(toOffset: 0)
            let message = String(decoding: (try? errors.read(upToCount: 4096)) ?? Data(), as: UTF8.self)
            if message.contains("время ожидания") { throw busy }
            if message.contains("нет доступа") || message.contains("forbidden") {
                throw Failure("У этой учётной записи нет доступа к LocalSpeech.")
            }
            if message.contains("invalid_audio_or_text") || message.contains("некорректный ввод") {
                if args.first == "stt" { throw badAudio }
                throw Failure("Не удалось озвучить текст. Сократи его и проверь, что в нём есть слова.")
            }
            if message.contains("speech_failed") {
                throw Failure("Ошибка обработки речи. Попробуй более короткий фрагмент.")
            }
            throw offline
        }
        do {
            try output.seek(toOffset: 0)
            if let data = try output.read(upToCount: maxReply + 1), data.count <= maxReply { return data }
        } catch { throw temporary }
        throw offline
    }

}
