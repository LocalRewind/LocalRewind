import SwiftUI
import AppKit
import AVFoundation
import Combine
import MarkdownUI

final class MeetingAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var errorMessage: String?

    private var player: AVAudioPlayer?
    private var timer: Timer?

    init(url: URL?) {
        super.init()
        reload(url: url)
    }

    func reload(url: URL?) {
        pause()
        player = nil
        currentTime = 0
        duration = 0
        errorMessage = nil
        guard let url else {
            errorMessage = "This meeting has no playable audio file."
            return
        }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            player.prepareToPlay()
            self.player = player
            duration = player.duration
        } catch {
            errorMessage = "Could not open the meeting audio: \(error.localizedDescription)"
        }
    }

    func togglePlayback() {
        guard let player else { return }
        if player.isPlaying { pause() } else { play() }
    }

    func play() {
        guard let player else { return }
        player.play()
        isPlaying = true
        startTimer()
    }

    func pause() {
        player?.pause()
        isPlaying = false
        timer?.invalidate()
        timer = nil
    }

    func seek(to time: TimeInterval, playAfterSeeking: Bool = false) {
        guard let player else { return }
        player.currentTime = min(max(0, time), duration)
        currentTime = player.currentTime
        if playAfterSeeking { play() }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        currentTime = duration
        isPlaying = false
        timer?.invalidate()
        timer = nil
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, let player = self.player else { return }
            self.currentTime = player.currentTime
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }
}

private enum MeetingDetailTab: String, CaseIterable, Identifiable {
    case summary
    case timeline
    case transcript
    case ask

    var id: String { rawValue }

    var title: String {
        switch self {
        case .summary: return "Summary"
        case .timeline: return "Notes"
        case .transcript: return "Transcript"
        case .ask: return "Ask"
        }
    }
}

struct MeetingDetailView: View {
    @ObservedObject var model: RecorderModel
    let meeting: Meeting
    var onBack: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @StateObject private var player: MeetingAudioPlayer
    @State private var individualSyncOffsetMilliseconds: Double
    @State private var isAudioSyncExpanded = false
    @State private var isProcessingStatusPresented = false
    @State private var isPlaybackExpanded = false
    @State private var syncExporting = false
    @State private var syncMessage: String?
    @State private var meetingTitle: String
    @State private var isEditingMeetingTitle = false
    @State private var transcriptCopied = false
    @State private var notesExportError: String?
    @State private var notesEmailService: NSSharingService?
    @State private var timeline: [MeetingTimelineItem] = []
    private var visibleTimeline: [MeetingTimelineItem] {
        timeline.isEmpty ? (model.liveTimelineSections[meeting.id].map(coalescedTimelineSections) ?? []) : timeline
    }
    private var isGeneratingTimeline: Bool { stepIsActive(.timeline) }
    private var timelineError: String? { failureMessage(for: .timeline) }
    private var timelineDebugEvents: [TimelineDebugEvent] { model.timelineEvents[meeting.id, default: []] }
    @State private var isTimelineDebugPresented = false
    @State private var meetingSummary: MeetingSummary?
    private var isGeneratingSummary: Bool { stepIsActive(.summary) }
    private var summaryError: String? { failureMessage(for: .summary) }
    private var summaryDebugEvents: [SummaryDebugEvent] { model.summaryEvents[meeting.id, default: []] }
    @State private var isSummaryDebugPresented = false
    @State private var selectedContentTab: MeetingDetailTab = .transcript

    init(model: RecorderModel, meeting: Meeting, onBack: (() -> Void)? = nil) {
        self.model = model
        self.meeting = meeting
        self.onBack = onBack
        _player = StateObject(wrappedValue: MeetingAudioPlayer(url: meeting.combinedURL ?? meeting.systemAudioURL ?? meeting.fileURL))
        _individualSyncOffsetMilliseconds = State(initialValue: min(max(meeting.syncOffsetMilliseconds ?? model.globalSyncOffsetMilliseconds, -20_000), 20_000))
        _meetingTitle = State(initialValue: meeting.title)
        _selectedContentTab = State(initialValue: model.summary(for: meeting) != nil ? .summary : (model.timeline(for: meeting).isEmpty ? .transcript : .timeline))
    }

