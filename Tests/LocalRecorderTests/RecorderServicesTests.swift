import XCTest
import Combine
import SQLite3
@testable import LocalRecorder

final class RecordingFolderTests: XCTestCase {
    @MainActor
    func testRecordingFolderPersistsAndRejectsMissingFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let database = RecorderDatabase(url: folder.appendingPathComponent("test.sqlite3"))
        let library = MeetingLibraryService(database: database, libraryDirectory: folder, userDefaults: defaults)
        XCTAssertEqual(library.recordingsDirectory, library.defaultAudioFolder)
        try library.setAudioFolder(folder)
        let reloaded = MeetingLibraryService(database: database, libraryDirectory: folder, userDefaults: defaults)
        let id = UUID()
        // A security-scoped bookmark can return /private/var for /var.
        let meetingFolder = reloaded.meetingDirectory(for: id)
        XCTAssertEqual(meetingFolder.deletingLastPathComponent().standardizedFileURL.path, folder.standardizedFileURL.path)
        XCTAssertEqual(meetingFolder.lastPathComponent, id.uuidString)
        XCTAssertThrowsError(try reloaded.setAudioFolder(folder.appendingPathComponent("missing")))
        XCTAssertEqual(reloaded.recordingsDirectory.standardizedFileURL.path, folder.standardizedFileURL.path)
        try reloaded.setAudioFolder(nil)
        XCTAssertNil(MeetingLibraryService(database: database, libraryDirectory: folder, userDefaults: defaults).customAudioFolder)
    }
}

private actor TestAnsweringProvider: MeetingAnsweringService {
    nonisolated let availabilityMessage: String? = nil
    nonisolated let contextSize: Int? = nil
    var calls: [String] = []
    let failSummary: Bool
    let holdSummary: Bool
    let holdTitle: Bool
    private var summaryContinuation: CheckedContinuation<Void, Never>?
    private var titleContinuation: CheckedContinuation<Void, Never>?
    init(failSummary: Bool = false, holdSummary: Bool = false, holdTitle: Bool = false) {
        self.failSummary = failSummary
        self.holdSummary = holdSummary
        self.holdTitle = holdTitle
    }
    func waitForSummary() async {
        while !calls.contains("summary") { await Task.yield() }
    }
    func resumeSummary() { summaryContinuation?.resume(); summaryContinuation = nil }
    func waitForTitle() async {
        while !calls.contains("title") { await Task.yield() }
    }
    func resumeTitle() { titleContinuation?.resume(); titleContinuation = nil }
    func tokenCount(for transcript: String) async -> Int? { 1 }
    func summary(for transcript: [MeetingTranscriptItem], onDebugEvent: (@Sendable (SummaryDebugEvent) -> Void)?) async throws -> MeetingSummary {
        calls.append("summary")
        if holdSummary { await withCheckedContinuation { summaryContinuation = $0 } }
        if failSummary { throw MeetingAnsweringError.emptyResponse }
        return MeetingSummary(summary: "A local test summary", actionItems: [])
    }
    func timeline(for transcript: [MeetingTranscriptItem], onSectionConfirmed: (@Sendable (MeetingTimelineItem) -> Void)?, onDebugEvent: (@Sendable (TimelineDebugEvent) -> Void)?) async throws -> [MeetingTimelineItem] {
        calls.append("notes")
        return [MeetingTimelineItem(startTime: 0, endTime: 5, topic: "Launch", summary: "Discuss the launch")]
    }
    func title(for summary: MeetingSummary) async throws -> String {
        calls.append("title")
        if holdTitle { await withCheckedContinuation { titleContinuation = $0 } }
        return "Local Test Meeting"
    }
    func answer(question: String, transcript: String) async throws -> String {
        calls.append("answer")
        return "A local test answer"
    }
}

