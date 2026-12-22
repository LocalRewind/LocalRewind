import CoreAudio
import Foundation

enum MicrophoneActivity {
    static var supported: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    // Built-in exclusions also cover helpers.
    static let excludedBundleIDs: Set<String> = [
        "com.localrecorder.app", // Local Rewind's own recording.
        "com.apple.CoreSpeech", // Shared speech service observed using input. The requesting feature is unknown.
        "com.apple.Sound-Settings.extension", // Sound → Input meter observed using Core Audio for 65 seconds.
        // Signed app IDs verified locally. Core Audio may attribute input to a shared service instead.
        "com.apple.inputmethod.ironwood", // DictationIM handles Dictation and Voice Control.
        "com.apple.accessibility.LiveTranscriptionAgent", // Live Captions in microphone mode.
    ]

    static func bundleID(for application: URL) -> String? {
        guard let id = Bundle(url: application)?.bundleIdentifier,
              id.wholeMatch(of: /[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*/) != nil else { return nil }
        return id
    }

    static func includes(pid: pid_t, bundleID: String, excluding excluded: Set<String> = excludedBundleIDs) -> Bool {
        pid > 0 && pid != getpid() && !bundleID.isEmpty &&
            !excluded.contains { bundleID == $0 || bundleID.hasPrefix($0 + ".") }
    }

    // A failed read is unknown, not proof that a session ended.
    static func activeBundleID(excluding excluded: Set<String>) throws -> String? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioObjectID>.stride)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
              size.isMultiple(of: stride) else { throw CocoaError(.fileReadUnknown) }
        guard size > 0 else { return nil }
        var processes = [AudioObjectID](repeating: 0, count: Int(size / stride))
        let status = processes.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, $0.baseAddress!)
        }
        guard status == noErr, size.isMultiple(of: stride), Int(size / stride) <= processes.count else { throw CocoaError(.fileReadUnknown) }
        var incomplete = false
        for process in processes.prefix(Int(size / stride)) {
            var running: UInt32 = 0
            address.mSelector = kAudioProcessPropertyIsRunningInput
            size = UInt32(MemoryLayout.size(ofValue: running))
            guard AudioObjectGetPropertyData(process, &address, 0, nil, &size, &running) == noErr else {
                incomplete = true
                continue
            }
            guard running != 0 else { continue }
            var pid: pid_t = 0
            address.mSelector = kAudioProcessPropertyPID
            size = UInt32(MemoryLayout.size(ofValue: pid))
            guard AudioObjectGetPropertyData(process, &address, 0, nil, &size, &pid) == noErr else {
                incomplete = true
                continue
            }
            var identifier: Unmanaged<CFString>?
            address.mSelector = kAudioProcessPropertyBundleID
            size = UInt32(MemoryLayout.size(ofValue: identifier))
            guard AudioObjectGetPropertyData(process, &address, 0, nil, &size, &identifier) == noErr else {
                incomplete = true
                continue
            }
            if let id = identifier?.takeRetainedValue() as String?, includes(pid: pid, bundleID: id, excluding: excluded) { return id }
        }
        if incomplete { throw CocoaError(.fileReadUnknown) }
        return nil
    }
}

struct MicrophoneReminder {
    static let delay: TimeInterval = 60
    private var started: SuspendingClock.Instant?
    private(set) var handled = false

    mutating func update(active: Bool?, suppressed: Bool, now: SuspendingClock.Instant) -> Bool {
        guard active == true else {
            started = nil
            if active == false { handled = false }
            return false
        }
        if suppressed { handled = true }
        guard !handled else { return false }
        guard let started else {
            self.started = now
            return false
        }
        guard started.duration(to: now) >= .seconds(Self.delay) else { return false }
        handled = true
        return true
    }
}
