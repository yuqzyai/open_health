import Foundation
import SwiftUI

enum WorkoutKind: String, CaseIterable, Codable, Identifiable {
    case running = "Running"
    case lifting = "Lifting"
    case cycling = "Cycling"
    case walking = "Walking"
    case hiit = "HIIT"
    case other = "Other"
    var id: String { rawValue }
}

struct SavedWorkout: Identifiable, Codable, Equatable {
    var id: UUID
    var kind: WorkoutKind
    var startUnix: Double
    var endUnix: Double
    var durationS: Double
    var avgHR: Double
    var peakHR: Double
    var zoneSeconds: [Int]

    var durationLabel: String {
        let m = Int(durationS) / 60
        let s = Int(durationS) % 60
        return String(format: "%d:%02d", m, s)
    }
}

/// Local JSON list of finished live workouts.
enum WorkoutLog {
    private static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("live-workouts.json")
    }

    static func load() -> [SavedWorkout] {
        guard let data = try? Data(contentsOf: url),
              let rows = try? JSONDecoder().decode([SavedWorkout].self, from: data) else { return [] }
        return rows.sorted { $0.startUnix > $1.startUnix }
    }

    static func save(_ rows: [SavedWorkout]) {
        guard let data = try? JSONEncoder().encode(rows) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

/// Live workout using the ring's connected HR stream. Always stops the stream
/// on Stop, disconnect, leaving the screen, or a 3-hour safety timeout.
@MainActor
final class WorkoutSessionController: ObservableObject {
    static let shared = WorkoutSessionController()
    static let maxDuration: TimeInterval = 3 * 60 * 60

    @Published var kind: WorkoutKind = .running
    @Published private(set) var active = false
    @Published private(set) var startedAt: Date?
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var avgHR: Double = 0
    @Published private(set) var peakHR: Int = 0
    @Published private(set) var zoneSeconds: [Int] = [0, 0, 0, 0, 0]
    @Published private(set) var history: [SavedWorkout] = WorkoutLog.load()
    @Published var age: Double = 18

    private var tick: Timer?
    private var timeout: Task<Void, Never>?
    private var lastBeatAt: Date?
    private var hrSum: Double = 0
    private var hrCount: Int = 0
    private var cancellable: Task<Void, Never>?

    var maxHR: Double { max(120, 220 - age) }

    func zone(for bpm: Int) -> Int {
        let pct = Double(bpm) / maxHR
        switch pct {
        case ..<0.60: return 1
        case ..<0.70: return 2
        case ..<0.80: return 3
        case ..<0.90: return 4
        default: return 5
        }
    }

    func start(ring: RingSync, age: Double?) {
        guard !active else { return }
        self.age = (age ?? 0) > 0 ? age! : 18
        elapsed = 0
        avgHR = 0
        peakHR = 0
        zoneSeconds = [0, 0, 0, 0, 0]
        hrSum = 0
        hrCount = 0
        lastBeatAt = nil
        startedAt = Date()
        active = true
        LiveHeartRate.shared.start(ring: ring)
        tick = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.onTick() }
        }
        timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.maxDuration * 1_000_000_000))
            await MainActor.run { self?.stop(reason: "timeout") }
        }
        cancellable = Task { [weak self] in
            var lastCount = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                await MainActor.run {
                    guard let self, self.active else { return }
                    let beats = LiveHeartRate.shared.beats
                    if beats.count > lastCount {
                        for bpm in beats[lastCount...] { self.ingest(bpm) }
                        lastCount = beats.count
                    }
                    if case .failed = LiveHeartRate.shared.phase {
                        self.stop(reason: "disconnect")
                    } else if case .idle = LiveHeartRate.shared.phase, self.active, LiveHeartRate.shared.beats.isEmpty == false {
                        // Stream ended under us.
                    }
                }
            }
        }
    }

    func stop(reason: String = "stop") {
        guard active else { return }
        active = false
        tick?.invalidate(); tick = nil
        timeout?.cancel(); timeout = nil
        cancellable?.cancel(); cancellable = nil
        LiveHeartRate.shared.stop(reason: reason)
        if let startedAt, hrCount > 0 {
            let end = Date()
            let row = SavedWorkout(
                id: UUID(), kind: kind,
                startUnix: startedAt.timeIntervalSince1970,
                endUnix: end.timeIntervalSince1970,
                durationS: end.timeIntervalSince(startedAt),
                avgHR: avgHR, peakHR: Double(peakHR),
                zoneSeconds: zoneSeconds
            )
            history.insert(row, at: 0)
            WorkoutLog.save(history)
        }
        startedAt = nil
    }

    private func onTick() {
        guard active, let startedAt else { return }
        elapsed = Date().timeIntervalSince(startedAt)
        if elapsed >= Self.maxDuration { stop(reason: "timeout") }
        if case .failed = LiveHeartRate.shared.phase { stop(reason: "disconnect") }
    }

    private func ingest(_ bpm: Int) {
        let now = Date()
        let dt = lastBeatAt.map { now.timeIntervalSince($0) } ?? 1
        lastBeatAt = now
        hrSum += Double(bpm)
        hrCount += 1
        avgHR = hrSum / Double(hrCount)
        peakHR = max(peakHR, bpm)
        let z = zone(for: bpm)
        if (1...5).contains(z) {
            zoneSeconds[z - 1] += max(1, Int(dt.rounded()))
        }
    }
}

