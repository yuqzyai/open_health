import Foundation
import SwiftUI

/// Bucketed heart-rate bars — the day-shaped HR view behind the dashboard's heart
/// rate cell.
///
/// The nightly RHR trend says how the last few weeks of sleep went; it says nothing
/// about the day you are in. One bar per local-clock slot does: it spans that slot's
/// 5th-to-95th percentile band, with a tick at the median. Percentiles, not raw
/// extremes — a single misdetected beat is not "your peak heart rate", and the ring's
/// beat streams do emit them. The true min/max ride along for the touch readout. No
/// open/close — that is a stock-chart habit, and a heart rate has no opening price.
/// Aggregation happens in Rust (`oura-summary::hourly_hr`) because it walks the whole
/// event table — the same read the summary does, not a second decoding of the
/// database in Swift.
enum BucketedHR {
    struct Bar: Identifiable {
        let unix: Double        // UTC start of the local slot
        let ymd: String
        let hour: Int
        let minute: Int
        let low: Double         // 5th percentile of the slot's beats
        let high: Double        // 95th percentile
        let median: Double
        let min: Double         // true extremes, for the readout only
        let max: Double
        let count: Int
        var id: Double { unix }
    }

    struct Reading {
        let bpm: Double
        let unix: Double
    }

    struct Result {
        var bars: [Bar] = []
        var latest: Reading?
        var error: String?
    }

    /// Whole hours from UTC — the offset the whole stack (web `--tz-offset`, the model
    /// runners, this FFI) speaks. Matches `Core.base()`.
    static var tzOffset: Int64 {
        Int64((Double(TimeZone.current.secondsFromGMT()) / 3600).rounded())
    }

    static func load(days: UInt32, minutes: UInt32) -> Result {
        let json = hrBinsJson(dbPath: DB.readPath(), tzOffset: tzOffset, days: days, minutes: minutes)
        guard let data = json.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return Result(error: "unreadable response") }
        if let err = root["error"] as? String { return Result(error: err) }

        let bars = (root["bins"] as? [[String: Any]] ?? []).compactMap { row -> Bar? in
            guard let unix = (row["unix"] as? NSNumber)?.doubleValue,
                  let low = (row["low"] as? NSNumber)?.doubleValue,
                  let high = (row["high"] as? NSNumber)?.doubleValue
            else { return nil }
            return Bar(unix: unix,
                       ymd: row["ymd"] as? String ?? "",
                       hour: (row["hour"] as? NSNumber)?.intValue ?? 0,
                       minute: (row["minute"] as? NSNumber)?.intValue ?? 0,
                       low: low, high: high,
                       median: (row["median"] as? NSNumber)?.doubleValue ?? (low + high) / 2,
                       min: (row["min"] as? NSNumber)?.doubleValue ?? low,
                       max: (row["max"] as? NSNumber)?.doubleValue ?? high,
                       count: (row["count"] as? NSNumber)?.intValue ?? 0)
        }
        let latest = (root["latest"] as? [String: Any]).flatMap { l -> Reading? in
            guard let bpm = (l["bpm"] as? NSNumber)?.doubleValue,
                  let unix = (l["unix"] as? NSNumber)?.doubleValue else { return nil }
            return Reading(bpm: bpm, unix: unix)
        }
        return Result(bars: bars, latest: latest)
    }
}

protocol VitalRangeBar: Identifiable {
    var unix: Double { get }
    var low: Double { get }
    var high: Double { get }
    var median: Double { get }
}

extension BucketedHR.Bar: VitalRangeBar {}

enum HRResolution: String, CaseIterable {
    case m5 = "5m", h1 = "1h"
    var minutes: UInt32 {
        switch self {
        case .m5: return 5
        case .h1: return 60
        }
    }
    var slotSeconds: Double { Double(minutes) * 60 }
    var windows: [HRWindow] {
        switch self {
        case .m5: return [.h1, .h6, .h24, .h48, .h72]
        case .h1: return [.h24, .h48, .h72, .d7]
        }
    }
    var defaultWindow: HRWindow { .h24 }
}

