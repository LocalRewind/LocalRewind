import XCTest
@testable import LocalRecorder

final class AnswerTranscriptChunkerTests: XCTestCase {
    func testUnevenLinesKeepEveryCoreLineAndBoundBothOverlaps() {
        let lines = ["one", "two", "large", "four", "five"]
        let weights = [1, 2, 8, 1, 2]
        let overlapLimit = 3
        var ranges: [(Int, Int)] = []
        var start = 0
        while start < lines.count {
            let end = AnswerTranscriptChunker.coreEnd(weights: weights, start: start, limit: 3)
            ranges.append((start, end))
            start = end
        }

        let chunks = AnswerTranscriptChunker.chunks(lines: lines, weights: weights, ranges: ranges, overlapLimit: overlapLimit)

        XCTAssertEqual(ranges.map { Array(lines[$0.0..<$0.1]) }.flatMap { $0 }, lines)
        XCTAssertEqual(chunks, ["one\ntwo", "one\ntwo\nlarge\nfour\nfive", "four\nfive"])
        for ((start, end), chunk) in zip(ranges, chunks) {
            let chunkLines = chunk.components(separatedBy: "\n")
            let leftOverlap = chunkLines.prefix { line in
                guard let index = lines.firstIndex(of: line) else { return false }
                return index < start
            }.reduce(0) { $0 + weights[lines.firstIndex(of: $1)!] }
            let rightOverlap = chunkLines.reversed().prefix { line in
                guard let index = lines.firstIndex(of: line) else { return false }
                return index >= end
            }.reduce(0) { $0 + weights[lines.firstIndex(of: $1)!] }
            XCTAssertLessThanOrEqual(leftOverlap, overlapLimit)
            XCTAssertLessThanOrEqual(rightOverlap, overlapLimit)
        }
    }
}
