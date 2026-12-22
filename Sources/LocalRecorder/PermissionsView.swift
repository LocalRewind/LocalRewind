import SwiftUI
import AVFoundation
import Speech
import CoreGraphics
import UserNotifications
import AppKit
import UniformTypeIdentifiers
import ServiceManagement

enum SettingsSection: Hashable, CaseIterable {
    case general
    case assistant
    case adjustSync
    case notifications
    case permissions
    case archive

    var title: String {
        switch self {
        case .general: "General"
        case .assistant: "Assistant"
        case .adjustSync: "Audio Sync"
        case .notifications: "Notifications"
        case .permissions: "Permissions"
        case .archive: "Export & Import"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .assistant: "sparkles"
        case .adjustSync: "waveform"
        case .notifications: "bell.badge.fill"
        case .permissions: "hand.raised.fill"
        case .archive: "externaldrive.fill"
        }
    }

    var color: Color {
        switch self {
        case .general: .gray
        case .assistant: .purple
        case .adjustSync: .blue
        case .notifications: .red
        case .permissions: .blue
        case .archive: .green
        }
    }

    var subtitle: String {
        switch self {
        case .general: "Make Local Rewind feel at home on your Mac."
        case .assistant: "Choose how your meetings become answers and summaries."
        case .adjustSync: "Fine-tune the timing of microphone and system audio."
        case .notifications: "Choose when to be reminded to record."
        case .permissions: "Manage the features that can access your Mac."
        case .archive: "Export or import meeting audio and transcripts."
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: RecorderModel
    @State private var selection: SettingsSection

    init(model: RecorderModel, initialSelection: SettingsSection = .general) {
        self.model = model
        _selection = State(initialValue: initialSelection)
    }

    var body: some View {
        HStack(spacing: 0) {
            List(selection: $selection) {
                ForEach(SettingsSection.allCases, id: \.self) { section in
                    HStack(spacing: 9) {
                        Image(systemName: section.symbol)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(section.color.gradient, in: RoundedRectangle(cornerRadius: 6))
                            .accessibilityHidden(true)
                        Text(section.title)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 3)
                    .tag(section)
                }
            }
            .navigationTitle("Settings")
            .listStyle(.sidebar)
            .frame(width: 190)
            .frame(maxHeight: .infinity)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(selection.title).font(.title2.weight(.semibold))
                    Text(selection.subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 20)
                .padding(.top, 22)
                .padding(.bottom, 8)
                Group {
                    switch selection {
                    case .general:
                        GeneralSettingsView(model: model)
                    case .assistant:
                        AssistantSettingsView(model: model)
                    case .adjustSync:
                        AdjustSyncView(model: model)
                    case .notifications:
                        NotificationsSettingsView(model: model)
                    case .permissions:
                        PermissionsView()
                    case .archive:
                        RewindArchiveSettingsView(model: model)
                    }
                }
                .id(selection)
                .multilineTextAlignment(.leading)
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .multilineTextAlignment(.leading)
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LocalRecorder.selectSettingsSection"))) { notification in
            if let section = notification.object as? SettingsSection {
                selection = section
            }
        }
    }
}

private struct RewindArchiveSettingsView: View {
    @ObservedObject var model: RecorderModel
    @State private var showingExport = false
    @State private var skipDuplicates = true
    @State private var message: String?
    @State private var isTransferring = false
    @State private var transferProgress: Double?
    @State private var transferStatus = ""
    var body: some View {
        Form {
            Section {
                HStack {
                    SettingsRowLabel("Export audio & transcripts", detail: "Save recordings, transcripts, and basic meeting details in a .lrew file.")
                    Spacer(minLength: 16)
                    Button("Export…") { showingExport = true }
                        .disabled(model.meetings.isEmpty || isTransferring)
                }
                HStack {
                    SettingsRowLabel("Import audio & transcripts", detail: "Import recordings, transcripts, and basic meeting details from a .lrew file.")
                    Spacer(minLength: 16)
                    Button("Import…", action: importArchive)
                        .disabled(isTransferring)
                }
                Toggle("Skip duplicate recordings when importing", isOn: $skipDuplicates)
                    .disabled(isTransferring)
                if isTransferring {
                    VStack(alignment: .leading, spacing: 6) {
                        if let transferProgress { ProgressView(value: transferProgress) }
                        else { ProgressView() }
                        Text(transferStatus).font(.caption).foregroundStyle(.secondary)
                    }
                }
            SettingsDescription("This is not a full library backup. Summaries, notes, project organization, and question history are not included. Keep your original library to preserve that work.")
            SettingsDescription("Choose all meetings, a date range, or selected meetings. Duplicates are matched by recording ID. Turn off “Skip duplicate recordings” to import separate copies.")
            } header: {
                Text("Audio & transcripts")
            }
        }
        .sheet(isPresented: $showingExport) {
            RewindExportSheet(meetings: model.meetings) { export($0, includeSourceTracks: $1) }
        }
        .alert("Local Rewind", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) { message = nil }
        } message: { Text(message ?? "") }
    }
    private func export(_ meetings: [Meeting], includeSourceTracks: Bool) {
        guard !meetings.isEmpty else { message = "No meetings match this export selection."; return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Local Rewind Audio and Transcripts.lrew"
        panel.allowedContentTypes = [UTType(filenameExtension: "lrew") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        isTransferring = true; transferProgress = 0; transferStatus = "Preparing archive…"
        Task { @MainActor in
            defer { isTransferring = false; transferProgress = nil }
            do {
                try await model.exportArchive(meetings: meetings, to: url, includeSourceTracks: includeSourceTracks) { value, status in
                    transferProgress = value; transferStatus = status
                }
                message = "Exported audio and transcripts for \(meetings.count) meeting\(meetings.count == 1 ? "" : "s")."
            } catch { message = "Export failed: \(error.localizedDescription)" }
        }
    }
    private func importArchive() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [UTType(filenameExtension: "lrew") ?? .data]
        panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        isTransferring = true; transferProgress = nil; transferStatus = "Opening archive…"
        Task { @MainActor in
            defer { isTransferring = false; transferProgress = nil }
            do {
                try await model.importArchive(from: url, skipDuplicates: skipDuplicates) { value, status in
                    transferProgress = value; transferStatus = status
                }
                message = "Audio and transcript archive imported successfully."
            } catch { message = "Import failed: \(error.localizedDescription)" }
        }
    }
}

struct GeneralSettingsView: View {
    @ObservedObject var model: RecorderModel
#if !LOCAL_REWIND_APP_STORE
    @State private var launchAtLogin = UserDefaults.standard.object(forKey: "launchAtLoginEnabled") as? Bool ?? true
#else
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
#endif
    @State private var launchAtLoginError: String?
    @State private var audioFolderError: String?

    var body: some View {
        Form {
            Section("Startup & appearance") {
                Toggle(isOn: $launchAtLogin) {
                    SettingsRowLabel("Start at login", detail: "Launch quietly in the menu bar when you log in.")
                }
                    .onChange(of: launchAtLogin) { _, enabled in
                        UserDefaults.standard.set(enabled, forKey: "launchAtLoginEnabled")
                        do {
                            if enabled {
                                try SMAppService.mainApp.register()
                            } else {
                                try SMAppService.mainApp.unregister()
                            }
                        } catch {
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                            launchAtLoginError = error.localizedDescription
                        }
                    }
                Toggle(isOn: $model.showDockIcon) {
                    SettingsRowLabel("Always show in Dock", detail: "When off, the Dock icon appears only while a window is open.")
                }
            }
            Section("Privacy") {
                Link("Privacy Policy", destination: URL(string: "https://localrewind.com/privacy/")!)
            }
            Section("Audio storage") {
                HStack {
                    SettingsRowLabel("Recording folder", detail: (model.libraryService.recordingsDirectory.path as NSString).abbreviatingWithTildeInPath)
                    Spacer(minLength: 16)
                    Button("Choose Folder…", action: chooseAudioFolder)
                }
                if model.libraryService.customAudioFolder != nil {
                    Button("Use Default Folder") { setAudioFolder(nil) }
                }
                SettingsDescription("Applies when saving new recordings and importing audio. iCloud Drive folders, including Desktop and Documents when their iCloud sync is enabled, can upload recordings to iCloud. Other synced folders can upload recordings to their cloud service. Use the default folder for local storage.")
            }
        }
        .toggleStyle(.switch)
        .alert("Couldn’t Update Login Setting", isPresented: Binding(get: { launchAtLoginError != nil }, set: { if !$0 { launchAtLoginError = nil } })) {
            Button("OK", role: .cancel) { launchAtLoginError = nil }
        } message: {
            Text(launchAtLoginError ?? "")
        }
        .alert("Couldn’t Change Recording Folder", isPresented: Binding(get: { audioFolderError != nil }, set: { if !$0 { audioFolderError = nil } })) {
            Button("OK", role: .cancel) { audioFolderError = nil }
        } message: {
            Text(audioFolderError ?? "")
        }
    }

    private func chooseAudioFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = model.libraryService.recordingsDirectory
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        setAudioFolder(folder)
    }

    private func setAudioFolder(_ folder: URL?) {
        do { try model.libraryService.setAudioFolder(folder) }
        catch { audioFolderError = error.localizedDescription }
    }
}

struct NotificationsSettingsView: View {
    @State private var invalidApp = false
    @ObservedObject var model: RecorderModel

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $model.notificationsEnabled) {
                    SettingsRowLabel("Meeting reminders", detail: MicrophoneActivity.supported ? "Ask whether to record when another app uses audio input or a calendar meeting starts." : "Ask whether to record when a calendar meeting starts.")
                }
            SettingsDescription("Choose Not now in a reminder to dismiss it.")
            }
            Section {
                if MicrophoneActivity.supported {
                    LabeledContent("Microphone active", value: "After \(MeetingReminderPolicy.durationDescription(MicrophoneReminder.delay))")
                    SettingsDescription("One reminder per continuous session, even if you switch apps. Dictation and other audio input can also trigger a reminder.")
                }
                LabeledContent("Calendar meeting", value: "\(MeetingReminderPolicy.durationDescription(MeetingReminderPolicy.calendarDelay).capitalized) after start")
                SettingsDescription("Calendar reminders require Calendar access and take priority.")
            } header: {
                Text("When reminders appear")
            }
            if MicrophoneActivity.supported {
                Section("Ignored apps") {
                    Button(action: chooseIgnoredApp) {
                        Label("Add App…", systemImage: "plus")
                    }
                    SettingsDescription("You can also choose “Never suggest for this app” in a microphone reminder. Ignoring a browser applies to all its sites. Calendar reminders are unaffected.")
                    ForEach(model.meetingDetection.ignoredMicrophoneApps.sorted(), id: \.self) { id in
                        HStack {
                            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                                SettingsRowLabel(FileManager.default.displayName(atPath: url.path), detail: id)
                                    .textSelection(.enabled)
                            } else {
                                Text(id).textSelection(.enabled)
                            }
                            Spacer()
                            Button("Remove") {
                                model.meetingDetection.setMicrophoneIgnored(false, bundleID: id)
                            }
                            .accessibilityLabel("Remove \(id) from ignored apps")
                        }
                    }
                }
            }
        }
        .toggleStyle(.switch)
        .alert("Couldn’t identify this app", isPresented: $invalidApp) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Choose an application with a valid bundle ID.")
        }
    }

    private func chooseIgnoredApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL.applicationDirectory
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let id = MicrophoneActivity.bundleID(for: url) else {
            invalidApp = true
            return
        }
        model.meetingDetection.setMicrophoneIgnored(true, bundleID: id)
    }
}

