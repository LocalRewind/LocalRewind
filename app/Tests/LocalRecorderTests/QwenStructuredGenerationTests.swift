import XCTest
import MLX
import MLXLMCommon
@testable import LocalRecorder

final class QwenStructuredGenerationTests: XCTestCase {
    func testTemperatureSamplingVariesAllowedTokensAndPreservesGrammarMask() {
        let logits = MLXArray([Float(0), 1, 100])
        let mask = MLXArray([Float(0), 0, -.infinity])
        let sampler = CategoricalSampler(temperature: MeetingModelConfiguration.qwenNotesTemperature, seed: 42)
        var counts = [Int](repeating: 0, count: 3)
        for _ in 0..<256 {
            let token = TemperatureGuidedGenerationLoop.sample(logits: logits, mask: mask,
                bias: nil, sampler: sampler).item(Int.self)
            counts[token] += 1
        }
        // At T=0.7 the lower-scoring allowed token has ~19% probability.
        XCTAssertGreaterThan(counts[0], 20)
        XCTAssertLessThan(counts[0], 80)
        XCTAssertGreaterThan(counts[1], counts[0])
        XCTAssertEqual(counts[2], 0)
    }

    func testLocalQwenGeneratesNotesWithoutWhitespaceLoop() async throws {
        guard ProcessInfo.processInfo.environment["LOCAL_REWIND_QWEN_SMOKE"] == "1" else {
            throw XCTSkip("Opt-in integration check using the local Qwen model.")
        }
        let service = MeetingAnsweringServiceFactory.make(model: .qwen3_4b,
            contextWindow: 4_096, kvCacheSize: 4_096, timelineBatchSize: 15)
        let notes = try await service.timeline(for: [
            MeetingTranscriptItem(startTime: 0, endTime: 4, speaker: "Sam", text: "We agreed to ship the update on Friday."),
            MeetingTranscriptItem(startTime: 4, endTime: 8, speaker: "Alex", text: "I will prepare the release notes by Thursday.")
        ], onSectionConfirmed: nil, onDebugEvent: nil)
        XCTAssertFalse(notes.isEmpty)
        XCTAssertTrue(notes.allSatisfy { !$0.topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        XCTAssertTrue(notes.allSatisfy { !$0.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
    }
}
