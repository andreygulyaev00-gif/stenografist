import Foundation

/// Deterministic PCM and a fake recognizer. These tests never open a device.
enum PipelineTests {
    static func run() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await mutingAndCancellation(folder)
        try await tracks(folder)
        try await idleTrack(folder)
        try await backlog(folder)
        try await silenceAndErrors(folder)
        try await longImport(folder)
    }

    private static func mutingAndCancellation(_ root: URL) async throws {
        let folder = root.appendingPathComponent("mute")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        var lines = [Line]()
        let p = try LivePipeline(folder:folder,call:true,recognize: { _ in "привет" },
                                 onLine: { lines.append($0) },onLevel: { _,_ in },onWarning: { preconditionFailure($0) })
        let tone = Data(repeating:32,count:32000)
        p.muteMic(true)
        p.feed(.mic,tone,0)
        p.feed(.system,tone,0)
        p.muteMic(false)
        p.feed(.mic,tone,1)
        await p.finish()
        let audio = try Data(contentsOf:folder.appendingPathComponent("mic.wav"))
        precondition(audio.dropFirst(44) == Data(count:32000) + tone)
        precondition(lines.count == 2 && lines.first(where: { $0.track == .mic })?.start == 1)
        let q = try LivePipeline(folder:folder,call:false,recognize:{ _ in preconditionFailure("cancelled") },
                                 onLine:{ _ in preconditionFailure() },onLevel:{ _,_ in },onWarning:{ _ in },
                                 writeAudio:false,previews:false)
        q.feed(.mic,tone,0)
        q.cancelRecognition()
        await q.finish()
        precondition(q.isCancelled)
    }

    private static func tracks(_ folder: URL) async throws {
        var lines: [Line] = []
        var levels: [Track: [Double]] = [:]
        let preview = DispatchSemaphore(value: 0)
        let stream = try LivePipeline(folder: folder, call: true, recognize: { wav in
            precondition(wav.starts(with: SpeechBridge.header(bytes: wav.count - 44, rate: 16_000)))
            return wav.dropFirst(44).contains(23) ? "ответ" : "вопрос"
        }, onLine: { line in
            lines.append(line)
            if line.draft { preview.signal() }
        }, onLevel: { levels[$0, default: []].append($1) }, onWarning: { preconditionFailure($0) })
        let mic = folder.appendingPathComponent("mic.wav")
        let system = folder.appendingPathComponent("system.wav")
        let voice = Data(repeating: 12, count: 51_200)
        let reply = Data(repeating: 23, count: 7_616)
        for i in 0..<160 {
            stream.feed(.mic, voice[i*320..<(i+1)*320], Double(i) / 100)
        }
        precondition(preview.wait(timeout: .now() + 3) == .success)
        let checkpoint = try Data(contentsOf: mic)
        precondition(checkpoint.starts(with: SpeechBridge.header(bytes: 32_000, rate: 16_000)))
        stream.feed(.system, reply, 0.6)
        stream.feed(.mic, Data(count: 16_000), 1.6)
        stream.feed(.mic, voice.prefix(6_398), 2.1)
        stream.feed(.system, reply, 3.0)
        await stream.finish()
        let finals = lines.filter { !$0.draft }.sorted(by: Line.ordered)
        precondition(finals.map(\.text) == ["вопрос", "ответ", "вопрос", "ответ"])
        precondition(finals.map(\.start) == [0, 0.6, 2.1, 3.0])
        precondition(lines.first?.draft == true && finals.first?.id == lines.first?.id)
        precondition(levels[.mic]?.count == 22 && levels[.system]?.first ?? 0 > 0)
        let micData = try Data(contentsOf: mic)
        let systemData = try Data(contentsOf: system)
        let bytes = 96_000 + reply.count
        precondition(micData.starts(with: SpeechBridge.header(bytes: bytes, rate: 16_000)))
        precondition(micData.count == bytes + 44 && systemData.count == micData.count)
        precondition(systemData.dropFirst(44) == Data(count: 19_200) + reply + Data(count: 69_184) + reply)
        precondition(micData.dropFirst(44) == voice + Data(count: 16_000) + voice.prefix(6_398) + Data(count: bytes - 73_598))
        stream.feed(.mic, voice, 4)
        await stream.finish()
        let unchanged = try Data(contentsOf: mic)
        precondition(micData == unchanged)
    }

    private static func idleTrack(_ folder: URL) async throws {
        // SCStream can signal silence by sending no further system buffers.
        let finalized = DispatchSemaphore(value: 0)
        var lines: [Line] = []
        var warnings: [String] = []
        let stream = try LivePipeline(folder: folder, call: true, recognize: { _ in
            if !lines.isEmpty { throw CocoaError(.fileReadUnknown) }
            return "черновик"
        }, onLine: { line in
            lines.append(line)
            if !line.draft { finalized.signal() }
        }, onLevel: { _, _ in }, onWarning: { warnings.append($0) }, writeAudio: false)
        stream.feed(.system, Data(repeating: 7, count: 51_200), 3)
        precondition(finalized.wait(timeout: .now() + 4) == .success)
        await stream.finish()
        precondition(lines.count == 2 && lines[0].draft && !lines[1].draft)
        precondition(lines[0].id == lines[1].id && lines[1].text == "черновик")
        precondition(warnings.count == 1)
    }

    private static func backlog(_ folder: URL) async throws {
        var lines: [Line] = []
        var calls = 0
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let stream = try LivePipeline(folder: folder, call: false, recognize: { _ in
            calls += 1
            if calls == 1 {
                started.signal()
                precondition(resume.wait(timeout: .now() + 4) == .success)
            }
            return "окончательный текст"
        }, onLine: { lines.append($0) }, onLevel: { _, _ in }, onWarning: { preconditionFailure($0) },
        writeAudio: false)
        let voice = Data(repeating: 16, count: 51_200)
        stream.feed(.mic, voice, 0)
        precondition(started.wait(timeout: .now() + 3) == .success)
        stream.feed(.mic, voice + voice + Data(count: 16_000), 1.6)
        resume.signal()
        await stream.finish()
        precondition(calls == 2 && lines.count == 1 && !lines[0].draft && lines[0].end == 4.8)
    }

    private static func silenceAndErrors(_ folder: URL) async throws {
        var lines: [Line] = []
        var warnings: [String] = []
        var calls = 0
        let stream = try LivePipeline(folder: folder, call: false, recognize: { _ in
            calls += 1
            if calls == 1 { throw CocoaError(.fileReadUnknown) }
            return "вторая фраза"
        }, onLine: { lines.append($0) }, onLevel: { _, _ in }, onWarning: { warnings.append($0) },
        writeAudio: false, previews: false)
        let voice = Data(repeating: 4, count: 8_000)
        stream.feed(.system, voice, 0)
        stream.feed(.mic, Data(count: 96_000), 0)
        stream.feed(.mic, voice, 5)
        stream.feed(.mic, voice, 8)
        await stream.finish()
        precondition(calls == 2 && warnings.count == 1 && lines.last?.start == 8)
        precondition(lines.last?.text == "вторая фраза")
    }

    private static func longImport(_ folder: URL) async throws {
        var lines: [Line] = []
        let mic = folder.appendingPathComponent("mic.wav")
        let before = try Data(contentsOf: mic)
        let pipeline = try LivePipeline(folder: folder, call: false, recognize: { data in
            precondition(data.count <= 12 * 32_000 + 44)
            return "фраза"
        }, onLine: { lines.append($0) }, onLevel: { _, _ in }, onWarning: { preconditionFailure($0) },
        writeAudio: false, previews: false)
        let second = Data(repeating: 30, count: 32_000)
        for i in 0..<137 { pipeline.feed(.mic, second, Double(i)) }
        await pipeline.finish()
        let after = try Data(contentsOf: mic)
        precondition(before == after && lines.count == 13 && lines.last?.end == 137)
        precondition(!lines.contains(where: \.draft))
        for (one, two) in zip(lines, lines.dropFirst()) { precondition(one.end == two.start) }
    }
}
