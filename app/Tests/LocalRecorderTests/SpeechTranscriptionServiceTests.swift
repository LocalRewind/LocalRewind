import XCTest
@testable import LocalRecorder

final class SpeechTranscriptionServiceTests: XCTestCase {
    private func meeting() -> Meeting {
        Meeting(id: UUID(), title: "Meeting", date: Date(), duration: 20, appName: "Meeting",
                fileURL: nil, systemAudioURL: nil, combinedURL: nil)
    }

    func testAlignmentTrimsMicrophoneAndMergesTracksInTimeOrder() {
        var recording = meeting()
        recording.microphonePlacement = -2
        recording.systemPlacement = 3
        recording.syncOffsetMilliseconds = 9_000
        let removed = TranscriptSegment(id: UUID(), speaker: "You", text: "Before start", startTime: 0, endTime: 2)
        let clipped = TranscriptSegment(id: UUID(), speaker: "You", text: "Clipped", startTime: 1, endTime: 4)
        let later = TranscriptSegment(id: UUID(), speaker: "You", text: "Later", startTime: 8, endTime: 10)
        let system = TranscriptSegment(id: UUID(), speaker: "Meeting", text: "System", startTime: 0, endTime: 1)
        let result = SpeechTranscriptionService.alignedSegments(microphone: [later, removed, clipped], system: [system],
                                                               meeting: recording, globalSyncOffsetMilliseconds: 15_000)
        XCTAssertEqual(result.map(\.id), [clipped.id, system.id, later.id])
        XCTAssertEqual(result.map(\.startTime), [0, 3, 6])
        XCTAssertEqual(result.map(\.endTime), [2, 4, 8])
        XCTAssertEqual(result.map(\.speaker), ["You", "Meeting", "You"])
        XCTAssertEqual(result.map(\.text), ["Clipped", "System", "Later"])
    }

    func testOffsetFallbacksAndSingleTracks() {
        var recording = meeting()
        let segment = TranscriptSegment(id: UUID(), speaker: "You", text: "Hello", startTime: 1, endTime: 2)
        func aligned(_ microphone: [TranscriptSegment], _ system: [TranscriptSegment]) -> [TranscriptSegment] {
            SpeechTranscriptionService.alignedSegments(microphone: microphone, system: system,
                                                       meeting: recording, globalSyncOffsetMilliseconds: 2_000)
        }
        XCTAssertEqual(aligned([segment], []).first?.startTime, 3)
        recording.syncOffsetMilliseconds = 1_000
        XCTAssertEqual(aligned([segment], []).first?.startTime, 2)
        recording.microphonePlacement = 0
        XCTAssertEqual(aligned([segment], []), [segment])
        XCTAssertEqual(aligned([], [segment]), [segment])
        XCTAssertTrue(aligned([], []).isEmpty)
    }

    func testMissingAudioFails() async {
        do {
            _ = try await SpeechTranscriptionService.transcribe(meeting(), globalSyncOffsetMilliseconds: 0) { _, _ in
                XCTFail("Transcription must not run without audio")
                return []
            }
            XCTFail("A meeting without audio must fail transcription")
        } catch {
            XCTAssertEqual(error.localizedDescription, "This meeting has no audio recording.")
        }
    }

    func testSourceTracksTakePriorityOverCombinedAudio() async throws {
        let microphone = URL(fileURLWithPath: "/microphone.m4a")
        let system = URL(fileURLWithPath: "/system.m4a")
        for (hasMicrophone, hasSystem) in [(true, true), (true, false), (false, true)] {
            var recording = meeting()
            recording.fileURL = hasMicrophone ? microphone : nil
            recording.systemAudioURL = hasSystem ? system : nil
            recording.combinedURL = URL(fileURLWithPath: "/combined.m4a")
            var urls: [URL] = []
            var speakers: [String] = []
            _ = try await SpeechTranscriptionService.transcribe(recording, globalSyncOffsetMilliseconds: 0) { url, speaker in
                urls.append(url)
                speakers.append(speaker)
                return []
            }
            XCTAssertEqual(urls, [recording.fileURL, recording.systemAudioURL].compactMap { $0 })
            XCTAssertEqual(speakers, (hasMicrophone ? ["You"] : []) + (hasSystem ? ["Meeting"] : []))
        }
    }
}
