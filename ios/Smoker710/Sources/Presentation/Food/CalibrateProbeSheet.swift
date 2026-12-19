import SwiftUI

/// Calibrates one probe at a time against a trusted thermometer: pick the probe, put it and
/// the thermometer in the same water, wait for Steady, dial in the thermometer, Calibrate. Each tap
/// saves a reference point for that probe only; its own curve is then fitted (least squares
/// on r0 and Beta once its points span 50 °F, otherwise a level shift) and sent to the
/// smoker. Cold water plus hot water is enough; more points refine it.
struct CalibrateProbeSheet: View {
    @Environment(SmokerModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    /// Whole degrees and tenths of the thermometer's reading, from the wheels.
    @State private var wholeF = 200
    @State private var tenthF = 0
    /// The probe being calibrated.
    @State private var number = 1
    @State private var sending = false
    @State private var failure: String?
    @State private var saved: String?
    @State private var points: [Int: [CalibrationPoint]] = [:]
    /// Recent live readings per probe, to tell when each has stopped moving.
    @State private var recent: [Int: [(at: Date, f: Double)]] = [:]

    private var thermometerF: Double { Double(wholeF) + Double(tenthF) / 10 }
    /// Jacks with a probe in them, in order.
    private var plugged: [Int] { (1...4).filter { model.probes[$0] != nil } }
    private var shownF: Double? { model.probes[number] }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if model.probeCal == nil {
                        Label("The smoker's firmware doesn't support probe calibration yet. Flash the update, then try again.",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }

                    probeReadings

                    VStack(spacing: 0) {
                        Text("Thermometer reads")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 0) {
                            Picker("Degrees", selection: $wholeF) {
                                ForEach(32...250, id: \.self) { Text("\($0)").tag($0) }
                            }
                            .pickerStyle(.wheel)
                            .frame(width: 100)
                            Picker("Tenths", selection: $tenthF) {
                                ForEach(0...9, id: \.self) { Text(".\($0)").tag($0) }
                            }
                            .pickerStyle(.wheel)
                            .frame(width: 70)
                            Text("°F").font(.title3).foregroundStyle(.secondary)
                        }
                        .monospacedDigit()
                    }

                    if let saved {
                        Label(saved, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    if let failure {
                        Label(failure, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                    }

                    Button {
                        Task { await calibrate() }
                    } label: {
                        Group {
                            if sending { ProgressView() } else { Text("Calibrate P\(number)") }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!canCalibrate || sending)

                    pointsList

                    Text("Pick the probe, put it and the thermometer in the same water. When it says Steady, dial in the thermometer and tap Calibrate. Do it in cold water and in hot water (about 200 °F); more temperatures in between make it better.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding()
            }
            .navigationTitle("Calibrate Probes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onChange(of: model.probes) { track() }
            .onChange(of: number) {
                saved = nil
                failure = nil
                presetWheels()
            }
            .onAppear {
                number = plugged.first ?? 1
                track()
                loadPoints()
                presetWheels()
            }
        }
    }

    // MARK: Live readings

    private var probeReadings: some View {
        VStack(spacing: 10) {
            Picker("Probe", selection: $number) {
                ForEach(1...4, id: \.self) { n in
                    Text(model.probes[n].map { "P\(n) \($0.degrees)" } ?? "P\(n)").tag(n)
                }
            }
            .pickerStyle(.segmented)
            Text("P\(number) reads")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(shownF.map { $0.formatted(.number.precision(.fractionLength(1))) + "°F" } ?? "Not plugged in")
                .font(.system(size: 48, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
            if model.probes[number] != nil {
                Label(isSteady(number) ? "Steady" : "Still changing, wait", systemImage: isSteady(number) ? "checkmark.circle.fill" : "hourglass")
                    .font(.footnote)
                    .foregroundStyle(isSteady(number) ? .green : .orange)
            }
        }
    }

    /// Steady once a probe has moved less than 0.5 °F over the last 30 s. Probes take a minute
    /// or more to catch up with a fast thermometer after moving between waters.
    private func isSteady(_ n: Int) -> Bool {
        guard let samples = recent[n], let first = samples.first, let last = samples.last,
              last.at.timeIntervalSince(first.at) >= 20 else { return false }
        let fs = samples.map(\.f)
        return fs.max()! - fs.min()! < 0.5
    }

    private func track() {
        let now = Date()
        for n in 1...4 {
            guard let f = model.probes[n] else { recent[n] = nil; continue }
            recent[n] = (recent[n] ?? []).filter { now.timeIntervalSince($0.at) <= 30 } + [(now, f)]
        }
    }

    /// Starts the wheels near the probes so only a few degrees of scrolling are needed.
    private func presetWheels() {
        guard let f = model.probes[number], (32...250).contains(f) else { return }
        let tenths = Int((f * 10).rounded())
        wholeF = tenths / 10
        tenthF = tenths % 10
    }

    // MARK: Reference points

    private func loadPoints() {
        for n in 1...4 { points[n] = CalibrationPoints.load(n) }
    }

    /// Each probe's saved points and how far its current calibration reads from each.
    private var pointsList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Reference points").font(.subheadline.weight(.semibold))
                Spacer()
                if !(points[number] ?? []).isEmpty {
                    Button("Clear P\(number)", role: .destructive) {
                        CalibrationPoints.save([], for: number)
                        loadPoints()
                        saved = nil
                    }
                    .font(.subheadline)
                }
            }
            let withPoints = [number].filter { !(points[$0] ?? []).isEmpty }
            if withPoints.isEmpty {
                Text("None yet.").font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(withPoints, id: \.self) { n in
                VStack(alignment: .leading, spacing: 2) {
                    Text("P\(n)").font(.footnote.weight(.semibold))
                    ForEach((points[n] ?? []).sorted { $0.trueF < $1.trueF }) { point in
                        HStack {
                            Text(point.trueF.formatted(.number.precision(.fractionLength(1))) + "°F")
                            Spacer()
                            if let cal = model.probeCal?[n] {
                                let error = cal.readingF(ohms: point.ohms) - point.trueF
                                Text("reads " + error.formatted(.number.precision(.fractionLength(1)).sign(strategy: .always())) + "°")
                                    .foregroundStyle(abs(error) < 1 ? Color.secondary : Color.orange)
                            }
                        }
                        .font(.footnote)
                        .monospacedDigit()
                    }
                }
            }
        }
        .padding(12)
        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: Calibrate

    private var canCalibrate: Bool {
        shownF != nil && model.probeCal?[number] != nil
    }

    private func calibrate() async {
        guard let shownF, let current = model.probeCal?[number] else { return }
        let n = number
        failure = nil
        saved = nil
        let point = CalibrationPoint(ohms: current.resistance(atF: shownF), trueF: thermometerF)
        let updated = CalibrationPoints.adding(point, to: points[n] ?? [])
        let fitted = ProbeCalibration.fit(updated) ?? current.corrected(shownF: shownF, trueF: thermometerF)
        guard (2000...6000).contains(fitted.beta), fitted.r0 > 0 else {
            failure = "P\(n) read \(shownF.formatted(.number.precision(.fractionLength(1))))°F, which doesn't fit its other points. Was it in the water and steady?"
            return
        }
        sending = true
        do {
            try await model.send(.setProbeCal(probe: n, fitted))
            CalibrationPoints.save(updated, for: n)
            points[n] = updated
            saved = "Saved \(thermometerF.formatted(.number.precision(.fractionLength(1))))°F for P\(n)."
        } catch {
            failure = error.localizedDescription
        }
        sending = false
    }
}
