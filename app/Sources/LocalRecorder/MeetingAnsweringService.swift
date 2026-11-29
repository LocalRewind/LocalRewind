import Foundation
import FoundationModels
#if LOCAL_REWIND_PROFILING
import RecorderProfiling
#endif

import MLX
import MLXLLM
import MLXLMCommon
import MLXGuidedGeneration
import MLXHuggingFace
import HuggingFace
import Tokenizers

func collectMeetingAnswerEvidence(
    chunks: [String],
    answer: @escaping @Sendable (Int, String) async throws -> String
) async throws -> [String] {
    try await withThrowingTaskGroup(of: String?.self) { group in
        for (index, chunk) in chunks.enumerated() {
            group.addTask {
                let response = try await answer(index, chunk)
                let normalized = response.trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    .lowercased()
                return normalized == "none" ? nil : response
            }
        }
        var answers: [String] = []
        for try await answer in group {
            if let answer { answers.append(answer) }
        }
        return answers
    }
}

enum MeetingAnswerStage: Equatable, Sendable {
    case short, chunk, final
}

struct MeetingAnswerRequest: Sendable {
    let stage: MeetingAnswerStage
    let question: String
    let context: String
}

func generateMeetingAnswer(
    question: String, transcript: String, tokenCount: Int, chunkSize: Int,
    makeChunks: () async -> [String],
    respond: @escaping @Sendable (MeetingAnswerRequest) async throws -> String
) async throws -> String {
    try Task.checkCancellation()
    if tokenCount <= chunkSize {
        return try await respond(MeetingAnswerRequest(stage: .short, question: question, context: transcript))
    }

    let chunks = await makeChunks()
    let partialAnswers = try await collectMeetingAnswerEvidence(chunks: chunks) { index, chunk in
        try Task.checkCancellation()
        return try await respond(MeetingAnswerRequest(stage: .chunk, question: question, context: "Chunk \(index + 1) of \(chunks.count):\n\(chunk)"))
    }
    guard !partialAnswers.isEmpty else { return "I couldn’t find an answer to that in the transcript." }

    let evidence = partialAnswers.enumerated().map { "Evidence batch \($0.offset + 1):\n\($0.element)" }.joined(separator: "\n\n")
    try Task.checkCancellation()
    return try await respond(MeetingAnswerRequest(stage: .final, question: question, context: evidence))
}

enum AnswerTranscriptChunker {
    static func coreEnd(weights: [Int], start: Int, limit: Int) -> Int {
        var end = start
        var weight = 0
        while end < weights.count {
            let nextWeight = weights[end]
            if end > start && weight + nextWeight > limit { break }
            weight += nextWeight
            end += 1
        }
        return max(end, start + 1)
    }

    static func chunks(lines: [String], weights: [Int], ranges: [(Int, Int)], overlapLimit: Int) -> [String] {
        ranges.map { start, end in
            var contextStart = start
            var beforeWeight = 0
            while contextStart > 0 && beforeWeight + weights[contextStart - 1] <= overlapLimit {
                contextStart -= 1
                beforeWeight += weights[contextStart]
            }
            var contextEnd = end
            var afterWeight = 0
            while contextEnd < lines.count && afterWeight + weights[contextEnd] <= overlapLimit {
                afterWeight += weights[contextEnd]
                contextEnd += 1
            }
            return lines[contextStart..<contextEnd].joined(separator: "\n")
        }
    }
}

enum AnsweringModel: String, CaseIterable, Identifiable, Sendable {
    case apple = "apple"
    case qwen3_4b = "qwen3-4b"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apple: return "Apple on-device model"
        case .qwen3_4b: return "Qwen3-4B (MLX 4-bit)"
        }
    }

    var detail: String {
        switch self {
        case .apple: return "Uses Apple Intelligence and Foundation Models."
        case .qwen3_4b: return "Downloads mlx-community/Qwen3-4B-4bit on first use and runs locally with MLX."
        }
    }
}

enum MeetingModelConfiguration {
    // Keep this in one place so the MLX context budget is easy to tune later.
    static let defaultContextWindow = 32_768
    static let defaultKVCacheSize = 32_768
    static let defaultMLXCacheLimitBytes = 512 * 1_024 * 1_024
    static let defaultTimelineBatchSize = 6
    static let defaultQuestionChunkTokenSize = 2_500
    static let qwenNotesTemperature: Float = 0.7
    static let qwenModelID = "mlx-community/Qwen3-4B-4bit"
}

protocol MeetingAnsweringService: Sendable {
    var availabilityMessage: String? { get }
    var contextSize: Int? { get }
    func tokenCount(for transcript: String) async -> Int?
    func timeline(
        for transcript: [MeetingTranscriptItem],
        onSectionConfirmed: (@Sendable (MeetingTimelineItem) -> Void)?,
        onDebugEvent: (@Sendable (TimelineDebugEvent) -> Void)?
    ) async throws -> [MeetingTimelineItem]
    func summary(for transcript: [MeetingTranscriptItem], onDebugEvent: (@Sendable (SummaryDebugEvent) -> Void)?) async throws -> MeetingSummary
    func title(for summary: MeetingSummary) async throws -> String
    func answer(question: String, transcript: String) async throws -> String
}

struct TimelineDebugEvent: Identifiable, Codable, Sendable {
    var id = UUID()
    let callNumber: Int
    let completedCalls: Int
    let totalCalls: Int
    let systemPrompt: String
    let input: String
    let output: String

    var tokenCounts: DebugTokenCounts { DebugTokenCounts(systemPrompt: systemPrompt, input: input, output: output) }
}

struct SummaryDebugEvent: Identifiable, Codable, Sendable {
    var id = UUID()
    let callNumber: Int
    let completedCalls: Int
    let totalCalls: Int
    let systemPrompt: String
    let input: String
    let output: String

    var tokenCounts: DebugTokenCounts { DebugTokenCounts(systemPrompt: systemPrompt, input: input, output: output) }
}

struct DebugTokenCounts: Sendable {
    let systemPrompt: Int
    let input: Int
    let output: Int

    init(systemPrompt: String, input: String, output: String) {
        self.systemPrompt = estimatedDebugTokenCount(systemPrompt)
        self.input = estimatedDebugTokenCount(input)
        self.output = estimatedDebugTokenCount(output)
    }

    var total: Int { systemPrompt + input + output }
}

/// Matches the byte-based estimate used to bound Qwen requests when the model tokenizer is unavailable.
private func estimatedDebugTokenCount(_ text: String) -> Int {
    (text.utf8.count + 3) / 4
}

struct MeetingTimelineItem: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let startTime: TimeInterval
    let endTime: TimeInterval
    let topic: String
    let summary: String

    init(id: UUID = UUID(), startTime: TimeInterval, endTime: TimeInterval, topic: String, summary: String) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.topic = topic
        self.summary = summary
    }
}

