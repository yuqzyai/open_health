import Foundation
import SwiftUI
import UIKit

/// On-demand live heart rate from the paired ring. Uses the same BLE stack as
/// sync (`BLETransport` + `RingSession`) and never shares the radio with an
/// in-progress drain: `RingSync` refuses to start while this session is active,
/// and this session refuses to start while a sync/pair/reset holds the link.
@MainActor
final class LiveHeartRate: ObservableObject {
    static let shared = LiveHeartRate()

    enum Phase: Equatable {
        case idle, connecting, authenticating, streaming, stopping
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var bpm: Int?
    @Published private(set) var ibiMs: Int?
    @Published private(set) var beats: [Int] = []
    @Published private(set) var status: String = "Wear the ring, then start live heart rate."

    var active: Bool {
        switch phase {
        case .idle, .failed: return false
        default: return true
        }
    }

    private var transport: BLETransport?
    private var session: RingSession?
    private var pump: Task<Void, Never>?
    private var run: Task<Void, Never>?
    private var stopping = false

    func start(ring: RingSync) {
        guard !active else { return }
        guard let key = Keychain.loadKey() else {
            fail("Pair the ring first — live heart rate needs the saved key.")
            return
        }
        guard !ring.busy else {
            fail("Wait for the current ring sync to finish.")
            return
        }
        guard WorkCoordinator.shared.available else {
            fail("Open the app to stream live heart rate.")
            return
        }

        stopping = false
        bpm = nil
        ibiMs = nil
        beats = []
        phase = .connecting
        status = "Looking for your ring… keep it on your finger, close to this iPhone."
        dlog("live-hr", "start")

        run = Task { await self.runSession(keyHex: key, ring: ring) }
    }

    func stop(reason: String = "stop") {
        guard active || session != nil || transport != nil else { return }
        stopping = true
        phase = .stopping
        status = "Stopping live heart rate…"
        dlog("live-hr", "stop \(reason)")
        if let session {
            // Cancel the Rust session first so it can restore AUTOMATIC while the
            // BLE link is still up. Disconnect happens after liveHr returns.
            session.cancel(reason: reason)
        } else {
            transport?.abort()
        }
    }

    private func runSession(keyHex: String, ring: RingSync) async {
        await WorkGate.shared.acquire()
        IdleTimerLock.acquire("live-hr")
        defer {
            IdleTimerLock.release("live-hr")
            Task { await WorkGate.shared.release() }
            WorkCoordinator.shared.endCleanup()
            teardownLink()
            if case .failed = phase {
                // keep the error on screen
            } else if stopping {
                phase = .idle
                status = beats.isEmpty
                    ? "Stopped."
                    : "Stopped. \(summary)"
            }
            stopping = false
            run = nil
        }

        guard !ring.busy else {
            fail("Wait for the current ring sync to finish.")
            return
        }

        let t = BLETransport(
            nameContains: "Oura",
            preferredPeripheralID: ring.preferredPeripheralIDForLink,
            excludedPeripheralIDs: []
        )
        transport = t
        do {
            try await t.connect(timeout: 120)
        } catch {
            if stopping { return }
            dlog("live-hr", "BLE connect FAILED: \(error)")
            if case BLEError.poweredOff = error {
                fail("Bluetooth is unavailable. Check Bluetooth and app permissions in Settings.")
            } else {
                fail("Couldn't connect. Wear the ring and keep it close to this iPhone.")
            }
            return
        }

        let s = RingSession(writer: RingWriter(t))
        session = s
        let frames = t.notifications
        pump = Task {
            for await frame in frames { s.pushFrame(data: frame) }
            s.cancel(reason: "transport closed")
        }

        phase = .authenticating
        status = "Checking pairing key…"
        let listener = LiveHrBridge { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        do {
            try await s.liveHr(keyHex: keyHex, listener: listener)
            if !stopping {
                phase = .idle
                status = beats.isEmpty ? "No beats captured. Make sure the ring is worn." : summary
            }
        } catch {
            if stopping || Self.isCancel(error) {
                return
            }
            dlog("live-hr", "FAILED: \(error)")
            fail(Self.message(for: error))
        }
    }

    private func handle(_ event: LiveHrBridge.Event) {
        switch event {
        case .status(let stage):
            if stage == "auth" {
                phase = .authenticating
                status = "Checking pairing key…"
            } else if stage == "live" {
                phase = .streaming
                status = bpm == nil
                    ? "Waiting for first beat…"
                    : "Live. Beats appear as the ring detects them."
            }
        case .beat(let bpm, let ibi):
            phase = .streaming
            self.bpm = Int(bpm)
            self.ibiMs = Int(ibi)
            beats.append(Int(bpm))
            if beats.count > 120 { beats.removeFirst(beats.count - 120) }
            status = summary
        }
    }

    private var summary: String {
        guard !beats.isEmpty else { return "No beats captured. Make sure the ring is worn." }
        let avg = beats.reduce(0, +) / beats.count
        return "\(beats.count) beats · avg \(avg) · min \(beats.min() ?? avg) · max \(beats.max() ?? avg) bpm"
    }

    private func fail(_ message: String) {
        phase = .failed(message)
        status = message
    }

    private func teardownLink() {
        pump?.cancel()
        pump = nil
        transport?.disconnect()
        transport = nil
        session = nil
    }

    private static func isCancel(_ error: Error) -> Bool {
        let s = String(describing: error).lowercased()
        return s.contains("interrupted") || s.contains("cancelled") || s.contains("stop")
            || s.contains("transport closed") || s.contains("background")
    }

    private static func message(for error: Error) -> String {
        let s = String(describing: error)
        let lower = s.lowercased()
        if lower.contains("authentication failed") || lower.contains("ring rejected auth") {
            return "Your ring rejected this pairing key."
        }
        return "Live heart rate failed: \(s)"
    }
}

/// Bridges Rust live-HR callbacks (tokio thread) onto the main actor.
final class LiveHrBridge: LiveHrListener, @unchecked Sendable {
    enum Event: Sendable {
        case status(String)
        case beat(UInt16, UInt16)
    }

