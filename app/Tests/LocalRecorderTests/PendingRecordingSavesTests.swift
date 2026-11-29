import XCTest
@testable import LocalRecorder

final class PendingRecordingSavesTests: XCTestCase {
    @MainActor
    func testTerminationWaitsForEveryOutstandingSave() async {
        let saves = PendingRecordingSaves()
        var releases: [CheckedContinuation<Void, Never>] = []
        var completed = 0
        for _ in 0..<2 {
            saves.add {
                await withCheckedContinuation { releases.append($0) }
                completed += 1
            }
        }
        while releases.count < 2 { await Task.yield() }
        var finished = false
        let termination = Task { @MainActor in
            await saves.waitForAll()
            finished = true
        }
        await Task.yield()
        XCTAssertFalse(finished)
        releases[0].resume()
        while completed < 1 { await Task.yield() }
        XCTAssertFalse(finished)
        releases[1].resume()
        await termination.value
        XCTAssertTrue(finished)
        XCTAssertEqual(completed, 2)
        // Already completed saves must not hold up a later quit.
        await saves.waitForAll()
    }

    @MainActor
    func testIdleTerminationDoesNotWait() async {
        await PendingRecordingSaves().waitForAll()
    }
}