enum HRWindow: String, CaseIterable {
    case h1 = "1h", h6 = "6h", h24 = "24h", h48 = "48h", h72 = "72h", d7 = "7d"
    /// Hours drawn, gaps included — the axis is real time, so a night the ring
    /// spent on the charger reads as a gap, not as a shorter chart.
    var hours: Int {
        switch self {
        case .h1: return 1
        case .h6: return 6
        case .h24: return 24
        case .h48: return 48
        case .h72: return 72
        case .d7: return 24 * 7
        }
    }
    /// What to ask the FFI for — one extra day so switching windows never refetches
    /// a too-short history.
    var days: UInt32 { UInt32(max(1, (hours + 23) / 24) + 1) }
}

/// The bucketed panel: current reading, the range bars, and the window's extremes.
struct HourlyHeartRateSection: View {
    @State private var resolution: HRResolution = .h1
    @State private var window: HRWindow = .h24
    @State private var result = BucketedHR.Result()
    @State private var loading = true
    @State private var selected: BucketedHR.Bar?
    @State private var composing = false
    @ObservedObject private var tags = TagStore.shared

    private var slotCount: Int {
        max(1, window.hours * 60 / Int(resolution.minutes))
    }

    /// The bars inside the chosen window, anchored on the newest slot that has
    /// data — a ring that last synced yesterday still fills the chart.
    private var visible: [BucketedHR.Bar] {
        guard let newest = result.bars.last?.unix else { return [] }
        let cut = newest - Double(slotCount - 1) * resolution.slotSeconds
        return result.bars.filter { $0.unix >= cut }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                ObsTag(resolution == .h1 ? "hourly" : "heart rate", icon: "chart.bar.fill")
                Spacer()
                if loading { ProgressView().controlSize(.mini).tint(Obs.ink) }
            }
            Picker("Resolution", selection: $resolution) {
                ForEach(HRResolution.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .onChange(of: resolution) { _, newValue in
                selected = nil
                if !newValue.windows.contains(window) {
                    window = newValue.defaultWindow
                }
                reload()
            }
            Picker("Window", selection: $window) {
                ForEach(resolution.windows, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .onChange(of: window) { _, _ in selected = nil; reload() }

            if let error = result.error {
                Text(error).font(Obs.mono(12)).foregroundStyle(Obs.bad)
                    .fixedSize(horizontal: false, vertical: true)
            } else if visible.isEmpty {
                Text(loading ? "Reading the ring database…"
                             : "No beats stored for this window yet. Sync the ring.")
                    .font(Obs.mono(12)).foregroundStyle(Obs.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                readout
                VitalRangeChart(bars: visible, windowHours: window.hours,
                                slotSeconds: resolution.slotSeconds, accent: Obs.heart,
                                selected: $selected, pins: visiblePins)
                    .frame(height: 248)
                TagStrip(tags: visibleTags, onAdd: { composing = true })
                stats
            }
        }
        .obsCard()
        .sheet(isPresented: $composing) { TagComposer() }
        .task { reload() }
    }

    private var visiblePins: [ChartPin] {
        guard let first = visible.first?.unix, let last = visible.last?.unix else { return [] }
        return tags.pins(from: first, to: last + resolution.slotSeconds)
    }

    private var visibleTags: [DayTag] {
        guard let first = visible.first?.unix, let last = visible.last?.unix else { return [] }
        return tags.tags(from: first, to: last + resolution.slotSeconds)
    }

    /// Either the slot you are touching, or the latest reading when nothing is held.
    @ViewBuilder private var readout: some View {
        if let bar = selected {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(Int(bar.low.rounded()))–\(Int(bar.high.rounded()))")
                        .font(Obs.mono(30, .medium)).foregroundStyle(Obs.ink).monospacedDigit()
                    Text("bpm").font(Obs.mono(13)).foregroundStyle(Obs.ink2)
                }
                Text("\(Self.dayLabel(bar)) · \(Self.clock(bar)) · median \(Int(bar.median.rounded())) · range \(Int(bar.min.rounded()))–\(Int(bar.max.rounded())) · \(bar.count) beats")
                    .font(Obs.mono(10)).foregroundStyle(Obs.muted)
                    .fixedSize(horizontal: false, vertical: true)
                let near = tags.nearby(unix: bar.unix + resolution.slotSeconds / 2)
                if !near.isEmpty {
                    Text(near.map(\.label).joined(separator: " · "))
                        .font(Obs.mono(11)).foregroundStyle(Obs.ink2)
                }
            }
        } else if let latest = result.latest {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(Int(latest.bpm.rounded()))")
                        .font(Obs.mono(30, .medium)).foregroundStyle(Obs.ink).monospacedDigit()
                    Text("bpm").font(Obs.mono(13)).foregroundStyle(Obs.ink2)
                    Text("latest").font(Obs.mono(10)).foregroundStyle(Obs.muted)
                }
                Text(Self.stamp(latest.unix)).font(Obs.mono(10)).foregroundStyle(Obs.muted)
            }
        }
    }

    private var stats: some View {
        let lows = visible.map(\.low), highs = visible.map(\.high)
        let beats = visible.reduce(0) { $0 + $1.count }
        let weighted = visible.reduce(0.0) { $0 + $1.median * Double($1.count) }
        let slotWord = resolution == .h1 ? "hour" : "slot"
        return VStack(spacing: 10) {
            if let lo = lows.min() { ObsStat(label: "quietest \(slotWord)", value: "\(Int(lo.rounded())) bpm") }
            if let hi = highs.max() { ObsStat(label: "busiest \(slotWord)", value: "\(Int(hi.rounded())) bpm") }
            if beats > 0 { ObsStat(label: "typical", value: "\(Int((weighted / Double(beats)).rounded())) bpm") }
            ObsStat(label: "\(slotWord)s with data", value: "\(visible.count)/\(slotCount)")
        }
        .padding(.top, 2)
    }

    private func reload() {
        loading = true
        let days = window.days
        let minutes = resolution.minutes
        Task.detached(priority: .userInitiated) {
            let out = BucketedHR.load(days: days, minutes: minutes)
            await MainActor.run { result = out; loading = false }
        }
    }

    private static let stampFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MMM d HH:mm"; return f
    }()
    static func stamp(_ unix: Double) -> String {
        stampFmt.string(from: Date(timeIntervalSince1970: unix))
    }
    static func dayLabel(_ bar: BucketedHR.Bar) -> String { String(bar.ymd.suffix(5)) }
    static func clock(_ bar: BucketedHR.Bar) -> String {
        String(format: "%02d:%02d", bar.hour, bar.minute)
    }
    static func axisStamp(_ unix: Double) -> String {
        axisFmt.string(from: Date(timeIntervalSince1970: unix))
    }
    private static let axisFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm"; return f
    }()
}

