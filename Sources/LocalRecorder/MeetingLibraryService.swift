import Foundation
import Combine
import Darwin

@MainActor
final class MeetingLibraryService: ObservableObject {
    private let database: RecorderDatabase
    private let libraryDirectory: URL
    private let userDefaults: UserDefaults
    private static let audioFolderKey = "recordingAudioFolder"
#if LOCAL_REWIND_APP_STORE
    private static let bookmarksKey = "recordingFolderBookmarks"
    private var accessedFolders: [URL] = []
#endif
    var onError: ((String) -> Void)?
    var onDelete: ((Meeting) -> Void)?
    var onProjectMeetingRemoved: ((UUID) -> Void)?
    var onTranscriptRestored: ((UUID) -> Void)?

    init(database: RecorderDatabase, libraryDirectory: URL, userDefaults: UserDefaults = .standard) {
        self.database = database
        self.libraryDirectory = libraryDirectory
        self.userDefaults = userDefaults
        self.customAudioFolder = userDefaults.string(forKey: Self.audioFolderKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
#if LOCAL_REWIND_APP_STORE
        // Existing recordings can still live in a previously selected folder.
        var bookmarks = userDefaults.dictionary(forKey: Self.bookmarksKey) as? [String: Data] ?? [:]
        for (path, data) in bookmarks {
            var stale = false
            guard let folder = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                                        relativeTo: nil, bookmarkDataIsStale: &stale),
                  folder.startAccessingSecurityScopedResource() else { continue }
            accessedFolders.append(folder)
            if path == customAudioFolder?.path { customAudioFolder = folder }
            if stale, let refreshed = try? folder.bookmarkData(options: .withSecurityScope) {
                bookmarks[path] = refreshed
                userDefaults.set(bookmarks, forKey: Self.bookmarksKey)
            }
        }
#endif
    }

#if LOCAL_REWIND_APP_STORE
    deinit {
        for folder in accessedFolders { folder.stopAccessingSecurityScopedResource() }
    }
#endif

    @Published private(set) var customAudioFolder: URL?

