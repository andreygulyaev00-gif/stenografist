import Foundation

struct ImportTests {
    static func run() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }

        // Synthetic stereo at 48 kHz exercises downmixing and resampling.
        // Leave the M4A index at the end so importing it requires a seek.
        for ext in ["wav", "mp3", "m4a", "aac", "flac", "ogg", "opus"] {
            let url = folder.appendingPathComponent("Тест 1." + ext)
            let encoder = Process()
            encoder.executableURL = URL(fileURLWithPath: SpeechBridge.ffmpegPath)
            encoder.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
            let codec = ext == "ogg" || ext == "opus" ? ["-c:a", "libopus"] : []
            encoder.arguments = ["-nostdin", "-v", "error", "-f", "lavfi", "-i",
                                 "sine=frequency=440:sample_rate=48000:duration=1.5",
                                 "-ac", "2"] + codec + [url.path]
            try encoder.run()
            encoder.waitUntilExit()
            precondition(encoder.terminationStatus == 0, ext)
            let bytes = try measure(url)
            // ADTS includes encoder delay and padding.
            precondition(abs(bytes - 48_000) <= (ext == "aac" ? 2048 : 64), ext)
        }

        // One-hour sparse recording with a stale header, one final sample and
        // a torn byte. No fixture or decoded data is held in memory in full.
        let long = folder.appendingPathComponent("interrupted.wav")
        let bytes = 3600 * 32_000 + 2
        try SpeechBridge.header(bytes: 32_000, rate: 16_000).write(to: long)
        let writer = try FileHandle(forWritingTo: long)
        try writer.seek(toOffset: UInt64(44 + bytes - 2))
        try writer.write(contentsOf: Data([0x34, 0x12, 0xff]))
        try writer.close()
        var received = 0
        try AudioImport.read(long) { block, seconds in
            precondition(seconds == Double(received) / 32_000 && (1...32_000).contains(block.count))
            received += block.count
            if received == bytes { precondition(block.suffix(2).elementsEqual([0x34, 0x12])) }
        }
        precondition(received == bytes)

        let link = folder.appendingPathComponent("link.wav")
        try fm.createSymbolicLink(at: link, withDestinationURL: long)
        let bad = folder.appendingPathComponent("corrupt.ogg")
        try Data("OggS invalid file".utf8).write(to: bad)
        for url in [link, bad, URL(string: "https://example.invalid/audio.wav")!] {
            do {
                try AudioImport.read(url) { _, _ in preconditionFailure("Unexpected audio") }
                preconditionFailure("Unexpected success")
            } catch {
                precondition(error.localizedDescription.contains("файл"))
            }
        }
    }

    private static func measure(_ url: URL) throws -> Int {
        var received = 0, peak = Int16(0)
        try AudioImport.read(url) { block, seconds in
            precondition(seconds == Double(received) / 32_000)
            precondition((2...32_000).contains(block.count) && block.count.isMultiple(of: 2))
            peak = max(peak, block.withUnsafeBytes { $0.bindMemory(to: Int16.self).max() ?? 0 })
            received += block.count
        }
        precondition(peak > 100)
        return received
    }
}
