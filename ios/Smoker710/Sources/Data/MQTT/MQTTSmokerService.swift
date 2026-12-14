import Foundation

/// Talks to the smoker through a LAN broker, per the contract in the firmware repo:
/// https://github.com/jason4short/freefall-710/blob/electric_710/doc/contract.md
///
/// Telemetry: plain-text retained topics under the root (`temp`, `target`, `probe/2`, ...).
/// Commands: `<root>/set/<name>` with `{"id": "...", "value": ...}`; the smoker answers on
/// `<root>/ack` with `{"id": "...", "ok": true}` or `{"id": "...", "ok": false, "error": "..."}`.
/// `send` waits for that ack, or fails after 5 s.
final class MQTTSmokerService: SmokerService {
    private let client: MQTTClient
    private let root: String
    private let sink: TelemetrySink
    private var unitIsC = false
    private var rawChamber: Double?
    private var rawTarget: Double?
    private var rawProbes: [Int: Double] = [:]
    private var tasks: [Task<Void, Never>] = []
    private var pending: [String: CheckedContinuation<Void, Error>] = [:]
    private var timeouts: [String: Task<Void, Never>] = [:]
    /// Last probe targets, re-sent on every (re)connect.
    private var probeTargets: [Int: Double]?

    private static let ackTimeout: Duration = .seconds(5)

    init(broker: BrokerSettings, password: String, sink: @escaping TelemetrySink) {
        root = broker.topicRoot.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        client = MQTTClient(options: .init(
            host: broker.host,
            port: UInt16(clamping: broker.port),
            clientID: "smoker710-ios-\(UUID().uuidString.prefix(8))",
            username: broker.username,
            password: password))
        self.sink = sink
    }

    func start() {
        let client = client
        tasks = [
            Task { [weak self] in
                for await state in client.states { self?.handle(state: state) }
            },
            Task { [weak self] in
                for await message in client.messages { self?.handle(message: message) }
            },
        ]
        client.subscribe("\(root)/#")
        client.connect()
    }

    func stop() {
        client.shutdown()
        tasks.forEach { $0.cancel() }
        failAll(with: .notConnected)
    }

    func refresh() {
        client.refresh()
    }

