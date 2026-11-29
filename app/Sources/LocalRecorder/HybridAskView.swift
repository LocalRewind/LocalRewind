import SwiftUI
import MarkdownUI

struct HybridAskView: View {
    @ObservedObject var model: RecorderModel
    let meetingIDs: [UUID]
    let title: String
    var openSource: ((UUID) -> Void)? = nil

    @State private var question = ""
    @ObservedObject private var scope: AskQuestionScope

    init(model: RecorderModel, meetingIDs: [UUID], title: String, historyKey: String, openSource: ((UUID) -> Void)? = nil) {
        self.model = model
        self.meetingIDs = meetingIDs
        self.title = title
        self.openSource = openSource
        _scope = ObservedObject(wrappedValue: model.askQuestionScope(for: historyKey, meetingIDs: meetingIDs))
    }

    private var questionItems: [IndependentQuestion] { scope.items }
    private var isWorking: Bool { scope.isWorking }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 12) {
                    Image(systemName: "text.magnifyingglass")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 44, height: 44)
                        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.title3.weight(.semibold))
                        Text("Separate questions. Answers grounded in your meetings.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }

                if meetingIDs.isEmpty && questionItems.isEmpty {
                    ContentUnavailableView("No meetings in this project", systemImage: "waveform", description: Text("Add recordings to the project to ask questions about them."))
                        .frame(maxWidth: .infinity, minHeight: 180)
                } else {
                    HStack {
                        Text("Questions").font(.headline)
                        Text("\(questionItems.count)")
                            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Color.secondary.opacity(0.10), in: Capsule())
                        Spacer()
                        if !questionItems.isEmpty {
                            Text("Newest first").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Group {
                        LazyVStack(alignment: .leading, spacing: 16) {
                            if questionItems.isEmpty {
                                VStack(spacing: 8) {
                                    Image(systemName: "doc.text")
                                        .font(.system(size: 26, weight: .light))
                                        .foregroundStyle(.tertiary)
                                    Text("Your answers will appear here").font(.callout.weight(.medium))
                                    Text("Use the question form below. Each answer stands on its own.")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity).padding(.vertical, 28)
                            }
                            ForEach(questionItems.reversed()) { item in
                                answerCard(item)
                            }
                        }
                        .padding(1)
                    }
                }
                if let status = model.embeddingStatus, model.embeddingProgress != nil {
                    HStack { ProgressView(value: model.embeddingProgress); Text(status).font(.caption).foregroundStyle(.secondary) }
                }
                if let error = scope.historyError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.red)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !meetingIDs.isEmpty {
                VStack(spacing: 0) {
                    Divider()
                    questionForm.padding(12)
                }
                .background(.bar)
            }
        }
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .background(.background, in: RoundedRectangle(cornerRadius: 16))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.separator.opacity(0.4)))
        .task(id: meetingIDs) {
            for id in meetingIDs { model.indexTranscript(id) }
        }
    }

    private var questionForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New question").font(.callout.weight(.semibold))
            TextField("What would you like to know?", text: $question, axis: .vertical)
                .lineLimit(1...3)
                .textFieldStyle(.plain)
                .padding(12)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator.opacity(0.6)))
                .onSubmit { submit() }
            if questionItems.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { suggestions }
                    VStack(alignment: .leading, spacing: 8) { suggestions }
                }
            }
            HStack {
                Text("Each question is answered independently.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(action: submit) {
                    Label(isWorking ? "Preparing answer…" : "Get answer", systemImage: "sparkles")
                }
                .buttonStyle(.borderedProminent)
                .disabled(isWorking || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private var suggestions: some View {
        ForEach(["What decisions were made?", "What are the next steps?", "What remains unresolved?"], id: \.self) { suggestion in
            Button(suggestion) { question = suggestion }
                .buttonStyle(.bordered).controlSize(.small)
        }
    }

    private func answerCard(_ item: IndependentQuestion) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Text(item.question)
                    .font(.headline).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let answer = item.answer {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(answer, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .help("Copy answer")
                    .accessibilityLabel("Copy answer")
                }
            }
            if let answer = item.answer {
                Markdown(answer)
                    .markdownTheme(.basic)
                    .markdownImageProvider(.asset)
                    .markdownInlineImageProvider(.asset)
                    .textSelection(.enabled)
                sourceButtons(item)
            } else if let itemError = item.error {
                Label(itemError, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.red)
            } else if item.isLoading {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Finding relevant passages and preparing your answer…")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator.opacity(0.4)))
    }

    @ViewBuilder private func sourceButtons(_ item: IndependentQuestion) -> some View {
        if let citations = item.citations, !citations.isEmpty {
            Divider()
            DisclosureGroup("Sources · \(citations.count)") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), alignment: .leading)], alignment: .leading, spacing: 8) {
                    ForEach(citations.indices, id: \.self) { index in
                        let citation = citations[index]
                        if let meeting = model.meetings.first(where: { $0.id == citation.meetingID }) {
                            let sourceTitle = "[S\(index + 1)] · \(meeting.title)"
                            Group {
                                if let openSource {
                                    Button(model.formatted(citation.startTime)) {
                                        openSource(citation.meetingID)
                                    }
                                    .buttonStyle(.link)
                                    .accessibilityLabel("\(sourceTitle), \(model.formatted(citation.startTime))")
                                } else {
                                    Text(model.formatted(citation.startTime))
                                }
                            }
                            .font(.caption.monospacedDigit())
                            .help(sourceTitle)
                        } else {
                            Text("[S\(index + 1)] Source unavailable")
                        }
                    }
                }
                .padding(.top, 8)
            }
            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
        }
    }

    private func submit() {
        let prompt = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !meetingIDs.isEmpty, !isWorking else { return }
        question = ""
        scope.submit(prompt)
    }
}
