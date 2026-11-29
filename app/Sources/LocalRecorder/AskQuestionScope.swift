import Foundation
import Combine

struct AskCitation: Codable, Equatable {
    let meetingID: UUID
    let startTime: TimeInterval
}

struct IndependentQuestion: Identifiable, Codable {
    let id: UUID
    let question: String
    var answer: String?
    var citations: [AskCitation]?
    var error: String?
    var isLoading = true
}

@MainActor
final class AskQuestionScope: ObservableObject {
    @Published private(set) var items: [IndependentQuestion]
    @Published private(set) var isWorking = false
    @Published private(set) var historyError: String?
    private(set) var historyLoadFailed = false

    let meetingIDs: [UUID]
    private let answer: (String) async throws -> (String, [AskCitation])
    private let save: (String) throws -> Void
    private var task: Task<Void, Never>?
    private var isValid = true

    init(meetingIDs: [UUID], load: () throws -> String?, save: @escaping (String) throws -> Void,
         answer: @escaping (String) async throws -> (String, [AskCitation])) {
        self.meetingIDs = meetingIDs
        self.save = save
        self.answer = answer
        do {
            guard let value = try load(), let data = value.data(using: .utf8), let saved = try? JSONDecoder().decode([IndependentQuestion].self, from: data) else {
                items = []
                return
            }
            items = saved.map { item in
                var restored = item
                if restored.isLoading {
                    restored.isLoading = false
                    restored.error = "Answer was interrupted before it finished. Ask again to retry."
                }
                return restored
            }
        } catch {
            items = []
            historyLoadFailed = true
            historyError = "Could not load question history: \(error.localizedDescription)"
        }
    }

    func submit(_ prompt: String) {
        let prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValid, !historyLoadFailed, !prompt.isEmpty, !meetingIDs.isEmpty, !isWorking else { return }
        let id = UUID()
        items.append(IndependentQuestion(id: id, question: prompt))
        isWorking = true
        persist()
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (response, citations) = try await answer(prompt)
                guard isValid else { return }
                update(id) { $0.answer = response; $0.citations = citations; $0.isLoading = false }
            } catch {
                guard isValid else { return }
                update(id) { $0.error = error.localizedDescription; $0.isLoading = false }
            }
            isWorking = false
            task = nil
            persist()
        }
    }

    func invalidate() {
        isValid = false
        task?.cancel()
        task = nil
        isWorking = false
    }

    private func update(_ id: UUID, _ change: (inout IndependentQuestion) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }

    private func persist() {
        guard isValid, !historyLoadFailed, let data = try? JSONEncoder().encode(items), let payload = String(data: data, encoding: .utf8) else { return }
        do { try save(payload); historyError = nil }
        catch { historyError = "Could not save question history: \(error.localizedDescription)" }
    }
}

@MainActor
final class AskQuestionScopes {
    private(set) var scopes: [String: AskQuestionScope] = [:]

    func scope(for key: String, meetingIDs: [UUID], load: () throws -> String?, save: @escaping (String) throws -> Void,
               answer: @escaping (String) async throws -> (String, [AskCitation])) -> AskQuestionScope {
        if let scope = scopes[key], scope.meetingIDs == meetingIDs, !scope.historyLoadFailed { return scope }
        scopes[key]?.invalidate()
        let scope = AskQuestionScope(meetingIDs: meetingIDs, load: load, save: save, answer: answer)
        scopes[key] = scope
        return scope
    }

    func invalidate(meetingID: UUID) {
        let keys = scopes.filter { $0.value.meetingIDs.contains(meetingID) }.map(\.key)
        for key in keys { scopes.removeValue(forKey: key)?.invalidate() }
    }

    func invalidate(projectID: UUID) {
        scopes.removeValue(forKey: "project:\(projectID.uuidString)")?.invalidate()
    }
}
