import AVFoundation
import UserNotifications
import XCTest
@testable import LocalRecorder

final class PermissionSnapshotTests: XCTestCase {
    func testNotificationStatusesShareTheSameEnabledPolicy() {
        for status in [UNAuthorizationStatus.authorized, .provisional] {
            XCTAssertTrue(PermissionSnapshot(microphone: .notDetermined, notifications: status).notificationsGranted)
        }
        for status in [UNAuthorizationStatus.notDetermined, .denied] {
            XCTAssertFalse(PermissionSnapshot(microphone: .notDetermined, notifications: status).notificationsGranted)
        }
    }

    func testMicrophoneIsGrantedOnlyWhenAuthorized() {
        XCTAssertTrue(PermissionSnapshot(microphone: .authorized, notifications: .denied).microphoneGranted)
        for status in [AVAuthorizationStatus.notDetermined, .denied, .restricted] {
            XCTAssertFalse(PermissionSnapshot(microphone: status, notifications: .denied).microphoneGranted)
        }
    }
}
