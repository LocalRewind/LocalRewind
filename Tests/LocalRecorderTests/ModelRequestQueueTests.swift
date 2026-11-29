import XCTest
@testable import LocalRecorder

final class ModelRequestQueueTests: XCTestCase {
    private enum Failure: Error { case exhausted }
    private enum Scenario { case failure, runningCancellation, waitingCancellation }

    private actor Probe {
        var events: [Int] = []
        var active = 0
        var maximumActive = 0
        var outcomes: [Int: String] = [:]

        func enter(_ id: Int) {
            events.append(id)
            active += 1
            maximumActive = max(maximumActive, active)
        }

        func leave() { active -= 1 }
        func finish(_ id: Int, outcome: String) { outcomes[id] = outcome }
    }

    func testExhaustedFailureReleasesSlotAfterAllRetries() async {
        await checkQueue(.failure)
    }

    func testRunningCancellationReleasesSlotWithoutRetrying() async {
        await checkQueue(.runningCancellation)
    }

    func testWaitingCancellationReleasesSlotWithoutRunningOperation() async {
        await checkQueue(.waitingCancellation)
    }

    private func checkQueue(_ scenario: Scenario) async {
        let queue = ModelRequestQueue()
        let probe = Probe()
        let gate = AsyncStream<Void>.makeStream()
        let started = expectation(description: "First operation holds the slot")
        let completed = (0..<4).map { expectation(description: "Request \($0) completed") }

        let first = Task {
            do {
                try await queue.run {
                    await probe.enter(0)
                    // A suspended operation must retain the slot, including across retries.
                    started.fulfill()
                    for await _ in gate.stream { break }
                    await probe.leave()
                    try Task.checkCancellation()
                    if scenario == .failure { throw Failure.exhausted }
                }
                await probe.finish(0, outcome: "success")
            } catch is CancellationError {
                await probe.finish(0, outcome: "cancelled")
            } catch Failure.exhausted {
                await probe.finish(0, outcome: "exhausted")
            } catch {
                await probe.finish(0, outcome: "unexpected: \(error)")
            }
            completed[0].fulfill()
        }
        started.assertForOverFulfill = false // The failing request runs four attempts.
        await fulfillment(of: [started], timeout: 5)

        var followers: [Task<Void, Never>] = []
        for id in 1...3 {
            let enqueued = expectation(description: "Request \(id) reached the queue")
            let task = Task {
                await ModelRequestQueue.$onStatus.withValue({ status in
                    if status == .queued { enqueued.fulfill() }
                }) {
                    do {
                        try await queue.run {
                            await probe.enter(id)
                            await Task.yield()
                            await probe.leave()
                        }
                        await probe.finish(id, outcome: "success")
                    } catch is CancellationError {
                        await probe.finish(id, outcome: "cancelled")
                    } catch {
                        await probe.finish(id, outcome: "unexpected: \(error)")
                    }
                    completed[id].fulfill()
                }
            }
            followers.append(task)
            await fulfillment(of: [enqueued], timeout: 5)
        }

        if scenario == .runningCancellation { first.cancel() }
        if scenario == .waitingCancellation { followers[0].cancel() }
        gate.continuation.finish()
        await fulfillment(of: completed, timeout: 5)

        let events = await probe.events
        let maximumActive = await probe.maximumActive
        let active = await probe.active
        let outcomes = await probe.outcomes
        XCTAssertEqual(events, scenario == .failure ? [0, 0, 0, 0, 1, 2, 3] :
            (scenario == .waitingCancellation ? [0, 2, 3] : [0, 1, 2, 3]))
        XCTAssertEqual(maximumActive, 1, "Operations must never overlap")
        XCTAssertEqual(active, 0)
        XCTAssertEqual(outcomes[0], scenario == .failure ? "exhausted" :
            (scenario == .runningCancellation ? "cancelled" : "success"))
        XCTAssertEqual(outcomes[1], scenario == .waitingCancellation ? "cancelled" : "success")
        XCTAssertEqual(outcomes[2], "success")
        XCTAssertEqual(outcomes[3], "success")
    }
}
