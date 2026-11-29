import Foundation

/// The boundary between the app and a smoker. Implemented by the MQTT service (real smoker)
/// and the demo simulator. Telemetry flows out through the sink; commands go in through
/// `send`, which returns once the smoker acknowledges.
protocol SmokerService: AnyObject {
    func start()
    func stop()
    func send(_ command: SmokerCommand) async throws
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
    case rssi(Int)
    /// Latched heater faults (FreeFall `errors` topic). Empty when healthy.
    case faults([String])
}

enum SmokerCommand {
    case setTarget(Double)
    case setPower(Bool)
    case setPID(PIDSettings)
    case openDoor(seconds: Double) // demo only
    /// Done temperatures (°F) by probe jack 1...4, for the push-notification watcher.
    case setProbeTargets([Int: Double])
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
    var id: Date { time }
}

struct ProbeSample {
    let time: Date
    let temp: Double
}
