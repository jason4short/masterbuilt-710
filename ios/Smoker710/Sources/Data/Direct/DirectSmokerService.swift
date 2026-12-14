import Foundation

/// Talks straight to the smoker's own web API on the home network, with no broker:
/// polls `GET /api/status` every 10 s and sends `POST /api/control`.
///
/// Same firmware rules as MQTT: remote power-on needs a key press on the smoker since
/// it last started (the smoker answers 403), and a setpoint is refused while it's off.
/// The smoker also refuses probe targets while it's off, so they're kept here and
/// sent again whenever it powers on. PID gains go to `POST /api/pid`, which takes
/// the same message as MQTT `set/pid`.
final class DirectSmokerService: SmokerService {
    private let base: URL?
    private let sink: TelemetrySink
    private var poll: Task<Void, Never>?
    private let session: URLSession
    /// Done temperatures (°F) by jack 1...4 that the smoker should hold.
    private var probeTargets: [Int: Double]?
    /// Power state at the last poll, to resend probe targets when it turns on.
    private var wasPowered = false
    /// Bumped on every probe-target send; a poll that overlapped one carries old
    /// targets and must not report them (they would undo the edit).
    private var probeSends = 0
    /// Probe calibration is read once per connection (it changes only when the app sets it).
    private var haveProbeCal = false

    private static let interval: Duration = .seconds(10)
    /// Missed polls in a row before the smoker counts as offline.
    private static let offlineAfter = 3

    init(host: String, sink: @escaping TelemetrySink) {
        var trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["http://", "https://"] where trimmed.lowercased().hasPrefix(prefix) {
            trimmed = String(trimmed.dropFirst(prefix.count))
        }
        trimmed = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        base = trimmed.isEmpty ? nil : URL(string: "http://\(trimmed)")
        self.sink = sink
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }

    func start() {
        sink(.status(.connecting), Date())
        poll = Task { [weak self] in
            var misses = 0
            while !Task.isCancelled {
                guard let self else { return }
                let ok = await self.fetchStatus()
                guard !Task.isCancelled else { return }
                if ok {
                    if misses > 0 || !self.haveProbeCal {
                        await self.fetchProbeCal()
                        self.haveProbeCal = true
                    }
                    misses = 0
                } else {
                    misses += 1
                    if misses == Self.offlineAfter { self.sink(.status(.offline), Date()) }
                }
                try? await Task.sleep(for: Self.interval)
            }
        }
    }

    func stop() {
        poll?.cancel()
        poll = nil
        session.invalidateAndCancel()
    }

    func refresh() {
        Task { [weak self] in _ = await self?.fetchStatus() }
    }

