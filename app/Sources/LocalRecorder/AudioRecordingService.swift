import AVFoundation
import CoreAudio

@MainActor
final class AudioRecordingService {
    let outputDirectory: URL

    init(outputDirectory: URL) { self.outputDirectory = outputDirectory }

    func microphoneURL(started: Date) -> URL {
        outputDirectory.appendingPathComponent("meeting-\(Int(started.timeIntervalSince1970))-\(UUID().uuidString).m4a")
    }

    func compositionTime(from hostTime: UInt64?, relativeTo earliestHostTime: UInt64) -> CMTime {
        guard let hostTime, hostTime >= earliestHostTime else { return .zero }
        let nanoseconds = AudioConvertHostTimeToNanos(hostTime - earliestHostTime)
        return CMTime(value: CMTimeValue(clamping: nanoseconds), timescale: 1_000_000_000)
    }

    func makeCombinedRecording(_ meeting: Meeting) async -> URL? {
        guard let microphoneURL = meeting.fileURL, let systemAudioURL = meeting.systemAudioURL else { return nil }
        let microphoneStart = CMTime(seconds: meeting.microphonePlacement ?? 0, preferredTimescale: 1_000_000_000)
        let systemStart = CMTime(seconds: meeting.systemPlacement ?? 0, preferredTimescale: 1_000_000_000)
        let destination = outputDirectory.appendingPathComponent("meeting-\(Int(meeting.date.timeIntervalSince1970))-\(UUID().uuidString)-combined.m4a")
        return try? await renderCombinedAudio(microphoneURL: microphoneURL, systemAudioURL: systemAudioURL,
                                              microphoneStart: microphoneStart, systemStart: systemStart, destination: destination)
    }

    func exportAdjustedRecording(meeting: Meeting, microphoneOffsetMilliseconds: Double, folder: URL) async throws -> URL {
        guard let microphoneURL = meeting.fileURL, let systemAudioURL = meeting.systemAudioURL else {
            throw AudioRecordingError("This recording needs both a microphone and a system-audio source track.")
        }
        let offset = CMTime(seconds: abs(microphoneOffsetMilliseconds) / 1_000, preferredTimescale: 1_000_000)
        // System audio anchors the timeline, so a negative offset trims the microphone.
        let microphoneStart = microphoneOffsetMilliseconds > 0 ? offset : .zero
        let microphoneTrim = microphoneOffsetMilliseconds < 0 ? offset : .zero
        // A unique URL prevents playback from reusing an already-open export.
        let destination = folder.appendingPathComponent("adjusted-\(UUID().uuidString).m4a")
        return try await renderCombinedAudio(microphoneURL: microphoneURL, systemAudioURL: systemAudioURL,
                                             microphoneStart: microphoneStart, systemStart: .zero,
                                             microphoneTrim: microphoneTrim, destination: destination)
    }

    private func renderCombinedAudio(microphoneURL: URL, systemAudioURL: URL, microphoneStart: CMTime,
                                     systemStart: CMTime, microphoneTrim: CMTime = .zero, destination: URL) async throws -> URL {
        let microphoneAsset = AVURLAsset(url: microphoneURL)
        let systemAsset = AVURLAsset(url: systemAudioURL)
        guard let microphoneTrack = try? await microphoneAsset.loadTracks(withMediaType: .audio).first,
              let systemTrack = try? await systemAsset.loadTracks(withMediaType: .audio).first,
              let microphoneRange = try? await microphoneTrack.load(.timeRange),
              let systemRange = try? await systemTrack.load(.timeRange) else {
            throw AudioRecordingError("Could not open the source audio tracks.")
        }
        let composition = AVMutableComposition()
        guard let micDestination = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
              let systemDestination = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw AudioRecordingError("Could not create the audio composition.")
        }
        let trimDuration = min(microphoneTrim, microphoneRange.duration)
        let micSourceRange = CMTimeRange(start: microphoneRange.start + trimDuration,
                                         duration: microphoneRange.duration - trimDuration)
        do {
            try micDestination.insertTimeRange(micSourceRange, of: microphoneTrack, at: microphoneStart)
            try systemDestination.insertTimeRange(systemRange, of: systemTrack, at: systemStart)
        } catch {
            throw AudioRecordingError("Could not align the source tracks: \(error.localizedDescription)")
        }
        let files = FileManager.default
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let filename = UUID().uuidString
        let outputURL = outputDirectory.appendingPathComponent("\(filename)-rendered.m4a")
        let compactURL = outputDirectory.appendingPathComponent("\(filename)-compact.m4a")
        defer {
            try? files.removeItem(at: outputURL)
            try? files.removeItem(at: compactURL)
        }
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw AudioRecordingError("Could not prepare the audio export.")
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .m4a
        await withCheckedContinuation { continuation in exporter.exportAsynchronously { continuation.resume() } }
        guard exporter.status == .completed else {
            throw AudioRecordingError(exporter.error?.localizedDescription ?? "Could not export the recording.")
        }

        let finishedURL: URL
        do {
            try await compactCombinedAudio(at: outputURL, to: compactURL)
            finishedURL = compactURL
        } catch {
            finishedURL = outputURL
        }
        try files.moveItem(at: finishedURL, to: destination)
        return destination
    }

    private func compactCombinedAudio(at sourceURL: URL, to destinationURL: URL) async throws {
        let asset = AVURLAsset(url: sourceURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw NSError(domain: "LocalRewindAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "The combined recording has no audio tracks."]) }
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: destinationURL, fileType: .m4a)
        var pairs: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        for track in tracks {
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ])
            output.alwaysCopiesSampleData = false
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 80_000,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
            ])
            input.expectsMediaDataInRealTime = false
            guard reader.canAdd(output), writer.canAdd(input) else { throw NSError(domain: "LocalRewindAudio", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not prepare the compact audio encoder."]) }
            reader.add(output)
            writer.add(input)
            pairs.append((output, input))
        }
        guard reader.startReading() else { throw reader.error ?? NSError(domain: "LocalRewindAudio", code: 3, userInfo: [NSLocalizedDescriptionKey: "Could not read the combined recording."]) }
        guard writer.startWriting() else { throw writer.error ?? NSError(domain: "LocalRewindAudio", code: 4, userInfo: [NSLocalizedDescriptionKey: "Could not create the compact recording."]) }
        writer.startSession(atSourceTime: .zero)
        for (output, input) in pairs {
            while true {
                if !input.isReadyForMoreMediaData {
                    try await Task.sleep(for: .milliseconds(2))
                    continue
                }
                guard let sample = output.copyNextSampleBuffer() else { break }
                if !input.append(sample) {
                    reader.cancelReading()
                    writer.cancelWriting()
                    throw writer.error ?? NSError(domain: "LocalRewindAudio", code: 5, userInfo: [NSLocalizedDescriptionKey: "Could not encode the compact recording."])
                }
            }
            input.markAsFinished()
        }
        if reader.status == .failed { writer.cancelWriting(); throw reader.error ?? NSError(domain: "LocalRewindAudio", code: 6) }
        await withCheckedContinuation { continuation in writer.finishWriting { continuation.resume() } }
        guard writer.status == .completed else { throw writer.error ?? NSError(domain: "LocalRewindAudio", code: 7, userInfo: [NSLocalizedDescriptionKey: "Could not finish the compact recording."]) }
    }
}

private struct AudioRecordingError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
