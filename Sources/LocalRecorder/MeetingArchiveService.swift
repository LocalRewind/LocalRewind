import CArchive
import Foundation

// shortcut: Archives omit summaries, notes, projects, and question history; extend the format before offering full-library backup.
struct RewindArchive: Codable, Sendable {
    var formatVersion: Int
    var createdAt: Date
    var meetings: [RewindArchiveMeeting]
}
struct RewindArchiveMeeting: Codable, Sendable {
    var id: UUID; var title: String; var date: Date; var duration: TimeInterval; var appName: String
    var isTranscribed: Bool; var syncOffsetMilliseconds: Double?
    var microphone: String?; var systemAudio: String?; var combined: String?
    var microphonePlacement: Double? = nil; var systemPlacement: Double? = nil
    // Reject embedded transcripts in version 2 manifests.
    var transcript: [TranscriptSegment]?

    var transcriptPath: String { "transcripts/\(id.uuidString).json" }
}

@MainActor
struct MeetingArchiveService {
    let recordingsDirectory: URL
    let temporaryDirectory: URL
    let database: RecorderDatabase
    private nonisolated static let manifestLimit = 128 * 1024 * 1024
    private nonisolated static let transcriptLimit = 128 * 1024 * 1024

    func exportArchive(meetings selected: [Meeting], transcripts: @escaping @MainActor @Sendable (Meeting) throws -> [TranscriptSegment], to destination: URL, includeSourceTracks: Bool,
                       progress: @escaping @MainActor @Sendable (Double?, String) -> Void) async throws {
        let entries = selected.map { meeting in
            let includeSources = includeSourceTracks || meeting.combinedURL == nil
            return RewindArchiveMeeting(id: meeting.id, title: meeting.title, date: meeting.date, duration: meeting.duration, appName: meeting.appName,
                isTranscribed: meeting.isTranscribed, syncOffsetMilliseconds: meeting.syncOffsetMilliseconds,
                microphone: includeSources && meeting.fileURL != nil ? "audio/\(meeting.id.uuidString)/microphone.m4a" : nil,
                systemAudio: includeSources && meeting.systemAudioURL != nil ? "audio/\(meeting.id.uuidString)/system.m4a" : nil,
                combined: meeting.combinedURL == nil ? nil : "audio/\(meeting.id.uuidString)/combined.m4a", microphonePlacement: meeting.microphonePlacement, systemPlacement: meeting.systemPlacement)
        }
        let sourceFiles = selected.flatMap { meeting -> [(URL, String)] in
            let includeSources = includeSourceTracks || meeting.combinedURL == nil
            var files: [(URL, String)] = []
            if includeSources, let url = meeting.fileURL { files.append((url, "audio/\(meeting.id.uuidString)/microphone.m4a")) }
            if includeSources, let url = meeting.systemAudioURL { files.append((url, "audio/\(meeting.id.uuidString)/system.m4a")) }
            if let url = meeting.combinedURL { files.append((url, "audio/\(meeting.id.uuidString)/combined.m4a")) }
            return files
        }
        let staging = temporaryDirectory.appendingPathComponent("LocalRewind-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        await progress(0, "Preparing archive…")
        try await Task.detached(priority: .utility) {
            let fm = FileManager.default
            try fm.createDirectory(at: staging.appendingPathComponent("transcripts", isDirectory: true), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            let manifestData = try encoder.encode(RewindArchive(formatVersion: 2, createdAt: Date(), meetings: entries))
            guard manifestData.count <= Self.manifestLimit else { throw Self.archiveError(5, "The archive manifest is too large.") }
            for (meeting, entry) in zip(selected, entries) {
                let data = try encoder.encode(try await transcripts(meeting))
                guard data.count <= Self.transcriptLimit else { throw Self.archiveError(5, "A meeting transcript is too large to export.") }
                try data.write(to: staging.appendingPathComponent(entry.transcriptPath))
            }
            for (index, item) in sourceFiles.enumerated() {
                let target = staging.appendingPathComponent(item.1)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: item.0, to: target)
                await progress(Double(index + 1) / Double(max(sourceFiles.count, 1)) * 0.8, "Copying audio (\(index + 1) of \(sourceFiles.count))…")
            }
            try manifestData.write(to: staging.appendingPathComponent("manifest.json"), options: .atomic)
            await progress(nil, "Compressing archive…")
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-c", "-k", "--sequesterRsrc", staging.path, destination.path]
            try process.run(); process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw NSError(domain: "LocalRewindArchive", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "Could not create the archive file."]) }
            await progress(1, "Export complete")
        }.value
    }

    func importArchive(from archiveURL: URL, skipDuplicates: Bool = true, onRestore: (Meeting, [TranscriptSegment]) -> Void,
                       progress: @escaping @MainActor @Sendable (Double?, String) -> Void) async throws {
        let staging = temporaryDirectory.appendingPathComponent("LocalRewind-Import-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        await progress(nil, "Opening archive…")
        let manifest = try await Task.detached(priority: .utility) {
            let fm = FileManager.default
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            let free = try staging.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
            let reserve = 256 * 1024 * 1024
            try Self.extractArchive(archiveURL, to: staging, budget: max(0, free - reserve))
            let manifestURL = staging.appendingPathComponent("manifest.json")
            let manifest = try JSONDecoder().decode(RewindArchive.self, from: Data(contentsOf: manifestURL))
            guard manifest.formatVersion == 2 else {
                throw Self.archiveError(2, "This Local Rewind archive version is unsupported.")
            }
            guard !manifest.meetings.isEmpty else {
                throw Self.archiveError(2, "This Local Rewind archive is invalid or empty.")
            }
            var seen = Set<UUID>()
            for entry in manifest.meetings {
                guard entry.duration >= 0, Int(exactly: entry.duration.rounded(.towardZero)) != nil else {
                    throw NSError(domain: "LocalRewindArchive", code: 8, userInfo: [NSLocalizedDescriptionKey: "The archive contains an invalid meeting duration."])
                }
                guard seen.insert(entry.id).inserted else { throw NSError(domain: "LocalRewindArchive", code: 6, userInfo: [NSLocalizedDescriptionKey: "The archive contains duplicate meeting records."]) }
                for (path, name) in [(entry.microphone, "microphone.m4a"), (entry.systemAudio, "system.m4a"), (entry.combined, "combined.m4a")] {
                    guard let path else { continue }
                    guard path == "audio/\(entry.id.uuidString)/\(name)", fm.fileExists(atPath: staging.appendingPathComponent(path).path) else {
                        throw NSError(domain: "LocalRewindArchive", code: 7, userInfo: [NSLocalizedDescriptionKey: "The archive is missing a required audio file or contains an invalid path."])
                    }
                }
                _ = try Self.readTranscript(entry, from: staging)
            }
            return manifest
        }.value
        await progress(0, "Restoring meetings…")
        let fm = FileManager.default
        var existing = Set(try database.meetings().map(\.id))
        let entries = manifest.meetings.filter { !skipDuplicates || !existing.contains($0.id) }
        let filesTotal = max(entries.reduce(0) { $0 + [$1.microphone, $1.systemAudio, $1.combined].compactMap { $0 }.count }, 1)
        var filesDone = 0
        for (entryIndex, entry) in entries.enumerated() {
            let transcript = try await Task.detached(priority: .utility) {
                try Self.readTranscript(entry, from: staging)
            }.value
            var id = entry.id
            if existing.contains(id) { id = UUID() }
            existing.insert(id)
            let destination = recordingsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
            do { try fm.createDirectory(at: destination, withIntermediateDirectories: true) }
            catch { throw Self.diskSpaceError(error) }
            var copiedFiles: [URL] = []
            var committed = false
            defer {
                if !committed {
                    for file in copiedFiles { try? fm.removeItem(at: file) }
                }
            }
            func restore(_ relativePath: String?, as name: String) async throws -> URL? {
                guard let relativePath else { return nil }
                let source = staging.appendingPathComponent(relativePath)
                let target = destination.appendingPathComponent(name)
                try await Task.detached(priority: .utility) {
                    do { try FileManager.default.moveItem(at: source, to: target) }
                    catch { throw Self.diskSpaceError(error) }
                }.value
                copiedFiles.append(target)
                filesDone += 1
                await progress(Double(filesDone) / Double(filesTotal), "Restoring audio (\(filesDone) of \(filesTotal))…")
                return target
            }
            let meeting = Meeting(id: id, title: entry.title, date: entry.date, duration: entry.duration, appName: entry.appName, fileURL: try await restore(entry.microphone, as: "microphone.m4a"), systemAudioURL: try await restore(entry.systemAudio, as: "system.m4a"), combinedURL: try await restore(entry.combined, as: "combined.m4a"), isTranscribed: entry.isTranscribed, syncOffsetMilliseconds: entry.syncOffsetMilliseconds, microphonePlacement: entry.microphonePlacement, systemPlacement: entry.systemPlacement)
            try database.saveTranscriptSegments(transcript, for: id, meeting: meeting)
            committed = true
            onRestore(meeting, transcript)
            await progress(Double(entryIndex + 1) / Double(entries.count), "Restoring meeting details…")
        }
        await progress(1, "Import complete")
    }

    private nonisolated static func readTranscript(_ entry: RewindArchiveMeeting, from staging: URL) throws -> [TranscriptSegment] {
        guard entry.transcript == nil else {
            throw archiveError(2, "The archive contains an invalid transcript record.")
        }
        let url = staging.appendingPathComponent(entry.transcriptPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw archiveError(7, "The archive is missing a meeting transcript.")
        }
        return try JSONDecoder().decode([TranscriptSegment].self, from: Data(contentsOf: url))
    }

    nonisolated static func extractArchive(_ source: URL, to staging: URL, budget: Int) throws {
        let invalid = archiveError(1, "This archive could not be opened or is damaged.")
        guard let reader = archive_read_new() else { throw invalid }
        defer { archive_read_free(reader) }
        let blockSize = 64 * 1024
        guard archive_read_support_format_zip_seekable(reader) == ARCHIVE_OK,
              archive_read_set_options(reader, "zip:!mac-ext") == ARCHIVE_OK,
              archive_read_open_filename(reader, source.path, blockSize) == ARCHIVE_OK else { throw invalid }

        let fm = FileManager.default
        var remaining = budget
        var buffer = Data(count: blockSize)
        var entry: OpaquePointer?
        while true {
            let status = archive_read_next_header(reader, &entry)
            if status == ARCHIVE_EOF { break }
            guard status == ARCHIVE_OK, let entry, let name = archive_entry_pathname(entry),
                  let path = String(validatingUTF8: name) else { throw invalid }
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            if parts.first == "__MACOSX" { continue }
            let type = Int32(archive_entry_filetype(entry))
            guard (type == S_IFREG || type == S_IFDIR), archive_entry_hardlink(entry) == nil else {
                throw archiveError(9, "The archive contains an unsupported file or link.")
            }

            let filePath = type == S_IFDIR && path.hasSuffix("/") ? String(path.dropLast()) : path
            let json = filePath == "manifest.json" ||
                (parts.count >= 2 && parts[0] == "transcripts" && parts[1].hasSuffix(".json") &&
                 UUID(uuidString: String(parts[1].dropLast(5)))?.uuidString == String(parts[1].dropLast(5)))
            let audio = parts.count >= 3 && parts[0] == "audio" &&
                UUID(uuidString: String(parts[1]))?.uuidString == String(parts[1]) &&
                ["microphone.m4a", "system.m4a", "combined.m4a"].contains(String(parts[2]))
            guard json || audio else { continue }
            guard type == S_IFREG,
                  filePath == "manifest.json" || (json && parts.count == 2) || (audio && parts.count == 3) else {
                throw archiveError(9, "An archive data file must be a regular file.")
            }

            let limit = filePath == "manifest.json" ? manifestLimit : (json ? transcriptLimit : Int.max)
            let tooLarge = archiveError(5, filePath == "manifest.json" ? "The archive manifest is too large." : "A meeting transcript is too large.")
            let declaredSize = archive_entry_size(entry)
            guard declaredSize <= limit else { throw tooLarge }
            // Account for each file and its directory entries even when the file is empty.
            let fileOverhead = 16 * 1024
            guard remaining >= fileOverhead, declaredSize <= remaining - fileOverhead else { throw diskSpaceError() }
            remaining -= fileOverhead

            let target = staging.appendingPathComponent(filePath)
            guard !fm.fileExists(atPath: target.path) else { throw invalid }
            do {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: target, options: .withoutOverwriting)
                let output = try FileHandle(forWritingTo: target)
                defer { try? output.close() }
                var fileBytes = 0
                while true {
                    let count = buffer.withUnsafeMutableBytes { archive_read_data(reader, $0.baseAddress, $0.count) }
                    guard count >= 0 else { throw invalid }
                    if count == 0 { break }
                    guard count <= limit - fileBytes else { throw tooLarge }
                    guard count <= remaining else { throw diskSpaceError() }
                    try output.write(contentsOf: buffer.prefix(count))
                    fileBytes += count
                    remaining -= count
                }
                try output.close()
            } catch {
                throw diskSpaceError(error)
            }
        }
    }

    private nonisolated static func archiveError(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "LocalRewindArchive", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private nonisolated static func diskSpaceError(_ error: Error? = nil) -> Error {
        if let error {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError ||
                nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC) { return diskSpaceError() }
            if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
               underlying.domain == NSPOSIXErrorDomain, underlying.code == Int(ENOSPC) { return diskSpaceError() }
            return error
        }
        return archiveError(10, "There isn’t enough free disk space to import this archive. Free up some space and try again.")
    }

}
