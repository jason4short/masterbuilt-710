import Charts
import SwiftUI

/// One probe's temperature over the cook, against its done temperature, with the
/// oven faintly behind for context. Opened by tapping a probe on the main screen.
struct ProbeChartSheet: View {
    @Environment(SmokerModel.self) private var model
    @Environment(CookConfig.self) private var config
    @Environment(\.dismiss) private var dismiss
    @State private var range = ChartRange.all
    @State private var calibrating = false
    let number: Int

    private var food: FoodItem? { config.foods.first { $0.probes.contains { $0.number == number } } }
    private var probe: FoodProbe? { food?.probes.first { $0.number == number } }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                header
                Picker("Range", selection: $range) {
                    ForEach(ChartRange.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                chart
                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle(probe.map { "P\(number) · \($0.name)" } ?? "Probe \(number)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Calibrate", systemImage: "tuningfork") { calibrating = true }
                        .disabled(model.probes[number] == nil)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $calibrating) {
                CalibrateProbeSheet().presentationDetents([.large])
            }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(model.probes[number]?.degrees ?? "--")
                .font(.system(size: 56, weight: .bold, design: .rounded))
                .monospacedDigit()
            if let probe {
                Text("/ \(probe.targetF.degrees)")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let probe, let food {
                VStack(alignment: .trailing, spacing: 2) {
                    Text("\(food.type.emoji) \(food.title)").font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(CookEstimate.estimate(for: probe, model: model).label)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
    }

    @ViewBuilder private var chart: some View {
        let probeSamples = window(model.probeHistory[number] ?? [], time: \.time)
        let ovenSamples = window(model.history, time: \.time, from: probeSamples.first?.time)
        if probeSamples.count < 2 {
            Text("Waiting for data…")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 260)
        } else {
            Chart {
                ForEach(ovenSamples) { sample in
                    LineMark(x: .value("Time", sample.time), y: .value("°F", sample.temp),
                             series: .value("Series", "Oven"))
                        .foregroundStyle(Color.orange.opacity(0.35))
                        .lineStyle(StrokeStyle(lineWidth: 1.5))
                }
                ForEach(probeSamples, id: \.time) { sample in
                    AreaMark(x: .value("Time", sample.time),
                             yStart: .value("Base", ProbesCard.activeAboveF),
                             yEnd: .value("°F", sample.temp))
                        .foregroundStyle(LinearGradient(colors: [Theme.doneness(fraction(sample.temp)).opacity(0.3), .clear],
                                                        startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("Time", sample.time), y: .value("°F", sample.temp),
                             series: .value("Series", "Probe"))
                        .foregroundStyle(Theme.doneness(fraction(probeSamples.last?.temp ?? 0)))
                        .lineStyle(StrokeStyle(lineWidth: 3, lineCap: .round))
                }
                if let target = probe?.targetF {
                    RuleMark(y: .value("Done", target))
                        .foregroundStyle(Color.green)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                        .annotation(position: .top, alignment: .leading) {
                            Text("Done \(target.degrees)").font(.caption2).foregroundStyle(.green)
                        }
                }
            }
            .chartYScale(domain: ProbesCard.domain(targets: probe.map { [$0.targetF] } ?? [],
                                                   values: probeSamples.map(\.temp).filter { $0 > ProbesCard.activeAboveF }))
            .chartPlotStyle { $0.clipped() }
            .chartLegend(.hidden)
            .frame(height: 280)

            HStack(spacing: 16) {
                legend(Theme.doneness(fraction(probeSamples.last?.temp ?? 0)), "Probe")
                legend(.orange.opacity(0.5), "Oven")
                if probe != nil { legend(.green, "Done", dashed: true) }
            }
        }
    }

    private func fraction(_ temp: Double) -> Double {
        guard let target = probe?.targetF, target > 0 else { return 0 }
        return temp / target
    }

    /// The picker's window ending at the latest reading, thinned to about 500 points.
    private func window<T>(_ items: [T], time: KeyPath<T, Date>, from start: Date? = nil) -> [T] {
        guard let last = items.last?[keyPath: time] else { return [] }
        var lower = range.seconds.map { last.addingTimeInterval(-$0) } ?? .distantPast
        if let start { lower = max(lower, start) }
        let window = items.filter { $0[keyPath: time] >= lower }
        let stride = max(1, window.count / 500)
        return stride == 1 ? window : window.enumerated().compactMap { $0.offset % stride == 0 ? $0.element : nil }
    }

    private func legend(_ color: Color, _ title: String, dashed: Bool = false) -> some View {
        HStack(spacing: 6) {
            Capsule()
                .stroke(color, style: StrokeStyle(lineWidth: 2.5, dash: dashed ? [4, 3] : []))
                .frame(width: 18, height: 1)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }
}
