import AppKit
import Combine
import CryptoKit
import EventKit
import os
import UserNotifications

@MainActor
final class MeetingDetectionService: NSObject, ObservableObject {
    @Published var activeAppName = "No meeting detected"
    private let database: RecorderDatabase
    private let userDefaults: UserDefaults
    var recordingState: () -> (Bool, Date?, String?) = { (false, nil, nil) }
    var notificationsAllowed: () -> Bool = { false }
    private let logger = Logger(subsystem: "LocalRecorder", category: "MeetingDetection")
    var onPersistenceError: ((String) -> Void)?
    private var isRecording: Bool { recordingState().0 }
    private var recordingStartedAt: Date? { recordingState().1 }
    private var recordingSessionID: String? { recordingState().2 }
    private var notificationsEnabled: Bool { notificationsAllowed() }

    init(database: RecorderDatabase, userDefaults: UserDefaults) {
        self.database = database
        self.userDefaults = userDefaults
        super.init()
        handledCandidateKeys = userDefaults.dictionary(forKey: handledCandidatesSetting) as? [String: TimeInterval] ?? [:]
        pruneHandledMeetingCandidates()
        do { calendarMeetingFlags = try database.calendarMeetingFlags() }
        catch { onPersistenceError?(error.localizedDescription) }
    }
    func clearEndReminders() {
        let identifiers = Array(calendarEndReminderIDs)
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        calendarEndReminderIDs.removeAll()
    }

    private func persist(_ write: () throws -> Void) -> Bool {
        do { try write(); return true }
        catch { onPersistenceError?(error.localizedDescription); return false }
    }
    @Published var calendarEvents: [EKEvent] = []
    @Published var calendarAccessGranted = false
    @Published var calendarStatusMessage: String?
    @Published var calendarMeetingFlags: Set<String> = []
    private let eventStore = EKEventStore()
    func enableCalendar() {
        eventStore.requestFullAccessToEvents { [weak self] granted, error in
            Task { @MainActor in
                guard let self else { return }
                self.calendarAccessGranted = granted
                self.calendarStatusMessage = error?.localizedDescription
                if granted { self.refreshCalendarEvents() }
            }
        }
    }

    func refreshCalendarEvents() {
        guard calendarAccessGranted else { return }
        refreshExpiredCalendarMeetingFlags()
        do { calendarMeetingFlags = try database.calendarMeetingFlags() }
        catch { onPersistenceError?(error.localizedDescription); return }
        let now = Date()
        guard let end = Calendar.current.date(byAdding: .day, value: 14, to: now) else { return }
        let predicate = eventStore.predicateForEvents(withStart: now, end: end, calendars: nil)
        calendarEvents = eventStore.events(matching: predicate)
            .filter { !$0.isAllDay }
            .sorted { $0.startDate < $1.startDate }
            .prefix(12).map { $0 }
    }

    func isCalendarMeetingMarked(_ event: EKEvent) -> Bool {
        guard let eventID = event.eventIdentifier else { return false }
        return calendarMeetingFlags.contains(eventID)
    }

    func toggleCalendarMeetingFlag(for event: EKEvent) {
        guard let eventID = event.eventIdentifier else { return }
        refreshExpiredCalendarMeetingFlags()
        do { calendarMeetingFlags = try database.calendarMeetingFlags() }
        catch { onPersistenceError?(error.localizedDescription); return }
        if calendarMeetingFlags.contains(eventID) {
            guard persist({ try database.deleteCalendarMeetingFlag(eventID: eventID) }) else { return }
            calendarMeetingFlags.remove(eventID)
        } else {
            let expiration = event.endDate.addingTimeInterval(24 * 60 * 60)
            guard persist({ try database.setCalendarMeetingFlag(eventID: eventID, expiresAt: expiration) }) else { return }
            calendarMeetingFlags.insert(eventID)
        }
    }

