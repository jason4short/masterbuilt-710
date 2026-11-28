import Foundation

/// Talks straight to the smoker's own web API on the home network, with no broker:
/// polls `GET /api/status` every 2 s and sends `POST /api/control`.
///
/// Same firmware rules as MQTT: remote power-on needs a key press on the smoker since
/// it last started (the smoker answers 403), and a setpoint is refused while it's off.
/// PID gains only travel over MQTT for now.
final class DirectSmokerService: SmokerService {
    private let base: URL?
    private let sink: TelemetrySink
    private var poll: Task<Void, Never>?
    private let session: URLSession

    private static let interval: Duration = .seconds(2)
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

    func send(_ command: SmokerCommand) async throws {
        let body: [String: Any]
        switch command {
        case .setTarget(let f):
            body = ["set_temp_c": (f - 32) * 5 / 9]
        case .setPower(let on):
            body = ["power_on": on]
        case .setPID:
            throw CommandError.rejected("PID gains can only be sent over MQTT")
        case .openDoor, .setProbeTargets:
            return // probe targets feed the MQTT notification watcher; no broker here
        }
        guard let url = base?.appending(path: "api/control") else { throw CommandError.notConnected }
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
    }

    // MARK: Status

    private struct Status: Decodable {
        let current_temp_c: Double?
        let set_temp_c: Double?
        let probe_temp_c: [Double?]
        let power_on: Bool
        let lid_open: Bool
        let heater: Heater?

        struct Heater: Decodable {
            let relay: Bool
            let duty: Double
            let faults: [String]
            let rssi: Int?
        }
    }

    /// One poll. Returns whether the smoker answered.
    private func fetchStatus() async -> Bool {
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
        if let heater = status.heater {
            sink(.relay(heater.relay), now)
            sink(.pidOutput(heater.duty), now)
            sink(.faults(heater.faults), now)
            if let rssi = heater.rssi { sink(.rssi(rssi), now) }
        }
        return true
    }
}
