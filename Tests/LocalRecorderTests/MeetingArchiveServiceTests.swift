import Foundation
import SQLite3
import XCTest
@testable import LocalRecorder

final class MeetingArchiveServiceTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func meeting(in folder: URL) throws -> Meeting {
        let source = folder.appendingPathComponent("source.m4a")
        try Data("local audio".utf8).write(to: source)
        return Meeting(id: UUID(), title: "Archive meeting", date: Date(timeIntervalSince1970: 1234), duration: 10,
                       appName: "Meeting", fileURL: source, systemAudioURL: source, combinedURL: source, isTranscribed: true, syncOffsetMilliseconds: -100,
                       microphonePlacement: -2, systemPlacement: 5)
    }

    @MainActor
    func testRoundTripWithAndWithoutSourceTracksAndDuplicateIDs() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try meeting(in: folder)
        let segments = [TranscriptSegment(id: UUID(), speaker: "You", text: "Archive transcript", startTime: 1, endTime: 2)]
        for includeSources in [true, false] {
            let root = folder.appendingPathComponent(includeSources ? "full" : "compact")
            let database = RecorderDatabase(url: root.appendingPathComponent("store.sqlite3"))
            let service = MeetingArchiveService(recordingsDirectory: root.appendingPathComponent("recordings"),
                                               temporaryDirectory: folder, database: database)
            let archive = root.appendingPathComponent("archive.lrew")
            try await service.exportArchive(meetings: [original], transcripts: { _ in segments }, to: archive,
                                            includeSourceTracks: includeSources, progress: { _, _ in })
            // An existing meeting must survive import without being overwritten.
            XCTAssertTrue(database.upsert(original))
            var restored: [Meeting] = []
            var completed = false
            try await service.importArchive(from: archive, skipDuplicates: false, onRestore: { meeting, transcript in
                restored.append(meeting)
                XCTAssertEqual(transcript, segments)
                do { XCTAssertTrue(try database.meetings().contains(where: { $0.id == meeting.id })) }
                catch { XCTFail("Could not read restored meetings: \(error)") }
            }, progress: { value, status in
                if status == "Import complete" { completed = value == 1 }
            })
            let imported = try XCTUnwrap(restored.first)
            XCTAssertTrue(completed)
            XCTAssertNotEqual(imported.id, original.id)
            XCTAssertEqual(try database.meetings().count, 2)
            XCTAssertEqual(imported.title, original.title)
            XCTAssertEqual(imported.date, original.date)
            XCTAssertEqual(imported.microphonePlacement, -2)
            XCTAssertEqual(imported.systemPlacement, 5)
            XCTAssertEqual(imported.syncOffsetMilliseconds, -100)
            XCTAssertEqual(try database.transcriptSegments(for: imported.id), segments)
            XCTAssertEqual(imported.fileURL != nil, includeSources)
            XCTAssertEqual(imported.systemAudioURL != nil, includeSources)
            let combined = try XCTUnwrap(imported.combinedURL)
            XCTAssertEqual(combined.deletingLastPathComponent(),
                           service.recordingsDirectory.appendingPathComponent(imported.id.uuidString, isDirectory: true))
            XCTAssertEqual(try Data(contentsOf: combined), Data("local audio".utf8))
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)),
                           Set(["source.m4a", "full"]).union(includeSources ? [] : ["compact"]))
        }
    }

    @MainActor
    func testCompactArchiveWithoutTranscriptCanTranscribeCombinedAudio() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var original = try meeting(in: folder)
        original.isTranscribed = false
        let database = RecorderDatabase(url: folder.appendingPathComponent("store.sqlite3"))
        let service = MeetingArchiveService(recordingsDirectory: folder.appendingPathComponent("recordings"),
                                           temporaryDirectory: folder, database: database)
        let archive = folder.appendingPathComponent("archive.lrew")
        try await service.exportArchive(meetings: [original], transcripts: { _ in [] }, to: archive,
                                        includeSourceTracks: false, progress: { _, _ in })
        var restored: Meeting?
        try await service.importArchive(from: archive, onRestore: { meeting, transcript in
            restored = meeting
            XCTAssertTrue(transcript.isEmpty)
        }, progress: { _, _ in })
        let imported = try XCTUnwrap(restored)
        XCTAssertFalse(imported.isTranscribed)
        XCTAssertNil(imported.fileURL)
        XCTAssertNil(imported.systemAudioURL)
        let combined = try XCTUnwrap(imported.combinedURL)
        let result = try await SpeechTranscriptionService.transcribe(imported, globalSyncOffsetMilliseconds: 9_000) { @Sendable url, speaker in
            XCTAssertEqual(url, combined)
            XCTAssertEqual(try Data(contentsOf: url), Data("local audio".utf8))
            return [TranscriptSegment(id: UUID(), speaker: speaker, text: "Restored transcript", startTime: 1, endTime: 2)]
        }
        XCTAssertEqual(result.map(\.speaker), ["Meeting"])
        XCTAssertEqual(result.map(\.startTime), [1])
        XCTAssertEqual(result.map(\.endTime), [2])
    }

    @MainActor
    func testCompactRoundTripPreservesSingleSourceTrack() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for microphoneOnly in [true, false] {
            var original = try meeting(in: folder)
            original.combinedURL = nil
            if microphoneOnly { original.systemAudioURL = nil }
            else { original.fileURL = nil }
            let root = folder.appendingPathComponent(microphoneOnly ? "microphone" : "system")
            let database = RecorderDatabase(url: root.appendingPathComponent("store.sqlite3"))
            let service = MeetingArchiveService(recordingsDirectory: root.appendingPathComponent("recordings"),
                                               temporaryDirectory: folder, database: database)
            let archive = root.appendingPathComponent("archive.lrew")
            try await service.exportArchive(meetings: [original], transcripts: { _ in [] }, to: archive,
                                            includeSourceTracks: false, progress: { _, _ in })
            var restored: [Meeting] = []
            try await service.importArchive(from: archive, onRestore: { meeting, _ in restored.append(meeting) },
                                            progress: { _, _ in })
            let imported = try XCTUnwrap(restored.first)
            XCTAssertNil(imported.combinedURL)
            XCTAssertEqual(imported.fileURL != nil, microphoneOnly)
            XCTAssertEqual(imported.systemAudioURL != nil, !microphoneOnly)
            let audio = try XCTUnwrap(microphoneOnly ? imported.fileURL : imported.systemAudioURL)
            XCTAssertEqual(try Data(contentsOf: audio), Data("local audio".utf8))
        }
    }

    @MainActor
    func testImportSkipsExistingIDsByDefaultAndKeepsNewRecordings() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try meeting(in: folder)
        let new = try meeting(in: folder)
        let database = RecorderDatabase(url: folder.appendingPathComponent("store.sqlite3"))
        let service = MeetingArchiveService(recordingsDirectory: folder.appendingPathComponent("recordings"),
                                           temporaryDirectory: folder, database: database)
        let archive = folder.appendingPathComponent("archive.lrew")
        try await service.exportArchive(meetings: [original, new], transcripts: { _ in [] }, to: archive,
                                        includeSourceTracks: true, progress: { _, _ in })
        var local = original
        local.title = "Local edit"
        XCTAssertTrue(database.upsert(local))
        var restored: [UUID] = []
        for _ in 0..<2 {
            try await service.importArchive(from: archive, onRestore: { meeting, _ in restored.append(meeting.id) },
                                            progress: { _, _ in })
        }
        XCTAssertEqual(restored, [new.id])
        XCTAssertEqual(try database.meetings().count, 2)
        XCTAssertEqual(try database.meetings().first(where: { $0.id == original.id })?.title, "Local edit")
        XCTAssertFalse(FileManager.default.fileExists(atPath: service.recordingsDirectory.appendingPathComponent(original.id.uuidString).path))
    }

    private func archive(_ manifest: RewindArchive, in folder: URL, prepare: (URL) throws -> Void = { _ in }) throws -> URL {
        let staging = folder.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try JSONEncoder().encode(manifest).write(to: staging.appendingPathComponent("manifest.json"))
        try prepare(staging)
        let archive = folder.appendingPathComponent("\(UUID().uuidString).lrew")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", staging.path, archive.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return archive
    }

    func testExtractionChecksBudgetAndManifestSizeBeforeWriting() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let staging = folder.appendingPathComponent("staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let manifest = RewindArchive(formatVersion: 2, createdAt: Date(), meetings: [])
        for (size, budget, code) in [(128 * 1024, 64 * 1024, 10), (128 * 1024 * 1024 + 1, Int.max, 5)] {
            let url = try archive(manifest, in: folder) { source in
                let file = try FileHandle(forWritingTo: source.appendingPathComponent("manifest.json"))
                defer { try? file.close() }
                try file.truncate(atOffset: UInt64(size))
            }
            XCTAssertThrowsError(try MeetingArchiveService.extractArchive(url, to: staging, budget: budget)) {
                XCTAssertEqual(($0 as NSError).domain, "LocalRewindArchive")
                XCTAssertEqual(($0 as NSError).code, code)
            }
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
        }
    }

    @MainActor
    func testImportRejectsLinkedAudioAndDirectories() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fm = FileManager.default
        let external = folder.appendingPathComponent("external")
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        let externalAudio = external.appendingPathComponent("combined.m4a")
        let audioData = Data("external audio".utf8)
        try audioData.write(to: externalAudio)
        let database = RecorderDatabase(url: folder.appendingPathComponent("store.sqlite3"))
        let service = MeetingArchiveService(recordingsDirectory: folder.appendingPathComponent("recordings"),
                                           temporaryDirectory: folder, database: database)
        let id = UUID()
        let entry = RewindArchiveMeeting(id: id, title: "Linked", date: Date(), duration: 1, appName: "Meeting",
                                        isTranscribed: false, microphone: nil, systemAudio: nil,
                                        combined: "audio/\(id.uuidString)/combined.m4a")
        for kind in ["external file", "internal file", "meeting directory", "audio directory", "directory as audio"] {
            let url = try archive(RewindArchive(formatVersion: 2, createdAt: Date(), meetings: [entry]), in: folder) { staging in
                let audio = staging.appendingPathComponent("audio")
                let meeting = audio.appendingPathComponent(id.uuidString)
                let source = meeting.appendingPathComponent("combined.m4a")
                if kind == "audio directory" {
                    try fm.createDirectory(at: external.appendingPathComponent(id.uuidString), withIntermediateDirectories: true)
                    try audioData.write(to: external.appendingPathComponent("\(id.uuidString)/combined.m4a"))
                    try fm.createSymbolicLink(at: audio, withDestinationURL: external)
                } else if kind == "meeting directory" {
                    try fm.createDirectory(at: audio, withIntermediateDirectories: true)
                    try fm.createSymbolicLink(at: meeting, withDestinationURL: external)
                } else {
                    try fm.createDirectory(at: meeting, withIntermediateDirectories: true)
                    if kind == "directory as audio" {
                        try fm.createDirectory(at: source, withIntermediateDirectories: true)
                    } else if kind == "internal file" {
                        try audioData.write(to: staging.appendingPathComponent("target.m4a"))
                        try fm.createSymbolicLink(atPath: source.path, withDestinationPath: "../../target.m4a")
                    } else {
                        try fm.createSymbolicLink(at: source, withDestinationURL: externalAudio)
                    }
                }
            }
            do {
                try await service.importArchive(from: url, onRestore: { _, _ in XCTFail("Restored \(kind)") }, progress: { _, _ in })
                XCTFail("Accepted \(kind)")
            } catch {
                XCTAssertEqual((error as NSError).domain, "LocalRewindArchive")
                XCTAssertEqual((error as NSError).code, 9)
                XCTAssertTrue(try database.meetings().isEmpty)
                XCTAssertFalse(fm.fileExists(atPath: service.recordingsDirectory.path))
                XCTAssertEqual(try Data(contentsOf: externalAudio), audioData)
            }
        }
    }

    @MainActor
    func testInvalidArchivesDoNotRestoreMeetings() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = RecorderDatabase(url: folder.appendingPathComponent("store.sqlite3"))
        let service = MeetingArchiveService(recordingsDirectory: folder.appendingPathComponent("recordings"),
                                           temporaryDirectory: folder, database: database)
        let entry = RewindArchiveMeeting(id: UUID(), title: "Invalid", date: Date(), duration: 1, appName: "Meeting",
                                        isTranscribed: false, microphone: nil, systemAudio: nil, combined: nil)
        var invalidPath = entry
        invalidPath.combined = "../outside.m4a"
        var missingAudio = entry
        missingAudio.combined = "audio/\(entry.id.uuidString)/combined.m4a"
        let invalidDurations = [-1.0, -0.5, 1e300, Double(Int.max)].map { duration in
            var invalid = entry
            invalid.id = UUID()
            invalid.duration = duration
            return (RewindArchive(formatVersion: 2, createdAt: Date(), meetings: [entry, invalid]), 8)
        }
        var legacy = entry
        legacy.transcript = []
        let cases = invalidDurations + [
            (RewindArchive(formatVersion: 1, createdAt: Date(), meetings: [legacy]), 2),
            (RewindArchive(formatVersion: 2, createdAt: Date(), meetings: [legacy]), 2),
            (RewindArchive(formatVersion: 3, createdAt: Date(), meetings: [entry]), 2),
            (RewindArchive(formatVersion: 2, createdAt: Date(), meetings: []), 2),
            (RewindArchive(formatVersion: 2, createdAt: Date(), meetings: [entry, entry]), 6),
            (RewindArchive(formatVersion: 2, createdAt: Date(), meetings: [invalidPath]), 7),
            (RewindArchive(formatVersion: 2, createdAt: Date(), meetings: [missingAudio]), 7)
        ]
        for (manifest, expectedCode) in cases {
            let url = try archive(manifest, in: folder) { staging in
                let transcripts = staging.appendingPathComponent("transcripts", isDirectory: true)
                try FileManager.default.createDirectory(at: transcripts, withIntermediateDirectories: true)
                try Data("[]".utf8).write(to: staging.appendingPathComponent(entry.transcriptPath))
            }
            do {
                try await service.importArchive(from: url, onRestore: { _, _ in XCTFail("Restored invalid archive") },
                                                progress: { _, _ in })
                XCTFail("Accepted invalid archive")
            } catch {
                XCTAssertEqual((error as NSError).domain, "LocalRewindArchive")
                XCTAssertEqual((error as NSError).code, expectedCode)
                if manifest.formatVersion == 1 {
                    XCTAssertEqual(error.localizedDescription, "This Local Rewind archive version is unsupported.")
                }
                XCTAssertTrue(try database.meetings().isEmpty)
                XCTAssertFalse(FileManager.default.fileExists(atPath: service.recordingsDirectory.path))
            }
        }
    }

    @MainActor
    func testFailedDatabaseRestorePublishesOnlyCommittedMeetings() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = folder.appendingPathComponent("store.sqlite3")
        let database = RecorderDatabase(url: store)
        let service = MeetingArchiveService(recordingsDirectory: folder.appendingPathComponent("recordings"),
                                           temporaryDirectory: folder, database: database)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(store.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        XCTAssertEqual(sqlite3_exec(connection, """
            CREATE TRIGGER reject_restore BEFORE INSERT ON meetings WHEN NEW.title = 'Rejected'
            BEGIN SELECT RAISE(ABORT, 'injected failure'); END;
            """, nil, nil, nil), SQLITE_OK)
        var accepted = RewindArchiveMeeting(id: UUID(), title: "Accepted", date: Date(), duration: 1, appName: "Meeting",
                                           isTranscribed: false, microphone: nil, systemAudio: nil, combined: nil)
        let segments = [TranscriptSegment(id: UUID(), speaker: "You", text: "Restored transcript", startTime: 0, endTime: 1)]
        var rejected = accepted
        rejected.id = UUID()
        rejected.title = "Rejected"
        accepted.combined = "audio/\(accepted.id.uuidString)/combined.m4a"
        rejected.combined = "audio/\(rejected.id.uuidString)/combined.m4a"
        let audioData = Data("retry audio".utf8)
        let url = try archive(RewindArchive(formatVersion: 2, createdAt: Date(), meetings: [accepted, rejected]), in: folder) { staging in
            let transcripts = staging.appendingPathComponent("transcripts", isDirectory: true)
            try FileManager.default.createDirectory(at: transcripts, withIntermediateDirectories: true)
            for entry in [accepted, rejected] {
                try JSONEncoder().encode(segments).write(to: staging.appendingPathComponent(entry.transcriptPath))
                let audio = staging.appendingPathComponent(try XCTUnwrap(entry.combined))
                try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
                try audioData.write(to: audio)
            }
        }
        var restored: [UUID] = []
        do {
            try await service.importArchive(from: url, onRestore: { meeting, _ in restored.append(meeting.id) },
                                            progress: { _, status in XCTAssertNotEqual(status, "Import complete") })
            XCTFail("Ignored failed database write")
        } catch {
            XCTAssertEqual(restored, [accepted.id])
            XCTAssertEqual(try database.meetings().map(\.id), [accepted.id])
            XCTAssertEqual(try database.transcriptSegments(for: accepted.id), segments)
        }
        let acceptedAudio = service.recordingsDirectory.appendingPathComponent("\(accepted.id.uuidString)/combined.m4a")
        let rejectedAudio = service.recordingsDirectory.appendingPathComponent("\(rejected.id.uuidString)/combined.m4a")
        XCTAssertEqual(try Data(contentsOf: acceptedAudio), audioData)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rejectedAudio.path))
        XCTAssertEqual(sqlite3_exec(connection, "DROP TRIGGER reject_restore", nil, nil, nil), SQLITE_OK)
        try await service.importArchive(from: url, onRestore: { meeting, _ in restored.append(meeting.id) }, progress: { _, _ in })
        XCTAssertEqual(restored, [accepted.id, rejected.id])
        XCTAssertEqual(Set(try database.meetings().map(\.id)), Set([accepted.id, rejected.id]))
        XCTAssertEqual(try Data(contentsOf: acceptedAudio), audioData)
        XCTAssertEqual(try Data(contentsOf: rejectedAudio), audioData)
    }
}
