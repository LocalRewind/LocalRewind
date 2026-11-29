import AVFoundation

/// Records microphone PCM supplied by AVAudioEngine while retaining the host
/// clock time of its first buffer. AVAudioRecorder does not expose that time.
final class MicrophoneAudioCapture: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let state = NSLock()
    private var writer: CaptureAudioWriter?
    private var firstHostTime: UInt64?
    private var paused = false

    let url: URL

    private let onFailure: @Sendable (Error) -> Void

    init(url: URL, onFailure: @escaping @Sendable (Error) -> Void) {
        self.url = url
        self.onFailure = onFailure
    }

    func start() throws {
        let input = engine.inputNode
        let format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "LocalRecorder.Microphone", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Microphone input has no usable audio format."])
        }
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            // Speech remains clear at this bitrate while using substantially
            // less storage than the encoder's high-quality default.
            AVEncoderBitRateKey: 64_000,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ], commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        writer = CaptureAudioWriter(write: { try file.write(from: $0) }, onFailure: onFailure)
        input.installTap(onBus: 0, bufferSize: 1_024, format: format) { [weak self] buffer, time in
            guard let self, buffer.frameLength > 0 else { return }
            self.state.lock()
            defer { self.state.unlock() }
            guard !self.paused, let writer = self.writer else { return }
            if self.firstHostTime == nil, time.isHostTimeValid {
                self.firstHostTime = time.hostTime
            }
            writer.write(buffer)
        }
        engine.prepare()
        try engine.start()
    }

    func pause() {
        state.lock(); paused = true; state.unlock()
    }

    func resume() {
        state.lock(); paused = false; state.unlock()
    }

    func stop() -> CapturedAudio? {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        state.lock()
        let result = writer?.hasAudio == true ? CapturedAudio(url: url, firstHostTime: firstHostTime) : nil
        writer = nil
        state.unlock()
        return result
    }
}
