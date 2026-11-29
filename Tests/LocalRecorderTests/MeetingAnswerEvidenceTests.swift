import XCTest
@testable import LocalRecorder

final class MeetingAnswerEvidenceTests: XCTestCase {
    private enum Failure: Error { case exhausted }

    func testShortAnswerUsesTranscriptDirectly() async throws {
        let answer = try await generateMeetingAnswer(question: "Q", transcript: "T", tokenCount: 1, chunkSize: 10, makeChunks: { XCTFail("Short answers do not chunk"); return [] }) { request in
            XCTAssertEqual(request.stage, .short)
            XCTAssertEqual(request.context, "T")
            return "A"
        }
        XCTAssertEqual(answer, "A")
    }

    func testChunkEvidenceIsUsedForFinalAnswer() async throws {
        let answer = try await generateMeetingAnswer(question: "Q", transcript: "long", tokenCount: 20, chunkSize: 10, makeChunks: { ["none", "fact"] }) { request in
            switch request.stage {
            case .short: XCTFail("Long answers do not use the short path"); return ""
            case .chunk: return request.context.contains("fact") ? "Relevant fact" : "None"
            case .final:
                XCTAssertEqual(request.context, "Evidence batch 1:\nRelevant fact")
                return "Final answer"
            }
        }
        XCTAssertEqual(answer, "Final answer")
    }

    func testEmptyChunkEvidenceSkipsFinalRequest() async throws {
        let answer = try await generateMeetingAnswer(question: "Q", transcript: "long", tokenCount: 20, chunkSize: 10, makeChunks: { ["None"] }) { request in
            XCTAssertEqual(request.stage, .chunk)
            return "None"
        }
        XCTAssertEqual(answer, "I couldn’t find an answer to that in the transcript.")
    }

    func testSharedWorkflowPropagatesProviderErrors() async {
        do {
            _ = try await generateMeetingAnswer(question: "Q", transcript: "long", tokenCount: 20, chunkSize: 10, makeChunks: { ["chunk"] }) { _ in
                throw Failure.exhausted
            }
            XCTFail("Provider errors must propagate through the shared workflow")
        } catch Failure.exhausted {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testSuccessfulNoneIsExcludedFromEvidence() async throws {
        let evidence = try await collectMeetingAnswerEvidence(chunks: ["None", " none. ", "Relevant fact"]) { _, chunk in
            chunk
        }
        XCTAssertEqual(evidence, ["Relevant fact"])
        let absent = try await collectMeetingAnswerEvidence(chunks: ["None"]) { _, chunk in chunk }
        XCTAssertTrue(absent.isEmpty)
    }

    func testFailurePropagatesWithOrWithoutOtherEvidence() async {
        for chunks in [["failure"], ["Relevant fact", "failure"], ["None", "failure"]] {
            do {
                _ = try await collectMeetingAnswerEvidence(chunks: chunks) { _, chunk in
                    if chunk == "failure" { throw Failure.exhausted }
                    return chunk
                }
                XCTFail("A failed chunk must not become missing evidence")
            } catch Failure.exhausted {
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testEmptyProviderAnswerPropagatesWithOtherEvidence() async {
        do {
            _ = try await collectMeetingAnswerEvidence(chunks: [#"{"answer":"Relevant fact"}"#, #"{"answer":""}"#]) { _, response in
                try decodeMeetingAnswer(response)
            }
            XCTFail("An empty provider answer must not become missing evidence")
        } catch MeetingAnsweringError.emptyResponse {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testCancellationPropagates() async {
        do {
            _ = try await collectMeetingAnswerEvidence(chunks: ["chunk"]) { _, _ in
                throw CancellationError()
            }
            XCTFail("Cancellation must not become missing evidence")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
