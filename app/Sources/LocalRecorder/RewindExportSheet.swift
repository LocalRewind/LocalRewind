import SwiftUI

struct RewindExportSheet: View {
    private enum Scope: String, CaseIterable, Identifiable {
        case everything = "All meetings"
        case dateRange = "Date range"
        case selected = "Selected meetings"
        var id: String { rawValue }
    }
    let meetings: [Meeting]
    let export: ([Meeting], Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var scope: Scope = .everything
    @State private var selected = Set<UUID>()
    @State private var startDate = Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    @State private var endDate = Date()
    @State private var includeSourceTracks = false
    private var dateRangeMeetings: [Meeting] {
        let start = Calendar.current.startOfDay(for: startDate)
        let end = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: endDate)) ?? endDate
        return meetings.filter { $0.date >= start && $0.date < end }
    }
    private var meetingsToExport: [Meeting] {
        switch scope {
        case .everything: meetings
        case .dateRange: dateRangeMeetings
        case .selected: meetings.filter { selected.contains($0.id) }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Export audio & transcripts").font(.title2.bold())
                Text("Choose which meetings’ recordings, transcripts, and basic details to include in one portable .lrew file.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("This is not a full library backup. Summaries, notes, project organization, and question history are not included. Keep your original library to preserve that work.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            GroupBox("Meetings") {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("Export scope", selection: $scope) {
                        Text("All meetings · \(meetings.count)").tag(Scope.everything)
                        Text("Date range").tag(Scope.dateRange)
                        Text("Selected meetings · \(selected.count)").tag(Scope.selected)
                    }
                    .pickerStyle(.radioGroup)
                    if scope == .dateRange {
                        HStack(spacing: 18) {
                            DatePicker("From", selection: $startDate, displayedComponents: .date)
                            DatePicker("Through", selection: $endDate, displayedComponents: .date)
                        }
                        Text("\(dateRangeMeetings.count) meeting\(dateRangeMeetings.count == 1 ? "" : "s") in this range")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if scope == .selected {
                        HStack {
                            Text("Choose recordings to include").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("Select all") { selected = Set(meetings.map(\.id)) }.buttonStyle(.link)
                            Button("Clear") { selected.removeAll() }.buttonStyle(.link)
                        }
                        List(meetings) { meeting in
                            Toggle(isOn: Binding(get: { selected.contains(meeting.id) }, set: { value in
                                if value { selected.insert(meeting.id) } else { selected.remove(meeting.id) }
                            })) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(meeting.title).lineLimit(1)
                                    Text(meeting.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .toggleStyle(.checkbox)
                        }
                        .frame(minHeight: 150, maxHeight: 220)
                    }
                }
                .padding(.top, 4)
            }
            GroupBox("Audio files") {
                VStack(alignment: .leading, spacing: 7) {
                    Toggle("Include original microphone and system tracks", isOn: $includeSourceTracks)
                    Label(includeSourceTracks
                          ? "Larger archive, potentially about 3× the size. You can adjust audio sync after importing."
                          : "Smaller archive. Only the combined recording is included, so audio sync cannot be changed after importing.",
                          systemImage: includeSourceTracks ? "arrow.left.and.right" : "externaldrive")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 4)
            }
            HStack {
                Text("\(meetingsToExport.count) meeting\(meetingsToExport.count == 1 ? "" : "s") selected")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Export") { finish() }
                    .buttonStyle(.borderedProminent)
                    .disabled(meetingsToExport.isEmpty || (scope == .dateRange && startDate > endDate))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(minWidth: 600, minHeight: 500, idealHeight: 580)
    }
    private func finish() {
        let chosen = meetingsToExport
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { export(chosen, includeSourceTracks) }
    }
}

