import Darwin
import Foundation

/// Blocking, bounded-memory import. Each callback receives mono 16 kHz PCM16LE
/// and its start time from the sample count, independent of decoding speed.
enum AudioImport {
    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private static let badFile = Failure("Выбери обычный локальный аудиофайл без символических ссылок.")
    private static let badAudio = Failure("Не удалось прочитать аудио. Проверь формат и целостность файла.")
    private static let stalled = Failure("Декодер долго не отвечает. Проверь файл и повтори импорт.")

    // Only fixed demuxers and audio decoders. No automatic playlist detection.
    private static let formats: [String: (demuxer: String, codecs: String)] = [
        "wav": ("wav", "pcm_s16le,pcm_s24le,pcm_s32le,pcm_f32le,pcm_u8"),
        "mp3": ("mp3", "mp3,mp3float"),
        "ogg": ("ogg", "opus,vorbis,flac"),
        "opus": ("ogg", "opus"),
        "flac": ("flac", "flac"),
        "m4a": ("mov", "aac,alac"),
        "aac": ("aac", "aac")
    ]

    static func read(_ url: URL, emit: (Data, Double) throws -> Void) throws {
        guard url.isFileURL, ["", "localhost"].contains(url.host ?? ""),
              !url.path.utf8.contains(0) else { throw badFile }
        guard let format = formats[url.pathExtension.lowercased()] else {
            throw Failure("Выбери файл WAV, MP3, OGG, Opus, FLAC, M4A или AAC.")
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let local = url.path.hasPrefix("/tmp/") || url.path.hasPrefix("/var/folders/")
            ? URL(fileURLWithPath: "/private" + url.path) : url
        let fd = local.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        }
        guard fd >= 0 else { throw badFile }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw badFile }
        guard info.st_size >= 12 else { throw badAudio }

        if format.demuxer == "wav", let header = try? input.read(upToCount: 44),
           isRecorderWave(header, fileSize: info.st_size) {
            // Recover complete samples even when a crash left the length fields stale.
            let bytes = Int(info.st_size - 44) & ~1
            try stream(fd, bytes: bytes, emit: emit)
            return
        }
        guard lseek(fd, 0, SEEK_SET) == 0 else { throw badFile }
        try decode(input, demuxer: format.demuxer, codecs: format.codecs, emit: emit)
    }

    /// The recorder writes one 44-byte header followed only by PCM. A WAVE
    /// with metadata chunks after 'data' has a larger RIFF size and needs parsing.
    private static func isRecorderWave(_ h: Data, fileSize: Int64) -> Bool {
        guard h.count == 44 else { return false }
        let declared = h.withUnsafeBytes {
            Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self)))
        }
        guard declared <= fileSize - 44, declared <= Int(UInt32.max) - 36 else { return false }
        return h == SpeechBridge.header(bytes: declared, rate: 16_000)
    }

    private static func decode(_ input: FileHandle, demuxer: String, codecs: String,
                               emit: (Data, Double) throws -> Void) throws {
        // fd: keeps stdin seekable for M4A with metadata at the end. The child
        // never sees the original path. Its only pipe is stdout, so a slow
        // recognizer naturally bounds how far ahead the decoder can run.
        let child = Process(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: SpeechBridge.ffmpegPath)
        child.arguments = [
            "-nostdin", "-v", "error", "-xerror", "-max_alloc", "33554432",
            "-filter_threads", "1", "-threads", "1", "-protocol_whitelist", "fd",
            "-f", demuxer, "-codec_whitelist", codecs, "-fd", "0", "-i", "fd:",
            "-map", "0:a:0", "-vn", "-sn", "-dn", "-ac", "1", "-ar", "16000",
            "-f", "s16le", "pipe:1"
        ]
        child.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        child.currentDirectoryURL = URL(fileURLWithPath: "/")
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in done.signal() }
        do { try child.run() } catch {
            throw Failure(SpeechBridge.missingFFmpeg)
        }
        defer {
            try? output.fileHandleForReading.close()
            if child.isRunning {
                child.terminate()
                if done.wait(timeout: .now() + 2) == .timedOut && child.isRunning {
                    _ = Darwin.kill(child.processIdentifier, SIGKILL)
                }
            }
        }
        try stream(output.fileHandleForReading.fileDescriptor, bytes: nil, emit: emit)
        guard done.wait(timeout: .now() + 10) == .success else { throw stalled }
        guard child.terminationStatus == 0 else { throw badAudio }
    }

    /// Read at most 256 ms at a time. Pipes can split a sample across reads.
    /// The timeout runs only while waiting for the decoder, never inside emit.
    private static func stream(_ fd: Int32, bytes: Int?, emit: (Data, Double) throws -> Void) throws {
        var sent = 0
        var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while sent < (bytes ?? Int.max) {
            let size = min(8192, (bytes ?? Int.max) - sent)
            var block = Data(count: size)
            var filled = 0
            while filled < size {
                if bytes == nil {
                    let ready = poll(&pollFD, 1, 30_000)
                    if ready < 0 && errno == EINTR { continue }
                    guard ready != 0 else { throw stalled }
                    guard ready > 0 else { throw badAudio }
                }
                let n = block.withUnsafeMutableBytes { raw in
                    Darwin.read(fd, raw.baseAddress!.advanced(by: filled), size - filled)
                }
                if n < 0 && errno == EINTR { continue }
                guard n >= 0 else { throw badAudio }
                if n == 0 { break }
                filled += n
            }
            guard filled.isMultiple(of: 2), bytes == nil || filled == size else { throw badAudio }
            if filled > 0 {
                block.count = filled
                try emit(block, Double(sent) / 32_000)
                sent += filled
            }
            if filled < size { break }
        }
        guard sent > 0 else { throw badAudio }
    }
}
