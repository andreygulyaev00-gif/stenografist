import Foundation
import Darwin

private let rate = 16_000
private let wavLimit = (Int(UInt32.max) - 36) / 2

/// feed runs on a capture or import queue. The recognizer never runs there.
// All mutable stream state is isolated on input, including finish and idle checks.
final class LivePipeline: @unchecked Sendable {
    private let input = DispatchQueue(label: "Stenografist.input", qos: .userInitiated)
    private let decoder: DecoderQueue
    private var channels: [Track: Channel] = [:]
    private var watchdog: DispatchSourceTimer?
    private var stopped = false
    private var silentMic = false

    func muteMic(_ value: Bool) { input.sync { silentMic = value } }
    func cancelRecognition() { decoder.cancel() }
    var isCancelled: Bool { decoder.isCancelled }

    init(folder: URL, call: Bool, recognize: @escaping (Data) throws -> String,
         onLine: @escaping (Line) -> Void, onLevel: @escaping (Track, Double) -> Void,
         onWarning: @escaping (String) -> Void, writeAudio: Bool = true, previews: Bool = true) throws {
        decoder = DecoderQueue(recognize, onLine, onWarning, previews)
        for track in (call ? Track.allCases : [.mic]) {
            let url = folder.appendingPathComponent(track.rawValue + ".wav")
            let file = writeAudio ? try TrackFile(url) : nil
            channels[track] = Channel(track: track, file: file, decoder: decoder, onLevel: onLevel)
        }
        // ScreenCaptureKit may stop sending packets altogether during silence.
        if previews {
            let timer = DispatchSource.makeTimerSource(queue: input)
            timer.schedule(deadline: .now() + 0.2, repeating: 0.2)
            timer.setEventHandler { [weak self] in
                guard let self, !self.stopped else { return }
                for channel in self.channels.values { channel.checkIdle() }
            }
            watchdog = timer
            timer.resume()
        }
    }

    /// Intertrack timestamps share a common origin, in seconds.
    func feed(_ track: Track, _ pcm: Data, _ start: Double) {
        input.sync {
            guard !stopped, !pcm.isEmpty, let stream = channels[track] else { return }
            guard start.isFinite, start >= 0, start <= Double(wavLimit) / Double(rate),
                  pcm.count.isMultiple(of: 2) else {
                decoder.warning("Пропущен фрагмент с неверным форматом или временем.")
                return
            }
            stream.append(silentMic && track == .mic ? Data(count:pcm.count) : pcm, at: Int((start * Double(rate)).rounded()))
        }
    }

    func finish() async {
        await withCheckedContinuation { done in
            input.async { [self] in
                if !stopped {
                    stopped = true
                    watchdog?.cancel()
                    watchdog = nil
                    let length = channels.values.map(\.length).max() ?? 0
                    for channel in channels.values {
                        channel.flush()
                        channel.finishFile(at: length)
                    }
                    channels.removeAll()
                }
                decoder.queue.async { done.resume() }
            }
        }
    }
}

/// Positional I/O lets queued jobs read immutable sample ranges while capture
/// extends the file. Holes between packets and trailing gaps read back as zeros.
private final class TrackFile {
    private let fd: Int32
    private var checkpoint = 0

    init(_ url: URL) throws {
        fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        try header(0)
    }
    deinit { Darwin.close(fd) }

