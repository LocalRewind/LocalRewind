import Foundation
import SQLite3
import XCTest
@testable import LocalRecorder

final class TranscriptStorageTests: XCTestCase {
    func testSourcePlacementsSurviveDatabaseAndArchiveRoundTrips() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("test.sqlite3")
        let database = RecorderDatabase(url: url)
        let meeting = Meeting(id: UUID(), title: "Meeting", date: Date(), duration: 10, appName: "Meeting", fileURL: nil, systemAudioURL: nil, combinedURL: nil, microphonePlacement: -2, systemPlacement: 5)
        _ = try XCTUnwrap(database.insertRecording(meeting))
        let loaded = try XCTUnwrap(RecorderDatabase(url: url).meetings().first)
        XCTAssertEqual(loaded.microphonePlacement, -2)
        XCTAssertEqual(loaded.systemPlacement, 5)
        let entry = RewindArchiveMeeting(id: meeting.id, title: meeting.title, date: meeting.date, duration: 10, appName: "Meeting", isTranscribed: false, syncOffsetMilliseconds: nil, microphone: nil, systemAudio: nil, combined: nil, microphonePlacement: -2, systemPlacement: 5, transcript: [])
        let decoded = try JSONDecoder().decode(RewindArchiveMeeting.self, from: JSONEncoder().encode(entry))
        XCTAssertEqual(decoded.microphonePlacement, -2)
        XCTAssertEqual(decoded.systemPlacement, 5)
    }

    func testFailedReplacementPreservesStoredTranscript() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("test.sqlite3")
        let database = RecorderDatabase(url: url)
        let meeting = Meeting(id: UUID(), title: "Meeting", date: Date(), duration: 1, appName: "Meeting", fileURL: nil, systemAudioURL: nil, combinedURL: nil)
        _ = try XCTUnwrap(database.insertRecording(meeting))
        let original = TranscriptSegment(id: UUID(), speaker: "You", text: "Original", startTime: 0, endTime: 1)
        try database.saveTranscriptSegments([original], for: meeting.id)
        let indexed = RetrievalChunk(id: UUID(), meetingID: meeting.id, content: "Original", startTime: 0, endTime: 1,
                                     embedding: Array(repeating: 0, count: RetrievalModel.dimensions))
        try database.replaceRetrievalChunks([indexed], for: meeting.id, revision: "original")
        let summary = Data("Original summary".utf8)
        try database.saveMeetingOutput(summary, kind: .summary, for: meeting.id)
        try database.saveTranscriptSegments([original], for: meeting.id)
        XCTAssertEqual(try database.meetingOutput(.summary, for: meeting.id), summary)
        XCTAssertEqual(try database.retrievalChunks(meetingIDs: [meeting.id]).map(\.id), [indexed.id])
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        XCTAssertEqual(sqlite3_exec(connection, "CREATE TRIGGER fail_transcript BEFORE INSERT ON transcript_segments BEGIN SELECT RAISE(ABORT, 'injected failure'); END;", nil, nil, nil), SQLITE_OK)
        let replacement = TranscriptSegment(id: original.id, speaker: "You", text: "Replacement", startTime: 0, endTime: 1)
        XCTAssertThrowsError(try database.saveTranscriptSegments([replacement], for: meeting.id))
        XCTAssertEqual(try database.transcriptSegments(for: meeting.id).map(\.text), ["Original"])
        XCTAssertEqual(try database.retrievalChunks(meetingIDs: [meeting.id]).map(\.id), [indexed.id])
        XCTAssertEqual(sqlite3_exec(connection, "DROP TRIGGER fail_transcript;", nil, nil, nil), SQLITE_OK)
        try database.saveTranscriptSegments([], for: meeting.id)
        XCTAssertTrue(try database.transcriptSegments(for: meeting.id).isEmpty)
        XCTAssertTrue(try database.retrievalChunks(meetingIDs: [meeting.id]).isEmpty)
    }
}
