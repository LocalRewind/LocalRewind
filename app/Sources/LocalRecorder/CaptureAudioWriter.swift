import AVFoundation

/// Used only under the capture path's lock or serial audio queue.
final class CaptureAudioWriter {
    private let writeBuffer: (AVAudioPCMBuffer) throws -> Void
    private let onFailure: (Error) -> Void
    private var failed = false
    private(set) var hasAudio = false

    init(write: @escaping (AVAudioPCMBuffer) throws -> Void, onFailure: @escaping (Error) -> Void) {
        writeBuffer = write
        self.onFailure = onFailure
    }

    func write(_ buffer: AVAudioPCMBuffer) {
        guard !failed, buffer.frameLength > 0 else { return }
        do {
            try writeBuffer(buffer)
            hasAudio = true
        } catch {
            failed = true
            onFailure(error)
        }
    }
}