// Keep explanatory text in a full-width content row instead of the macOS
// grouped Form footer, which controls its own placement and text alignment.
private struct SettingsDescription: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SettingsRowLabel: View {
    let title: String
    let detail: String

    init(_ title: String, detail: String) {
        self.title = title
        self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }
}

struct AssistantSettingsView: View {
    @ObservedObject var model: RecorderModel
    @State private var showsAdvancedOptions = false

    var body: some View {
        Form {
            Section {
                Picker("Meeting assistant", selection: $model.answeringModel) {
                    ForEach(AnsweringModel.allCases) { answeringModel in
                        Text(answeringModel.title).tag(answeringModel)
                    }
                }
                if model.answeringModel == .qwen3_4b {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Qwen3-4B").font(.headline)
                            Text(model.qwenDownloadStatus ?? "Downloads for local meeting summaries and answers.")
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            model.prepareQwenModel()
                        } label: {
                            Label(model.qwenButtonTitle, systemImage: model.qwenModelReady ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                        }
                        .buttonStyle(.bordered)
                        .disabled(model.qwenDownloadProgress != nil || model.qwenModelReady)
                    }
                    if let progress = model.qwenDownloadProgress { ProgressView(value: progress) }
                }
            SettingsDescription(model.answeringModel.detail + " Your meeting content stays on this Mac.")
            } header: {
                Text("Model")
            }

            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("all-MiniLM-L6-v2").font(.headline)
                        Text(model.embeddingStatus ?? "Downloads for local semantic search and hybrid answers.")
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        model.prepareEmbeddingModel()
                    } label: {
                        Label(model.embeddingButtonTitle, systemImage: model.embeddingModelReady ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.embeddingProgress != nil || model.embeddingModelReady)
                }
                if let progress = model.embeddingProgress { ProgressView(value: progress) }
            SettingsDescription("Runs locally with MLX. Downloads once, then indexes existing and future transcripts on this Mac.")
            } header: {
                Text("Search model")
            }

            Section {
                DisclosureGroup("Advanced", isExpanded: $showsAdvancedOptions) {
                    Label("Changing these settings can cause the app to run out of memory or stop working. Restore defaults if you encounter problems.", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Transcript processing").font(.headline)
                    SettingsSliderRow(
                        title: "Notes amount per step", valueLabel: "\(model.answeringTimelineBatchSize) messages",
                        help: "Higher values process more transcript messages in each step, which can reduce the number of model calls. They use more working memory. Lower values use smaller requests and may be easier on memory, but can take longer.",
                        value: Binding(get: { Double(model.answeringTimelineBatchSize) }, set: { model.answeringTimelineBatchSize = Int($0.rounded()) }),
                        range: 1...32, step: 1, minimumLabel: "1", maximumLabel: "32")
                    SettingsSliderRow(
                        title: "Transcript amount per question", valueLabel: "\(model.answeringQuestionChunkTokenSize.formatted()) tokens",
                        help: "Higher values let each Ask request consider more transcript context and can reduce the number of chunks. They use more memory and can make each response slower. Lower values use smaller requests but may require more calls and split related discussion across chunks.",
                        value: Binding(get: { Double(model.answeringQuestionChunkTokenSize) }, set: { model.answeringQuestionChunkTokenSize = Int($0.rounded()) }),
                        range: 1_000...8_000, step: 500, minimumLabel: "1K", maximumLabel: "8K")
                    if model.answeringModel == .qwen3_4b {
                        Text("Qwen limits").font(.headline)
                        SettingsSliderRow(
                            title: "Meeting text per request", valueLabel: "\(model.answeringContextWindow / 1_024)K tokens",
                            help: "Higher values let Qwen3 use more meeting transcript at once, which can help with long meetings and references to earlier details. They use more unified memory and may slow inference. Lower values save memory but can require more chunks or leave older context out. Macs with limited unified memory should start lower.",
                            value: Binding(get: { Double(model.answeringContextWindow) }, set: { model.answeringContextWindow = Int($0.rounded()) }),
                            range: 4_096...65_536, step: 4_096, minimumLabel: "4K", maximumLabel: "64K")
                        SettingsSliderRow(
                            title: "Context cache capacity", valueLabel: "\(model.answeringKVCacheSize / 1_024)K tokens",
                            help: "Controls how many tokens Qwen can retain in its KV cache. Higher values use more memory. The effective limit cannot exceed Meeting text per request.",
                            value: Binding(get: { Double(model.answeringKVCacheSize) }, set: { model.answeringKVCacheSize = Int($0.rounded()) }),
                            range: 4_096...65_536, step: 4_096, minimumLabel: "4K", maximumLabel: "64K")
                        SettingsSliderRow(
                            title: "Qwen memory cache", valueLabel: "\(model.answeringMLXCacheLimitBytes / (1_024 * 1_024)) MB",
                            help: "This sets the maximum size of MLX’s pool of unused buffers that may be reused later; it does not reserve all of this memory up front. Higher values can reduce repeated allocation work but may keep more unified memory in use. Lower values free unused buffers sooner, with possible extra allocation work. A lower setting can help when other apps need memory or the Mac has less unified memory.",
                            value: Binding(get: { Double(model.answeringMLXCacheLimitBytes / (1_024 * 1_024)) }, set: { model.answeringMLXCacheLimitBytes = Int($0.rounded()) * 1_024 * 1_024 }),
                            range: 64...2_048, step: 64, minimumLabel: "64 MB", maximumLabel: "2 GB")
                    }
                    Button("Restore Defaults") {
                        model.restoreAdvancedAssistantDefaults()
                    }
                }
            }
        }
    }
}