private actor TestEmbeddingProvider: RetrievalEmbeddingProvider {
    let failEmbedding: Bool
    init(failEmbedding: Bool = false) { self.failEmbedding = failEmbedding }
    var calls: [String] = []
    func prepare(progress: @escaping @Sendable (Progress) -> Void) async throws { calls.append("prepare") }
    func chunks(for segments: [TranscriptSegment]) async throws -> [TranscriptTextChunk] {
        calls.append("chunks")
        return segments.map { TranscriptTextChunk(content: $0.text, startTime: $0.startTime, endTime: $0.endTime) }
    }
    func embed(_ texts: [String]) async throws -> [[Float]] {
        calls.append("embed")
        if failEmbedding { throw MeetingAnsweringError.emptyResponse }
        return texts.map { _ in [1] + Array(repeating: Float(0), count: RetrievalModel.dimensions - 1) }
    }
}

@MainActor
final class RecorderServicesTests: XCTestCase {
    func testDurationFormattingHandlesInvalidAndLargeValues() async throws {
        try await withLibrary { database, root, _ in
            let model = RecorderModel(database: database, libraryDirectory: root, outputDirectory: root,
                                      answeringService: TestAnsweringProvider(), embedder: TestEmbeddingProvider())
            for time in [Double.nan, .infinity, -.infinity, -1, -0.5, 1e300, Double(Int.max)] {
                XCTAssertEqual(model.formatted(time), "--:--")
            }
            XCTAssertEqual(model.formatted(0), "00:00")
            XCTAssertEqual(model.formatted(125.9), "02:05")
            XCTAssertEqual(model.formatted(3_000_000_000), "50000000:00")
            XCTAssertFalse(model.formatted(Double(Int.max).nextDown).contains("--"))
        }
    }

    func testAudioRecordingServiceRoutesCaptureToInjectedOutputDirectory() {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let service = AudioRecordingService(outputDirectory: output)
        let url = service.microphoneURL(started: Date(timeIntervalSince1970: 1_234))
        XCTAssertEqual(url.deletingLastPathComponent().path, output.path)
        XCTAssertEqual(url.pathExtension, "m4a")
    }

    func testRecordingServicePublishesThroughModelAndRejectsStartAfterTermination() async throws {
        try await withLibrary { database, root, _ in
            let model = RecorderModel(database: database, libraryDirectory: root, outputDirectory: root,
                                      answeringService: TestAnsweringProvider(), embedder: TestEmbeddingProvider())
            let service = model.recordingService
            var changes = 0
            let observation = model.objectWillChange.sink { changes += 1 }
            service.recordingError = "Could not start microphone recording."
            XCTAssertGreaterThan(changes, 0)
            model.pauseRecording()
            model.resumeRecording()
            model.stopRecording()
            XCTAssertFalse(model.isRecording)
            XCTAssertFalse(model.isPaused)
            XCTAssertEqual(model.elapsed, 0)
            await model.finishRecordingBeforeTermination()
            model.startRecording()
            XCTAssertFalse(model.isRecording)
            XCTAssertNil(service.recordingSessionID)
            XCTAssertNil(service.recordingStartedAt)
            XCTAssertEqual(service.recordingError, "Could not start microphone recording.")
            withExtendedLifetime(observation) {}
        }
    }

    func testTranscriptionHandoffSavesLatestMeetingAndIndexesNewTranscript() async throws {
        try await withLibrary { database, root, meeting in
            let model = RecorderModel(database: database, libraryDirectory: root, outputDirectory: root,
                                      answeringService: TestAnsweringProvider(), embedder: TestEmbeddingProvider())
            var renamedMeeting = meeting
            renamedMeeting.title = "Renamed during transcription"
            model.libraryService.publishUpdatedMeeting(renamedMeeting)
            try model.processingService.saveSummary(MeetingSummary(summary: "Old summary", actionItems: []), for: meeting)
            try model.processingService.saveTimeline([MeetingTimelineItem(startTime: 0, endTime: 5, topic: "Old notes", summary: "Old notes")], for: meeting)
            try await model.retrievalService.indexTranscript(meeting.id)
            let previousIndex = try database.retrievalChunks(meetingIDs: [meeting.id]).map(\.content)
            XCTAssertEqual(previousIndex, ["You: Discuss the launch"])
            let segments = [TranscriptSegment(id: UUID(), speaker: "You", text: "Updated launch", startTime: 2, endTime: 5)]
            try model.processingService.completeTranscription(segments, for: meeting, library: model.libraryService, retrieval: model.retrievalService)
            XCTAssertEqual(model.transcripts[meeting.id], segments)
            XCTAssertEqual(try database.transcriptSegments(for: meeting.id), segments)
            XCTAssertEqual(try database.meetings().first?.title, "Renamed during transcription")
            XCTAssertEqual(model.meetings.first?.isTranscribed, true)
            XCTAssertNil(model.summary(for: meeting))
            XCTAssertTrue(model.timeline(for: meeting).isEmpty)
            XCTAssertTrue(try database.retrievalChunks(meetingIDs: [meeting.id]).isEmpty)
            XCTAssertTrue(try database.keywordSearch("Discuss", meetingIDs: [meeting.id]).isEmpty)
            let deadline = Date().addingTimeInterval(2)
            while try database.retrievalChunks(meetingIDs: [meeting.id]).isEmpty && Date() < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            XCTAssertEqual(try database.retrievalChunks(meetingIDs: [meeting.id]).first?.content, "You: Updated launch")
        }
    }

