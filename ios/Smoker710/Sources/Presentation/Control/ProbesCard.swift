import Charts
import SwiftUI

/// The four probe jacks on the main screen: a tile per jack (tap for its chart sheet) and,
/// once any probe is active (reading above 80 °F, so it's in food in a hot smoker), a chart
/// of every active probe against its done temperature.
struct ProbesCard: View {
    @Environment(SmokerModel.self) private var model
    @Environment(CookConfig.self) private var config
    @State private var charting: ChartedProbe?
    @State private var range = ChartRange.hour

    private struct ChartedProbe: Identifiable { let id: Int }

    static let colors: [Int: Color] = [1: .blue, 2: .purple, 3: .teal, 4: .pink]

    static let activeAboveF = 80.0
    private func isActive(_ n: Int) -> Bool { (model.probes[n] ?? 0) > Self.activeAboveF }
    private var active: [Int] { (1...4).filter(isActive) }

    private func target(_ number: Int) -> Double? {
        config.foods.lazy.flatMap(\.probes).first { $0.number == number }?.targetF
    }

    /// "P1 · 🥩 Brisket flat" when the probe is assigned to food, else "P1".
    private func label(_ number: Int) -> String {
        guard let food = config.foods.first(where: { $0.probes.contains { $0.number == number } }) else { return "P\(number)" }
        let spot = food.probes.first { $0.number == number }?.spot ?? ""
        return "P\(number) · \(food.type.emoji) \(food.title)\(spot.isEmpty ? "" : " \(spot)")"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Probes").font(.title3.weight(.bold))
            HStack(spacing: 10) {
                ForEach(1...4, id: \.self) { tile($0) }
            }
            if !active.isEmpty { chart }
        }
        .card()
        .sheet(item: $charting) { ProbeChartSheet(number: $0.id).presentationDetents([.medium, .large]) }
    }

    private func tile(_ number: Int) -> some View {
        let food = config.foods.first { $0.probes.contains { $0.number == number } }
        let spot = food?.probes.first { $0.number == number }
        return VStack(spacing: 4) {
            HStack(spacing: 4) {
                if isActive(number) {
                    Circle().fill(Self.colors[number] ?? .gray).frame(width: 6, height: 6)
                }
                Text("P\(number)").eyebrow()
            }
            Text(model.probes[number]?.degrees ?? "--")
                .font(.system(.title3, design: .rounded, weight: .bold))
                .monospacedDigit()
            Text(food.map { "\($0.type.emoji) \(spot?.spot ?? "")" } ?? "–")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture { charting = ChartedProbe(id: number) }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Shows this probe's temperature chart")
        .accessibilityLabel("Probe \(number): \(model.probes[number]?.degrees ?? "not reading")\(food.map { ", in \($0.title) \(spot?.spot ?? "")" } ?? "")")
    }

    @ViewBuilder private var chart: some View {
        let series = active.map { n in (n, Self.visible(model.probeHistory[n] ?? [], range: range)) }
        if series.allSatisfy({ $0.1.count < 2 }) {
            Text("Waiting for data…")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 60)
        } else {
            Picker("Range", selection: $range) {
                ForEach(ChartRange.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            Chart {
                ForEach(series, id: \.0) { n, samples in
                    ForEach(samples, id: \.time) { sample in
                        LineMark(x: .value("Time", sample.time), y: .value("°F", sample.temp),
                                 series: .value("Probe", "P\(n)"))
                            .foregroundStyle(Self.colors[n] ?? .gray)
                            .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    }
                    if let t = target(n) {
                        RuleMark(y: .value("Done", t))
                            .foregroundStyle((Self.colors[n] ?? .gray).opacity(0.6))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 4]))
                    }
                }
            }
            .chartYScale(domain: Self.domain(targets: active.compactMap(target), values: series.flatMap { $0.1.map(\.temp) }))
            .chartPlotStyle { $0.clipped() }
            .chartLegend(.hidden)
            .frame(height: 180)

            VStack(alignment: .leading, spacing: 4) {
                ForEach(active, id: \.self) { n in
                    HStack(spacing: 6) {
                        Capsule().fill(Self.colors[n] ?? .gray).frame(width: 14, height: 3)
                        Text(label(n)).lineLimit(1)
                        Spacer()
                        if let t = target(n) {
                            Text("\(model.probes[n]?.degrees ?? "--") / \(t.degrees)").monospacedDigit()
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Fits the shown readings tightly: the bottom is 5 °F under the coolest reading in the
    /// window (never below 80 °F), the top 10 °F past the highest done temperature (or 5 °F past
    /// the hottest reading if that's higher, or if no done temperature is set). At least 20 °F tall.
    static func domain(targets: [Double], values: [Double]) -> ClosedRange<Double> {
        let top = max((targets.max() ?? values.max() ?? 160) + 10, (values.max() ?? 0) + 5)
        var bottom = max(Self.activeAboveF, (((values.min() ?? Self.activeAboveF) - 5) / 5).rounded(.down) * 5)
        bottom = min(bottom, top - 20)
        return bottom...top
    }

    /// The readings above 80 °F inside the range's window, thinned to about 400 points.
    static func visible(_ samples: [ProbeSample], range: ChartRange) -> [ProbeSample] {
        guard let last = samples.last?.time else { return [] }
        let lower = range.seconds.map { last.addingTimeInterval(-$0) } ?? .distantPast
        let window = samples.filter { $0.time >= lower && $0.temp > activeAboveF }
        let stride = max(1, window.count / 400)
        return stride == 1 ? window : window.enumerated().compactMap { $0.offset % stride == 0 ? $0.element : nil }
    }
}
