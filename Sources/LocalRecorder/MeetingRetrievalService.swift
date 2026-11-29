import Foundation
import CryptoKit

protocol RetrievalEmbeddingProvider: Sendable {
    func prepare(progress: @escaping @Sendable (Progress) -> Void) async throws
    func chunks(for segments: [TranscriptSegment]) async throws -> [TranscriptTextChunk]
    func embed(_ texts: [String]) async throws -> [[Float]]
}

extension MiniLMEmbedder: RetrievalEmbeddingProvider {}

@MainActor
final class MeetingRetrievalService {
    let database: RecorderDatabase
    let embedder: any RetrievalEmbeddingProvider
    private var indexingMeetingIDs: Set<UUID> = []

    init(database: RecorderDatabase, embedder: any RetrievalEmbeddingProvider = MiniLMEmbedder.shared) {
        self.database = database
        self.embedder = embedder
    }

    func prepare(progress: @escaping @Sendable (Progress) -> Void) async throws {
        try await ModelRequestQueue.shared.run { [embedder] in try await embedder.prepare(progress: progress) }
    }

    private func transcriptRevision(_ segments: [TranscriptSegment]) -> String {
        let source = segments.map { "\($0.id)|\($0.speaker)|\($0.text)|\($0.startTime)|\($0.endTime)" }.joined(separator: "\n").data(using: .utf8) ?? Data()
        return SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined()
    }

    func indexTranscript(_ meetingID: UUID) async throws {
        guard !indexingMeetingIDs.contains(meetingID) else { return }
        guard try database.meeting(id: meetingID) != nil else { return }
        let segments = try database.transcriptSegments(for: meetingID)
        guard !segments.isEmpty else { return }
        let revision = transcriptRevision(segments)
        let embeddingsEnabled = try database.doubleSetting(for: "retrieval_enabled") == 1
        let indexedModel = embeddingsEnabled ? RetrievalModel.indexID : "keyword-only"
        guard try !database.hasRetrievalIndex(for: meetingID, revision: revision, modelID: indexedModel) else { return }
        indexingMeetingIDs.insert(meetingID)
        do {
            let chunks: [TranscriptTextChunk]
            if embeddingsEnabled {
                chunks = try await ModelRequestQueue.shared.run { [embedder] in
                    try await embedder.chunks(for: segments)
                }
            } else {
                chunks = TranscriptChunker.makeChunks(segments).map { TranscriptTextChunk(content: $0.content, startTime: $0.start, endTime: $0.end) }
            }
            var indexed: [RetrievalChunk] = chunks.map { chunk in
                RetrievalChunk(id: UUID(), meetingID: meetingID, content: chunk.content, startTime: chunk.startTime, endTime: chunk.endTime, embedding: Array(repeating: 0, count: RetrievalModel.dimensions))
            }
            if embeddingsEnabled {
                for start in stride(from: 0, to: chunks.count, by: 16) {
                    let batch = Array(chunks[start..<min(start + 16, chunks.count)])
                    let vectors = try await ModelRequestQueue.shared.run { [embedder] in try await embedder.embed(batch.map(\.content)) }
                    for (offset, pair) in batch.enumerated() where vectors.indices.contains(offset) {
                        let position = start + offset
                        indexed[position] = RetrievalChunk(id: indexed[position].id, meetingID: meetingID, content: pair.content, startTime: pair.startTime, endTime: pair.endTime, embedding: vectors[offset])
                    }
                }
            }
            guard try database.meeting(id: meetingID) != nil else { indexingMeetingIDs.remove(meetingID); return }
            let latestRevision = transcriptRevision(try database.transcriptSegments(for: meetingID))
            guard latestRevision == revision else { indexingMeetingIDs.remove(meetingID); try await indexTranscript(meetingID); return }
            try database.replaceRetrievalChunks(indexed, for: meetingID, revision: revision, modelID: indexedModel)
        } catch {
            indexingMeetingIDs.remove(meetingID)
            throw error
        }
        indexingMeetingIDs.remove(meetingID)
        if !embeddingsEnabled, try database.doubleSetting(for: "retrieval_enabled") == 1 {
            try await indexTranscript(meetingID)
        }
    }

    func hybridSearch(_ query: String, meetingIDs: [UUID], limit: Int = 20) async throws -> [RetrievalChunk] {
        let terms = query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { "\"\($0)\"" }.joined(separator: " OR ")
        let keywords = try database.keywordSearch(terms, meetingIDs: meetingIDs)
        let vector = try database.doubleSetting(for: "retrieval_enabled") == 1 ? ((try? await ModelRequestQueue.shared.run { [embedder] in try await embedder.embed([query]) }.first) ?? []) : []
        let chunks = try vector.isEmpty
            ? database.retrievalChunksByIDs(keywords.map(\.id))
            : database.retrievalChunks(meetingIDs: meetingIDs)
        var ranks: [UUID: Double] = [:]
        if !vector.isEmpty {
            let semantic = chunks.filter { $0.embedding.contains(where: { $0 != 0 }) }.map { chunk in
                (chunk.id, zip(vector, chunk.embedding).reduce(Float(0)) { $0 + $1.0 * $1.1 })
            }.sorted { $0.1 > $1.1 }.prefix(40)
            for (rank, item) in semantic.enumerated() { ranks[item.0, default: 0] += 1 / Double(60 + rank + 1) }
        }
        for item in keywords { ranks[item.id, default: 0] += 1 / Double(60 + item.rank) }
        let byID = Dictionary(uniqueKeysWithValues: chunks.map { ($0.id, $0) })
        return ranks.sorted { $0.value > $1.value }.prefix(limit).compactMap { byID[$0.key] }
    }
}
