import Foundation
import Combine
#if LOCAL_REWIND_PROFILING
import RecorderProfiling
import ProfilerTelemetry
#endif

@MainActor
final class MeetingProcessingService: ObservableObject {
    let database: RecorderDatabase
    let outputDirectory: URL
    var makeProvider: () -> any MeetingAnsweringService
    var providerLabel: () -> String
    var transcribe: @MainActor @Sendable (Meeting) async throws -> Void = { _ in
        throw MeetingAnsweringError.unavailable("Transcription is not configured.")
    }
    var onMeetingChanged: (Meeting) -> Void = { _ in }
    var onIndexingError: (String) -> Void = { _ in }
    var onTranscriptionError: (String) -> Void = { _ in }

    init(database: RecorderDatabase, outputDirectory: URL,
         makeProvider: @escaping () -> any MeetingAnsweringService,
         providerLabel: @escaping () -> String) {
        self.database = database
        self.outputDirectory = outputDirectory
        self.makeProvider = makeProvider
        self.providerLabel = providerLabel
    }

    @discardableResult
    func completeTranscription(_ segments: [TranscriptSegment], for meeting: Meeting,
                               library: MeetingLibraryService, retrieval: MeetingRetrievalService) throws -> Task<Void, Never>? {
        try Task.checkCancellation()
        guard let index = library.meetings.firstIndex(where: { $0.id == meeting.id }) else { throw CancellationError() }
        var updated = library.meetings[index]
        updated.isTranscribed = true
        try library.saveTranscriptSegments(segments, for: meeting.id, meeting: updated)
        guard !segments.isEmpty else { return nil }
        return Task { [weak self] in
            #if LOCAL_REWIND_PROFILING
            let span = RecorderProfiler.shared.begin(kind: "step", label: "Index transcript")
            var outcome = "Complete"
            defer { RecorderProfiler.shared.end(span, outcome: outcome) }
            #endif
            do { try await retrieval.indexTranscript(meeting.id) }
            catch {
                #if LOCAL_REWIND_PROFILING
                outcome = "Failed"
                #endif
                self?.onIndexingError(error.localizedDescription)
            }
        }
    }

    private func transcript(for meeting: Meeting) throws -> [TranscriptSegment] { try database.transcriptSegments(for: meeting.id) }
    private func readMeeting(_ meeting: Meeting, step: MeetingProcessingStep) throws -> Meeting? {
        do { return try database.meeting(id: meeting.id) }
        catch {
            processingStates[meeting.id, default: [:]].recordFailure(error.localizedDescription, at: step)
            onTranscriptionError(error.localizedDescription)
            throw error
        }
    }

    @Published var processingStates: [UUID: [MeetingProcessingStep: MeetingProcessingState]] = [:]
    @Published var processingRevision = 0
    @Published var summaryEvents: [UUID: [SummaryDebugEvent]] = [:]
    @Published var timelineEvents: [UUID: [TimelineDebugEvent]] = [:]
    @Published var liveTimelineSections: [UUID: [MeetingTimelineItem]] = [:]
    private var processingJobs: [(Meeting, [MeetingProcessingStep])] = []
    private var processingGenerationIDs: [UUID: UUID] = [:]
    private var timelineGenerationIDs: [UUID: UUID] = [:]
    private var processingWorker: Task<Void, Never>?
    private var activeProcessing: (id: UUID, task: Task<Void, Never>)?
    private let transcriptionQueue = ModelRequestQueue()
    func timeline(for meeting: Meeting) -> [MeetingTimelineItem] {
        loadOutput([MeetingTimelineItem].self, kind: .timeline, for: meeting) ?? []
    }

    func saveTimeline(_ timeline: [MeetingTimelineItem], for meeting: Meeting) throws {
        try saveOutput(timeline, kind: .timeline, for: meeting)
    }

    func saveTimelineDebugLog(_ events: [TimelineDebugEvent], for meeting: Meeting) {
        guard !Task.isCancelled else { return }
        do { guard try database.meeting(id: meeting.id) != nil else { return } }
        catch { onTranscriptionError(error.localizedDescription); return }
        let url = timelineDebugLogURL(for: meeting)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(events).write(to: url, options: .atomic)
    }

    func summary(for meeting: Meeting) -> MeetingSummary? {
        loadOutput(MeetingSummary.self, kind: .summary, for: meeting)
    }

    func saveSummary(_ summary: MeetingSummary, for meeting: Meeting) throws {
        try saveOutput(summary, kind: .summary, for: meeting)
    }

