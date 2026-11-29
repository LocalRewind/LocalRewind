import Foundation
import XCTest
@testable import LocalRecorder

final class MeetingDetectionServiceTests: XCTestCase {
    @MainActor
    func testServiceRestoresFlagsAndPrunesCandidateHistory() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date().timeIntervalSince1970
        let recentHash = String(repeating: "b", count: 64)
        let expiredHash = String(repeating: "a", count: 64)
        defaults.set([recentHash: now - 60, expiredHash: now - 90_000], forKey: "handled_meeting_candidate_hashes")
        let database = RecorderDatabase(url: folder.appendingPathComponent("test.sqlite3"))
        try database.setCalendarMeetingFlag(eventID: "meeting", expiresAt: Date().addingTimeInterval(3600))

        let service = MeetingDetectionService(database: database, userDefaults: defaults)

        XCTAssertEqual(service.calendarMeetingFlags, ["meeting"])
        XCTAssertEqual(service.activeAppName, "No meeting detected")
        let history = defaults.dictionary(forKey: "handled_meeting_candidate_hashes") as? [String: TimeInterval]
        XCTAssertEqual(history, [recentHash: now - 60])
    }
}
