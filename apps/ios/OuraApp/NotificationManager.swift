import Foundation
import UserNotifications

/// Local notifications for the morning summary, illness / strain, and low ring
/// battery. Permission is requested only when the wearer turns a toggle on.
@MainActor
final class NotificationManager: ObservableObject {
    static let shared = NotificationManager()

    @Published var morningEnabled: Bool {
        didSet { UserDefaults.standard.set(morningEnabled, forKey: Keys.morning) }
    }
    @Published var illnessEnabled: Bool {
        didSet { UserDefaults.standard.set(illnessEnabled, forKey: Keys.illness) }
    }
    @Published var batteryEnabled: Bool {
        didSet { UserDefaults.standard.set(batteryEnabled, forKey: Keys.battery) }
    }
    @Published var batteryThreshold: Int {
        didSet { UserDefaults.standard.set(batteryThreshold, forKey: Keys.threshold) }
    }
    @Published private(set) var authorization: UNAuthorizationStatus = .notDetermined

    private enum Keys {
        static let morning = "notify.morning"
        static let illness = "notify.illness"
        static let battery = "notify.battery"
        static let threshold = "notify.batteryThreshold"
        static let morningYmd = "notify.morningYmd"
        static let illnessYmd = "notify.illnessYmd"
        static let batteryArmed = "notify.batteryArmed"
    }

    private init() {
        let d = UserDefaults.standard
        morningEnabled = d.bool(forKey: Keys.morning)
        illnessEnabled = d.bool(forKey: Keys.illness)
        batteryEnabled = d.bool(forKey: Keys.battery)
        let stored = d.integer(forKey: Keys.threshold)
        batteryThreshold = [20, 25, 30].contains(stored) ? stored : 25
        refreshAuthorization()
    }

    func refreshAuthorization() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            Task { @MainActor in self.authorization = settings.authorizationStatus }
        }
    }

    /// Ask once, and only because the wearer just enabled a notification.
    func requestPermissionIfNeeded() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        authorization = settings.authorizationStatus
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .denied:
            return false
        default:
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
                refreshAuthorization()
                return granted
            } catch {
                return false
            }
        }
    }

    func sendTest() async {
        guard await requestPermissionIfNeeded() else { return }
        post(id: "test-\(UUID().uuidString)",
             title: "Open Oura",
             body: "Notifications are working. Morning summary, strain alerts, and the low-battery reminder will land here.")
    }

    /// Called after a summary refresh so a newly completed night, a strain
    /// pattern, or a low battery can notify without waiting for another screen.
    func evaluate(summary: Summary) {
        if morningEnabled { maybeMorning(summary) }
        if illnessEnabled { maybeIllness(summary) }
        if batteryEnabled, let pct = summary.device?.battery_pct {
            considerBattery(percent: pct)
        }
    }

    func considerBattery(percent: Int) {
        guard batteryEnabled else { return }
        let threshold = batteryThreshold
        let armed = UserDefaults.standard.object(forKey: Keys.batteryArmed) as? Bool ?? true
        if percent >= threshold + 10 {
            UserDefaults.standard.set(true, forKey: Keys.batteryArmed)
            return
        }
        guard percent < threshold, armed else { return }
        UserDefaults.standard.set(false, forKey: Keys.batteryArmed)
        post(id: "battery-\(threshold)",
             title: "Charge your ring",
             body: "Ring battery is \(percent)%. Charge it before bed so tonight's sleep is recorded.")
    }

    private func maybeMorning(_ s: Summary) {
        guard let night = s.nights.first(where: { ($0.in_bed_h ?? 0) >= 3 }) ?? s.nights.first,
              let ymd = s.wakeYmd(night) ?? night.ymd else { return }
        let last = UserDefaults.standard.string(forKey: Keys.morningYmd)
        guard last != ymd else { return }
        UserDefaults.standard.set(ymd, forKey: Keys.morningYmd)

        let sleep = night.sleep_score.map { "Sleep \(Int($0.score.rounded()))" }
            ?? night.efficiency.map { "Sleep efficiency \(Int($0))%" }
            ?? "Sleep recorded"
        let hrv = night.hrv_ms ?? s.vitals.hrv.latest
        let rhr = night.rhr ?? s.vitals.rhr.latest
        var parts = [sleep]
        if let hrv {
            parts.append(compare("HRV", value: hrv, unit: "ms", baseline: s.vitals.hrv.baseline, higherIsBetter: true))
        }
        if let rhr {
            parts.append(compare("Resting HR", value: rhr, unit: "bpm", baseline: s.vitals.rhr.baseline, higherIsBetter: false))
        }
        if let radar = s.symptomRadar, radar.available {
            parts.append("Readiness: \(radar.trafficLight == "NO_SIGNS" ? "no strain signs" : radar.status.replacingOccurrences(of: "_", with: " ").lowercased())")
        }
        post(id: "morning-\(ymd)", title: "Morning summary", body: parts.joined(separator: " · "))
    }

    private func maybeIllness(_ s: Summary) {
        let today = Self.localDay()
        guard UserDefaults.standard.string(forKey: Keys.illnessYmd) != today else { return }

        var reasons: [String] = []
        if let night = s.nights.first, let temp = night.skin_temp {
            let history = s.nights.dropFirst().compactMap(\.skin_temp).prefix(14)
            if history.count >= 3 {
                let baseline = median(Array(history))
                if temp - baseline >= 0.5 {
                    reasons.append(String(format: "skin temperature is %+.1f°C vs your recent nights", temp - baseline))
                }
            }
        }
        if let latest = s.vitals.hrv.latest, let baseline = s.vitals.hrv.baseline, baseline > 0 {
            let drop = (baseline - latest) / baseline
            if drop >= 0.15 {
                reasons.append("HRV is \(Int((drop * 100).rounded()))% below your 14-day baseline")
            }
        }
        if let radar = s.symptomRadar, radar.available,
           radar.trafficLight == "MINOR_SIGNS" || radar.trafficLight == "MAJOR_SIGNS" {
            reasons.append("symptom radar shows \(radar.trafficLight == "MAJOR_SIGNS" ? "major" : "minor") signs")
        }

        let tempShift = reasons.contains { $0.contains("temperature") }
        let hrvShift = reasons.contains { $0.contains("HRV") }
        let radarHit = reasons.contains { $0.contains("symptom radar") }
        guard (tempShift && hrvShift) || radarHit else { return }

        UserDefaults.standard.set(today, forKey: Keys.illnessYmd)
        post(id: "illness-\(today)",
             title: "Possible strain",
             body: reasons.joined(separator: ". ") + ".")
    }

    private func compare(_ name: String, value: Double, unit: String, baseline: Double?, higherIsBetter: Bool) -> String {
        guard let baseline, baseline > 0 else {
            return "\(name) \(Int(value.rounded())) \(unit)"
        }
        let pct = (value - baseline) / baseline * 100
        let sign = pct >= 0 ? "+" : ""
        return "\(name) \(Int(value.rounded())) \(unit) (\(sign)\(Int(pct.rounded()))% vs 14-day)"
    }

    private func post(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 { return (sorted[mid - 1] + sorted[mid]) / 2 }
        return sorted[mid]
    }

    private static func localDay(_ date: Date = Date()) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}