/// Range capsules on a real-time axis. The plotted x-domain follows the populated
/// data when that span is shorter than the selected window, so a fresh sync fills
/// the chart instead of collapsing into a sliver. Axis labels always name that
/// same domain. Fine buckets over a long window scroll horizontally, starting on
/// the newest slot, with a readable minimum slot width.
struct VitalRangeChart<Bar: VitalRangeBar>: View {
    let bars: [Bar]
    let windowHours: Int
    let slotSeconds: Double
    let accent: Color
    @Binding var selected: Bar?
    var pins: [ChartPin] = []

    private let minSlotWidth: CGFloat = 8
    private let minFitSeconds: Double = 12 * 60

    private var windowSlotCount: Int {
        max(1, Int((Double(windowHours) * 3600 / slotSeconds).rounded()))
    }

    /// Slot starts covering the plotted domain, oldest first. Gaps stay empty slots.
    private var slots: [Double] {
        guard let first = bars.first?.unix, let newest = bars.last?.unix else { return [] }
        let step = slotSeconds
        let dataSpan = newest - first + step
        let windowSpan = Double(windowHours) * 3600
        let start: Double
        let end: Double
        if dataSpan + step < windowSpan {
            var lo = first - step
            var hi = newest + step
            let span = hi - lo + step
            if span < minFitSeconds {
                let extra = minFitSeconds - span
                lo -= (extra / 2 / step).rounded(.down) * step
                hi += (extra / 2 / step).rounded(.up) * step
            }
            start = lo
            end = hi
        } else {
            end = newest
            start = newest - Double(windowSlotCount - 1) * step
        }
        let count = max(1, Int(((end - start) / step).rounded()) + 1)
        return (0..<count).map { start + Double($0) * step }
    }

