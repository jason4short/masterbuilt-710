import Foundation

/// The boundary between the app and a smoker. Implemented by the MQTT service (real smoker)
/// and the demo simulator. Telemetry flows out through the sink; commands go in through
/// `send`, which returns once the smoker acknowledges.
protocol SmokerService: AnyObject {
    func start()
    func stop()
    func send(_ command: SmokerCommand) async throws
    /// Trigger an immediate status poll / reconnect check (e.g. when returning to foreground).
    func refresh()
}

extension SmokerService {
    func refresh() {}
}

typealias TelemetrySink = (Telemetry, Date) -> Void

enum LinkStatus: Equatable {
    case disconnected, connecting, online, stale, offline, demo

    var label: String {
        switch self {
        case .disconnected: "Disconnected"
        case .connecting: "Connecting"
        case .online: "Online"
        case .stale: "Stale"
        case .offline: "Smoker offline"
        case .demo: "Demo"
        }
    }
}

/// One update from the smoker. Services emit these; `SmokerModel` folds them into state.
enum Telemetry {
    case status(LinkStatus)
    case chamber(Double?)
    case target(Double?)
    case heating(Bool)
    case relay(Bool)
    case power(Bool)
    case door(open: Bool)
    case probe(Int, Double?)
    /// Done temperatures (°F) the smoker holds, by jack 1...4. The smoker is the
    /// source of truth: a target set on its panel shows up here.
    case probeTargets([Int: Double])
    case pidOutput(Double)
    /// Active PID time-proportioning window in seconds (e.g. 120 tight, 300 smoke mode).
    case pidWindow(Int)
    case rssi(Int)
    /// Latched heater faults (FreeFall `errors` topic). Empty when healthy.
    case faults([String])
    /// Each jack's thermistor calibration (1...4), as the smoker holds it.
    case probeCal([Int: ProbeCalibration])
}

enum SmokerCommand {
    case setTarget(Double)
    case setPower(Bool)
    case setPID(PIDSettings)
    case openDoor(seconds: Double) // demo only
    /// Done temperatures (°F) by probe jack 1...4, for the push-notification watcher.
    case setProbeTargets([Int: Double])
    /// Calibration for one jack (1...4), or all four when nil. Saved on the smoker.
    case setProbeCal(probe: Int?, ProbeCalibration)
}

/// A meat probe's thermistor in the firmware's Beta model: resistance at 25 °C
/// (against its 47 kΩ divider) and Beta.
struct ProbeCalibration: Equatable {
    var r0: Double
    var beta: Double

    static let t25 = 298.15
    static func kelvin(_ f: Double) -> Double { (f - 32) * 5 / 9 + 273.15 }

    /// The thermistor resistance behind a reading this calibration showed as `f`:
    /// R(T) = r0·e^(β(1/T − 1/T25)). Physical, so it stays valid after recalibrating.
    func resistance(atF f: Double) -> Double {
        r0 * exp(beta * (1 / Self.kelvin(f) - 1 / Self.t25))
    }

    /// The calibration that would have read `trueF` where this one read `shownF`, keeping Beta.
    func corrected(shownF: Double, trueF: Double) -> ProbeCalibration {
        ProbeCalibration(r0: resistance(atF: shownF) * exp(-beta * (1 / Self.kelvin(trueF) - 1 / Self.t25)), beta: beta)
    }

    /// Least-squares fit of the Beta model to reference points. ln R = ln r0 − β/T25 + β·(1/T)
    /// is a line in 1/T, so β is its slope and r0 comes from the intercept.
    /// Needs at least two points `minSpanF` apart; otherwise nil (use `corrected`).
    static func fit(_ points: [CalibrationPoint], minSpanF: Double = 50) -> ProbeCalibration? {
        let temps = points.map(\.trueF)
        guard points.count >= 2, let lo = temps.min(), let hi = temps.max(), hi - lo >= minSpanF else { return nil }
        let xs = points.map { 1 / kelvin($0.trueF) }
        let ys = points.map { log($0.ohms) }
        let n = Double(points.count)
        let mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
        let sxy = zip(xs, ys).reduce(0) { $0 + ($1.0 - mx) * ($1.1 - my) }
        let sxx = xs.reduce(0) { $0 + ($1 - mx) * ($1 - mx) }
        guard sxx > 0 else { return nil }
        let beta = sxy / sxx
        let intercept = my - beta * mx
        return ProbeCalibration(r0: exp(intercept + beta / t25), beta: beta)
    }

    /// What this calibration would show (°F) for a thermistor at `ohms`.
    func readingF(ohms: Double) -> Double {
        let k = 1 / (1 / Self.t25 + log(ohms / r0) / beta)
        return (k - 273.15) * 9 / 5 + 32
    }
}

/// One comparison against a trusted thermometer: the probe's resistance and the true temperature.
struct CalibrationPoint: Codable, Equatable, Identifiable {
    var ohms: Double
    var trueF: Double
    var at = Date()
    var id: Date { at }
}

/// Reference points per probe jack, kept on the phone so later readings can refine the fit.
enum CalibrationPoints {
    private static func key(_ probe: Int) -> String { "calibrationPoints.\(probe)" }

    static func load(_ probe: Int) -> [CalibrationPoint] {
        guard let data = UserDefaults.standard.data(forKey: key(probe)) else { return [] }
        return (try? JSONDecoder().decode([CalibrationPoint].self, from: data)) ?? []
    }

    static func save(_ points: [CalibrationPoint], for probe: Int) {
        UserDefaults.standard.set(try? JSONEncoder().encode(points), forKey: key(probe))
    }

    /// Adds a point, replacing any within 5 °F of it so a redo doesn't double-weight a temperature.
    static func adding(_ point: CalibrationPoint, to points: [CalibrationPoint]) -> [CalibrationPoint] {
        points.filter { abs($0.trueF - point.trueF) >= 5 } + [point]
    }
}

enum CommandError: LocalizedError {
    case notConnected
    case noResponse
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .notConnected: "Not connected to the smoker."
        case .noResponse: "The smoker didn't confirm in time. Is it online?"
        case .rejected(let reason):
            if reason.localizedCaseInsensitiveContains("not armed") {
                "Press any key on the smoker once, then try again."
            } else {
                "The smoker refused: \(reason)."
            }
        }
    }
}

struct Sample: Identifiable {
    let time: Date
    let temp: Double
    let target: Double?
    let output: Double?
    let relayOn: Bool?
    var id: Date { time }

    init(time: Date, temp: Double, target: Double?, output: Double?, relayOn: Bool? = nil) {
        self.time = time
        self.temp = temp
        self.target = target
        self.output = output
        self.relayOn = relayOn
    }
}

struct ProbeSample {
    let time: Date
    let temp: Double
}