    func send(_ command: SmokerCommand) async throws {
        let name: String
        let value: Any
        switch command {
        case .setTarget(let f):
            name = "target"
            value = Int((unitIsC ? (f - 32) * 5 / 9 : f).rounded())
        case .setPower(let on):
            name = "power"
            value = on
        case .setPID(let pid):
            name = "pid"
            value = [
                "mode": "pid",
                "kp": pid.kp,
                "ki": pid.ki,
                "kd": pid.kd,
                "window_s": Int(pid.windowS.rounded()),
            ]
        case .openDoor:
            return
        case .setProbeTargets(let targets):
            probeTargets = targets
            publishProbeTargets()
            return
        case .setProbeCal(let probe, let cal):
            name = "probe_cal"
            value = ["probe": probe ?? 0, "r0": cal.r0.rounded(), "beta": cal.beta.rounded()]
        }
        let id = String(UUID().uuidString.prefix(8)).lowercased()
        let payload = try JSONSerialization.data(withJSONObject: ["id": id, "value": value])

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pending[id] = continuation
            timeouts[id] = Task { [weak self] in
                try? await Task.sleep(for: Self.ackTimeout)
                guard !Task.isCancelled else { return }
                self?.resolve(id)?.resume(throwing: CommandError.noResponse)
            }
            if !client.publish(topic: "\(root)/set/\(name)", payload: payload) {
                resolve(id)?.resume(throwing: CommandError.notConnected)
            }
        }
    }

    // MARK: Incoming

    private func handle(state: MQTTClient.State) {
        switch state {
        case .connecting:
            sink(.status(.connecting), Date())
        case .connected:
            sink(.status(.online), Date()) // the retained status topic refines this
            publishProbeTargets()
        case .disconnected:
            rawChamber = nil
            rawTarget = nil
            rawProbes = [:]
            sink(.status(.disconnected), Date())
            failAll(with: .notConnected)
        }
    }

    private func handle(message: MQTTClient.Message) {
        guard message.topic.hasPrefix(root + "/") else { return }
        let key = String(message.topic.dropFirst(root.count + 1))
        let text = String(decoding: message.payload, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let now = Date()

        func convert(_ value: Double) -> Double {
            unitIsC ? value * 9 / 5 + 32 : value
        }

        switch key {
        case "ack":
            handleAck(message.payload)
        case "status":
            let status: LinkStatus = switch text {
            case "online": .online
            case "stale": .stale
            default: .offline
            }
            sink(.status(status), now)
        case "temp":
            let value = Double(text)
            rawChamber = value
            sink(.chamber(value.map(convert)), now)
        case "target":
            // The firmware reports 0 when it's off or has no setpoint.
            let value = Double(text).flatMap { $0 > 0 ? $0 : nil }
            rawTarget = value
            sink(.target(value.map(convert)), now)
        case "heating": sink(.heating(text == "true"), now)
        case "relay": sink(.relay(text == "true"), now)
        case "power": sink(.power(text == "true"), now)
        case "door": sink(.door(open: text == "open"), now)
        case "rssi": if let value = Int(text) { sink(.rssi(value), now) }
        case "unit":
            let newIsC = text == "C"
            if newIsC != unitIsC {
                unitIsC = newIsC
                if let rawChamber { sink(.chamber(convert(rawChamber)), now) }
                if let rawTarget { sink(.target(convert(rawTarget)), now) }
                for (n, v) in rawProbes { sink(.probe(n, convert(v)), now) }
            }
        case "probe_cal":
            // [{"r0":2162000,"beta":4245}, ...] for jacks 1...4
            let list = (try? JSONSerialization.jsonObject(with: message.payload) as? [[String: Any]]) ?? []
            var cal: [Int: ProbeCalibration] = [:]
            for (i, entry) in list.prefix(4).enumerated() {
                if let r0 = entry["r0"] as? Double, let beta = entry["beta"] as? Double {
                    cal[i + 1] = ProbeCalibration(r0: r0, beta: beta)
                }
            }
            if !cal.isEmpty { sink(.probeCal(cal), now) }
        case "errors":
            // Fault names (overTemp, sensorLost, noTempRise); anything else is ignored.
            let list = (try? JSONSerialization.jsonObject(with: message.payload) as? [Any]) ?? []
            sink(.faults(list.compactMap { $0 as? String }), now)
        case "pid":
            if let object = try? JSONSerialization.jsonObject(with: message.payload) as? [String: Any] {
                if let out = object["out"] as? Double {
                    sink(.pidOutput(out), now)
                }
                if let windowS = object["window_s"] as? Int {
                    sink(.pidWindow(windowS), now)
                }
            }
        default:
            if key.hasPrefix("probe/"), let n = Int(key.dropFirst("probe/".count)), (1...4).contains(n) {
                let value = Double(text)
                if let value { rawProbes[n] = value } else { rawProbes.removeValue(forKey: n) }
                sink(.probe(n, value.map(convert)), now)
            }
        }
    }

    /// Retained `alarm/probe/<n>` per jack: the target in °F, or empty to clear. The
    /// notification watcher (notify/ntfy_watch.py) alerts on these.
    private func publishProbeTargets() {
        guard let targets = probeTargets else { return }
        for n in 1...4 {
            let payload = targets[n].map { Data(String(format: "%.0f", $0).utf8) } ?? Data()
            _ = client.publish(topic: "\(root)/alarm/probe/\(n)", payload: payload, retain: true)
        }
    }

    private func handleAck(_ payload: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let id = object["id"] as? String,
              let continuation = resolve(id) else { return }
        if object["ok"] as? Bool == true {
            continuation.resume()
        } else {
            continuation.resume(throwing: CommandError.rejected(object["error"] as? String ?? "unknown"))
        }
    }

    // MARK: Pending commands

    /// Removes and returns the waiter for `id`, cancelling its timeout.
    private func resolve(_ id: String) -> CheckedContinuation<Void, Error>? {
        timeouts.removeValue(forKey: id)?.cancel()
        return pending.removeValue(forKey: id)
    }

    private func failAll(with error: CommandError) {
        for id in Array(pending.keys) {
            resolve(id)?.resume(throwing: error)
        }
    }
}
