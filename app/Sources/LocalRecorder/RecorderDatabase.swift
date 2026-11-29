import Foundation
import SQLite3

final class RecorderDatabase {
    private static let schemaVersion = 11
    // Version 10 inserts still need values for obsolete NOT NULL columns.
    private var usesLegacyTimestamps = false
    private var handle: OpaquePointer?
    private(set) var initializationError: Error?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url storeURL: URL? = nil) {
        let directory = storeURL?.deletingLastPathComponent()
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("LocalRecorder", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = storeURL ?? directory.appendingPathComponent("localrecorder.sqlite3")
            guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else { throw databaseError() }
            try execute("PRAGMA foreign_keys = ON;")
            try initializeSchema()
        } catch {
            initializationError = error
            if let handle { sqlite3_close(handle) }
            handle = nil
        }
    }

    private func initializeSchema() throws {
        try execute("BEGIN IMMEDIATE;")
        var committed = false
        defer { if !committed { try? execute("ROLLBACK;") } }
        let version = try userVersion()
        guard version == 0 || version == 10 || version == Self.schemaVersion else {
            throw NSError(domain: "LocalRecorder.Database", code: Int(SQLITE_SCHEMA),
                          userInfo: [NSLocalizedDescriptionKey: "Unsupported database schema version: \(version)."])
        }
        if version == 0 {
            try execute("""
            CREATE TABLE settings (
                key TEXT PRIMARY KEY NOT NULL,
                value TEXT NOT NULL
            );
            CREATE TABLE meetings (
                id TEXT PRIMARY KEY NOT NULL,
                title TEXT NOT NULL,
                recorded_at REAL NOT NULL,
                duration REAL NOT NULL,
                app_name TEXT NOT NULL,
                microphone_path TEXT,
                system_audio_path TEXT,
                combined_path TEXT,
                is_transcribed INTEGER NOT NULL DEFAULT 0,
                sync_offset_ms REAL,
                title_state TEXT,
                microphone_placement REAL,
                system_placement REAL
            );
            CREATE TABLE projects (
                id TEXT PRIMARY KEY NOT NULL,
                name TEXT NOT NULL,
                created_at REAL NOT NULL
            );
            CREATE TABLE project_meetings (
                project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
                meeting_id TEXT NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
                PRIMARY KEY (project_id, meeting_id)
            );
            CREATE TABLE calendar_meeting_flags (event_id TEXT PRIMARY KEY NOT NULL, expires_at REAL NOT NULL);
            CREATE INDEX calendar_meeting_flags_expiration ON calendar_meeting_flags(expires_at);
            CREATE TABLE transcript_segments (
                meeting_id TEXT NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
                segment_id TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                speaker TEXT NOT NULL,
                text TEXT NOT NULL,
                start_time REAL NOT NULL,
                end_time REAL NOT NULL,
                PRIMARY KEY (meeting_id, segment_id)
            );
            CREATE INDEX transcript_segments_order ON transcript_segments(meeting_id, ordinal);
            CREATE TABLE retrieval_chunks (
                id TEXT PRIMARY KEY NOT NULL,
                meeting_id TEXT NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
                transcript_revision TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                content TEXT NOT NULL,
                start_time REAL NOT NULL,
                end_time REAL NOT NULL,
                embedding BLOB NOT NULL,
                model_id TEXT NOT NULL
            );
            CREATE INDEX retrieval_chunks_meeting ON retrieval_chunks(meeting_id, ordinal);
            CREATE VIRTUAL TABLE retrieval_fts USING fts5(
                chunk_id UNINDEXED,
                meeting_id UNINDEXED,
                content,
                tokenize='unicode61'
            );
            CREATE TABLE ask_history (scope_key TEXT PRIMARY KEY NOT NULL, payload TEXT NOT NULL);
            CREATE TABLE meeting_outputs (
                meeting_id TEXT NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
                kind TEXT NOT NULL,
                payload TEXT NOT NULL,
                PRIMARY KEY (meeting_id, kind)
            );
            PRAGMA user_version = \(Self.schemaVersion);
            """)
        } else {
            let statement = try prepareChecked("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'meeting_outputs';")
            defer { sqlite3_finalize(statement) }
            guard try nextRow(statement) else {
                throw NSError(domain: "LocalRecorder.Database", code: Int(SQLITE_SCHEMA),
                              userInfo: [NSLocalizedDescriptionKey: "Database schema version \(version) is missing the meeting_outputs table."])
            }
        }
        try execute("COMMIT;")
        committed = true
        usesLegacyTimestamps = version == 10
    }

    private func userVersion() throws -> Int32 {
        let statement = try prepareChecked("PRAGMA user_version;")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw databaseError() }
        return sqlite3_column_int(statement, 0)
    }

    deinit { if let handle { sqlite3_close(handle) } }

    private static let meetingSelect = "SELECT id, title, recorded_at, duration, app_name, microphone_path, system_audio_path, combined_path, is_transcribed, sync_offset_ms, rowid, title_state, microphone_placement, system_placement FROM meetings"

    func meetings() throws -> [Meeting] {
        let statement = try prepareChecked(Self.meetingSelect + " ORDER BY recorded_at DESC;")
        defer { sqlite3_finalize(statement) }
        var results: [Meeting] = []
        while try nextRow(statement) {
            if let meeting = decodeMeeting(statement) { results.append(meeting) }
        }
        return results
    }

    func meeting(id: UUID) throws -> Meeting? {
        let statement = try prepareChecked(Self.meetingSelect + " WHERE id = ?;")
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, id.uuidString)
        guard try nextRow(statement) else { return nil }
        return decodeMeeting(statement)
    }

    private func decodeMeeting(_ statement: OpaquePointer) -> Meeting? {
        guard let idText = text(statement, 0), let id = UUID(uuidString: idText), let title = text(statement, 1), let appName = text(statement, 4) else { return nil }
        return Meeting(id: id, title: title, date: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)), duration: sqlite3_column_double(statement, 3), appName: appName, fileURL: url(statement, 5), systemAudioURL: url(statement, 6), combinedURL: url(statement, 7), isTranscribed: sqlite3_column_int(statement, 8) != 0, syncOffsetMilliseconds: sqlite3_column_type(statement, 9) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 9), databaseEntryNumber: sqlite3_column_int64(statement, 10), titleState: text(statement, 11).flatMap(MeetingTitleState.init(rawValue:)), microphonePlacement: sqlite3_column_type(statement, 12) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 12), systemPlacement: sqlite3_column_type(statement, 13) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 13))
    }

    func upsert(_ meeting: Meeting) -> Bool {
        let sql = """
            INSERT INTO meetings (id, title, recorded_at, duration, app_name, microphone_path, system_audio_path, combined_path, is_transcribed, sync_offset_ms, title_state, microphone_placement, system_placement\(usesLegacyTimestamps ? ", created_at, updated_at" : ""))
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?\(usesLegacyTimestamps ? ", unixepoch(), unixepoch()" : ""))
            ON CONFLICT(id) DO UPDATE SET title=excluded.title, recorded_at=excluded.recorded_at, duration=excluded.duration, app_name=excluded.app_name, microphone_path=excluded.microphone_path, system_audio_path=excluded.system_audio_path, combined_path=excluded.combined_path, is_transcribed=excluded.is_transcribed, sync_offset_ms=excluded.sync_offset_ms, title_state=excluded.title_state, microphone_placement=excluded.microphone_placement, system_placement=excluded.system_placement;
            """
        guard let statement = prepare(sql) else { return false }
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, meeting.id.uuidString); bind(statement, 2, meeting.title)
        sqlite3_bind_double(statement, 3, meeting.date.timeIntervalSince1970); sqlite3_bind_double(statement, 4, meeting.duration)
        bind(statement, 5, meeting.appName); bind(statement, 6, meeting.fileURL?.path); bind(statement, 7, meeting.systemAudioURL?.path)
        bind(statement, 8, meeting.combinedURL?.path)
        sqlite3_bind_int(statement, 9, meeting.isTranscribed ? 1 : 0)
        if let offset = meeting.syncOffsetMilliseconds { sqlite3_bind_double(statement, 10, offset) } else { sqlite3_bind_null(statement, 10) }
        bind(statement, 11, meeting.titleState?.rawValue)
        if let value = meeting.microphonePlacement { sqlite3_bind_double(statement, 12, value) } else { sqlite3_bind_null(statement, 12) }
        if let value = meeting.systemPlacement { sqlite3_bind_double(statement, 13, value) } else { sqlite3_bind_null(statement, 13) }
        return sqlite3_step(statement) == SQLITE_DONE
    }

    /// Assign the placeholder from the actual SQLite entry, atomically with insertion.
    func insertRecording(_ recording: Meeting) -> Meeting? {
        guard let handle, sqlite3_exec(handle, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return nil }
        var committed = false
        defer { if !committed { sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil) } }
        guard upsert(recording) else { return nil }
        var meeting = recording
        let entryNumber = sqlite3_last_insert_rowid(handle)
        meeting.databaseEntryNumber = entryNumber
        meeting.title = "Meeting \(entryNumber)"
        meeting.titleState = .pending
        guard upsert(meeting), sqlite3_exec(handle, "COMMIT;", nil, nil, nil) == SQLITE_OK else { return nil }
        committed = true
        return meeting
    }

    func deleteMeeting(id: UUID, stagingFiles: () throws -> Void = {}) throws {
        try execute("BEGIN IMMEDIATE;")
        var committed = false
        defer { if !committed { try? execute("ROLLBACK;") } }
        try removeProjectMemberships(for: id)
        guard let fts = prepare("DELETE FROM retrieval_fts WHERE meeting_id=?;") else { throw databaseError() }
        do {
            defer { sqlite3_finalize(fts) }; bind(fts, 1, id.uuidString); try step(fts)
        }
        guard let statement = prepare("DELETE FROM meetings WHERE id = ?;") else { throw databaseError() }
        defer { sqlite3_finalize(statement) }
        guard let history = prepare("DELETE FROM ask_history WHERE scope_key = ?;") else { throw databaseError() }
        bind(history, 1, "meeting:\(id.uuidString)"); try step(history); sqlite3_finalize(history)
        bind(statement, 1, id.uuidString); try step(statement)
        try stagingFiles()
        try execute("COMMIT;")
        committed = true
    }

    enum MeetingOutput: String {
        case timeline, summary
    }

    func meetingOutput(_ kind: MeetingOutput, for meetingID: UUID) throws -> Data? {
        let statement = try prepareChecked("SELECT payload FROM meeting_outputs WHERE meeting_id = ? AND kind = ?;")
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, meetingID.uuidString)
        bind(statement, 2, kind.rawValue)
        guard try nextRow(statement), let payload = text(statement, 0) else { return nil }
        return Data(payload.utf8)
    }

    func saveMeetingOutput(_ data: Data, kind: MeetingOutput, for meetingID: UUID) throws {
        let statement = try prepareChecked("""
            INSERT INTO meeting_outputs (meeting_id, kind, payload) VALUES (?, ?, ?)
            ON CONFLICT(meeting_id, kind) DO UPDATE SET payload = excluded.payload;
            """)
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, meetingID.uuidString)
        bind(statement, 2, kind.rawValue)
        bind(statement, 3, String(decoding: data, as: UTF8.self))
        try step(statement)
    }

    func clearMeetingOutputs(for meetingID: UUID) throws {
        let statement = try prepareChecked("DELETE FROM meeting_outputs WHERE meeting_id = ?;")
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, meetingID.uuidString)
        try step(statement)
    }

    func transcriptSegments(for meetingID: UUID) throws -> [TranscriptSegment] {
        let statement = try prepareChecked("SELECT segment_id, speaker, text, start_time, end_time FROM transcript_segments WHERE meeting_id = ? ORDER BY ordinal;")
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, meetingID.uuidString)
        var values: [TranscriptSegment] = []
        while try nextRow(statement) {
            guard let idText = text(statement, 0), let id = UUID(uuidString: idText), let speaker = text(statement, 1), let content = text(statement, 2) else { continue }
            values.append(TranscriptSegment(id: id, speaker: speaker, text: content, startTime: sqlite3_column_double(statement, 3), endTime: sqlite3_column_double(statement, 4)))
        }
        return values
    }

    func saveTranscriptSegments(_ segments: [TranscriptSegment], for meetingID: UUID, meeting: Meeting? = nil) throws {
        guard let handle else { throw transcriptSaveError() }
        guard sqlite3_exec(handle, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { throw transcriptSaveError() }
        var committed = false
        defer { if !committed { sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil) } }
        if let meeting { guard upsert(meeting) else { throw databaseError() } }
        if try transcriptSegments(for: meetingID) != segments {
            try clearMeetingOutputs(for: meetingID)
            for sql in ["DELETE FROM retrieval_fts WHERE meeting_id = ?;", "DELETE FROM retrieval_chunks WHERE meeting_id = ?;"] {
                let statement = try prepareChecked(sql)
                defer { sqlite3_finalize(statement) }
                bind(statement, 1, meetingID.uuidString)
                try step(statement)
            }
        }
        guard let delete = prepare("DELETE FROM transcript_segments WHERE meeting_id = ?;") else { throw transcriptSaveError() }
        bind(delete, 1, meetingID.uuidString)
        let deleted = sqlite3_step(delete)
        sqlite3_finalize(delete)
        guard deleted == SQLITE_DONE else { throw transcriptSaveError() }
        guard let insert = prepare("INSERT INTO transcript_segments (meeting_id, segment_id, ordinal, speaker, text, start_time, end_time) VALUES (?, ?, ?, ?, ?, ?, ?);") else { throw transcriptSaveError() }
        for (ordinal, segment) in segments.enumerated() {
            sqlite3_reset(insert); sqlite3_clear_bindings(insert)
            bind(insert, 1, meetingID.uuidString); bind(insert, 2, segment.id.uuidString)
            sqlite3_bind_int(insert, 3, Int32(ordinal)); bind(insert, 4, segment.speaker); bind(insert, 5, segment.text)
            sqlite3_bind_double(insert, 6, segment.startTime); sqlite3_bind_double(insert, 7, segment.endTime)
            if sqlite3_step(insert) != SQLITE_DONE { sqlite3_finalize(insert); throw transcriptSaveError() }
        }
        sqlite3_finalize(insert)
        guard sqlite3_exec(handle, "COMMIT;", nil, nil, nil) == SQLITE_OK else { throw transcriptSaveError() }
        committed = true
    }

    private func transcriptSaveError() -> NSError {
        NSError(domain: "LocalRecorder.Database", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not save transcript: " + (handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Database unavailable")])
    }

    func replaceRetrievalChunks(_ chunks: [RetrievalChunk], for meetingID: UUID, revision: String, modelID: String = RetrievalModel.modelID) throws {
        guard let handle, sqlite3_exec(handle, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { throw databaseError() }
        var committed = false
        defer { if !committed { sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil) } }
        for sql in ["DELETE FROM retrieval_fts WHERE meeting_id = ?;", "DELETE FROM retrieval_chunks WHERE meeting_id = ?;"] {
            guard let statement = prepare(sql) else { throw databaseError() }
            defer { sqlite3_finalize(statement) }
            bind(statement, 1, meetingID.uuidString); try step(statement)
        }
        guard let chunkInsert = prepare("INSERT INTO retrieval_chunks (id, meeting_id, transcript_revision, ordinal, content, start_time, end_time, embedding, model_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);") else { throw databaseError() }
        defer { sqlite3_finalize(chunkInsert) }
        guard let ftsInsert = prepare("INSERT INTO retrieval_fts (chunk_id, meeting_id, content) VALUES (?, ?, ?);") else { throw databaseError() }
        defer { sqlite3_finalize(ftsInsert) }
        for (index, chunk) in chunks.enumerated() {
            sqlite3_reset(chunkInsert); sqlite3_clear_bindings(chunkInsert)
            bind(chunkInsert, 1, chunk.id.uuidString); bind(chunkInsert, 2, meetingID.uuidString); bind(chunkInsert, 3, revision)
            sqlite3_bind_int(chunkInsert, 4, Int32(index)); bind(chunkInsert, 5, chunk.content)
            sqlite3_bind_double(chunkInsert, 6, chunk.startTime); sqlite3_bind_double(chunkInsert, 7, chunk.endTime)
            let blob = chunk.embedding.withUnsafeBytes { bytes in
                sqlite3_bind_blob(chunkInsert, 8, bytes.baseAddress, Int32(bytes.count), transient)
            }
            bind(chunkInsert, 9, modelID)
            guard blob == SQLITE_OK, sqlite3_step(chunkInsert) == SQLITE_DONE else { throw databaseError() }
            sqlite3_reset(ftsInsert); sqlite3_clear_bindings(ftsInsert)
            bind(ftsInsert, 1, chunk.id.uuidString); bind(ftsInsert, 2, meetingID.uuidString); bind(ftsInsert, 3, chunk.content)
            guard sqlite3_step(ftsInsert) == SQLITE_DONE else { throw databaseError() }
        }
        try execute("COMMIT;")
        committed = true
    }

    func hasRetrievalIndex(for meetingID: UUID, revision: String, modelID: String) throws -> Bool {
        let statement = try prepareChecked("SELECT 1 FROM retrieval_chunks WHERE meeting_id=? AND model_id=? AND transcript_revision=? LIMIT 1;")
        defer { sqlite3_finalize(statement) }; bind(statement, 1, meetingID.uuidString); bind(statement, 2, modelID); bind(statement, 3, revision)
        return try nextRow(statement)
    }

    func retrievalChunks(meetingIDs: [UUID]) throws -> [RetrievalChunk] {
        guard !meetingIDs.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: meetingIDs.count).joined(separator: ",")
        let statement = try prepareChecked("SELECT id, meeting_id, content, start_time, end_time, embedding FROM retrieval_chunks WHERE meeting_id IN (\(placeholders)) ORDER BY meeting_id, ordinal;")
        defer { sqlite3_finalize(statement) }
        for (index, id) in meetingIDs.enumerated() { bind(statement, Int32(index + 1), id.uuidString) }
        var results: [RetrievalChunk] = []
        while try nextRow(statement) {
            if let chunk = retrievalChunk(from: statement) { results.append(chunk) }
        }
        return results
    }

    func keywordSearch(_ query: String, meetingIDs: [UUID], limit: Int = 40) throws -> [(id: UUID, rank: Int)] {
        guard !meetingIDs.isEmpty, !query.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: meetingIDs.count).joined(separator: ",")
        let sql = "SELECT chunk_id, bm25(retrieval_fts) FROM retrieval_fts WHERE retrieval_fts MATCH ? AND meeting_id IN (\(placeholders)) ORDER BY bm25(retrieval_fts) LIMIT ?;"
        let statement = try prepareChecked(sql)
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, query)
        for (index, id) in meetingIDs.enumerated() { bind(statement, Int32(index + 2), id.uuidString) }
        sqlite3_bind_int(statement, Int32(meetingIDs.count + 2), Int32(limit))
        var results: [(UUID, Int)] = []
        while try nextRow(statement) {
            guard let id = text(statement, 0).flatMap({ UUID(uuidString: $0) }) else { continue }
            results.append((id, results.count + 1))
        }
        return results
    }

    func retrievalChunksByIDs(_ ids: [UUID]) throws -> [RetrievalChunk] {
        guard !ids.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let statement = try prepareChecked("SELECT id, meeting_id, content, start_time, end_time, embedding FROM retrieval_chunks WHERE id IN (\(placeholders));")
        defer { sqlite3_finalize(statement) }
        for (index, id) in ids.enumerated() { bind(statement, Int32(index + 1), id.uuidString) }
        var results: [RetrievalChunk] = []
        while try nextRow(statement) {
            if let chunk = retrievalChunk(from: statement) { results.append(chunk) }
        }
        return results
    }

    private func retrievalChunk(from statement: OpaquePointer) -> RetrievalChunk? {
        guard let id = text(statement, 0).flatMap({ UUID(uuidString: $0) }), let meetingID = text(statement, 1).flatMap({ UUID(uuidString: $0) }), let content = text(statement, 2) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, 5)) / MemoryLayout<Float>.size
        guard let data = sqlite3_column_blob(statement, 5), count == 384 else { return nil }
        return RetrievalChunk(id: id, meetingID: meetingID, content: content, startTime: sqlite3_column_double(statement, 3), endTime: sqlite3_column_double(statement, 4), embedding: Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: count)))
    }

    func projects() throws -> [RecorderProject] {
        let statement = try prepareChecked("SELECT id, name FROM projects ORDER BY created_at ASC;")
        defer { sqlite3_finalize(statement) }
        var results: [RecorderProject] = []
        while try nextRow(statement) {
            guard let idText = text(statement, 0), let id = UUID(uuidString: idText), let name = text(statement, 1) else { continue }
            results.append(RecorderProject(id: id, name: name))
        }
        return results
    }

    func upsert(_ project: RecorderProject) throws {
        guard let statement = prepare("INSERT INTO projects (id, name, created_at\(usesLegacyTimestamps ? ", updated_at" : "")) VALUES (?, ?, ?\(usesLegacyTimestamps ? ", unixepoch()" : "")) ON CONFLICT(id) DO UPDATE SET name=excluded.name;") else { throw databaseError() }
        defer { sqlite3_finalize(statement) }
        let now = Date().timeIntervalSince1970
        bind(statement, 1, project.id.uuidString); bind(statement, 2, project.name)
        sqlite3_bind_double(statement, 3, now)
        try step(statement)
    }

    func deleteProject(id: UUID) throws {
        try execute("BEGIN IMMEDIATE;")
        var committed = false
        defer { if !committed { try? execute("ROLLBACK;") } }
        guard let history = prepare("DELETE FROM ask_history WHERE scope_key = ?;") else { throw databaseError() }
        bind(history, 1, "project:\(id.uuidString)"); try step(history); sqlite3_finalize(history)
        guard let statement = prepare("DELETE FROM projects WHERE id = ?;") else { throw databaseError() }
        bind(statement, 1, id.uuidString); try step(statement); sqlite3_finalize(statement)
        try execute("COMMIT;")
        committed = true
    }

    func askHistory(for scopeKey: String) throws -> String? {
        let statement = try prepareChecked("SELECT payload FROM ask_history WHERE scope_key = ?;")
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, scopeKey)
        guard try nextRow(statement) else { return nil }
        return text(statement, 0)
    }

    func saveAskHistory(_ payload: String, for scopeKey: String) throws {
        guard let statement = prepare("INSERT INTO ask_history (scope_key, payload\(usesLegacyTimestamps ? ", updated_at" : "")) VALUES (?, ?\(usesLegacyTimestamps ? ", unixepoch()" : "")) ON CONFLICT(scope_key) DO UPDATE SET payload=excluded.payload;") else { throw databaseError() }
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, scopeKey); bind(statement, 2, payload)
        try step(statement)
    }
    func projectMeetingIDs() throws -> [UUID: Set<UUID>] {
        let statement = try prepareChecked("SELECT project_id, meeting_id FROM project_meetings;")
        defer { sqlite3_finalize(statement) }
        var result: [UUID: Set<UUID>] = [:]
        while try nextRow(statement) {
            guard let p = text(statement, 0), let projectID = UUID(uuidString: p), let m = text(statement, 1), let meetingID = UUID(uuidString: m) else { continue }
            result[projectID, default: []].insert(meetingID)
        }
        return result
    }
    func addMeeting(_ meetingID: UUID, to projectID: UUID) throws {
        try execute("BEGIN IMMEDIATE;")
        var committed = false
        defer { if !committed { try? execute("ROLLBACK;") } }
        try removeProjectMemberships(for: meetingID, keeping: projectID)
        guard let statement = prepare("INSERT OR IGNORE INTO project_meetings (project_id, meeting_id\(usesLegacyTimestamps ? ", created_at" : "")) VALUES (?, ?\(usesLegacyTimestamps ? ", unixepoch()" : ""));") else { throw databaseError() }
        defer { sqlite3_finalize(statement) }; bind(statement, 1, projectID.uuidString); bind(statement, 2, meetingID.uuidString); try step(statement)
        try execute("COMMIT;")
        committed = true
    }

    func removeMeetingFromProjects(_ meetingID: UUID) throws {
        try execute("BEGIN IMMEDIATE;")
        var committed = false
        defer { if !committed { try? execute("ROLLBACK;") } }
        try removeProjectMemberships(for: meetingID)
        try execute("COMMIT;")
        committed = true
    }

    private func removeProjectMemberships(for meetingID: UUID, keeping projectID: UUID? = nil) throws {
        let history = try prepareChecked("""
            SELECT scope_key, payload FROM ask_history
            JOIN project_meetings ON scope_key = 'project:' || project_id
            WHERE meeting_id = ? AND project_id IS NOT ?;
            """)
        defer { sqlite3_finalize(history) }
        bind(history, 1, meetingID.uuidString)
        bind(history, 2, projectID?.uuidString)
        var updates: [(key: String, items: [IndependentQuestion])] = []
        while try nextRow(history) {
            guard let key = text(history, 0), let payload = text(history, 1),
                  let items = try? JSONDecoder().decode([IndependentQuestion].self, from: Data(payload.utf8)) else { continue }
            let remaining = items.filter { item in
                guard let citations = item.citations, !citations.isEmpty else { return true }
                return citations.contains { $0.meetingID != meetingID }
            }
            if remaining.count != items.count { updates.append((key, remaining)) }
        }
        for (key, items) in updates {
            try saveAskHistory(String(decoding: JSONEncoder().encode(items), as: UTF8.self), for: key)
        }

        let statement = try prepareChecked("DELETE FROM project_meetings WHERE meeting_id = ? AND project_id IS NOT ?;")
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, meetingID.uuidString)
        bind(statement, 2, projectID?.uuidString)
        try step(statement)
    }

    func doubleSetting(for key: String) throws -> Double? {
        try stringSetting(for: key).flatMap { Double($0) }
    }

    func setDoubleSetting(_ value: Double, for key: String) throws {
        try setStringSetting(String(value), for: key)
    }

    func stringSetting(for key: String) throws -> String? {
        let statement = try prepareChecked("SELECT value FROM settings WHERE key = ?;")
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, key)
        guard try nextRow(statement) else { return nil }
        return text(statement, 0)
    }

    func setStringSetting(_ value: String, for key: String) throws {
        guard let statement = prepare("INSERT INTO settings (key, value\(usesLegacyTimestamps ? ", updated_at" : "")) VALUES (?, ?\(usesLegacyTimestamps ? ", unixepoch()" : "")) ON CONFLICT(key) DO UPDATE SET value=excluded.value;") else { throw databaseError() }
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, key); bind(statement, 2, value)
        try step(statement)
    }

    func calendarMeetingFlags() throws -> Set<String> {
        let statement = try prepareChecked("SELECT event_id FROM calendar_meeting_flags;")
        defer { sqlite3_finalize(statement) }
        var result = Set<String>()
        while try nextRow(statement) {
            if let eventID = text(statement, 0) { result.insert(eventID) }
        }
        return result
    }

    func setCalendarMeetingFlag(eventID: String, expiresAt: Date) throws {
        guard let statement = prepare("INSERT INTO calendar_meeting_flags (event_id, expires_at) VALUES (?, ?) ON CONFLICT(event_id) DO UPDATE SET expires_at=excluded.expires_at;") else { throw databaseError() }
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, eventID)
        sqlite3_bind_double(statement, 2, expiresAt.timeIntervalSince1970)
        try step(statement)
    }

    func deleteCalendarMeetingFlag(eventID: String) throws {
        guard let statement = prepare("DELETE FROM calendar_meeting_flags WHERE event_id = ?;") else { throw databaseError() }
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, eventID)
        try step(statement)
    }

    func expiredCalendarMeetingFlags(now: Date = Date()) throws -> [(eventID: String, expiresAt: Date)] {
        let statement = try prepareChecked("SELECT event_id, expires_at FROM calendar_meeting_flags WHERE expires_at <= ?;")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, now.timeIntervalSince1970)
        var result: [(eventID: String, expiresAt: Date)] = []
        while try nextRow(statement) {
            guard let eventID = text(statement, 0) else { continue }
            result.append((eventID, Date(timeIntervalSince1970: sqlite3_column_double(statement, 1))))
        }
        return result
    }

    func updateCalendarMeetingFlagExpiry(eventID: String, expiresAt: Date) throws {
        guard let statement = prepare("UPDATE calendar_meeting_flags SET expires_at = ? WHERE event_id = ?;") else { throw databaseError() }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, expiresAt.timeIntervalSince1970)
        bind(statement, 2, eventID)
        try step(statement)
    }

    private func prepare(_ sql: String) -> OpaquePointer? {
        guard let handle else { return nil }
        var statement: OpaquePointer?
        return sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK ? statement : nil
    }

    private func prepareChecked(_ sql: String) throws -> OpaquePointer {
        guard let statement = prepare(sql) else { throw databaseError() }
        return statement
    }

    private func nextRow(_ statement: OpaquePointer) throws -> Bool {
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW || result == SQLITE_DONE else { throw databaseError() }
        return result == SQLITE_ROW
    }

    private func execute(_ sql: String) throws {
        guard let handle, sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw databaseError() }
    }

    private func step(_ statement: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else { throw databaseError() }
    }

    func databaseError() -> Error {
        initializationError ?? NSError(domain: "LocalRecorder.Database", code: Int(handle.map { sqlite3_errcode($0) } ?? SQLITE_CANTOPEN),
            userInfo: [NSLocalizedDescriptionKey: "Could not access the local database: " + (handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Database unavailable")])
    }

    private func bind(_ statement: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value { sqlite3_bind_text(statement, index, value, -1, transient) } else { sqlite3_bind_null(statement, index) }
    }

    private func text(_ statement: OpaquePointer?, _ index: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: pointer)
    }

    private func url(_ statement: OpaquePointer?, _ index: Int32) -> URL? { text(statement, index).map(URL.init(fileURLWithPath:)) }
}
