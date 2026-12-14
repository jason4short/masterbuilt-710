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

    /// The calibration that would have read `trueF` where this one read `shownF`,
    /// keeping Beta: R(T) = r0·e^(β(1/T − 1/T25)), and the resistance is the same.
    func corrected(shownF: Double, trueF: Double) -> ProbeCalibration {
        let kelvin = { (f: Double) in (f - 32) * 5 / 9 + 273.15 }
        return ProbeCalibration(r0: r0 * exp(beta * (1 / kelvin(shownF) - 1 / kelvin(trueF))), beta: beta)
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
