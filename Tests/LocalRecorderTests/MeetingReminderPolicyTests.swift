import Foundation
import XCTest
@testable import LocalRecorder

final class MeetingReminderPolicyTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    func testEndReminderWaitsTenSecondsAndRequiresOverlappingRecording() {
        let end = start.addingTimeInterval(1_800)
        for offset: TimeInterval in [-1, 0, 9.999] {
            XCTAssertFalse(MeetingReminderPolicy.calendarEndReminderIsDue(end: end, recordingStart: start, now: end.addingTimeInterval(offset)))
        }
        for offset: TimeInterval in [10, 15, 60] {
            XCTAssertTrue(MeetingReminderPolicy.calendarEndReminderIsDue(end: end, recordingStart: start, now: end.addingTimeInterval(offset)))
        }
        for recordingStart in [end, end.addingTimeInterval(1)] {
            XCTAssertFalse(MeetingReminderPolicy.calendarEndReminderIsDue(end: end, recordingStart: recordingStart, now: end.addingTimeInterval(20)))
        }
    }

    func testOldOrMissingReminderCannotStopAnotherRecording() {
        XCTAssertTrue(MeetingReminderPolicy.canStopRecording(reminderSession: "current", currentSession: "current"))
        XCTAssertFalse(MeetingReminderPolicy.canStopRecording(reminderSession: "old", currentSession: "current"))
        XCTAssertFalse(MeetingReminderPolicy.canStopRecording(reminderSession: nil, currentSession: "current"))
        XCTAssertFalse(MeetingReminderPolicy.canStopRecording(reminderSession: "old", currentSession: nil))
        XCTAssertFalse(MeetingReminderPolicy.canStopRecording(reminderSession: nil, currentSession: nil))
    }

    func testCalendarReservesReminderBeforeHuddleOrBrowserCanNotify() {
        let end = start.addingTimeInterval(1_800)
        for elapsed: TimeInterval in [0, 10, 29, 30, 60, 240, 1_799] {
            XCTAssertTrue(MeetingReminderPolicy.calendarHasPriority(start: start, end: end, now: start.addingTimeInterval(elapsed)))
        }
        XCTAssertFalse(MeetingReminderPolicy.calendarReminderIsDue(start: start, end: end, now: start.addingTimeInterval(10)))
    }

    func testCalendarReminderStartsAtThirtySecondsAndStopsAtEventEnd() {
        let end = start.addingTimeInterval(1_800)
        for elapsed: TimeInterval in [-1, 0, 29.999, 1_800, 1_801] {
            XCTAssertFalse(MeetingReminderPolicy.calendarReminderIsDue(start: start, end: end, now: start.addingTimeInterval(elapsed)))
        }
        for elapsed: TimeInterval in [30, 31, 60, 1_799] {
            XCTAssertTrue(MeetingReminderPolicy.calendarReminderIsDue(start: start, end: end, now: start.addingTimeInterval(elapsed)))
        }
    }

    func testOutsideCalendarWindowOtherDetectionCanNotify() {
        let end = start.addingTimeInterval(1_800)
        for now in [start.addingTimeInterval(-1), end, end.addingTimeInterval(1)] {
            XCTAssertFalse(MeetingReminderPolicy.calendarHasPriority(start: start, end: end, now: now))
        }
    }

    func testDetectionDelaysMatchIntendedPolicy() {
        XCTAssertEqual(MeetingReminderPolicy.detectionDelay(isBrowser: true, isHuddle: true), 10)
        XCTAssertEqual(MeetingReminderPolicy.detectionDelay(isBrowser: false, isHuddle: true), 10)
        XCTAssertEqual(MeetingReminderPolicy.detectionDelay(isBrowser: true, isHuddle: false), 60)
        XCTAssertEqual(MeetingReminderPolicy.detectionDelay(isBrowser: false, isHuddle: false), 240)
        XCTAssertEqual(MeetingReminderPolicy.calendarDelay, 30)
        XCTAssertEqual(MeetingReminderPolicy.durationDescription(MeetingReminderPolicy.huddleDelay), "about 10 seconds")
        XCTAssertEqual(MeetingReminderPolicy.durationDescription(MeetingReminderPolicy.browserDelay), "about 1 minute")
        XCTAssertEqual(MeetingReminderPolicy.durationDescription(MeetingReminderPolicy.nativeAppDelay), "about 4 minutes")
        XCTAssertEqual(MeetingReminderPolicy.durationDescription(MeetingReminderPolicy.calendarDelay), "about 30 seconds")
    }
}
