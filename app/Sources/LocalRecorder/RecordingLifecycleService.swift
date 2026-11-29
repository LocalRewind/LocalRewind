import AVFoundation
import Combine

@MainActor
final class RecordingLifecycleService: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var systemAudioError: String?
    @Published var recordingError: String?
    @Published private(set) var isPaused = false

    @Published private(set) var unsavedRecordings: [Meeting] = []
    @Published private(set) var recoveryError: String?

    var activeAppName: () -> String = { "No meeting detected" }
    var onSessionChanged: (() -> Void)?
    var onRecordingFailed: (() -> Void)?
    var onRecordingSaved: ((Meeting) -> Void)?
    private let audioService: AudioRecordingService
    private let libraryService: MeetingLibraryService
    private let recoveryDirectory: URL
    private var outputDirectory: URL { audioService.outputDirectory }

    init(audioService: AudioRecordingService, libraryService: MeetingLibraryService, recoveryDirectory: URL) {
        self.audioService = audioService
        self.libraryService = libraryService
        self.recoveryDirectory = recoveryDirectory
        do {
            let files = try FileManager.default.contentsOfDirectory(at: recoveryDirectory, includingPropertiesForKeys: nil)
            for file in files where file.pathExtension == "json" {
                do {
                    let meeting = try JSONDecoder().decode(Meeting.self, from: Data(contentsOf: file))
                    if libraryService.meetings.contains(where: { $0.id == meeting.id }) {
                        try FileManager.default.removeItem(at: file)
                    } else {
                        unsavedRecordings.append(meeting)
                    }
                } catch {
                    recoveryError = "Could not read or clean up saved recording recovery details."
                }
            }
            unsavedRecordings.sort { $0.date < $1.date }
        } catch CocoaError.fileReadNoSuchFile {
            // No recovery details have been saved yet.
        } catch {
            recoveryError = "Could not open saved recording recovery details."
        }
    }

    private let recordingSaves = PendingRecordingSaves()
    private var preparingToQuit = false
    private var isStartingRecording = false
    private var microphoneCapture: MicrophoneAudioCapture?
    private var systemCapture: SystemAudioCapture?
    private(set) var recordingStartedAt: Date?
    private(set) var recordingSessionID: String?
    private var pausedAt: Date?
    private var totalPausedDuration: TimeInterval = 0
    private var elapsedTimer: Timer?

    func startRecording() {
        guard !preparingToQuit, !isRecording, !isStartingRecording else { return }
        isStartingRecording = true
        recordingError = nil
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            Task { @MainActor in
                guard let self else { return }
                defer { self.isStartingRecording = false }
                guard !self.preparingToQuit, !self.isRecording else { return }
                guard granted else {
                    self.reportRecordingError("Allow microphone access in Settings, then start recording again.")
                    return
                }
                self.beginRecording()
            }
        }
    }

    private func reportRecordingError(_ message: String) {
        recordingError = message
        if !preparingToQuit { onRecordingFailed?() }
    }

    private func beginRecording() {
        guard !preparingToQuit, !isRecording else { return }
        let url = audioService.microphoneURL(started: Date())
        do {
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
            let sessionID = UUID().uuidString
            let onFailure: @Sendable (Error) -> Void = { [weak self] error in
                Task { @MainActor in
                    guard let self, self.recordingSessionID == sessionID else { return }
                    self.stopRecording(captureFailure: error.localizedDescription)
                }
            }
            let microphoneCapture = MicrophoneAudioCapture(url: url, onFailure: onFailure)
            do {
                try microphoneCapture.start()
            } catch {
                reportRecordingError("Could not start microphone recording. Check your input device and try again. \(error.localizedDescription)")
                return
            }
            self.microphoneCapture = microphoneCapture
            let capture = SystemAudioCapture(outputDirectory: outputDirectory, onFailure: onFailure)
            systemCapture = capture
            systemAudioError = nil
            Task { [weak self] in
                do {
                    try await capture.start()
                } catch {
                    await MainActor.run {
                        guard let self, self.isRecording, self.systemCapture === capture else { return }
                        self.systemAudioError = error.localizedDescription
                    }
                }
            }
            recordingStartedAt = Date()
            recordingSessionID = sessionID
            onSessionChanged?()
            pausedAt = nil
            totalPausedDuration = 0
            elapsed = 0
            isRecording = true
            elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let started = self.recordingStartedAt else { return }
                    let currentPause = self.pausedAt.map { Date().timeIntervalSince($0) } ?? 0
                    self.elapsed = Date().timeIntervalSince(started) - self.totalPausedDuration - currentPause
                }
            }
            if let elapsedTimer {
                RunLoop.main.add(elapsedTimer, forMode: .common)
            }
        } catch {
            reportRecordingError("Could not create the recording folder. \(error.localizedDescription)")
        }
    }

    func finishRecordingBeforeTermination() async {
        preparingToQuit = true
        stopRecording()
        await recordingSaves.waitForAll()
    }

    func stopRecording(captureFailure: String? = nil) {
        guard let started = recordingStartedAt else { return }
        let microphoneRecording = microphoneCapture?.stop()
        elapsedTimer?.invalidate(); elapsedTimer = nil
        let currentPause = pausedAt.map { Date().timeIntervalSince($0) } ?? 0
        let duration = Date().timeIntervalSince(started) - totalPausedDuration - currentPause
        let appName = activeAppName()
        let app = appName == "No meeting detected" ? "Meeting" : appName
        let microphoneURL = microphoneRecording?.url
        let meetingID = UUID()
        let meetingFolder = libraryService.meetingDirectory(for: meetingID)
        let systemCapture = self.systemCapture
        self.microphoneCapture = nil; self.systemCapture = nil; recordingStartedAt = nil; pausedAt = nil; totalPausedDuration = 0; isPaused = false; isRecording = false
        recordingSessionID = nil
        onSessionChanged?()
        recordingSaves.add { [self] in
            let systemRecording = await systemCapture?.stop()
            guard microphoneRecording != nil || systemRecording != nil else {
                self.reportRecordingError(captureFailure.map { "Recording stopped. No usable audio was captured. \($0)" } ?? "No usable audio was captured. Check your input device and try again.")
                return
            }
            try? FileManager.default.createDirectory(at: meetingFolder, withIntermediateDirectories: true)
            let managedMicrophoneURL = microphoneURL.flatMap { _ in meetingFolder.appendingPathComponent("microphone.m4a") }
            if let managedMicrophoneURL, let microphoneURL { try? FileManager.default.moveItem(at: microphoneURL, to: managedMicrophoneURL) }
            let savedMicrophoneURL = managedMicrophoneURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? microphoneURL
            let systemURL: URL? = systemRecording.flatMap { recording -> URL? in
                let destination = meetingFolder.appendingPathComponent("system.m4a")
                try? FileManager.default.removeItem(at: destination)
                try? FileManager.default.moveItem(at: recording.url, to: destination)
                return FileManager.default.fileExists(atPath: destination.path) ? destination : recording.url
            }
            let earliest = min(microphoneRecording?.firstHostTime ?? 0, systemRecording?.firstHostTime ?? 0)
            let micPlacement = self.audioService.compositionTime(from: microphoneRecording?.firstHostTime, relativeTo: earliest).seconds
            let sysPlacement = self.audioService.compositionTime(from: systemRecording?.firstHostTime, relativeTo: earliest).seconds
            let hasAlignment = microphoneRecording?.firstHostTime != nil && systemRecording?.firstHostTime != nil
            let recording = Meeting(id: meetingID, title: "Meeting", date: started, duration: duration, appName: app,
                                    fileURL: savedMicrophoneURL, systemAudioURL: systemURL, combinedURL: nil,
                                    microphonePlacement: hasAlignment ? micPlacement : 0,
                                    systemPlacement: hasAlignment ? sysPlacement : 0)
            guard await self.addRecordingToLibrary(recording, in: meetingFolder) else {
                if !self.preparingToQuit { self.onRecordingFailed?() }
                return
            }
            guard let meeting = self.libraryService.meetings.first(where: { $0.id == meetingID }) else { return }
            var warning: String?
            if let captureFailure {
                warning = "Recording stopped early. Partial audio was saved. \(captureFailure)"
            } else if savedMicrophoneURL == nil {
                warning = "System audio was saved. The microphone captured no usable audio. Check your input device."
            }
            if [savedMicrophoneURL, systemURL, meeting.combinedURL].compactMap({ $0 }).contains(where: { $0.deletingLastPathComponent().standardizedFileURL.path != meetingFolder.standardizedFileURL.path }) {
                let storageWarning = "Some audio remains in working storage because it could not be moved to the recordings folder."
                warning = warning.map { "\($0) \(storageWarning)" } ?? storageWarning
            }
            if let warning { self.reportRecordingError(warning) }
        }
    }

    func retryAddingRecording(_ id: UUID) {
        recordingSaves.add { [self] in
            guard let recording = unsavedRecordings.first(where: { $0.id == id }) else { return }
            await addRecordingToLibrary(recording, in: libraryService.meetingDirectory(for: id))
        }
    }

    @discardableResult
    func addRecordingToLibrary(_ recording: Meeting, in meetingFolder: URL) async -> Bool {
        let recoveryFile = recoveryDirectory.appendingPathComponent("\(recording.id.uuidString).json")
        let existing = libraryService.meetings.first { $0.id == recording.id }
        guard let savedMeeting = existing ?? libraryService.insertRecording(recording) else {
            if !unsavedRecordings.contains(where: { $0.id == recording.id }) {
                unsavedRecordings.append(recording)
            }
            do {
                try FileManager.default.createDirectory(at: recoveryDirectory, withIntermediateDirectories: true)
                try JSONEncoder().encode(recording).write(to: recoveryFile, options: .atomic)
            } catch {
                recoveryError = "Could not save recovery details. Reveal the audio or retry before quitting."
            }
            return false
        }
        unsavedRecordings.removeAll { $0.id == recording.id }
        do {
            try FileManager.default.removeItem(at: recoveryFile)
        } catch CocoaError.fileNoSuchFile {
        } catch {
            recoveryError = "Could not clean up saved recording recovery details."
        }
        guard existing == nil else { return true }
        if !preparingToQuit { onRecordingSaved?(savedMeeting) }
        if let combinedTempURL = await audioService.makeCombinedRecording(recording) {
            libraryService.attachInitialMix(combinedTempURL, to: recording.id, in: meetingFolder)
        }
        return true
    }

    func pauseRecording() {
        guard isRecording, !isPaused else { return }
        microphoneCapture?.pause()
        systemCapture?.pause()
        pausedAt = Date()
        isPaused = true
    }

    func resumeRecording() {
        guard isRecording, isPaused else { return }
        if let pausedAt { totalPausedDuration += Date().timeIntervalSince(pausedAt) }
        self.pausedAt = nil
        microphoneCapture?.resume()
        systemCapture?.resume()
        isPaused = false
    }

}
