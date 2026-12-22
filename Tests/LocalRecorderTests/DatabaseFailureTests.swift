import Foundation
import SQLite3
import XCTest
@testable import LocalRecorder

final class DatabaseFailureTests: XCTestCase {
    @MainActor
    func testAdvancedAssistantDefaultsPersistForVisibleControls() throws {
        try withStore { url, _ in
            let folder = url.deletingLastPathComponent()
            let database = RecorderDatabase(url: url)
            let model = RecorderModel(database: database, libraryDirectory: folder, outputDirectory: folder)
            XCTAssertEqual(model.answeringContextWindow, 4_096)
            XCTAssertEqual(model.answeringKVCacheSize, 4_096)
            model.answeringModel = .apple
            model.answeringTimelineBatchSize = 1
            model.answeringQuestionChunkTokenSize = 1000
            model.answeringContextWindow = 8_192
            model.answeringKVCacheSize = 8_192
            model.answeringMLXCacheLimitBytes = 64 * 1024 * 1024
            model.restoreAdvancedAssistantDefaults()
            XCTAssertEqual(model.answeringTimelineBatchSize, MeetingModelConfiguration.defaultTimelineBatchSize)
            XCTAssertEqual(model.answeringQuestionChunkTokenSize, MeetingModelConfiguration.defaultQuestionChunkTokenSize)
            XCTAssertEqual(model.answeringContextWindow, 8_192)
            model.answeringModel = .qwen3_4b
            model.restoreAdvancedAssistantDefaults()
            let saved = RecorderModel(database: database, libraryDirectory: folder, outputDirectory: folder)
            XCTAssertEqual(saved.answeringModel, .qwen3_4b)
            XCTAssertEqual(saved.answeringContextWindow, MeetingModelConfiguration.defaultContextWindow)
            XCTAssertEqual(saved.answeringKVCacheSize, MeetingModelConfiguration.defaultKVCacheSize)
            XCTAssertEqual(saved.answeringMLXCacheLimitBytes, MeetingModelConfiguration.defaultMLXCacheLimitBytes)
            XCTAssertEqual(saved.answeringTimelineBatchSize, MeetingModelConfiguration.defaultTimelineBatchSize)
            XCTAssertEqual(saved.answeringQuestionChunkTokenSize, MeetingModelConfiguration.defaultQuestionChunkTokenSize)
        }
    }

    @MainActor
    func testIgnoredMicrophoneAppsPersistAndCanBeRemoved() throws {
        try withStore { url, _ in
            @MainActor func reopen() -> MeetingDetectionService {
                let service = MeetingDetectionService(database: RecorderDatabase(url: url), userDefaults: .standard)
                service.loadIgnoredMicrophoneApps()
                return service
            }
            let service = reopen()
            service.setMicrophoneIgnored(true, bundleID: "example.dictation")
            service.setMicrophoneIgnored(true, bundleID: "example.music")
            let reloaded = reopen()
            XCTAssertEqual(reloaded.ignoredMicrophoneApps, ["example.dictation", "example.music"])
            reloaded.setMicrophoneIgnored(false, bundleID: "example.music")
            XCTAssertEqual(reopen().ignoredMicrophoneApps, ["example.dictation"])
        }
    }

    private func withStore(_ body: (URL, OpaquePointer) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("test.sqlite3")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        let handle = try XCTUnwrap(connection)
        defer { sqlite3_close(handle) }
        try body(url, handle)
    }

