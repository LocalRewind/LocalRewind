import XCTest
@testable import LocalRecorder

@MainActor
final class AskQuestionScopeTests: XCTestCase {
    func testPendingAnswerSurvivesViewReopenAndScopesStaySeparate() async {
        let meetingID = UUID()
        var histories: [String: String] = [:]
        var continuation: CheckedContinuation<(String, [AskCitation]), any Error>?
        let answerStarted = expectation(description: "answer started")
        let answerSaved = expectation(description: "completed answer saved")
        let scopes = AskQuestionScopes()

        func makeScope(_ key: String, ids: [UUID]) -> AskQuestionScope {
            scopes.scope(for: key, meetingIDs: ids, load: { histories[key] }, save: { histories[key] = $0 }, answer: { _ in
                answerStarted.fulfill()
                return try await withCheckedThrowingContinuation { continuation = $0 }
            })
        }

        let first = makeScope("meeting:\(meetingID)", ids: [meetingID])
        first.submit("What happened?")
        await fulfillment(of: [answerStarted], timeout: 2)
        let reopened = makeScope("meeting:\(meetingID)", ids: [meetingID])
        XCTAssertTrue(first === reopened)
        XCTAssertEqual(reopened.items.first?.question, "What happened?")
        XCTAssertTrue(reopened.items.first?.isLoading == true)
        let other = makeScope("project:\(UUID())", ids: [meetingID])
        XCTAssertTrue(other.items.isEmpty)

        // Observe the durable write after the suspended fake answer completes.
        let originalSave = histories["meeting:\(meetingID)"]
        let citation = AskCitation(meetingID: meetingID, startTime: 42.5)
        continuation?.resume(returning: ("It happened.", [citation]))
        for _ in 0..<100 {
            if let payload = histories["meeting:\(meetingID)"], payload != originalSave,
               let items = try? JSONDecoder().decode([IndependentQuestion].self, from: Data(payload.utf8)), items.first?.answer != nil {
                XCTAssertEqual(items.first?.citations, [citation])
                answerSaved.fulfill()
                break
            }
            await Task.yield()
        }
        await fulfillment(of: [answerSaved], timeout: 2)
        XCTAssertEqual(reopened.items.first?.answer, "It happened.")
        XCTAssertTrue(other.items.isEmpty)
    }

    func testLoadsLegacyAnswerWithoutCitations() throws {
        let chunkID = UUID()
        let payload = """
        [{"id":"\(UUID())","question":"Question","answer":"Answer [S1]","sources":["\(chunkID)"],"isLoading":false}]
        """
        let items = try JSONDecoder().decode([IndependentQuestion].self, from: Data(payload.utf8))
        XCTAssertEqual(items.first?.answer, "Answer [S1]")
        XCTAssertNil(items.first?.citations)
    }

    func testInvalidatedScopeCannotRecreateDeletedHistory() async {
        var saves = 0
        var continuation: CheckedContinuation<(String, [AskCitation]), any Error>?
        let answerStarted = expectation(description: "answer started")
        let scope = AskQuestionScope(meetingIDs: [UUID()], load: { nil }, save: { _ in saves += 1 }, answer: { _ in
            answerStarted.fulfill()
            return try await withCheckedThrowingContinuation { continuation = $0 }
        })
        scope.submit("Question")
        await fulfillment(of: [answerStarted], timeout: 2)
        XCTAssertEqual(saves, 1)
        scope.invalidate()
        continuation?.resume(returning: ("Late answer", []))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(saves, 1)
    }

    func testFailedHistoryLoadDoesNotOverwriteAndNextAcquisitionRetries() {
        var failLoad = true
        var saves = 0
        let scopes = AskQuestionScopes()
        let key = "meeting:\(UUID())"
        let load: () throws -> String? = {
            if failLoad { throw NSError(domain: "test", code: 1) }
            return nil
        }
        let answer: (String) async throws -> (String, [AskCitation]) = { _ in ("answer", []) }
        let first = scopes.scope(for: key, meetingIDs: [], load: load, save: { _ in saves += 1 }, answer: answer)
        XCTAssertNotNil(first.historyError)
        first.submit("Question")
        XCTAssertEqual(saves, 0)

        failLoad = false
        let retried = scopes.scope(for: key, meetingIDs: [], load: load, save: { _ in saves += 1 }, answer: answer)
        XCTAssertFalse(first === retried)
        XCTAssertNil(retried.historyError)
    }
}
