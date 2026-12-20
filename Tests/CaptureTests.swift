import AVFoundation

/// Synthetic delegate buffers only. No device access or permission prompts.
enum CaptureTests {
    private static func tone(_ rate: Double, stereo: Bool, interleaved: Bool) throws -> CMSampleBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                   channels: stereo ? 2 : 1, interleaved: interleaved)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate / 100))!
        pcm.frameLength = pcm.frameCapacity
        let channels = pcm.floatChannelData!
        for i in 0..<Int(pcm.frameLength) {
            // Sound in the right channel only detects accidental left-channel selection.
            channels[0][i * pcm.stride] = 0
            channels[stereo ? 1 : 0][i * pcm.stride] = Float(0.5 * sin(2 * .pi * 1000 * Double(i) / rate))
        }
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
                                        presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        let sample = try CMSampleBuffer(dataBuffer: nil, formatDescription: format.formatDescription,
                                        numSamples: Int(pcm.frameLength), sampleTimings: [timing],
                                        sampleSizes: [Int(format.streamDescription.pointee.mBytesPerFrame)])
        try sample.setDataBuffer(fromAudioBufferList: pcm.audioBufferList)
        return sample
    }

    static func run() throws {
        for (rate, stereo, interleaved) in [(48_000.0, true, false), (44_100, true, true),
                                            (16_000, false, false), (24_000, false, true)] {
            let buffer = try tone(rate, stereo: stereo, interleaved: interleaved)
            let channel = CapturePCM()
            var end = 0.0
            for i in 0..<100 {
                let (data, time) = try channel.convert(buffer, at: Double(i) / 100)
                precondition(abs(time - end) < 0.0001)
                let peak = data.withUnsafeBytes { bytes in bytes.bindMemory(to: Int16.self).max() ?? 0 }
                precondition(peak > 1_000)
                end = time + Double(data.count) / 32_000
            }
            precondition(abs(end - 1) < 0.005)
            let (_, afterGap) = try channel.convert(buffer, at: 4.5)
            precondition(afterGap == 4.5)
        }
    }
}