    private func write(_ data: Data, at byte: Int) throws {
        try data.withUnsafeBytes { bytes in
            var pos = 0
            while pos < data.count {
                let count = pwrite(fd, bytes.baseAddress! + pos, data.count - pos, off_t(byte + pos))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw CocoaError(.fileWriteUnknown) }
                pos += count
            }
        }
    }

    private func header(_ samples: Int) throws {
        try write(SpeechBridge.header(bytes: samples * 2, rate: rate), at: 0)
        checkpoint = samples
    }

    func append(_ pcm: Data, at sample: Int) throws {
        try write(pcm, at: 44 + 2 * sample)
        let end = sample + pcm.count / 2
        // Keep a playable WAV even if the app is interrupted.
        if end - checkpoint >= rate { try header(end) }
    }

    func finish(_ length: Int) throws {
        guard ftruncate(fd, off_t(44 + 2 * length)) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try header(length)
    }

    func read(from start: Int, count: Int) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { bytes in
            var pos = 0
            while pos < count {
                let size = pread(fd, bytes.baseAddress! + pos, count - pos, off_t(44 + 2 * start + pos))
                if size < 0 && errno == EINTR { continue }
                guard size > 0 else { throw CocoaError(.fileReadUnknown) }
                pos += size
            }
        }
        return data
    }
}

/// A single LocalSpeech worker handles both sources. A slow worker queues only
/// time ranges in live mode. Imports apply backpressure to the file reader.
private final class DecoderQueue {
    let queue = DispatchQueue(label: "Stenografist.transcription", qos: .userInitiated)
    let live: Bool
    let warning: (String) -> Void
    private let recognize: (Data) throws -> String
    private let deliver: (Line) -> Void
    private let slots = DispatchSemaphore(value: 6)
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
    private var latest: [Track: UUID] = [:]
    private var drafts: [Track: Line] = [:]
    private var failed = false

    init(_ recognize: @escaping (Data) throws -> String, _ deliver: @escaping (Line) -> Void,
         _ warning: @escaping (String) -> Void, _ live: Bool) {
        self.recognize = recognize
        self.deliver = deliver
        self.warning = warning
        self.live = live
    }

    func submit(_ line: Line, file: TrackFile?, start: Int, audio: Data) {
        guard !isCancelled else { return }
        let ticket = UUID()
        lock.withLock { latest[line.track] = ticket }
        let count = audio.count
        let source = live ? file : nil
        // Retain at most six segments when importing or if disk writing fails.
        if source == nil {
            if live {
                guard slots.wait(timeout: .now()) == .success else {
                    if !line.draft {
                        queue.async { [self] in
                            fallback(line)
                            warning("Без записи на диск очередь переполнена. Пропущен фрагмент стенограммы.")
                        }
                    }
                    return
                }
            } else {
                slots.wait()
            }
        }
        let memory = source == nil ? audio : Data()
        queue.async { [self] in
            defer { if source == nil { slots.signal() } }
            func current() -> Bool { lock.withLock { !cancelled && (!line.draft || latest[line.track] == ticket) } }
            guard current() else { return }
            do {
                var pcm = try source?.read(from: start, count: count) ?? memory
                if pcm.count < rate / 2 { pcm.append(Data(count: rate / 2 - pcm.count)) }
                let wav = SpeechBridge.header(bytes: pcm.count, rate: rate) + pcm
                var result = line
                result.text = try recognize(wav).trimmingCharacters(in: .whitespacesAndNewlines)
                guard current(), !line.draft || !result.text.isEmpty else { return }
                if !line.draft { failed = false }
                drafts[line.track] = line.draft ? result : nil
                deliver(result)
            } catch {
                guard !line.draft else { return }
                fallback(line)
                if !failed { warning("Не удалось распознать часть записи. " + error.localizedDescription) }
                failed = true
            }
        }
    }

    private func fallback(_ line: Line) {
        var result = line
        if let prior = drafts.removeValue(forKey: line.track), prior.id == line.id { result.text = prior.text }
        deliver(result)
    }
}

private final class Channel {
    let track: Track
    var file: TrackFile?
    let decoder: DecoderQueue
    let onLevel: (Track, Double) -> Void
    private let frame = rate / 50  // 20 ms
    private var tail = Data()
    private var end = 0
    var length: Int { end + tail.count / 2 }
    private var lastPacket: DispatchTime?
    private var lastMeter = 0
    private var peak = 0.0
    private var noise = 24.0
    private var phrase = Data()
    private var id = UUID()
    private var first: Int?
    private var last = 0
    private var voiced = 0
    private var previewAt = 0
    private var full = false

