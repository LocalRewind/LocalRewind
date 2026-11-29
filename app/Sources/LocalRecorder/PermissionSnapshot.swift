import AVFoundation
import ApplicationServices
import UserNotifications

struct PermissionSnapshot {
    let microphone: AVAuthorizationStatus
    let accessibility: Bool
    let notifications: UNAuthorizationStatus

    var microphoneGranted: Bool { microphone == .authorized }
    var notificationsGranted: Bool {
        notifications == .authorized || notifications == .provisional
    }

    static func current(notifications: UNAuthorizationStatus) -> Self {
        Self(microphone: AVCaptureDevice.authorizationStatus(for: .audio),
             accessibility: AXIsProcessTrusted(), notifications: notifications)
    }
}
