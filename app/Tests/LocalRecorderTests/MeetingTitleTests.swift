import Foundation
import XCTest
@testable import LocalRecorder

final class MeetingTitleTests: XCTestCase {
    private func recording(title: String = "Meeting") -> Meeting {
        Meeting(id: UUID(), title: title, date: Date(), duration: 30, appName: "Meeting",
                fileURL: nil, systemAudioURL: nil, combinedURL: nil)
    }

    private func withDatabase(_ test: (RecorderDatabase, URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("test.sqlite3")
        try test(RecorderDatabase(url: url), url)
    }

    func testPlaceholderUsesDatabaseRowNumberAcrossDeletionAndReload() throws {
        try withDatabase { database, url in
            let first = try XCTUnwrap(database.insertRecording(recording()))
            let second = try XCTUnwrap(database.insertRecording(recording()))
            XCTAssertEqual(first.title, "Meeting 1")
            XCTAssertEqual(second.title, "Meeting 2")
            try database.deleteMeeting(id: first.id)
            let third = try XCTUnwrap(database.insertRecording(recording()))
            XCTAssertEqual(third.title, "Meeting 3")
            let reloaded = try XCTUnwrap(RecorderDatabase(url: url).meetings().first { $0.id == third.id })
            XCTAssertEqual(reloaded.databaseEntryNumber, 3)
            XCTAssertTrue(reloaded.acceptsGeneratedTitle)
        }
    }

    func testCustomAndGeneratedTitlesStayProtectedAfterReload() throws {
        try withDatabase { database, url in
            var meeting = try XCTUnwrap(database.insertRecording(recording()))
            // Even changing back to the placeholder must not re-enable naming.
            meeting.titleState = .custom
            XCTAssertTrue(database.upsert(meeting))
            XCTAssertFalse(try XCTUnwrap(RecorderDatabase(url: url).meetings().first).acceptsGeneratedTitle)
            meeting.title = "Launch Schedule and Budget"
            meeting.titleState = .generated
            XCTAssertTrue(database.upsert(meeting))
            let saved = try XCTUnwrap(RecorderDatabase(url: url).meetings().first)
            XCTAssertEqual(saved.title, meeting.title)
            XCTAssertEqual(saved.titleState, .generated)
            XCTAssertFalse(saved.acceptsGeneratedTitle)
            XCTAssertEqual(saved.databaseEntryNumber, meeting.databaseEntryNumber)
        }
    }

    func testUnmarkedAndChangedPlaceholderTitlesAreIneligible() {
        var meeting = recording(title: "Meeting 4")
        meeting.databaseEntryNumber = 4
        XCTAssertFalse(meeting.acceptsGeneratedTitle)
        meeting.titleState = .pending
        XCTAssertTrue(meeting.acceptsGeneratedTitle)
        meeting.title = "My own title"
        XCTAssertFalse(meeting.acceptsGeneratedTitle)
        meeting.title = "Meeting 5"
        XCTAssertFalse(meeting.acceptsGeneratedTitle)
    }

    func testTitleOutputIsAtMostSixWordsAndRejectsEmptyAnswers() throws {
        XCTAssertEqual(try MeetingTitle.normalized("  “Launch schedule and budget”\n"), "Launch schedule and budget")
        XCTAssertEqual(try MeetingTitle.normalized("One two\nthree four five six seven eight"), "One two three four five six")
        XCTAssertThrowsError(try MeetingTitle.normalized(" \n\t"))
        XCTAssertThrowsError(try MeetingTitle.normalized("None"))
    }
}
