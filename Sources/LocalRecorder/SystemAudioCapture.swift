import AVFoundation
import CoreAudio

struct CapturedAudio {
    let url: URL
    /// Mach absolute time of the first captured audio buffer.  This lets a
    /// mixer align this stream with another Core Audio capture path.
    let firstHostTime: UInt64?
}

/// Core Audio taps capture sound only, without screen or window access.
final class SystemAudioCapture: @unchecked Sendable {
    private let control = DispatchQueue(label: "com.localrecorder.audio-control")
    private let audio = DispatchQueue(label: "com.localrecorder.audio-write")
    private var tap: AudioObjectID = 0
    private var device: AudioObjectID = 0
    private var io: AudioDeviceIOProcID?
    private var writer: CaptureAudioWriter?
    private var paused = false
    private var cancelled = false
    private var firstHostTime: UInt64?
    private var outputURL: URL?

    private let onFailure: @Sendable (Error) -> Void
    private let outputDirectory: URL

    init(outputDirectory: URL = FileManager.default.temporaryDirectory,
         onFailure: @escaping @Sendable (Error) -> Void = { _ in }) {
        self.outputDirectory = outputDirectory
        self.onFailure = onFailure
    }

    func pause() { audio.sync { paused = true } }
    func resume() { audio.sync { paused = false } }

    func start() async throws {
        try control.sync {
            guard !cancelled else { throw CancellationError() }
            guard #available(macOS 14.2, *) else {
                throw failure("Audio-only system capture requires macOS 14.2 or newer. Microphone recording is still available.")
            }
            do {
                var pid = getpid()
                var process: AudioObjectID = 0
                var size = UInt32(MemoryLayout<AudioObjectID>.size)
                var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                         mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                let lookup = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                       UInt32(MemoryLayout<pid_t>.size), &pid, &size, &process)
                let description = CATapDescription(stereoGlobalTapButExcludeProcesses: lookup == noErr && process != 0 ? [process] : [])
                description.name = "Local Rewind system audio"
                description.isPrivate = true
                description.muteBehavior = .unmuted
                try check(AudioHardwareCreateProcessTap(description, &tap), "Create audio tap")
                var asbd = AudioStreamBasicDescription()
                size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                address.mSelector = kAudioTapPropertyFormat
                try check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &asbd), "Read audio format")
                guard let format = AVAudioFormat(streamDescription: &asbd) else { throw failure("Unsupported system audio format.") }
                let config: [String: Any] = [
                    kAudioAggregateDeviceNameKey: "Local Rewind audio input",
                    kAudioAggregateDeviceUIDKey: UUID().uuidString,
                    kAudioAggregateDeviceIsPrivateKey: true,
                    kAudioAggregateDeviceTapAutoStartKey: true,
                    kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                                      kAudioSubTapDriftCompensationKey: true]]
                ]
                try check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &device), "Create audio input")
                let url = outputDirectory.appendingPathComponent("localrecorder-system-\(UUID().uuidString).m4a")
                outputURL = url
                let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: format.sampleRate, AVNumberOfChannelsKey: format.channelCount,
                    // Keep meeting audio clear while avoiding the larger
                    // bitrate selected by the encoder's default settings.
                    AVEncoderBitRateKey: 96_000],
                    commonFormat: format.commonFormat, interleaved: format.isInterleaved)
                writer = CaptureAudioWriter(write: { try file.write(from: $0) }, onFailure: onFailure)
                firstHostTime = nil
                try check(AudioDeviceCreateIOProcIDWithBlock(&io, device, audio) { [weak self] _, input, inputTime, _, _ in
                    guard let self, !self.paused,
                          let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil),
                          buffer.frameLength > 0 else { return }
                    if self.firstHostTime == nil, inputTime.pointee.mHostTime != 0 {
                        self.firstHostTime = inputTime.pointee.mHostTime
                    }
                    self.writer?.write(buffer)
                }, "Connect audio input")
                // macOS requests System Audio Recording Only permission here.
                try check(AudioDeviceStart(device, io), "Start system audio (allow System Audio Recording Only in Settings)")
            } catch {
                cleanup()
                if let outputURL { try? FileManager.default.removeItem(at: outputURL) }
                outputURL = nil
                throw error
            }
        }
    }

    func stop() async -> CapturedAudio? {
        control.sync {
            cancelled = true
            cleanup()
            let result = hasAudio ? outputURL.map { CapturedAudio(url: $0, firstHostTime: firstHostTime) } : nil
            if result == nil, let outputURL { try? FileManager.default.removeItem(at: outputURL) }
            outputURL = nil
            return result
        }
    }

    private var hasAudio = false

    private func cleanup() {
        if device != 0 {
            if let io {
                AudioDeviceStop(device, io)
                AudioDeviceDestroyIOProcID(device, io)
            }
            AudioHardwareDestroyAggregateDevice(device)
        }
        io = nil
        device = 0
        audio.sync {
            hasAudio = writer?.hasAudio == true
            writer = nil
        }
        if #available(macOS 14.2, *), tap != 0 { AudioHardwareDestroyProcessTap(tap) }
        tap = 0
    }

    private func check(_ status: OSStatus, _ operation: String) throws {
        if status != noErr { throw failure("\(operation) failed (\(status)).") }
    }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "LocalRecorder.SystemAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