    private var audioSyncPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Audio sync").font(.headline)
            Text(audioSyncTimingDescription).font(.caption).foregroundStyle(.secondary)
            HStack {
                Slider(value: syncSliderPositionBinding, in: 0...40, step: 0.5)
                TextField("Seconds", value: syncOffsetSecondsBinding, format: .number.precision(.fractionLength(1)))
                    .multilineTextAlignment(.leading).monospacedDigit().frame(width: 58)
                Text("s").foregroundStyle(.secondary)
            }
            HStack {
                Text("−20 s").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Text("+20 s").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack {
                Button("Use global (\(String(format: "%.1f", model.globalSyncOffsetMilliseconds / 1_000)) s)") {
                    model.setIndividualSyncOffset(for: meeting.id, offsetMilliseconds: nil)
                    individualSyncOffsetMilliseconds = model.globalSyncOffsetMilliseconds
                    syncMessage = "This meeting now uses the global offset."
                }
                Button("Save and export") {
                    model.setIndividualSyncOffset(for: meeting.id, offsetMilliseconds: individualSyncOffsetMilliseconds)
                    syncExporting = true; syncMessage = nil
                    Task { @MainActor in
                        syncMessage = await model.exportAdjustedRecording(for: meeting, microphoneOffsetMilliseconds: individualSyncOffsetMilliseconds)
                        if syncMessage == nil {
                            syncMessage = "Corrected audio saved. Transcript, summary, and notes queued for regeneration."
                        }
                        syncExporting = false
                    }
                }
                .buttonStyle(.borderedProminent).disabled(syncExporting)
                if syncExporting { ProgressView().controlSize(.small) }
            }
            if let syncMessage { Text(syncMessage).font(.caption).foregroundStyle(syncMessage.hasPrefix("Corrected") || syncMessage.hasPrefix("This meeting") ? .green : .red) }
        }
        .padding(16)
        .frame(width: 390)
    }

    var body: some View {
        let segments = model.transcript(for: meeting)
        let completedSteps = completedProcessingSteps
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button {
                    if let onBack { onBack() } else { dismiss() }
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
                .buttonStyle(.plain)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        if isEditingMeetingTitle {
                            TextField("Meeting name", text: $meetingTitle)
                                .font(.title2.bold())
                                .onSubmit { saveMeetingTitle() }
                            Button(action: saveMeetingTitle) {
                                Image(systemName: "checkmark")
                            }
                            .buttonStyle(.borderedProminent)
                            .help("Save meeting name")
                            Button {
                                meetingTitle = meeting.title
                                isEditingMeetingTitle = false
                            } label: {
                                Image(systemName: "xmark")
                            }
                            .buttonStyle(.bordered)
                            .help("Cancel meeting-name edit")
                        } else {
                            Text(meetingTitle).font(.title2.bold())
                            Button("Edit") { isEditingMeetingTitle = true }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            if meeting.fileURL != nil, meeting.systemAudioURL != nil {
                                Button {
                                    isAudioSyncExpanded.toggle()
                                } label: {
                                    Label("Audio sync", systemImage: "slider.horizontal.3")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .popover(isPresented: $isAudioSyncExpanded, arrowEdge: .bottom) {
                                    audioSyncPopover
                                }
                            }
                        }
                    }
                    HStack(spacing: 6) {
                        Text("\(meeting.date.formatted(date: .complete, time: .shortened)) · \(model.formatted(meeting.duration))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if !completedSteps.isEmpty {
                            Button {
                                isProcessingStatusPresented.toggle()
                            } label: {
                                Image(systemName: "info.circle")
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Completed meeting steps")
                            .help("Show completed steps")
                            .popover(isPresented: $isProcessingStatusPresented, arrowEdge: .bottom) {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(completedSteps, id: \.self) { step in
                                        Text("\(step == .transcript ? "Transcript" : step.title) complete")
                                            .font(.caption)
                                    }
                                }
                                .padding(16)
                            }
                        }
                    }
                }
                Spacer()
                Menu {
                    Button("Save PDF…", systemImage: "arrow.down.document") { exportNotes(email: false) }
                    Button("Email PDF…", systemImage: "envelope") { exportNotes(email: true) }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled((meetingSummary == nil && timeline.isEmpty) || model.processingIsActive(meeting.id))
                .help("Export the meeting summary, action items, and notes as a PDF")
            }
            .padding(.bottom, 16)
            Divider()
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Meeting content", selection: $selectedContentTab) {
                        ForEach(MeetingDetailTab.allCases) { tab in
                            Text(tab.title).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    if let status = model.processingStates[meeting.id]?[.transcript], status.isActive {
                        Label("Updating transcript · \(status.displayText)", systemImage: "arrow.clockwise")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if let error = failureMessage(for: .transcript) {
                        Text("Transcript · \(error)")
                            .font(.caption).foregroundStyle(.red)
                    }

                    Group {
                        switch selectedContentTab {
                        case .summary:
                            summaryPanel(segments: segments)
                        case .timeline:
                            timelinePanel(segments: segments)
                        case .transcript:
                            transcriptPanel(segments: segments)
                        case .ask:
                            HybridAskView(model: model, meetingIDs: [meeting.id], title: "Ask about this meeting", historyKey: "meeting:\(meeting.id.uuidString)")
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.top, 16)
            if selectedContentTab != .ask {
                Divider()
                if selectedContentTab == .timeline || selectedContentTab == .transcript {
                    MeetingPlaybackBar(player: player, formattedTime: model.formatted)
                        .padding(.top, 12)
                } else if isPlaybackExpanded {
                    HStack {
                        Spacer()
                        Button("Hide audio controls") {
                            isPlaybackExpanded = false
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                    }
                    .padding(.top, 8)
                    MeetingPlaybackBar(player: player, formattedTime: model.formatted)
                } else {
                    HStack {
                        Spacer()
                        Button {
                            isPlaybackExpanded = true
                        } label: {
                            Label("Show audio controls", systemImage: "play.circle")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Spacer()
                    }
                    .padding(.vertical, 10)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: meeting.combinedURL) { url in
            player.reload(url: url ?? meeting.systemAudioURL ?? meeting.fileURL)
        }
        .onChange(of: meeting.title) { newTitle in
            if !isEditingMeetingTitle { meetingTitle = newTitle }
        }
        .onChange(of: selectedContentTab) { tab in
            if tab == .summary || tab == .ask {
                isPlaybackExpanded = false
            }
        }
        .task(id: timelineSource(segments)) {
            loadTimeline()
            loadSummary()
        }
        .onChange(of: model.processingRevision) { _ in
            loadSummary()
            loadTimeline()
        }
        .task(id: meeting.id) {
            selectedContentTab = model.summary(for: meeting) != nil ? .summary : (model.timeline(for: meeting).isEmpty ? .transcript : .timeline)
            model.completeMissingOutputs(meeting)
        }
        .alert("Could not export notes", isPresented: Binding(get: { notesExportError != nil }, set: { if !$0 { notesExportError = nil } })) {
            Button("OK", role: .cancel) { notesExportError = nil }
        } message: {
            Text(notesExportError ?? "")
        }
        .sheet(isPresented: $isTimelineDebugPresented) {
            timelineDebugOverlay
        }
        .sheet(isPresented: $isSummaryDebugPresented) {
            summaryDebugOverlay
        }
    }

    private func exportNotes(email: Bool) {
        let current = model.meetings.first(where: { $0.id == meeting.id }) ?? meeting
        do {
            let data = try MeetingNotesPDF.data(title: current.title, date: current.date,
                duration: model.formatted(current.duration), summary: model.summary(for: current), notes: model.timeline(for: current))
            let filename = MeetingNotesPDF.filename(title: current.title)
            if email {
                TemporaryNotesExports.cleanup()
                let directory = TemporaryNotesExports.directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let url = directory.appendingPathComponent(filename)
                try data.write(to: url, options: .atomic)
                guard let service = NSSharingService(named: .composeEmail), service.canPerform(withItems: [url]) else {
                    notesExportError = "Email sharing is unavailable. Set up Mail, or save the PDF and attach it in your email app."
                    try? FileManager.default.removeItem(at: directory)
                    return
                }
                service.subject = "Meeting notes: \(current.title)"
                notesEmailService = service
                service.perform(withItems: [url])
            } else {
                let panel = NSSavePanel()
                panel.title = "Save meeting notes"
                panel.allowedContentTypes = [.pdf]
                panel.nameFieldStringValue = filename
                panel.canCreateDirectories = true
                guard panel.runModal() == .OK, let url = panel.url else { return }
                try data.write(to: url, options: .atomic)
            }
        } catch {
            notesExportError = error.localizedDescription
        }
    }

    private func stepIsActive(_ step: MeetingProcessingStep) -> Bool {
        guard let status = model.processingStates[meeting.id]?[step] else { return false }
        return status.isActive
    }

    private func failureMessage(for step: MeetingProcessingStep) -> String? {
        guard let status = model.processingStates[meeting.id]?[step], status.isFailed else { return nil }
        return status.displayText
    }

    private var completedProcessingSteps: [MeetingProcessingStep] {
        MeetingProcessingStep.allCases.filter { step in
            if let status = model.processingStates[meeting.id]?[step] {
                return status == .complete
            }
            switch step {
            case .transcript:
                return (model.meetings.first(where: { $0.id == meeting.id }) ?? meeting).isTranscribed
                    || !model.transcript(for: meeting).isEmpty
            case .summary:
                return model.summary(for: meeting) != nil
            case .timeline:
                return !model.timeline(for: meeting).isEmpty
            case .title:
                return (model.meetings.first(where: { $0.id == meeting.id }) ?? meeting).titleState == .generated
            }
        }
    }

    private func timelinePanel(segments: [TranscriptSegment]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Meeting notes", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                    .font(.headline)
                Spacer()
                if isGeneratingTimeline {
                    ProgressView().controlSize(.small)
                    Text(model.processingStates[meeting.id]?[.timeline]?.displayText ?? "Processing").font(.caption).foregroundStyle(.secondary)
                }
                #if LOCAL_REWIND_DEBUGGING
                Button {
                    isTimelineDebugPresented = true
                } label: {
                    Image(systemName: "ladybug")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Show notes generation debug output")
                #endif
                Button("Regenerate") { model.enqueueProcessing(meeting, from: .timeline) }
                    .controlSize(.small)
                    .disabled(segments.isEmpty || model.processingIsActive(meeting.id))
            }
            if let timelineError {
                Text(timelineError).font(.caption).foregroundStyle(.red)
            }
            if visibleTimeline.isEmpty {
                if timelineError == nil {
                    Text(segments.isEmpty ? "Notes will appear after transcription finishes." : "Creating notes from the transcript…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(visibleTimeline) { item in
                            Button {
                                player.seek(to: item.startTime, playAfterSeeking: true)
                            } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Text("\(model.formatted(item.startTime)) – \(model.formatted(item.endTime))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 92, alignment: .leading)
                                    VStack(alignment: .leading, spacing: 4) {
                                    Text(item.topic)
                                        .font(.caption)
                                        .foregroundStyle(.primary)
                                        .lineLimit(3)
                                    Text(item.summary)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                            .help("Play from \(model.formatted(item.startTime))")
                        }
                        if isGeneratingTimeline {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Taking notes on the rest…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 12)
    }

    private func summaryPanel(segments: [TranscriptSegment]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Meeting summary", systemImage: "text.alignleft")
                    .font(.headline)
                Spacer()
                if isGeneratingSummary {
                    ProgressView().controlSize(.small)
                    Text(model.processingStates[meeting.id]?[.summary]?.displayText ?? "Processing").font(.caption).foregroundStyle(.secondary)
                }
                #if LOCAL_REWIND_DEBUGGING
                Button {
                    isSummaryDebugPresented = true
                } label: {
                    Image(systemName: "ladybug")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Show summary generation debug output")
                #endif
                Button {
                    model.enqueueProcessing(meeting, from: .summary)
                } label: {
                    Label("Regenerate", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(segments.isEmpty || model.processingIsActive(meeting.id))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let summaryError {
                        Text(summaryError).font(.caption).foregroundStyle(.red)
                    }
                    if let meetingSummary {
                        Text(meetingSummary.summary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if !meetingSummary.actionItems.isEmpty {
                            Text("Action items").font(.headline).padding(.top, 6)
                            ForEach(Array(meetingSummary.actionItems.enumerated()), id: \.offset) { _, item in
                                Label(item, systemImage: "checklist")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        } else {
                            Text("No explicit action items were identified.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if summaryError == nil {
                        Text(segments.isEmpty ? "The summary will appear after transcription finishes." : "Generating a summary of the meeting…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.vertical, 12)
    }

    private var summaryDebugOverlay: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Summary generation debug").font(.title3.bold())
                Spacer()
                if let latest = summaryDebugEvents.last {
                    Text("Calls: \(latest.completedCalls)/\(latest.totalCalls)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else if isGeneratingSummary {
                    ProgressView().controlSize(.small)
                    Text("Waiting for model output…").font(.caption).foregroundStyle(.secondary)
                }
                Button("Done") { isSummaryDebugPresented = false }
            }
            if summaryDebugEvents.isEmpty {
                Text(isGeneratingSummary ? "The next completed model call will appear here." : "No summary model calls have been recorded yet.")
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(summaryDebugEvents) { event in
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Call \(event.callNumber) · \(event.completedCalls)/\(event.totalCalls)")
                                    .font(.headline)
                                debugTokenCountRow(event.tokenCounts)
                                debugBlock(title: "System prompt", text: event.systemPrompt)
                                debugBlock(title: "Input", text: event.input)
                                debugBlock(title: "Output", text: event.output)
                            }
                            .padding(12)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(minWidth: 760, minHeight: 520)
    }

    private func loadSummary() {
        meetingSummary = model.summary(for: meeting)
    }

    private func timelineSource(_ segments: [TranscriptSegment]) -> String {
        segments.map { "\($0.id.uuidString):\($0.text)" }.joined(separator: "\n")
    }

    private var timelineDebugOverlay: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Notes generation debug").font(.title3.bold())
                Spacer()
                if let latest = timelineDebugEvents.last {
                    Text("Calls: \(latest.completedCalls)/\(latest.totalCalls)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else if isGeneratingTimeline {
                    ProgressView().controlSize(.small)
                    Text("Waiting for model output…").font(.caption).foregroundStyle(.secondary)
                }
                Button("Done") { isTimelineDebugPresented = false }
            }
            if timelineDebugEvents.isEmpty {
                Text(isGeneratingTimeline ? "The next completed model call will appear here." : "No notes model calls have been recorded yet.")
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(timelineDebugEvents) { event in
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Call \(event.callNumber) · \(event.completedCalls)/\(event.totalCalls)")
                                    .font(.headline)
                                debugTokenCountRow(event.tokenCounts)
                                debugBlock(title: "System prompt", text: event.systemPrompt)
                                debugBlock(title: "Input", text: event.input)
                                debugBlock(title: "Output", text: event.output)
                            }
                            .padding(12)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(minWidth: 760, minHeight: 520)
    }

    private func debugBlock(title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.bold()).foregroundStyle(.secondary)
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(.background, in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private func debugTokenCountRow(_ counts: DebugTokenCounts) -> some View {
        HStack(spacing: 12) {
            Text("Estimated tokens")
                .font(.caption.bold())
            Text("System \(counts.systemPrompt.formatted())")
            Text("Input \(counts.input.formatted())")
            Text("Output \(counts.output.formatted())")
            Spacer(minLength: 4)
            Text("Total \(counts.total.formatted()) / \(model.answeringContextWindow.formatted()) context")
                .fontWeight(.semibold)
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(counts.total > model.answeringContextWindow ? .red : .secondary)
        .padding(.vertical, 3)
    }

    private func loadTimeline() {
        timeline = coalescedTimelineSections(model.timeline(for: meeting))
    }

    private func transcriptPanel(segments: [TranscriptSegment]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Transcript").font(.headline)
                Spacer()
                Button {
                    copyTranscript(segments)
                } label: {
                    Label(transcriptCopied ? "Copied" : "Copy transcript", systemImage: transcriptCopied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(segments.isEmpty)
                .help("Copy the complete transcript to the clipboard")
                if model.transcribingMeetingID == meeting.id {
                    ProgressView().controlSize(.small)
                    Text("Transcribing…").font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    model.transcribe(meeting)
                } label: {
                    Label(segments.isEmpty ? "Generate transcript" : "Regenerate transcript", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.processingIsActive(meeting.id))
                .help(segments.isEmpty ? "Generate a transcript from the meeting audio" : "Replace the existing transcript using the meeting audio")
            }
            if segments.isEmpty {
                Text(model.transcribingMeetingID == meeting.id ? "Preparing transcript…" : "No transcript is available yet.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.top, 16)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(segments) { segment in
                            Button { player.seek(to: segment.startTime, playAfterSeeking: true) } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Text(segment.speaker).font(.caption.bold()).foregroundStyle(segment.speaker == "You" ? .blue : .purple).frame(width: 72, alignment: .leading)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(segment.text).foregroundStyle(.primary)
                                        Text(model.formatted(segment.startTime)).font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .padding(8)
                            }
                            .buttonStyle(.plain)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                            .help("Play from \(model.formatted(segment.startTime))")
                        }
                    }
                    .padding(.vertical, 12)
                }
            }
        }
    }

    private func copyTranscript(_ segments: [TranscriptSegment]) {
        let text = segments.map {
            "[\(model.formatted($0.startTime))] \($0.speaker): \($0.text)"
        }.joined(separator: "\n")
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        transcriptCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            transcriptCopied = false
        }
    }

    private var audioSyncTimingDescription: String {
        let seconds = abs(individualSyncOffsetMilliseconds) / 1_000
        guard seconds > 0 else { return "Your mic voice is in sync" }
        let formattedSeconds = String(format: "%.1f", seconds)
        let unit = seconds == 1 ? "second" : "seconds"
        let position = individualSyncOffsetMilliseconds < 0 ? "behind" : "ahead"
        return "Your mic voice will be \(formattedSeconds) \(unit) \(position)"
    }

    private var syncOffsetSecondsBinding: Binding<Double> {
        Binding(
            get: { individualSyncOffsetMilliseconds / 1_000 },
            set: { individualSyncOffsetMilliseconds = min(max($0 * 1_000, -20_000), 20_000) }
        )
    }

    private var syncSliderPositionBinding: Binding<Double> {
        Binding(
            get: { min(max(individualSyncOffsetMilliseconds / 1_000, -20), 20) + 20 },
            set: { individualSyncOffsetMilliseconds = (min(max($0, 0), 40) - 20) * 1_000 }
        )
    }

    private func saveMeetingTitle() {
        let title = meetingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            meetingTitle = meeting.title
            isEditingMeetingTitle = false
            return
        }
        meetingTitle = title
        model.renameMeeting(meeting.id, title: title)
        isEditingMeetingTitle = false
    }
}

struct MeetingPlaybackBar: View {
    @ObservedObject var player: MeetingAudioPlayer
    let formattedTime: (TimeInterval) -> String

    @ViewBuilder
    var body: some View {
        if #available(macOS 26.0, *) {
            playbackContent
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
        } else {
            playbackContent
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22))
                .overlay {
                    RoundedRectangle(cornerRadius: 22)
                        .strokeBorder(.white.opacity(0.2), lineWidth: 1)
                }
        }
    }

    private var playbackContent: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Button { player.togglePlayback() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .frame(width: 18)
                }
                .buttonStyle(.borderedProminent)
                .disabled(player.errorMessage != nil)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Meeting audio").font(.headline)
                    if let error = player.errorMessage { Text(error).font(.caption).foregroundStyle(.red) }
                    else { Text("\(formattedTime(player.currentTime)) / \(formattedTime(player.duration))").font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
            }
            Slider(value: Binding(get: { player.currentTime }, set: { player.seek(to: $0) }), in: 0...max(player.duration, 0.01))
                .disabled(player.errorMessage != nil)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
    }
}

