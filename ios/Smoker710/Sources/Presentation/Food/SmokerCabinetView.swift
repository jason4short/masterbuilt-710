import SwiftUI

/// The smoker's four racks, top to bottom. Each rack is a button: food cards to edit,
/// or "Add food" when it's empty.
struct SmokerCabinetView: View {
    @Environment(CookConfig.self) private var config

    var onAddFood: (_ rack: Int) -> Void
    var onEditFood: (FoodItem) -> Void

    private static let rackCount = 4

    var body: some View {
        VStack(spacing: 14) {
            ForEach(1...Self.rackCount, id: \.self) { rack in
                RackSection(rack: rack, foods: config.foods.filter { $0.rack == rack },
                            onAdd: { onAddFood(rack) }, onEdit: onEditFood)
            }
        }
    }
}

private struct RackSection: View {
    let rack: Int
    let foods: [FoodItem]
    let onAdd: () -> Void
    let onEdit: (FoodItem) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Rack \(rack)").eyebrow().padding(.leading, 4)
            if foods.isEmpty {
                Button(action: onAdd) {
                    Label("Add food", systemImage: "plus")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 64)
                        .foregroundStyle(.secondary)
                        .background {
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(Color.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add food to rack \(rack)")
            } else {
                ForEach(foods) { food in
                    Button { onEdit(food) } label: { FoodTile(food: food) }
                        .buttonStyle(.plain)
                }
            }
        }
    }
}

/// One food: doneness ring, name, each probe's temperature, and a big done estimate.
private struct FoodTile: View {
    @Environment(SmokerModel.self) private var model
    let food: FoodItem

    var body: some View {
        let readings = food.probes.map { probe in (probe: probe, temp: model.probes[probe.number]) }
        let estimate = CookEstimate.estimate(for: food, model: model)
        // The ring follows the probe furthest from done.
        let fraction = readings.compactMap { r in r.temp.map { min(max(($0 - 40) / max(r.probe.targetF - 40, 1), 0), 1) } }
            .min() ?? 0

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                ZStack {
                    Circle().stroke(Color(.tertiarySystemFill), lineWidth: 5)
                    Circle()
                        .trim(from: 0, to: fraction)
                        .stroke(Theme.doneness(fraction), style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.smooth, value: fraction)
                    Text(food.type.emoji).font(.system(size: 28))
                }
                .frame(width: 58, height: 58)

                VStack(alignment: .leading, spacing: 2) {
                    Text(food.title).font(.title3.weight(.bold)).lineLimit(1)
                    Text(probeSummary(readings.map(\.probe)))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)

                VStack(alignment: .trailing, spacing: 2) {
                    if readings.isEmpty {
                        Text("--").font(.system(.title, design: .rounded, weight: .bold))
                    }
                    ForEach(readings, id: \.probe.id) { reading in
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            if readings.count > 1 {
                                Text(reading.probe.name).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(reading.temp?.degrees ?? "--")
                                .font(.system(readings.count > 1 ? .title3 : .title, design: .rounded, weight: .bold))
                                .monospacedDigit()
                                .contentTransition(.numericText(value: reading.temp ?? 0))
                                .foregroundStyle(reading.probe.doneFired ? Color.green : .primary)
                            Text("/\(reading.probe.targetF.degrees)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                Image(systemName: estimate.symbol)
                Text(estimate.label)
                Spacer(minLength: 0)
                if food.nearAlarm || food.doneAlarm {
                    Image(systemName: "bell.fill").font(.subheadline).foregroundStyle(.secondary)
                        .accessibilityLabel("Alarm on")
                }
            }
            .font(.title3.weight(.semibold))
            .foregroundStyle(estimate.color)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(food.title), \(readings.map { "\($0.probe.name) \($0.temp?.degrees ?? "no reading") of \($0.probe.targetF.degrees)" }.joined(separator: ", ")), \(estimate.label)")
        .accessibilityAddTraits(.isButton)
    }

    private func probeSummary(_ probes: [FoodProbe]) -> String {
        switch probes.count {
        case 0: "No probe"
        case 1: "Probe \(probes[0].number)"
        default: "Probes " + probes.map { "\($0.number)" }.joined(separator: ", ")
        }
    }
}

extension CookEstimate {
    var symbol: String {
        switch self {
        case .done: "checkmark.circle.fill"
        case .stall: "pause.circle.fill"
        case .eta: "clock.fill"
        case .noProbe, .notReading: "thermometer.medium.slash"
        case .warmingUp: "flame"
        }
    }
}
