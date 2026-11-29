import XCTest
import MLXGuidedGeneration
@testable import LocalRecorder

final class MeetingOutputSchemaTests: XCTestCase {
    /// Walk the decoder's token masks without loading model weights. Rejected
    /// characters cannot be sampled by the same constraint used for inference.
    private func accepts(_ text: String, schema: String) throws -> Bool {
        let vocab = (32...126).map { String(UnicodeScalar($0)!) } + ["<eos>"]
        let eos = vocab.count - 1
        let tokenizer = try GrammarTokenizer(vocab: vocab, vocabType: .raw, eosTokenId: Int32(eos))
        let constraint = try GrammarConstraint(tokenizer: tokenizer, jsonSchema: schema)
        func allowed(_ token: Int, mask: MaskResult) -> Bool {
            !mask.needsApply || (UInt32(bitPattern: mask.mask[token / 32]) & (UInt32(1) << (token % 32))) != 0
        }
        for character in text {
            guard let token = vocab.firstIndex(of: String(character)),
                  allowed(token, mask: try constraint.computeMask()) else { return false }
            _ = try constraint.commitToken(Int32(token))
        }
        return allowed(eos, mask: try constraint.computeMask())
    }

    func testNotesGrammarAcceptsSectionsAndRejectsMalformedResponses() throws {
        XCTAssertTrue(try accepts(#"{"sections":[{"startIndex":0,"action":"new","title":"Pricing","summary":"She said \"yes\"."}]}"#, schema: MeetingOutputSchema.notes))
        for response in [
            #"{"sections":[]}"#,
            #"{"sections":[{"startIndex":"0","action":"new","title":"Pricing","summary":"Notes"}]}"#,
            #"{"sections":[{"startIndex":0,"action":"merge","title":"Pricing","summary":"Notes"}]}"#,
            #"{"sections":[{"startIndex":0,"action":"new","title":"Pricing"}]}"#,
            #"```json{"sections":[]}```"#
        ] {
            XCTAssertFalse(try accepts(response, schema: MeetingOutputSchema.notes), response)
        }
    }

    func testSummaryAndAnswerGrammarsRequireCorrectFieldsAndTypes() throws {
        XCTAssertTrue(try accepts(#"{"summary":"We agreed.","actionItems":[]}"#, schema: MeetingOutputSchema.summary))
        XCTAssertFalse(try accepts(#"{"summary":"We agreed."}"#, schema: MeetingOutputSchema.summary))
        XCTAssertFalse(try accepts(#"{"summary":"We agreed.","actionItems":"None"}"#, schema: MeetingOutputSchema.summary))
        XCTAssertTrue(try accepts(#"{"answer":"None"}"#, schema: MeetingOutputSchema.answer))
        XCTAssertFalse(try accepts(#"{"answer":null}"#, schema: MeetingOutputSchema.answer))
        XCTAssertFalse(try accepts(#"{"answer":"OK","extra":true}"#, schema: MeetingOutputSchema.answer))
    }
}
