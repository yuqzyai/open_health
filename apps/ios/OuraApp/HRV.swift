import Foundation
import SwiftUI

/// Bucketed HRV bars for the HRV detail screen. Overnight values are the ring's
/// own 5-minute RMSSD; daytime values are RMSSD computed from still, quality-gated
/// beat intervals. Aggregation stays in Rust (`oura-summary::hrv_bins`).
enum BucketedHRV {
    struct Bar: Identifiable, VitalRangeBar {
        let unix: Double
        let ymd: String
        let hour: Int
        let minute: Int
        let low: Double
        let high: Double
        let median: Double
        let min: Double
        let max: Double
        let count: Int
        let daytimeCount: Int
        let overnightCount: Int
        var id: Double { unix }
    }

    struct Reading {
        let rmssd: Double
        let unix: Double
    }

    struct Result {
        var bars: [Bar] = []
        var latest: Reading?
        var error: String?
    }

    static func load(days: UInt32, minutes: UInt32) -> Result {
        let json = hrvBinsJson(dbPath: DB.readPath(), tzOffset: BucketedHR.tzOffset,
                               days: days, minutes: minutes)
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
                       count: (row["count"] as? NSNumber)?.intValue ?? 0,
                       daytimeCount: (row["daytime_count"] as? NSNumber)?.intValue ?? 0,
                       overnightCount: (row["overnight_count"] as? NSNumber)?.intValue ?? 0)
        }
        let latest = (root["latest"] as? [String: Any]).flatMap { l -> Reading? in
            guard let rmssd = (l["rmssd_ms"] as? NSNumber)?.doubleValue,
                  let unix = (l["unix"] as? NSNumber)?.doubleValue else { return nil }
            return Reading(rmssd: rmssd, unix: unix)
        }
        return Result(bars: bars, latest: latest)
    }
}

/// Full-day HRV panel: 5-minute or hourly range capsules above the nightly trend.
struct HourlyHRVSection: View {
    @State private var resolution: HRResolution = .m5
    @State private var window: HRWindow = .h24
    @State private var result = BucketedHRV.Result()
    @State private var loading = true
    @State private var selected: BucketedHRV.Bar?
    @State private var composing = false
    @ObservedObject private var tags = TagStore.shared

    private var slotCount: Int {
        max(1, window.hours * 60 / Int(resolution.minutes))
    }

    private var visible: [BucketedHRV.Bar] {
        guard let newest = result.bars.last?.unix else { return [] }
        let cut = newest - Double(slotCount - 1) * resolution.slotSeconds
        return result.bars.filter { $0.unix >= cut }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                ObsTag(resolution == .h1 ? "hourly hrv" : "hrv", icon: "waveform.path.ecg")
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

            Text("Overnight values come from the ring's 5-minute HRV. Daytime values are computed from still daytime beat intervals.")
                .font(Obs.mono(11)).foregroundStyle(Obs.muted)
                .fixedSize(horizontal: false, vertical: true)

            if let error = result.error {
                Text(error).font(Obs.mono(12)).foregroundStyle(Obs.bad)
                    .fixedSize(horizontal: false, vertical: true)
            } else if visible.isEmpty {
                Text(loading ? "Reading the ring database…"
                             : "No HRV stored for this window yet. Sync the ring.")
                    .font(Obs.mono(12)).foregroundStyle(Obs.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                readout
                VitalRangeChart(bars: visible, windowHours: window.hours,
                                slotSeconds: resolution.slotSeconds, accent: Obs.hrv,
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

    @ViewBuilder private var readout: some View {
        if let bar = selected {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(Int(bar.low.rounded()))–\(Int(bar.high.rounded()))")
                        .font(Obs.mono(30, .medium)).foregroundStyle(Obs.ink).monospacedDigit()
                    Text("ms").font(Obs.mono(13)).foregroundStyle(Obs.ink2)
                }
                Text("\(HourlyHeartRateSection.dayLabelHRV(bar)) · \(String(format: "%02d:%02d", bar.hour, bar.minute)) · median \(Int(bar.median.rounded())) · range \(Int(bar.min.rounded()))–\(Int(bar.max.rounded())) · \(bar.count) samples")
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
                    Text("\(Int(latest.rmssd.rounded()))")
                        .font(Obs.mono(30, .medium)).foregroundStyle(Obs.ink).monospacedDigit()
                    Text("ms").font(Obs.mono(13)).foregroundStyle(Obs.ink2)
                    Text("latest").font(Obs.mono(10)).foregroundStyle(Obs.muted)
                }
                Text(HourlyHeartRateSection.stamp(latest.unix)).font(Obs.mono(10)).foregroundStyle(Obs.muted)
            }
        }
    }

    private var stats: some View {
        let lows = visible.map(\.low), highs = visible.map(\.high)
        let samples = visible.reduce(0) { $0 + $1.count }
        let weighted = visible.reduce(0.0) { $0 + $1.median * Double($1.count) }
        let slotWord = resolution == .h1 ? "hour" : "slot"
        return VStack(spacing: 10) {
            if let lo = lows.min() { ObsStat(label: "lowest \(slotWord)", value: "\(Int(lo.rounded())) ms") }
            if let hi = highs.max() { ObsStat(label: "highest \(slotWord)", value: "\(Int(hi.rounded())) ms") }
            if samples > 0 { ObsStat(label: "typical", value: "\(Int((weighted / Double(samples)).rounded())) ms") }
            ObsStat(label: "\(slotWord)s with data", value: "\(visible.count)/\(slotCount)")
        }
        .padding(.top, 2)
    }

    private func reload() {
        loading = true
        let days = window.days
        let minutes = resolution.minutes
        Task.detached(priority: .userInitiated) {
            let out = BucketedHRV.load(days: days, minutes: minutes)
            await MainActor.run { result = out; loading = false }
        }
    }
}

extension HourlyHeartRateSection {
    static func dayLabelHRV(_ bar: BucketedHRV.Bar) -> String { String(bar.ymd.suffix(5)) }
}
