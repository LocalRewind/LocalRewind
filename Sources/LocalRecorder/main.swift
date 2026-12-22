import SwiftUI
import AppKit
import Combine
import CoreGraphics
import CoreAudio
import UserNotifications
import UniformTypeIdentifiers
import EventKit
import ServiceManagement
import MarkdownUI
#if LOCAL_REWIND_PROFILING
import RecorderProfiling
#endif

@main
enum LocalRecorderApp {
    @MainActor
    static func main() async {
        #if LOCAL_REWIND_PROFILING
        if CommandLine.arguments.dropFirst().first == "--memory-stress" {
            exit(await MeetingMemoryStress.run(Array(CommandLine.arguments.dropFirst(2))))
        }
        #endif
        TemporaryNotesExports.cleanup()
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}

@MainActor
final class RecorderStatusItem: NSObject, NSMenuDelegate {
    private let model: RecorderModel
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var observation: AnyCancellable?

    init(model: RecorderModel) {
        self.model = model
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        observation = model.objectWillChange.sink { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    private func refresh() {
        guard let button = item.button else { return }
        let recording = model.isRecording
        let symbol = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Local Rewind")!
        if recording {
            // A non-template image preserves the red dot in the status bar.
            let image = NSImage(size: NSSize(width: 30, height: 18))
            let whiteSymbol = symbol.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.white])) ?? symbol
            whiteSymbol.isTemplate = false
            button.effectiveAppearance.performAsCurrentDrawingAppearance {
                image.lockFocus()
                whiteSymbol.draw(in: NSRect(x: 0, y: 1, width: 18, height: 16))
                NSColor.systemRed.setFill()
                NSBezierPath(ovalIn: NSRect(x: 22, y: 5, width: 7, height: 7)).fill()
                image.unlockFocus()
            }
            image.isTemplate = false
            button.image = image
        } else {
            symbol.isTemplate = true
            button.image = symbol
        }
        button.imagePosition = .imageLeading
        button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        button.title = recording ? " \(model.formatted(model.elapsed))" : ""
        button.toolTip = recording ? "\(model.isPaused ? "Paused" : "Recording") · \(model.formatted(model.elapsed))" : "Local Rewind"
        button.setAccessibilityLabel(button.toolTip)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let record = menu.addItem(withTitle: model.isRecording ? "Stop recording" : "Start recording", action: #selector(toggleRecording), keyEquivalent: "")
        record.target = self
        menu.addItem(.separator())
        let open = menu.addItem(withTitle: "Open app", action: #selector(openApp), keyEquivalent: "")
        open.image = NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
        open.target = self
        if !model.recordingService.unsavedRecordings.isEmpty || model.recordingService.recoveryError != nil {
            let recovery = menu.addItem(withTitle: "Recording save issue…", action: #selector(openApp), keyEquivalent: "")
            recovery.target = self
            recovery.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
        }
        let settings = menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        settings.target = self
        menu.addItem(withTitle: "Quit Local Rewind", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func toggleRecording() {
        if model.isRecording { model.stopRecording() } else { model.startRecording() }
    }

    @objc private func openApp() {
        NotificationCenter.default.post(name: Notification.Name("LocalRecorder.showMainWindow"), object: nil)
    }

    @objc private func openSettings() {
        NotificationCenter.default.post(name: Notification.Name("LocalRecorder.showSettings"), object: nil)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    private static let libraryDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LocalRecorder")
    let model = RecorderModel(
        database: RecorderDatabase(),
        libraryDirectory: AppDelegate.libraryDirectory,
        outputDirectory: AppDelegate.libraryDirectory.appendingPathComponent("Working"))
    private var mainWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var recorderStatusItem: RecorderStatusItem?
    private var dockIconObservation: AnyCancellable?
    private var terminationPending = false

    private static let showMainWindowNotification = Notification.Name("LocalRecorder.showMainWindow")

    func applicationWillFinishLaunching(_ notification: Notification) {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "Local Rewind")
        let settings = appMenu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(.separator())
        let quit = appMenu.addItem(withTitle: "Quit Local Rewind", action: #selector(quitApplication), keyEquivalent: "q")
        quit.target = self
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)
        let editMenuItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: Selector(("cut:")), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: Selector(("copy:")), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: Selector(("paste:")), keyEquivalent: "v")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)
        let windowMenuItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "Window")
        let close = windowMenu.addItem(withTitle: "Close Window", action: #selector(closeKeyWindow), keyEquivalent: "w")
        close.target = self
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)
        NSApp.windowsMenu = windowMenu
        NSApp.mainMenu = mainMenu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.start()
        #if LOCAL_REWIND_PROFILING
        RecorderProfiler.shared.start()
        #endif
#if !LOCAL_REWIND_APP_STORE
        let launchAtLoginPreference = UserDefaults.standard.object(forKey: "launchAtLoginEnabled") as? Bool ?? true
        if launchAtLoginPreference, SMAppService.mainApp.status == .notRegistered {
            try? SMAppService.mainApp.register()
        }
#endif
        recorderStatusItem = RecorderStatusItem(model: model)
        // Settings is created only when explicitly requested.
        updateDockVisibility()
        dockIconObservation = model.$showDockIcon.dropFirst().sink { [weak self] _ in
            Task { @MainActor in self?.updateDockVisibility() }
        }
        let notificationCenter = UNUserNotificationCenter.current()
        notificationCenter.delegate = self
        let startAction = UNNotificationAction(identifier: "start-recording", title: "Start recording", options: [.foreground])
        let skipAction = UNNotificationAction(identifier: "skip-recording", title: "Not now", options: [])
        let meetingCategory = UNNotificationCategory(identifier: "meeting-reminder", actions: [startAction, skipAction], intentIdentifiers: [], options: [])
        let ignoreAction = UNNotificationAction(identifier: "ignore-microphone-app", title: "Never suggest for this app", options: [])
        let microphoneCategory = UNNotificationCategory(identifier: "microphone-reminder", actions: [startAction, skipAction, ignoreAction], intentIdentifiers: [], options: [])
        let stopAction = UNNotificationAction(identifier: "stop-recording", title: "Stop recording", options: [.foreground])
        let keepAction = UNNotificationAction(identifier: "keep-recording", title: "Keep recording", options: [])
        let endCategory = UNNotificationCategory(identifier: "meeting-end-reminder", actions: [stopAction, keepAction], intentIdentifiers: [], options: [])
        notificationCenter.setNotificationCategories([meetingCategory, microphoneCategory, endCategory])
        notificationCenter.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        model.startMonitoring()
        NotificationCenter.default.addObserver(self, selector: #selector(handleShowMainWindow), name: Self.showMainWindowNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(showSettings), name: Notification.Name("LocalRecorder.showSettings"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(showPermissions), name: Notification.Name("LocalRecorder.showPermissions"), object: nil)
        // Launch in the menu bar; present the main window only when requested.
        if !UserDefaults.standard.bool(forKey: "hasCompletedFirstLaunchOnboarding") {
            DispatchQueue.main.async { [weak self] in self?.showMainWindow() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminationPending else { return .terminateLater }
        terminationPending = true
        Task {
            await model.finishRecordingBeforeTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func windowWillClose(_ notification: Notification) {
        Task { @MainActor [weak self] in
            await Task.yield()
            self?.updateDockVisibility()
        }
    }

    @objc private func handleShowMainWindow() {
        showMainWindow()
    }

    @objc private func closeKeyWindow() {
        NSApp.keyWindow?.performClose(nil)
    }

    @objc private func quitApplication() {
        NSApp.terminate(nil)
    }

    private func updateDockVisibility(opening window: NSWindow? = nil) {
        let shouldShow = model.showDockIcon || window != nil || mainWindow?.isVisible == true || settingsWindow?.isVisible == true
        let frontWindow = NSApp.keyWindow
        NSApp.setActivationPolicy(shouldShow ? .regular : .accessory)
        if let frontWindow, frontWindow.isVisible {
            frontWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @objc private func showSettings() {
        presentSettings(section: .general)
    }

    @objc private func showPermissions() {
        presentSettings(section: .permissions)
    }

    private func presentSettings(section: SettingsSection) {
        if settingsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "Settings"
            window.contentMinSize = NSSize(width: 700, height: 460)
            window.isReleasedWhenClosed = false
            let hostingController = NSHostingController(rootView: SettingsView(model: model, initialSelection: section))
            // Keep SwiftUI's sidebar and forms from expanding the Settings window
            // to their unconstrained ideal height.
            hostingController.sizingOptions = []
            window.contentViewController = hostingController
            window.setContentSize(NSSize(width: 760, height: 560))
            if let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
                var frame = window.frame
                frame.size.height = min(frame.height, visibleFrame.height)
                window.setFrame(frame, display: false)
            }
            window.center()
            window.delegate = self
            settingsWindow = window
        } else {
            NotificationCenter.default.post(name: Notification.Name("LocalRecorder.selectSettingsSection"), object: section)
        }
        updateDockVisibility(opening: settingsWindow)
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func showMainWindow() {
        if let mainWindow {
            updateDockVisibility(opening: mainWindow)
            mainWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 650),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = ""
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        let hostingController = NSHostingController(rootView: MainWindowView(model: model))
        // AppKit owns the window size; SwiftUI's ideal list size must not enlarge it.
        hostingController.sizingOptions = []
        window.contentViewController = hostingController
        window.contentMinSize = NSSize(width: 700, height: 400)
        window.setContentSize(NSSize(width: 900, height: 580))
        if let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
            var frame = window.frame
            frame.size.width = min(frame.width, visibleFrame.width)
            frame.size.height = min(frame.height, visibleFrame.height)
            window.setFrame(frame, display: false)
        }
        window.center()
        window.delegate = self
        mainWindow = window
        updateDockVisibility(opening: window)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.actionIdentifier == "ignore-microphone-app",
           let bundleID = response.notification.request.content.userInfo["bundleID"] as? String {
            Task { @MainActor [weak self] in
                self?.model.meetingDetection.setMicrophoneIgnored(true, bundleID: bundleID)
            }
        }
        if response.actionIdentifier == "start-recording" {
            Task { @MainActor [weak self] in self?.model.startRecording() }
        }
        if response.actionIdentifier == "stop-recording" {
            let sessionID = response.notification.request.content.userInfo["recordingSessionID"] as? String
            Task { @MainActor [weak self] in self?.model.stopRecordingFromReminder(sessionID: sessionID) }
        }
        completionHandler()
    }
}

struct Meeting: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var title: String
    var date: Date
    var duration: TimeInterval
    var appName: String
    var fileURL: URL?
    var systemAudioURL: URL?
    var combinedURL: URL?
    var isTranscribed: Bool = false
    /// Nil means this meeting follows the global sync adjustment.
    var syncOffsetMilliseconds: Double? = nil
    var databaseEntryNumber: Int64? = nil
    var titleState: MeetingTitleState? = nil
    var microphonePlacement: Double? = nil
    var systemPlacement: Double? = nil

    var acceptsGeneratedTitle: Bool {
        guard titleState == .pending, let databaseEntryNumber else { return false }
        return title == "Meeting \(databaseEntryNumber)"
    }
}

struct RecorderProject: Identifiable, Hashable {
    let id: UUID
    var name: String

    init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
    }
}

struct TranscriptSegment: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var speaker: String
    var text: String
    var startTime: TimeInterval
    var endTime: TimeInterval
}



enum MeetingProcessingStep: Int, CaseIterable, Hashable, Sendable {
    case transcript, summary, timeline, title
    var title: String {
        switch self {
        case .transcript: return "Transcription"
        case .summary: return "Summary"
        case .timeline: return "Notes"
        case .title: return "Title"
        }
    }
}

enum MeetingReminderPolicy {
    static let calendarDelay: TimeInterval = 30

    static func calendarHasPriority(start: Date, end: Date, now: Date) -> Bool {
        start <= now && end > now
    }

    static func calendarReminderIsDue(start: Date, end: Date, now: Date) -> Bool {
        calendarHasPriority(start: start, end: end, now: now) && now.timeIntervalSince(start) >= calendarDelay
    }

    static func calendarEndReminderIsDue(end: Date, recordingStart: Date, now: Date) -> Bool {
        // Only recordings that overlapped this event can receive its end reminder.
        recordingStart < end && now.timeIntervalSince(end) >= 10
    }

    static func canStopRecording(reminderSession: String?, currentSession: String?) -> Bool {
        guard let reminderSession, let currentSession else { return false }
        return reminderSession == currentSession
    }

    static func durationDescription(_ delay: TimeInterval) -> String {
        switch delay {
        case 30: "about 30 seconds"
        case 60: "about 1 minute"
        default: "about \(Int(delay)) seconds"
        }
    }
}

@MainActor
final class RecorderModel: NSObject, ObservableObject {
    var meetings: [Meeting] {
        libraryService.meetings
    }
    var projects: [RecorderProject] {
        libraryService.projects
    }
    var meetingIDsByProject: [UUID: Set<UUID>] {
        libraryService.meetingIDsByProject
    }
    var isRecording: Bool { recordingService.isRecording }
    var elapsed: TimeInterval { recordingService.elapsed }
    var isPaused: Bool { recordingService.isPaused }
    @Published var notificationsEnabled: Bool = true {
        didSet {
            guard !suppressSettingsPersistence else { return }
            if !persist({ try database.setDoubleSetting(notificationsEnabled ? 1 : 0, for: "notifications_enabled") }) {
                restoreSetting(\.notificationsEnabled, to: oldValue)
            }
        }
    }
    @Published var showDockIcon = false {
        didSet {
            guard !suppressSettingsPersistence else { return }
            guard persist({ try database.setDoubleSetting(showDockIcon ? 1 : 0, for: "show_dock_icon") }) else { restoreSetting(\.showDockIcon, to: oldValue); return }
        }
    }
    var transcripts: [UUID: [TranscriptSegment]] {
        libraryService.transcripts
    }
    @Published var transcribingMeetingID: UUID?
    var processingStates: [UUID: [MeetingProcessingStep: MeetingProcessingState]] { processingService.processingStates }
    var processingRevision: Int { processingService.processingRevision }
    var summaryEvents: [UUID: [SummaryDebugEvent]] { processingService.summaryEvents }
    var timelineEvents: [UUID: [TimelineDebugEvent]] { processingService.timelineEvents }
    var liveTimelineSections: [UUID: [MeetingTimelineItem]] { processingService.liveTimelineSections }
    @Published var embeddingStatus: String?
    @Published var embeddingProgress: Double?
    @Published private(set) var embeddingModelReady = false

    var embeddingButtonTitle: String {
        if embeddingModelReady { return "MiniLM is ready" }
        if embeddingProgress != nil { return "Downloading…" }
        return "Download MiniLM"
    }
    let retrievalService: MeetingRetrievalService
    private let askQuestionScopes = AskQuestionScopes()

    @Published var transcriptionError: String?
    @Published var globalSyncOffsetMilliseconds: Double = 0 {
        didSet {
            guard !suppressSettingsPersistence else { return }
            guard persist({ try database.setDoubleSetting(globalSyncOffsetMilliseconds, for: "global_sync_offset_ms") }) else { restoreSetting(\.globalSyncOffsetMilliseconds, to: oldValue); return }
        }
    }
    @Published var answeringModel: AnsweringModel = .apple {
        didSet {
            guard !suppressSettingsPersistence else { return }
            guard persist({ try database.setStringSetting(answeringModel.rawValue, for: "answering_model") }) else { restoreSetting(\.answeringModel, to: oldValue); return }
            if hasStarted, injectedAnsweringService == nil, answeringModel == .qwen3_4b { prepareQwenModel() }
            else {
                qwenDownloadTask?.cancel()
                qwenDownloadProgress = nil
                qwenDownloadStatus = nil
            }
        }
    }
    func restoreAdvancedAssistantDefaults() {
        answeringTimelineBatchSize = MeetingModelConfiguration.defaultTimelineBatchSize
        answeringQuestionChunkTokenSize = MeetingModelConfiguration.defaultQuestionChunkTokenSize
        if answeringModel == .qwen3_4b {
            answeringContextWindow = MeetingModelConfiguration.defaultContextWindow
            answeringKVCacheSize = MeetingModelConfiguration.defaultKVCacheSize
            answeringMLXCacheLimitBytes = MeetingModelConfiguration.defaultMLXCacheLimitBytes
        }
    }

    @Published var answeringContextWindow: Int = MeetingModelConfiguration.defaultContextWindow {
        didSet {
            guard !suppressSettingsPersistence else { return }
            guard persist({ try database.setDoubleSetting(Double(answeringContextWindow), for: "answering_context_window") }) else { restoreSetting(\.answeringContextWindow, to: oldValue); return }
        }
    }
    @Published var answeringKVCacheSize: Int = MeetingModelConfiguration.defaultKVCacheSize {
        didSet {
            guard !suppressSettingsPersistence else { return }
            guard persist({ try database.setDoubleSetting(Double(answeringKVCacheSize), for: "answering_kv_cache_size") }) else { restoreSetting(\.answeringKVCacheSize, to: oldValue); return }
        }
    }
    @Published var answeringMLXCacheLimitBytes: Int = MeetingModelConfiguration.defaultMLXCacheLimitBytes {
        didSet {
            guard !suppressSettingsPersistence else { return }
            guard persist({ try database.setDoubleSetting(Double(answeringMLXCacheLimitBytes), for: "answering_mlx_cache_limit_bytes") }) else { restoreSetting(\.answeringMLXCacheLimitBytes, to: oldValue); return }
            if hasStarted, injectedAnsweringService == nil { MeetingAnsweringServiceFactory.configureMLXCacheLimit(bytes: answeringMLXCacheLimitBytes) }
        }
    }
    @Published var answeringTimelineBatchSize: Int = MeetingModelConfiguration.defaultTimelineBatchSize {
        didSet {
            guard !suppressSettingsPersistence else { return }
            guard persist({ try database.setDoubleSetting(Double(answeringTimelineBatchSize), for: "answering_timeline_batch_size") }) else { restoreSetting(\.answeringTimelineBatchSize, to: oldValue); return }
        }
    }
    @Published var answeringQuestionChunkTokenSize: Int = MeetingModelConfiguration.defaultQuestionChunkTokenSize {
        didSet {
            guard !suppressSettingsPersistence else { return }
            guard persist({ try database.setDoubleSetting(Double(answeringQuestionChunkTokenSize), for: "answering_question_chunk_token_size") }) else { restoreSetting(\.answeringQuestionChunkTokenSize, to: oldValue); return }
        }
    }
    @Published var qwenDownloadProgress: Double?
    @Published var qwenDownloadStatus: String?

    lazy var libraryService: MeetingLibraryService = {
        let service = MeetingLibraryService(database: database, libraryDirectory: libraryDirectory, userDefaults: userDefaults)
        service.onError = { [weak self] in self?.transcriptionError = $0 }
        service.onDelete = { [weak self] meeting in
            self?.processingService.remove(meeting)
            self?.askQuestionScopes.invalidate(meetingID: meeting.id)
        }
        service.onProjectMeetingRemoved = { [weak self] projectID in
            self?.askQuestionScopes.invalidate(projectID: projectID)
        }
        service.onTranscriptRestored = { [weak self] in self?.indexTranscript($0) }
        service.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &serviceObservations)
        return service
    }()
    lazy var meetingDetection: MeetingDetectionService = {
        let service = MeetingDetectionService(database: database, userDefaults: userDefaults)
        service.recordingState = { [weak self] in
            (self?.isRecording ?? false, self?.recordingService.recordingStartedAt, self?.recordingService.recordingSessionID)
        }
        service.notificationsAllowed = { [weak self] in self?.notificationsEnabled ?? false }
        service.onPersistenceError = { [weak self] in self?.transcriptionError = $0 }
        service.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &serviceObservations)
        return service
    }()
    var calendarEvents: [EKEvent] { meetingDetection.calendarEvents }
    var calendarAccessGranted: Bool { meetingDetection.calendarAccessGranted }
    var calendarStatusMessage: String? { meetingDetection.calendarStatusMessage }
    func enableCalendar() { meetingDetection.enableCalendar() }
    func refreshCalendarEvents() { meetingDetection.refreshCalendarEvents() }
    func isCalendarMeetingMarked(_ event: EKEvent) -> Bool { meetingDetection.isCalendarMeetingMarked(event) }
    func toggleCalendarMeetingFlag(for event: EKEvent) { meetingDetection.toggleCalendarMeetingFlag(for: event) }
    func startMonitoring() { meetingDetection.startMonitoring() }

    lazy var recordingService: RecordingLifecycleService = {
        let service = RecordingLifecycleService(audioService: audioService, libraryService: libraryService,
                                                recoveryDirectory: libraryDirectory.appendingPathComponent("Unsaved Recordings"))
        service.onSessionChanged = { [weak self] in self?.meetingDetection.clearEndReminders() }
        service.onRecordingFailed = {
            NotificationCenter.default.post(name: Notification.Name("LocalRecorder.showMainWindow"), object: nil)
        }
        service.onRecordingSaved = { [weak self] in self?.transcribe($0) }
        service.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &serviceObservations)
        return service
    }()
    private let database: RecorderDatabase
    private let userDefaults: UserDefaults
    private let libraryDirectory: URL
    private let outputDirectory: URL
    private let audioService: AudioRecordingService
    private let injectedAnsweringService: (any MeetingAnsweringService)?
    private var serviceObservations: Set<AnyCancellable> = []
    private var suppressSettingsPersistence = true
    private(set) var hasStarted = false
    lazy var processingService: MeetingProcessingService = {
        let fallbackProvider = makeAnsweringService()
        let fallbackLabel = answeringModel.rawValue
        let service = MeetingProcessingService(database: database, outputDirectory: outputDirectory,
            makeProvider: { [weak self] in self?.makeAnsweringService() ?? fallbackProvider },
            providerLabel: { [weak self] in self?.answeringModel.rawValue ?? fallbackLabel })
        service.transcribe = { [weak self] meeting in
            guard let self else { throw CancellationError() }
            try await self.performTranscription(meeting)
        }
        service.onMeetingChanged = { [weak self] updated in
            guard let self, let index = self.meetings.firstIndex(where: { $0.id == updated.id }) else { return }
            self.libraryService.publishUpdatedMeeting(updated)
        }
        service.onTranscriptionError = { [weak self] in self?.transcriptionError = $0 }
        service.onIndexingError = { [weak self] in self?.embeddingStatus = "Indexing failed: \($0)" }
        service.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &serviceObservations)
        return service
    }()

