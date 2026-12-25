import Foundation

/// Loads the current cook's readings from Home Assistant's recorder, so the chart
/// shows the whole run, not just what arrived since the app connected.
/// Uses the entities Home Assistant made from the smoker's MQTT discovery.
struct HomeAssistantHistory {
    let baseURL: URL
    let token: String

    struct Result {
        var samples: [Sample] = []
        var probes: [Int: [ProbeSample]] = [:]
        /// When the smoker last went from off to on, if that's inside the lookback.
        var poweredOnAt: Date?
    }

    private enum Entity {
        static let chamber = "sensor.smoker_chamber"
        static let setpoint = "number.smoker_setpoint"
        static let power = "switch.smoker_power"
        static let duty = "sensor.smoker_heater_duty"
        static func probe(_ n: Int) -> String { "sensor.smoker_probe_\(n)" }
    }

    /// One state change: the value (nil if not a number, e.g. "unknown") and when it took effect.
    private struct Change {
        let time: Date
        let state: String
        var number: Double? { Double(state) }
    }

    /// The readings since the smoker was last switched on (within `lookback`), spaced
    /// at least `spacing` apart. Empty if the smoker isn't on.
    func loadCurrentCook(lookback: TimeInterval = 24 * 3600, spacing: TimeInterval) async throws -> Result {
        let now = Date()
        let entities = [Entity.chamber, Entity.setpoint, Entity.power, Entity.duty] + (1...4).map(Entity.probe)
        let series = try await fetch(entities, from: now.addingTimeInterval(-lookback), to: now)

        // Start of the latest run: the first "on" after the last "off". "unavailable"
        // blips (smoker or Home Assistant reconnecting) don't end a run.
        let power = (series[Entity.power] ?? []).filter { $0.state == "on" || $0.state == "off" }
        guard power.last?.state == "on" else { return Result() }
        let lastOff = power.lastIndex { $0.state == "off" }
        let start = power[lastOff.map { $0 + 1 } ?? 0].time

        let setpoint = series[Entity.setpoint] ?? []
        let duty = series[Entity.duty] ?? []
        var result = Result()
        if lastOff != nil { result.poweredOnAt = start }
        for change in thinned(series[Entity.chamber] ?? [], from: start, spacing: spacing) {
            guard let temp = change.number else { continue }
            result.samples.append(Sample(
                time: change.time, temp: temp,
                target: value(of: setpoint, at: change.time),
                output: value(of: duty, at: change.time).map { $0 / 100 }))
        }
        for n in 1...4 {
            let samples = thinned(series[Entity.probe(n)] ?? [], from: start, spacing: spacing)
                .compactMap { c in c.number.map { ProbeSample(time: c.time, temp: $0) } }
            if !samples.isEmpty { result.probes[n] = samples }
        }
        return result
    }

    /// Changes from `start` on, at least `spacing` apart. The value in effect at `start`
    /// (recorded before it) counts as a reading at `start`.
    private func thinned(_ changes: [Change], from start: Date, spacing: TimeInterval) -> [Change] {
        var out: [Change] = []
        if let before = changes.last(where: { $0.time <= start }) {
            out.append(Change(time: start, state: before.state))
        }
        for change in changes where change.time > start {
            if let last = out.last, change.time.timeIntervalSince(last.time) < spacing { continue }
            out.append(change)
        }
        return out
    }

    private func value(of changes: [Change], at time: Date) -> Double? {
        changes.last(where: { $0.time <= time })?.number
    }

    /// `GET /api/history/period/<start>`: one array of state changes per entity. With
    /// `minimal_response` only each array's first entry carries `entity_id`.
    private func fetch(_ entities: [String], from start: Date, to end: Date) async throws -> [String: [Change]] {
        let iso = ISO8601DateFormatter()
        var components = URLComponents(url: baseURL.appending(path: "api/history/period/\(iso.string(from: start))"),
                                       resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "end_time", value: iso.string(from: end)),
            URLQueryItem(name: "filter_entity_id", value: entities.joined(separator: ",")),
            URLQueryItem(name: "minimal_response", value: nil),
            URLQueryItem(name: "no_attributes", value: nil),
        ]
        guard let url = components?.url else { throw HistoryError.badURL }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw status == 401 ? HistoryError.unauthorized : HistoryError.http(status) }

        let parse = ISO8601DateFormatter()
        parse.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        let rows = try JSONSerialization.jsonObject(with: data) as? [[[String: Any]]] ?? []
        var out: [String: [Change]] = [:]
        for row in rows {
            guard let id = row.first?["entity_id"] as? String else { continue }
            out[id] = row.compactMap { entry in
                guard let state = entry["state"] as? String,
                      let stamp = (entry["last_changed"] ?? entry["last_updated"]) as? String,
                      let time = parse.date(from: stamp) ?? plain.date(from: Self.droppingFraction(stamp))
                else { return nil }
                return Change(time: time, state: state)
            }
        }
        return out
    }

    /// "…T20:40:08.665277+00:00" → "…T20:40:08+00:00", for when microseconds don't parse.
    private static func droppingFraction(_ stamp: String) -> String {
        stamp.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
    }

    enum HistoryError: LocalizedError {
        case badURL, unauthorized, http(Int)

        var errorDescription: String? {
            switch self {
            case .badURL: "Home Assistant address isn't a valid URL."
            case .unauthorized: "Home Assistant rejected the access token."
            case .http(let code): "Home Assistant history failed (HTTP \(code))."
            }
        }
    }
}