    func testTranscriptionIndexingFailureReportsStatusWithoutFailingSavedTranscript() async throws {
        try await withLibrary { database, root, meeting in
            try database.setDoubleSetting(1, for: "retrieval_enabled")
            let model = RecorderModel(database: database, libraryDirectory: root, outputDirectory: root,
                                      answeringService: TestAnsweringProvider(), embedder: TestEmbeddingProvider(failEmbedding: true))
            let reported = expectation(description: "Indexing failure reaches UI status")
            let observation = model.$embeddingStatus.compactMap { $0 }.sink { status in
                XCTAssertTrue(status.hasPrefix("Indexing failed:"))
                reported.fulfill()
            }
            let segments = model.transcript(for: meeting)
            try model.processingService.completeTranscription(segments, for: meeting, library: model.libraryService, retrieval: model.retrievalService)
            await fulfillment(of: [reported], timeout: 2)
            XCTAssertEqual(try database.transcriptSegments(for: meeting.id), segments)
            withExtendedLifetime(observation) {}
        }
    }

    func testFailedTranscriptionSavePreservesLibraryAndDerivedOutputs() async throws {
        try await withLibrary { database, root, meeting in
            let model = RecorderModel(database: database, libraryDirectory: root, outputDirectory: root,
                                      answeringService: TestAnsweringProvider(), embedder: TestEmbeddingProvider())
            let original = model.transcript(for: meeting)
            model.libraryService.cacheTranscriptSegments(original, for: meeting.id)
            try model.processingService.saveSummary(MeetingSummary(summary: "Keep summary", actionItems: []), for: meeting)
            let notes = [MeetingTimelineItem(startTime: 0, endTime: 5, topic: "Keep notes", summary: "Keep notes")]
            try model.processingService.saveTimeline(notes, for: meeting)
            try await model.retrievalService.indexTranscript(meeting.id)
            let originalIndex = try database.retrievalChunks(meetingIDs: [meeting.id]).map(\.id)
            XCTAssertFalse(originalIndex.isEmpty)
            var connection: OpaquePointer?
            XCTAssertEqual(sqlite3_open(root.appendingPathComponent("library.sqlite3").path, &connection), SQLITE_OK)
            defer { sqlite3_close(connection) }
            XCTAssertEqual(sqlite3_exec(connection, "CREATE TRIGGER fail_transcript BEFORE INSERT ON transcript_segments BEGIN SELECT RAISE(ABORT, 'injected failure'); END;", nil, nil, nil), SQLITE_OK)
            let replacement = [TranscriptSegment(id: UUID(), speaker: "You", text: "Replacement", startTime: 0, endTime: 1)]
            model.processingService.transcribe = { [unowned model] meeting in
                try model.processingService.completeTranscription(replacement, for: meeting, library: model.libraryService, retrieval: model.retrievalService)
            }
            model.transcribe(meeting)
            await model.processingService.waitUntilIdle()
            XCTAssertTrue(model.processingStates[meeting.id]?[.transcript]?.isFailed == true)
            XCTAssertEqual(model.transcripts[meeting.id], original)
            XCTAssertEqual(try database.transcriptSegments(for: meeting.id), original)
            XCTAssertEqual(model.summary(for: meeting)?.summary, "Keep summary")
            XCTAssertEqual(model.timeline(for: meeting), notes)
            XCTAssertEqual(try database.retrievalChunks(meetingIDs: [meeting.id]).map(\.id), originalIndex)
            XCTAssertEqual(try database.keywordSearch("Discuss", meetingIDs: [meeting.id]).map(\.id), originalIndex)
        }
    }

