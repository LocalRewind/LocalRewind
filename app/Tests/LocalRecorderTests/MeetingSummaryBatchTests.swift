import XCTest
@testable import LocalRecorder

final class MeetingSummaryBatchTests: XCTestCase {
    private let messages = (0..<5).map {
        MeetingTranscriptItem(startTime: Double($0), endTime: Double($0 + 1), speaker: "Speaker", text: "Message \($0)")
    }

    func testSharedTranscriptFormatterPreservesPromptLayout() {
        XCTAssertEqual(formattedMeetingTranscript([]), "")
        let transcript = [
            MeetingTranscriptItem(startTime: 0, endTime: 1.25, speaker: "You", text: "Hello"),
            MeetingTranscriptItem(startTime: 61.125, endTime: 62.5, speaker: "José", text: "First line\nSecond line")
        ]
        XCTAssertEqual(formattedMeetingTranscript(transcript),
                       "[0.00-1.25] You: Hello\n[61.12-62.50] José: First line\nSecond line")
    }

    func testBatchesCarryPreviousSummaryAndCountCalls() async throws {
        var calls = 0
        let result = try await generateMeetingSummary(transcript: messages, batchSize: 2) { batch, previous, call, total in
            calls += 1
            XCTAssertEqual(call, calls)
            XCTAssertEqual(total, 3)
            XCTAssertEqual(batch, Array(self.messages[((call - 1) * 2)..<min(call * 2, 5)]))
            XCTAssertEqual(previous?.summary, call == 1 ? nil : "Summary \(call - 1)")
            XCTAssertEqual(previous?.actionItems, call == 1 ? nil : ["Task \(call - 1)"])
            return MeetingSummary(summary: "Summary \(call)", actionItems: ["Task \(call)"])
        }
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(result, MeetingSummary(summary: "Summary 3", actionItems: ["Task 3"]))
    }

    func testEmptyTranscriptDoesNotCallProvider() async throws {
        let result = try await generateMeetingSummary(transcript: [], batchSize: 2) { _, _, _, _ in
            XCTFail("Empty transcripts must not call the provider")
            throw MeetingAnsweringError.emptyResponse
        }
        XCTAssertEqual(result, MeetingSummary(summary: "", actionItems: []))
    }

    func testProviderFailureStopsBatching() async throws {
        var calls = 0
        do {
            _ = try await generateMeetingSummary(transcript: messages, batchSize: 2) { _, _, call, _ in
                calls += 1
                if call == 2 { throw MeetingAnsweringError.emptyResponse }
                return MeetingSummary(summary: "First", actionItems: [])
            }
            XCTFail("Expected provider failure")
        } catch MeetingAnsweringError.emptyResponse { }
        XCTAssertEqual(calls, 2)
    }

    func testCancellationBetweenBatchesStopsBeforeNextProviderCall() async throws {
        let messages = messages
        let task = Task {
            var calls = 0
            do {
                _ = try await generateMeetingSummary(transcript: messages, batchSize: 2) { _, _, _, _ in
                    calls += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                    return MeetingSummary(summary: "First", actionItems: [])
                }
                XCTFail("Expected cancellation")
            } catch is CancellationError { }
            return calls
        }
        let calls = try await task.value
        XCTAssertEqual(calls, 1)
    }
}