struct MeetingTranscriptItem: Hashable, Sendable {
    let startTime: TimeInterval
    let endTime: TimeInterval
    let speaker: String
    let text: String
}

func formattedMeetingTranscript(_ messages: [MeetingTranscriptItem]) -> String {
    messages.map { String(format: "[%.2f-%.2f] %@: %@", $0.startTime, $0.endTime, $0.speaker, $0.text) }.joined(separator: "\n")
}

struct MeetingSummary: Codable, Hashable, Sendable {
    let summary: String
    let actionItems: [String]
}

private struct MeetingSummaryUpdate: Codable, Sendable {
    let summary: String
    let actionItems: [String]
}

private struct MeetingAnswerOutput: Codable, Sendable {
    let answer: String
}

func decodeMeetingAnswer(_ response: String) throws -> String {
    var content = response.trimmingCharacters(in: .whitespacesAndNewlines)
    if let start = content.firstIndex(of: "{"), let end = content.lastIndex(of: "}") {
        content = String(content[start...end])
    }
    guard let data = content.data(using: .utf8), let value = try? JSONDecoder().decode(MeetingAnswerOutput.self, from: data) else {
        throw MeetingAnsweringError.emptyResponse
    }
    let answer = value.answer.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !answer.isEmpty else { throw MeetingAnsweringError.emptyResponse }
    return answer
}

private func mergedSummary(_ summary: String, actionItems: [String]) -> MeetingSummary {
    return MeetingSummary(
        summary: summary.trimmingCharacters(in: .whitespacesAndNewlines),
        actionItems: actionItems.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    )
}

enum TimelineDecisionAction: String, Codable, Sendable {
    case continueSection = "continue"
    case newSection = "new"
}

struct TimelineBatchDecision: Codable, Sendable {
    struct Section: Codable, Sendable {
        let startIndex: Int
        let action: TimelineDecisionAction
        let title: String
        let summary: String
    }
    let sections: [Section]
}

func decodeTimelineBatch(_ response: String, messageCount: Int, hasPrevious: Bool) throws -> TimelineBatchDecision {
    var content = response.trimmingCharacters(in: .whitespacesAndNewlines)
    if let start = content.firstIndex(of: "{"), let end = content.lastIndex(of: "}") {
        content = String(content[start...end])
    }
    guard let data = content.data(using: .utf8) else {
        throw MeetingAnsweringError.invalidNotes("The response is not UTF-8 text.")
    }
    let decision: TimelineBatchDecision
    do {
        decision = try JSONDecoder().decode(TimelineBatchDecision.self, from: data)
    } catch {
        throw MeetingAnsweringError.invalidNotes("The response does not match the notes JSON schema. \(error.localizedDescription)")
    }
    guard decision.sections.first?.startIndex == 0 else {
        throw MeetingAnsweringError.invalidNotes("The first section must start at message 0.")
    }
    var previousIndex = -1
    for (index, section) in decision.sections.enumerated() {
        guard section.startIndex > previousIndex, section.startIndex < messageCount else {
            throw MeetingAnsweringError.invalidNotes("Section \(index + 1) has message index \(section.startIndex); indices must increase and be within 0–\(messageCount - 1).")
        }
        guard !section.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !section.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MeetingAnsweringError.invalidNotes("Section \(index + 1) has a blank title or notes.")
        }
        guard section.action == .newSection || (index == 0 && hasPrevious) else {
            throw MeetingAnsweringError.invalidNotes("Only the first section can continue an existing previous section.")
        }
        previousIndex = section.startIndex
    }
    return decision
}

private let timelineBatchInstructions = """
Write chronological topic notes from NEW messages using only supplied evidence. Split meaningful topic changes; keep related elaboration together. Capture substantive details, decisions and reasons, alternatives, open questions, agreed next steps, names, numbers, owners and deadlines. Distinguish proposals from decisions.
Return one JSON object with a sections array. Each section has startIndex, action, title and summary. action has exactly two options:
- "continue": The opening NEW messages continue the previous section's topic, including elaboration, follow-up questions, answers, corrections or decisions about that topic. Only the first section may use this option, and only when a previous section exists. Rewrite the previous notes to preserve key earlier facts and incorporate the new evidence, corrections and resolved questions.
- "new": A meaningfully different topic starts, or there is no previous section. Every later section in the response must use this option. A topic revisited after an intervening different topic is a new section.
Before choosing the first action, compare the opening NEW messages with the previous section and recent context. A batch boundary, speaker change, or additional detail does not by itself start a new topic. Choose "continue" when the discussion carries on; do not default to "new" for each batch. Within a batch, split at actual topic changes rather than summarizing all messages as one topic.
startIndex is zero-based within NEW messages: first is 0, later indices strictly increase. Each section covers messages until the next startIndex or batch end. Do not reassign recent context.
Examples illustrate the format and choices; use only facts from the supplied transcript in your response.
If the previous topic is API access and the NEW messages clarify the same account's permissions:
{"sections":[{"startIndex":0,"action":"continue","title":"API access","summary":"Updated notes preserving earlier access details and incorporating the clarified permissions."}]}
If that discussion continues and a different topic begins at NEW message 3:
{"sections":[{"startIndex":0,"action":"continue","title":"API access","summary":"Updated access notes."},{"startIndex":3,"action":"new","title":"Release schedule","summary":"Notes about the release schedule."}]}
If there is no previous section, or the opening NEW messages start a different topic:
{"sections":[{"startIndex":0,"action":"new","title":"Release schedule","summary":"Notes about the release schedule."}]}
Titles: specific, at most six words. summary: at most four concise prose sentences per section; no bullets, headings, invented facts or repeated details. Output JSON only.
"""

func applyingTimelineBatch(_ decision: TimelineBatchDecision, messages: [MeetingTranscriptItem], to existing: [MeetingTimelineItem]) -> [MeetingTimelineItem] {
    var result = existing
    for (index, section) in decision.sections.enumerated() {
        let end = index + 1 < decision.sections.count ? decision.sections[index + 1].startIndex : messages.count
        let previous = section.action == .continueSection ? result.popLast() : nil
        result.append(MeetingTimelineItem(
            id: previous?.id ?? UUID(),
            startTime: previous?.startTime ?? messages[section.startIndex].startTime,
            endTime: messages[end - 1].endTime,
            topic: naturalTimelineTitle(section.title),
            summary: limitedTimelineSummary(section.summary)
        ))
    }
    return result
}

