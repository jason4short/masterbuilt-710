import SwiftUI

/// Corrects a probe against a trusted thermometer: put both tips together, enter what
/// the thermometer says, and the smoker's calibration is adjusted so this probe would
/// have read that. Keeps Beta, so one reading fixes the level; a second reading far
/// from the first (ice water vs. a hot cook) is what would pin the slope.
struct CalibrateProbeSheet: View {
    @Environment(SmokerModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let number: Int

    @State private var thermometerF: Double?
    @State private var allProbes = true
    @State private var sending = false
    @State private var failure: String?
    /// The probe's reading when the sheet opened, so the math uses what was compared.
    @State private var shownF: Double?

    var body: some View {
        NavigationStack {
            Form {
                if model.probeCal?[number] == nil {
                    Section {
                        Label("The smoker's firmware doesn't support probe calibration yet. Flash the update, then try again.",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
                Section {
                    LabeledContent("P\(number) reads", value: shownF?.degrees ?? "--")
                        .monospacedDigit()
                    HStack {
                        Text("Thermometer reads")
                        Spacer()
                        TextField("°F", value: $thermometerF, format: .number.precision(.fractionLength(0...1)))
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 90)
                        Text("°F").foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("Hold the thermometer tip right next to the probe tip, away from bone, and wait for it to settle.")
                }
                Section {
                    Toggle("Apply to all four probes", isOn: $allProbes)
                } footer: {
                    Text("Probes of the same model share a curve. Turn this off if one probe is different.")
                }
                if let failure {
                    Section { Label(failure, systemImage: "xmark.octagon.fill").foregroundStyle(.red) }
                }
            }
            .navigationTitle("Calibrate P\(number)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if sending {
                        ProgressView()
                    } else {
                        Button("Calibrate") { Task { await calibrate() } }
                            .disabled(!canCalibrate)
                    }
                }
            }
            .onAppear { shownF = model.probes[number] }
        }
    }

    private var canCalibrate: Bool {
        guard let shownF, let thermometerF, model.probeCal?[number] != nil else { return false }
        return (32...250).contains(thermometerF) && abs(thermometerF - shownF) >= 0.5
    }

    private func calibrate() async {
        guard let shownF, let thermometerF, let current = model.probeCal?[number] else { return }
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
