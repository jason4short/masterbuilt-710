import SwiftUI

struct ControlView: View {
    @Environment(CookConfig.self) private var config
    @State private var editingPreset: Preset?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    StatusStrip()
                    TemperatureCard(editingPreset: $editingPreset)
                    CookTimerCard()
                    TempChartCard()
                    if config.alarms.smokeTrayEnabled { SmokeTrayCard() }
                }
                .padding(.horizontal)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Smoker")
            .sheet(item: $editingPreset) { preset in
                PresetEditor(preset: preset) { updated in
                    if let i = config.presets.firstIndex(where: { $0.id == updated.id }) {
                        config.presets[i] = updated
                    }
                }
            }
        }
    }
}

private struct StatusStrip: View {
    @Environment(SmokerModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                StatusPill(status: model.status)
                if model.doorOpen {
                    Label("Door open", systemImage: "door.left.hand.open")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.orange)
                }
                Spacer()
                PowerButton()
            }
            if !model.faults.isEmpty {
                Label(faultText(model.faults), systemImage: "flame.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.red, in: .rect(cornerRadius: 10))
                    .accessibilityAddTraits(.isHeader)
            }
            if let issue = model.commandIssue {
                Label(issue, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .transition(.opacity)
            }
        }
        .animation(.default, value: model.commandIssue)
        .animation(.default, value: model.faults)
    }

    private func faultText(_ faults: [String]) -> String {
        let names = faults.map { fault in
            switch fault {
            case "overTemp": "over-temperature"
            case "sensorLost": "chamber sensor lost"
            case "noTempRise": "heating but no temperature rise"
            default: fault
            }
        }
        return "Heater shut off: \(names.joined(separator: ", ")). Turn the smoker off and on to reset."
    }
}

private struct PowerButton: View {
    @Environment(SmokerModel.self) private var model

    var body: some View {
        Button {
            model.perform(.setPower(!model.powerOn))
        } label: {
            Image(systemName: "power")
                .font(.title3.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background {
                    if model.powerOn { Circle().fill(Theme.ember) } else { Circle().fill(Color.gray.opacity(0.5)) }
                }
                .shadow(color: model.powerOn ? .orange.opacity(0.5) : .clear, radius: 8)
        }
        .sensoryFeedback(.impact, trigger: model.powerOn)
        .accessibilityLabel(model.powerOn ? "Turn smoker off" : "Turn smoker on")
    }
}

/// The hero: a 270° gauge with the oven temperature as the arc, the target as a tick,
/// and the target number big in the middle.
private struct TemperatureCard: View {
    @Environment(SmokerModel.self) private var model
    @State private var pending: Double?
    @State private var sendState = SendState.idle
    @State private var sendTask: Task<Void, Never>?
    @State private var editingTarget = false
    @Binding var editingPreset: Preset?

    private enum SendState: Equatable {
        case idle, sending, confirmed, failed
    }

    private var shownTarget: Double? { pending ?? model.targetF }

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                TemperatureGauge(chamberF: model.chamberF, targetF: model.powerOn ? shownTarget : nil,
                                 heating: model.isHeating)
                VStack(spacing: 2) {
                    HStack(spacing: 4) {
                        if model.isHeating {
                            Image(systemName: "flame.fill")
                                .foregroundStyle(Theme.ember)
                                .symbolEffect(.pulse, options: .repeating)
                        }
                        Text("Oven \(model.chamberF?.degrees ?? "--")")
                    }
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                    Text(model.powerOn || pending != nil ? (shownTarget?.degrees ?? "--") : "Off")
                        .font(.system(size: 84, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText(value: shownTarget ?? 0))
                        .animation(.snappy, value: shownTarget)
                        .foregroundStyle(pending == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(Theme.ember))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .contentShape(Rectangle())
                        .onTapGesture { editingTarget = true }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityHint("Opens a picker to set the target temperature")

                    Text(statusLine)
                        .eyebrow()
                        .foregroundStyle(sendState == .failed ? Color.orange : .secondary)
                }
                .padding(.horizontal, 60)
            }
            .frame(height: 270)