func generateMeetingSummary(
    transcript: [MeetingTranscriptItem], batchSize: Int,
    summarizeBatch: ([MeetingTranscriptItem], MeetingSummary?, Int, Int) async throws -> MeetingSummary
) async throws -> MeetingSummary {
    var result: MeetingSummary?
    let totalCalls = max(1, (transcript.count + batchSize - 1) / batchSize)
    for cursor in stride(from: 0, to: transcript.count, by: batchSize) {
        try Task.checkCancellation()
        let messages = Array(transcript[cursor..<min(cursor + batchSize, transcript.count)])
        result = try await summarizeBatch(messages, result, cursor / batchSize + 1, totalCalls)
    }
    return result ?? MeetingSummary(summary: "", actionItems: [])
}

func generateTopicTimeline(
    transcript: [MeetingTranscriptItem], batchSize: Int,
    onSectionConfirmed: (@Sendable (MeetingTimelineItem) -> Void)?,
    respond: (String, Int, Int) async throws -> String
) async throws -> [MeetingTimelineItem] {
    var sections: [MeetingTimelineItem] = []
    var confirmedCount = 0
    let totalCalls = max(1, (transcript.count + batchSize - 1) / batchSize)
    for cursor in stride(from: 0, to: transcript.count, by: batchSize) {
        try Task.checkCancellation()
        let messages = Array(transcript[cursor..<min(cursor + batchSize, transcript.count)])
        let previous = sections.last.map { "Previous section title: \($0.topic)\nPrevious notes (preserve substantive details when continuing): \($0.summary)" } ?? "No previous section."
        let recent = transcript[max(0, cursor - 3)..<cursor]
            .map { "\($0.speaker): \($0.text)" }.joined(separator: "\n")
        let numbered = messages.enumerated().map { "[\($0.offset)] \($0.element.speaker): \($0.element.text)" }.joined(separator: "\n")
        let prompt = "\(previous)\nRecent context (already assigned; do not assign again):\n\(recent)\nNEW messages:\n\(numbered)"
        let response = try await respond(prompt, cursor / batchSize + 1, totalCalls)
        let decision = try decodeTimelineBatch(response, messageCount: messages.count, hasPrevious: !sections.isEmpty)
        sections = applyingTimelineBatch(decision, messages: messages, to: sections)
        // The final topic may continue in the next batch. Publish only topics
        // closed by a following "new" section, then flush the last one at EOF.
        let closedCount = max(0, sections.count - 1)
        for section in sections[confirmedCount..<closedCount] { onSectionConfirmed?(section) }
        confirmedCount = closedCount
    }
    for section in sections.dropFirst(confirmedCount) { onSectionConfirmed?(section) }
    return sections
}

private func decodeMeetingSummary(_ response: String) throws -> MeetingSummary {
    var content = response.trimmingCharacters(in: .whitespacesAndNewlines)
    if let start = content.firstIndex(of: "{"), let end = content.lastIndex(of: "}") {
        content = String(content[start...end])
    }
    guard let data = content.data(using: .utf8), let value = try? JSONDecoder().decode(MeetingSummary.self, from: data) else {
        throw MeetingAnsweringError.emptyResponse
    }
    let summary = value.summary.trimmingCharacters(in: .whitespacesAndNewlines)
    let actionItems = value.actionItems.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    guard !summary.isEmpty else { throw MeetingAnsweringError.emptyResponse }
    return MeetingSummary(summary: summary, actionItems: actionItems)
}

private func decodeMeetingSummaryUpdate(_ response: String) throws -> MeetingSummaryUpdate {
    var content = response.trimmingCharacters(in: .whitespacesAndNewlines)
    if let start = content.firstIndex(of: "{"), let end = content.lastIndex(of: "}") {
        content = String(content[start...end])
    }
    guard let data = content.data(using: .utf8), let value = try? JSONDecoder().decode(MeetingSummaryUpdate.self, from: data) else {
        throw MeetingAnsweringError.emptyResponse
    }
    guard !value.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw MeetingAnsweringError.emptyResponse
    }
    return value
}

/// Models can split a single topic at a batch boundary and return the same
/// title more than once. Coalesce those adjacent sections deterministically so
/// the timeline reflects the topic rather than the model's chunking.
func coalescedTimelineSections(_ sections: [MeetingTimelineItem]) -> [MeetingTimelineItem] {
    var result: [MeetingTimelineItem] = []

    for original in sections {
        let section = MeetingTimelineItem(id: original.id, startTime: original.startTime,
            endTime: original.endTime, topic: original.topic, summary: limitedTimelineSummary(original.summary))
        guard let existingIndex = result.indices.last,
              timelineTopicKey(result[existingIndex].topic) == timelineTopicKey(section.topic) else {
            result.append(section)
            continue
        }

        let existing = result[existingIndex]
        result[existingIndex] = MeetingTimelineItem(
            id: existing.id,
            startTime: min(existing.startTime, section.startTime),
            endTime: max(existing.endTime, section.endTime),
            topic: existing.topic,
            summary: mergedTimelineSummary(existing.summary, section.summary)
        )
    }

    return result
}

private func timelineTopicKey(_ topic: String) -> String {
    topic
        .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        .components(separatedBy: CharacterSet.alphanumerics.inverted)
        .filter { !$0.isEmpty }
        .joined()
}

private func mergedTimelineSummary(_ first: String, _ second: String) -> String {
    let first = first.trimmingCharacters(in: .whitespacesAndNewlines)
    let second = second.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !first.isEmpty else { return second }
    guard !second.isEmpty, first != second else { return first }
    return limitedTimelineSummary(first + " " + second)
}

func limitedTimelineSummary(_ text: String) -> String {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    var end = text.endIndex
    var sentences = 0
    text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .bySentences) { _, range, _, stop in
        sentences += 1
        if sentences == 4 {
            end = range.upperBound
            stop = true
        }
    }
    return String(text[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
}

private func naturalTimelineTitle(_ rawTitle: String) -> String {
    var title = rawTitle
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .trimmingCharacters(in: CharacterSet(charactersIn: "\"'`"))
        .replacingOccurrences(of: "_", with: " ")
        .replacingOccurrences(of: "-", with: " ")
    guard !title.isEmpty else { return "Untitled topic" }
    if title == title.uppercased() {
        title = title.lowercased()
    }
    let limitedWords = title.split(whereSeparator: \.isWhitespace).prefix(6)
    let limited = limitedWords.joined(separator: " ")
    return limited.prefix(1).uppercased() + limited.dropFirst()
}

struct UnavailableMeetingAnsweringService: MeetingAnsweringService {
    let availabilityMessage: String?
    let contextSize: Int? = nil

    func tokenCount(for transcript: String) async -> Int? { nil }
    func title(for summary: MeetingSummary) async throws -> String {
        throw MeetingAnsweringError.unavailable(availabilityMessage ?? "The meeting assistant is unavailable.")
    }
    func timeline(for transcript: [MeetingTranscriptItem], onSectionConfirmed: (@Sendable (MeetingTimelineItem) -> Void)?, onDebugEvent: (@Sendable (TimelineDebugEvent) -> Void)?) async throws -> [MeetingTimelineItem] {
        throw MeetingAnsweringError.unavailable(availabilityMessage ?? "The meeting assistant is unavailable.")
    }

    func summary(for transcript: [MeetingTranscriptItem], onDebugEvent: (@Sendable (SummaryDebugEvent) -> Void)?) async throws -> MeetingSummary {
        throw MeetingAnsweringError.unavailable(availabilityMessage ?? "The meeting assistant is unavailable.")
    }

    func answer(question: String, transcript: String) async throws -> String {
        throw MeetingAnsweringError.unavailable(availabilityMessage ?? "The meeting assistant is unavailable.")
    }
}

enum MeetingAnsweringError: LocalizedError {
    case unavailable(String)
    case emptyResponse
    case invalidNotes(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let message): return message
        case .emptyResponse: return "The meeting assistant returned an empty answer."
        case .invalidNotes(let reason): return "The meeting assistant returned invalid notes: \(reason)"
        }
    }
}

