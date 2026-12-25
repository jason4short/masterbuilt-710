import Foundation
import Observation

/// Live smoker state, fed by whichever service is active.
@Observable
final class SmokerModel {
    private(set) var status = LinkStatus.disconnected
    private(set) var chamberF: Double?
    private(set) var targetF: Double?
    private(set) var heating = false
    private(set) var relayOn: Bool?
    private(set) var powerOn = false
    private(set) var doorOpen = false
    private(set) var probes: [Int: Double] = [:]
    /// Probe targets (°F) the smoker reports holding; nil if this connection doesn't
    /// report them (MQTT, demo) or hasn't yet.
    private(set) var smokerProbeTargets: [Int: Double]?
    private(set) var pidOutput: Double?
    /// Active PID time-proportioning window in seconds reported by the smoker.
    private(set) var pidWindowS: Int?
    /// Probe calibration by jack; nil until the smoker reports it (older firmware never does).
    private(set) var probeCal: [Int: ProbeCalibration]?
    private(set) var rssi: Int?
    /// Latched heater faults reported by the firmware; the heater stays off until power-off.
    private(set) var faults: [String] = []
    private(set) var history: [Sample] = []
    private(set) var probeHistory: [Int: [ProbeSample]] = [:]
    /// Clock of the latest reading (simulated time in demo mode).
    private(set) var now = Date()
    /// Last failed fire-and-forget command, shown briefly in the UI.
    private(set) var commandIssue: String?
    /// Outcome of the last Home Assistant history load, for Settings.
    private(set) var historyStatus: String?
    private static let homeAssistantLocal = "homeassistant.local"
    /// When the smoker last went from off to on while connected (not on first report after connecting).
    private(set) var poweredOnAt: Date?

    @ObservationIgnored private var service: SmokerService?
    @ObservationIgnored private var issueTask: Task<Void, Never>?
    @ObservationIgnored private var backfillTask: Task<Void, Never>?
    /// Probe targets last sent, so food edits that don't change them send nothing.
    @ObservationIgnored private var sentProbeTargets: [Int: Double]?
    @ObservationIgnored private var probeMissingSince: [Int: Date] = [:]
    /// False until the first power report after connecting, so a reconnect isn't read as a power-on.
    @ObservationIgnored private var powerKnown = false

    private static let sampleSpacing: TimeInterval = 10
    private static let maxSamples = 8_640 // 24 h at 10 s
    private static let probeHistoryResetAfter: TimeInterval = 30

    var isHeating: Bool { relayOn ?? heating }

    func connect(config: CookConfig) {
        service?.stop()
        reset()
        let sink: TelemetrySink = { [weak self] telemetry, time in self?.apply(telemetry, at: time) }
        switch config.connectionMode {
        case .demo:
            service = DemoSmoker(config: config, sink: sink)
        case .mqtt:
            service = MQTTSmokerService(broker: config.broker, password: config.brokerPassword, sink: sink)
        case .direct:
            service = DirectSmokerService(host: config.directHost, sink: sink)
        }
        service?.start()
        backfillTask?.cancel()
        if config.connectionMode == .demo {
            historyStatus = nil
        } else if let source = config.homeAssistantHistory {
            historyStatus = "Loading…"
            backfillTask = Task { await backfill(from: source, config: config) }
        } else {
            historyStatus = "Not set up: add a Home Assistant token."
        }
        if let targets = sentProbeTargets {
            Task { try? await service?.send(.setProbeTargets(targets)) }
        }
    }

