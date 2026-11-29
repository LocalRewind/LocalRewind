import XCTest
@testable import LocalRecorder

final class MeetingProcessingStateTests: XCTestCase {
    func testMissingOutputsCompleteSummaryAndNotesBeforeTitle() {
        XCTAssertEqual(MeetingProcessingStep.missingOutputs(hasSummary: false, hasNotes: false, needsTitle: true),
                       [.summary, .timeline, .title])
        XCTAssertEqual(MeetingProcessingStep.missingOutputs(hasSummary: true, hasNotes: false, needsTitle: true),
                       [.timeline, .title])
        XCTAssertEqual(MeetingProcessingStep.missingOutputs(hasSummary: false, hasNotes: true, needsTitle: false),
                       [.summary])
        XCTAssertEqual(MeetingProcessingStep.missingOutputs(hasSummary: true, hasNotes: true, needsTitle: true), [.title])
        XCTAssertEqual(MeetingProcessingStep.missingOutputs(hasSummary: true, hasNotes: true, needsTitle: false), [])
    }

    func testSummaryFailureKeepsNotesQueued() {
        var states = Dictionary(uniqueKeysWithValues: MeetingProcessingStep.allCases.map { ($0, MeetingProcessingState.queued) })
        states.recordFailure("Summary unavailable", at: .summary)
        XCTAssertEqual(states[.summary], .failed("Summary unavailable"))
        XCTAssertTrue(states[.summary]?.isFailed == true)
        XCTAssertFalse(states[.summary]?.isActive == true)
        XCTAssertEqual(states[.timeline], .queued)
        XCTAssertEqual(states[.title], .queued)
    }

    func testTranscriptionFailureBlocksLaterStepsAndAllowsRetry() {
        var states = Dictionary(uniqueKeysWithValues: MeetingProcessingStep.allCases.map { ($0, MeetingProcessingState.queued) })
        states.recordFailure("Audio unavailable", at: .transcript)
        XCTAssertEqual(states[.transcript], .failed("Audio unavailable"))
        for step in [MeetingProcessingStep.summary, .timeline, .title] {
            XCTAssertEqual(states[step], .waitingForTranscript)
        }
        XCTAssertFalse(states.values.contains { $0.isActive })
        states[.transcript] = .retrying(attempt: 1, total: 3)
        XCTAssertTrue(states[.transcript]?.isActive == true)
        XCTAssertEqual(states[.transcript]?.displayText, "Retrying (1/3)")
    }
}
