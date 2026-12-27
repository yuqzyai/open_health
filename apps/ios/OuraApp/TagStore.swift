import Foundation
import SwiftUI

/// One timestamped note the wearer logged — caffeine, a late meal, a workout —
/// so charts and the day view can show what sat next to a recovery change.
struct DayTag: Identifiable, Codable, Equatable {
    var id: UUID
    var unix: Double
    var label: String
    var note: String

    init(id: UUID = UUID(), unix: Double = Date().timeIntervalSince1970,
         label: String, note: String = "") {
        self.id = id
        self.unix = unix
        self.label = label
        self.note = note
    }

    var date: Date { Date(timeIntervalSince1970: unix) }

    var ymd: String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}

/// Local JSON store for timestamped tags. Lives in Application Support next to
/// the summary cache; nothing leaves the phone.
@MainActor
final class TagStore: ObservableObject {
    static let shared = TagStore()
    static let presets = ["Caffeine", "Late Meal", "Workout", "Sauna", "Stress", "Bad Sleep", "Supplements"]

    @Published private(set) var tags: [DayTag] = []

    private var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("tags.json")
    }

    private init() { load() }

    func load() {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([DayTag].self, from: data) else {
            tags = []
            return
        }
        tags = decoded.sorted { $0.unix < $1.unix }
    }

    func add(_ tag: DayTag) {
        tags.append(tag)
        tags.sort { $0.unix < $1.unix }
        persist()
    }

    func delete(_ tag: DayTag) {
        tags.removeAll { $0.id == tag.id }
        persist()
    }

    func tags(on ymd: String) -> [DayTag] {
        tags.filter { $0.ymd == ymd }
    }

    func tags(from start: Double, to end: Double) -> [DayTag] {
        tags.filter { $0.unix >= start && $0.unix <= end }
    }

    func nearby(unix: Double, window: Double = 20 * 60) -> [DayTag] {
        tags.filter { abs($0.unix - unix) <= window }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(tags) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

/// Compact pin used by the HR / HRV / stress charts.
struct ChartPin: Identifiable, Equatable {
    let unix: Double
    let label: String
    var id: String { "\(unix)-\(label)" }
}

extension TagStore {
    func pins(from start: Double, to end: Double) -> [ChartPin] {
        tags(from: start, to: end).map { ChartPin(unix: $0.unix, label: $0.label) }
    }
}

/// One-tap presets, custom text, optional note, adjustable timestamp.
struct TagComposer: View {
    @ObservedObject var store = TagStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var label = TagStore.presets[0]
    @State private var custom = ""
    @State private var note = ""
    @State private var when = Date()
    var initialDate: Date = Date()

    var body: some View {
        NavigationStack {
            Form {
                Section("Preset") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(TagStore.presets, id: \.self) { preset in
                                Button(preset) { label = preset; custom = "" }
                                    .font(Obs.mono(12, .medium))
                                    .padding(.horizontal, 10).padding(.vertical, 6)
                                    .background(label == preset && custom.isEmpty ? Obs.ink.opacity(0.12) : Obs.rule.opacity(0.4),
                                                in: Capsule())
                                    .foregroundStyle(Obs.ink)
                            }
                        }
                    }
                    .listRowBackground(Color.clear)
                }
                Section("Custom") {
                    TextField("Something else", text: $custom)
                }
                Section("Note") {
                    TextField("Optional note", text: $note)
                }
                Section("When") {
                    DatePicker("Timestamp", selection: $when)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Obs.canvas.ignoresSafeArea())
            .navigationTitle("tag")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let name = custom.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.add(DayTag(unix: when.timeIntervalSince1970,
                                         label: name.isEmpty ? label : name,
                                         note: note.trimmingCharacters(in: .whitespacesAndNewlines)))
                        dismiss()
                    }
                    .disabled(label.isEmpty && custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { when = initialDate }
        }
    }
}

/// Horizontal strip of tags in the visible window, plus a + Tag control.
struct TagStrip: View {
    let tags: [DayTag]
    var onAdd: () -> Void
    @ObservedObject private var store = TagStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                ObsTag("tags", icon: "tag")
                Spacer()
                Button("+ Tag", action: onAdd)
                    .font(Obs.mono(12, .medium))
                    .foregroundStyle(Obs.ink)
            }
            if tags.isEmpty {
                Text("No tags in this window.")
                    .font(Obs.mono(11)).foregroundStyle(Obs.muted)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(tags) { tag in
                            HStack(spacing: 6) {
                                Text(tag.label).font(Obs.mono(11, .medium)).foregroundStyle(Obs.ink)
                                Text(Self.clock(tag.unix)).font(Obs.mono(10)).foregroundStyle(Obs.muted)
                                Button {
                                    store.delete(tag)
                                } label: {
                                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(Obs.muted)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .overlay(Capsule().strokeBorder(Obs.rule, lineWidth: 1))
                        }
                    }
                }
            }
        }
    }

    private static let clockFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f
    }()
    static func clock(_ unix: Double) -> String {
        clockFmt.string(from: Date(timeIntervalSince1970: unix))
    }
}

/// Tags logged on a calendar day — shown on the sleep / day report.
struct DayTagsCard: View {
    let day: String
    @ObservedObject private var store = TagStore.shared
    @State private var composing = false

    var body: some View {
        let rows = store.tags(on: day)
        VStack(alignment: .leading, spacing: 10) {
            TagStrip(tags: rows, onAdd: { composing = true })
            ForEach(rows.filter { !$0.note.isEmpty }) { tag in
                Text("\(tag.label): \(tag.note)")
                    .font(Obs.mono(11)).foregroundStyle(Obs.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .obsCard()
        .sheet(isPresented: $composing) { TagComposer() }
    }
}

/// Toolbar-style + Tag button used on detail screens.
struct AddTagButton: View {
    @State private var composing = false
    var body: some View {
        Button("+ Tag") { composing = true }
            .font(Obs.mono(12, .medium))
            .foregroundStyle(Obs.ink)
            .sheet(isPresented: $composing) { TagComposer() }
    }
}
