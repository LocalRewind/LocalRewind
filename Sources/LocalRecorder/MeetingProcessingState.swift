enum MeetingProcessingState: Equatable, Sendable {
    case queued, processing, complete, skipped
    case retrying(attempt: Int, total: Int)
    case failed(String)
    case waitingForTranscript, waitingForSummaryAndNotes

    var isActive: Bool {
        switch self {
        case .queued, .processing, .retrying: true
        default: false
        }
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    var displayText: String {
        switch self {
        case .queued: "Waiting in queue"
        case .processing: "Processing"
        case .complete: "Complete"
        case .skipped: "Skipped"
        case let .retrying(attempt, total): "Retrying (\(attempt)/\(total))"
        case let .failed(message): "Failed: \(message)"
        case .waitingForTranscript: "Waiting for transcript"
        case .waitingForSummaryAndNotes: "Waiting for summary and notes"
        }
    }
}

extension Dictionary where Key == MeetingProcessingStep, Value == MeetingProcessingState {
    mutating func recordFailure(_ message: String, at step: MeetingProcessingStep) {
        self[step] = .failed(message)
        if step == .transcript {
            for next in MeetingProcessingStep.allCases where next.rawValue > step.rawValue {
                self[next] = .waitingForTranscript
            }
        }
    }
}


extension MeetingProcessingStep {
    static func missingOutputs(hasSummary: Bool, hasNotes: Bool, needsTitle: Bool) -> [Self] {
        var steps: [Self] = []
        if !hasSummary { steps.append(.summary) }
        if !hasNotes { steps.append(.timeline) }
        if needsTitle { steps.append(.title) }
        return steps
    }
}
