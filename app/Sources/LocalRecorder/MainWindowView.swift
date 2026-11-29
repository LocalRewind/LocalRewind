import SwiftUI
import AVFoundation
import AppKit
import ApplicationServices
import UserNotifications

private struct FirstLaunchOnboardingView: View {
    @ObservedObject var model: RecorderModel
    let onFinish: () -> Void

    @State private var page = 0
    @State private var microphoneGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @State private var notificationsGranted = false
    @State private var accessibilityGranted = AXIsProcessTrusted()
    @State private var permissionMessage: String?

    private let steps = ["Welcome", "Permissions", "Models", "Ready"]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Setup").font(.headline)
                Spacer()
                Text("Step \(page + 1) of \(steps.count) · \(steps[page])")
                    .font(.subheadline).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    ForEach(steps.indices, id: \.self) { index in
                        Circle()
                            .fill(index <= page ? Color.accentColor : Color.secondary.opacity(0.2))
                            .frame(width: 7, height: 7)
                    }
                }
                .accessibilityHidden(true)
            }
            .padding(.horizontal, 32)
            .frame(height: 60)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    switch page {
                    case 0: welcomePage
                    case 1: permissionsPage
                    case 2: modelPage
                    default: readyPage
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(32)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .id(page)
            Divider()
            HStack(spacing: 12) {
                Button("Back") { page -= 1 }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                    .disabled(page == 0)
                    .opacity(page == 0 ? 0 : 1)
                    .accessibilityHidden(page == 0)
                Spacer()
                if page == 2 && !model.embeddingModelReady {
                    Text("Download MiniLM to continue.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    guard page != 2 || model.embeddingModelReady else { return }
                    if page == 3 { onFinish() } else { page += 1 }
                } label: {
                    Text(page == 3 ? "Get Started" : "Continue")
                        .frame(width: 100)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(page == 2 && !model.embeddingModelReady)
            }
            .controlSize(.large)
            .padding(.horizontal, 32)
            .frame(height: 72)
        }
        .frame(width: 700, height: 560)
        .multilineTextAlignment(.leading)
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await refreshPermissions() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshPermissions() }
        }
        .interactiveDismissDisabled()
    }

    private var welcomePage: some View {
        VStack(alignment: .leading, spacing: 24) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
                .resizable().scaledToFit()
                .frame(width: 80, height: 80)
                .accessibilityLabel("Local Rewind")
            pageHeading(title: "Welcome to Local Rewind", subtitle: "Record your meetings, find the conversation, and remember what matters. All on your Mac.")
            VStack(alignment: .leading, spacing: 18) {
                featureRow("waveform", "Capture the conversation", "Record your microphone and meeting audio together.")
                featureRow("text.quote", "Find any moment", "Search transcripts and jump back to the original audio.")
                featureRow("lock.shield", "Keep it private", "Your recordings, transcripts, and AI processing stay on your Mac.")
            }
        }
    }

    private var permissionsPage: some View {
        VStack(alignment: .leading, spacing: 20) {
            pageHeading(title: "Choose your permissions", subtitle: "You control what Local Rewind can access. You can update these permissions in Settings anytime.")
            VStack(spacing: 0) {
                permissionCard(icon: "mic", title: "Microphone", detail: "Include your voice in recordings.", status: microphoneGranted ? "Enabled" : "Not enabled", button: microphoneGranted ? "Enabled" : "Allow", action: requestMicrophone, isEnabled: microphoneGranted)
                Divider()
                permissionCard(icon: "speaker.wave.2", title: "System audio", detail: "macOS requests System Audio Recording Only access when you first record. No screen or video capture.", status: "Requested on first recording", button: nil, action: {}, isEnabled: false)
                Divider()
                permissionCard(icon: "bell", title: "Meeting reminders", detail: "Optional notifications when a meeting starts.", status: notificationsGranted ? "Enabled" : "Optional", button: notificationsGranted ? "Enabled" : "Allow", action: requestNotifications, isEnabled: notificationsGranted)
                Divider()
                permissionCard(icon: "bubble.left.and.bubble.right", title: "Slack Huddles", detail: "Optional Accessibility access to recognize Huddles. Browser detection requests Automation separately.", status: accessibilityGranted ? "Enabled" : "Optional", button: accessibilityGranted ? "Enabled" : "Set Up", action: requestAccessibility, isEnabled: accessibilityGranted)
            }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            if let permissionMessage {
                Text(permissionMessage).font(.callout).foregroundStyle(.red)
            }
        }
    }

    private var modelPage: some View {
        VStack(alignment: .leading, spacing: 20) {
            pageHeading(title: "Set up your local models", subtitle: "Download once, then search and work with your meetings on your Mac.")
            modelCard(title: "MiniLM", detail: "Required for transcript search and finding relevant passages.", status: model.embeddingStatus, progress: model.embeddingProgress, ready: model.embeddingModelReady, button: model.embeddingButtonTitle) {
                model.prepareEmbeddingModel()
            }
            modelCard(title: "Qwen3", detail: "An optional assistant for meeting summaries, notes, and answers.", status: model.qwenDownloadStatus, progress: model.qwenDownloadProgress, ready: model.qwenModelReady, button: model.qwenButtonTitle) {
                model.answeringModel = .qwen3_4b
            }
            HStack {
                Text(model.answeringModel == .apple ? "Apple model selected for your assistant." : "Qwen3 selected for your assistant.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Use Apple Model") { model.answeringModel = .apple }
                    .disabled(model.answeringModel == .apple)
            }
            Text("An internet connection is needed for downloads. You can change your assistant later in Settings → Assistant.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var readyPage: some View {
        VStack(alignment: .leading, spacing: 24) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 56)).foregroundStyle(.green)
                .accessibilityHidden(true)
            pageHeading(title: "You’re ready to rewind", subtitle: "Local Rewind is available in your menu bar whenever you need it.")
            VStack(alignment: .leading, spacing: 20) {
                featureRow("menubar.rectangle", "Start from the menu bar", "Click the waveform icon to begin a recording.")
                featureRow("record.circle", "Stay focused on your meeting", "The red dot and timer show when recording is active.")
                featureRow("magnifyingglass", "Return to the details", "Open the app to review transcripts, search, and ask questions.")
            }
        }
    }

    private func pageHeading(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 26, weight: .bold))
            Text(subtitle).font(.body).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func featureRow(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.system(size: 22)).foregroundStyle(Color.accentColor)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func modelCard(title: String, detail: String, status: String?, progress: Double?, ready: Bool, button: String, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button(action: action) {
                    Label(button, systemImage: ready ? "checkmark.circle.fill" : "arrow.down.circle")
                }
                .buttonStyle(.bordered)
                .disabled(progress != nil || ready)
                .fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(status ?? "Ready to download")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2)
                ProgressView(value: progress ?? (ready ? 1 : 0))
                    .opacity(progress == nil ? 0 : 1)
                    .accessibilityHidden(progress == nil)
            }
            .frame(height: 38, alignment: .topLeading)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
    }

    private func permissionCard(icon: String, title: String, detail: String, status: String, button: String?, action: @escaping () -> Void, isEnabled: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.system(size: 18)).foregroundStyle(Color.accentColor)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(status).font(.caption).foregroundStyle(isEnabled ? .green : .secondary)
            }
            Spacer(minLength: 4)
            if let button {
                Button(button, action: action).disabled(isEnabled).fixedSize()
            }
        }
        .padding(14)
    }

    private func requestMicrophone() {
        Task {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            await refreshPermissions()
        }
    }

    private func requestNotifications() {
        Task {
            do { _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
            catch { permissionMessage = error.localizedDescription }
            await refreshPermissions()
        }
    }

    private func requestAccessibility() {
        accessibilityGranted = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        if !accessibilityGranted {
            permissionMessage = "Allow Local Rewind in System Settings → Privacy & Security → Accessibility, then return here."
        }
    }

    private func refreshPermissions() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        let permissions = PermissionSnapshot.current(notifications: settings.authorizationStatus)
        microphoneGranted = permissions.microphoneGranted
        accessibilityGranted = permissions.accessibility
        notificationsGranted = permissions.notificationsGranted
    }
}

struct MainWindowView: View {
    @ObservedObject var model: RecorderModel
    // Keep permission results alive when the library switches detail pages.
    @State private var missingPermissions: [String] = []
    @State private var showingOnboarding = !UserDefaults.standard.bool(forKey: "hasCompletedFirstLaunchOnboarding")

    var body: some View {
        MeetingLibrary(model: model, missingPermissions: missingPermissions)
            .multilineTextAlignment(.leading)
            .background(.background)
            .sheet(isPresented: $showingOnboarding) {
                FirstLaunchOnboardingView(model: model) {
                    UserDefaults.standard.set(true, forKey: "hasCompletedFirstLaunchOnboarding")
                    showingOnboarding = false
                }
                .frame(width: 700, height: 560)
            }
            .task { await refreshPermissions() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task { await refreshPermissions() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                Task { await refreshPermissions() }
            }
    }

    private func refreshPermissions() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        let permissions = PermissionSnapshot.current(notifications: settings.authorizationStatus)
        var names: [String] = []
        if !permissions.microphoneGranted { names.append("Microphone") }
        if !permissions.accessibility { names.append("Accessibility for Slack (optional)") }
        if !permissions.notificationsGranted {
            names.append("Notifications (optional)")
        }
        missingPermissions = names
    }
}