    private var yDomain: (lo: Double, hi: Double, ticks: [Double]) {
        let rawLo = bars.map(\.low).min() ?? 40
        let rawHi = bars.map(\.high).max() ?? 120
        let lo = (floor((rawLo - 4) / 20) * 20)
        let hi = (ceil((rawHi + 4) / 20) * 20)
        let top = max(hi, lo + 20)
        var ticks: [Double] = []
        var v = lo
        while v <= top + 0.1 {
            ticks.append(v)
            v += 20
        }
        return (lo, top, ticks)
    }

    var body: some View {
        let bySlot = Dictionary(uniqueKeysWithValues: bars.map { ($0.unix, $0) })
        let slots = slots
        let y = yDomain

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                yAxis(y)
                    .frame(maxHeight: .infinity)
                GeometryReader { geo in
                    let needed = CGFloat(max(slots.count, 1)) * minSlotWidth
                    let scroll = needed > geo.size.width + 0.5
                    let chartWidth = scroll ? needed : geo.size.width
                    Group {
                        if scroll {
                            ScrollView(.horizontal, showsIndicators: false) {
                                plot(width: chartWidth, height: geo.size.height,
                                     slots: slots, bySlot: bySlot, y: y)
                            }
                            .defaultScrollAnchor(.trailing)
                        } else {
                            plot(width: geo.size.width, height: geo.size.height,
                                 slots: slots, bySlot: bySlot, y: y)
                        }
                    }
                }
            }
            axisLabels(slots)
        }
        .frame(maxHeight: .infinity)
    }

    private func yAxis(_ y: (lo: Double, hi: Double, ticks: [Double])) -> some View {
        VStack(alignment: .trailing, spacing: 0) {
            ForEach(Array(y.ticks.reversed().enumerated()), id: \.offset) { index, tick in
                Text("\(Int(tick))")
                    .font(Obs.mono(9))
                    .foregroundStyle(Obs.muted)
                    .monospacedDigit()
                if index < y.ticks.count - 1 { Spacer(minLength: 0) }
            }
        }
        .frame(width: 28)
        .padding(.bottom, 0)
    }

    private func plot(
        width: CGFloat,
        height: CGFloat,
        slots: [Double],
        bySlot: [Double: Bar],
        y: (lo: Double, hi: Double, ticks: [Double])
    ) -> some View {
        let slotWidth = width / CGFloat(max(slots.count, 1))
        let span = max(y.hi - y.lo, 1e-6)
        return Canvas { ctx, size in
            func py(_ v: Double) -> CGFloat {
                size.height * (1 - CGFloat((v - y.lo) / span))
            }
            for tick in y.ticks {
                var grid = Path()
                let gy = py(tick)
                grid.move(to: CGPoint(x: 0, y: gy))
                grid.addLine(to: CGPoint(x: size.width, y: gy))
                ctx.stroke(grid, with: .color(Obs.trace.opacity(0.55)), lineWidth: 0.6)
            }
            for (i, start) in slots.enumerated() where Int(start.rounded()) % 86_400 == midnightOffset {
                var rule = Path()
                let x = slotWidth * CGFloat(i)
                rule.move(to: CGPoint(x: x, y: 0))
                rule.addLine(to: CGPoint(x: x, y: size.height))
                ctx.stroke(rule, with: .color(Obs.trace), style: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
            }

            let barWidth = min(max(5, slotWidth * 0.58), max(5, slotWidth - 1.5))
            var run: [(CGFloat, CGFloat)] = []
            func flushRun() {
                guard run.count >= 2 else { run.removeAll(); return }
                var fill = Path()
                fill.move(to: CGPoint(x: run[0].0, y: size.height))
                for p in run { fill.addLine(to: CGPoint(x: p.0, y: p.1)) }
                fill.addLine(to: CGPoint(x: run[run.count - 1].0, y: size.height))
                fill.closeSubpath()
                ctx.fill(fill, with: .linearGradient(
                    Gradient(colors: [accent.opacity(0.18), accent.opacity(0.0)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: size.height)
                ))
                var line = Path()
                line.move(to: CGPoint(x: run[0].0, y: run[0].1))
                for p in run.dropFirst() { line.addLine(to: CGPoint(x: p.0, y: p.1)) }
                ctx.stroke(line, with: .color(accent), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
                run.removeAll()
            }

            for (i, start) in slots.enumerated() {
                let cx = slotWidth * (CGFloat(i) + 0.5)
                guard let bar = bySlot[start] else {
                    flushRun()
                    continue
                }
                let isSelected = selected?.unix == start
                let top = py(bar.high)
                let bottom = py(bar.low)
                let rect = CGRect(x: cx - barWidth / 2, y: top,
                                  width: barWidth, height: max(6, bottom - top))
                let capsule = Path(roundedRect: rect, cornerRadius: barWidth / 2)
                ctx.fill(capsule, with: .color(accent.opacity(isSelected ? 0.48 : 0.32)))

                let my = py(bar.median)
                run.append((cx, my))

                let dot = Path(ellipseIn: CGRect(x: cx - 2.1, y: my - 2.1, width: 4.2, height: 4.2))
                ctx.fill(dot, with: .color(isSelected ? Obs.ink : accent))
            }
            flushRun()

            if let first = slots.first, let last = slots.last {
                for pin in pins where pin.unix >= first && pin.unix <= last + slotSeconds {
                    let frac = (pin.unix - first) / max(last + slotSeconds - first, 1)
                    let x = CGFloat(frac) * size.width
                    var mark = Path()
                    mark.move(to: CGPoint(x: x, y: 0))
                    mark.addLine(to: CGPoint(x: x, y: 10))
                    ctx.stroke(mark, with: .color(Obs.ink), lineWidth: 1.2)
                    ctx.fill(Path(ellipseIn: CGRect(x: x - 2.5, y: 0, width: 5, height: 5)),
                             with: .color(Obs.ink))
                }
            }

            if let selected, let i = slots.firstIndex(of: selected.unix) {
                let cx = slotWidth * (CGFloat(i) + 0.5)
                var cursor = Path()
                cursor.move(to: CGPoint(x: cx, y: 0))
                cursor.addLine(to: CGPoint(x: cx, y: size.height))
                ctx.stroke(cursor, with: .color(accent.opacity(0.85)), lineWidth: 1)
            }
        }
        .frame(width: width, height: height)
        .contentShape(Rectangle())
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { g in
                    let i = Int(g.location.x / max(slotWidth, 0.001))
                    guard slots.indices.contains(i) else { return }
                    selected = bySlot[slots[i]]
                }
        )
        .accessibilityLabel("Heart rate band, \(bars.count) slots with data")
    }

    private func axisLabels(_ slots: [Double]) -> some View {
        HStack {
            if let first = slots.first {
                Text(HourlyHeartRateSection.axisStamp(first))
                    .font(Obs.mono(9)).foregroundStyle(Obs.ink2)
            }
            Spacer()
            Text(selected == nil ? "touch a slot" : " ")
                .font(Obs.mono(9)).foregroundStyle(Obs.muted)
            Spacer()
            if let last = slots.last {
                Text(HourlyHeartRateSection.axisStamp(last + slotSeconds))
                    .font(Obs.mono(9)).foregroundStyle(Obs.ink2)
            }
        }
        .padding(.leading, 36)
    }

    /// A local-clock midnight is an exact multiple of a day once the tz offset is
    /// removed; the FFI keys buckets in UTC, so shift before testing.
    private var midnightOffset: Int {
        let tz = Int(BucketedHR.tzOffset) * 3600
        return ((-tz) % 86_400 + 86_400) % 86_400
    }
}
