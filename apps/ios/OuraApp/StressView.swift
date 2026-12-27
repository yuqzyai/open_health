import Foundation
import SwiftUI

/// Daytime stress / recovery slots from `oura-summary::stress_bins`.
enum StressBins {
    struct Slot: Identifiable {
        let unix: Double
        let ymd: String
        let hour: Int
        let minute: Int
        let hr: Double?
        let hrv: Double?
        let motion: Double
        let score: Double
        let state: String
        var id: Double { unix }
    }

    struct Totals {
        var restored = 0
        var relaxed = 0
        var engaged = 0
        var stressed = 0
        var activity = 0
    }

    struct Baseline {
        var rhr: Double?
        var hrv: Double?
        var source: String = "fallback"
    }

    struct Result {
        var slots: [Slot] = []
        var latest: Slot?
        var totals = Totals()
        var baseline = Baseline()
        var error: String?
    }

    static func load(days: UInt32, minutes: UInt32 = 15) -> Result {
        let json = stressBinsJson(dbPath: DB.readPath(), tzOffset: BucketedHR.tzOffset,
                                  days: days, minutes: minutes)
        guard let data = json.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return Result(error: "unreadable response") }
        if let err = root["error"] as? String { return Result(error: err) }

        let slots = (root["bins"] as? [[String: Any]] ?? []).compactMap { row -> Slot? in
            guard let unix = (row["unix"] as? NSNumber)?.doubleValue,
                  let score = (row["score"] as? NSNumber)?.doubleValue,
                  let state = row["state"] as? String
            else { return nil }
            return Slot(unix: unix,
                        ymd: row["ymd"] as? String ?? "",
                        hour: (row["hour"] as? NSNumber)?.intValue ?? 0,
                        minute: (row["minute"] as? NSNumber)?.intValue ?? 0,
                        hr: (row["hr"] as? NSNumber)?.doubleValue,
                        hrv: (row["hrv_ms"] as? NSNumber)?.doubleValue,
                        motion: (row["motion_s"] as? NSNumber)?.doubleValue ?? 0,
                        score: score, state: state)
        }
        let totalsRow = root["totals"] as? [String: Any] ?? [:]
        let totals = Totals(
            restored: (totalsRow["restored_min"] as? NSNumber)?.intValue ?? 0,
            relaxed: (totalsRow["relaxed_min"] as? NSNumber)?.intValue ?? 0,
            engaged: (totalsRow["engaged_min"] as? NSNumber)?.intValue ?? 0,
            stressed: (totalsRow["stressed_min"] as? NSNumber)?.intValue ?? 0,
            activity: (totalsRow["activity_min"] as? NSNumber)?.intValue ?? 0
        )
        let baseRow = root["baseline"] as? [String: Any] ?? [:]
        let baseline = Baseline(
            rhr: (baseRow["rhr"] as? NSNumber)?.doubleValue,
            hrv: (baseRow["hrv_ms"] as? NSNumber)?.doubleValue,
            source: baseRow["source"] as? String ?? "fallback"
        )
        return Result(slots: slots, latest: slots.last, totals: totals, baseline: baseline)
    }
}

enum StressWindow: String, CaseIterable {
    case h24 = "24h", h48 = "48h", h72 = "72h"
    var hours: Int {
        switch self {
        case .h24: return 24
        case .h48: return 48
        case .h72: return 72
        }
    }
    var days: UInt32 { UInt32(hours / 24 + 1) }
}

