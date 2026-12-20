import Foundation
@preconcurrency import AVFoundation
import ScreenCaptureKit
import Synchronization

private struct CaptureFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }

    static let microphone = CaptureFailure("Нет доступа к микрофону. В настройках Mac открой «Конфиденциальность и безопасность» → «Микрофон» и разреши доступ для «Стенографиста».")
    static let system = CaptureFailure("Для созвона разреши «Стенографисту» запись экрана и системного аудио в настройках конфиденциальности Mac и перезапусти приложение. Видео не сохраняется.")
    static let device = CaptureFailure("Не удалось подключить микрофон. Проверь устройство ввода в настройках звука Mac.")
    static let conversion = CaptureFailure("Не удалось преобразовать звук. Проверь формат устройства в приложении «Настройка Audio-MIDI».")
}

/// A fresh receiver separates each recording from late callbacks of previous sessions.
@MainActor
final class AudioCapture {
    private let onAudio: (Track, Data, Double) -> Void
    private let onError: (String) -> Void
    private var receiver: CaptureReceiver?
    private var stream: SCStream?
    private var microphone: AVCaptureSession?
    private let control = DispatchQueue(label: "Stenografist.microphone.control")

    init(onAudio: @escaping (Track, Data, Double) -> Void, onError: @escaping (String) -> Void) {
        self.onAudio = onAudio
        self.onError = onError
    }

    func start(call: Bool) async throws {
        guard receiver == nil else { throw CaptureFailure("Запись уже идёт.") }
        let audio = CaptureReceiver(onAudio: onAudio, onError: onError)
        receiver = audio
        do {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: break
            case .notDetermined:
                guard await AVCaptureDevice.requestAccess(for: .audio) else { throw CaptureFailure.microphone }
            default: throw CaptureFailure.microphone
            }
            guard receiver === audio else { throw CancellationError() }
            guard let device = AVCaptureDevice.default(for: .audio), device.isConnected else {
                throw CaptureFailure.device
            }
            if call {
                try await startCall(device, audio)
            } else {
                try await startMicrophone(device, audio)
            }
            guard receiver === audio else { throw CancellationError() }
            audio.watchMicrophone()
        } catch {
            if receiver === audio { await stop() }
            throw error
        }
    }

    private func startCall(_ device: AVCaptureDevice, _ audio: CaptureReceiver) async throws {
        do {
            // Only the call mode requests ScreenCaptureKit authorization.
            let sources = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard receiver === audio else { throw CancellationError() }
            guard let display = sources.displays.first else { throw CaptureFailure("Нет экрана для захвата системного звука.") }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            // SCStream needs display geometry. No screen output is registered.
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            config.showsCursor = false
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000
            config.channelCount = 2
            config.captureMicrophone = true
            config.microphoneCaptureDeviceID = device.uniqueID
            let capture = SCStream(filter: filter, configuration: config, delegate: audio)
            try capture.addStreamOutput(audio, type: .audio, sampleHandlerQueue: audio.queue)
            try capture.addStreamOutput(audio, type: .microphone, sampleHandlerQueue: audio.queue)
            audio.observe(device: device)
            stream = capture
            try await capture.startCapture()
            // A stop request can overlap ScreenCaptureKit's asynchronous startup.
            if receiver !== audio { try? await capture.stopCapture() }
        } catch let error as CaptureFailure {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            switch (error as NSError).code {
            case SCStreamError.userDeclined.rawValue: throw CaptureFailure.system
            case SCStreamError.failedToStartMicrophoneCapture.rawValue: throw CaptureFailure.device
            default: throw CaptureFailure("Не удалось начать запись созвона. Проверь разрешение на запись экрана и системного аудио. Код macOS \((error as NSError).code).")
            }
        }
    }

    private func startMicrophone(_ device: AVCaptureDevice, _ audio: CaptureReceiver) async throws {
        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            throw CaptureFailure.device
        }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw CaptureFailure.device }
        session.addOutput(output)
        output.setSampleBufferDelegate(audio, queue: audio.queue)
        audio.observe(device: device, session: session)
        microphone = session
        // Both blocking calls run on the same queue, independently of audio delivery.
        let running = await withCheckedContinuation { result in
            control.async {
                session.startRunning()
                result.resume(returning: session.isRunning)
            }
        }
        if !running { throw CaptureFailure.device }
    }

    func stop() async {
        guard let audio = receiver else { return }
        audio.finish()
        if let capture = stream {
            try? await capture.stopCapture()
            try? capture.removeStreamOutput(audio, type: .audio)
            try? capture.removeStreamOutput(audio, type: .microphone)
        }
        if let session = microphone {
            await withCheckedContinuation { done in
                control.async {
                    session.stopRunning()
                    done.resume()
                }
            }
        }
        if receiver === audio {
            stream = nil
            microphone = nil
            receiver = nil
        }
    }
}