    /// Puts the current cook's earlier readings from Home Assistant in front of the
    /// live ones, so the chart covers the whole run.
    /// If the saved address stops answering (the network was renumbered), tries
    /// `homeassistant.local` and saves it when that works.
    private func backfill(from source: HomeAssistantHistory, config: CookConfig) async {
        do {
            let past: HomeAssistantHistory.Result
            do {
                past = try await source.loadCurrentCook(spacing: Self.sampleSpacing)
            } catch where !Task.isCancelled && source.baseURL.host() != Self.homeAssistantLocal {
                var parts = URLComponents(url: source.baseURL, resolvingAgainstBaseURL: false)
                parts?.host = Self.homeAssistantLocal
                guard let url = parts?.url else { throw error }
                historyStatus = "Trying \(Self.homeAssistantLocal)…"
                let fallback = HomeAssistantHistory(baseURL: url, token: source.token)
                guard let found = try? await fallback.loadCurrentCook(spacing: Self.sampleSpacing) else { throw error }
                past = found
                config.homeAssistantURL = url.absoluteString
            }
            guard !Task.isCancelled else { return }
            if let first = past.samples.first {
                historyStatus = "Loaded \(past.samples.count) readings from "
                    + first.time.formatted(date: .omitted, time: .shortened)
            } else {
                historyStatus = "Nothing to load: the smoker isn't on."
            }
            if let on = past.poweredOnAt, on > (poweredOnAt ?? .distantPast) { poweredOnAt = on }
            let liveStart = history.first?.time ?? .distantFuture
            history = Array((past.samples.filter { $0.time < liveStart } + history).suffix(Self.maxSamples))
            for (n, samples) in past.probes {
                let live = probeHistory[n] ?? []
                let start = live.first?.time ?? .distantFuture
                probeHistory[n] = Array((samples.filter { $0.time < start } + live).suffix(Self.maxSamples))
            }
        } catch {
            guard !Task.isCancelled else { return }
            historyStatus = "Failed: \(error.localizedDescription)"
            show(issue: "History: \(error.localizedDescription)")
        }
    }

    /// Sends each assigned probe's done temperature (first food wins if two share a jack).
    func syncProbeTargets(_ foods: [FoodItem]) {
        var targets: [Int: Double] = [:]
        for food in foods {
            for probe in food.probes where targets[probe.number] == nil {
                targets[probe.number] = probe.targetF
            }
        }
        guard targets != sentProbeTargets else { return }
        sentProbeTargets = targets
        // Already what the smoker holds (e.g. just adopted from its panel): nothing to send.
        if let held = smokerProbeTargets, Self.sameTargets(targets, held) { return }
        Task { try? await service?.send(.setProbeTargets(targets)) }
    }

    /// Triggers an immediate poll or MQTT link check (called when returning to foreground).
    func refresh() {
        service?.refresh()
    }

    /// Sends a command and waits for the smoker to acknowledge it.
    func send(_ command: SmokerCommand) async throws {
        guard let service else { throw CommandError.notConnected }
        try await service.send(command)
    }