            Divider()
            PresetRow(editing: $editingPreset)
        }
        .padding(.vertical, 8)
        .card()
        .sheet(isPresented: $editingTarget) {
            TargetPicker(initial: shownTarget ?? 225) { commit($0, after: .zero) }
                .presentationDetents([.height(360)])
        }
        .background {
            if model.isHeating {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(RadialGradient(colors: [.orange.opacity(0.22), .clear], center: .center, startRadius: 20, endRadius: 220))
                    .allowsHitTesting(false)
            }
        }
    }

    private var statusLine: String {
        switch sendState {
        case .idle: "Target · tap to change"
        case .sending: "Sending…"
        case .confirmed: "Target set"
        case .failed: "Not confirmed"
        }
    }

    /// Shows `value` right away, sends it after `delay`, then waits for the smoker's ack.
    private func commit(_ value: Double, after delay: Duration) {
        pending = value
        sendState = .idle
        sendTask?.cancel()
        sendTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let value = pending else { return }
            sendState = .sending
            do {
                try await model.setTargetPoweringOn(value)
                sendState = .confirmed
            } catch {
                sendState = .failed
                model.show(issue: error.localizedDescription)
            }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            pending = nil
            sendState = .idle
        }
    }
}

/// Tap the big target number: a wheel from 100 to 275 °F in 1° steps.
private struct TargetPicker: View {
    @Environment(\.dismiss) private var dismiss
    @State private var value: Int
    let onSet: (Double) -> Void

    init(initial: Double, onSet: @escaping (Double) -> Void) {
        _value = State(initialValue: min(max(Int(initial.rounded()), 100), 275))
        self.onSet = onSet
    }

    var body: some View {
        NavigationStack {
            Picker("Target", selection: $value) {
                ForEach(100...275, id: \.self) { Text("\($0)°F").tag($0) }
            }
            .pickerStyle(.wheel)
            .font(.title2.weight(.semibold))
            .navigationTitle("Target temperature")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Set") {
                        onSet(Double(value))
                        dismiss()
                    }
                }
            }
        }
    }
}

struct TemperatureGauge: View {
    let chamberF: Double?
    let targetF: Double?
    let heating: Bool

    private static let range = 50.0...300.0
    private static let sweep = 0.75 // of a full circle
    private static let startDegrees = 135.0
    private let lineWidth: CGFloat = 18

    private func fraction(_ f: Double) -> Double {
        (min(max(f, Self.range.lowerBound), Self.range.upperBound) - Self.range.lowerBound)
            / (Self.range.upperBound - Self.range.lowerBound)
    }

