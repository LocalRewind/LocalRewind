import XCTest
@testable import LocalRecorder

final class MeetingTimelineTests: XCTestCase {
    private final class ConfirmedSections: @unchecked Sendable {
        private let lock = NSLock()
        private var sections: [MeetingTimelineItem] = []
        func append(_ section: MeetingTimelineItem) {
            lock.lock()
            defer { lock.unlock() }
            sections.append(section)
        }
        func snapshot() -> [MeetingTimelineItem] {
            lock.lock()
            defer { lock.unlock() }
            return sections
        }
    }

    private let batchResponses = [
        #"{"sections":[{"startIndex":0,"action":"new","title":"Pricing","summary":"Initial pricing notes."}]}"#,
        #"{"sections":[{"startIndex":0,"action":"continue","title":"Pricing","summary":"Updated pricing notes."}]}"#,
        #"{"sections":[{"startIndex":0,"action":"new","title":"Hiring","summary":"Hiring notes."}]}"#
    ]
    private let messages = (0..<6).map {
        MeetingTranscriptItem(startTime: Double($0 * 10), endTime: Double($0 * 10 + 9), speaker: "Speaker", text: "Message \($0)")
    }

    func testPublishesPreviousTopicOnNewAndLastTopicAtCompletion() async throws {
        let confirmed = ConfirmedSections()
        let result = try await generateTopicTimeline(transcript: messages, batchSize: 2,
            onSectionConfirmed: { confirmed.append($0) }) { _, call, _ in
                XCTAssertTrue(confirmed.snapshot().isEmpty, "Continued topics must remain buffered until the next new topic.")
                return self.batchResponses[call - 1]
            }
        XCTAssertEqual(confirmed.snapshot().map(\.topic), ["Pricing", "Hiring"])
        XCTAssertEqual(confirmed.snapshot().first?.summary, "Updated pricing notes.")
        XCTAssertEqual(confirmed.snapshot().map(\.id), result.map(\.id))
    }

    func testLaterFailureKeepsClosedTopicWithoutPublishingOpenTopic() async throws {
        enum Failure: Error { case stopped }
        let confirmed = ConfirmedSections()
        let transcript = (0..<8).map {
            MeetingTranscriptItem(startTime: Double($0), endTime: Double($0 + 1), speaker: "Speaker", text: "Message \($0)")
        }
        do {
            _ = try await generateTopicTimeline(transcript: transcript, batchSize: 2,
                onSectionConfirmed: { confirmed.append($0) }) { _, call, _ in
                    if call == 4 {
                        XCTAssertEqual(confirmed.snapshot().map(\.topic), ["Pricing"])
                        throw Failure.stopped
                    }
                    return self.batchResponses[call - 1]
                }
            XCTFail("Expected the scripted failure.")
        } catch Failure.stopped { }
        XCTAssertEqual(confirmed.snapshot().map(\.summary), ["Updated pricing notes."])
    }

    func testMultipleTopicsWithinFirstBatchKeepSourceBoundaries() throws {
        let response = #"{"sections":[{"startIndex":0,"action":"new","title":"Pricing","summary":"Pricing discussed."},{"startIndex":2,"action":"new","title":"Hiring","summary":"Hiring discussed."},{"startIndex":5,"action":"new","title":"Pricing","summary":"Pricing revisited."}]}"#
        let decision = try decodeTimelineBatch(response, messageCount: 6, hasPrevious: false)
        let result = coalescedTimelineSections(applyingTimelineBatch(decision, messages: messages, to: []))
        XCTAssertEqual(result.map(\.topic), ["Pricing", "Hiring", "Pricing"])
        XCTAssertEqual(result.map(\.startTime), [0, 20, 50])
        XCTAssertEqual(result.map(\.endTime), [19, 49, 59])
    }

    func testContinuationThenNewTopicPreservesIdentityAndBoundary() throws {
        let previous = MeetingTimelineItem(startTime: -20, endTime: -1, topic: "Pricing", summary: "Old summary")
        let response = #"{"sections":[{"startIndex":0,"action":"continue","title":"Pricing","summary":"Updated summary."},{"startIndex":3,"action":"new","title":"Hiring","summary":"New summary."}]}"#
        let decision = try decodeTimelineBatch(response, messageCount: 6, hasPrevious: true)
        let result = applyingTimelineBatch(decision, messages: messages, to: [previous])
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result[0].id, previous.id)
        XCTAssertEqual(result[0].startTime, -20)
        XCTAssertEqual(result[0].endTime, 29)
        XCTAssertEqual(result[0].summary, "Updated summary.")
        XCTAssertEqual(result[1].startTime, 30)
    }

    func testRejectsInvalidBoundariesAndContinuations() {
        for sections in [
            #"[]"#,
            #"[{"startIndex":1,"action":"new","title":"A","summary":"A"}]"#,
            #"[{"startIndex":0,"action":"continue","title":"A","summary":"A"}]"#,
            #"[{"startIndex":0,"action":"new","title":"A","summary":"A"},{"startIndex":6,"action":"new","title":"B","summary":"B"}]"#,
            #"[{"startIndex":0,"action":"new","title":"A","summary":"A"},{"startIndex":0,"action":"new","title":"B","summary":"B"}]"#,
            #"[{"startIndex":0,"action":"new","title":"A","summary":"A"},{"startIndex":2,"action":"continue","title":"B","summary":"B"}]"#
        ] {
            XCTAssertThrowsError(try decodeTimelineBatch("{\"sections\":\(sections)}", messageCount: 6, hasPrevious: false))
        }
    }

    func testMergingNotesPreservesDetailsBeyondFormerCharacterLimit() {
        let earlierNotes = String(repeating: "Earlier discussion ", count: 40) + ". "
        let laterNotes = "Maya will deliver the revised estimate on Friday."
        let sections = [
            MeetingTimelineItem(startTime: 0, endTime: 10, topic: "Estimate", summary: earlierNotes),
            MeetingTimelineItem(startTime: 10, endTime: 20, topic: "Estimate", summary: laterNotes)
        ]
        let result = coalescedTimelineSections(sections)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].summary, earlierNotes.trimmingCharacters(in: .whitespacesAndNewlines) + " " + laterNotes)
    }

    func testAdjacentDuplicateTitlesStillMerge() {
        let sections = [
            MeetingTimelineItem(startTime: 0, endTime: 10, topic: "Pricing", summary: "First"),
            MeetingTimelineItem(startTime: 10, endTime: 20, topic: "pricing!", summary: "Second")
        ]
        let result = coalescedTimelineSections(sections)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].endTime, 20)
    }

    func testGeneratedSectionIsLimitedToFourSentences() throws {
        let decision = try decodeTimelineBatch(#"{"sections":[{"startIndex":0,"action":"new","title":"Pricing","summary":"One. Two. Three. Four. Five."}]}"#, messageCount: 6, hasPrevious: false)
        let result = applyingTimelineBatch(decision, messages: messages, to: [])
        XCTAssertEqual(result.first?.summary, "One. Two. Three. Four.")
    }

    func testMergedSectionsAreLimitedToFourSentences() {
        let result = coalescedTimelineSections([
            MeetingTimelineItem(startTime: 0, endTime: 10, topic: "Pricing", summary: "One. Two. Three."),
            MeetingTimelineItem(startTime: 10, endTime: 20, topic: "Pricing", summary: "Four. Five.")
        ])
        XCTAssertEqual(result.first?.summary, "One. Two. Three. Four.")
        XCTAssertEqual(limitedTimelineSummary("  One sentence.  "), "One sentence.")
    }
}