    /// Turns the smoker on or off and returns once its own telemetry agrees, resending if a
    /// command is lost. Returns false if it still hasn't changed after about 30 s.
    func setPowerConfirmed(_ on: Bool) async -> Bool {
        for attempt in 0..<4 {
            if attempt > 0 || powerOn != on {
                do {
                    try await send(.setPower(on))
                } catch {
                    show(issue: error.localizedDescription)
                }
            }
            // Poll for the smoker's state rather than trusting the ack.
            for tick in 0..<16 {
                if powerOn == on { return true }
                if tick % 4 == 0 { refresh() }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        return powerOn == on
    }

    /// Sets the target temperature, powering the smoker on first if it is off.
    func setTargetPoweringOn(_ targetF: Double) async throws {
        let didPowerOn = !powerOn
        if didPowerOn {
            try await send(.setPower(true))
        }
        do {
            try await send(.setTarget(targetF))
        } catch CommandError.rejected(let reason)
            where didPowerOn
                && reason.localizedCaseInsensitiveContains("power")
                && reason.localizedCaseInsensitiveContains("off") {
            // MQTT acks power-on once queued, before device_state_task applies it;
            // wait briefly for power telemetry to read true, then retry once.
            for _ in 0..<40 where !powerOn {
                try await Task.sleep(for: .milliseconds(50))
            }
            try await send(.setTarget(targetF))
        }
    }

    /// Fire-and-forget version of `setTargetPoweringOn`; failures surface in `commandIssue`.
    func performSetTargetPoweringOn(_ targetF: Double) {
        Task {
            do {
                try await setTargetPoweringOn(targetF)
            } catch {
                show(issue: error.localizedDescription)
            }
        }
    }

    /// Sends without waiting; a failure shows up in `commandIssue`.
    func perform(_ command: SmokerCommand) {
        Task {
            do {
                try await send(command)
            } catch {
                show(issue: error.localizedDescription)
            }
        }
    }

    func show(issue: String) {
        commandIssue = issue
        issueTask?.cancel()
        issueTask = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            commandIssue = nil
        }
    }

    private func reset() {
        status = .disconnected
        chamberF = nil
        targetF = nil
        heating = false
        relayOn = nil
        powerOn = false
        powerKnown = false
        doorOpen = false
        probes = [:]
        smokerProbeTargets = nil
        pidOutput = nil
        pidWindowS = nil
        probeCal = nil
        rssi = nil
        faults = []
        history = []
        probeHistory = [:]
        probeMissingSince = [:]
        now = Date()
        commandIssue = nil
    }

    private func apply(_ telemetry: Telemetry, at time: Date) {
        if case .status(let s) = telemetry {
            status = s
            return
        }
        now = time
        switch telemetry {
        case .status: break
        case .chamber(let f):
            chamberF = f
            if f != nil { recordSample(at: time) }
        case .target(let f): targetF = f
        case .heating(let on): heating = on
        case .relay(let on): relayOn = on
        case .power(let on):
            if powerKnown && !powerOn && on { poweredOnAt = Date() }
            powerKnown = true
            powerOn = on
        case .door(let open): doorOpen = open
        case .probe(let number, let f):
            probes[number] = f
            if let f {
                probeMissingSince[number] = nil
                recordProbe(number, f, at: time)
            } else {
                let since = probeMissingSince[number] ?? time
                probeMissingSince[number] = since
                if time.timeIntervalSince(since) >= Self.probeHistoryResetAfter {
                    probeHistory.removeValue(forKey: number)
                }
            }
        case .probeTargets(let targets):
            if smokerProbeTargets.map({ Self.sameTargets(targets, $0) }) != true { smokerProbeTargets = targets }
        case .pidOutput(let out): pidOutput = out
        case .pidWindow(let w): pidWindowS = w
        case .rssi(let value): rssi = value
        case .faults(let list): faults = list
        case .probeCal(let cal): if cal != probeCal { probeCal = cal }
        }
    }

    /// Equal to the whole degree: the smoker stores °C, so °F round-trips aren't exact.
    static func sameTargets(_ a: [Int: Double], _ b: [Int: Double]) -> Bool {
        a.mapValues { $0.rounded() } == b.mapValues { $0.rounded() }
    }

    private func recordSample(at time: Date) {
        guard let chamberF else { return }
        if let last = history.last, time.timeIntervalSince(last.time) < Self.sampleSpacing { return }
        history.append(Sample(time: time, temp: chamberF, target: powerOn ? targetF : nil, output: pidOutput, relayOn: relayOn))
        if history.count > Self.maxSamples { history.removeFirst(history.count - Self.maxSamples) }
    }

    private func recordProbe(_ number: Int, _ temp: Double, at time: Date) {
        var samples = probeHistory[number, default: []]
        if let last = samples.last, time.timeIntervalSince(last.time) < Self.sampleSpacing { return }
        samples.append(ProbeSample(time: time, temp: temp))
        if samples.count > Self.maxSamples { samples.removeFirst(samples.count - Self.maxSamples) }
        probeHistory[number] = samples
    }
}