    private let update: @Sendable (Event) -> Void
    init(_ update: @escaping @Sendable (Event) -> Void) {
        self.update = update
    }
    func onStatus(status: String) { update(.status(status)) }
    func onBeat(bpm: UInt16, ibiMs: UInt16) { update(.beat(bpm, ibiMs)) }
}

/// Live heart-rate card on the Heart Rate screen: start/stop, current BPM, status.
struct LiveHeartRateSection: View {
    @ObservedObject var ring: RingSync
    @ObservedObject private var live = LiveHeartRate.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                ObsTag("live", icon: "heart.fill")
                Spacer()
                Button(live.active ? "Stop" : "Start") {
                    if live.active { live.stop() } else { live.start(ring: ring) }
                }
                .font(Obs.mono(13, .medium))
                .foregroundStyle(Obs.ink)
                .disabled((ring.busy && !live.active) || WorkoutSessionController.shared.active)
            }

            if live.active || live.bpm != nil {
                HStack(alignment: .center, spacing: 12) {
                    LiveHeartPulse(beating: live.bpm != nil)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(live.bpm.map(String.init) ?? "—")
                                .font(Obs.mono(40, .medium))
                                .foregroundStyle(live.bpm == nil ? Obs.muted : Obs.heart)
                                .monospacedDigit()
                            Text("bpm").font(Obs.mono(13)).foregroundStyle(Obs.ink2)
                        }
                        if let ibi = live.ibiMs {
                            Text("IBI \(ibi) ms").font(Obs.mono(10)).foregroundStyle(Obs.muted)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }

            Text(liveDisplayStatus)
                .font(Obs.mono(12))
                .foregroundStyle(liveFailed ? Obs.bad : Obs.ink2)
                .fixedSize(horizontal: false, vertical: true)

            if ring.busy && !live.active {
                Text("Sync is using the ring. Live heart rate can start when it finishes.")
                    .font(Obs.mono(11)).foregroundStyle(Obs.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .obsCard()
        .onDisappear {
            if live.active && !WorkoutSessionController.shared.active {
                live.stop(reason: "left view")
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, live.active, !WorkoutSessionController.shared.active {
                WorkCoordinator.shared.beginCleanup()
                live.stop(reason: "background")
            }
        }
    }

    private var liveFailed: Bool {
        if case .failed = live.phase { return true }
        return false
    }

    private var liveDisplayStatus: String {
        if live.phase == .streaming, live.bpm == nil {
            return "Waiting for first beat…"
        }
        return live.status
    }
}

/// Soft pulse on the live heart while beats are arriving.
private struct LiveHeartPulse: View {
    let beating: Bool
    @State private var pulse = false

    var body: some View {
        Image(systemName: "heart.fill")
            .font(.system(size: 28, weight: .semibold))
            .foregroundStyle(beating ? Obs.heart : Obs.muted)
            .scaleEffect(beating && pulse ? 1.14 : 1.0)
            .opacity(beating && pulse ? 1 : 0.82)
            .animation(beating ? .easeInOut(duration: 0.55).repeatForever(autoreverses: true) : .default,
                       value: pulse)
            .onAppear { pulse = beating }
            .onChange(of: beating) { _, on in pulse = on }
            .accessibilityHidden(true)
    }
}