/// Dashboard tile: latest state plus today's restored vs stressed time.
struct StressDashboardCard: View {
    var onOpen: () -> Void
    @State private var result = StressBins.Result()

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    ObsTag("daytime stress", icon: "waveform.path")
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 11)).foregroundStyle(Obs.trace)
                }
                if let latest = result.latest {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(latest.state.capitalized)
                            .font(Obs.serif(22)).foregroundStyle(Obs.stress(latest.state))
                        Text("score \(Int(latest.score.rounded()))")
                            .font(Obs.mono(12)).foregroundStyle(Obs.ink2)
                    }
                    Text("Restored \(result.totals.restored) min · Stressed \(result.totals.stressed) min")
                        .font(Obs.mono(12)).foregroundStyle(Obs.ink2)
                } else if let error = result.error {
                    Text(error).font(Obs.mono(12)).foregroundStyle(Obs.bad)
                } else {
                    Text("Sync the ring to see today's recovery curve.")
                        .font(Obs.mono(12)).foregroundStyle(Obs.ink2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .obsCard()
        .task {
            let out = await Task.detached(priority: .userInitiated) {
                StressBins.load(days: 2, minutes: 15)
            }.value
            result = out
        }
    }
}

/// Full stress screen: 24 / 48 / 72 h windows, color-coded curve, zone minutes.
struct StressDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var window: StressWindow = .h24
    @State private var result = StressBins.Result()
    @State private var loading = true
    @State private var selected: StressBins.Slot?
    @State private var composing = false
    @ObservedObject private var tags = TagStore.shared

    private var visible: [StressBins.Slot] {
        guard let newest = result.slots.last?.unix else { return [] }
        let cut = newest - Double(window.hours) * 3600
        return result.slots.filter { $0.unix >= cut }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Obs.canvas.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Each 15-minute slot compares heart rate, HRV, and motion with your rolling baseline. Workouts are tagged activity so they are not counted as stress.")
                            .font(Obs.prose(14)).foregroundStyle(Obs.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                        Picker("Window", selection: $window) {
                            ForEach(StressWindow.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: window) { _, _ in selected = nil; reload() }

                        if let error = result.error {
                            Text(error).font(Obs.mono(12)).foregroundStyle(Obs.bad)
                        } else if visible.isEmpty {
                            Text(loading ? "Reading the ring database…" : "No daytime slots in this window yet.")
                                .font(Obs.mono(12)).foregroundStyle(Obs.ink2)
                        } else {
                            readout
                            StressCurveChart(slots: visible, windowHours: window.hours,
                                             pins: pins, selected: $selected)
                                .frame(height: 248)
                            zoneTotals
                            TagStrip(tags: windowTags, onAdd: { composing = true })
                        }
                    }
                    .padding(24)
                }
            }
            .navigationTitle("daytime stress")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { AddTagButton() }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .sheet(isPresented: $composing) { TagComposer() }
            .task { reload() }
        }
    }

    private var pins: [ChartPin] {
        guard let first = visible.first?.unix, let last = visible.last?.unix else { return [] }
        return tags.pins(from: first, to: last + 15 * 60)
    }

    private var windowTags: [DayTag] {
        guard let first = visible.first?.unix, let last = visible.last?.unix else { return [] }
        return tags.tags(from: first, to: last + 15 * 60)
    }

    @ViewBuilder private var readout: some View {
        if let slot = selected {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(slot.state.capitalized)
                        .font(Obs.mono(28, .medium)).foregroundStyle(Obs.stress(slot.state))
                    Text("score \(Int(slot.score.rounded()))")
                        .font(Obs.mono(13)).foregroundStyle(Obs.ink2)
                }
                Text(detailLine(slot))
                    .font(Obs.mono(10)).foregroundStyle(Obs.muted)
                    .fixedSize(horizontal: false, vertical: true)
                let near = tags.nearby(unix: slot.unix + 7 * 60)
                if !near.isEmpty {
                    Text(near.map(\.label).joined(separator: " · "))
                        .font(Obs.mono(11)).foregroundStyle(Obs.ink2)
                }
            }
        } else if let latest = visible.last {
            VStack(alignment: .leading, spacing: 4) {
                Text(latest.state.capitalized)
                    .font(Obs.mono(28, .medium)).foregroundStyle(Obs.stress(latest.state))
                Text("latest · \(HourlyHeartRateSection.axisStamp(latest.unix))")
                    .font(Obs.mono(10)).foregroundStyle(Obs.muted)
            }
        }
    }

    private func detailLine(_ slot: StressBins.Slot) -> String {
        var parts = ["\(String(slot.ymd.suffix(5))) \(String(format: "%02d:%02d", slot.hour, slot.minute))"]
        if let hr = slot.hr { parts.append("\(Int(hr.rounded())) bpm") }
        if let hrv = slot.hrv { parts.append("\(Int(hrv.rounded())) ms") }
        if slot.motion > 0 { parts.append("motion \(Int(slot.motion.rounded()))s") }
        return parts.joined(separator: " · ")
    }

    private var zoneTotals: some View {
        let slots = visible
        func minutes(_ state: String) -> Int { slots.filter { $0.state == state }.count * 15 }
        return VStack(spacing: 10) {
            ObsStat(label: "restored", value: "\(minutes("restored")) min", accent: Obs.restored)
            ObsStat(label: "relaxed", value: "\(minutes("relaxed")) min", accent: Obs.relaxed)
            ObsStat(label: "engaged", value: "\(minutes("engaged")) min", accent: Obs.engaged)
            ObsStat(label: "stressed", value: "\(minutes("stressed")) min", accent: Obs.stressed)
            ObsStat(label: "activity", value: "\(minutes("activity")) min")
            if result.baseline.source == "fallback" {
                Text("Day-1 baseline: using typical resting values until a few nights are stored.")
                    .font(Obs.mono(11)).foregroundStyle(Obs.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .obsCard()
    }

    private func reload() {
        loading = true
        let days = window.days
        Task.detached(priority: .userInitiated) {
            let out = StressBins.load(days: days, minutes: 15)
            await MainActor.run { result = out; loading = false }
        }
    }
}

/// Color-coded stress curve on the same real-time axis as the HR / HRV charts.
struct StressCurveChart: View {
    let slots: [StressBins.Slot]
    let windowHours: Int
    var pins: [ChartPin] = []
    @Binding var selected: StressBins.Slot?

    private let slotSeconds: Double = 15 * 60
    private let minSlotWidth: CGFloat = 8

    private var domain: [Double] {
        guard let first = slots.first?.unix, let newest = slots.last?.unix else { return [] }
        let windowSpan = Double(windowHours) * 3600
        let dataSpan = newest - first + slotSeconds
        let start: Double
        let end: Double
        if dataSpan + slotSeconds < windowSpan {
            start = first - slotSeconds
            end = newest + slotSeconds
        } else {
            end = newest
            start = newest - Double(max(1, windowHours * 4) - 1) * slotSeconds
        }
        let count = max(1, Int(((end - start) / slotSeconds).rounded()) + 1)
        return (0..<count).map { start + Double($0) * slotSeconds }
    }

    var body: some View {
        let bySlot = Dictionary(uniqueKeysWithValues: slots.map { ($0.unix, $0) })
        let domain = domain
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                let needed = CGFloat(max(domain.count, 1)) * minSlotWidth
                let scroll = needed > geo.size.width + 0.5
                let chartWidth = scroll ? needed : geo.size.width
                Group {
                    if scroll {
                        ScrollView(.horizontal, showsIndicators: false) {
                            plot(width: chartWidth, height: geo.size.height, domain: domain, bySlot: bySlot)
                        }
                        .defaultScrollAnchor(.trailing)
                    } else {
                        plot(width: geo.size.width, height: geo.size.height, domain: domain, bySlot: bySlot)
                    }
                }
            }
            HStack {
                if let first = domain.first {
                    Text(HourlyHeartRateSection.axisStamp(first))
                        .font(Obs.mono(9)).foregroundStyle(Obs.ink2)
                }
                Spacer()
                Text(selected == nil ? "touch a slot" : " ")
                    .font(Obs.mono(9)).foregroundStyle(Obs.muted)
                Spacer()
                if let last = domain.last {
                    Text(HourlyHeartRateSection.axisStamp(last + slotSeconds))
                        .font(Obs.mono(9)).foregroundStyle(Obs.ink2)
                }
            }
            legend
        }
    }

    private var legend: some View {
        HStack(spacing: 10) {
            ForEach(["restored", "relaxed", "engaged", "stressed"], id: \.self) { state in
                HStack(spacing: 4) {
                    Circle().fill(Obs.stress(state)).frame(width: 7, height: 7)
                    Text(state).font(Obs.mono(9)).foregroundStyle(Obs.muted)
                }
            }
        }
    }

    private func plot(width: CGFloat, height: CGFloat, domain: [Double],
                      bySlot: [Double: StressBins.Slot]) -> some View {
        let slotWidth = width / CGFloat(max(domain.count, 1))
        return Canvas { ctx, size in
            for tick in [0.0, 25.0, 50.0, 75.0, 100.0] {
                var grid = Path()
                let gy = size.height * (1 - CGFloat(tick / 100))
                grid.move(to: CGPoint(x: 0, y: gy))
                grid.addLine(to: CGPoint(x: size.width, y: gy))
                ctx.stroke(grid, with: .color(Obs.trace.opacity(0.55)), lineWidth: 0.6)
            }
            var run: [(CGFloat, CGFloat, Color)] = []
            func flush() {
                guard run.count >= 2 else { run.removeAll(); return }
                var line = Path()
                line.move(to: CGPoint(x: run[0].0, y: run[0].1))
                for p in run.dropFirst() { line.addLine(to: CGPoint(x: p.0, y: p.1)) }
                ctx.stroke(line, with: .color(run.last?.2 ?? Obs.ink),
                           style: StrokeStyle(lineWidth: 1.8, lineJoin: .round))
                run.removeAll()
            }
            for (i, start) in domain.enumerated() {
                let cx = slotWidth * (CGFloat(i) + 0.5)
                guard let slot = bySlot[start] else { flush(); continue }
                let y = size.height * (1 - CGFloat(slot.score / 100))
                let color = Obs.stress(slot.state)
                let bar = CGRect(x: cx - min(5, slotWidth * 0.3), y: y,
                                 width: min(10, slotWidth * 0.6),
                                 height: max(4, size.height - y))
                ctx.fill(Path(roundedRect: bar, cornerRadius: 3), with: .color(color.opacity(selected?.unix == start ? 0.55 : 0.32)))
                run.append((cx, y, color))
            }
            flush()
            for pin in pins {
                guard let first = domain.first, let last = domain.last else { continue }
                guard pin.unix >= first && pin.unix <= last + slotSeconds else { continue }
                let frac = (pin.unix - first) / max(last + slotSeconds - first, 1)
                let x = CGFloat(frac) * size.width
                var mark = Path()
                mark.move(to: CGPoint(x: x, y: 0))
                mark.addLine(to: CGPoint(x: x, y: 10))
                ctx.stroke(mark, with: .color(Obs.ink), lineWidth: 1.2)
                ctx.fill(Path(ellipseIn: CGRect(x: x - 2.5, y: 0, width: 5, height: 5)), with: .color(Obs.ink))
            }
            if let selected, let i = domain.firstIndex(of: selected.unix) {
                let cx = slotWidth * (CGFloat(i) + 0.5)
                var cursor = Path()
                cursor.move(to: CGPoint(x: cx, y: 0))
                cursor.addLine(to: CGPoint(x: cx, y: size.height))
                ctx.stroke(cursor, with: .color(Obs.ink.opacity(0.7)), lineWidth: 1)
            }
        }
        .frame(width: width, height: height)
        .contentShape(Rectangle())
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { g in
                    let i = Int(g.location.x / max(slotWidth, 0.001))
                    guard domain.indices.contains(i) else { return }
                    selected = bySlot[domain[i]]
                }
        )
    }
}
