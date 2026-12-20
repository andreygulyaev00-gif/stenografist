import AVFoundation
import Foundation

struct CallExportTests {
    static func run() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let mic = folder.appendingPathComponent("mic.wav")
        let system = folder.appendingPathComponent("system.wav")
        let target = folder.appendingPathComponent("Полный разговор.wav")
        let old = Data("original".utf8)
        try old.write(to: target)

        // The last two samples cross the streaming boundary. The last header
        // checkpoint predates them, and a final partial sample is incomplete.
        let left = SpeechBridge.header(bytes: 2, rate: 16_000) + Data([0x34, 0x12])
        var right = SpeechBridge.header(bytes: 32_768, rate: 16_000) + Data([0xff, 0xfe])
        right.append(Data(count: 32_766))
        right.append(contentsOf: [1, 2, 3, 4, 5])
        try left.write(to: mic)
        try right.write(to: system)
        try CallExport.write(mic: mic, system: system, to: target)
        let result = try Data(contentsOf: target)
        precondition(result.count == 44 + 32_772 * 2)
        precondition(result[44..<48].elementsEqual([0x34, 0x12, 0xff, 0xfe]))
        precondition(result.suffix(8).elementsEqual([0, 0, 1, 2, 0, 0, 3, 4]))
        let audio = try AVAudioFile(forReading: target)
        precondition(audio.fileFormat.sampleRate == 16_000 && audio.fileFormat.channelCount == 2)
        precondition(audio.fileFormat.commonFormat == .pcmFormatInt16 && audio.length == 16_386)

        func reject(_ destination: URL) throws {
            do {
                try CallExport.write(mic: mic, system: system, to: destination)
                preconditionFailure("Export must fail")
            } catch {
                precondition(error is LocalizedError)
            }
        }
        try reject(mic)
        try reject(system)
        let alias = folder.appendingPathComponent("alias.wav")
        try fm.linkItem(at: mic, to: alias)
        try reject(alias)
        let micAfter = try Data(contentsOf: mic), systemAfter = try Data(contentsOf: system)
        precondition(micAfter == left && systemAfter == right)

        try SpeechBridge.header(bytes: 0, rate: 16_000).write(to: system)
        try CallExport.write(mic: mic, system: system, to: target)
        let mono = try Data(contentsOf: target)
        precondition(mono.count == 48 && mono.suffix(4).elementsEqual([0x34, 0x12, 0, 0]))

        // Truncated source and oversized sparse file both preserve an existing export.
        try SpeechBridge.header(bytes: 2, rate: 16_000).write(to: system)
        try reject(target)
        let writer = try FileHandle(forWritingTo: system)
        try writer.seek(toOffset: 44 + 2_147_483_648)
        try writer.write(contentsOf: Data([0, 0]))
        try writer.close()
        try reject(target)
        let unchanged = try Data(contentsOf: target)
        precondition(unchanged == mono)
    }
}