    func makeAnsweringService() -> any MeetingAnsweringService {
        injectedAnsweringService ?? MeetingAnsweringServiceFactory.make(
            model: answeringModel, contextWindow: answeringContextWindow, kvCacheSize: answeringKVCacheSize,
            timelineBatchSize: answeringTimelineBatchSize, questionChunkTokenSize: answeringQuestionChunkTokenSize)
    }
    private var qwenDownloadTask: Task<Void, Never>?
    init(database: RecorderDatabase, libraryDirectory: URL, outputDirectory: URL,
         answeringService: (any MeetingAnsweringService)? = nil,
         embedder: any RetrievalEmbeddingProvider = MiniLMEmbedder.shared,
         userDefaults: UserDefaults = .standard) {
        self.database = database
        self.userDefaults = userDefaults
        self.libraryDirectory = libraryDirectory
        self.outputDirectory = outputDirectory
        self.audioService = AudioRecordingService(outputDirectory: outputDirectory)
        self.injectedAnsweringService = answeringService
        self.retrievalService = MeetingRetrievalService(database: database, embedder: embedder)
        super.init()
        globalSyncOffsetMilliseconds = min(max(readDoubleSetting("global_sync_offset_ms", default: 0), -20_000), 20_000)
        notificationsEnabled = readDoubleSetting("notifications_enabled", default: 1) != 0
        showDockIcon = readDoubleSetting("show_dock_icon", default: 0) != 0
        let savedContextWindow = Int(readDoubleSetting("answering_context_window", default: Double(MeetingModelConfiguration.defaultContextWindow)))
        answeringContextWindow = Self.validContextWindow(savedContextWindow)
        let savedKVCacheSize = Int(readDoubleSetting("answering_kv_cache_size", default: Double(MeetingModelConfiguration.defaultKVCacheSize)))
        answeringKVCacheSize = Self.validContextWindow(savedKVCacheSize)
        let savedMLXCacheLimit = Int(readDoubleSetting("answering_mlx_cache_limit_bytes", default: Double(MeetingModelConfiguration.defaultMLXCacheLimitBytes)))
        answeringMLXCacheLimitBytes = Self.validMLXCacheLimit(savedMLXCacheLimit)
        let savedTimelineBatchSize = Int(readDoubleSetting("answering_timeline_batch_size", default: Double(MeetingModelConfiguration.defaultTimelineBatchSize)))
        answeringTimelineBatchSize = Self.validTimelineBatchSize(savedTimelineBatchSize)
        let savedQuestionChunkTokenSize = Int(readDoubleSetting("answering_question_chunk_token_size", default: Double(MeetingModelConfiguration.defaultQuestionChunkTokenSize)))
        answeringQuestionChunkTokenSize = Self.validQuestionChunkTokenSize(savedQuestionChunkTokenSize)
        if let savedModel = readStringSetting("answering_model"), let saved = AnsweringModel(rawValue: savedModel) {
            answeringModel = saved
        }
        suppressSettingsPersistence = false
        libraryService.loadStoredMeetings()
        libraryService.loadProjects()
        if let error = database.initializationError { transcriptionError = error.localizedDescription }
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        if injectedAnsweringService == nil { MeetingAnsweringServiceFactory.configureMLXCacheLimit(bytes: answeringMLXCacheLimitBytes) }
        libraryService.loadStoredMeetings()
        libraryService.loadProjects()
        if injectedAnsweringService == nil, answeringModel == .qwen3_4b { prepareQwenModel() }
        if readDoubleSetting("retrieval_enabled", default: 0) == 1 { prepareEmbeddingModel() }
        indexAllTranscripts()
        // shortcut: Prior failures also retry at launch; persist job state if retry policies need to differ.
        for meeting in meetings {
            if meeting.isTranscribed {
                completeMissingOutputs(meeting)
            } else if meeting.fileURL != nil || meeting.systemAudioURL != nil || meeting.combinedURL != nil {
                transcribe(meeting)
            }
        }
        if let error = database.initializationError { transcriptionError = error.localizedDescription }
    }

