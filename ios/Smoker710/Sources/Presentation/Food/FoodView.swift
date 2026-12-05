import SwiftUI

struct FoodView: View {
    @Environment(CookConfig.self) private var config
    @State private var editing: FoodItem?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    SmokerCabinetView(onAddFood: { editing = newFood(rack: $0) },
                                      onEditFood: { editing = $0 })

                    ProbesCard()
                }
                .padding(.horizontal)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Food")
            .toolbar {
                Button("Add food", systemImage: "plus") { editing = newFood(rack: 3) }
            }
            .sheet(item: $editing) { food in
                FoodEditor(food: food, isNew: !config.foods.contains { $0.id == food.id },
                           onSave: save, onDelete: remove)
            }
        }
    }

    private func newFood(rack: Int) -> FoodItem {
        var food = FoodItem(type: .chicken, weightLb: 4, rack: rack, targetF: FoodType.chicken.doneTempF,
                            nearOffsetF: config.alarms.defaultNearOffsetF)
        let used = Set(config.foods.flatMap { $0.probes.map(\.number) })
        if let free = (1...4).first(where: { !used.contains($0) }) {
            food.probes = [food.newProbe(number: free)]
        }
        return food
    }

    /// A probe jack can only be in one food: taking it moves it.
    private func save(_ food: FoodItem) {
        var foods = config.foods
        let taken = Set(food.probes.map(\.number))
        for i in foods.indices where foods[i].id != food.id {
            foods[i].probes.removeAll { taken.contains($0.number) }
        }
        if let i = foods.firstIndex(where: { $0.id == food.id }) {
            foods[i] = food
        } else {
            foods.append(food)
        }
        config.foods = foods
    }

    private func remove(_ food: FoodItem) {
        config.foods.removeAll { $0.id == food.id }
    }
}

private struct ProbesCard: View {
    @Environment(SmokerModel.self) private var model
    @Environment(CookConfig.self) private var config
    @State private var charting: ChartedProbe?

    private struct ChartedProbe: Identifiable { let id: Int }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Probes").font(.title3.weight(.bold))
            HStack(spacing: 10) {
                ForEach(1...4, id: \.self) { number in
                    let food = config.foods.first { $0.probes.contains { $0.number == number } }
                    let spot = food?.probes.first { $0.number == number }
                    VStack(spacing: 4) {
                        Text("P\(number)").eyebrow()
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
            }
        }
        .card()
        .sheet(item: $charting) { ProbeChartSheet(number: $0.id).presentationDetents([.medium, .large]) }
    }
}

struct FoodEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(CookConfig.self) private var config
    @State private var food: FoodItem
    private let original: FoodItem
    private let isNew: Bool
    private let onSave: (FoodItem) -> Void
    private let onDelete: (FoodItem) -> Void

    init(food: FoodItem, isNew: Bool, onSave: @escaping (FoodItem) -> Void, onDelete: @escaping (FoodItem) -> Void) {
        _food = State(initialValue: food)
        original = food
        self.isNew = isNew
        self.onSave = onSave
        self.onDelete = onDelete
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Spacer()
                        Text(food.type.cookedEmoji).font(.system(size: 64))
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                }

                Section("Food") {
                    Picker("Type", selection: $food.type) {
                        ForEach(FoodType.allCases) { Text("\($0.emoji) \($0.name)").tag($0) }
                    }
                    TextField("Label (optional)", text: $food.label)
                    Stepper(value: $food.weightLb, in: 0.5...30, step: 0.5) {
                        LabeledContent("Weight",
                                       value: "\(food.weightLb.formatted(.number.precision(.fractionLength(0...1)))) lb")
                    }
                }

                Section("Rack") {
                    Picker("Rack", selection: $food.rack) {
                        ForEach(1...4, id: \.self) { Text("\($0)").tag($0) }
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    ForEach($food.probes) { $probe in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Picker("Jack", selection: $probe.number) {
                                    ForEach(1...4, id: \.self) { Text(jackLabel($0, for: probe)).tag($0) }
                                }
                                .labelsHidden()
                                .fixedSize()
                                TextField("Spot", text: $probe.spot)
                                Menu {
                                    ForEach(food.type.probeSpots, id: \.name) { spot in
                                        Button("\(spot.name) · \(spot.targetF.degrees)F") {
                                            probe.spot = spot.name
                                            probe.targetF = spot.targetF
                                        }
                                    }
                                } label: {
                                    Image(systemName: "list.bullet.circle")
                                }
                                .accessibilityLabel("Suggested spots")
                            }
                            Stepper(value: $probe.targetF, in: 100...210, step: 1) {
                                LabeledContent("Done at", value: "\(probe.targetF.degrees)F")
                            }
                        }
                    }
                    .onDelete { food.probes.remove(atOffsets: $0) }
                    if food.probes.count < 4 {
                        Button("Add probe", systemImage: "plus") {
                            food.probes.append(food.newProbe(number: nextJack))
                        }
                    }
                } header: {
                    Text("Probes")
                } footer: {
                    Text(food.probes.count > 1
                         ? "Done when every probe reaches its own target. \(food.type.doneNote)"
                         : food.type.doneNote)
                }

                Section("Alarms") {
                    Toggle("Alarm when done", isOn: $food.doneAlarm)
                    Toggle("Alarm when close", isOn: $food.nearAlarm)
                    if food.nearAlarm {
                        Stepper(value: $food.nearOffsetF, in: 2...30, step: 1) {
                            LabeledContent("Warn", value: "\(food.nearOffsetF.degrees) before")
                        }
                    }
                }

                if !isNew {
                    Section {
                        Button("Remove from smoker", role: .destructive) {
                            onDelete(food)
                            dismiss()
                        }
                    }
                }
            }
            .onChange(of: food.type) { _, type in
                food.targetF = type.doneTempF
                let spots = type.probeSpots
                for i in food.probes.indices {
                    food.probes[i].spot = i < spots.count ? spots[i].name : ""
                    food.probes[i].targetF = i < spots.count ? spots[i].targetF : type.doneTempF
                }
            }
            .navigationTitle(isNew ? "Add food" : "Edit food")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        var saved = food
                        // One jack per probe: drop repeats within this food.
                        var seen = Set<Int>()
                        saved.probes = saved.probes.filter { seen.insert($0.number).inserted }
                        // Re-arm alarms for probes whose target or jack changed.
                        for i in saved.probes.indices {
                            let before = original.probes.first { $0.id == saved.probes[i].id }
                            if before?.targetF != saved.probes[i].targetF || before?.number != saved.probes[i].number
                                || saved.nearOffsetF != original.nearOffsetF {
                                saved.probes[i].nearFired = false
                                saved.probes[i].doneFired = false
                            }
                        }
                        onSave(saved)
                        dismiss()
                    }
                }
            }
        }
    }

    /// First jack free everywhere, else first not already in this food.
    private var nextJack: Int {
        let mine = Set(food.probes.map(\.number))
        let others = Set(config.foods.filter { $0.id != food.id }.flatMap { $0.probes.map(\.number) })
        return (1...4).first { !mine.contains($0) && !others.contains($0) }
            ?? (1...4).first { !mine.contains($0) } ?? 1
    }

    private func jackLabel(_ number: Int, for probe: FoodProbe) -> String {
        if let mine = food.probes.first(where: { $0.number == number && $0.id != probe.id }) {
            return "Probe \(number) (\(mine.name))"
        }
        if let other = config.foods.first(where: { $0.id != food.id && $0.probes.contains { $0.number == number } }) {
            return "Probe \(number) (in \(other.title))"
        }
        return "Probe \(number)"
    }
}
