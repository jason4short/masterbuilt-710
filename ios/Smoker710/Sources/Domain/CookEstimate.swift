import Foundation

enum CookEstimate {
    case noProbe, notReading, warmingUp, stall, done
    case eta(TimeInterval)

    var label: String {
        switch self {
        case .noProbe: "Assign a probe to track it"
        case .notReading: "Probe not reading"
        case .warmingUp: "Estimating time to done…"
        case .stall: "In the stall: normal for big cuts"
        case .done: "Done"
        case .eta(let seconds): "Done in about \(formatDuration(seconds))"
        }
    }

    /// Fits a tile shared with other food on the same rack.
    var shortLabel: String {
        switch self {
        case .noProbe: "No probe"
        case .notReading: "Probe off"
        case .warmingUp: "Estimating…"
        case .stall: "Stall"
        case .done: "Done"
        case .eta(let seconds): "~\(formatDuration(seconds))"
        }
    }

    var isDone: Bool {
        if case .done = self { true } else { false }
    }

    /// The whole food: done when every probe is; otherwise whatever is holding it up,
    /// with the ETA of the slowest probe.
    static func estimate(for food: FoodItem, model: SmokerModel) -> CookEstimate {
        guard !food.probes.isEmpty else { return .noProbe }
        let pending = food.probes.map { estimate(for: $0, model: model) }.filter { !$0.isDone }
        if pending.isEmpty { return .done }
        if pending.contains(where: { if case .stall = $0 { true } else { false } }) { return .stall }
        let etas = pending.compactMap { if case .eta(let s) = $0 { s } else { nil } }
        if etas.count == pending.count, let slowest = etas.max() { return .eta(slowest) }
        if pending.contains(where: { if case .notReading = $0 { true } else { false } }) { return .notReading }
        return .warmingUp
    }

    /// One probe. Uses the last 15 minutes of its readings: a straight-line fit gives the rate.
    static func estimate(for probe: FoodProbe, model: SmokerModel) -> CookEstimate {
        guard let temp = model.probes[probe.number] else { return .notReading }
        if temp >= probe.targetF { return .done }
        guard let history = model.probeHistory[probe.number], let last = history.last else { return .warmingUp }
        let recent = history.filter { $0.time >= last.time.addingTimeInterval(-900) }
        guard let first = recent.first, last.time.timeIntervalSince(first.time) >= 300 else { return .warmingUp }
        let slope = slopePerSecond(recent)
        if temp >= 145, slope * 900 < 2 { return .stall }
        guard slope > 0.0005 else { return .warmingUp }
        return .eta((probe.targetF - temp) / slope)
    }

    private static func slopePerSecond(_ samples: [ProbeSample]) -> Double {
        let t0 = samples[0].time
        let xs = samples.map { $0.time.timeIntervalSince(t0) }
        let ys = samples.map(\.temp)
        let n = Double(samples.count)
        let meanX = xs.reduce(0, +) / n
        let meanY = ys.reduce(0, +) / n
        var covariance = 0.0, variance = 0.0
        for (x, y) in zip(xs, ys) {
            covariance += (x - meanX) * (y - meanY)
            variance += (x - meanX) * (x - meanX)
        }
        return variance > 0 ? covariance / variance : 0
    }
}