    private func loadOutput<Value: Decodable>(_ type: Value.Type, kind: RecorderDatabase.MeetingOutput, for meeting: Meeting) -> Value? {
        do {
            guard let data = try database.meetingOutput(kind, for: meeting.id) else { return nil }
            return try JSONDecoder().decode(type, from: data)
        } catch {
            onTranscriptionError(error.localizedDescription)
            return nil
        }
    }

    private func saveOutput<Value: Encodable>(_ value: Value, kind: RecorderDatabase.MeetingOutput, for meeting: Meeting) throws {
        try Task.checkCancellation()
        try database.saveMeetingOutput(JSONEncoder().encode(value), kind: kind, for: meeting.id)
    }

    private func timelineDebugLogURL(for meeting: Meeting) -> URL {
        outputDirectory
            .appendingPathComponent("meeting-\(meeting.id.uuidString)-timeline-debug.json")
    }

    func processingIsActive(_ id: UUID) -> Bool {
        processingStates[id, default: [:]].values.contains {
            $0.isActive
        }
    }

    func completeMissingOutputs(_ meeting: Meeting) {
        guard processingStates[meeting.id] == nil else { return }
        do { guard try !transcript(for: meeting).isEmpty else { return } }
        catch { onTranscriptionError(error.localizedDescription); return }
        enqueueProcessing(meeting, steps: MeetingProcessingStep.missingOutputs(
            hasSummary: summary(for: meeting) != nil,
            hasNotes: !timeline(for: meeting).isEmpty,
            needsTitle: meeting.acceptsGeneratedTitle))
    }

    func enqueueProcessing(_ meeting: Meeting, from step: MeetingProcessingStep) {
        guard (try? readMeeting(meeting, step: step)) != nil else { return }
        if step == .transcript { cancelProcessing(for: meeting) }
        enqueueProcessing(meeting, steps: processingSteps(from: step))
    }

    private func cancelProcessing(for meeting: Meeting) {
        processingJobs.removeAll { $0.0.id == meeting.id }
        if activeProcessing?.id == meeting.id { activeProcessing?.task.cancel() }
        processingGenerationIDs[meeting.id] = UUID()
        processingStates.removeValue(forKey: meeting.id)
        summaryEvents.removeValue(forKey: meeting.id)
        timelineEvents.removeValue(forKey: meeting.id)
        liveTimelineSections.removeValue(forKey: meeting.id)
        timelineGenerationIDs.removeValue(forKey: meeting.id)
        processingRevision += 1
    }

    private func enqueueProcessing(_ meeting: Meeting, steps: [MeetingProcessingStep]) {
        guard !steps.isEmpty, (try? readMeeting(meeting, step: steps[0])) != nil, !processingIsActive(meeting.id) else { return }
        for next in steps {
            processingStates[meeting.id, default: [:]][next] = .queued
        }
        processingGenerationIDs[meeting.id] = UUID()
        processingJobs.append((meeting, steps))
        guard processingWorker == nil else { return }
        processingWorker = Task { [weak self] in
            guard let self else { return }
            while !self.processingJobs.isEmpty {
                let (meeting, steps) = self.processingJobs.removeFirst()
                guard let generationID = self.processingGenerationIDs[meeting.id] else { continue }
                let task = Task { await self.processMeeting(meeting, steps: steps, generationID: generationID) }
                self.activeProcessing = (meeting.id, task)
                await task.value
                self.activeProcessing = nil
            }
            self.processingWorker = nil
        }
    }

    private func processingSteps(from step: MeetingProcessingStep) -> [MeetingProcessingStep] {
        switch step {
        case .transcript: return MeetingProcessingStep.allCases
        case .summary: return [.summary, .title]
        case .timeline: return [.timeline, .title]
        case .title: return [.title]
        }
    }

