import Foundation

/// Schemas consumed by the token-level grammar decoder, not just included in a prompt.
enum MeetingOutputSchema {
    // Leave string lengths to the semantic validators: this XGrammar version
    // disallows JSON escape sequences when minLength is specified.
    static let notes = #"""
    {"type":"object","properties":{"sections":{"type":"array","minItems":1,"items":{"type":"object","properties":{"startIndex":{"type":"integer","minimum":0},"action":{"type":"string","enum":["new","continue"]},"title":{"type":"string"},"summary":{"type":"string"}},"required":["startIndex","action","title","summary"],"additionalProperties":false}}},"required":["sections"],"additionalProperties":false}
    """#

    static let summary = #"""
    {"type":"object","properties":{"summary":{"type":"string"},"actionItems":{"type":"array","items":{"type":"string"}}},"required":["summary","actionItems"],"additionalProperties":false}
    """#

    static let answer = #"""
    {"type":"object","properties":{"answer":{"type":"string"}},"required":["answer"],"additionalProperties":false}
    """#
}

struct StructuredGenerationFailure: LocalizedError {
    let reason: String
    let partialOutput: String

    var errorDescription: String? { reason }
}