enum MeetingAnsweringServiceFactory {
    static func configureMLXCacheLimit(bytes: Int) {
        Memory.cacheLimit = max(0, bytes)
    }

    static func make(model: AnsweringModel = .apple, contextWindow: Int = MeetingModelConfiguration.defaultContextWindow, kvCacheSize: Int = MeetingModelConfiguration.defaultKVCacheSize, timelineBatchSize: Int = MeetingModelConfiguration.defaultTimelineBatchSize, questionChunkTokenSize: Int = MeetingModelConfiguration.defaultQuestionChunkTokenSize) -> any MeetingAnsweringService {
        switch model {
        case .apple:
            guard #available(macOS 26.0, *) else {
                return UnavailableMeetingAnsweringService(availabilityMessage: "Apple’s on-device meeting assistant requires macOS 26 or newer.")
            }
            return AppleSystemLLMService(batchSize: timelineBatchSize, questionChunkTokenSize: questionChunkTokenSize)
        case .qwen3_4b:
            return MLXQwenAnsweringService(contextWindow: contextWindow, kvCacheSize: kvCacheSize, batchSize: timelineBatchSize, questionChunkTokenSize: questionChunkTokenSize)
        }
    }

    static func prepare(model: AnsweringModel, onProgress: @escaping @Sendable (Progress) -> Void) async throws {
        guard model == .qwen3_4b else { return }
        try await MLXQwenModelStore.prepareShared(onProgress: onProgress)
    }
}

@available(macOS 26.0, *)
@Generable
private struct GeneratedMeetingSummary: Sendable {
    @Guide(description: "A concise summary of the important decisions and outcomes, at most 4 sentences.")
    let summary: String
    @Guide(description: "Only important tasks explicitly assigned or agreed that are still unfinished at the end of the transcript. Exclude completed tasks, routine follow-ups, suggestions, and vague intentions. Use an empty list when none qualify.")
    let actionItems: [String]
}

@available(macOS 26.0, *)
@Generable
private struct GeneratedMeetingSummaryUpdate: Sendable {
    @Guide(description: "A concise summary of the important decisions and outcomes, at most 4 sentences.")
    let summary: String
    @Guide(description: "The complete list of important tasks explicitly assigned or agreed that remain unfinished at the end of the transcript processed so far. Remove tasks completed in later messages; exclude routine follow-ups, suggestions, and vague intentions. Use an empty list when none qualify.")
    let actionItems: [String]
}

@available(macOS 26.0, *)
@Generable
private struct GeneratedMeetingAnswer: Sendable {
    @Guide(description: "A concise response based only on the provided meeting context and current instructions. When extracting evidence, report relevant evidence or use exactly None if none is present.")
    let answer: String
}

@available(macOS 26.0, *)
@Generable
private struct GeneratedNotesBatch {
    @Generable
    enum Action { case new, `continue` }

    @Generable
    struct Section {
        let startIndex: Int
        let action: Action
        let title: String
        @Guide(description: "Concise prose notes in at most four sentences.")
        let summary: String
    }

    @Guide(description: "Chronological sections covering the new messages, starting at index 0.")
    let sections: [Section]
}

@available(macOS 26.0, *)
final class AppleSystemLLMService: MeetingAnsweringService, @unchecked Sendable {
    private let questionChunkTokenSize: Int
    private let overlapTokenLimit = 250
    private let model = SystemLanguageModel.default
    private let batchSize: Int

    init(batchSize: Int = MeetingModelConfiguration.defaultTimelineBatchSize, questionChunkTokenSize: Int = MeetingModelConfiguration.defaultQuestionChunkTokenSize) {
        self.batchSize = max(1, min(32, batchSize))
        self.questionChunkTokenSize = max(1_000, min(8_000, questionChunkTokenSize))
    }

    var contextSize: Int? { model.contextSize }

    var availabilityMessage: String? {
        guard !model.isAvailable else { return nil }
        return "Apple’s on-device language model is not available on this Mac yet. Check that Apple Intelligence is enabled and try again."
    }

    func tokenCount(for transcript: String) async -> Int? {
        guard #available(macOS 26.4, *) else { return nil }
        return try? await model.tokenCount(for: transcript)
    }

    func timeline(for transcript: [MeetingTranscriptItem], onSectionConfirmed: (@Sendable (MeetingTimelineItem) -> Void)?, onDebugEvent: (@Sendable (TimelineDebugEvent) -> Void)?) async throws -> [MeetingTimelineItem] {
        guard availabilityMessage == nil else {
            throw MeetingAnsweringError.unavailable(availabilityMessage!)
        }
        return try await generateTopicTimeline(transcript: transcript, batchSize: batchSize, onSectionConfirmed: onSectionConfirmed) { prompt, callNumber, totalCalls in
            let output = try await self.sectionResponse(instructions: timelineBatchInstructions, context: prompt)
        #if LOCAL_REWIND_DEBUGGING
            onDebugEvent?(TimelineDebugEvent(callNumber: callNumber, completedCalls: callNumber, totalCalls: totalCalls, systemPrompt: timelineBatchInstructions, input: prompt, output: output))
        #endif
            return output
        }
    }

    func summary(for transcript: [MeetingTranscriptItem], onDebugEvent: (@Sendable (SummaryDebugEvent) -> Void)?) async throws -> MeetingSummary {
        guard availabilityMessage == nil else {
            throw MeetingAnsweringError.unavailable(availabilityMessage!)
        }
        return try await generateMeetingSummary(transcript: transcript, batchSize: batchSize) { messages, previous, callNumber, totalCalls in
            try await self.summarizeBatch(messages, previous: previous, callNumber: callNumber, totalCalls: totalCalls, onDebugEvent: onDebugEvent)
        }
    }