private struct SettingsSliderRow: View {
    let title: String
    let valueLabel: String
    let help: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let minimumLabel: String
    let maximumLabel: String

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(title)
                SettingsInfoButton(title: title, message: help)
                Spacer(minLength: 8)
                Text(valueLabel)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            Slider(value: $value, in: range, step: step) {
                Text(title)
            }
            .labelsHidden()
            .accessibilityValue(valueLabel)
            HStack {
                Text(minimumLabel)
                Spacer()
                Text(maximumLabel)
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
        }
        .padding(.vertical, 5)
    }
}

private struct SettingsInfoButton: View {
    let title: String
    let message: String
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("About \(title)")
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                Text(message)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(width: 320, alignment: .leading)
        }
    }
}

struct AdjustSyncView: View {
    @ObservedObject var model: RecorderModel
    @State private var isExporting = false
    @State private var message: String?

    var body: some View {
        Form {
            if model.meetings.allSatisfy({ $0.fileURL == nil || $0.systemAudioURL == nil }) {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "waveform")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(.tertiary)
                        Text("No recordings to adjust").font(.headline)
                        Text("Record a meeting with both microphone and system audio to adjust its timing here.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                    .padding(.horizontal, 24)
                }
            } else {
                Section {
                    SettingsSliderRow(
                        title: "Microphone offset", valueLabel: offsetLabel,
                        help: "Use a negative value when your microphone is behind the meeting audio. You can override this default in an individual meeting’s detail view.",
                        value: globalSyncSliderPosition, range: 0...40, step: 0.5,
                        minimumLabel: "−20 s", maximumLabel: "+20 s")
                SettingsDescription("Applies to meetings without an individual timing override.")
                } header: {
                    Text("Default timing")
                }
                Section {
                    HStack {
                        SettingsRowLabel("Export corrected audio", detail: "Replace combined audio using the default offset and regenerate meeting outputs.")
                        Spacer(minLength: 16)
                        if isExporting { ProgressView().controlSize(.small) }
                        Button("Export…") {
                            isExporting = true
                            message = nil
                            Task { @MainActor in
                                message = await model.exportGlobalSyncAdjustments()
                                if message == nil { message = "Corrected audio saved. Transcript, summary, and notes regeneration queued for matching meetings." }
                                isExporting = false
                            }
                        }
                        .disabled(isExporting)
                    }
                SettingsDescription("Original microphone and system audio tracks are kept unchanged.")
                }
            }
            if let message {
                Section {
                    Label(message, systemImage: message.hasPrefix("Corrected") ? "checkmark.circle" : "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(message.hasPrefix("Corrected") ? .green : .red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var offsetLabel: String {
        let sign = model.globalSyncOffsetMilliseconds > 0 ? "+" : ""
        return "\(sign)\(String(format: "%.1f", model.globalSyncOffsetMilliseconds / 1_000)) s"
    }

    private var globalSyncSliderPosition: Binding<Double> {
        Binding(
            get: { min(max(model.globalSyncOffsetMilliseconds / 1_000, -20), 20) + 20 },
            set: { model.globalSyncOffsetMilliseconds = (min(max($0, 0), 40) - 20) * 1_000 }
        )
    }
}

struct MissingPermissionsNotice: View {
    let missing: [String]

    var body: some View {
        Group {
            if !missing.isEmpty {
                Button {
                    NotificationCenter.default.post(name: Notification.Name("LocalRecorder.showPermissions"), object: nil)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Some permissions are missing").font(.headline)
                            Text(missing.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("Open Settings")
                        Image(systemName: "chevron.right")
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
            }
        }
    }
}

struct PermissionsView: View {
    @State private var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var notifications: UNAuthorizationStatus = .notDetermined
    @State private var message: String?

    var body: some View {
        Form {
            Section("Recording") {
                permission("Microphone", icon: "mic", detail: "Required to record your voice.", status: microphoneStatus,
                           action: microphone == .notDetermined ? "Enable" : "Open Settings") {
                    if microphone == .notDetermined {
                        Task { _ = await AVCaptureDevice.requestAccess(for: .audio); await refresh() }
                    } else { settings("Privacy_Microphone") }
                }
                permission("System Audio Recording Only", icon: "speaker.wave.2", detail: "Records other participants’ audio without accessing your screen or video. Requires macOS 14.2 or newer. Start a recording to request access, or manage it in the System Audio Recording Only section of System Settings.", status: "Requested when recording starts",
                           action: "Open Settings") {
                    settings("Privacy_ScreenCapture")
                }
            }
            Section {
                permission("Notifications", icon: "bell", detail: "Optional meeting reminders. Choose Alerts in notification settings if you want reminders to stay visible until dismissed.", status: notificationStatus,
                           action: notifications == .notDetermined ? "Enable" : "Open Settings") {
                    if notifications == .notDetermined {
                        Task {
                            do { _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
                            catch { message = error.localizedDescription }
                            await refresh()
                        }
                    } else { open("x-apple.systempreferences:com.apple.Notifications-Settings.extension") }
                }
            SettingsDescription("macOS manages access. Permissions you’ve previously denied can be changed in System Settings.")
            } header: {
                Text("Reminders & detection")
            }
            if let message {
                Text(message).font(.callout).foregroundStyle(.red)
            }
        }
        .onAppear { Task { await refresh() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refresh() }
        }
    }

    private func permission(_ title: String, icon: String, detail: String, status: String, action: String,
                            perform: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 17))
                .foregroundStyle(.secondary)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(title).fixedSize(horizontal: false, vertical: true)
                    SettingsInfoButton(title: title, message: detail)
                }
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(action, action: perform).fixedSize()
        }
        .padding(.vertical, 4)
    }

    private var microphoneStatus: String {
        switch microphone {
        case .authorized: "Enabled"
        case .denied: "Denied"
        case .restricted: "Restricted by macOS policy"
        default: "Not requested"
        }
    }

    private var notificationStatus: String {
        switch notifications {
        case .authorized: "Enabled"
        case .provisional: "Enabled quietly"
        case .denied: "Denied"
        default: "Not requested"
        }
    }

    private func refresh() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        let permissions = PermissionSnapshot.current(notifications: settings.authorizationStatus)
        microphone = permissions.microphone
        notifications = permissions.notifications
    }

    private func settings(_ pane: String) {
        open("x-apple.systempreferences:com.apple.preference.security?\(pane)")
    }

    private func open(_ address: String) {
        guard let url = URL(string: address), NSWorkspace.shared.open(url) else {
            message = "Could not open System Settings. Open it from the Apple menu to change permissions."
            return
        }
        message = nil
    }
}
