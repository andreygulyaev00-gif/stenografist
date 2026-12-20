import Foundation

enum Track: String, Codable, CaseIterable {
    case mic, system
    var name: String { self == .mic ? "Я" : "Собеседники" }
}

struct Line: Codable, Identifiable, Equatable {
    let id: UUID
    let track: Track
    let start: Double
    let end: Double
    var text: String
    var draft: Bool

    static func ordered(_ a: Self, _ b: Self) -> Bool {
        if a.start != b.start { return a.start < b.start }
        if a.track != b.track { return a.track == .mic }
        return a.id.uuidString < b.id.uuidString
    }
}

func clock(_ seconds: Double, millis: Bool = false) -> String {
    let n = Int((max(0, seconds) * 1000).rounded())
    return String(format: "%02d:%02d:%02d", n / 3600000, n / 60000 % 60, n / 1000 % 60)
        + (millis ? String(format: ",%03d", n % 1000) : "")
}

enum Kind: String, Codable {
    case note = "Диктофон"
    case call = "Созвон"
    case file = "Аудиофайл"
    var tracks: [Track] { self == .call ? [.mic, .system] : [.mic] }
    var symbol: String {
        switch self {
        case .note: return "mic.fill"
        case .call: return "phone.fill"
        case .file: return "waveform"
        }
    }
}

struct Record: Identifiable, Codable {
    let id: UUID
    var title: String
    let kind: Kind
    let date: Date
    var duration = 0.0
    var lines: [Line] = []
    var incomplete = true

    var when: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMMM yyyy, HH:mm"
        return f.string(from: date)
    }
    var plain: String { lines.map(\.text).joined(separator: " ") }

    func export(_ ext: String) -> String {
        let finished = lines.filter { !$0.draft && !$0.text.isEmpty }.sorted(by: Line.ordered)
        if ext == "srt" {
            return finished.enumerated().map { index, line in
                let who = kind == .call ? line.track.name + ": " : ""
                let end = max(line.end, line.start + 0.001)
                let words = line.text.split(whereSeparator: \.isNewline).joined(separator: " ")
                return "\(index+1)\n\(clock(line.start, millis: true)) --> \(clock(end, millis: true))\n\(who)\(words)\n"
            }.joined(separator: "\n")
        }
        let md = ext == "md"
        let heading = (md ? "# " : "") + title + "\n\n" + when + " · " + clock(duration)
        return heading + "\n\n" + finished.map { line in
            var who = "[\(clock(line.start))]"
            if kind == .call { who += " " + line.track.name }
            return (md ? "**\(who)**" : who) + "  " + line.text
        }.joined(separator: md ? "\n\n" : "\n") + "\n"
    }
}

struct Archive {
    let root: URL
    init(_ url: URL? = nil) {
        root = url ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Стенографист/Записи", isDirectory: true)
    }
    func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    func audio(_ id: UUID, _ track: Track) -> URL { folder(id).appendingPathComponent(track.rawValue + ".wav") }
    private func metadata(_ id: UUID) -> URL { folder(id).appendingPathComponent("record.json") }

    func create(_ record: Record) throws {
        try FileManager.default.createDirectory(at: folder(record.id), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try save(record)
    }
    func save(_ record: Record) throws {
        var stable = record
        stable.lines.removeAll { $0.draft }
        try JSONEncoder().encode(stable).write(to: metadata(record.id), options: .atomic)
    }
    func load() throws -> ([Record], Int) {
        guard FileManager.default.fileExists(atPath: root.path) else { return ([], 0) }
        let contents = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        var broken = 0
        var records = [Record]()
        for dir in contents {
            guard let id = UUID(uuidString: dir.lastPathComponent) else { continue }
            guard let data = try? Data(contentsOf: metadata(id)),
                  var item = try? JSONDecoder().decode(Record.self, from: data), item.id == id else {
                broken += 1
                continue
            }
            if item.incomplete { item.duration = max(item.duration, audioLength(item)) }
            records.append(item)
        }
        return (records.sorted { $0.date > $1.date }, broken)
    }
    func audioLength(_ record: Record) -> Double {
        record.kind.tracks.map { track in
            let bytes = (try? audio(record.id, track).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return Double(max(0, bytes - 44)) / 32000
        }.max() ?? 0
    }
}