    private func summarizeBatch(_ messages: [MeetingTranscriptItem], previous: MeetingSummary?, callNumber: Int, totalCalls: Int, onDebugEvent: (@Sendable (SummaryDebugEvent) -> Void)?) async throws -> MeetingSummary {
        try await ModelRequestQueue.shared.run {
            try await self.summarizeBatchAttempt(messages, previous: previous, callNumber: callNumber, totalCalls: totalCalls, onDebugEvent: onDebugEvent)
        }
    }

    private func summarizeBatchAttempt(_ messages: [MeetingTranscriptItem], previous: MeetingSummary?, callNumber: Int, totalCalls: Int, onDebugEvent: (@Sendable (SummaryDebugEvent) -> Void)?) async throws -> MeetingSummary {
        let context: String
        if let previous {
            let actionItems = previous.actionItems.map { "- \($0)" }.joined(separator: "\n")
            context = """
            Current summary:
            \(previous.summary)

            Current action items:
            \(actionItems)

            New transcript messages:
            \(formattedMeetingTranscript(messages))
            """
        } else {
            context = "Transcript messages:\n\(formattedMeetingTranscript(messages))"
        }
        let instructions = previous == nil
            ? "Write a concise summary of the important decisions and outcomes in at most 4 sentences. Include only important action items explicitly assigned or agreed that remain unfinished at the end of the transcript. Exclude completed tasks, routine follow-ups, suggestions, and vague intentions. Use only the transcript."
            : "Rewrite the concise summary in at most 4 sentences to incorporate the new messages. Return the complete list of important action items still unfinished at the end of all transcript messages processed so far, removing any completed in later messages. Exclude routine follow-ups, suggestions, and vague intentions. Use only the transcript."
        let session = LanguageModelSession(model: model, instructions: instructions)
        if let previous {
            let response = try await session.respond(to: context, generating: GeneratedMeetingSummaryUpdate.self)
        #if LOCAL_REWIND_DEBUGGING
            onDebugEvent?(SummaryDebugEvent(callNumber: callNumber, completedCalls: callNumber, totalCalls: totalCalls, systemPrompt: instructions, input: context, output: "summary: \(response.content.summary)\nactionItems: \(response.content.actionItems)"))
        #endif
            return mergedSummary(response.content.summary, actionItems: response.content.actionItems)
        } else {
            let response = try await session.respond(to: context, generating: GeneratedMeetingSummary.self)
        #if LOCAL_REWIND_DEBUGGING
            onDebugEvent?(SummaryDebugEvent(callNumber: callNumber, completedCalls: callNumber, totalCalls: totalCalls, systemPrompt: instructions, input: context, output: "summary: \(response.content.summary)\nactionItems: \(response.content.actionItems)"))
        #endif
            return mergedSummary(response.content.summary, actionItems: response.content.actionItems)
        }
    }

    func title(for summary: MeetingSummary) async throws -> String {
        let response = try await answerSingle(
            question: "Give this meeting a title of at most six words.",
            context: summary.summary, instructions: MeetingTitle.instructions)
        return try MeetingTitle.normalized(response)
    }

    private func sectionResponse(instructions: String, context: String) async throws -> String {
        try await ModelRequestQueue.shared.run {
            try await self.sectionResponseAttempt(instructions: instructions, context: context)
        }
    }

    private func sectionResponseAttempt(instructions: String, context: String) async throws -> String {
        let session = LanguageModelSession(model: model, instructions: instructions)
        let response = try await session.respond(to: "Transcript context:\n---\n\(context)\n---", generating: GeneratedNotesBatch.self)
        let decision = TimelineBatchDecision(sections: response.content.sections.map {
            TimelineBatchDecision.Section(startIndex: $0.startIndex,
                action: $0.action == .new ? .newSection : .continueSection,
                title: $0.title, summary: $0.summary)
        })
        return String(decoding: try JSONEncoder().encode(decision), as: UTF8.self)
    }

    func answer(question: String, transcript: String) async throws -> String {
        guard availabilityMessage == nil else {
            throw MeetingAnsweringError.unavailable(availabilityMessage!)
        }

        let transcriptTokenCount = await tokenCount(for: transcript) ?? estimatedTokenCount(transcript)
        return try await generateMeetingAnswer(question: question, transcript: transcript, tokenCount: transcriptTokenCount, chunkSize: questionChunkTokenSize, makeChunks: { await self.makeChunks(from: transcript) }) { request in
            let instructions: String
            switch request.stage {
            case .short: instructions = self.answerInstructions
            case .chunk: instructions = self.chunkAnswerInstructions
            case .final: instructions = self.finalAnswerInstructions
            }
            return try await self.answerSingle(question: request.question, context: request.context, instructions: instructions)
        }
    }

    private var answerInstructions: String {
        """
        You answer questions about a recorded meeting using only the transcript provided by the user.
        Be concise but useful. Do not invent facts or fill gaps with general knowledge.
        If the transcript does not contain the answer, say that clearly. Mention speakers when useful.
        Return the answer using the structured answer field. Use exactly None when the transcript does not contain the answer.
        """
    }

    private var chunkAnswerInstructions: String {
        """
        You are analyzing one chunk of a recorded meeting transcript.
        Find every relevant fact and express the evidence concisely in your own words; do not copy or quote transcript sentences.
        The evidence can be useful even when this chunk does not contain the complete answer.
        Preserve facts, names, numbers, speaker attribution, uncertainty, and important context. Do not infer, answer from outside knowledge, or decide whether the evidence is sufficient for a final answer.
        If the chunk contains no relevant evidence, output exactly: None
        The structured answer field is only a container for evidence notes; its value is not a response to the user's question. Put the paraphrased evidence notes in that field, or exactly None when no relevant evidence is present.
        """
    }

    private var finalAnswerInstructions: String {
        """
        You answer questions about a recorded meeting using only the evidence extracted from transcript batches.
        Synthesize the evidence across batches, combine consistent facts, resolve repetition, and be concise but useful. The evidence may be incomplete within any single batch.
        Do not invent facts or use general knowledge. If the combined evidence does not answer the question, say that clearly.
        Return the answer using the structured answer field. Do not use None for the final synthesis.
        """
    }

    private func answerSingle(question: String, context: String, instructions: String) async throws -> String {
        try await ModelRequestQueue.shared.run {
            try await self.answerSingleAttempt(question: question, context: context, instructions: instructions)
        }
    }