    var body: some View {
        GeometryReader { geometry in
            let size = min(geometry.size.width, geometry.size.height)
            let radius = (size - lineWidth) / 2
            ZStack {
                Circle()
                    .trim(from: 0, to: Self.sweep)
                    .stroke(Color(.tertiarySystemFill), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(Self.startDegrees))

                if let chamberF {
                    Circle()
                        .trim(from: 0, to: Self.sweep * fraction(chamberF))
                        .stroke(AngularGradient(colors: Theme.emberColors, center: .center,
                                                startAngle: .degrees(0), endAngle: .degrees(360 * Self.sweep)),
                                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                        .rotationEffect(.degrees(Self.startDegrees))
                        .shadow(color: heating ? .orange.opacity(0.6) : .clear, radius: 10)
                        .animation(.smooth(duration: 0.8), value: chamberF)
                }

                if let targetF {
                    Capsule()
                        .fill(Color.primary)
                        .frame(width: 6, height: lineWidth + 14)
                        .offset(y: -radius)
                        .rotationEffect(.degrees(Self.startDegrees + 360 * Self.sweep * fraction(targetF) + 90))
                        .animation(.snappy, value: targetF)
                }
            }
            .frame(width: size, height: size)
            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
        .accessibilityElement()
        .accessibilityLabel("Oven \(chamberF?.degrees ?? "unknown"), target \(targetF?.degrees ?? "off")")
    }
}

/// Preset buttons along the bottom of the temperature card; long-press one to edit it.
private struct PresetRow: View {
    @Environment(SmokerModel.self) private var model
    @Environment(CookConfig.self) private var config
    @Binding var editing: Preset?

    var body: some View {
        HStack(spacing: 10) {
            ForEach(config.presets) { preset in
                let active = model.powerOn && model.targetF == preset.targetF
                Button {
                    model.performSetTargetPoweringOn(preset.targetF)
                } label: {
                    VStack(spacing: 4) {
                        Text(preset.emoji)
                            .font(.system(size: 28))
                            .frame(width: 52, height: 52)
                            .background {
                                if active { Circle().fill(Theme.ember) } else { Circle().fill(Color(.tertiarySystemFill)) }
                            }
                        Text(preset.name)
                            .font(.footnote.weight(.semibold))
                            .lineLimit(1)
                        Text(preset.targetF.degrees)
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(active ? Color.orange : .secondary)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.selection, trigger: active)
                .contextMenu {
                    Button("Edit", systemImage: "pencil") { editing = preset }
                }
            }
        }
    }
}

/// Count-up cook timer. Starts by itself when the smoker is switched on.
private struct CookTimerCard: View {
    @Environment(CookConfig.self) private var config

    var body: some View {
        let timer = config.cookTimer
        HStack(spacing: 14) {
            Image(systemName: "timer")
                .font(.title2)
                .foregroundStyle(timer.isRunning ? Color.orange : .secondary)
                .frame(width: 44, height: 44)
                .background(Color(.tertiarySystemFill), in: Circle())
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(formatClock(timer.elapsed(at: context.date)))
                    .font(.title2.weight(.semibold))
                    .monospacedDigit()
            }
            Spacer()
            Button("Reset") { config.cookTimer.reset() }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .disabled(!timer.isRunning && timer.accumulated == 0)
            Button(timer.isRunning ? "Stop" : "Start") {
                if timer.isRunning { config.cookTimer.stop() } else { config.cookTimer.start() }
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .sensoryFeedback(.impact, trigger: timer.isRunning)
        }
        .card()
    }
}

private struct SmokeTrayCard: View {
    @Environment(CookConfig.self) private var config
    @Environment(AlarmEngine.self) private var alarms

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let remaining = config.smokeTrayRefilledAt.map {
                $0.addingTimeInterval(config.alarms.smokeTrayMinutes * 60).timeIntervalSince(context.date)
            }
            HStack(spacing: 14) {
                Image(systemName: "smoke.fill")
                    .font(.title2)
                    .foregroundStyle((remaining ?? 1) <= 0 ? Color.orange : .secondary)
                    .frame(width: 44, height: 44)
                    .background(Color(.tertiarySystemFill), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("Wood chips").font(.headline)
                    Group {
                        if let remaining {
                            Text(remaining <= 0 ? "Refill now" : "Refill in \(formatDuration(remaining))")
                                .foregroundStyle(remaining <= 0 ? Color.orange : .secondary)
                        } else {
                            Text("Timer not started").foregroundStyle(.secondary)
                        }
                    }
                    .font(.subheadline)
                }
                Spacer()
                Button(config.smokeTrayRefilledAt == nil ? "Start" : "Refilled") {
                    alarms.refilledSmokeTray()
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
            }
        }
        .card()
    }
}

struct PresetEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var preset: Preset
    private let onSave: (Preset) -> Void

    init(preset: Preset, onSave: @escaping (Preset) -> Void) {
        _preset = State(initialValue: preset)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Name", text: $preset.name)
                }
                Section("Icon") {
                    EmojiPicker(selection: $preset.emoji)
                }
                Section("Target") {
                    Stepper(value: $preset.targetF, in: 100...275, step: 5) {
                        Text("\(preset.targetF.degrees)F").font(.title3).monospacedDigit()
                    }
                }
            }
            .navigationTitle("Edit preset")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(preset)
                        dismiss()
                    }
                }
            }
        }
    }
}