    private func readDoubleSetting(_ key: String, default fallback: Double) -> Double {
        do { return try database.doubleSetting(for: key) ?? fallback }
        catch { transcriptionError = error.localizedDescription; return fallback }
    }

    private func readStringSetting(_ key: String) -> String? {
        do { return try database.stringSetting(for: key) }
        catch { transcriptionError = error.localizedDescription; return nil }
    }

    private static func validContextWindow(_ value: Int) -> Int {
        let stepped = (value / 4_096) * 4_096
        return max(4_096, min(65_536, stepped))
    }

    private static func validMLXCacheLimit(_ value: Int) -> Int {
        let megabytes = (value / (1_024 * 1_024)) * 1_024 * 1_024
        return max(64 * 1_024 * 1_024, min(2_048 * 1_024 * 1_024, megabytes))
    }

    private static func validTimelineBatchSize(_ value: Int) -> Int {
        max(1, min(32, value))
    }

    private static func validQuestionChunkTokenSize(_ value: Int) -> Int {
        let stepped = (value / 500) * 500
        return max(1_000, min(8_000, stepped))
    }

    var qwenModelReady: Bool { qwenDownloadStatus == "Qwen3-4B is ready" }

    var qwenButtonTitle: String {
        if qwenModelReady { return "Qwen3 is ready" }
        if qwenDownloadProgress != nil { return "Downloading…" }
        return "Download Qwen3"
    }

