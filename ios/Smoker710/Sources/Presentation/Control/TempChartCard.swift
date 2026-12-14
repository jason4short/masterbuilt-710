import Charts
import SwiftUI

enum ChartRange: String, CaseIterable, Identifiable {
    case quarter = "15m", hour = "1h", fourHours = "4h", all = "All"

    var id: String { rawValue }

    var seconds: TimeInterval? {
        switch self {
        case .quarter: 900
        case .hour: 3_600
        case .fourHours: 14_400
        case .all: nil
        }
    }
}

/// Oven temperature against the setpoint.
struct TempChartCard: View {
    @Environment(SmokerModel.self) private var model
    @State private var range = ChartRange.hour

    var body: some View {
        let samples = visibleSamples
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Temperature").font(.title3.weight(.bold))
                Spacer()
                Picker("Range", selection: $range) {
                    ForEach(ChartRange.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 190)
            }

            if samples.count < 2 {
                Text("Waiting for data…")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 200)
            } else {
                let minTemp = samples.map(\.temp).min() ?? 0
                let maxTemp = samples.map(\.temp).max() ?? (minTemp + 10)
                let bandTop = minTemp + max(1.0, (maxTemp - minTemp) * 0.12)
                let hasRelay = samples.contains { $0.relayOn == true }
                Chart {
                    ForEach(samples) { sample in
                        if hasRelay {
                            AreaMark(x: .value("Time", sample.time),
                                     yStart: .value("Base", minTemp),
                                     yEnd: .value("Element", sample.relayOn == true ? bandTop : minTemp),
                                     series: .value("Series", "Element"))
                                .foregroundStyle(Color.red.opacity(0.28))
                                .interpolationMethod(.stepEnd)
                        }
                        AreaMark(x: .value("Time", sample.time),
                                 yStart: .value("Base", minTemp),
                                 yEnd: .value("°F", sample.temp))
                            .foregroundStyle(LinearGradient(colors: [.orange.opacity(0.25), .clear],
                                                            startPoint: .top, endPoint: .bottom))
                        LineMark(x: .value("Time", sample.time), y: .value("°F", sample.temp),
                                 series: .value("Series", "Oven"))
                            .foregroundStyle(Color.orange)
                            .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        if let target = sample.target {
                            LineMark(x: .value("Time", sample.time), y: .value("°F", target),
                                     series: .value("Series", "Target"))
                                .foregroundStyle(Color.secondary)
                                .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                                .interpolationMethod(.stepEnd)
                        }
                    }
                }
                .chartYScale(domain: .automatic(includesZero: false))
                .chartLegend(.hidden)
                .frame(height: 200)

                HStack(spacing: 16) {
                    legend(color: .orange, dashed: false, "Oven")
                    legend(color: .secondary, dashed: true, "Target")
                    if hasRelay {
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Color.red.opacity(0.35))
                                .frame(width: 14, height: 8)
                            Text("Element on").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

            }
        }
        .card()
    }

    private func legend(color: Color, dashed: Bool, _ title: String) -> some View {
        HStack(spacing: 6) {
            Capsule()
                .stroke(color, style: StrokeStyle(lineWidth: 2.5, dash: dashed ? [4, 3] : []))
                .frame(width: 18, height: 1)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }

    /// The window the picker asks for, thinned to about 500 points.
    private var visibleSamples: [Sample] {
        let history = model.history
        guard let last = history.last else { return [] }
        let window = range.seconds.map { span in
            history.filter { $0.time >= last.time.addingTimeInterval(-span) }
        } ?? history
        let stride = max(1, window.count / 500)
        guard stride > 1 else { return window }
        return window.enumerated().compactMap { $0.offset % stride == 0 ? $0.element : nil }
    }
}