    private func execute(_ sql: String, on handle: OpaquePointer) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "DatabaseFailureTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
        }
    }

    private func integer(_ sql: String, on handle: OpaquePointer) throws -> Int32 {
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(handle, sql, -1, &statement, nil), SQLITE_OK)
        let prepared = try XCTUnwrap(statement)
        defer { sqlite3_finalize(prepared) }
        XCTAssertEqual(sqlite3_step(prepared), SQLITE_ROW)
        return sqlite3_column_int(prepared, 0)
    }

    @MainActor
    func testRejectedRecordingCanBeRecoveredAfterRelaunch() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let databaseURL = folder.appendingPathComponent("test.sqlite3")
        let database = RecorderDatabase(url: databaseURL)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseURL.path, &connection), SQLITE_OK)
        let handle = try XCTUnwrap(connection)
        defer { sqlite3_close(handle) }
        try execute("""
            CREATE TRIGGER reject_recording BEFORE INSERT ON meetings
            BEGIN SELECT RAISE(ABORT, 'injected failure'); END;
            """, on: handle)

        let audio = AudioRecordingService(outputDirectory: folder)
        let library = MeetingLibraryService(database: database, libraryDirectory: folder)
        let recovery = folder.appendingPathComponent("Recovery")
        let service = RecordingLifecycleService(audioService: audio, libraryService: library, recoveryDirectory: recovery)
        XCTAssertNil(service.recoveryError)
        let audioURL = folder.appendingPathComponent("microphone.m4a")
        let audioBytes = Data([1, 2, 3])
        try audioBytes.write(to: audioURL)
        let meeting = Meeting(id: UUID(), title: "Meeting", date: Date(), duration: 42, appName: "Test",
                              fileURL: audioURL, microphonePlacement: 0.25)
        let saved = await service.addRecordingToLibrary(meeting, in: folder)
        XCTAssertFalse(saved)
        XCTAssertEqual(service.unsavedRecordings, [meeting])
        XCTAssertTrue(library.meetings.isEmpty)

        let reopenedLibrary = MeetingLibraryService(database: RecorderDatabase(url: databaseURL), libraryDirectory: folder)
        reopenedLibrary.loadStoredMeetings()
        let reopened = RecordingLifecycleService(audioService: audio, libraryService: reopenedLibrary, recoveryDirectory: recovery)
        XCTAssertNil(reopened.recoveryError)
        XCTAssertEqual(reopened.unsavedRecordings, [meeting])
        try execute("DROP TRIGGER reject_recording;", on: handle)
        let processed = expectation(description: "Recovered recording queued for transcription")
        reopened.onRecordingSaved = { savedMeeting in
            XCTAssertEqual(savedMeeting.id, meeting.id)
            processed.fulfill()
        }
        reopened.retryAddingRecording(meeting.id)
        reopened.retryAddingRecording(meeting.id)
        await fulfillment(of: [processed], timeout: 2)

        XCTAssertTrue(reopened.unsavedRecordings.isEmpty)
        XCTAssertEqual(reopenedLibrary.meetings.map(\.id), [meeting.id])
        XCTAssertEqual(reopenedLibrary.meetings.first?.fileURL, audioURL)
        XCTAssertEqual(reopenedLibrary.meetings.first?.microphonePlacement, 0.25)
        XCTAssertEqual(try Data(contentsOf: audioURL), audioBytes)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: recovery.path).isEmpty)
    }

    func testInitialSchemaContainsOnlyCurrentTablesAndReopensStoredFields() throws {
        try withStore { url, handle in
            let database = RecorderDatabase(url: url)
            XCTAssertNil(database.initializationError)
            XCTAssertEqual(try integer("PRAGMA user_version;", on: handle), 11)
            XCTAssertEqual(try integer("""
                SELECT COUNT(*) FROM sqlite_master AS schema, pragma_table_info(schema.name) AS columns
                WHERE schema.type = 'table' AND columns.name IN ('created_at', 'updated_at')
                  AND NOT (schema.name = 'projects' AND columns.name = 'created_at');
                """, on: handle), 0)
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(handle, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT GLOB 'retrieval_fts_*' AND name NOT GLOB 'sqlite_*';", -1, &statement, nil), SQLITE_OK)
            let prepared = try XCTUnwrap(statement)
            defer { sqlite3_finalize(prepared) }
            var tables: Set<String> = []
            while sqlite3_step(prepared) == SQLITE_ROW {
                tables.insert(String(cString: sqlite3_column_text(prepared, 0)))
            }
            XCTAssertEqual(tables, ["settings", "meetings", "projects", "project_meetings", "calendar_meeting_flags",
                                    "transcript_segments", "retrieval_chunks", "retrieval_fts", "ask_history", "meeting_outputs"])

            var meeting = Meeting(id: UUID(), title: "Custom title", date: Date(timeIntervalSince1970: 1234),
                                  duration: 30, appName: "Test", fileURL: url.appendingPathExtension("microphone.m4a"),
                                  systemAudioURL: url.appendingPathExtension("system.m4a"),
                                  combinedURL: url.appendingPathExtension("combined.m4a"), isTranscribed: true,
                                  syncOffsetMilliseconds: -100, titleState: .custom, microphonePlacement: -2, systemPlacement: 5)
            XCTAssertTrue(database.upsert(meeting))
            meeting.databaseEntryNumber = 1
            // Nullable extra columns must not prevent an existing development library from opening.
            try execute("ALTER TABLE meetings ADD COLUMN unused_path TEXT;", on: handle)
            let reopened = RecorderDatabase(url: url)
            XCTAssertNil(reopened.initializationError)
            XCTAssertEqual(try reopened.meetings(), [meeting])
            XCTAssertEqual(try reopened.meeting(id: meeting.id), meeting)
            XCTAssertNil(try reopened.meeting(id: UUID()))
            meeting.title = "Updated title"
            XCTAssertTrue(reopened.upsert(meeting))
            XCTAssertEqual(try database.meetings(), [meeting])
        }
    }

    func testRemovingProjectMeetingPrunesOnlyItsSingleMeetingAnswers() throws {
        try withStore { url, _ in
            let database = RecorderDatabase(url: url)
            let meeting = Meeting(id: UUID(), title: "Meeting", date: Date(), duration: 30, appName: "Test")
            let other = Meeting(id: UUID(), title: "Other", date: Date(), duration: 30, appName: "Test")
            let source = RecorderProject(name: "Source")
            let destination = RecorderProject(name: "Destination")
            XCTAssertTrue(database.upsert(meeting))
            XCTAssertTrue(database.upsert(other))
            try database.upsert(source)
            try database.upsert(destination)
            try database.addMeeting(meeting.id, to: source.id)
            try database.addMeeting(other.id, to: source.id)

            let citation = AskCitation(meetingID: meeting.id, startTime: 0)
            let otherCitation = AskCitation(meetingID: other.id, startTime: 0)
            let single = IndependentQuestion(id: UUID(), question: "Single", answer: "Answer", citations: [citation, citation], isLoading: false)
            let mixed = IndependentQuestion(id: UUID(), question: "Mixed", answer: "Answer", citations: [citation, otherCitation], isLoading: false)
            let unrelated = IndependentQuestion(id: UUID(), question: "Unrelated", answer: "Answer", citations: [otherCitation], isLoading: false)
            let legacy = IndependentQuestion(id: UUID(), question: "Legacy", answer: "Answer", isLoading: false)
            let kept = [mixed, unrelated, legacy]
            let all = [single] + kept
            let payload = String(decoding: try JSONEncoder().encode(all), as: UTF8.self)
            let sourceKey = "project:\(source.id.uuidString)"
            let destinationKey = "project:\(destination.id.uuidString)"
            func savedIDs(_ key: String) throws -> [UUID] {
                let payload = try XCTUnwrap(database.askHistory(for: key))
                return try JSONDecoder().decode([IndependentQuestion].self, from: Data(payload.utf8)).map(\.id)
            }

            try database.saveAskHistory(payload, for: sourceKey)
            try database.saveAskHistory(payload, for: destinationKey)
            try database.addMeeting(meeting.id, to: source.id)
            XCTAssertEqual(try savedIDs(sourceKey), all.map(\.id))
            XCTAssertThrowsError(try database.deleteMeeting(id: meeting.id) { throw CocoaError(.fileWriteNoPermission) })
            XCTAssertEqual(try savedIDs(sourceKey), all.map(\.id))

            try database.addMeeting(meeting.id, to: destination.id)
            XCTAssertEqual(try savedIDs(sourceKey), kept.map(\.id))
            XCTAssertEqual(try savedIDs(destinationKey), all.map(\.id))
            try database.removeMeetingFromProjects(meeting.id)
            XCTAssertEqual(try savedIDs(destinationKey), kept.map(\.id))

            try database.addMeeting(meeting.id, to: source.id)
            try database.saveAskHistory(payload, for: sourceKey)
            try database.deleteMeeting(id: meeting.id)
            XCTAssertEqual(try savedIDs(sourceKey), kept.map(\.id))
        }
    }

    func testMeetingOutputsPersistAndFollowMeetingDeletion() throws {
        try withStore { url, _ in
            let database = RecorderDatabase(url: url)
            XCTAssertNil(database.initializationError)
            let meeting = Meeting(id: UUID(), title: "Test", date: Date(), duration: 30, appName: "Test")
            XCTAssertTrue(database.upsert(meeting))

            let summary = Data(#"{"summary":"Recap","actionItems":[]}"#.utf8)
            let notes = Data("[]".utf8)
            try database.saveMeetingOutput(summary, kind: .summary, for: meeting.id)
            try database.saveMeetingOutput(notes, kind: .timeline, for: meeting.id)

            let reopened = RecorderDatabase(url: url)
            XCTAssertNil(reopened.initializationError)
            XCTAssertEqual(try reopened.meetingOutput(.summary, for: meeting.id), summary)
            XCTAssertEqual(try reopened.meetingOutput(.timeline, for: meeting.id), notes)
            try reopened.clearMeetingOutputs(for: meeting.id)
            XCTAssertNil(try reopened.meetingOutput(.summary, for: meeting.id))
            try reopened.saveMeetingOutput(notes, kind: .timeline, for: meeting.id)
            try reopened.deleteMeeting(id: meeting.id)
            XCTAssertNil(try reopened.meetingOutput(.timeline, for: meeting.id))
        }
    }

    func testVersionTenWithoutMeetingOutputsIsRejectedWithoutChangingStore() throws {
        try withStore { url, handle in
            XCTAssertNil(RecorderDatabase(url: url).initializationError)
            try execute("DROP TABLE meeting_outputs;", on: handle)
            let original = try Data(contentsOf: url)

            let database = RecorderDatabase(url: url)
            let error = try XCTUnwrap(database.initializationError as NSError?)
            XCTAssertEqual(error.code, Int(SQLITE_SCHEMA))
            XCTAssertTrue(error.localizedDescription.contains("meeting_outputs"))
            XCTAssertThrowsError(try database.setStringSetting("value", for: "key"))
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
    }

    func testNumericSettingsUseStringStorage() throws {
        try withStore { url, _ in
            let database = RecorderDatabase(url: url)
            XCTAssertNil(try database.doubleSetting(for: "number"))
            try database.setDoubleSetting(-12.5, for: "number")
            XCTAssertEqual(try database.stringSetting(for: "number"), "-12.5")
            try database.setStringSetting("42.25", for: "number")
            XCTAssertEqual(try database.doubleSetting(for: "number"), 42.25)
            try database.setStringSetting("invalid", for: "number")
            XCTAssertNil(try database.doubleSetting(for: "number"))
        }
    }

    @MainActor
    func testRejectedDockSettingRestoresValueAndCanRetry() throws {
        try withStore { url, handle in
            let database = RecorderDatabase(url: url)
            let folder = url.deletingLastPathComponent()
            try database.setDoubleSetting(0, for: "show_dock_icon")
            let model = RecorderModel(database: database, libraryDirectory: folder, outputDirectory: folder)
            try execute("""
                CREATE TRIGGER reject_setting BEFORE INSERT ON settings
                BEGIN SELECT RAISE(ABORT, 'injected failure'); END;
                """, on: handle)

            model.showDockIcon = true

            XCTAssertFalse(model.showDockIcon)
            XCTAssertEqual(try database.doubleSetting(for: "show_dock_icon"), 0)
            XCTAssertTrue(try XCTUnwrap(model.transcriptionError).contains("injected failure"))

            try execute("DROP TRIGGER reject_setting;", on: handle)
            model.showDockIcon = true
            XCTAssertTrue(model.showDockIcon)
            XCTAssertEqual(try database.doubleSetting(for: "show_dock_icon"), 1)
        }
    }

    func testFailedReadsThrowInsteadOfReturningEmptyResults() throws {
        try withStore { url, handle in
            let database = RecorderDatabase(url: url)
            XCTAssertTrue(try database.meetings().isEmpty)
            try execute("DROP TABLE meetings;", on: handle)
            XCTAssertThrowsError(try database.meeting(id: UUID()))
            XCTAssertThrowsError(try database.meetings())
        }
    }

    func testRetrievalQueriesShareDecodingAndRejectInvalidEmbeddings() throws {
        try withStore { url, handle in
            let database = RecorderDatabase(url: url)
            let meeting = Meeting(id: UUID(), title: "Test", date: Date(), duration: 3, appName: "Meeting", fileURL: nil, systemAudioURL: nil, combinedURL: nil)
            XCTAssertTrue(database.upsert(meeting))
            let chunk = RetrievalChunk(id: UUID(), meetingID: meeting.id, content: "Test content", startTime: 1, endTime: 3, embedding: (0..<384).map { Float($0) / 384 })
            try database.replaceRetrievalChunks([chunk], for: meeting.id, revision: "test")
            for decoded in [try database.retrievalChunks(meetingIDs: [meeting.id]).first, try database.retrievalChunksByIDs([chunk.id]).first] {
                let decoded = try XCTUnwrap(decoded)
                XCTAssertEqual(decoded.id, chunk.id)
                XCTAssertEqual(decoded.meetingID, chunk.meetingID)
                XCTAssertEqual(decoded.content, chunk.content)
                XCTAssertEqual(decoded.startTime, chunk.startTime)
                XCTAssertEqual(decoded.endTime, chunk.endTime)
                XCTAssertEqual(decoded.embedding, chunk.embedding)
            }
            try execute("UPDATE retrieval_chunks SET embedding = X'00000000';", on: handle)
            XCTAssertTrue(try database.retrievalChunks(meetingIDs: [meeting.id]).isEmpty)
            XCTAssertNil(try database.retrievalChunksByIDs([chunk.id]).first)
        }
    }

    func testFailedInitializationRollsBackSchemaAndVersionAndCanRetry() throws {
        try withStore { url, handle in
            try execute("CREATE VIEW projects AS SELECT 1;", on: handle)
            let failed = RecorderDatabase(url: url)
            XCTAssertNotNil(failed.initializationError)
            XCTAssertThrowsError(try failed.setStringSetting("value", for: "key"))
            XCTAssertEqual(try integer("PRAGMA user_version;", on: handle), 0)
            XCTAssertEqual(try integer("SELECT COUNT(*) FROM sqlite_master WHERE name IN ('settings', 'meetings');", on: handle), 0)
            try execute("DROP VIEW projects;", on: handle)
            XCTAssertNil(RecorderDatabase(url: url).initializationError)
            XCTAssertEqual(try integer("PRAGMA user_version;", on: handle), 11)
        }
    }

    func testExistingVersion10AcceptsWritesWithoutMigration() throws {
        try withStore { url, handle in
            XCTAssertNil(RecorderDatabase(url: url).initializationError)
            try execute("""
                ALTER TABLE settings ADD COLUMN updated_at REAL NOT NULL;
                ALTER TABLE meetings ADD COLUMN created_at REAL NOT NULL;
                ALTER TABLE meetings ADD COLUMN updated_at REAL NOT NULL;
                ALTER TABLE projects ADD COLUMN updated_at REAL NOT NULL;
                ALTER TABLE project_meetings ADD COLUMN created_at REAL NOT NULL;
                ALTER TABLE ask_history ADD COLUMN updated_at REAL NOT NULL;
                INSERT INTO settings VALUES ('existing', 'before', 123);
                PRAGMA user_version = 10;
                """, on: handle)
            let database = RecorderDatabase(url: url)
            XCTAssertNil(database.initializationError)
            XCTAssertEqual(try database.stringSetting(for: "existing"), "before")
            try database.setStringSetting("after", for: "existing")
            try database.setStringSetting("value", for: "new")
            try database.saveAskHistory("payload", for: "scope")
            let meeting = Meeting(id: UUID(), title: "Meeting", date: Date(), duration: 1, appName: "Test")
            XCTAssertTrue(database.upsert(meeting))
            let project = RecorderProject(name: "Project")
            try database.upsert(project)
            try database.addMeeting(meeting.id, to: project.id)

            XCTAssertEqual(try database.stringSetting(for: "existing"), "after")
            XCTAssertEqual(try database.stringSetting(for: "new"), "value")
            XCTAssertEqual(try database.askHistory(for: "scope"), "payload")
            XCTAssertEqual(try database.meeting(id: meeting.id)?.title, "Meeting")
            XCTAssertEqual(try database.projects().map(\.id), [project.id])
            XCTAssertEqual(try database.projectMeetingIDs()[project.id], Set([meeting.id]))
            XCTAssertEqual(try integer("SELECT updated_at FROM settings WHERE key = 'existing';", on: handle), 123)
            XCTAssertEqual(try integer("PRAGMA user_version;", on: handle), 10)
        }
    }

    func testUnsupportedSchemaVersionsLeaveStoredDataUntouched() throws {
        for version in [9, 12] {
            try withStore { url, handle in
                try execute("CREATE TABLE untouched (value INTEGER); INSERT INTO untouched VALUES (42); PRAGMA user_version = \(version);", on: handle)
                let database = RecorderDatabase(url: url)
                XCTAssertNotNil(database.initializationError)
                XCTAssertThrowsError(try database.setStringSetting("value", for: "key"))
                XCTAssertEqual(try integer("PRAGMA user_version;", on: handle), Int32(version))
                XCTAssertEqual(try integer("SELECT value FROM untouched;", on: handle), 42)
            }
        }
    }

    func testRejectedWritesThrowAndProjectReassignmentPreservesMembership() throws {
        try withStore { url, handle in
            let database = RecorderDatabase(url: url)
            XCTAssertNil(database.initializationError)
            let meeting = Meeting(id: UUID(), title: "Original", date: Date(), duration: 1, appName: "Meeting", fileURL: nil, systemAudioURL: nil, combinedURL: nil)
            XCTAssertTrue(database.upsert(meeting))
            let project = RecorderProject(name: "Original project")
            try database.upsert(project)
            try database.addMeeting(meeting.id, to: project.id)
            try database.setStringSetting("original", for: "key")
            try execute("""
                CREATE TRIGGER reject_setting BEFORE UPDATE ON settings BEGIN SELECT RAISE(ABORT, 'injected failure'); END;
                CREATE TRIGGER reject_project BEFORE UPDATE ON projects BEGIN SELECT RAISE(ABORT, 'injected failure'); END;
                CREATE TRIGGER reject_meeting BEFORE UPDATE ON meetings BEGIN SELECT RAISE(ABORT, 'injected failure'); END;
                """, on: handle)
            XCTAssertThrowsError(try database.setStringSetting("changed", for: "key"))
            XCTAssertThrowsError(try database.setDoubleSetting(2, for: "key"))
            var renamed = project
            renamed.name = "Changed"
            XCTAssertThrowsError(try database.upsert(renamed))
            var updated = meeting
            updated.title = "Changed"
            XCTAssertFalse(database.upsert(updated))
            XCTAssertEqual(try database.meetings().count, 1)
            XCTAssertThrowsError(try database.addMeeting(meeting.id, to: UUID()))
            XCTAssertEqual(try database.projectMeetingIDs()[project.id], [meeting.id])
            XCTAssertEqual(try database.stringSetting(for: "key"), "original")
            XCTAssertEqual(try database.projects().first?.name, project.name)
            XCTAssertEqual(try RecorderDatabase(url: url).meetings().first?.title, meeting.title)
        }
    }

    func testFailedMeetingDeleteAndTranscriptMetadataUpdatePreserveData() throws {
        try withStore { url, handle in
            let database = RecorderDatabase(url: url)
            let meeting = Meeting(id: UUID(), title: "Original", date: Date(), duration: 1, appName: "Meeting", fileURL: nil, systemAudioURL: nil, combinedURL: nil)
            XCTAssertTrue(database.upsert(meeting))
            let segment = TranscriptSegment(id: UUID(), speaker: "You", text: "Original", startTime: 0, endTime: 1)
            try database.saveTranscriptSegments([segment], for: meeting.id)
            try execute("""
                CREATE TRIGGER reject_delete BEFORE DELETE ON meetings BEGIN SELECT RAISE(ABORT, 'injected failure'); END;
                CREATE TRIGGER reject_transcript BEFORE INSERT ON transcript_segments BEGIN SELECT RAISE(ABORT, 'injected failure'); END;
                """, on: handle)
            XCTAssertThrowsError(try database.deleteMeeting(id: meeting.id))
            var updated = meeting
            updated.title = "Changed"
            XCTAssertThrowsError(try database.saveTranscriptSegments([segment], for: meeting.id, meeting: updated))
            XCTAssertEqual(try database.meetings().first?.title, "Original")
            XCTAssertEqual(try database.transcriptSegments(for: meeting.id).map(\.text), ["Original"])
        }
    }
    @MainActor
    func testLibraryDeletionRestoresFilesWhenCommitIsLocked() throws {
        try withStore { url, handle in
            let database = RecorderDatabase(url: url)
            let audio = url.deletingLastPathComponent().appendingPathComponent("audio.m4a")
            try Data([1, 2, 3]).write(to: audio)
            let meeting = Meeting(id: UUID(), title: "Original", date: Date(), duration: 1,
                                  appName: "Meeting", fileURL: audio, systemAudioURL: nil,
                                  combinedURL: nil)
            XCTAssertTrue(database.upsert(meeting))
            let project = RecorderProject(name: "Project")
            try database.upsert(project)
            try database.addMeeting(meeting.id, to: project.id)
            let service = MeetingLibraryService(database: database, libraryDirectory: url.deletingLastPathComponent())
            let managedFolder = service.defaultAudioFolder.appendingPathComponent(meeting.id.uuidString)
            try FileManager.default.createDirectory(at: managedFolder, withIntermediateDirectories: true)
            let managedAudio = managedFolder.appendingPathComponent("combined.m4a")
            try Data([4]).write(to: managedAudio)
            service.loadStoredMeetings()
            service.loadProjects()
            service.cacheTranscriptSegments([], for: meeting.id)
            var removed = false
            var error: String?
            service.onDelete = { _ in removed = true }
            service.onError = { error = $0 }
            try execute("BEGIN; SELECT COUNT(*) FROM meetings;", on: handle)

            service.delete(meeting)

            XCTAssertNotNil(error)
            XCTAssertFalse(removed)
            XCTAssertEqual(service.meetings.map(\.id), [meeting.id])
            XCTAssertEqual(service.meetingIDsByProject[project.id], [meeting.id])
            XCTAssertNotNil(service.transcripts[meeting.id])
            XCTAssertEqual(try database.meetings().map(\.id), [meeting.id])
            XCTAssertEqual(try Data(contentsOf: audio), Data([1, 2, 3]))
            XCTAssertEqual(try Data(contentsOf: managedAudio), Data([4]))

            try execute("ROLLBACK;", on: handle)
            service.delete(meeting)
            XCTAssertTrue(removed)
            XCTAssertTrue(service.meetings.isEmpty)
            XCTAssertTrue(service.meetingIDsByProject[project.id, default: []].isEmpty)
            XCTAssertNil(service.transcripts[meeting.id])
            XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: service.defaultAudioFolder.path).isEmpty)
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: audio.deletingLastPathComponent().path)
                .contains { $0.hasPrefix(".delete-") })
        }
    }

    @MainActor
    func testLibraryDeletionRetainsFailedPathsAcrossReloadAndCanRetry() throws {
        try withStore { url, _ in
            let database = RecorderDatabase(url: url)
            let folder = url.deletingLastPathComponent()
            let audio = folder.appendingPathComponent("locked.m4a")
            let otherAudio = folder.appendingPathComponent("other.m4a")
            try Data([1]).write(to: audio)
            try Data([2]).write(to: otherAudio)
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: audio.path)
            defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: audio.path) }
            let meeting = Meeting(id: UUID(), title: "Test", date: Date(), duration: 1,
                                  appName: "Meeting", fileURL: otherAudio, systemAudioURL: audio,
                                  combinedURL: audio)
            XCTAssertTrue(database.upsert(meeting))
            let service = MeetingLibraryService(database: database, libraryDirectory: folder)
            service.loadStoredMeetings()
            var error: String?
            var removed = false
            service.onError = { error = $0 }
            service.onDelete = { _ in removed = true }
            service.delete(meeting)
            XCTAssertTrue(try XCTUnwrap(error).contains(audio.path))
            XCTAssertFalse(removed)
            XCTAssertEqual(service.meetings.map(\.id), [meeting.id])
            XCTAssertEqual(try Data(contentsOf: otherAudio), Data([2]))
            let reloaded = MeetingLibraryService(database: RecorderDatabase(url: url), libraryDirectory: folder)
            reloaded.loadStoredMeetings()
            let retained = try XCTUnwrap(reloaded.meetings.first)
            XCTAssertEqual(retained.systemAudioURL, audio)
            try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: audio.path)
            reloaded.delete(retained)
            XCTAssertTrue(reloaded.meetings.isEmpty)
            XCTAssertTrue(try database.meetings().isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        }
    }

}
