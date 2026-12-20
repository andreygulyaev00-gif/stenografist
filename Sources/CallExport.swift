import Darwin
import Foundation

/// Archive tracks already share a clock. Keep each side intact in a separate
/// stereo channel, including overlapping speech and gaps in either track.
enum CallExport {
    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
    private static let unreadable = Failure("Не удалось прочитать дорожки созвона. Проверь файлы записи.")
    private static let cannotSave = Failure("Не удалось сохранить WAV. Проверь права на папку и свободное место.")
    private static let tooLong = Failure("Стереозапись превышает лимит WAV в 4 ГиБ. Сохрани дорожки по отдельности.")
    private static let rate = 16_000

    private struct Source {
        let file: FileHandle
        let info: stat
        let bytes: Int

        init(_ url: URL) throws {
            let path = url.path
            let local = path.hasPrefix("/tmp/") || path.hasPrefix("/var/folders/") ? "/private" + path : path
            let fd = Darwin.open(local, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { throw unreadable }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var metadata = stat()
            guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
                  metadata.st_size >= 44 else { throw unreadable }
            // Recover complete samples written after the last header checkpoint.
            let count = Int(metadata.st_size - 44) & ~1
            guard count <= (Int(UInt32.max) - 44) / 2 else { throw tooLong }
            guard let h = try? handle.read(upToCount: 44), h.count == 44 else { throw unreadable }
            let declared = h.withUnsafeBytes {
                Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self)))
            }
            guard declared <= count, declared.isMultiple(of: 2),
                  h == SpeechBridge.header(bytes: declared, rate: rate) else { throw unreadable }
            file = handle
            info = metadata
            bytes = count
        }
    }

    static func write(mic: URL, system: URL, to url: URL) throws {
        guard [mic, system, url].allSatisfy({
            $0.isFileURL && ["", "localhost"].contains($0.host ?? "") && !$0.path.utf8.contains(0)
        }), !url.hasDirectoryPath else { throw cannotSave }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let sources = try [Source(mic), Source(system)]
        defer { for source in sources { try? source.file.close() } }
        let length = max(sources[0].bytes, sources[1].bytes)
        guard length > 0 else { throw Failure("В записи нет аудио для экспорта.") }

        // Pin the destination directory. Publish only after all reads, writes,
        // sync and close succeeded. A failed export leaves the old file intact.
        let directory = Darwin.open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw cannotSave }
        defer { Darwin.close(directory) }
        let name = url.lastPathComponent
        func checkDestination() throws {
            var existing = stat()
            if fstatat(directory, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
                guard existing.st_mode & S_IFMT == S_IFREG,
                      !sources.contains(where: {
                          $0.info.st_dev == existing.st_dev && $0.info.st_ino == existing.st_ino
                      }) else { throw Failure("Выбери другое имя файла, чтобы сохранить исходные дорожки.") }
            } else if errno != ENOENT { throw cannotSave }
        }
        try checkDestination()
        let temporary = ".Stenografist-\(UUID().uuidString).tmp"
        let fd = openat(directory, temporary, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw cannotSave }
        let out = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            var header = SpeechBridge.header(bytes: length * 2, rate: rate)
            header.withUnsafeMutableBytes { raw in
                raw.storeBytes(of: UInt16(2).littleEndian, toByteOffset: 22, as: UInt16.self)
                raw.storeBytes(of: UInt32(rate * 4).littleEndian, toByteOffset: 28, as: UInt32.self)
                raw.storeBytes(of: UInt16(4).littleEndian, toByteOffset: 32, as: UInt16.self)
            }
            try out.write(contentsOf: header)
            let chunk = 32_768
            for offset in stride(from: 0, to: length, by: chunk) {
                try autoreleasepool {
                    let size = min(chunk, length - offset)
                    var stereo = Data(count: size * 2) // zero-filled beyond the shorter track
                    for (channel, source) in sources.enumerated() {
                        let amount = min(size, source.bytes - offset)
                        guard amount > 0 else { continue }
                        guard let pcm = try? source.file.read(upToCount: amount),
                              pcm.count == amount else { throw unreadable }
                        stereo.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                            pcm.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                                for i in stride(from: 0, to: amount, by: 2) {
                                    let j = 2 * i + 2 * channel
                                    dst[j] = src[i]
                                    dst[j + 1] = src[i + 1]
                                }
                            }
                        }
                    }
                    try out.write(contentsOf: stereo)
                }
            }
            try out.synchronize()
            try out.close()
            try checkDestination()
            guard renameat(directory, temporary, directory, name) == 0 else { throw cannotSave }
        } catch {
            try? out.close()
            unlinkat(directory, temporary, 0)
            throw (error as? Failure) ?? cannotSave
        }
    }
}
