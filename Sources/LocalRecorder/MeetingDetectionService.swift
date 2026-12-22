import AppKit
import Foundation
import Combine
import EventKit
import os
import UserNotifications

@MainActor
final class MeetingDetectionService: NSObject, ObservableObject {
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
    @Published private(set) var ignoredMicrophoneApps: Set<String> = []
    private let ignoredAppsKey = "ignored_microphone_apps"
    private var remindedBundleID: String?

    func setMicrophoneIgnored(_ ignored: Bool, bundleID: String) {
        guard !bundleID.isEmpty else { return }
        var ids = ignoredMicrophoneApps
        if ignored { ids.insert(bundleID) } else { ids.remove(bundleID) }
        guard persist({
            let data = try JSONEncoder().encode(ids.sorted())
            try database.setStringSetting(String(decoding: data, as: UTF8.self), for: ignoredAppsKey)
        }) else { return }
        ignoredMicrophoneApps = ids
        if ignored && remindedBundleID == bundleID {
            microphoneReminder = MicrophoneReminder()
            remindedBundleID = nil
        }
    }

    private var microphoneReminder = MicrophoneReminder()
    @Published private(set) var microphoneActive = false
    private var microphonePollInProgress = false
    private var lastCalendarReminderCheck: Date?
    private let calendarReminderHistoryKey = "calendar_reminder_history"

    func loadIgnoredMicrophoneApps() {
        do {
            let json = try database.stringSetting(for: ignoredAppsKey) ?? "[]"
            ignoredMicrophoneApps = try JSONDecoder().decode(Set<String>.self, from: Data(json.utf8))
        } catch { onPersistenceError?(error.localizedDescription) }
    }

    func startMonitoring() {
        loadIgnoredMicrophoneApps()
        calendarAccessGranted = EKEventStore.authorizationStatus(for: .event) == .fullAccess
        if calendarAccessGranted { refreshCalendarEvents() }
        NotificationCenter.default.addObserver(self, selector: #selector(calendarStoreDidChange), name: .EKEventStoreChanged, object: eventStore)
        monitorTimer?.invalidate()
        monitorTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkCalendarReminders()
                await self?.pollMicrophone()
            }
        }
        Task { await pollMicrophone() }
        checkCalendarReminders()
    }

    @objc private func calendarStoreDidChange() {
        lastCalendarReminderCheck = nil
        refreshCalendarEvents()
        checkCalendarReminders()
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

    private func pollMicrophone() async {
        guard MicrophoneActivity.supported, !microphonePollInProgress else { return }
        microphonePollInProgress = true
        defer { microphonePollInProgress = false }
        let excluded = MicrophoneActivity.excludedBundleIDs.union(ignoredMicrophoneApps)
        let bundleID: String?
        do {
            bundleID = notificationsEnabled ? try await Task.detached(priority: .utility) {
                try MicrophoneActivity.activeBundleID(excluding: excluded)
            }.value : nil
        } catch {
            _ = microphoneReminder.update(active: nil, suppressed: false, now: .now)
            return
        }
        guard excluded == MicrophoneActivity.excludedBundleIDs.union(ignoredMicrophoneApps) else { return }
        let active = bundleID != nil
        let id = "microphone-reminder"
        if active != microphoneActive {
            microphoneActive = active
            if !active {
                remindedBundleID = nil
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
            }
        }
        let suppressed = isRecording || !notificationsEnabled ||
            (active && !microphoneReminder.handled && !activeCalendarMeetings(at: Date()).isEmpty)
        guard microphoneReminder.update(active: active, suppressed: suppressed, now: .now), let bundleID else { return }
        remindedBundleID = bundleID
        let name = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName ?? bundleID
        let content = UNMutableNotificationContent()
        content.title = "\(name) is using your microphone"
        content.body = "Would you like to record this conversation?"
        content.sound = .default
        content.categoryIdentifier = "microphone-reminder"
        content.userInfo = ["bundleID": bundleID]
        do {
            try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        } catch {
            logger.error("Could not deliver microphone reminder: \(error.localizedDescription)")
        }
    }
}
