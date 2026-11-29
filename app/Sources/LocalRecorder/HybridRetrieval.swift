import Foundation
import MLX
import MLXLMCommon
import MLXEmbedders
import MLXHuggingFace
import HuggingFace
import Tokenizers

enum RetrievalModel {
    static let modelID = "sentence-transformers/all-MiniLM-L6-v2"
    static let indexID = "sentence-transformers/all-MiniLM-L6-v2#token-chunks-v2"
    static let dimensions = 384
    static let maxInputTokens = 256
    static let targetChunkTokens = 220
}

struct TranscriptTextChunk: Sendable {
    let content: String
    let startTime: Double
    let endTime: Double
}

struct RetrievalChunk: Identifiable, Sendable {
    let id: UUID
    let meetingID: UUID
    let content: String
    let startTime: Double
    let endTime: Double
    let embedding: [Float]
}

actor MiniLMEmbedder {
    static let shared = MiniLMEmbedder()
    private var container: MLXEmbedders.EmbedderModelContainer?

    func prepare(progress: @escaping @Sendable (Progress) -> Void = { _ in }) async throws {
        guard container == nil else { return }
        container = try await EmbedderModelFactory.shared.loadContainer(
            from: #hubDownloader(),
            using: #huggingFaceTokenizerLoader(),
            configuration: EmbedderRegistry.minilm_l6,
            progressHandler: progress
        )
    }

    func embed(_ texts: [String]) async throws -> [[Float]] {
        try await prepare()
        guard let container else { return [] }
        return try await container.perform { context in
            let tokenLists = texts.map { context.tokenizer.encode(text: $0, addSpecialTokens: true) }
            guard tokenLists.allSatisfy({ $0.count <= RetrievalModel.maxInputTokens }) else {
                throw NSError(domain: "MiniLMEmbedding", code: 2, userInfo: [NSLocalizedDescriptionKey: "A transcript chunk exceeded MiniLM’s input limit and was not embedded."])
            }
            guard !tokenLists.isEmpty else { return [] }
            let maxLength = tokenLists.map(\.count).max() ?? 1
            let padded = tokenLists.map { $0 + Array(repeating: 0, count: maxLength - $0.count) }
            let masks = tokenLists.map { tokens in Array(repeating: Float(1), count: tokens.count) + Array(repeating: Float(0), count: maxLength - tokens.count) }
            let input = stacked(padded.map { MLXArray($0) })
            let attentionMask = stacked(masks.map { MLXArray($0) })
            let typeIDs = MLXArray.zeros(like: input)
            let output = context.model(input, positionIds: nil, tokenTypeIds: typeIDs, attentionMask: attentionMask)
            let vectors = context.pooling(output, mask: attentionMask, normalize: true)
            eval(vectors)
            return vectors.map { $0.asArray(Float.self) }
        }
    }

    func chunks(for segments: [TranscriptSegment]) async throws -> [TranscriptTextChunk] {
        try await prepare()
        guard let container else { return [] }
        return try await container.perform { context in
            struct Word {
                let value: String
                let speaker: String
                let segmentID: UUID
                let start: Double
                let end: Double
            }
            let words = segments.flatMap { segment in
                segment.text.split(whereSeparator: \.isWhitespace).map {
                    Word(value: String($0), speaker: segment.speaker, segmentID: segment.id, start: segment.startTime, end: segment.endTime)
                }
            }
            func render(_ range: Range<Int>) -> String {
                var lines: [String] = []
                var current = ""
                var lastID: UUID?
                for index in range {
                    let word = words[index]
                    if lastID != word.segmentID {
                        if !current.isEmpty { lines.append(current) }
                        current = "\(word.speaker): \(word.value)"
                        lastID = word.segmentID
                    } else {
                        current += " " + word.value
                    }
                }
                if !current.isEmpty { lines.append(current) }
                return lines.joined(separator: "\n")
            }
            var chunks: [TranscriptTextChunk] = []
            var start = 0
            while start < words.count {
                var end = start
                while end < words.count {
                    let candidate = render(start..<(end + 1))
                    let tokenCount = context.tokenizer.encode(text: candidate, addSpecialTokens: true).count
                    if tokenCount > RetrievalModel.targetChunkTokens, end > start { break }
                    guard tokenCount <= RetrievalModel.maxInputTokens else {
                        throw NSError(domain: "MiniLMEmbedding", code: 1, userInfo: [NSLocalizedDescriptionKey: "A transcript word exceeds MiniLM’s input limit and could not be indexed without losing text."])
                    }
                    end += 1
                    if tokenCount >= RetrievalModel.targetChunkTokens { break }
                }
                let content = render(start..<end)
                chunks.append(TranscriptTextChunk(content: content, startTime: words[start].start, endTime: words[end - 1].end))
                if end == words.count { break }
                start = max(start + 1, end - 20)
            }
            return chunks
        }
    }
}

enum TranscriptChunker {
    static func makeChunks(_ segments: [TranscriptSegment], targetWords: Int = 140, overlapWords: Int = 24) -> [(content: String, start: Double, end: Double)] {
        var result: [(String, Double, Double)] = []
        var current: [TranscriptSegment] = []
        var words = 0
        var expanded: [TranscriptSegment] = []
        for segment in segments {
            let parts = segment.text.split(whereSeparator: \.isWhitespace)
            if parts.count <= targetWords {
                expanded.append(segment)
            } else {
                let step = max(1, targetWords - overlapWords)
                for start in stride(from: 0, to: parts.count, by: step) {
                    let end = min(start + targetWords, parts.count)
                    expanded.append(TranscriptSegment(id: UUID(), speaker: segment.speaker, text: parts[start..<end].joined(separator: " "), startTime: segment.startTime, endTime: segment.endTime))
                    if end == parts.count { break }
                }
            }
        }
        for segment in expanded {
            let parts = segment.text.split(whereSeparator: \.isWhitespace)
            if parts.isEmpty { continue }
            if !current.isEmpty && words + parts.count > targetWords {
                result.append((current.map { "\($0.speaker): \($0.text)" }.joined(separator: "\n"), current[0].startTime, current[current.count - 1].endTime))
                var tail: [TranscriptSegment] = []
                var tailWords = 0
                for previous in current.reversed() {
                    let count = previous.text.split(whereSeparator: \.isWhitespace).count
                    guard tailWords < overlapWords else { break }
                    tail.insert(previous, at: 0)
                    tailWords += count
                }
                current = tail; words = tailWords
            }
            current.append(segment); words += parts.count
        }
        if !current.isEmpty {
            result.append((current.map { "\($0.speaker): \($0.text)" }.joined(separator: "\n"), current[0].startTime, current[current.count - 1].endTime))
        }
        return result
    }
}