    private func processMeeting(_ meeting: Meeting, steps: [MeetingProcessingStep], generationID: UUID) async {
        guard processingGenerationIDs[meeting.id] == generationID else { return }
        defer {
            if processingGenerationIDs[meeting.id] == generationID {
                for step in steps where processingStates[meeting.id]?[step]?.isActive == true {
                    processingStates[meeting.id]?.removeValue(forKey: step)
                }
            }
        }
        let service = makeProvider()
        for step in steps {
            guard processingGenerationIDs[meeting.id] == generationID, !Task.isCancelled else { return }
            guard let currentMeeting = try? readMeeting(meeting, step: step) else { return }
            if step == .title {
                guard currentMeeting.acceptsGeneratedTitle == true else {
                    processingStates[meeting.id, default: [:]][step] = currentMeeting.titleState == .generated ? .complete : .skipped
                    continue
                }
                guard summary(for: meeting) != nil,
                      processingStates[meeting.id]?[.summary]?.isFailed != true,
                      processingStates[meeting.id]?[.timeline]?.isFailed != true,
                      processingStates[meeting.id]?[.timeline] == .complete || !timeline(for: meeting).isEmpty else {
                    processingStates[meeting.id, default: [:]][step] = .waitingForSummaryAndNotes
                    continue
                }
            }
            processingStates[meeting.id, default: [:]][step] = .processing
            #if LOCAL_REWIND_PROFILING
            let profileContext = ProfileContext(meetingID: meeting.id,
                meetingLabel: meeting.databaseEntryNumber.map { "Meeting \($0)" } ?? "Meeting",
                step: step.title, provider: providerLabel())
            let profileSpan: UUID? = RecorderProfiler.shared.begin(kind: "step", label: step.title, context: profileContext)
            #endif
            do {
                @MainActor func processStep() async throws {
                    try await ModelRequestQueue.$onStatus.withValue({ [weak self] status in
                        Task { @MainActor in
                            guard let self, self.processingGenerationIDs[meeting.id] == generationID,
                                  self.processingStates[meeting.id]?[step]?.isActive == true else { return }
                            self.processingStates[meeting.id, default: [:]][step] = status
                        }
                    }) {
                        if step == .transcript {
                            try await transcriptionQueue.run {
                                try await self.transcribe(meeting)
                            }
                        } else if step == .title {
                            guard let summary = summary(for: meeting) else {
                                throw MeetingAnsweringError.unavailable("No summary is available for title generation.")
                            }
                            let title = try MeetingTitle.normalized(await service.title(for: summary))
                            // A rename or deletion can happen while the model is running.
                            guard var updated = try database.meeting(id: meeting.id),
                                  updated.acceptsGeneratedTitle else { return }
                            try Task.checkCancellation()
                            updated.title = title
                            updated.titleState = .generated
                            guard database.upsert(updated) else { throw database.databaseError() }
                            onMeetingChanged(updated)
                        } else if step == .summary {
                            try await generateSummary(for: meeting, using: service, generationID: generationID)
                        } else {
                            try await generateTimeline(for: meeting, using: service, generationID: generationID)
                        }
                    }
                }
                #if LOCAL_REWIND_PROFILING
                try await RecorderProfiler.$context.withValue(profileContext, operation: processStep)
                #else
                try await processStep()
                #endif
                guard processingGenerationIDs[meeting.id] == generationID, !Task.isCancelled else {
                    #if LOCAL_REWIND_PROFILING
                    if let profileSpan { RecorderProfiler.shared.end(profileSpan, outcome: "Cancelled") }
                    #endif
                    return
                }
                let storedMeeting: Meeting?
                do { storedMeeting = try readMeeting(meeting, step: step) }
                catch {
                    #if LOCAL_REWIND_PROFILING
                    if let profileSpan { RecorderProfiler.shared.end(profileSpan, outcome: "Failed") }
                    #endif
                    return
                }
                guard let latestMeeting = storedMeeting else {
                    #if LOCAL_REWIND_PROFILING
                    if let profileSpan { RecorderProfiler.shared.end(profileSpan, outcome: "Deleted") }
                    #endif
                    return
                }
                processingStates[meeting.id, default: [:]][step] = step == .title
                    && latestMeeting.titleState != .generated ? .skipped : .complete
                processingRevision += 1
            } catch {
                if Task.isCancelled || processingGenerationIDs[meeting.id] != generationID {
                    #if LOCAL_REWIND_PROFILING
                    if let profileSpan { RecorderProfiler.shared.end(profileSpan, outcome: "Cancelled") }
                    #endif
                    return
                }
                let storedMeeting: Meeting?
                do { storedMeeting = try readMeeting(meeting, step: step) }
                catch {
                    #if LOCAL_REWIND_PROFILING
                    if let profileSpan { RecorderProfiler.shared.end(profileSpan, outcome: "Failed") }
                    #endif
                    return
                }
                guard let latestMeeting = storedMeeting else {
                    #if LOCAL_REWIND_PROFILING
                    if let profileSpan { RecorderProfiler.shared.end(profileSpan, outcome: "Deleted") }
                    #endif
                    return
                }
                if step == .title, latestMeeting.acceptsGeneratedTitle != true {
                    processingStates[meeting.id, default: [:]][step] = .skipped
                } else {
                    processingStates[meeting.id, default: [:]].recordFailure(error.localizedDescription, at: step)
                }
                if step == .transcript { onTranscriptionError(error.localizedDescription) }
                // A summary failure does not prevent timeline generation.
                if step == .transcript {
                    return
                }
            }
            #if LOCAL_REWIND_PROFILING
            if let profileSpan {
                let outcome = processingStates[meeting.id]?[step]?.isFailed == true ? "Failed" : processingStates[meeting.id]?[step]?.displayText ?? "Finished"
                RecorderProfiler.shared.end(profileSpan, outcome: outcome)
            }
            #endif
        }
    }