    func testFailedRetranscriptionCancelsOutdatedWorkAndPreservesSavedOutputs() async throws {
        try await withLibrary { database, root, meeting in
            let provider = TestAnsweringProvider(holdSummary: true)
            let model = RecorderModel(database: database, libraryDirectory: root, outputDirectory: root,
                                      answeringService: provider, embedder: TestEmbeddingProvider())
            let original = model.transcript(for: meeting)
            let summary = MeetingSummary(summary: "Keep summary", actionItems: [])
            let notes = [MeetingTimelineItem(startTime: 0, endTime: 5, topic: "Keep notes", summary: "Keep notes")]
            try model.processingService.saveSummary(summary, for: meeting)
            try model.processingService.saveTimeline(notes, for: meeting)
            model.enqueueProcessing(meeting, from: .summary)
            await provider.waitForSummary()

            model.transcribe(meeting)
            XCTAssertEqual(model.summary(for: meeting), summary)
            XCTAssertEqual(model.timeline(for: meeting), notes)
            await provider.resumeSummary()
            await model.processingService.waitUntilIdle()

            XCTAssertNotNil(model.transcriptionError)
            XCTAssertTrue(model.processingStates[meeting.id]?[.transcript]?.isFailed == true)
            XCTAssertEqual(model.processingStates[meeting.id]?[.summary], .waitingForTranscript)
            XCTAssertEqual(model.transcript(for: meeting), original)
            XCTAssertEqual(try database.transcriptSegments(for: meeting.id), original)
            XCTAssertEqual(model.summary(for: meeting), summary)
            XCTAssertEqual(model.timeline(for: meeting), notes)
            let calls = await provider.calls
            XCTAssertEqual(calls, ["summary"])
        }
    }

    func testTranscriptionHandoffRejectsDeletedMeetingAndCancellation() async throws {
        try await withLibrary { database, root, meeting in
            let model = RecorderModel(database: database, libraryDirectory: root, outputDirectory: root,
                                      answeringService: TestAnsweringProvider(), embedder: TestEmbeddingProvider())
            let original = model.transcript(for: meeting)
            let task = Task { @MainActor in
                withUnsafeCurrentTask { $0?.cancel() }
                XCTAssertThrowsError(try model.processingService.completeTranscription([], for: meeting, library: model.libraryService, retrieval: model.retrievalService)) {
                    XCTAssertTrue($0 is CancellationError)
                }
            }
            try await task.value
            XCTAssertEqual(try database.transcriptSegments(for: meeting.id), original)
            model.delete(meeting)
            XCTAssertThrowsError(try model.processingService.completeTranscription(original, for: meeting, library: model.libraryService, retrieval: model.retrievalService)) {
                XCTAssertTrue($0 is CancellationError)
            }
            XCTAssertTrue(try database.meetings().isEmpty)
            XCTAssertNil(model.transcripts[meeting.id])
        }
    }

    private func withLibrary(_ test: (RecorderDatabase, URL, Meeting) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = RecorderDatabase(url: root.appendingPathComponent("library.sqlite3"))
        var meeting = Meeting(id: UUID(), title: "Meeting", date: Date(), duration: 5, appName: "Test",
                              fileURL: nil, systemAudioURL: nil, combinedURL: nil)
        meeting = try XCTUnwrap(database.insertRecording(meeting))
        meeting.isTranscribed = true
        try database.saveTranscriptSegments([TranscriptSegment(id: UUID(), speaker: "You", text: "Discuss the launch", startTime: 0, endTime: 5)], for: meeting.id, meeting: meeting)
        try await test(database, root, meeting)
    }

