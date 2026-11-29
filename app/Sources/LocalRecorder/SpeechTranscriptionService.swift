import AVFoundation
@preconcurrency import Speech

enum SpeechTranscriptionService {
    static func transcribe(_ meeting: Meeting, globalSyncOffsetMilliseconds: Double) async throws -> [TranscriptSegment] {
        guard #available(macOS 26.0, *) else { throw MeetingAnsweringError.unavailable("Transcription requires macOS 26 or newer.") }
        return try await transcribe(meeting, globalSyncOffsetMilliseconds: globalSyncOffsetMilliseconds) {
            try await transcribe(fileURL: $0, speaker: $1)
        }
    }

    static func transcribe(_ meeting: Meeting, globalSyncOffsetMilliseconds: Double,
                           transcribeFile: (URL, String) async throws -> [TranscriptSegment]) async throws -> [TranscriptSegment] {
        if meeting.fileURL == nil, meeting.systemAudioURL == nil {
            guard let url = meeting.combinedURL else { throw MeetingAnsweringError.unavailable("This meeting has no audio recording.") }
            let segments = try await transcribeFile(url, "Meeting")
            try Task.checkCancellation()
            // The combined recording already includes both tracks' alignment.
            return segments
        }
        var microphone: [TranscriptSegment] = []
        var system: [TranscriptSegment] = []
        if let url = meeting.fileURL {
            microphone = try await transcribeFile(url, "You")
        }
        if let url = meeting.systemAudioURL {
            system = try await transcribeFile(url, "Meeting")
        }
        try Task.checkCancellation()
        return alignedSegments(microphone: microphone, system: system, meeting: meeting,
                               globalSyncOffsetMilliseconds: globalSyncOffsetMilliseconds)
    }

    static func alignedSegments(microphone: [TranscriptSegment], system: [TranscriptSegment],
                                meeting: Meeting, globalSyncOffsetMilliseconds: Double) -> [TranscriptSegment] {
        let microphoneOffset = meeting.microphonePlacement ?? (meeting.syncOffsetMilliseconds ?? globalSyncOffsetMilliseconds) / 1_000
        // Match the adjusted recording, trimming microphone segments that precede its start.
        var segments = microphone.compactMap { segment -> TranscriptSegment? in
            let start = segment.startTime + microphoneOffset
            let end = segment.endTime + microphoneOffset
            guard end > 0 else { return nil }
            return TranscriptSegment(id: segment.id, speaker: segment.speaker, text: segment.text,
                                     startTime: max(0, start), endTime: max(0, end))
        }
        let systemOffset = meeting.systemPlacement ?? 0
        segments += system.map { TranscriptSegment(id: $0.id, speaker: $0.speaker, text: $0.text,
                                                   startTime: $0.startTime + systemOffset, endTime: $0.endTime + systemOffset) }
        return segments.sorted { $0.startTime < $1.startTime }
    }

    @available(macOS 26.0, *)
    private static func transcribe(fileURL: URL, speaker: String) async throws -> [TranscriptSegment] {
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) ?? Locale(identifier: "en-US")
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        if let installationRequest = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await installationRequest.downloadAndInstall()
        }
        let file = try AVAudioFile(forReading: fileURL)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let resultTask = Task<[TranscriptSegment], Error> {
            var segments: [TranscriptSegment] = []
            for try await result in transcriber.results where result.isFinal {
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let start = CMTimeGetSeconds(result.range.start)
                let end = CMTimeGetSeconds(result.range.end)
                segments.append(TranscriptSegment(id: UUID(), speaker: speaker, text: text, startTime: start, endTime: end))
            }
            return segments
        }
        if let lastSample = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: lastSample)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        return try await resultTask.value
    }
}