    func setAudioFolder(_ folder: URL?) throws {
        if let folder {
            let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isWritableKey])
            guard values.isDirectory == true, values.isWritable == true else {
                throw CocoaError(.fileWriteNoPermission)
            }
#if LOCAL_REWIND_APP_STORE
            var bookmarks = userDefaults.dictionary(forKey: Self.bookmarksKey) as? [String: Data] ?? [:]
            bookmarks[folder.path] = try folder.bookmarkData(options: .withSecurityScope)
            userDefaults.set(bookmarks, forKey: Self.bookmarksKey)
#endif
        }
        userDefaults.set(folder?.path, forKey: Self.audioFolderKey)
        customAudioFolder = folder
    }
    func insertRecording(_ meeting: Meeting) -> Meeting? {
        guard let inserted = database.insertRecording(meeting) else { return nil }
        meetings.insert(inserted, at: 0)
        return inserted
    }
    func attachInitialMix(_ source: URL, to meetingID: UUID, in folder: URL) {
        let files = FileManager.default
        guard var meeting = meetings.first(where: { $0.id == meetingID }), meeting.combinedURL == nil else {
            try? files.removeItem(at: source)
            return
        }
        let destination = folder.appendingPathComponent("combined.m4a")
        let mixURL: URL
        do {
            try files.moveItem(at: source, to: destination)
            mixURL = destination
        } catch {
            mixURL = source
        }
        meeting.combinedURL = mixURL
        guard persistMeeting(meeting) else {
            try? files.removeItem(at: mixURL)
            return
        }
        publishUpdatedMeeting(meeting)
    }

    func saveTranscriptSegments(_ segments: [TranscriptSegment], for id: UUID, meeting: Meeting) throws {
        try database.saveTranscriptSegments(segments, for: id, meeting: meeting)
        publishUpdatedMeeting(meeting)
        cacheTranscriptSegments(segments, for: id)
    }
    func loadStoredMeetings() {
        do { meetings = try database.meetings() }
        catch { onError?(error.localizedDescription) }
    }
    private func persist(_ write: () throws -> Void) -> Bool {
        do { try write(); return true }
        catch { onError?(error.localizedDescription); return false }
    }
    @Published private(set) var meetings: [Meeting] = []
    @Published private(set) var projects: [RecorderProject] = []
    @Published private(set) var meetingIDsByProject: [UUID: Set<UUID>] = [:]
    @Published private(set) var transcripts: [UUID: [TranscriptSegment]] = [:]
    func setIndividualSyncOffset(for meetingID: UUID, offsetMilliseconds: Double?) {
        guard let index = meetings.firstIndex(where: { $0.id == meetingID }) else { return }
        var updated = meetings[index]
        updated.syncOffsetMilliseconds = offsetMilliseconds
        guard persistMeeting(updated) else { return }
        meetings[index] = updated
    }

    func renameMeeting(_ meetingID: UUID, title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let index = meetings.firstIndex(where: { $0.id == meetingID }) else { return }
        var updated = meetings[index]
        updated.title = title
        updated.titleState = .custom
        guard persistMeeting(updated) else { return }
        meetings[index] = updated
    }

    private var archiveService: MeetingArchiveService {
        MeetingArchiveService(recordingsDirectory: recordingsDirectory,
                              temporaryDirectory: FileManager.default.temporaryDirectory, database: database)
    }

    func exportArchive(meetings selected: [Meeting], to destination: URL, includeSourceTracks: Bool,
                       progress: @escaping @MainActor @Sendable (Double?, String) -> Void) async throws {
        try await archiveService.exportArchive(meetings: selected, transcripts: { try self.transcript(for: $0) }, to: destination,
                                               includeSourceTracks: includeSourceTracks, progress: progress)
    }

    func importArchive(from archiveURL: URL, skipDuplicates: Bool = true, progress: @escaping @MainActor @Sendable (Double?, String) -> Void) async throws {
        try await archiveService.importArchive(from: archiveURL, skipDuplicates: skipDuplicates, onRestore: { meeting, segments in
            meetings.insert(meeting, at: 0)
            if !segments.isEmpty {
                onTranscriptRestored?(meeting.id)
            }
        }, progress: progress)
    }

    func delete(_ meeting: Meeting) {
        let files = FileManager.default
        let audioURLs = [meeting.fileURL, meeting.systemAudioURL, meeting.combinedURL].compactMap { $0 }
        let defaultFolder = defaultAudioFolder.appendingPathComponent(meeting.id.uuidString, isDirectory: true)
        let urls = [defaultFolder] + audioURLs.filter {
            !$0.standardizedFileURL.path.hasPrefix(defaultFolder.standardizedFileURL.path + "/")
        }
        var staged: [(original: URL, backup: URL)] = []
        do {
            try database.deleteMeeting(id: meeting.id) {
                for url in urls {
                    let backup = url.deletingLastPathComponent().appendingPathComponent(".delete-\(UUID())")
                    do {
                        try files.moveItem(at: url, to: backup)
                        staged.append((url, backup))
                    } catch CocoaError.fileNoSuchFile {
                        continue
                    } catch CocoaError.fileReadNoSuchFile {
                        continue
                    } catch {
                        throw NSError(domain: "MeetingLibraryService", code: 1, userInfo: [
                            NSLocalizedDescriptionKey: "\(url.path): \(error.localizedDescription)"
                        ])
                    }
                }
            }
        } catch {
            var failures = [error.localizedDescription]
            for (original, backup) in staged.reversed() {
                do { try files.moveItem(at: backup, to: original) }
                catch { failures.append("Could not restore \(original.path). Backup: \(backup.path). \(error.localizedDescription)") }
            }
            onError?("Could not delete the meeting.\n" + failures.joined(separator: "\n"))
            return
        }

        var cleanupFailures: [String] = []
        for (_, backup) in staged {
            do { try files.removeItem(at: backup) }
            catch { cleanupFailures.append("\(backup.path): \(error.localizedDescription)") }
        }
        for folder in Set(audioURLs.map({ $0.deletingLastPathComponent() }))
            where folder.lastPathComponent == meeting.id.uuidString {
            _ = rmdir(folder.path)
        }
        if !cleanupFailures.isEmpty {
            onError?("The meeting was deleted, but some staged files could not be removed.\n" + cleanupFailures.joined(separator: "\n"))
        }
        onDelete?(meeting)
        meetings.removeAll { $0.id == meeting.id }
        transcripts.removeValue(forKey: meeting.id)
        for projectID in meetingIDsByProject.keys {
            meetingIDsByProject[projectID]?.remove(meeting.id)
        }
    }

    func transcript(for meeting: Meeting) throws -> [TranscriptSegment] {
        if let cached = transcripts[meeting.id] { return cached }
        return try database.transcriptSegments(for: meeting.id)
    }

    func loadProjects() {
        do {
            let storedProjects = try database.projects()
            let storedMembership = try database.projectMeetingIDs()
            projects = storedProjects
            meetingIDsByProject = storedMembership
        } catch { onError?(error.localizedDescription) }
    }
    func persistMeeting(_ meeting: Meeting) -> Bool {
        persist {
            guard database.upsert(meeting) else { throw database.databaseError() }
        }
    }

    var defaultAudioFolder: URL {
        libraryDirectory.appendingPathComponent("Recordings", isDirectory: true)
    }

    var recordingsDirectory: URL { customAudioFolder ?? defaultAudioFolder }

    func meetingDirectory(for id: UUID) -> URL {
        recordingsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func audioFolder(for meeting: Meeting) -> URL {
        [meeting.combinedURL, meeting.fileURL, meeting.systemAudioURL].compactMap { $0?.deletingLastPathComponent() }
            .first { $0.lastPathComponent == meeting.id.uuidString }
            ?? defaultAudioFolder.appendingPathComponent(meeting.id.uuidString, isDirectory: true)
    }

    func addProject(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let project = RecorderProject(name: trimmed)
        guard persist({ try database.upsert(project) }) else { return }
        projects.append(project)
    }
    func renameProject(_ projectID: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = projects.firstIndex(where: { $0.id == projectID }) else { return }
        var project = projects[index]
        project.name = trimmed
        guard persist({ try database.upsert(project) }) else { return }
        projects[index] = project
    }
    func deleteProject(_ projectID: UUID) {
        let meetingIDs = meetingIDsByProject[projectID] ?? []
        for meetingID in meetingIDs {
            if let meeting = meetings.first(where: { $0.id == meetingID }) { delete(meeting) }
        }
        guard !meetings.contains(where: { meetingIDs.contains($0.id) }),
              persist({ try database.deleteProject(id: projectID) }) else { return }
        projects.removeAll { $0.id == projectID }
        meetingIDsByProject.removeValue(forKey: projectID)
    }
    func addMeeting(_ meetingID: UUID, to projectID: UUID) {
        guard persist({ try database.addMeeting(meetingID, to: projectID) }) else { return }
        updateRemovedMemberships(for: meetingID, keeping: projectID)
        meetingIDsByProject[projectID, default: []].insert(meetingID)
    }

    func removeMeetingFromProjects(_ meetingID: UUID) {
        guard persist({ try database.removeMeetingFromProjects(meetingID) }) else { return }
        updateRemovedMemberships(for: meetingID)
    }

    private func updateRemovedMemberships(for meetingID: UUID, keeping destination: UUID? = nil) {
        for (projectID, meetingIDs) in meetingIDsByProject where projectID != destination && meetingIDs.contains(meetingID) {
            onProjectMeetingRemoved?(projectID)
            meetingIDsByProject[projectID]?.remove(meetingID)
        }
    }
    func cacheTranscriptSegments(_ segments: [TranscriptSegment], for meetingID: UUID) {
        transcripts[meetingID] = segments
    }
    func publishUpdatedMeeting(_ meeting: Meeting) {
        guard let index = meetings.firstIndex(where: { $0.id == meeting.id }) else { return }
        meetings[index] = meeting
    }
}
