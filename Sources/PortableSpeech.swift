import Darwin
import Foundation

/// One Python child per app, one request at a time. The only transport is a pair
/// of inherited pipes. Closing the app gives the worker EOF on standard input.
final class PortableSpeech: @unchecked Sendable {
    static let shared = PortableSpeech()
    static let overridePath = ProcessInfo.processInfo.environment["STENOGRAFIST_RUNTIME"]
    private let lock = NSLock()
    private var worker: Worker?
    private init() {}

    private enum Failure: LocalizedError {
        case path, setup, unavailable, timeout, protocolError, worker(String)
        var errorDescription: String? {
            switch self {
            case .path: return "STENOGRAFIST_RUNTIME должен содержать абсолютный путь к папке Runtime."
            case .setup: return "Для работы моделей запусти bash setup.sh из папки релиза и перезапусти приложение."
            case .unavailable: return "Локальный обработчик речи недоступен. Проверь установку через bash setup.sh."
            case .timeout: return "Модель не ответила вовремя. Повтори попытку."
            case .protocolError: return "Некорректный ответ обработчика речи. Обнови его через bash setup.sh."
            case .worker("missing_tts"): return "Для озвучки нужна модель Silero. Для некоммерческого использования запусти bash setup.sh --with-silero."
            case .worker("integrity"): return "Проверка модели не пройдена. Переустанови её через bash setup.sh."
            case .worker("invalid"): return "Не удалось обработать входные данные. Проверь звук или текст."
            case .worker("stt"): return "GigaAM не удалось распознать речь. Проверь модель и повтори попытку."
            case .worker("tts"): return "Silero не удалось озвучить текст. Попробуй более короткую фразу."
            case .worker: return Failure.unavailable.errorDescription
            }
        }
    }

    func request(_ body: Data, timeout: Int) throws -> Data {
        try lock.withLock {
            if worker?.process.isRunning != true { worker = try Worker() }
            guard let worker else { throw Failure.unavailable }
            let reply: Data
            do {
                reply = try worker.exchange(body, timeout: timeout)
                guard reply.first == 43 || reply.first == 45 else { throw Failure.protocolError }
            } catch {
                // Discard the stream after any framing error, timeout or broken pipe.
                self.worker = nil
                throw error
            }
            if reply.first == 45 {
                throw Failure.worker(String(decoding: reply.dropFirst().prefix(32), as: UTF8.self))
            }
            return Data(reply.dropFirst())
        }
    }

    private final class Worker {
        let process = Process()
        private let input = Pipe()
        private let output = Pipe()

        init() throws {
            let fm = FileManager.default
            let root: URL
            if let path = PortableSpeech.overridePath {
                guard path.hasPrefix("/") else { throw Failure.path }
                root = URL(fileURLWithPath: path, isDirectory: true)
            } else {
                root = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Стенографист/Runtime")
            }
            let python = root.appendingPathComponent("venv/bin/python3")
            let script = root.appendingPathComponent("worker.py")
            guard fm.isExecutableFile(atPath: python.path), fm.isReadableFile(atPath: script.path)
                else { throw Failure.setup }
            let writer = input.fileHandleForWriting.fileDescriptor
            // Suppress SIGPIPE on this descriptor alone. A crash must never kill the app.
            guard fcntl(writer, F_SETNOSIGPIPE, 1) == 0 else { throw Failure.unavailable }
            for fd in [writer, output.fileHandleForReading.fileDescriptor] {
                let flags = fcntl(fd, F_GETFL)
                guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
                      fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw Failure.unavailable }
            }
            process.executableURL = python
            process.arguments = ["-I", "-B", "-u", script.path]
            process.currentDirectoryURL = root
            process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8",
                                   "HOME": fm.homeDirectoryForCurrentUser.path,
                                   "TMPDIR": fm.temporaryDirectory.path]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { throw Failure.unavailable }
        }

        deinit {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
        }

        // Frame = uint32 big-endian length, then a one-byte opcode and payload.
        func exchange(_ payload: Data, timeout: Int) throws -> Data {
            let deadline = DispatchTime.now() + .seconds(timeout)
            var size = UInt32(payload.count).bigEndian
            var packet = withUnsafeBytes(of: &size) { Data($0) }
            packet.append(payload)
            try transfer(&packet, writing: true, deadline: deadline)
            var header = Data(count: 4)
            try transfer(&header, writing: false, deadline: deadline)
            let count = header.reduce(0) { ($0 << 8) | Int($1) }
            guard (1...12 * 1024 * 1024).contains(count) else { throw Failure.protocolError }
            var result = Data(count: count)
            try transfer(&result, writing: false, deadline: deadline)
            return result
        }

        private func transfer(_ data: inout Data, writing: Bool, deadline: DispatchTime) throws {
            let fd = (writing ? input.fileHandleForWriting : output.fileHandleForReading).fileDescriptor
            var state = pollfd(fd: fd, events: Int16(writing ? POLLOUT : POLLIN), revents: 0)
            try data.withUnsafeMutableBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let now = DispatchTime.now().uptimeNanoseconds
                    guard now < deadline.uptimeNanoseconds else { throw Failure.timeout }
                    let ms = (deadline.uptimeNanoseconds - now + 999_999) / 1_000_000
                    let ready = poll(&state, 1, Int32(clamping: ms))
                    if ready < 0 && errno == EINTR { continue }
                    guard ready != 0 else { throw Failure.timeout }
                    guard ready > 0, state.revents & state.events != 0 else { throw Failure.unavailable }
                    let ptr = raw.baseAddress!.advanced(by: offset)
                    let bytes = writing ? Darwin.write(fd, ptr, raw.count - offset)
                                        : Darwin.read(fd, ptr, raw.count - offset)
                    if bytes < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                    guard bytes > 0 else { throw Failure.unavailable }
                    offset += bytes
                }
            }
        }
    }
}
