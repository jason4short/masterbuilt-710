import SwiftUI

/// Corrects a probe against a trusted thermometer: put both tips together, dial in what
/// the thermometer says, and the smoker's calibration is adjusted so this probe would
/// have read that. Keeps Beta, so one reading fixes the level; a second reading far
/// from the first (ice water vs. a hot cook) is what would pin the slope.
struct CalibrateProbeSheet: View {
    @Environment(SmokerModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var number: Int
    /// Whole degrees and tenths of the thermometer's reading, from the wheels.
    @State private var wholeF = 200
    @State private var tenthF = 0
    /// The probe reading frozen with Hold, so it matches the moment the thermometer was read;
    /// nil follows the live reading.
    @State private var heldF: Double?
    @State private var allProbes = true
    @State private var sending = false
    @State private var failure: String?

    init(number: Int) { _number = State(initialValue: number) }

    private var liveF: Double? { model.probes[number] }
    private var shownF: Double? { heldF ?? liveF }
    private var thermometerF: Double { Double(wholeF) + Double(tenthF) / 10 }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Picker("Probe", selection: $number) {
                    ForEach(1...4, id: \.self) { Text("P\($0)").tag($0) }
                }
                .pickerStyle(.segmented)

                if model.probeCal?[number] == nil {
                    Label("The smoker's firmware doesn't support probe calibration yet. Flash the update, then try again.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }

                VStack(spacing: 4) {
                    Text(heldF == nil ? "P\(number) reads" : "P\(number) held at")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(shownF.map { $0.formatted(.number.precision(.fractionLength(1))) + "°F" } ?? "--")
                        .font(.system(size: 48, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Button(heldF == nil ? "Hold" : "Release", systemImage: heldF == nil ? "pause.fill" : "play.fill") {
                        heldF = heldF == nil ? liveF : nil
                    }
                    .buttonStyle(.bordered)
                    .disabled(liveF == nil && heldF == nil)
                }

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

                Toggle("Apply to all four probes", isOn: $allProbes)

                if let failure {
                    Label(failure, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                }

                Button {
                    Task { await calibrate() }
                } label: {
                    Group {
                        if sending { ProgressView() } else { Text("Calibrate") }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!canCalibrate || sending)

                Text("Hold the thermometer tip right next to the probe tip. Tap Hold when you read the thermometer, then dial in its reading.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding()
            .navigationTitle("Calibrate Probe")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear(perform: presetWheels)
            .onChange(of: number) {
                heldF = nil
                presetWheels()
            }
        }
    }

    /// Starts the wheels at the probe's reading so only a few degrees of scrolling are needed.
    private func presetWheels() {
        guard let liveF, (32...250).contains(liveF) else { return }
        let tenths = Int((liveF * 10).rounded())
        wholeF = tenths / 10
        tenthF = tenths % 10
    }

    private var canCalibrate: Bool {
        guard let shownF, model.probeCal?[number] != nil else { return false }
        return (32...250).contains(shownF) && abs(thermometerF - shownF) >= 0.1
    }

    private func calibrate() async {
        guard let shownF, let current = model.probeCal?[number] else { return }
        let corrected = current.corrected(shownF: shownF, trueF: thermometerF)
        sending = true
        failure = nil
        do {
            try await model.send(.setProbeCal(probe: allProbes ? nil : number, corrected))
            dismiss()
        } catch {
            failure = error.localizedDescription
        }
        sending = false
    }
}