    private func generationTranscript(for meeting: Meeting) throws -> [MeetingTranscriptItem] {
        let items = try transcript(for: meeting).map {
            MeetingTranscriptItem(startTime: $0.startTime, endTime: $0.endTime, speaker: $0.speaker, text: $0.text)
        }
        guard !items.isEmpty else { throw MeetingAnsweringError.unavailable("No transcript is available for generation.") }
        return items
    }

    private func generateSummary(for meeting: Meeting, using service: any MeetingAnsweringService,
                                 generationID: UUID) async throws {
        let items = try generationTranscript(for: meeting)
        #if LOCAL_REWIND_DEBUGGING
        summaryEvents[meeting.id] = []
        let result = try await service.summary(for: items, onDebugEvent: { [weak self] event in
            Task { @MainActor in
                guard let self, self.processingGenerationIDs[meeting.id] == generationID,
                      (try? self.readMeeting(meeting, step: .summary)) != nil else { return }
                self.summaryEvents[meeting.id, default: []].recordDebugEvent(event)
            }
        })
        #else
        let result = try await service.summary(for: items, onDebugEvent: nil)
        #endif
        try saveSummary(result, for: meeting)
    }

    private func generateTimeline(for meeting: Meeting, using service: any MeetingAnsweringService,
                                  generationID: UUID) async throws {
        let items = try generationTranscript(for: meeting)
        #if LOCAL_REWIND_DEBUGGING
        let collector = TimelineDebugCollector()
        timelineEvents[meeting.id] = []
        defer { saveTimelineDebugLog(collector.snapshot(), for: meeting) }
        #endif
        liveTimelineSections[meeting.id] = []
        let timelineID = UUID()
        timelineGenerationIDs[meeting.id] = timelineID
        #if LOCAL_REWIND_DEBUGGING
        let onDebugEvent: @Sendable (TimelineDebugEvent) -> Void = { [weak self] event in
            collector.append(event)
            Task { @MainActor in
                guard let self, self.processingGenerationIDs[meeting.id] == generationID,
                      self.timelineGenerationIDs[meeting.id] == timelineID,
                      (try? self.readMeeting(meeting, step: .timeline)) != nil else { return }
                self.timelineEvents[meeting.id, default: []].recordDebugEvent(event)
            }
        }
        #else
        let onDebugEvent: (@Sendable (TimelineDebugEvent) -> Void)? = nil
        #endif
        let result = try await service.timeline(for: items, onSectionConfirmed: { [weak self] section in
            Task { @MainActor in
                guard let self, self.timelineGenerationIDs[meeting.id] == timelineID,
                      self.liveTimelineSections[meeting.id] != nil else { return }
                self.liveTimelineSections[meeting.id, default: []].append(section)
            }
        }, onDebugEvent: onDebugEvent)
        try saveTimeline(coalescedTimelineSections(result), for: meeting)
        liveTimelineSections[meeting.id] = coalescedTimelineSections(result)
        timelineGenerationIDs.removeValue(forKey: meeting.id)
    }

    func clearTimeline(for meeting: Meeting) {
        liveTimelineSections.removeValue(forKey: meeting.id)
        timelineGenerationIDs.removeValue(forKey: meeting.id)
        do { try database.clearMeetingOutputs(for: meeting.id) }
        catch { onTranscriptionError(error.localizedDescription) }
        try? FileManager.default.removeItem(at: timelineDebugLogURL(for: meeting))
    }

    func remove(_ meeting: Meeting) {
        processingJobs.removeAll { $0.0.id == meeting.id }
        if activeProcessing?.id == meeting.id { activeProcessing?.task.cancel() }
        processingGenerationIDs.removeValue(forKey: meeting.id)
        processingStates.removeValue(forKey: meeting.id)
        summaryEvents.removeValue(forKey: meeting.id)
        timelineEvents.removeValue(forKey: meeting.id)
        clearTimeline(for: meeting)
    }

    func waitUntilIdle() async {
        await processingWorker?.value
    }
}

private extension Array where Element: Identifiable {
    mutating func recordDebugEvent(_ event: Element) {
        if let index = firstIndex(where: { $0.id == event.id }) {
            self[index] = event
        } else {
            append(event)
        }
    }
}

private final class TimelineDebugCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storedEvents: [TimelineDebugEvent] = []

    func append(_ event: TimelineDebugEvent) {
        lock.lock()
        storedEvents.recordDebugEvent(event)
        lock.unlock()
    }

    func snapshot() -> [TimelineDebugEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storedEvents
    }
}