    private func refreshExpiredCalendarMeetingFlags() {
        let now = Date()
        let expiredFlags: [(eventID: String, expiresAt: Date)]
        do { expiredFlags = try database.expiredCalendarMeetingFlags(now: now) }
        catch { onPersistenceError?(error.localizedDescription); return }
        guard !expiredFlags.isEmpty else { return }

        let pendingIDs = Set(expiredFlags.map(\.eventID))
        var nextOccurrenceByID: [String: EKEvent] = [:]
        var unresolvedIDs = pendingIDs
        guard let horizon = Calendar.current.date(byAdding: .year, value: 10, to: now) else { return }
        var intervalStart = now
        while !unresolvedIDs.isEmpty, intervalStart < horizon {
            let intervalEnd = min(Calendar.current.date(byAdding: .day, value: 90, to: intervalStart) ?? horizon, horizon)
            let predicate = eventStore.predicateForEvents(withStart: intervalStart, end: intervalEnd, calendars: nil)
            for event in eventStore.events(matching: predicate) {
                guard let eventID = event.eventIdentifier,
                      unresolvedIDs.contains(eventID), event.startDate > now else { continue }
                nextOccurrenceByID[eventID] = event
                unresolvedIDs.remove(eventID)
            }
            intervalStart = intervalEnd.addingTimeInterval(1)
        }

        for flag in expiredFlags {
            if let nextOccurrence = nextOccurrenceByID[flag.eventID] {
                let newExpiration = nextOccurrence.endDate.addingTimeInterval(24 * 60 * 60)
                guard persist({ try database.updateCalendarMeetingFlagExpiry(eventID: flag.eventID, expiresAt: newExpiration) }) else { return }
            } else {
                guard persist({ try database.deleteCalendarMeetingFlag(eventID: flag.eventID) }) else { return }
            }
        }
    }

    private var calendarEndReminderIDs: Set<String> = []
    private var monitorTimer: Timer?
    private var candidateSince: Date?
    private var candidateKey: String?
    private var reminderDeliveredForCurrentCandidate = false
    private var handledCandidateKeys: [String: TimeInterval] = [:]
    private let handledCandidatesSetting = "handled_meeting_candidate_hashes"
    private var meetingLookupInProgress = false
    private var appActivationGeneration = 0
    private var lastCalendarReminderCheck: Date?
    private let calendarReminderHistoryKey = "calendar_reminder_history"
    private let meetingApps: Set<String> = [
        "us.zoom.xos", "com.microsoft.teams2", "com.microsoft.teams",
        "com.apple.FaceTime", "com.cisco.webexmeetingsapp", "Cisco-Systems.Spark", "com.skype.skype",
        "com.logmein.GoToMeeting"
    ]