    private func answerSingleAttempt(question: String, context: String, instructions: String) async throws -> String {
        let session = LanguageModelSession(model: model, instructions: instructions)
        let prompt = """
        Meeting context:
        ---
        \(context)
        ---

        Question: \(question)
        Answer from the context only:
        """
        let response = try await session.respond(to: prompt, generating: GeneratedMeetingAnswer.self)
        let answer = response.content.answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty else { throw MeetingAnsweringError.emptyResponse }
        return answer
    }

    private func makeChunks(from transcript: String) async -> [String] {
        let lines = transcript.components(separatedBy: "\n").filter { !$0.isEmpty }
        guard !lines.isEmpty else { return [] }
        let weights = lines.map { max(1, estimatedTokenCount($0)) }
        var measuredCoreRanges: [(Int, Int)] = []
        var coreStart = 0
        while coreStart < lines.count {
            var end = AnswerTranscriptChunker.coreEnd(weights: weights, start: coreStart, limit: questionChunkTokenSize)
            while end > coreStart + 1 {
                let candidate = lines[coreStart..<end].joined(separator: "\n")
                let count = await tokenCount(for: candidate) ?? estimatedTokenCount(candidate)
                if count <= questionChunkTokenSize { break }
                end -= 1
            }
            let measuredEnd = max(end, coreStart + 1)
            measuredCoreRanges.append((coreStart, measuredEnd))
            coreStart = measuredEnd
        }

        return AnswerTranscriptChunker.chunks(lines: lines, weights: weights, ranges: measuredCoreRanges, overlapLimit: overlapTokenLimit)
    }

    private func estimatedTokenCount(_ text: String) -> Int {
        max(1, (text.utf8.count + 3) / 4)
    }
}

private actor MLXQwenModelStore {
    private static let shared = MLXQwenModelStore()
    private var container: ModelContainer?

    static func prepareShared(onProgress: @escaping @Sendable (Progress) -> Void) async throws {
        try await ModelRequestQueue.shared.run {
            try await shared.prepare(onProgress: onProgress)
        }
    }

    func prepare(onProgress: @escaping @Sendable (Progress) -> Void = { _ in }) async throws {
        guard container == nil else { return }
        #if LOCAL_REWIND_PROFILING
        let span = RecorderProfiler.shared.begin(kind: "load", label: "Loading Qwen model")
        var succeeded = false
        defer { RecorderProfiler.shared.end(span, outcome: succeeded ? "Complete" : "Failed") }
        #endif
        container = try await #huggingFaceLoadModelContainer(
            configuration: ModelConfiguration(id: MeetingModelConfiguration.qwenModelID),
            progressHandler: onProgress
        )
        #if LOCAL_REWIND_PROFILING
        RecorderProfiler.shared.setModelLoaded()
        succeeded = true
        #endif
    }

    private var grammarTokenizer: GrammarTokenizer?

    func respond(instructions: String, prompt: String, jsonSchema: String, contextWindow: Int,
                 kvCacheSize: Int, temperature: Float, onChunk: @escaping @Sendable (String) -> Void) async throws -> String {
        #if LOCAL_REWIND_PROFILING
        let wasLoaded = container != nil
        #endif
        try await prepare()
        guard let container else { throw MeetingAnsweringError.unavailable("Qwen3-4B could not be loaded.") }
        if grammarTokenizer == nil {
            grammarTokenizer = try await container.perform { context in
                let vocab = TokenizerVocabExtractor.extractForGrammar(from: context.tokenizer)
                return try GrammarTokenizer(vocab: vocab.vocab, vocabType: vocab.vocabType,
                    eosTokenId: Int32(context.tokenizer.eosTokenId ?? 0))
            }
        }
        guard let grammarTokenizer else { throw MeetingAnsweringError.unavailable("Qwen's grammar tokenizer could not be prepared.") }
        #if LOCAL_REWIND_PROFILING
        let span = RecorderProfiler.shared.begin(kind: "inference", label: wasLoaded ? "Structured inference · reused model" : "Structured inference · first use")
        var succeeded = false
        defer { RecorderProfiler.shared.end(span, outcome: succeeded ? "Complete" : "Failed") }
        #endif
        // ModelContainer executes the grammar compilation and decoding on its own actor.
        let response = try await container.perform { context in
            let input = try await context.processor.prepare(input: UserInput(
                chat: [.system(instructions), .user(prompt)],
                additionalContext: ["enable_thinking": false]))
            let promptTokens = input.text.tokens.size
            let outputBudget = min(8_192, contextWindow - promptTokens)
            guard outputBudget >= 128 else {
                throw StructuredGenerationFailure(
                    reason: "The request uses \(promptTokens) prompt tokens in a \(contextWindow)-token context window, leaving too little room for structured output. Reduce the batch size or increase the context window.",
                    partialOutput: "")
            }
            let constraint = try GrammarConstraint(tokenizer: grammarTokenizer,
                jsonSchema: jsonSchema, fastForward: true, hostTokenizer: context.tokenizer)
            let capacity = try KVCacheConfiguration.Capacity(maxTokens: kvCacheSize)
            let whitespace = WhitespaceTokenBias.compute(tokenizer: context.tokenizer)
            var output = ""
            let clock = ContinuousClock()
            var lastProgress = clock.now
            do {
                let emit: (String) -> Bool = { delta in
                    output += delta
                    if clock.now - lastProgress >= .milliseconds(250) {
                        onChunk(output)
                        lastProgress = clock.now
                    }
                    return true
                }
                let closingBias = ClosingTokenBias.compute(tokenizer: context.tokenizer,
                    eosTokenId: context.tokenizer.eosTokenId)
                if temperature > 0 {
                    try TemperatureGuidedGenerationLoop.run(input: input, context: context,
                        constraint: constraint, maxTokens: outputBudget,
                        vocabSize: grammarTokenizer.vocabSize,
                        kvCache: KVCacheConfiguration(capacity: capacity),
                        temperature: temperature, closingBias: closingBias,
                        whitespaceBias: whitespace.bias,
                        whitespaceTokenIDs: whitespace.tokenIDs, emit: emit)
                } else {
                    try GuidedGenerationLoop.run(input: input, context: context,
                        constraint: constraint, maxTokens: outputBudget,
                        vocabSize: grammarTokenizer.vocabSize,
                        kvCache: KVCacheConfiguration(capacity: capacity),
                        closingBias: closingBias,
                        whitespaceBias: whitespace.bias,
                        whitespaceTokenIDs: whitespace.tokenIDs, emit: emit)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let reason: String
                switch error as? GuidedGenerationError {
                case .incompleteOutput:
                    reason = "The JSON could not be completed before the output token limit. Reduce the batch size or increase the context window."
                case .prematureEOS:
                    reason = "The model stopped before completing the required JSON structure."
                case nil:
                    reason = error.localizedDescription
                }
                throw StructuredGenerationFailure(
                    reason: "Structured generation failed with an output budget of \(outputBudget) tokens: \(reason)",
                    partialOutput: output)
            }
            return output
        }
        #if LOCAL_REWIND_PROFILING
        succeeded = true
        #endif
        return response
    }

    static func respondShared(instructions: String, prompt: String, jsonSchema: String,
                              contextWindow: Int, kvCacheSize: Int, temperature: Float = 0,
                              onChunk: @escaping @Sendable (String) -> Void = { _ in }) async throws -> String {
        try await ModelRequestQueue.shared.run {
            try await shared.respond(instructions: instructions, prompt: prompt,
                jsonSchema: jsonSchema, contextWindow: contextWindow,
                kvCacheSize: kvCacheSize, temperature: temperature, onChunk: onChunk)
        }
    }

}