/// SCStream and AVCaptureSession callbacks arrive on a single serial queue.
/// All mutable state belongs to this queue except notification registrations,
/// which are installed and removed on the main actor.
private final class CaptureReceiver: NSObject, SCStreamOutput, SCStreamDelegate,
                                     AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "Stenografist.audio.samples", qos: .userInitiated)
    private let onAudio: (Track, Data, Double) -> Void
    private let onError: (String) -> Void
    private let channels: [Track: CapturePCM] = [.mic: CapturePCM(), .system: CapturePCM()]
    private var origin: Double?
    private var firstArrival: Double?
    private var lastMic = DispatchTime.now()
    private var closed = false
    private var watchdog: DispatchSourceTimer?
    @MainActor private var notifications: [NSObjectProtocol] = []

    init(onAudio: @escaping (Track, Data, Double) -> Void, onError: @escaping (String) -> Void) {
        self.onAudio = onAudio
        self.onError = onError
    }

    @MainActor func observe(device: AVCaptureDevice, session: AVCaptureSession? = nil) {
        func listen(_ name: Notification.Name, _ source: NSObject, _ message: String) {
            notifications.append(NotificationCenter.default.addObserver(forName: name, object: source, queue: nil) { [weak self] _ in
                self?.queue.async { [weak self] in self?.fail(message) }
            })
        }
        listen(AVCaptureDevice.wasDisconnectedNotification, device, "Микрофон отключён. Подключи его и начни новую запись.")
        if let session {
            listen(AVCaptureSession.runtimeErrorNotification, session, "Сбой при записи с микрофона. Проверь устройство ввода.")
            listen(AVCaptureSession.wasInterruptedNotification, session, "macOS прервала запись с микрофона.")
        }
    }

    func watchMicrophone() {
        // Test the arrival of buffers, not their amplitude. Silence is valid.
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            self.lastMic = .now()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 8, repeating: 2)
            timer.setEventHandler { [weak self] in
                if let self, DispatchTime.now() > self.lastMic + 8 {
                    self.fail("Микрофон перестал передавать звук. Проверь устройство ввода и разрешение на запись.")
                }
            }
            self.watchdog = timer
            timer.resume()
        }
    }

    @MainActor func finish() {
        notifications.forEach { NotificationCenter.default.removeObserver($0) }
        notifications.removeAll()
        queue.sync {
            closed = true
            watchdog?.cancel()
            watchdog = nil
        }
    }

    private func fail(_ message: String) {
        guard !closed else { return }
        closed = true
        onError(message)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [weak self] in self?.fail("macOS остановила запись созвона.") }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .audio: accept(buffer, .system)
        case .microphone: accept(buffer, .mic)
        default: break
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        accept(buffer, .mic)
    }

    private func accept(_ sample: CMSampleBuffer, _ track: Track) {
        guard !closed, sample.isValid, sample.dataReadiness == .ready, sample.numSamples > 0,
              let channel = channels[track] else { return }
        if track == .mic { lastMic = .now() }
        // Both SCStream outputs use a common clock. Fall back to the time of
        // arrival only for a missing timestamp or an abrupt change of clock.
        let now = ProcessInfo.processInfo.systemUptime
        if firstArrival == nil { firstArrival = now }
        let elapsed = now - (firstArrival ?? now)
        let pts = sample.presentationTimeStamp.seconds
        if origin == nil, pts.isFinite { origin = pts - elapsed }
        let relative = pts - (origin ?? pts)
        let start = abs(relative - elapsed) < 2 ? max(0, relative) : elapsed
        do {
            let (bytes, time) = try channel.convert(sample, at: start)
            if !bytes.isEmpty { onAudio(track, bytes, time) }
        } catch { fail(CaptureFailure.conversion.message) }
    }
}

/// Keep each resampler alive across callbacks, including noninteger rate ratios.
/// The mic can use a different native sample rate and packing from the system track.
final class CapturePCM {
    private static let mono = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                            channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var next: Double?

    func convert(_ sample: CMSampleBuffer, at stamp: Double) throws -> (Data, Double) {
        guard let description = sample.formatDescription, description.mediaSubType == .linearPCM,
              sample.numSamples > 0, sample.numSamples <= 1_000_000 else { throw CaptureFailure.conversion }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard format.sampleRate > 0, format.channelCount > 0,
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sample.numSamples)) else {
            throw CaptureFailure.conversion
        }
        input.frameLength = input.frameCapacity
        try sample.copyPCMData(fromRange: 0..<sample.numSamples, into: input.mutableAudioBufferList)
        let gap = stamp - (next ?? stamp)
        if converter?.inputFormat != format || gap > 0.005 {
            converter = AVAudioConverter(from: format, to: Self.mono)
            converter?.downmix = format.channelCount > 1
        }
        let count = ceil(Double(sample.numSamples) * Self.mono.sampleRate / format.sampleRate)
        guard let converter, let result = AVAudioPCMBuffer(pcmFormat: Self.mono, frameCapacity: AVAudioFrameCount(count) + 128)
        else { throw CaptureFailure.conversion }
        var error: NSError?
        let sent = Mutex(false)
        let status = converter.convert(to: result, error: &error) { _, flag in
            let first = sent.withLock { sent in
                defer { sent = true }
                return !sent
            }
            if !first { flag.pointee = .noDataNow; return nil }
            flag.pointee = .haveData
            return input
        }
        guard status != .error, error == nil, let samples = result.int16ChannelData else { throw CaptureFailure.conversion }
        let start = gap > 0.005 ? stamp : (next ?? stamp)
        next = start + Double(result.frameLength) / Self.mono.sampleRate
        return (Data(bytes: samples[0], count: Int(result.frameLength) * 2), start)
    }
}
