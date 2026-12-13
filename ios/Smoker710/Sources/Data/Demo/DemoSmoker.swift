import Foundation

/// A simulated 710 for trying the app (and controller settings) without the smoker.
///
/// Cabinet: C·dT/dt = P·relay − (T − T_amb)/R − Σ heat into food.
/// Food: lumped mass heated through a thermal resistance, with an evaporative "stall"
/// around 160°F for big cuts. The controller mirrors the planned firmware: time-proportioning
/// PID with feed-forward, or the stock-style on/off for comparison.
final class DemoSmoker: SmokerService {
    private struct SimFood {
        let id: UUID
        var tempF: Double
        let weightLb: Double
        let stall: Double
        let speed: Double
    }

    private let config: CookConfig
    private let sink: TelemetrySink
    private var task: Task<Void, Never>?

    // Plant (SI, temperature differences in kelvin)
    private let elementW = 800.0
    private let cabinetJPerK = 15_000.0
    private let lossKPerW = 0.21
    private let doorLossKPerW = 0.04
    /// The controller's guess at the loss, deliberately a bit off so the integral has work to do.
    private let estimatedLossKPerW = 0.24

    private var clock = Date()
    private var chamberF: Double
    private var powerOn = true
    private var targetF: Double = 225
    private var doorOpenUntil: Date?
    private var foods: [Int: SimFood] = [:]

    // Controller state
    private var relay = false
    private var lastSwitch = Date.distantPast
    private var windowStart = Date.distantPast
    private var windowOnS = 0.0
    private var integral = 0.0 // °F·min
    private var lastMeasuredF: Double?
    private var outputPct = 0.0

    init(config: CookConfig, sink: @escaping TelemetrySink) {
        self.config = config
        self.sink = sink
        chamberF = config.demo.ambientF
    }

    func start() {
        sink(.status(.demo), clock)
        emit()
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                self.tick()
            }
        }
    }

    func stop() {
        task?.cancel()
    }

    func send(_ command: SmokerCommand) async throws {
        try await Task.sleep(for: .milliseconds(150)) // a little radio latency
        switch command {
        case .setTarget(let f):
            guard powerOn else { throw CommandError.rejected("power off") }
            targetF = min(max(f, 100), 275)
        case .setPower(let on):
            powerOn = on
            if !on {
                setRelay(false, force: true)
                integral = 0
            }
        case .setPID:
            break // read live from config every step
        case .openDoor(let seconds):
            doorOpenUntil = clock.addingTimeInterval(seconds)
        case .setProbeTargets:
            break // the demo smoker raises its own probe alarms in the app
        case .setProbeCal:
            break // demo probes read true
        }
        emit()
    }

    private var doorOpen: Bool { doorOpenUntil.map { clock < $0 } ?? false }

    private func tick() {
        syncFoods()
        for _ in 0..<max(1, Int(config.demo.speed.rounded())) {
            step(dt: 1)
        }
        emit()
    }

    /// Each probe becomes a simulated spot that starts out of the fridge. A food's second and
    /// later probes sit in thinner parts (thigh, point) that heat a bit faster.
    private func syncFoods() {
        var next: [Int: SimFood] = [:]
        for food in config.foods {
            for (index, probe) in food.probes.enumerated() {
                if let existing = foods[probe.number], existing.id == probe.id {
                    next[probe.number] = existing
                } else {
                    next[probe.number] = SimFood(id: probe.id, tempF: 40, weightLb: food.weightLb,
                                                 stall: food.type.stallStrength, speed: index == 0 ? 1 : 1.25)
                }
            }
        }
        foods = next
    }

    private func step(dt: Double) {
        clock += dt
        let ambientF = config.demo.ambientF
        control(ambientF: ambientF)

        var heatW = relay ? elementW : 0
        heatW -= (chamberF - ambientF) * 5 / 9 / (doorOpen ? doorLossKPerW : lossKPerW)

        for (probe, var food) in foods {
            let heatCapacity = food.weightLb * 0.4536 * 3_500 // J/K
            let timeConstant = 12_000 * pow(food.weightLb / 4, 0.6) / food.speed // s
            let flowW = (chamberF - food.tempF) * 5 / 9 / (timeConstant / heatCapacity)
            let stallBell = exp(-pow((food.tempF - 162) / 9, 2))
            let netW = flowW * (1 - 0.85 * food.stall * stallBell)
            food.tempF += netW / heatCapacity * dt * 9 / 5
            foods[probe] = food
            heatW -= flowW
        }
        chamberF += heatW / cabinetJPerK * dt * 9 / 5
    }

    private func control(ambientF: Double) {
        let pid = config.pid
        // Same order as the firmware's HeaterLogic: safety first, then regulation.
        guard powerOn, !doorOpen, chamberF < 300 else {
            setRelay(false, force: true)
            outputPct = 0
            lastMeasuredF = chamberF
            return
        }
        let errorF = targetF - chamberF
        let rate = lastMeasuredF.map { (chamberF - $0) * 60 } ?? 0 // °F/min
        lastMeasuredF = chamberF

        switch pid.mode {
        case .onOff:
            // Stock-style: on below target − 5°F, off at target.
            if chamberF < targetF - 5 { outputPct = 100 } else if chamberF >= targetF { outputPct = 0 }
            setRelay(outputPct > 0, force: false)

        case .pid:
            let feedForward = (targetF - ambientF) * 5 / 9 / estimatedLossKPerW / elementW * 100
            let candidate = integral + errorF / 60
            let raw = pid.kp * errorF + pid.ki * candidate - pid.kd * rate + feedForward
            // Anti-windup: don't integrate further into saturation.
            if !(raw >= 100 && errorF > 0) && !(raw <= 0 && errorF < 0) { integral = candidate }
            outputPct = min(max(pid.kp * errorF + pid.ki * integral - pid.kd * rate + feedForward, 0), 100)

            if clock.timeIntervalSince(windowStart) >= pid.windowS {
                windowStart = clock
                var onS = outputPct / 100 * pid.windowS
                if onS < pid.minSwitchS { onS = 0 } else if pid.windowS - onS < pid.minSwitchS { onS = pid.windowS }
                windowOnS = onS
            }
            setRelay(clock.timeIntervalSince(windowStart) < windowOnS, force: false)
        }
    }

    private func setRelay(_ on: Bool, force: Bool) {
        guard on != relay else { return }
        if !force, clock.timeIntervalSince(lastSwitch) < config.pid.minSwitchS { return }
        relay = on
        lastSwitch = clock
    }

    private func emit() {
        let at = clock
        sink(.power(powerOn), at)
        sink(.target(powerOn ? targetF : nil), at)
        sink(.door(open: doorOpen), at)
        sink(.relay(relay), at)
        sink(.heating(powerOn && chamberF < targetF), at)
        sink(.pidOutput(outputPct / 100), at)
        for probe in 1...4 {
            sink(.probe(probe, foods[probe].map { $0.tempF + Double.random(in: -0.2...0.2) }), at)
        }
        sink(.chamber(chamberF + Double.random(in: -0.4...0.4)), at)
    }
}