/// MLX-backed provider. It intentionally implements the same small service
/// protocol as the Apple provider, so adding another local model does not
/// change the meeting UI or transcript workflow.
final class MLXQwenAnsweringService: MeetingAnsweringService, @unchecked Sendable {
    private let questionChunkTokenSize: Int
    private let answerOverlapTokenLimit = 250
    private let contextWindow: Int
    private let kvCacheSize: Int
    private let batchSize: Int

    init(contextWindow: Int, kvCacheSize: Int, batchSize: Int, questionChunkTokenSize: Int) {
        self.contextWindow = max(4_096, min(65_536, contextWindow))
        self.kvCacheSize = max(4_096, min(self.contextWindow, kvCacheSize))
        self.batchSize = max(1, min(32, batchSize))
        self.questionChunkTokenSize = max(1_000, min(8_000, questionChunkTokenSize))
    }

    var contextSize: Int? { contextWindow }
    var availabilityMessage: String? { nil }

    func tokenCount(for transcript: String) async -> Int? {
        estimatedTokenCount(transcript)
    }

    func timeline(for transcript: [MeetingTranscriptItem], onSectionConfirmed: (@Sendable (MeetingTimelineItem) -> Void)?, onDebugEvent: (@Sendable (TimelineDebugEvent) -> Void)?) async throws -> [MeetingTimelineItem] {
        defer { Memory.clearCache() }
        return try await generateTopicTimeline(transcript: transcript, batchSize: batchSize, onSectionConfirmed: onSectionConfirmed) { prompt, callNumber, totalCalls in
            let output = try await self.respond(instructions: timelineBatchInstructions, prompt: prompt, jsonSchema: MeetingOutputSchema.notes, temperature: MeetingModelConfiguration.qwenNotesTemperature, callNumber: callNumber, completedCalls: callNumber, totalCalls: totalCalls, onDebugEvent: onDebugEvent)
            return self.removingReasoning(from: output)
        }
    }

    func summary(for transcript: [MeetingTranscriptItem], onDebugEvent: (@Sendable (SummaryDebugEvent) -> Void)?) async throws -> MeetingSummary {
        guard !transcript.isEmpty else { return MeetingSummary(summary: "", actionItems: []) }
        defer { Memory.clearCache() }
        return try await generateMeetingSummary(transcript: transcript, batchSize: batchSize) { messages, previous, callNumber, totalCalls in
            try await self.summarizeBatch(messages, previous: previous, callNumber: callNumber, totalCalls: totalCalls, onDebugEvent: onDebugEvent)
        }
    }

    private func summarizeBatch(_ messages: [MeetingTranscriptItem], previous: MeetingSummary?, callNumber: Int, totalCalls: Int, onDebugEvent: (@Sendable (SummaryDebugEvent) -> Void)?) async throws -> MeetingSummary {
        let instructions = """
        Generate a meeting summary and action items from the transcript.
        For the first batch, return one JSON object exactly matching this schema: {\"summary\":\"concise summary, at most 4 sentences\",\"actionItems\":[\"unfinished task\"]}
        For later batches, return one JSON object exactly matching this schema: {\"summary\":\"updated concise summary, at most 4 sentences\",\"actionItems\":[\"unfinished task\"]}
        Action items must be important tasks explicitly assigned or agreed that remain unfinished at the end of the transcript processed so far. Exclude completed tasks, routine follow-ups, suggestions, and vague intentions. Later batches must return the complete current list and remove any tasks completed in later messages.
        Use only the transcript. Do not include markdown, reasoning, or explanations outside the JSON object.
        """
        let prompt: String
        if let previous {
            let actionItems = previous.actionItems.map { "- \($0)" }.joined(separator: "\n")
            prompt = """
            Current summary:
            \(previous.summary)

            Current action items:
            \(actionItems)

            New transcript messages:
            \(formattedMeetingTranscript(messages))

            Rewrite the summary so it covers everything processed so far and return the complete list of important unfinished action items. Remove any items completed in the new messages.
            """
        } else {
            prompt = "Transcript messages:\n\(formattedMeetingTranscript(messages))"
        }
        let boundedPrompt = boundedTranscript(prompt)
        let response = try await respond(instructions: instructions, prompt: boundedPrompt, jsonSchema: MeetingOutputSchema.summary, callNumber: callNumber, completedCalls: callNumber, totalCalls: totalCalls, onDebugEvent: { event in
        #if LOCAL_REWIND_DEBUGGING
            onDebugEvent?(SummaryDebugEvent(id: event.id, callNumber: event.callNumber, completedCalls: event.completedCalls, totalCalls: event.totalCalls, systemPrompt: event.systemPrompt, input: event.input, output: event.output))
        #endif
        })
        let cleanedResponse = removingReasoning(from: response)
        if let previous {
            let update = try decodeMeetingSummaryUpdate(cleanedResponse)
            return mergedSummary(update.summary, actionItems: update.actionItems)
        }
        return try decodeMeetingSummary(cleanedResponse)
    }

