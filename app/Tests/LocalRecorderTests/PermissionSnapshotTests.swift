import AVFoundation
import UserNotifications
import XCTest
@testable import LocalRecorder

final class PermissionSnapshotTests: XCTestCase {
    func testNotificationStatusesShareTheSameEnabledPolicy() {
        for status in [UNAuthorizationStatus.authorized, .provisional] {
            XCTAssertTrue(PermissionSnapshot(microphone: .notDetermined, accessibility: false, notifications: status).notificationsGranted)
        }
        for status in [UNAuthorizationStatus.notDetermined, .denied] {
            XCTAssertFalse(PermissionSnapshot(microphone: .notDetermined, accessibility: false, notifications: status).notificationsGranted)
        }
    }

    func testMicrophoneIsGrantedOnlyWhenAuthorized() {
        XCTAssertTrue(PermissionSnapshot(microphone: .authorized, accessibility: false, notifications: .denied).microphoneGranted)
        for status in [AVAuthorizationStatus.notDetermined, .denied, .restricted] {
            XCTAssertFalse(PermissionSnapshot(microphone: status, accessibility: false, notifications: .denied).microphoneGranted)
        }
    }
}