    init(track: Track, file: TrackFile?, decoder: DecoderQueue, onLevel: @escaping (Track, Double) -> Void) {
        self.track = track
        self.file = file
        self.decoder = decoder
        self.onLevel = onLevel
    }

    func append(_ pcm: Data, at offset: Int) {
        let start = max(length, offset)
        guard start + pcm.count / 2 <= wavLimit else {
            if !full { decoder.warning("Достигнут предел WAV в 4 ГиБ. Начни новую запись.") }
            full = true
            return
        }
        do { try file?.append(pcm, at: start) } catch {
            file = nil
            decoder.warning("Не удалось продолжить запись аудио на диск. Проверь свободное место.")
        }
        if start - length >= rate / 2 {
            flush()
            end = start
        } else if start > length {
            tail.append(Data(count: (start - length) * 2))
        }
        lastPacket = .now()
        tail.append(pcm)
        while tail.count >= frame * 2 {
            analyze(tail.prefix(frame * 2))
            tail.removeFirst(frame * 2)
        }
        // Detach the short remainder from large import buffers.
        tail = Data(tail)
    }

    func checkIdle() {
        guard let lastPacket, DispatchTime.now() > lastPacket + 0.6 else { return }
        flush()
        onLevel(track, 0)
        self.lastPacket = nil
    }

    func finishFile(at length: Int) {
        do { try file?.finish(length) } catch {
            decoder.warning("Не удалось завершить WAV. Проверь свободное место на диске.")
        }
    }

    private func analyze(_ chunk: Data) {
        let n = chunk.count / 2
        let rms = chunk.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Double in
            var power = 0.0
            for i in 0..<n {
                let x = Double(bytes.loadUnaligned(fromByteOffset: 2 * i, as: Int16.self))
                power += x * x
            }
            return sqrt(power / Double(n))
        }
        end += n
        if decoder.live {
            peak = max(peak, rms)
            if end - lastMeter >= rate / 10 {
                onLevel(track, min(1, max(0, (20 * log10(max(1, peak) / 32768) + 56) / 50)))
                lastMeter = end
                peak = 0
            }
        }

        // Adaptive energy gate with 200 ms pre-roll to preserve initial consonants.
        phrase.append(chunk)
        let threshold = max(track == .mic ? 72 : 42, min(300, noise * 2.8))
        if rms >= threshold {
            if first == nil { first = end - n; previewAt = end - n + 80 * frame }
            last = end
            voiced += n
        } else {
            noise += (rms - noise) * (rms <= noise ? 0.12 : 0.025)
        }
        guard let first else {
            // Rebase the slice so silent audio cannot grow the backing allocation indefinitely.
            if phrase.count > rate * 2 / 5 { phrase = Data(phrase.suffix(rate * 2 / 5)) }
            return
        }
        let age = end - first
        let quiet = end - last
        // Prefer a short natural break near the limit. Bound continuous speech too.
        if quiet >= 25 * frame || (age >= 8 * rate && quiet >= 6 * frame) || age >= 11 * rate {
            finalize()
        } else if decoder.live && end >= previewAt && quiet < 6 * frame {
            emit(draft: true)
            previewAt = end + 80 * frame
        }
    }

    private func emit(draft: Bool) {
        guard let first, voiced >= 3 * frame else { return }
        let line = Line(id: id, track: track, start: Double(first) / Double(rate),
                        end: Double(last) / Double(rate), text: "", draft: draft)
        decoder.submit(line, file: file, start: end - phrase.count / 2, audio: phrase)
    }

    private func finalize() {
        emit(draft: false)
        phrase.removeAll(keepingCapacity: true)
        first = nil
        id = UUID()
        voiced = 0
    }

    func flush() {
        if !tail.isEmpty { analyze(tail); tail = Data() }
        finalize()
    }
}