    private func removingReasoning(from response: String) -> String {
        var content = response
        while let start = content.range(of: "<think>", options: .caseInsensitive),
              let end = content.range(of: "</think>", options: .caseInsensitive, range: start.upperBound..<content.endIndex) {
            content.removeSubrange(start.lowerBound..<end.upperBound)
        }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func title(for summary: MeetingSummary) async throws -> String {
        defer { Memory.clearCache() }
        let response = try await streamRespond(
            instructions: MeetingTitle.instructions + " Return exactly one JSON object: {\"answer\":\"...\"}.",
            prompt: "Meeting summary:\n---\n\(summary.summary)\n---",
            onChunk: { _ in })
        return try MeetingTitle.normalized(decodeMeetingAnswer(removingReasoning(from: response)))
    }

    func answer(question: String, transcript: String) async throws -> String {
        defer { Memory.clearCache() }
        let transcriptTokenCount = estimatedTokenCount(transcript)
        return try await generateMeetingAnswer(question: question, transcript: transcript, tokenCount: transcriptTokenCount, chunkSize: questionChunkTokenSize, makeChunks: { self.makeAnswerChunks(from: transcript) }) { request in
            let prompt: String
            let instructions: String
            switch request.stage {
            case .short:
            prompt = """
            Meeting transcript:
            ---
            \(request.context)
            ---
            Question: \(request.question)
            Answer from the transcript only. If it is not answered, use exactly None.
            Return exactly one JSON object with this shape: {"answer":"..."}
            """
            instructions = """
            You answer questions about a recorded meeting using only the transcript provided by the user.
            Be concise but useful. Do not invent facts or fill gaps with general knowledge.
            If the transcript does not contain the answer, use exactly None.
            Return exactly one JSON object with one string field named answer.
            """
            case .chunk:
                prompt = """
                Transcript \(request.context)
                Question: \(request.question)
                Find every relevant fact and express the evidence concisely in your own words; do not copy or quote transcript sentences. Include evidence even if this chunk does not contain the complete answer.
                Preserve facts, names, numbers, speaker attribution, uncertainty, and important context. Do not infer missing information or use outside knowledge.
                If this chunk contains no relevant evidence, set answer to exactly None.
                Return exactly one JSON object with one string field named answer. The JSON is only an output wrapper: put concise paraphrased evidence notes in answer, not a direct response to the user's question. Use "None" as the value only when no relevant evidence is present.
                """
                instructions = """
                You are analyzing one chunk of a recorded meeting transcript.
                Find every relevant fact and express the evidence concisely in your own words; do not copy or quote transcript sentences. Include evidence even if this chunk does not contain the complete answer.
                Preserve facts, names, numbers, speaker attribution, uncertainty, and important context. Do not infer missing information, answer from outside knowledge, or decide whether the evidence is sufficient for a final answer.
                If this chunk contains no relevant evidence, set answer to exactly None.
                Return exactly one JSON object with one string field named answer. The JSON is only an output wrapper: put concise paraphrased evidence notes in answer, not a direct response to the user's question. Use "None" as the value only when no relevant evidence is present.
                """
            case .final:
                prompt = """
                Evidence found across transcript batches:
                ---
                \(self.boundedTranscript(request.context))
                ---
                Question: \(request.question)
                Synthesize these evidence passages into one concise answer. The evidence from individual batches may be incomplete; combine relevant details across batches and mention speakers when useful.
                Answer only from the evidence. If it does not answer the question, say that clearly.
                Return exactly one JSON object with this shape: {"answer":"..."}
                """
                instructions = """
            You answer questions about a recorded meeting using only evidence extracted from transcript batches.
            Synthesize the evidence across batches, combine consistent facts, resolve repetition, and be concise but useful. Evidence from any one batch may be incomplete.
            Do not invent facts or use general knowledge. If the combined evidence does not answer the question, say that clearly.
            Return exactly one JSON object with one string field named answer. Do not use None for the final synthesis.
            """
            }
            let raw = self.removingReasoning(from: try await self.streamRespond(instructions: instructions, prompt: prompt, onChunk: { _ in }))
            return try decodeMeetingAnswer(raw)
        }
    }

    private func respond(instructions: String, prompt: String, jsonSchema: String, temperature: Float = 0, callNumber: Int, completedCalls: Int, totalCalls: Int, onDebugEvent: (@Sendable (TimelineDebugEvent) -> Void)?) async throws -> String {
        #if LOCAL_REWIND_DEBUGGING
        let eventID = UUID()
        let emit: @Sendable (String, Bool) -> Void = { output, complete in
        #if LOCAL_REWIND_DEBUGGING
            onDebugEvent?(TimelineDebugEvent(id: eventID, callNumber: callNumber,
                completedCalls: complete ? completedCalls : max(0, completedCalls - 1),
                totalCalls: totalCalls, systemPrompt: instructions, input: prompt, output: output))
        #endif
        }
        #endif
        #if LOCAL_REWIND_DEBUGGING
        emit("", false)
        #endif
        #if LOCAL_REWIND_DEBUGGING
        let onChunk: @Sendable (String) -> Void = { emit($0, false) }
        #else
        let onChunk: @Sendable (String) -> Void = { _ in }
        #endif
        do {
            let output = try await MLXQwenModelStore.respondShared(instructions: instructions, prompt: prompt, jsonSchema: jsonSchema, contextWindow: contextWindow, kvCacheSize: kvCacheSize, temperature: temperature, onChunk: onChunk)
            #if LOCAL_REWIND_DEBUGGING
            emit(output, true)
            #endif
            return output
        } catch let failure as StructuredGenerationFailure {
            #if LOCAL_REWIND_DEBUGGING
            emit(failure.partialOutput, false)
            #endif
            throw MeetingAnsweringError.unavailable("Qwen3-4B request \(callNumber)/\(totalCalls) failed: \(failure.localizedDescription)")
        } catch {
            throw MeetingAnsweringError.unavailable("Qwen3-4B could not run: \(error.localizedDescription)")
        }
    }

    private func streamRespond(instructions: String, prompt: String, onChunk: @escaping @Sendable (String) -> Void) async throws -> String {
        do {
            return try await MLXQwenModelStore.respondShared(instructions: instructions, prompt: prompt, jsonSchema: MeetingOutputSchema.answer, contextWindow: contextWindow, kvCacheSize: kvCacheSize, onChunk: onChunk)
        } catch {
            throw MeetingAnsweringError.unavailable("Qwen3-4B could not run: \(error.localizedDescription)")
        }
    }

    private func boundedTranscript(_ transcript: String) -> String {
        let budget = contextWindow - 1_500
        guard estimatedTokenCount(transcript) > budget else { return transcript }
        let maxBytes = budget * 4
        let prefix = String(decoding: transcript.utf8.prefix(maxBytes), as: UTF8.self)
        return prefix + "\n[Transcript truncated to fit the configured \(contextWindow / 1_024)K context window.]"
    }

    private func makeAnswerChunks(from transcript: String) -> [String] {
        let lines = transcript.components(separatedBy: "\n").filter { !$0.isEmpty }
        guard !lines.isEmpty else { return [] }
        let weights = lines.map { max(1, estimatedTokenCount($0)) }
        var ranges: [(Int, Int)] = []
        var start = 0
        while start < lines.count {
            let end = AnswerTranscriptChunker.coreEnd(weights: weights, start: start, limit: questionChunkTokenSize)
            ranges.append((start, end))
            start = end
        }
        return AnswerTranscriptChunker.chunks(lines: lines, weights: weights, ranges: ranges, overlapLimit: answerOverlapTokenLimit)
    }

    private func estimatedTokenCount(_ text: String) -> Int {
        max(1, (text.utf8.count + 3) / 4)
    }
}
