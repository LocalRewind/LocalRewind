import SwiftUI
import AppKit
import EventKit
import UniformTypeIdentifiers

struct RecordingBar: View {
    @ObservedObject var model: RecorderModel

    @ViewBuilder
    var body: some View {
        if #available(macOS 26.0, *) {
            recordingBar
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
        } else {
            recordingBar
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22))
                .overlay {
                    RoundedRectangle(cornerRadius: 22)
                        .strokeBorder(.white.opacity(0.2), lineWidth: 1)
                }
        }
    }

    private var recordingBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: model.isRecording ? "record.circle.fill" : "waveform.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(model.isRecording ? .red : .blue)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.isPaused ? "Recording paused" : (model.isRecording ? "Recording meeting" : "Ready to record")).font(.title3.bold())
                    if model.isRecording {
                        Text(model.formatted(model.elapsed)).font(.subheadline).foregroundStyle(.secondary)
                    } else if model.meetingDetection.microphoneActive {
                        Text("Microphone active").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if model.isRecording {
                    Button(model.isPaused ? "Resume" : "Pause") { model.isPaused ? model.resumeRecording() : model.pauseRecording() }.buttonStyle(.bordered)
                    Button("Stop recording") { model.stopRecording() }.buttonStyle(.borderedProminent).tint(.red)
                } else {
                    Button("Start recording") { model.startRecording() }.buttonStyle(.borderedProminent)
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            if model.isRecording, let error = model.recordingService.systemAudioError {
                HStack {
                    Label("Microphone only. Check System Audio Recording Only in Settings. \(error)", systemImage: "exclamationmark.triangle")
                    Spacer()
                    Button("Open Settings") { model.openSystemAudioSettings() }.buttonStyle(.bordered).controlSize(.small)
                }
                .font(.caption)
                .foregroundStyle(.orange)
                .padding(.horizontal, 24)
                .padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

struct MeetingLibrary: View {
    @ObservedObject var model: RecorderModel
    let missingPermissions: [String]
    @State private var searchText = ""
    @State private var isSidebarVisible = true
    @State private var selectedProjectID: UUID?
    private enum ProjectTab: String { case meetings, ask }
    @State private var selectedProjectTab: ProjectTab = .meetings
    @State private var selectedMeetingID: UUID?
    @State private var projectToRename: RecorderProject?
    @State private var meetingToRename: Meeting?
    @State private var meetingToDelete: Meeting?
    @State private var projectToDelete: RecorderProject?
    @State private var renameDraft = ""
    @State private var meetingRenameDraft = ""
    @State private var expandedProjects: Set<UUID> = []
    @State private var isShowingNewProject = false
    @State private var newProjectDraft = ""

    private var filteredMeetings: [Meeting] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return model.meetings }
        return model.meetings.filter { meeting in
            meeting.title.lowercased().contains(query) || meeting.appName.lowercased().contains(query)
        }
    }

    var body: some View {
        // Keep the resizable content split separate from the window toolbar.
        // NavigationSplitView installs a toolbar separator that tracks its sidebar.
        VStack(spacing: 0) {
            if let error = model.recordingService.recordingError {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle")
                    Spacer()
                    Button("Dismiss") { model.recordingService.recordingError = nil }
                }
                .padding(12)
                .background(.quaternary)
            }
            recordingSaveNotice
            HSplitView {
                if isSidebarVisible {
                    sidebar
                }
                libraryDetail
                    .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                    .layoutPriority(1)
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    isSidebarVisible.toggle()
                } label: {
                    Label("Toggle Sidebar", systemImage: "sidebar.left")
                }
                .help(isSidebarVisible ? "Hide Sidebar" : "Show Sidebar")
                .keyboardShortcut("s", modifiers: [.command, .control])
            }
            ToolbarItem(placement: .primaryAction) {
                meetingSearchField
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: selectedProjectID) { _, _ in
            selectedProjectTab = .meetings
        }
        .onChange(of: model.meetings) { meetings in
            if let selectedMeetingID, !meetings.contains(where: { $0.id == selectedMeetingID }) {
                self.selectedMeetingID = nil
            }
        }
        .alert("Rename Project", isPresented: Binding(get: { projectToRename != nil }, set: { if !$0 { projectToRename = nil } }), presenting: projectToRename) { project in
            TextField("Project name", text: $renameDraft)
            Button("Save") {
                model.renameProject(project.id, to: renameDraft)
                projectToRename = nil
            }
            Button("Cancel", role: .cancel) { projectToRename = nil }
        }
        .alert("Rename Meeting", isPresented: Binding(get: { meetingToRename != nil }, set: { if !$0 { meetingToRename = nil } }), presenting: meetingToRename) { meeting in
            TextField("Meeting name", text: $meetingRenameDraft)
            Button("Save") {
                model.renameMeeting(meeting.id, title: meetingRenameDraft)
                meetingToRename = nil
            }
            Button("Cancel", role: .cancel) { meetingToRename = nil }
        }
        .alert("New Project", isPresented: $isShowingNewProject) {
            TextField("Project name", text: $newProjectDraft)
            Button("Create") {
                model.addProject(named: newProjectDraft)
                isShowingNewProject = false
            }
            Button("Cancel", role: .cancel) { isShowingNewProject = false }
        } message: {
            Text("Choose a name for this project.")
        }
        .alert("Delete project?", isPresented: Binding(get: { projectToDelete != nil }, set: { if !$0 { projectToDelete = nil } }), presenting: projectToDelete) { project in
            Button("Delete the project and its meetings", role: .destructive) {
                model.deleteProject(project.id)
                projectToDelete = nil
            }
            Button("Cancel", role: .cancel) { projectToDelete = nil }
        } message: { _ in
            Text("This will permanently delete the project and its recordings.")
        }
        .alert("Delete recording?", isPresented: Binding(get: { meetingToDelete != nil }, set: { if !$0 { meetingToDelete = nil } }), presenting: meetingToDelete) { meeting in
            Button("Delete recording", role: .destructive) {
                model.delete(meeting)
                meetingToDelete = nil
            }
            Button("Cancel", role: .cancel) { meetingToDelete = nil }
        } message: { meeting in
            Text("Are you sure you want to permanently delete “\(meeting.title)” and its saved audio and transcript?")
        }
    }

    private var sidebar: some View {
        List {
            homeSidebarButton
            settingsSidebarButton
            Section {
                ForEach(model.projects) { project in
                    projectDisclosure(project)
                }
            } header: { projectSectionHeader }
            Section {
                ForEach(unassignedMeetings) { meeting in
                    chatRow(meeting)
                }
            } header: { Text("Recordings") }
            .dropDestination(for: String.self) { items, _ in
                guard let value = items.first, let meetingID = UUID(uuidString: value) else { return false }
                model.removeMeetingFromProjects(meetingID)
                return true
            }
        }
        .listStyle(.sidebar)
        .frame(minWidth: 220, idealWidth: 280, maxWidth: 360, maxHeight: .infinity)
    }

    @ViewBuilder
    private var recordingSaveNotice: some View {
        let service = model.recordingService
        if !service.unsavedRecordings.isEmpty || service.recoveryError != nil {
            VStack(alignment: .leading, spacing: 6) {
                if !service.unsavedRecordings.isEmpty {
                    Label("Audio saved, but the meeting could not be added to the library.",
                          systemImage: "exclamationmark.triangle")
                        .font(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(service.unsavedRecordings) { meeting in
                                HStack {
                                    Text(meeting.date.formatted(date: .abbreviated, time: .shortened))
                                    Spacer()
                                    Button("Reveal saved audio") {
                                        NSWorkspace.shared.activateFileViewerSelecting([meeting.fileURL, meeting.systemAudioURL].compactMap { $0 })
                                    }
                                    Button("Retry adding meeting") { service.retryAddingRecording(meeting.id) }
                                }
                                .accessibilityElement(children: .contain)
                            }
                        }
                    }
                    .frame(height: CGFloat(min(service.unsavedRecordings.count, 3)) * 30)
                }
                if let error = service.recoveryError {
                    Text(error).foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .background(.quaternary)
        }
    }

    private var libraryDetail: some View {
        Group {
            if let meeting = selectedMeeting {
                MeetingDetailView(model: model, meeting: meeting) {
                    selectedMeetingID = nil
                }
                .id(meeting.id)
            } else {
                // Bound the workspace so its ideal height cannot push sidebar
                // rows outside the AppKit window.
                GeometryReader { geometry in
                    VStack(spacing: 0) {
                        workspace
                        if selectedProject == nil {
                            RecordingBar(model: model)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(12)
                        }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                }
            }
        }
    }

    private var workspace: some View {
        VStack(spacing: 0) {
            if let project = selectedProject {
                projectOverview(project)
                    .id(project.id)
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                MissingPermissionsNotice(missing: missingPermissions)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    homeDashboard
                        .frame(maxWidth: 760, alignment: .leading)
                        .padding(28)
                        .frame(maxWidth: .infinity, alignment: .top)
                }
            }
        }
        .onAppear { model.refreshCalendarEvents() }
    }

    private var meetingSearchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search meetings", text: $searchText)
                .textFieldStyle(.plain)
                .accessibilityLabel("Search meetings")
        }
        .padding(.horizontal, 8)
        .frame(width: 220, height: 28)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
        .fixedSize()
    }

    private var projectSectionHeader: some View {
        HStack {
            Text("Projects")
            Spacer()
            Button {
                newProjectDraft = ""
                isShowingNewProject = true
            } label: { Image(systemName: "plus") }
            .buttonStyle(.plain)
            .help("New Project")
        }
    }

    private var unassignedMeetings: [Meeting] {
        filteredMeetings.filter { meeting in
            !model.meetingIDsByProject.values.contains { $0.contains(meeting.id) }
        }
    }

    private func projectDisclosure(_ project: RecorderProject) -> some View {
        DisclosureGroup(isExpanded: Binding(
            get: { expandedProjects.contains(project.id) },
            set: { expanded in
                if expanded { expandedProjects.insert(project.id) }
                else { expandedProjects.remove(project.id) }
            }
        )) {
            ForEach(projectMeetings(for: project) ?? []) { meeting in
                chatRow(meeting).padding(.leading, 16)
            }
        } label: {
            projectRow(project)
        }
    }

    private var homeSidebarButton: some View {
        Button {
            selectedProjectID = nil
            selectedMeetingID = nil
        } label: {
            Label("Home", systemImage: "house")
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 8))
    }

    private var settingsSidebarButton: some View {
        Button {
            NotificationCenter.default.post(name: Notification.Name("LocalRecorder.showSettings"), object: nil)
        } label: {
            Label("Settings", systemImage: "gearshape")
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 8))
    }


    private func projectRow(_ project: RecorderProject) -> some View {
        let count = model.meetingIDsByProject[project.id, default: []].count
        return Button {
            selectedProjectTab = .meetings
            selectedProjectID = project.id
            selectedMeetingID = nil
        } label: {
            HStack {
                Image(systemName: "folder.fill").foregroundStyle(.blue)
                Text(project.name)
                Spacer()
                Text(String(count)).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 5)
            .padding(.horizontal, 4)
            .background {
                if selectedProjectID == project.id {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(Color.accentColor.opacity(0.28))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Rename") {
                renameDraft = project.name
                projectToRename = project
            }
            Button("Delete", role: .destructive) {
                projectToDelete = project
            }
        }
        .dropDestination(for: String.self) { items, _ in
            guard let value = items.first, let meetingID = UUID(uuidString: value) else { return false }
            model.addMeeting(meetingID, to: project.id)
            return true
        }
        .onDrop(of: [.text], isTargeted: nil) { providers in
            addDroppedMeeting(from: providers, to: project.id)
        }
    }

    private func chatRow(_ meeting: Meeting) -> some View {
        Button {
            selectedMeetingID = meeting.id
            selectedProjectID = nil
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: meeting.isTranscribed ? "text.quote" : "waveform")
                    .foregroundStyle(.purple)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(meeting.title).lineLimit(1)
                    Text("\(meeting.date.formatted(date: .abbreviated, time: .omitted)) · \(model.formatted(meeting.duration))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background {
                if selectedMeetingID == meeting.id {
                    RoundedRectangle(cornerRadius: 7).fill(.quaternary)
                }
            }
            .draggable(meeting.id.uuidString)
        }
        .buttonStyle(.plain)
        .onDrag { NSItemProvider(object: meeting.id.uuidString as NSString) }
        .contextMenu {
            Button("Rename") {
                meetingRenameDraft = meeting.title
                meetingToRename = meeting
            }
            Button("Reveal in Finder") {
                if let url = meeting.combinedURL ?? meeting.systemAudioURL ?? meeting.fileURL {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
            Button("Delete", role: .destructive) { meetingToDelete = meeting }
        }
    }

    private var homeDashboard: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Upcoming meetings").font(.largeTitle.bold())
                Text("Your next events from Apple Calendar.").foregroundStyle(.secondary)
            }
            if model.calendarAccessGranted {
                if model.calendarEvents.isEmpty {
                    ContentUnavailableView("No upcoming meetings", systemImage: "calendar", description: Text("No calendar events are scheduled in the next two weeks."))
                        .frame(maxWidth: .infinity, minHeight: 190)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(model.calendarEvents.enumerated()), id: \.element.eventIdentifier) { index, event in
                            HStack(spacing: 14) {
                                VStack(spacing: 1) {
                                    Text(event.startDate.formatted(.dateTime.month(.abbreviated))).font(.caption.bold()).foregroundStyle(.secondary)
                                    Text(event.startDate.formatted(.dateTime.day())).font(.title3.bold())
                                }
                                .frame(width: 42)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(event.title ?? "Untitled event").font(.headline)
                                    Text(event.startDate.formatted(date: .omitted, time: .shortened) + " – " + event.endDate.formatted(date: .omitted, time: .shortened) + (event.location.map { " · \($0)" } ?? ""))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    if let provider = CalendarMeetingLink.extract(for: event)?.provider {
                                        Label(provider, systemImage: "video.fill")
                                            .font(.caption2).foregroundStyle(.blue)
                                    } else if model.isCalendarMeetingMarked(event) {
                                        HStack(spacing: 8) {
                                            Label("Marked as meeting", systemImage: "video.fill")
                                                .font(.caption2).foregroundStyle(.blue)
                                            Button { model.toggleCalendarMeetingFlag(for: event) } label: {
                                                Text("Undo")
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .padding(.horizontal, 9).padding(.vertical, 5)
                                                    .background(.quaternary, in: Capsule())
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    } else if event.eventIdentifier != nil {
                                        Button {
                                            model.toggleCalendarMeetingFlag(for: event)
                                        } label: {
                                            Label("Mark as meeting", systemImage: "video.badge.plus")
                                                .font(.caption)
                                                .foregroundStyle(.blue)
                                                .padding(.horizontal, 9).padding(.vertical, 5)
                                                .background(Color.blue.opacity(0.09), in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                Spacer()
                                if let url = CalendarMeetingLink.extract(for: event)?.url {
                                    Button("Join") { NSWorkspace.shared.open(url) }.buttonStyle(.bordered)
                                }
                            }
                            .padding(.vertical, 12).padding(.horizontal, 14)
                            if index < model.calendarEvents.count - 1 { Divider().padding(.leading, 70) }
                        }
                    }
                    .background(.background, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(.separator.opacity(0.5)))
                }
                HStack {
                    Text("Showing events for the next 14 days").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Refresh") { model.refreshCalendarEvents() }
                        .buttonStyle(.bordered).controlSize(.small)
                }
            } else {
                ContentUnavailableView {
                    Label("Connect Apple Calendar", systemImage: "calendar.badge.plus")
                } description: {
                    Text(model.calendarStatusMessage ?? "Allow calendar access to see your upcoming meetings here.")
                } actions: {
                    Button("Enable Calendar Access") { model.enableCalendar() }.buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, minHeight: 240)
            }
        }
        .task { model.refreshCalendarEvents() }
    }

    private func projectOverview(_ project: RecorderProject) -> some View {
        let meetings = (projectMeetings(for: project) ?? []).sorted { $0.date > $1.date }
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Label(project.name, systemImage: "folder.fill").font(.title2.bold())
                Text("\(meetings.count) recorded meeting\(meetings.count == 1 ? "" : "s")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.bottom, 16)
            Divider()
            Picker("Project content", selection: $selectedProjectTab) {
                Text("Meetings").tag(ProjectTab.meetings)
                Text("Ask").tag(ProjectTab.ask)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.top, 16)
            .padding(.bottom, 10)

            if selectedProjectTab == .ask {
                HybridAskView(model: model, meetingIDs: meetings.map(\.id), title: "Ask about this project", historyKey: "project:\(project.id.uuidString)") { meetingID in
                    selectedMeetingID = meetingID
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if meetings.isEmpty {
                            ContentUnavailableView("No meetings in this project", systemImage: "waveform", description: Text("Drag a recording onto this project to organize it here."))
                                .frame(maxWidth: .infinity, minHeight: 200)
                        } else {
                            ForEach(meetings) { meeting in
                                Button { selectedMeetingID = meeting.id } label: {
                                    VStack(alignment: .leading, spacing: 10) {
                                        meetingInfoRow(meeting)
                                        if let summary = model.summary(for: meeting), !summary.summary.isEmpty {
                                            Text(summary.summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
                                            if !summary.actionItems.isEmpty {
                                                Label("\(summary.actionItems.count) action item\(summary.actionItems.count == 1 ? "" : "s")", systemImage: "checklist")
                                                    .font(.caption).foregroundStyle(.secondary)
                                            }
                                        } else if meeting.isTranscribed {
                                            Text("Summary is being prepared or is not available yet.").font(.caption).foregroundStyle(.secondary)
                                        } else {
                                            Text("Open the recording to generate its transcript and summary.").font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(.background, in: RoundedRectangle(cornerRadius: 12))
                                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(.separator.opacity(0.5)))
                                    .contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(1)
                }
            }
        }
    }

    private func meetingInfoRow(_ meeting: Meeting) -> some View {
        HStack(spacing: 10) {
            Image(systemName: meeting.isTranscribed ? "text.quote" : "waveform").foregroundStyle(.purple)
            VStack(alignment: .leading, spacing: 3) {
                Text(meeting.title).font(.headline).lineLimit(1)
                Text("\(meeting.date.formatted(date: .abbreviated, time: .shortened)) · \(model.formatted(meeting.duration)) · \(meeting.appName)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
        }
    }

    private var selectedProject: RecorderProject? {
        model.projects.first { $0.id == selectedProjectID }
    }

    private var selectedMeeting: Meeting? {
        model.meetings.first { $0.id == selectedMeetingID }
    }

    private func projectMeetings(for project: RecorderProject) -> [Meeting]? {
        guard let ids = model.meetingIDsByProject[project.id] else { return nil }
        return model.meetings.filter { ids.contains($0.id) }
    }

    private func addDroppedMeeting(from providers: [NSItemProvider], to projectID: UUID) -> Bool {
        guard let provider = providers.first else { return false }
        provider.loadObject(ofClass: NSString.self) { value, _ in
            guard let value = value as? NSString,
                  let meetingID = UUID(uuidString: value as String) else { return }
            DispatchQueue.main.async {
                model.addMeeting(meetingID, to: projectID)
            }
        }
        return true
    }
}