    func startMonitoring() {
        calendarAccessGranted = EKEventStore.authorizationStatus(for: .event) == .fullAccess
        if calendarAccessGranted { refreshCalendarEvents() }
        NotificationCenter.default.addObserver(self, selector: #selector(calendarStoreDidChange), name: .EKEventStoreChanged, object: eventStore)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(frontmostAppDidChange), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        monitorTimer?.invalidate()
        monitorTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pruneHandledMeetingCandidates()
                self?.checkCalendarReminders()
                await self?.pollFrontmostApp()
            }
        }
        Task { await pollFrontmostApp() }
        checkCalendarReminders()
    }

    @objc private func calendarStoreDidChange() {
        lastCalendarReminderCheck = nil
        refreshCalendarEvents()
        checkCalendarReminders()
    }

    @objc private func frontmostAppDidChange() {
        appActivationGeneration += 1
        // Opening Local Rewind to check detection must not restart the reminder delay.
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier != Bundle.main.bundleIdentifier {
            resetMeetingCandidate()
        }
    }

    private func checkCalendarReminders() {
        guard notificationsEnabled, calendarAccessGranted else { return }
        let now = Date()
        if let lastCalendarReminderCheck, now.timeIntervalSince(lastCalendarReminderCheck) < 1 { return }
        lastCalendarReminderCheck = now
        checkCalendarEndReminders(at: now)

        let history = userDefaults.dictionary(forKey: calendarReminderHistoryKey) as? [String: TimeInterval] ?? [:]
        var updatedHistory = history.filter { now.timeIntervalSince1970 - $0.value < 2 * 24 * 60 * 60 }
        for event in activeCalendarMeetings(at: now) {
            guard MeetingReminderPolicy.calendarReminderIsDue(start: event.startDate, end: event.endDate, now: now),
                  let eventID = event.eventIdentifier else { continue }
            let key = "\(eventID):\(event.startDate.timeIntervalSince1970)"
            guard updatedHistory[key] == nil else { continue }
            updatedHistory[key] = now.timeIntervalSince1970
            if !isRecording {
                let content = UNMutableNotificationContent()
                content.title = "You're in a meeting"
                content.body = "\(event.title ?? "Your calendar meeting") started at \(event.startDate.formatted(date: .omitted, time: .shortened)). Would you like to record it locally?"
                content.sound = .default
                content.categoryIdentifier = "meeting-reminder"
                let request = UNNotificationRequest(identifier: "calendar-meeting-\(key)", content: content, trigger: nil)
                Task {
                    do {
                        try await UNUserNotificationCenter.current().add(request)
                    } catch {
                        logger.error("Could not deliver calendar reminder: \(error.localizedDescription)")
                    }
                }
            }
        }
        userDefaults.set(updatedHistory, forKey: calendarReminderHistoryKey)
    }

    private func checkCalendarEndReminders(at now: Date) {
        guard isRecording, let started = recordingStartedAt, let sessionID = recordingSessionID else { return }
        let predicate = eventStore.predicateForEvents(withStart: started, end: now, calendars: nil)
        for event in eventStore.events(matching: predicate) {
            guard !event.isAllDay, let eventID = event.eventIdentifier,
                  event.hasAttendees || isCalendarMeetingMarked(event) || (CalendarMeetingLink.extract(for: event) != nil),
                  MeetingReminderPolicy.calendarEndReminderIsDue(end: event.endDate, recordingStart: started, now: now) else { continue }
            let identifier = "calendar-meeting-end-\(sessionID)-\(eventID)-\(event.startDate.timeIntervalSince1970)"
            guard calendarEndReminderIDs.insert(identifier).inserted else { continue }
            let content = UNMutableNotificationContent()
            content.title = "Your scheduled meeting has ended"
            content.body = "\(event.title ?? "Your calendar meeting") was scheduled to end at \(event.endDate.formatted(date: .omitted, time: .shortened)). You're still recording. Stop recording?"
            content.sound = .default
            content.categoryIdentifier = "meeting-end-reminder"
            content.userInfo = ["recordingSessionID": sessionID]
            let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
            Task {
                guard notificationsEnabled, isRecording, recordingSessionID == sessionID else { return }
                let center = UNUserNotificationCenter.current()
                do {
                    try await center.add(request)
                    if recordingSessionID != sessionID || !isRecording {
                        center.removeDeliveredNotifications(withIdentifiers: [identifier])
                        center.removePendingNotificationRequests(withIdentifiers: [identifier])
                    }
                } catch {
                    calendarEndReminderIDs.remove(identifier)
                    logger.error("Could not deliver meeting end reminder: \(error.localizedDescription)")
                }
            }
        }
    }

    private func activeCalendarMeetings(at now: Date) -> [EKEvent] {
        guard calendarAccessGranted else { return [] }
        let predicate = eventStore.predicateForEvents(withStart: now.addingTimeInterval(-24 * 60 * 60), end: now, calendars: nil)
        return eventStore.events(matching: predicate).filter { event in
            !event.isAllDay && event.eventIdentifier != nil &&
            MeetingReminderPolicy.calendarHasPriority(start: event.startDate, end: event.endDate, now: now) &&
            (event.hasAttendees || isCalendarMeetingMarked(event) || (CalendarMeetingLink.extract(for: event) != nil))
        }
    }

    private func pruneHandledMeetingCandidates() {
        let cutoff = Date().timeIntervalSince1970 - 24 * 60 * 60
        let recent = handledCandidateKeys.filter { $0.value > cutoff }
        guard recent.count != handledCandidateKeys.count else { return }
        handledCandidateKeys = recent
        userDefaults.set(recent, forKey: handledCandidatesSetting)
    }

    private func markMeetingCandidateHandled(_ key: String) {
        if candidateKey == key { reminderDeliveredForCurrentCandidate = true }
        handledCandidateKeys[key] = Date().timeIntervalSince1970
        userDefaults.set(handledCandidateKeys, forKey: handledCandidatesSetting)
    }

    private var lastMeetingBrowser: NSRunningApplication?

    private func pollFrontmostApp() async {
        let frontmost = NSWorkspace.shared.frontmostApplication
        if let frontmost, let id = frontmost.bundleIdentifier, BrowserMeetingDetectionService.browserApps.contains(id) {
            lastMeetingBrowser = frontmost
        }
        let inspectingOwnApp = frontmost?.bundleIdentifier == Bundle.main.bundleIdentifier
        guard let app = inspectingOwnApp ? lastMeetingBrowser : frontmost,
              let bundleID = app.bundleIdentifier else { resetMeetingCandidate(); return }
        let appKey = "\(bundleID)-\(app.processIdentifier)"
        if meetingApps.contains(bundleID) {
            considerMeetingCandidate(key: appKey, name: app.localizedName ?? "Meeting app", pageTitle: nil, delay: MeetingReminderPolicy.detectionDelay(isBrowser: false, isHuddle: false))
            return
        }
        let isSlack = bundleID == "com.tinyspeck.slackmacgap"
        guard isSlack || BrowserMeetingDetectionService.browserApps.contains(bundleID) else { resetMeetingCandidate(); return }
        guard !meetingLookupInProgress else { return }
        meetingLookupInProgress = true
        defer { meetingLookupInProgress = false }
        let lookupGeneration = appActivationGeneration
        if isSlack {
            let pid = app.processIdentifier
            let title = await Task.detached { Self.slackHuddleTitle(processID: pid) }.value
            guard lookupGeneration == appActivationGeneration else { return }
            guard let current = NSWorkspace.shared.frontmostApplication,
                  current.bundleIdentifier == bundleID, current.processIdentifier == pid else { return }
            guard let title else { resetMeetingCandidate(); return }
            considerMeetingCandidate(key: "\(appKey)-\(title)", name: "Slack Huddle", pageTitle: title, delay: MeetingReminderPolicy.detectionDelay(isBrowser: false, isHuddle: true))
            return
        }
        // NSAppleScript must execute on the main thread.
        let lookup = BrowserMeetingDetectionService.browserPage(bundleID: bundleID)
        let page = lookup.page
        guard lookupGeneration == appActivationGeneration else { return }
        guard let current = NSWorkspace.shared.frontmostApplication,
              (current.bundleIdentifier == bundleID && current.processIdentifier == app.processIdentifier) || current.bundleIdentifier == Bundle.main.bundleIdentifier else { return }
        if let failure = lookup.failure {
            resetMeetingCandidate()
            activeAppName = failure
            return
        }
        guard let page, let platform = BrowserMeetingDetectionService.platform(for: page) else {
            resetMeetingCandidate()
            return
        }
        considerMeetingCandidate(key: "\(appKey)-\(page.url)", name: platform, pageTitle: page.title, delay: MeetingReminderPolicy.detectionDelay(isBrowser: true, isHuddle: platform == "Slack Huddle"))
    }

    private func considerMeetingCandidate(key rawKey: String, name: String, pageTitle: String?, delay: TimeInterval) {
        let key = SHA256.hash(data: Data(rawKey.utf8)).map { String(format: "%02x", $0) }.joined()
        activeAppName = name
        if candidateKey != key {
            candidateKey = key
            candidateSince = Date()
            reminderDeliveredForCurrentCandidate = handledCandidateKeys[key] != nil
        }
        guard notificationsEnabled, !reminderDeliveredForCurrentCandidate else { return }
        // Reserve the reminder for an active calendar meeting even before its reminder delay.
        // Persist suppression so this candidate cannot notify again when the event ends.
        if !activeCalendarMeetings(at: Date()).isEmpty {
            markMeetingCandidateHandled(key)
            checkCalendarReminders()
            return
        }
        guard let candidateSince, Date().timeIntervalSince(candidateSince) >= delay else { return }
        markMeetingCandidateHandled(key)
        guard !isRecording else { return }
        deliverMeetingReminder(for: name, pageTitle: pageTitle, delay: delay, candidateKey: key)
    }

    private func resetMeetingCandidate() {
        candidateSince = nil
        candidateKey = nil
        reminderDeliveredForCurrentCandidate = false
        if !isRecording { activeAppName = "No meeting detected" }
    }

    private nonisolated static func slackHuddleTitle(processID: pid_t) -> String? {
        guard let window = accessibilityFocusedWindow(processID: processID),
              let title = accessibilityValue(window, kAXTitleAttribute) as? String,
              title.lowercased().hasPrefix("huddle") else { return nil }
        return title
    }

    private nonisolated static func accessibilityValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, 0.2)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    private nonisolated static func accessibilityFocusedWindow(processID: pid_t) -> AXUIElement? {
        // Read only the target app's focused window; never enumerate screen windows.
        // Permission is requested explicitly from Settings, not during polling.
        guard AXIsProcessTrusted() else { return nil }
        let application = AXUIElementCreateApplication(processID)
        guard let window = accessibilityValue(application, kAXFocusedWindowAttribute),
              CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        return (window as! AXUIElement)
    }

    private func deliverMeetingReminder(for meetingName: String, pageTitle: String?, delay: TimeInterval, candidateKey: String) {
        Task {
            guard notificationsEnabled, !isRecording, self.candidateKey == candidateKey else { return }
            // Recheck after the task hop in case the calendar meeting has just started.
            if !activeCalendarMeetings(at: Date()).isEmpty {
                checkCalendarReminders()
                return
            }
            let content = UNMutableNotificationContent()
            content.title = "Meeting detected"
            content.body = "You’ve been in \(meetingName) for \(MeetingReminderPolicy.durationDescription(delay)). Record this conversation locally?"
            if let pageTitle { content.subtitle = pageTitle }
            content.sound = .default
            content.categoryIdentifier = "meeting-reminder"
            let request = UNNotificationRequest(identifier: "meeting-reminder-\(UUID().uuidString)", content: content, trigger: nil)
            do {
                try await UNUserNotificationCenter.current().add(request)
            } catch {
                logger.error("Could not deliver meeting reminder: \(error.localizedDescription)")
            }
        }
    }
}