    func testConstructionLoadsStoredLibraryWithoutIndexingOrPreparingProviders() async throws {
        try await withLibrary { database, root, meeting in
            try database.setStringSetting("qwen3-4b", for: "answering_model")
            try database.setDoubleSetting(1, for: "retrieval_enabled")
            let answering = TestAnsweringProvider()
            let embedding = TestEmbeddingProvider()
            let model = RecorderModel(database: database, libraryDirectory: root, outputDirectory: root.appendingPathComponent("outputs"), answeringService: answering, embedder: embedding)
            await Task.yield()
            XCTAssertFalse(model.hasStarted)
            XCTAssertEqual(model.meetings.map(\.id), [meeting.id])
            XCTAssertEqual(try database.meetings().map(\.id), [meeting.id])
            XCTAssertNil(model.qwenDownloadProgress)
            XCTAssertNil(model.embeddingProgress)
            XCTAssertTrue(try database.retrievalChunks(meetingIDs: [meeting.id]).isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("outputs").path))
            let answeringCalls = await answering.calls
            let embeddingCalls = await embedding.calls
            XCTAssertEqual(answeringCalls, [])
            XCTAssertEqual(embeddingCalls, [])
        }
    }

    func testStartupLoadsStoredLibraryAndRunsOnce() async throws {
        try await withLibrary { database, root, meeting in
            try database.deleteMeeting(id: meeting.id)
            let suite = "RecorderServicesTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let model = RecorderModel(database: database, libraryDirectory: root, outputDirectory: root,
                                      answeringService: TestAnsweringProvider(), embedder: TestEmbeddingProvider(), userDefaults: defaults)
            XCTAssertTrue(model.meetings.isEmpty)
            _ = try XCTUnwrap(database.insertRecording(meeting))
            model.start()
            XCTAssertTrue(model.hasStarted)
            model.answeringMLXCacheLimitBytes += 1_024 * 1_024
            XCTAssertEqual(model.meetings.map(\.id), [meeting.id])
            XCTAssertEqual(try database.meetings().map(\.id), [meeting.id])
            try database.deleteMeeting(id: meeting.id)
            model.start()
            XCTAssertTrue(try database.meetings().isEmpty)
        }
    }

    func testStartupResumesUntranscribedRecordingsWithAnySavedAudioTrack() async throws {
        try await withLibrary { database, root, meeting in
            let audio = root.appendingPathComponent("recording.m4a")
            var silentMeeting = meeting
            silentMeeting.fileURL = audio
            try database.saveTranscriptSegments([], for: silentMeeting.id, meeting: silentMeeting)
            let tracks: [(URL?, URL?, URL?)] = [(audio, nil, nil), (nil, audio, nil), (nil, nil, audio)]
            var recordings: [Meeting] = []
            for (microphone, system, combined) in tracks {
                let recording = Meeting(id: UUID(), title: "Meeting", date: Date(), duration: 5, appName: "Test",
                                        fileURL: microphone, systemAudioURL: system, combinedURL: combined)
                recordings.append(try XCTUnwrap(database.insertRecording(recording)))
            }
            let noAudio = try XCTUnwrap(database.insertRecording(Meeting(
                id: UUID(), title: "Meeting", date: Date(), duration: 5, appName: "Test",
                fileURL: nil, systemAudioURL: nil, combinedURL: nil)))
            let provider = TestAnsweringProvider()
            let model = RecorderModel(database: database, libraryDirectory: root, outputDirectory: root,
                                      answeringService: provider, embedder: TestEmbeddingProvider())
            let segments = [TranscriptSegment(id: UUID(), speaker: "You", text: "Recovered launch", startTime: 0, endTime: 5)]
            var transcribedIDs: [UUID] = []
            model.processingService.transcribe = { [unowned model] meeting in
                transcribedIDs.append(meeting.id)
                try model.processingService.completeTranscription(segments, for: meeting, library: model.libraryService, retrieval: model.retrievalService)
            }

            model.start()
            model.start()
            await model.processingService.waitUntilIdle()

            XCTAssertEqual(transcribedIDs.count, recordings.count)
            XCTAssertEqual(Set(transcribedIDs), Set(recordings.map(\.id)))
            for recording in recordings {
                XCTAssertEqual(try database.transcriptSegments(for: recording.id), segments)
                XCTAssertEqual(model.meetings.first(where: { $0.id == recording.id })?.isTranscribed, true)
                XCTAssertNotNil(model.summary(for: recording))
                XCTAssertFalse(model.timeline(for: recording).isEmpty)
                XCTAssertEqual(model.processingStates[recording.id]?[.title], .complete)
            }
            XCTAssertNil(model.processingStates[silentMeeting.id])
            XCTAssertNil(model.processingStates[noAudio.id])
            let calls = await provider.calls
            XCTAssertEqual(calls, Array(repeating: ["summary", "notes", "title"], count: recordings.count).flatMap { $0 })
        }
    }

    func testStartupCompletesMissingOutputsAndLeavesCompletedMeetingsAloneAfterRelaunch() async throws {
        try await withLibrary { database, root, meeting in
            let provider = TestAnsweringProvider()
            let previous = RecorderModel(database: database, libraryDirectory: root, outputDirectory: root,
                                         answeringService: provider, embedder: TestEmbeddingProvider())
            let segments = previous.transcript(for: meeting)
            let savedSummary = MeetingSummary(summary: "Keep this summary", actionItems: [])
            try previous.processingService.saveSummary(savedSummary, for: meeting)

            let model = RecorderModel(database: database, libraryDirectory: root, outputDirectory: root,
                                      answeringService: provider, embedder: TestEmbeddingProvider())
            model.start()
            await model.processingService.waitUntilIdle()

            let calls = await provider.calls
            XCTAssertEqual(calls, ["notes", "title"])
            XCTAssertNil(model.processingStates[meeting.id]?[.transcript])
            XCTAssertEqual(try database.transcriptSegments(for: meeting.id), segments)
            XCTAssertEqual(model.summary(for: meeting), savedSummary)
            let notes = model.timeline(for: meeting)
            XCTAssertFalse(notes.isEmpty)
            XCTAssertEqual(model.meetings.first?.titleState, .generated)

            let relaunched = RecorderModel(database: database, libraryDirectory: root, outputDirectory: root,
                                           answeringService: provider, embedder: TestEmbeddingProvider())
            relaunched.start()
            await relaunched.processingService.waitUntilIdle()
            let subsequentCalls = await provider.calls
            XCTAssertEqual(subsequentCalls, calls)
            XCTAssertNil(relaunched.processingStates[meeting.id])
            XCTAssertEqual(relaunched.summary(for: meeting), savedSummary)
            XCTAssertEqual(relaunched.timeline(for: meeting), notes)
        }
    }

    func testRenameDuringTitleGenerationStaysProtected() async throws {
        try await withLibrary { database, root, meeting in
            let provider = TestAnsweringProvider(holdTitle: true)
            let model = RecorderModel(database: database, libraryDirectory: root, outputDirectory: root,
                                      answeringService: provider, embedder: TestEmbeddingProvider())
            model.completeMissingOutputs(meeting)
            await provider.waitForTitle()
            model.renameMeeting(meeting.id, title: "My own title")
            await provider.resumeTitle()
            await model.processingService.waitUntilIdle()
            XCTAssertEqual(model.meetings.first?.title, "My own title")
            XCTAssertEqual(try database.meetings().first?.titleState, .custom)
            XCTAssertEqual(model.processingStates[meeting.id]?[.title], .skipped)
        }
    }

    func testDeletionDuringTitleGenerationDoesNotRestoreMeetingOrOutputs() async throws {
        try await withLibrary { database, root, meeting in
            let provider = TestAnsweringProvider(holdTitle: true)
            let model = RecorderModel(database: database, libraryDirectory: root, outputDirectory: root,
                                      answeringService: provider, embedder: TestEmbeddingProvider())
            model.completeMissingOutputs(meeting)
            await provider.waitForTitle()
            model.delete(meeting)
            await provider.resumeTitle()
            await model.processingService.waitUntilIdle()
            XCTAssertTrue(try database.meetings().isEmpty)
            XCTAssertTrue(model.meetings.isEmpty)
            XCTAssertNil(model.processingStates[meeting.id])
            XCTAssertNil(model.summary(for: meeting))
            XCTAssertTrue(model.timeline(for: meeting).isEmpty)
        }
    }

    func testModelCompletesMissingOutputsUsingOnlyInjectedLibraryAndProvider() async throws {
        try await withLibrary { database, root, meeting in
            let provider = TestAnsweringProvider()
            let model = RecorderModel(database: database, libraryDirectory: root, outputDirectory: root.appendingPathComponent("outputs"), answeringService: provider, embedder: TestEmbeddingProvider())
            model.completeMissingOutputs(meeting)
            await model.processingService.waitUntilIdle()
            let calls = await provider.calls
            XCTAssertEqual(calls, ["summary", "notes", "title"])
            XCTAssertEqual(model.summary(for: meeting)?.summary, "A local test summary")
            XCTAssertEqual(model.timeline(for: meeting).count, 1)
            XCTAssertEqual(model.meetings.first?.title, "Local Test Meeting")
            XCTAssertEqual(try database.meetings().first?.titleState, .generated)
            XCTAssertEqual(model.processingStates[meeting.id]?[.title], .complete)
            model.completeMissingOutputs(meeting)
            await model.processingService.waitUntilIdle()
            let subsequentCalls = await provider.calls
            XCTAssertEqual(subsequentCalls, calls)
        }
    }

    func testRemovingMeetingClearsDerivedOutputsAndProcessingState() async throws {
        try await withLibrary { database, root, meeting in
            let service = MeetingProcessingService(database: database, outputDirectory: root,
                                                   makeProvider: { TestAnsweringProvider() }, providerLabel: { "test" })
            service.completeMissingOutputs(meeting)
            await service.waitUntilIdle()
            XCTAssertNotNil(service.summary(for: meeting))
            XCTAssertFalse(service.timeline(for: meeting).isEmpty)
            service.remove(meeting)
            XCTAssertNil(service.summary(for: meeting))
            XCTAssertTrue(service.timeline(for: meeting).isEmpty)
            XCTAssertNil(service.processingStates[meeting.id])
        }
    }

    func testRemovingMeetingDuringGenerationCannotRestoreStaleOutputs() async throws {
        try await withLibrary { database, root, meeting in
            let provider = TestAnsweringProvider(holdSummary: true)
            let service = MeetingProcessingService(database: database, outputDirectory: root,
                                                   makeProvider: { provider }, providerLabel: { "test" })
            service.enqueueProcessing(meeting, from: .summary)
            await provider.waitForSummary()
            service.remove(meeting)
            await provider.resumeSummary()
            await service.waitUntilIdle()
            XCTAssertNil(service.summary(for: meeting))
            XCTAssertTrue(service.timeline(for: meeting).isEmpty)
            XCTAssertNil(service.processingStates[meeting.id])
        }
    }

    func testProcessingStopsAndReportsWhenTranscriptReadFails() async throws {
        try await withLibrary { database, root, meeting in
            let provider = TestAnsweringProvider()
            let service = MeetingProcessingService(database: database, outputDirectory: root,
                                                   makeProvider: { provider }, providerLabel: { "test" })
            var reportedError: String?
            service.onTranscriptionError = { reportedError = $0 }
            var connection: OpaquePointer?
            XCTAssertEqual(sqlite3_open(root.appendingPathComponent("library.sqlite3").path, &connection), SQLITE_OK)
            defer { sqlite3_close(connection) }
            XCTAssertEqual(sqlite3_exec(connection, "DROP TABLE transcript_segments;", nil, nil, nil), SQLITE_OK)

            service.completeMissingOutputs(meeting)
            await service.waitUntilIdle()

            XCTAssertNotNil(reportedError)
            XCTAssertNil(service.processingStates[meeting.id])
            let calls = await provider.calls
            XCTAssertTrue(calls.isEmpty)
        }
    }

    func testMeetingReadFailureClearsQueuedNotesAndTitleAndAllowsRetry() async throws {
        try await withLibrary { database, root, meeting in
            var connection: OpaquePointer?
            XCTAssertEqual(sqlite3_open(root.appendingPathComponent("library.sqlite3").path, &connection), SQLITE_OK)
            let handle = try XCTUnwrap(connection)
            defer { sqlite3_close(handle) }

            let provider = TestAnsweringProvider()
            let service = MeetingProcessingService(database: database, outputDirectory: root,
                                                   makeProvider: {
                XCTAssertEqual(sqlite3_exec(handle, "ALTER TABLE meetings RENAME COLUMN title TO broken_title;",
                                            nil, nil, nil), SQLITE_OK)
                return provider
            }, providerLabel: { "test" })
            service.completeMissingOutputs(meeting)
            await service.waitUntilIdle()

            XCTAssertTrue(service.processingStates[meeting.id]?[.summary]?.isFailed == true)
            XCTAssertNil(service.processingStates[meeting.id]?[.timeline])
            XCTAssertNil(service.processingStates[meeting.id]?[.title])
            XCTAssertFalse(service.processingIsActive(meeting.id))

            XCTAssertEqual(sqlite3_exec(handle, "ALTER TABLE meetings RENAME COLUMN broken_title TO title;",
                                        nil, nil, nil), SQLITE_OK)
            service.makeProvider = { provider }
            service.enqueueProcessing(meeting, from: .summary)
            await service.waitUntilIdle()
            let calls = await provider.calls
            XCTAssertEqual(calls, ["summary"])
            XCTAssertEqual(service.processingStates[meeting.id]?[.summary], .complete)
        }
    }

    func testSummaryRegenerationDoesNotGenerateMissingNotes() async throws {
        try await withLibrary { database, root, meeting in
            let provider = TestAnsweringProvider()
            let service = MeetingProcessingService(database: database, outputDirectory: root, makeProvider: { provider }, providerLabel: { "test" })
            service.enqueueProcessing(meeting, from: .summary)
            await service.waitUntilIdle()
            let calls = await provider.calls
            XCTAssertEqual(calls, ["summary"])
            XCTAssertEqual(service.processingStates[meeting.id]?[.title], .waitingForSummaryAndNotes)
            XCTAssertTrue(service.timeline(for: meeting).isEmpty)
        }
    }

    func testSummaryFailureStillGeneratesNotes() async throws {
        try await withLibrary { database, root, meeting in
            let provider = TestAnsweringProvider(failSummary: true)
            let service = MeetingProcessingService(database: database, outputDirectory: root, makeProvider: { provider }, providerLabel: { "test" })
            service.completeMissingOutputs(meeting)
            await service.waitUntilIdle()
            let calls = await provider.calls
            XCTAssertEqual(calls, ["summary", "notes"])
            XCTAssertTrue(service.processingStates[meeting.id]?[.summary]?.isFailed == true)
            XCTAssertEqual(service.processingStates[meeting.id]?[.timeline], .complete)
            XCTAssertEqual(service.processingStates[meeting.id]?[.title], .waitingForSummaryAndNotes)
        }
    }

    func testRetrievalUsesInjectedEmbedderAndPersistsSearchableIndex() async throws {
        try await withLibrary { database, root, meeting in
            try database.setDoubleSetting(1, for: "retrieval_enabled")
            let provider = TestEmbeddingProvider()
            let model = RecorderModel(database: database, libraryDirectory: root, outputDirectory: root, answeringService: TestAnsweringProvider(), embedder: provider)
            try await model.retrievalService.indexTranscript(meeting.id)
            let hits = try await model.hybridSearch("launch", meetingIDs: [meeting.id])
            XCTAssertEqual(hits.count, 1)
            XCTAssertEqual(hits.first?.meetingID, meeting.id)
            XCTAssertEqual(hits.first?.embedding.first, 1)
            try await model.retrievalService.indexTranscript(meeting.id)
            let calls = await provider.calls
            XCTAssertEqual(calls, ["chunks", "embed", "embed"])
        }
    }

    func testKeywordRetrievalNeedsNoEmbeddingProvider() async throws {
        try await withLibrary { database, _, meeting in
            let provider = TestEmbeddingProvider()
            let service = MeetingRetrievalService(database: database, embedder: provider)
            try await service.indexTranscript(meeting.id)
            let hits = try await service.hybridSearch("launch", meetingIDs: [meeting.id])
            XCTAssertEqual(hits.first?.meetingID, meeting.id)
            let calls = await provider.calls
            XCTAssertEqual(calls, [])
        }
    }
}