struct WorkoutModeView: View {
    @ObservedObject var ring: RingSync
    var age: Double?
    @ObservedObject private var workout = WorkoutSessionController.shared
    @ObservedObject private var live = LiveHeartRate.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            ZStack {
                Obs.canvas.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Picker("Type", selection: $workout.kind) {
                            ForEach(WorkoutKind.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.menu)
                        .disabled(workout.active)

                        HStack {
                            Button(workout.active ? "Stop Workout" : "Start Workout") {
                                if workout.active { workout.stop() }
                                else { workout.start(ring: ring, age: age) }
                            }
                            .font(Obs.mono(14, .medium))
                            .foregroundStyle(Obs.ink)
                            Spacer()
                            Text(elapsedLabel)
                                .font(Obs.mono(22, .medium)).foregroundStyle(Obs.ink).monospacedDigit()
                        }

                        if workout.active || live.bpm != nil {
                            livePanel
                        }

                        Text(live.status)
                            .font(Obs.mono(12))
                            .foregroundStyle(Obs.ink2)
                            .fixedSize(horizontal: false, vertical: true)

                        if !workout.history.isEmpty {
                            ObsTag("recent workouts", icon: "figure.run")
                            ForEach(workout.history.prefix(12)) { row in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(row.kind.rawValue).font(Obs.mono(13, .medium)).foregroundStyle(Obs.ink)
                                        Spacer()
                                        Text(row.durationLabel).font(Obs.mono(12)).foregroundStyle(Obs.ink2)
                                    }
                                    Text("avg \(Int(row.avgHR.rounded())) · peak \(Int(row.peakHR.rounded())) bpm")
                                        .font(Obs.mono(11)).foregroundStyle(Obs.muted)
                                    Text(zoneLine(row.zoneSeconds))
                                        .font(Obs.mono(10)).foregroundStyle(Obs.muted)
                                }
                                .padding(.vertical, 6)
                            }
                        }
                    }
                    .padding(24)
                }
            }
            .navigationTitle("workout")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .onAppear { workout.age = (age ?? 0) > 0 ? age! : 18 }
            .onDisappear { if workout.active { workout.stop(reason: "left view") } }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active, workout.active { workout.stop(reason: "background") }
            }
        }
    }

    private var elapsedLabel: String {
        let t = Int(workout.elapsed)
        return String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
    }

    private var livePanel: some View {
        let bpm = live.bpm
        let zone = bpm.map { workout.zone(for: $0) } ?? 0
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(bpm.map(String.init) ?? "—")
                    .font(Obs.mono(44, .medium))
                    .foregroundStyle(bpm == nil ? Obs.muted : Obs.heart)
                    .monospacedDigit()
                Text("bpm").font(Obs.mono(13)).foregroundStyle(Obs.ink2)
                Spacer()
                if zone > 0 {
                    Text("Zone \(zone)")
                        .font(Obs.mono(13, .medium))
                        .foregroundStyle(zoneColor(zone))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .overlay(Capsule().strokeBorder(zoneColor(zone), lineWidth: 1))
                }
            }
            zoneBar(active: zone)
            sparkline
            ObsStat(label: "average", value: workout.avgHR > 0 ? "\(Int(workout.avgHR.rounded())) bpm" : "–")
            ObsStat(label: "peak", value: workout.peakHR > 0 ? "\(workout.peakHR) bpm" : "–")
            ObsStat(label: "max HR", value: "\(Int(workout.maxHR.rounded())) bpm")
        }
        .obsCard()
    }

    private func zoneBar(active: Int) -> some View {
        HStack(spacing: 4) {
            ForEach(1...5, id: \.self) { z in
                RoundedRectangle(cornerRadius: 3)
                    .fill(zoneColor(z).opacity(z == active ? 1 : 0.28))
                    .frame(height: 10)
            }
        }
    }

    private var sparkline: some View {
        let beats = Array(live.beats.suffix(60))
        return GeometryReader { geo in
            let maxV = CGFloat(max(beats.max() ?? 1, 1))
            let minV = CGFloat(min(beats.min() ?? 0, Int(maxV) - 1))
            Path { path in
                for (i, bpm) in beats.enumerated() {
                    let x = geo.size.width * CGFloat(i) / CGFloat(max(beats.count - 1, 1))
                    let y = geo.size.height * (1 - (CGFloat(bpm) - minV) / max(maxV - minV, 1))
                    if i == 0 { path.move(to: CGPoint(x: x, y: y)) }
                    else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
            }
            .stroke(Obs.heart, lineWidth: 1.6)
        }
        .frame(height: 56)
    }

    private func zoneColor(_ zone: Int) -> Color {
        switch zone {
        case 1: return Obs.relaxed
        case 2: return Obs.hrv
        case 3: return Obs.engaged
        case 4: return Obs.bad
        default: return Obs.heart
        }
    }

    private func zoneLine(_ seconds: [Int]) -> String {
        seconds.enumerated().map { "Z\($0.offset + 1) \($0.element / 60)m" }.joined(separator: " · ")
    }
}
