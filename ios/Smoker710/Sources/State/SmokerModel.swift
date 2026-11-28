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
    private(set) var pidOutput: Double?
    private(set) var rssi: Int?
    /// Latched heater faults reported by the firmware; the heater stays off until power-off.
    private(set) var faults: [String] = []
    private(set) var history: [Sample] = []
    private(set) var probeHistory: [Int: [ProbeSample]] = [:]
    /// Clock of the latest reading (simulated time in demo mode).
    private(set) var now = Date()
    /// Last failed fire-and-forget command, shown briefly in the UI.
    private(set) var commandIssue: String?

    @ObservationIgnored private var service: SmokerService?
    @ObservationIgnored private var issueTask: Task<Void, Never>?
    /// Probe targets last sent, so food edits that don't change them send nothing.
    @ObservationIgnored private var sentProbeTargets: [Int: Double]?

    private static let sampleSpacing: TimeInterval = 10
    private static let maxSamples = 8_640 // 24 h at 10 s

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
        if let targets = sentProbeTargets {
            Task { try? await service?.send(.setProbeTargets(targets)) }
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
        Task { try? await service?.send(.setProbeTargets(targets)) }
    }

    /// Sends a command and waits for the smoker to acknowledge it.
    func send(_ command: SmokerCommand) async throws {
        guard let service else { throw CommandError.notConnected }
        try await service.send(command)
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

    private func show(issue: String) {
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
        doorOpen = false
        probes = [:]
        pidOutput = nil
        rssi = nil
        faults = []
        history = []
        probeHistory = [:]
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
            recordSample(at: time)
        case .target(let f): targetF = f
        case .heating(let on): heating = on
        case .relay(let on): relayOn = on
        case .power(let on): powerOn = on
        case .door(let open): doorOpen = open
        case .probe(let number, let f):
            probes[number] = f
            if let f { recordProbe(number, f, at: time) }
        case .pidOutput(let out): pidOutput = out
        case .rssi(let value): rssi = value
        case .faults(let list): faults = list
        }
    }

    private func recordSample(at time: Date) {
        guard let chamberF else { return }
        if let last = history.last, time.timeIntervalSince(last.time) < Self.sampleSpacing { return }
        history.append(Sample(time: time, temp: chamberF, target: powerOn ? targetF : nil, output: pidOutput))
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
