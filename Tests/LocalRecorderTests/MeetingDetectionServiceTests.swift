import Foundation
import XCTest
@testable import LocalRecorder

final class MeetingDetectionServiceTests: XCTestCase {
    @MainActor
    func testServiceRestoresCalendarFlags() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let database = RecorderDatabase(url: folder.appendingPathComponent("test.sqlite3"))
        try database.setCalendarMeetingFlag(eventID: "meeting", expiresAt: Date().addingTimeInterval(3600))

        let service = MeetingDetectionService(database: database, userDefaults: defaults)

        XCTAssertEqual(service.calendarMeetingFlags, ["meeting"])
    }
}
