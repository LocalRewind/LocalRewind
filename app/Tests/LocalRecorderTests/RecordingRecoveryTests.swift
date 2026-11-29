import AVFoundation
import Foundation
import XCTest
@testable import LocalRecorder

final class RecordingRecoveryTests: XCTestCase {
    @MainActor
    func testRecordingsStartedWithinSameSecondKeepIndependentAudioFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = AudioRecordingService(outputDirectory: directory)
        let firstStarted = Date(timeIntervalSince1970: 1_234.1)
        let secondStarted = Date(timeIntervalSince1970: 1_234.9)
        let firstMicrophone = service.microphoneURL(started: firstStarted)
        let secondMicrophone = service.microphoneURL(started: secondStarted)
        XCTAssertNotEqual(firstMicrophone, secondMicrophone)

        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buffer.frameLength = 4_800
        buffer.floatChannelData![0].initialize(repeating: 0.25, count: 4_800)
        for url in [firstMicrophone, secondMicrophone] {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: 1
            ])
            try file.write(from: buffer)
        }
        let firstMicrophoneData = try Data(contentsOf: firstMicrophone)
        let firstMeeting = Meeting(id: UUID(), title: "Meeting", date: firstStarted, duration: 0.1, appName: "Meeting",
                                   fileURL: firstMicrophone, systemAudioURL: firstMicrophone)
        let secondMeeting = Meeting(id: UUID(), title: "Meeting", date: secondStarted, duration: 0.1, appName: "Meeting",
                                    fileURL: secondMicrophone, systemAudioURL: secondMicrophone)
        async let firstExport = service.makeCombinedRecording(firstMeeting)
        async let secondExport = service.makeCombinedRecording(secondMeeting)
        let (firstResult, secondResult) = await (firstExport, secondExport)
        let firstCombined = try XCTUnwrap(firstResult)
        let secondCombined = try XCTUnwrap(secondResult)
        XCTAssertEqual(Set([firstMicrophone, secondMicrophone, firstCombined, secondCombined]).count, 4)
        for url in [firstCombined, secondCombined] {
            XCTAssertGreaterThan(try AVAudioFile(forReading: url).length, 0)
        }
        let meeting = Meeting(id: UUID(), title: "Meeting", date: firstStarted, duration: 0.1, appName: "Meeting",
                              fileURL: firstMicrophone, systemAudioURL: secondMicrophone, combinedURL: firstCombined)
        let adjustedFolder = directory.appendingPathComponent("adjusted")
        let adjusted = try await service.exportAdjustedRecording(meeting: meeting, microphoneOffsetMilliseconds: -20,
                                                                 folder: adjustedFolder)
        XCTAssertGreaterThan(try AVAudioFile(forReading: adjusted).length, 0)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: adjustedFolder.path)),
                       [adjusted.lastPathComponent])
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)),
                       Set([firstMicrophone, secondMicrophone, firstCombined, secondCombined, adjustedFolder].map(\.lastPathComponent)))
        XCTAssertEqual(try Data(contentsOf: firstMicrophone), firstMicrophoneData)
    }

    @MainActor
    func testSourceRecordingIsSavedBeforeMixAndKeepsEditsWhenMixAttaches() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let databaseURL = folder.appendingPathComponent("test.sqlite3")
        let database = RecorderDatabase(url: databaseURL)
        let library = MeetingLibraryService(database: database, libraryDirectory: folder)
        let microphone = folder.appendingPathComponent("microphone.m4a")
        let system = folder.appendingPathComponent("system.m4a")
        let recording = Meeting(id: UUID(), title: "Meeting", date: Date(), duration: 30, appName: "Meeting",
                                fileURL: microphone, systemAudioURL: system, combinedURL: nil)
        let inserted = try XCTUnwrap(library.insertRecording(recording))
        let beforeMix = try XCTUnwrap(RecorderDatabase(url: databaseURL).meetings().first)
        XCTAssertEqual(beforeMix.fileURL, microphone)
        XCTAssertEqual(beforeMix.systemAudioURL, system)
        XCTAssertNil(beforeMix.combinedURL)

        library.renameMeeting(inserted.id, title: "Renamed during export")
        let source = folder.appendingPathComponent("mix-temp.m4a")
        try Data([1]).write(to: source)
        library.attachInitialMix(source, to: inserted.id, in: folder)

        let afterMix = try XCTUnwrap(RecorderDatabase(url: databaseURL).meetings().first)
        XCTAssertEqual(afterMix.databaseEntryNumber, inserted.databaseEntryNumber)
        XCTAssertEqual(afterMix.title, "Renamed during export")
        XCTAssertEqual(afterMix.combinedURL?.path, folder.appendingPathComponent("combined.m4a").path)
        XCTAssertEqual(library.meetings.first?.combinedURL?.path, afterMix.combinedURL?.path)

        library.delete(afterMix)
        try Data([1]).write(to: source)
        library.attachInitialMix(source, to: inserted.id, in: folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(try database.meetings().isEmpty)
    }

    func testSurvivingAudioTrackPersistsWithoutOtherSource() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("test.sqlite3")
        let database = RecorderDatabase(url: databaseURL)
        for microphoneAvailable in [false, true] {
            let audioURL = directory.appendingPathComponent(microphoneAvailable ? "microphone.m4a" : "system.m4a")
            let meeting = Meeting(id: UUID(), title: "Meeting", date: Date(), duration: 30, appName: "Meeting",
                                  fileURL: microphoneAvailable ? audioURL : nil,
                                  systemAudioURL: microphoneAvailable ? nil : audioURL,
                                  combinedURL: nil)
            _ = try XCTUnwrap(database.insertRecording(meeting))
            let saved = try XCTUnwrap(RecorderDatabase(url: databaseURL).meetings().first { $0.id == meeting.id })
            XCTAssertEqual(saved.fileURL, meeting.fileURL)
            XCTAssertEqual(saved.systemAudioURL, meeting.systemAudioURL)
            XCTAssertEqual(saved.combinedURL ?? saved.systemAudioURL ?? saved.fileURL, audioURL)
        }
    }

    func testWriteFailureReportsOnceAndPreservesEarlierAudio() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128))
        buffer.frameLength = 128
        buffer.floatChannelData![0].initialize(repeating: 0, count: 128)
        var file: AVAudioFile? = try AVAudioFile(forWriting: url, settings: format.settings)
        var attempts = 0
        var failures = 0
        var writer: CaptureAudioWriter? = CaptureAudioWriter(write: { buffer in
            attempts += 1
            if attempts == 3 { throw CocoaError(.fileWriteOutOfSpace) }
            try file!.write(from: buffer)
        }, onFailure: { _ in failures += 1 })
        writer?.write(buffer)
        writer?.write(buffer)
        writer?.write(buffer)
        XCTAssertEqual(failures, 1)
        writer?.write(buffer)
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(writer?.hasAudio, true)
        writer = nil
        file = nil
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 256)
    }

    func testStopCancelsPendingSystemCaptureStart() async {
        let capture = SystemAudioCapture()
        let recording = await capture.stop()
        XCTAssertNil(recording)
        do {
            try await capture.start()
            XCTFail("Stopped capture must not start later")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}
