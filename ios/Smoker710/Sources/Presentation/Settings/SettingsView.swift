import SwiftUI

struct SettingsView: View {
    @Environment(CookConfig.self) private var config
    @Environment(SmokerModel.self) private var model
    @Environment(AlarmEngine.self) private var alarms
    @State private var provisioner = BLEProvisioner()
    @State private var brokerProvisioner = BLEProvisioner()
    @State private var haDiscovery = HomeAssistantDiscovery()
    @State private var calibrating = false

    var body: some View {
        @Bindable var config = config
        NavigationStack {
            Form {
                Section {
                    Picker("Source", selection: $config.connectionMode) {
                        Text("Demo").tag(ConnectionMode.demo)
                        Text("Direct").tag(ConnectionMode.direct)
                        Text("MQTT").tag(ConnectionMode.mqtt)
                    }
                    .pickerStyle(.segmented)
                    LabeledContent("Status") { StatusPill(status: model.status) }
                    if config.connectionMode == .direct {
                        TextField("Smoker address", text: $config.directHost)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                    Button("Reconnect") { model.connect(config: config) }
                } header: {
                    Text("Connection")
                } footer: {
                    switch config.connectionMode {
                    case .demo: Text("Demo runs a simulated smoker on the phone.")
                    case .direct: Text("Talks straight to the smoker on your home Wi-Fi, no laptop or broker needed. Use freefall710.local or its IP address. Alerts need the app open; the broker's watcher covers it when closed.")
                    case .mqtt: Text("Through the MQTT broker set below (a Raspberry Pi or Home Assistant).")
                    }
                }

                Section {
                    TextField("Broker host (e.g. homeassistant.local)", text: $config.broker.host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Button {
                        haDiscovery.search()
                    } label: {
                        if haDiscovery.isSearching {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("Looking for Home Assistant…")
                            }
                        } else {
                            Label("Find Home Assistant on network", systemImage: "bonjour")
                        }
                    }
                    .disabled(haDiscovery.isSearching)
                    switch haDiscovery.phase {
                    case .done(let matches):
                        ForEach(matches) { match in
                            Button {
                                config.broker.host = match.host
                                config.homeAssistantURL = match.webPort == 80 ? "" : "http://\(match.host):\(match.webPort)"
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(match.name).foregroundStyle(.primary)
                                        Text(match.ip.map { $0 == match.host ? $0 : "\(match.host) (\($0))" } ?? match.host)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if config.broker.host == match.host {
                                        Image(systemName: "checkmark").foregroundStyle(.green)
                                    }
                                }
                            }
                        }
                    case .failed(let message):
                        Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    default:
                        EmptyView()
                    }
                    LabeledContent("Port") {
                        TextField("1883", value: $config.broker.port, format: .number.grouping(.never))
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                    }
                    TextField("Username (optional)", text: $config.broker.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    RevealableSecureField(title: "Password (optional)", text: $config.brokerPassword)
                    TextField("Topic root", text: $config.broker.topicRoot)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button {
                        brokerProvisioner.sendBroker(host: config.broker.host, port: config.broker.port,
                                                     username: config.broker.username,
                                                     password: config.brokerPassword,
                                                     smokerHost: config.directHost)
                    } label: {
                        if case .working(let step) = brokerProvisioner.phase {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text(step)
                            }
                        } else {
                            Text("Send broker to smoker")
                        }
                    }
                    .disabled(brokerProvisioner.isBusy || config.broker.host.isEmpty)
                    switch brokerProvisioner.phase {
                    case .done(let message):
                        Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .failed(let message):
                        Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    default:
                        EmptyView()
                    }
                } header: {
                    Text("Home Assistant / MQTT broker")
                } footer: {
                    Text("The broker the smoker publishes to and the app uses in MQTT mode. Accepts an IPv4 address or a .local name like homeassistant.local (resolved over mDNS by the smoker). Sending it to the smoker needs the Connect hold first (HOLD → TO → PAIR).")
                }

                Section {
                    TextField(config.broker.host.isEmpty ? "http://homeassistant.local" : "Same as broker (\(config.broker.host))",
                              text: $config.homeAssistantURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    RevealableSecureField(title: "Long-lived access token", text: $config.homeAssistantToken)
                    Button("Load cook history") { model.connect(config: config) }
                        .disabled(config.homeAssistantHistory == nil)
                    if let status = model.historyStatus {
                        Text(status)
                            .font(.footnote)
                            .foregroundStyle(status.hasPrefix("Failed") ? Color.orange : .secondary)
                    }
                } header: {
                    Text("Home Assistant history")
                } footer: {
                    Text("When the app connects it loads the current cook from Home Assistant, so the chart starts at power-on. Make a token in Home Assistant under your profile → Security → Long-lived access tokens. Stored in the Keychain.")
                }

                Section {
                    TextField("Network name (SSID)", text: $config.wifiSSID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    RevealableSecureField(title: "Password", text: $config.wifiPassword)
                    Button {
                        provisioner.send(ssid: config.wifiSSID, password: config.wifiPassword)
                    } label: {
                        if case .working(let step) = provisioner.phase {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text(step)
                            }
                        } else {
                            Text("Send to smoker over Bluetooth")
                        }
                    }
                    .disabled(provisioner.isBusy || config.wifiSSID.isEmpty)
                    switch provisioner.phase {
                    case .done(let message):
                        Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .failed(let message):
                        Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    default:
                        EmptyView()
                    }
                } header: {
                    Text("Smoker Wi-Fi")
                } footer: {
                    Text("Hold Connect (the Down key) on the smoker for 3 seconds first (HOLD → TO → PAIR); it accepts new settings for 5 minutes after that. The password is stored in the Keychain and sent only over Bluetooth.")
                }

                Section {
                    Button("Calibrate Probes") { calibrating = true }
                } header: {
                    Text("Probes")
                } footer: {
                    Text("Correct the food probes against a trusted thermometer.")
                }

                Section {
                    if config.connectionMode == .demo {
                        Picker("Controller", selection: $config.pid.mode) {
                            Text("PID").tag(ControllerMode.pid)
                            Text("On/off (stock)").tag(ControllerMode.onOff)
                        }
                    }
                    if config.pid.mode == .pid || config.connectionMode != .demo {
                        gainRow("Kp", unit: "%/°F", value: $config.pid.kp)
                        gainRow("Ki", unit: "%/°F·min", value: $config.pid.ki)
                        gainRow("Kd", unit: "%·min/°F", value: $config.pid.kd)
                        Stepper(value: $config.pid.windowS, in: 60...480, step: 30) {
                            LabeledContent("Window", value: "\(Int(config.pid.windowS)) s")
                        }
                    }
                    if config.connectionMode == .demo {
                        Stepper(value: $config.pid.minSwitchS, in: 5...120, step: 5) {
                            LabeledContent("Minimum relay switch", value: "\(Int(config.pid.minSwitchS)) s")
                        }
                    }
                    if config.pid != PIDSettings() {
                        Button("Reset to tuned defaults") { config.pid = PIDSettings() }
                    }
                    if config.connectionMode != .demo {
                        Button("Send to smoker") { model.perform(.setPID(config.pid)) }
                    }
                } header: {
                    Text("Temperature control")
                } footer: {
                    if config.connectionMode != .demo {
                        Text("FreeFall runs a PID with a 10 s minimum relay pulse. Use a 120 s window for tight holds, or 300–360 s (Smoke mode) for longer element-on pulses that keep wood chips smoking at low temps. Defaults: Kp 3, Ki 0.35, Kd 5, 120 s.")
                    } else {
                        Text("The element is on a relay, so PID output becomes time-proportioning: the relay is on for that % of each window. Demo mode uses changes right away.")
                    }
                }

                Section("Alarms") {
                    Toggle("Wood chip refill reminder", isOn: $config.alarms.smokeTrayEnabled)
                    if config.alarms.smokeTrayEnabled {
                        Stepper(value: $config.alarms.smokeTrayMinutes, in: 10...120, step: 5) {
                            LabeledContent("Every", value: "\(Int(config.alarms.smokeTrayMinutes)) min")
                        }
                    }
                    Stepper(value: $config.alarms.defaultNearOffsetF, in: 2...30, step: 1) {
                        LabeledContent("Almost-done warning", value: "\(config.alarms.defaultNearOffsetF.degrees) before")
                    }
                    Toggle("Keep warm when all food is done", isOn: $config.alarms.keepWarmEnabled)
                    if config.alarms.keepWarmEnabled {
                        Stepper(value: $config.alarms.keepWarmF, in: 140...180, step: 5) {
                            LabeledContent("Hold at", value: "\(config.alarms.keepWarmF.degrees)F")
                        }
                    }
                }

                if config.connectionMode == .demo {
                    Section("Demo") {
                        Picker("Speed", selection: $config.demo.speed) {
                            ForEach([1.0, 10, 20, 60], id: \.self) { Text("\(Int($0))×").tag($0) }
                        }
                        Stepper(value: $config.demo.ambientF, in: 0...100, step: 5) {
                            LabeledContent("Outside", value: "\(config.demo.ambientF.degrees)F")
                        }
                        Button("Open the door for 2 minutes") { model.perform(.openDoor(seconds: 120)) }
                        Button("Restart simulation", role: .destructive) { model.connect(config: config) }
                    }
                }

                Section("About") {
                    LabeledContent("Version",
                                   value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
                    LabeledContent("Topics", value: "\(config.broker.topicRoot)/#")
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Settings")
            .sheet(isPresented: $calibrating) {
                CalibrateProbeSheet(number: model.probes.keys.min() ?? 1).presentationDetents([.large])
            }
            .onChange(of: config.connectionMode) { model.connect(config: config) }
            .onChange(of: config.alarms) { alarms.rescheduleSmokeTray() }
            .onChange(of: config.broker.port) { _, port in
                let clamped = min(max(port, 1), 65535)
                if clamped != port { config.broker.port = clamped }
            }
        }
    }

    private func gainRow(_ title: String, unit: String, value: Binding<Double>) -> some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField(title, value: value, format: .number.precision(.fractionLength(0...3)))
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 80)
                Text(unit)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// A password field with an eye button to show what was typed.
private struct RevealableSecureField: View {
    let title: String
    @Binding var text: String
    @State private var revealed = false

    var body: some View {
        HStack {
            Group {
                if revealed {
                    TextField(title, text: $text)
                } else {
                    SecureField(title, text: $text)
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            Button {
                revealed.toggle()
            } label: {
                Image(systemName: revealed ? "eye.slash" : "eye")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(revealed ? "Hide password" : "Show password")
        }
    }
}
