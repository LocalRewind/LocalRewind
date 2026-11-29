#if LOCAL_REWIND_PROFILING
import AVFoundation
import Foundation
import ProfilerTelemetry
import RecorderProfiling

@MainActor
enum MeetingMemoryStress {
    static func run(_ arguments: [String]) async -> Int32 {
        do { return try await exercise(arguments) ? 0 : 1 }
        catch {
            FileHandle.standardError.write(Data("Memory stress test: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }

    private static func exercise(_ arguments: [String]) async throws -> Bool {
        guard arguments.count >= 4, arguments.count.isMultiple(of: 2),
              let provider = AnsweringModel(rawValue: arguments[1]) else {
            throw failure("Expected a report path, apple or qwen3-4b, and one or more pairs of audio paths.")
        }
        guard #available(macOS 26.0, *) else { throw failure("Full stress testing requires macOS 26 or later.") }
        let files = FileManager.default
        let scratch = ProcessInfo.processInfo.environment["LOCAL_REWIND_STRESS_SCRATCH"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? files.temporaryDirectory
        let directory = scratch.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        let profiler = RecorderProfiler.shared
        try profiler.startStressCapture(to: URL(fileURLWithPath: arguments[0]))
        profiler.start()
        let passed = await runCases(Array(arguments.dropFirst(2)), provider: provider, directory: directory)
        try profiler.finishStressCapture()
        return passed
    }

    private static func runCases(_ tracks: [String], provider: AnsweringModel, directory: URL) async -> Bool {
        let database = RecorderDatabase(url: directory.appendingPathComponent("stress.sqlite3"))
        if let error = database.initializationError {
            print(error.localizedDescription)
            return false
        }
        let suite = "LocalRewind.MemoryStress.\(directory.lastPathComponent)"
        guard let defaults = UserDefaults(suiteName: suite) else { return false }
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = RecorderModel(database: database, libraryDirectory: directory, outputDirectory: directory, userDefaults: defaults)
        do {
            try model.libraryService.setAudioFolder(directory)
            try database.setDoubleSetting(1, for: "retrieval_enabled")
        } catch {
            print(error.localizedDescription)
            return false
        }
        model.answeringModel = provider
        if let error = model.transcriptionError {
            print(error)
            return false
        }
        MeetingAnsweringServiceFactory.configureMLXCacheLimit(bytes: MeetingModelConfiguration.defaultMLXCacheLimitBytes)
        var completed = 0
        var searchable: [UUID] = []
        for index in stride(from: 0, to: tracks.count, by: 2) {
            let id = UUID()
            let mic = URL(fileURLWithPath: tracks[index])
            let system = URL(fileURLWithPath: tracks[index + 1])
            let label = "Meeting \(index / 2 + 1)"
            let context = ProfileContext(meetingID: id, meetingLabel: label, step: label, provider: provider.rawValue)
            do {
                try await RecorderProfiler.$context.withValue(context) {
                    let duration = try await measured("Read audio metadata") {
                        max(try await audioDuration(of: mic), try await audioDuration(of: system))
                    }
                    print("\(label): \(Int(duration)) seconds")
                    try await measured("\(label) (\(Int(duration)) s)", kind: "case") {
                        let meeting = try await measured("Store and mix audio") {
                            let input = Meeting(id: id, title: "", date: Date(), duration: duration,
                                                appName: "Stress test", fileURL: mic, systemAudioURL: system)
                            guard let meeting = model.libraryService.insertRecording(input) else { throw failure("Could not insert meeting.") }
                            let audio = AudioRecordingService(outputDirectory: directory)
                            guard let mixed = await audio.makeCombinedRecording(meeting) else { throw failure("Could not mix the audio tracks.") }
                            let folder = model.libraryService.audioFolder(for: meeting)
                            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                            model.libraryService.attachInitialMix(mixed, to: id, in: folder)
                            return try database.meeting(id: id) ?? meeting
                        }
                        model.embeddingStatus = nil
                        model.transcribe(meeting)
                        await model.processingService.waitUntilIdle()
                        let states = model.processingStates[id] ?? [:]
                        var failures = MeetingProcessingStep.allCases.compactMap { step -> String? in
                            guard states[step] != .complete else { return nil }
                            return "\(step.title): \(states[step]?.displayText ?? "missing")"
                        }
                        if let error = model.embeddingStatus { failures.append(error) }
                        guard let saved = try database.meeting(id: id) else { throw failure("Missing saved meeting.") }
                        if states[.transcript] == .complete, model.embeddingStatus == nil {
                            searchable.append(id)
                            if let error = await attempt("Ask about meeting", {
                                try await ask(model, ids: [id], key: "stress:\(id)")
                            }) { failures.append(error) }
                        }
                        if let error = await attempt("Export notes PDF", {
                            let notes = model.timeline(for: saved)
                            let summary = model.summary(for: saved)
                            guard summary != nil || !notes.isEmpty else { throw failure("No summary or notes to export.") }
                            let pdf = try MeetingNotesPDF.data(title: saved.title, date: saved.date, duration: model.formatted(duration),
                                                               summary: summary, notes: notes)
                            try pdf.write(to: directory.appendingPathComponent("notes.pdf"))
                        }) { failures.append(error) }
                        let archive = directory.appendingPathComponent("\(id).lrew")
                        if let error = await attempt("Export meeting archive", {
                            try await model.exportArchive(meetings: [saved], to: archive, includeSourceTracks: true) { _, _ in }
                        }) {
                            failures.append(error)
                        } else if let error = await attempt("Restore meeting archive", {
                            let restoredDatabase = RecorderDatabase(url: directory.appendingPathComponent("restored.sqlite3"))
                            let restore = MeetingArchiveService(recordingsDirectory: directory.appendingPathComponent("Restored"),
                                                                temporaryDirectory: directory, database: restoredDatabase)
                            var restored = false
                            try await restore.importArchive(from: archive, onRestore: { _, segments in
                                restored = !segments.isEmpty
                            }) { _, _ in }
                            guard restored else { throw failure("Archive did not restore a transcript.") }
                        }) { failures.append(error) }
                        if !failures.isEmpty { throw failure(failures.joined(separator: "; ")) }
                    }
                }
                completed += 1
            } catch { print("\(label) failed: \(error.localizedDescription)") }
        }
        if searchable.count > 1 {
            do {
                let context = ProfileContext(step: "Across meetings", provider: provider.rawValue)
                try await RecorderProfiler.$context.withValue(context) {
                    try await measured("Ask across meetings") { try await ask(model, ids: searchable, key: "stress:project") }
                }
            } catch {
                print("Ask across meetings failed: \(error.localizedDescription)")
                return false
            }
        }
        return completed == tracks.count / 2
    }

    private static func audioDuration(of url: URL) async throws -> Double {
        let seconds = try await AVURLAsset(url: url).load(.duration).seconds
        guard seconds.isFinite, seconds > 0, seconds < Double(Int.max) else { throw failure("Invalid audio duration.") }
        return seconds
    }

    private static func ask(_ model: RecorderModel, ids: [UUID], key: String) async throws {
        let scope = model.askQuestionScope(for: key, meetingIDs: ids)
        scope.submit("What decisions and action items were discussed?")
        while scope.isWorking { try await Task.sleep(for: .milliseconds(100)) }
        guard let item = scope.items.last, item.answer?.isEmpty == false, scope.historyError == nil else {
            throw failure(scope.historyError ?? scope.items.last?.error ?? "No answer was generated.")
        }
    }

    private static func attempt(_ label: String, _ operation: @MainActor () async throws -> Void) async -> String? {
        do {
            try await measured(label, operation)
            return nil
        } catch { return "\(label): \(error.localizedDescription)" }
    }

    private static func measured<T>(_ label: String, kind: String = "stress step", _ operation: @MainActor () async throws -> T) async throws -> T {
        let profiler = RecorderProfiler.shared
        let span = profiler.begin(kind: kind, label: label)
        do {
            let result = try await operation()
            profiler.end(span, outcome: "Complete")
            return result
        } catch {
            profiler.end(span, outcome: "Failed: \(error.localizedDescription)")
            throw error
        }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "LocalRewind.MemoryStress", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
#endif
