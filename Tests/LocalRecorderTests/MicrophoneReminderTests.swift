import XCTest
@testable import LocalRecorder

final class MicrophoneReminderTests: XCTestCase {
    func testApplicationPickerReadsBundleID() {
        XCTAssertEqual(MicrophoneActivity.bundleID(for: URL(filePath: "/System/Library/CoreServices/Finder.app")), "com.apple.finder")
        XCTAssertNil(MicrophoneActivity.bundleID(for: URL(filePath: "/missing.app")))
    }

    func testOneMinuteOncePerContinuousSession() {
        var reminder = MicrophoneReminder()
        let start = SuspendingClock.now
        func poll(_ seconds: Double, _ active: Bool? = true, suppressed: Bool = false) -> Bool {
            reminder.update(active: active, suppressed: suppressed, now: start.advanced(by: .seconds(seconds)))
        }
        XCTAssertFalse(poll(0))
        XCTAssertFalse(poll(59.99))
        XCTAssertTrue(poll(60))
        XCTAssertFalse(poll(65, nil))
        XCTAssertFalse(poll(130))
        XCTAssertFalse(poll(135, false))
        XCTAssertFalse(poll(140))
        XCTAssertFalse(poll(190, false))
        XCTAssertFalse(poll(195))
        XCTAssertFalse(poll(200))
        XCTAssertTrue(poll(255))
    }

    func testReadFailureBreaksTimingAndSuppressionLastsUntilIdle() {
        var reminder = MicrophoneReminder()
        let now = SuspendingClock.now
        XCTAssertFalse(reminder.update(active: true, suppressed: false, now: now))
        XCTAssertFalse(reminder.update(active: nil, suppressed: false, now: now.advanced(by: .seconds(55))))
        XCTAssertFalse(reminder.update(active: true, suppressed: false, now: now.advanced(by: .seconds(60))))
        XCTAssertFalse(reminder.update(active: true, suppressed: true, now: now.advanced(by: .seconds(90))))
        XCTAssertFalse(reminder.update(active: true, suppressed: false, now: now.advanced(by: .seconds(150))))
        XCTAssertFalse(reminder.update(active: false, suppressed: false, now: now.advanced(by: .seconds(155))))
        XCTAssertFalse(reminder.handled)
    }

    func testSystemExclusionsLeaveMeetingClientsEligible() {
        let excluded = MicrophoneActivity.excludedBundleIDs.union(["example.dictation"])
        let clients = ["com.apple.inputmethod.ironwood", "com.apple.accessibility.LiveTranscriptionAgent",
                       "com.apple.Sound-Settings.extension", "example.dictation.helper", "com.apple.FaceTime", "com.google.Chrome.helper"]
        XCTAssertEqual(clients.filter {
            MicrophoneActivity.includes(pid: getpid() + 1, bundleID: $0, excluding: excluded)
        }, ["com.apple.FaceTime", "com.google.Chrome.helper"])
    }

    func testFilterIgnoresSelfAndExcludesOnlySelectedAppsAndTheirHelpers() {
        let other = getpid() + 1
        XCTAssertFalse(MicrophoneActivity.includes(pid: getpid(), bundleID: "unrelated"))
        XCTAssertFalse(MicrophoneActivity.includes(pid: other, bundleID: "com.localrecorder.app"))
        XCTAssertFalse(MicrophoneActivity.includes(pid: other, bundleID: "com.apple.CoreSpeech"))
        XCTAssertTrue(MicrophoneActivity.includes(pid: other, bundleID: "com.apple.FaceTime"))
        XCTAssertFalse(MicrophoneActivity.includes(pid: other, bundleID: ""))
        XCTAssertTrue(MicrophoneActivity.includes(pid: other, bundleID: "com.google.Chrome.helper"))
        let excluded: Set<String> = ["example.dictation"]
        XCTAssertFalse(MicrophoneActivity.includes(pid: other, bundleID: "example.dictation", excluding: excluded))
        XCTAssertFalse(MicrophoneActivity.includes(pid: other, bundleID: "example.dictation.helper", excluding: excluded))
        XCTAssertTrue(MicrophoneActivity.includes(pid: other, bundleID: "example.dictationPlus", excluding: excluded))
    }
}