    func prepareQwenModel() {
        guard qwenDownloadProgress == nil, !qwenModelReady else { return }
        qwenDownloadTask?.cancel()
        qwenDownloadProgress = 0
        qwenDownloadStatus = "Preparing Qwen3-4B…"
        qwenDownloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await MeetingAnsweringServiceFactory.prepare(model: .qwen3_4b) { progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.qwenDownloadProgress != nil else { return }
                        self.qwenDownloadProgress = progress.fractionCompleted
                        self.qwenDownloadStatus = "Downloading Qwen3-4B…"
                    }
                }
                qwenDownloadProgress = nil
                qwenDownloadStatus = "Qwen3-4B is ready"
            } catch is CancellationError {
                qwenDownloadStatus = nil
                qwenDownloadProgress = nil
            } catch {
                qwenDownloadProgress = nil
                qwenDownloadStatus = "Qwen download failed: \(error.localizedDescription)"
            }
        }
    }

    func prepareEmbeddingModel() {
        guard embeddingProgress == nil, !embeddingModelReady else { return }
        embeddingProgress = 0
        embeddingStatus = "Preparing MiniLM…"
        Task { @MainActor [weak self] in
            do {
                guard let self else { return }
                try await retrievalService.prepare { progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.embeddingProgress != nil else { return }
                        self.embeddingProgress = progress.fractionCompleted
                        self.embeddingStatus = "Downloading MiniLM…"
                    }
                }
                try database.setDoubleSetting(1, for: "retrieval_enabled")
                embeddingModelReady = true
                embeddingProgress = nil
                embeddingStatus = "MiniLM is ready"
                indexAllTranscripts()
            } catch is CancellationError {
                self?.embeddingProgress = nil
                self?.embeddingStatus = nil
            } catch {
                self?.embeddingProgress = nil
                self?.embeddingStatus = "MiniLM download failed: \(error.localizedDescription)"
            }
        }
    }

    func indexAllTranscripts() {
        for meeting in meetings where meeting.isTranscribed { indexTranscript(meeting.id) }
    }

    func indexTranscript(_ meetingID: UUID) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do { try await retrievalService.indexTranscript(meetingID) }
            catch { embeddingStatus = "Indexing failed: \(error.localizedDescription)" }
        }
    }

    func hybridSearch(_ query: String, meetingIDs: [UUID], limit: Int = 20) async throws -> [RetrievalChunk] {
        try await retrievalService.hybridSearch(query, meetingIDs: meetingIDs, limit: limit)
    }

    func askQuestionScope(for scopeKey: String, meetingIDs: [UUID]) -> AskQuestionScope {
        askQuestionScopes.scope(for: scopeKey, meetingIDs: meetingIDs,
                                load: { [weak self] in
                                    guard let self else { throw CancellationError() }
                                    return try database.askHistory(for: scopeKey)
                                },
                                save: { [weak self] payload in
                                    guard let self else { throw CancellationError() }
                                    do { try database.saveAskHistory(payload, for: scopeKey) }
                                    catch { transcriptionError = error.localizedDescription; throw error }
                                },
                                answer: { [weak self] prompt in
                                    guard let self else { throw CancellationError() }
                                    let broad = ["all ", "every ", "list ", "each ", "across", "compare", "summarize the project", "all action items"].contains { prompt.lowercased().contains($0) }
                                    let results = try await hybridSearch(prompt, meetingIDs: meetingIDs, limit: broad ? 20 : 12)
                                    guard !results.isEmpty else {
                                        throw NSError(domain: "LocalRewind.Ask", code: 1, userInfo: [NSLocalizedDescriptionKey: embeddingStatus ?? "No matching transcript passages were found. Try another question or enable semantic search in Settings."])
                                    }
                                    let evidence = results.enumerated().map { index, item in
                                        "[S\(index + 1)] MEETING: \(meetings.first(where: { $0.id == item.meetingID })?.title ?? "Meeting"), TIME: \(formatted(item.startTime))\n\(item.content)"
                                    }.joined(separator: "\n\n")
                                    let transcript = "Answer using only this transcript evidence. Cite source labels such as [S1]. If the evidence is insufficient, say so.\n\n\(evidence)"
                                    let response = try await makeAnsweringService().answer(question: prompt, transcript: transcript)
                                    return (response, results.map { AskCitation(meetingID: $0.meetingID, startTime: $0.startTime) })
                                })
    }

    func stopRecordingFromReminder(sessionID: String?) {
        guard isRecording, MeetingReminderPolicy.canStopRecording(reminderSession: sessionID, currentSession: recordingService.recordingSessionID) else { return }
        stopRecording()
    }

    func startRecording() { recordingService.startRecording() }
    func stopRecording() { recordingService.stopRecording() }
    func pauseRecording() { recordingService.pauseRecording() }
    func resumeRecording() { recordingService.resumeRecording() }
    func finishRecordingBeforeTermination() async { await recordingService.finishRecordingBeforeTermination() }

    func exportAdjustedRecording(for meeting: Meeting, microphoneOffsetMilliseconds: Double) async -> String? {
        let outputURL: URL
        do {
            outputURL = try await audioService.exportAdjustedRecording(meeting: meeting, microphoneOffsetMilliseconds: microphoneOffsetMilliseconds, folder: libraryService.audioFolder(for: meeting))
        } catch {
            return error.localizedDescription
        }
        var saved = false
        defer { if !saved { try? FileManager.default.removeItem(at: outputURL) } }
        guard var updated = meetings.first(where: { $0.id == meeting.id }) else {
            return "The meeting was removed before the corrected audio could be saved."
        }
        let previousCombinedURL = updated.combinedURL
        updated.combinedURL = outputURL
        updated.microphonePlacement = microphoneOffsetMilliseconds / 1_000
        updated.systemPlacement = 0
        guard persist({ guard database.upsert(updated) else { throw database.databaseError() } }) else { return transcriptionError }
        saved = true
        libraryService.publishUpdatedMeeting(updated)
        transcribe(updated)
        if let previousCombinedURL, previousCombinedURL != outputURL { try? FileManager.default.removeItem(at: previousCombinedURL) }
        return nil
    }

    func setIndividualSyncOffset(for meetingID: UUID, offsetMilliseconds: Double?) { libraryService.setIndividualSyncOffset(for: meetingID, offsetMilliseconds: offsetMilliseconds) }

    func exportGlobalSyncAdjustments() async -> String? {
        let meetingsUsingGlobalOffset = meetings.filter {
            $0.fileURL != nil && $0.systemAudioURL != nil && $0.syncOffsetMilliseconds == nil
        }
        let offset = globalSyncOffsetMilliseconds
        for (completed, meeting) in meetingsUsingGlobalOffset.enumerated() {
            if let error = await exportAdjustedRecording(for: meeting, microphoneOffsetMilliseconds: offset) {
                return "Saved corrected audio and queued regeneration for \(completed) of \(meetingsUsingGlobalOffset.count) meetings. Stopped at \(meeting.title). \(error)"
            }
        }
        return nil
    }

    func openSystemAudioSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(url) }
    }
    func renameMeeting(_ id: UUID, title: String) { libraryService.renameMeeting(id, title: title) }
    func exportArchive(meetings selected: [Meeting], to destination: URL, includeSourceTracks: Bool,
                       progress: @escaping @MainActor @Sendable (Double?, String) -> Void) async throws {
        try await libraryService.exportArchive(meetings: selected, to: destination, includeSourceTracks: includeSourceTracks, progress: progress)
    }
    func importArchive(from url: URL, skipDuplicates: Bool = true,
                       progress: @escaping @MainActor @Sendable (Double?, String) -> Void) async throws {
        try await libraryService.importArchive(from: url, skipDuplicates: skipDuplicates, progress: progress)
    }

    func delete(_ meeting: Meeting) {
        libraryService.delete(meeting)
    }
    func timeline(for meeting: Meeting) -> [MeetingTimelineItem] { processingService.timeline(for: meeting) }
    func summary(for meeting: Meeting) -> MeetingSummary? { processingService.summary(for: meeting) }
    func transcript(for meeting: Meeting) -> [TranscriptSegment] {
        do { return try libraryService.transcript(for: meeting) }
        catch { transcriptionError = error.localizedDescription; return libraryService.transcripts[meeting.id] ?? [] }
    }

    func processingIsActive(_ id: UUID) -> Bool { processingService.processingIsActive(id) }
    func completeMissingOutputs(_ meeting: Meeting) {
        processingService.completeMissingOutputs(meeting)
    }
    func enqueueProcessing(_ meeting: Meeting, from step: MeetingProcessingStep) {
        _ = transcript(for: meeting)
        processingService.enqueueProcessing(meeting, from: step)
    }
    func transcribe(_ meeting: Meeting) {
        enqueueProcessing(meeting, from: .transcript)
    }

    private func performTranscription(_ meeting: Meeting) async throws {
        transcribingMeetingID = meeting.id
        transcriptionError = nil
        defer { transcribingMeetingID = nil }
        let segments = try await SpeechTranscriptionService.transcribe(meeting, globalSyncOffsetMilliseconds: globalSyncOffsetMilliseconds)
        let indexing = try processingService.completeTranscription(segments, for: meeting, library: libraryService, retrieval: retrievalService)
        #if LOCAL_REWIND_PROFILING
        if CommandLine.arguments.dropFirst().first == "--memory-stress" { await indexing?.value }
        #else
        _ = indexing
        #endif
    }
    func formatted(_ time: TimeInterval) -> String {
        guard time >= 0, let seconds = Int(exactly: time.rounded(.towardZero)) else { return "--:--" }
        return String(format: "%02ld:%02ld", seconds / 60, seconds % 60)
    }

    private func restoreSetting<Value>(_ setting: ReferenceWritableKeyPath<RecorderModel, Value>, to value: Value) {
        suppressSettingsPersistence = true
        defer { suppressSettingsPersistence = false }
        self[keyPath: setting] = value
    }

    @discardableResult
    private func persist(_ write: () throws -> Void) -> Bool {
        do { try write(); return true }
        catch { transcriptionError = error.localizedDescription; return false }
    }

    func addProject(named name: String) { libraryService.addProject(named: name) }
    func renameProject(_ id: UUID, to name: String) { libraryService.renameProject(id, to: name) }
    func deleteProject(_ id: UUID) {
        libraryService.deleteProject(id)
        if !libraryService.projects.contains(where: { $0.id == id }) { askQuestionScopes.invalidate(projectID: id) }
    }
    func addMeeting(_ meetingID: UUID, to projectID: UUID) { libraryService.addMeeting(meetingID, to: projectID) }
    func removeMeetingFromProjects(_ id: UUID) { libraryService.removeMeetingFromProjects(id) }

}