    func send(_ command: SmokerCommand) async throws {
        let body: [String: Any]
        var path = "api/control"
        switch command {
        case .setProbeTargets(let targets):
            probeTargets = targets
            guard wasPowered else { return } // sent when the smoker powers on
            probeSends += 1
            body = Self.probeBody(targets)
        case .setTarget(let f):
            body = ["set_temp_c": (f - 32) * 5 / 9]
        case .setPower(let on):
            body = ["power_on": on]
        case .setPID(let pid):
            path = "api/pid"
            let id = String(UUID().uuidString.prefix(8)).lowercased()
            body = [
                "id": id,
                "value": [
                    "mode": "pid",
                    "kp": pid.kp,
                    "ki": pid.ki,
                    "kd": pid.kd,
                    "window_s": Int(pid.windowS.rounded()),
                ],
            ]
        case .openDoor:
            return
        case .setProbeCal(let probe, let cal):
            path = "api/probe_cal"
            let id = String(UUID().uuidString.prefix(8)).lowercased()
            body = ["id": id, "value": ["probe": probe ?? 0, "r0": cal.r0.rounded(), "beta": cal.beta.rounded()]]
        }
        guard let url = base?.appending(path: path) else { throw CommandError.notConnected }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw CommandError.notConnected
        }
        guard let http = response as? HTTPURLResponse else { throw CommandError.noResponse }
        guard (200..<300).contains(http.statusCode) else {
            let reason = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw CommandError.rejected(reason.isEmpty ? "HTTP \(http.statusCode)" : reason)
        }
        _ = await fetchStatus() // show the change right away
        if case .setProbeCal = command { await fetchProbeCal() }
    }

    /// Probe calibration from `GET /api/config` (`probe_cal`: t0_c, r0_ohm, beta per jack).
    private func fetchProbeCal() async {
        struct Config: Decodable {
            struct Cal: Decodable { let r0_ohm: Double; let beta: Double }
            let probe_cal: [Cal]
        }
        guard let url = base?.appending(path: "api/config"),
              let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let config = try? JSONDecoder().decode(Config.self, from: data) else { return }
        var cal: [Int: ProbeCalibration] = [:]
        for (i, c) in config.probe_cal.prefix(4).enumerated() {
            cal[i + 1] = ProbeCalibration(r0: c.r0_ohm, beta: c.beta)
        }
        sink(.probeCal(cal), Date())
    }

    /// `probe_set_temp_c` keyed "0"..."3" in °C; null clears a jack.
    private static func probeBody(_ targets: [Int: Double]) -> [String: Any] {
        var probes: [String: Any] = [:]
        for n in 1...4 {
            probes[String(n - 1)] = targets[n].map { ($0 - 32) * 5 / 9 } ?? NSNull()
        }
        return ["probe_set_temp_c": probes]
    }

    // MARK: Status

    private struct Status: Decodable {
        let current_temp_c: Double?
        let set_temp_c: Double?
        let probe_temp_c: [Double?]
        let probe_set_temp_c: [Double?]?
        let power_on: Bool
        let lid_open: Bool
        let heater: Heater?

        struct Heater: Decodable {
            let relay: Bool
            let duty: Double
            let faults: [String]
            let rssi: Int?
            let window_s: Int?
        }
    }

    /// One poll. Returns whether the smoker answered.
    private func fetchStatus() async -> Bool {
        let sendsBefore = probeSends
        guard let url = base?.appending(path: "api/status") else { return false }
        guard let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let status = try? JSONDecoder().decode(Status.self, from: data) else { return false }
        let now = Date()
        let toF = { (c: Double) in c * 9 / 5 + 32 }
        sink(.status(.online), now)
        sink(.chamber(status.current_temp_c.map(toF)), now)
        sink(.target(status.power_on ? status.set_temp_c.map(toF) : nil), now)
        sink(.power(status.power_on), now)
        sink(.heating(status.power_on && status.set_temp_c != nil), now)
        sink(.door(open: status.lid_open), now)
        for (i, probe) in status.probe_temp_c.prefix(4).enumerated() {
            sink(.probe(i + 1, probe.map(toF)), now)
        }
        if status.power_on && !wasPowered, let targets = probeTargets {
            // Just powered on: push the targets set while it was off, and skip this
            // poll's (stale) targets so they don't overwrite the app's.
            wasPowered = true
            Task { [weak self] in try? await self?.send(.setProbeTargets(targets)) }
        } else if status.power_on, sendsBefore == probeSends, let set = status.probe_set_temp_c {
            var targets: [Int: Double] = [:]
            for (i, c) in set.prefix(4).enumerated() {
                if let c { targets[i + 1] = toF(c) }
            }
            sink(.probeTargets(targets), now)
        }
        wasPowered = status.power_on
        if let heater = status.heater {
            sink(.relay(heater.relay), now)
            sink(.pidOutput(heater.duty), now)
            sink(.faults(heater.faults), now)
            if let rssi = heater.rssi { sink(.rssi(rssi), now) }
            if let windowS = heater.window_s { sink(.pidWindow(windowS), now) }
        }
        return true
    }
}
