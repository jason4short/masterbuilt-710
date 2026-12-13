import CoreBluetooth
import Foundation
import Observation

/// Sends Wi-Fi or MQTT broker settings to a FreeFall 710 over its BLE setup service
/// (firmware repo `doc/contract.md`, "BLE setup").
///
/// Flow: scan for the setup service, connect, subscribe to `status`, then write the
/// fields one at a time and 1 to `apply`, waiting for the `status` notification. The
/// smoker only accepts settings within 5 minutes of a 3-second hold of its Connect key.
///
/// `apply` uses whatever the fields hold, and the smoker keeps the network name and
/// broker host between connections while wiping the passwords. So each send blanks the
/// other group: a broker-only send must not re-apply Wi-Fi with an empty password.
@MainActor
@Observable
final class BLEProvisioner: NSObject {
    enum Phase: Equatable {
        case idle
        case working(String)
        case done(String)
        case failed(String)
    }

    private(set) var phase = Phase.idle

    var isBusy: Bool {
        if case .working = phase { return true }
        return false
    }

    static let service = CBUUID(string: "F00DF710-0000-4C6F-9E1E-6D6173746572")
    static let ssidChar = CBUUID(string: "F00DF710-0001-4C6F-9E1E-6D6173746572")
    static let passwordChar = CBUUID(string: "F00DF710-0002-4C6F-9E1E-6D6173746572")
    static let applyChar = CBUUID(string: "F00DF710-0003-4C6F-9E1E-6D6173746572")
    static let statusChar = CBUUID(string: "F00DF710-0004-4C6F-9E1E-6D6173746572")
    static let mqttHostChar = CBUUID(string: "F00DF710-0005-4C6F-9E1E-6D6173746572")
    static let mqttUserChar = CBUUID(string: "F00DF710-0006-4C6F-9E1E-6D6173746572")
    static let mqttPasswordChar = CBUUID(string: "F00DF710-0007-4C6F-9E1E-6D6173746572")

    @ObservationIgnored private var central: CBCentralManager?
    @ObservationIgnored private var peripheral: CBPeripheral?
    @ObservationIgnored private var characteristics: [CBUUID: CBCharacteristic] = [:]
    /// Field writes still to send, in order; `apply` follows the last one.
    @ObservationIgnored private var pending: [(CBUUID, Data)] = []
    @ObservationIgnored private var doneMessage = ""
    @ObservationIgnored private var timeout: Task<Void, Never>?

    /// Sends the smoker's Wi-Fi network (and leaves its broker as it is).
    func send(ssid: String, password: String) {
        guard !isBusy else { return }
        let ssidBytes = Data(ssid.utf8)
        let passwordBytes = Data(password.utf8)
        guard (1...32).contains(ssidBytes.count) else {
            phase = .failed("The network name must be 1 to 32 bytes.")
            return
        }
        guard passwordBytes.count <= 64 else {
            phase = .failed("The password must be 64 bytes or fewer.")
            return
        }
        start(writes: [
            (Self.mqttHostChar, Data()),
            (Self.ssidChar, ssidBytes),
            (Self.passwordChar, passwordBytes),
        ], done: "Sent. The smoker is joining the network.")
    }

    /// Points the smoker at an MQTT broker (Home Assistant, a Raspberry Pi, ...) and
    /// leaves its Wi-Fi as it is. Accepts an IPv4 address or a `.local` mDNS name.
    func sendBroker(host: String, port: Int, username: String, password: String) {
        guard !isBusy else { return }
        let host = host.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard Self.isValidBrokerHost(host) else {
            phase = .failed("Enter an IPv4 address or a .local name like homeassistant.local.")
            return
        }
        guard (1...65535).contains(port) else {
            phase = .failed("The port must be 1 to 65535.")
            return
        }
        let hostBytes = Data("\(host):\(port)".utf8)
        let userBytes = Data(username.utf8)
        let passwordBytes = Data(password.utf8)
        guard hostBytes.count <= 64 else {
            phase = .failed("The broker host is too long (max 64 bytes with port).")
            return
        }
        guard userBytes.count <= 32, passwordBytes.count <= 64 else {
            phase = .failed("The username must be 32 bytes or fewer and the password 64.")
            return
        }
        start(writes: [
            (Self.ssidChar, Data()),
            (Self.mqttHostChar, hostBytes),
            (Self.mqttUserChar, userBytes),
            (Self.mqttPasswordChar, passwordBytes),
        ], done: "Sent. The smoker will connect to \(host).")
    }

    private static func isValidBrokerHost(_ host: String) -> Bool {
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        if octets.count == 4, octets.allSatisfy({ UInt8($0) != nil }) { return true }
        let lower = host.lowercased()
        guard lower.hasSuffix(".local"), lower.count > ".local".count, lower.count <= 64 else { return false }
        let prefix = lower.dropLast(".local".count)
        return prefix.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    /// Points the smoker at a broker over the home network first (`POST /api/broker`,
    /// same Connect-hold rule as BLE), falling back to Bluetooth only if the smoker
    /// can't be reached that way.
    func sendBroker(host: String, port: Int, username: String, password: String, smokerHost: String) {
        guard !isBusy else { return }
        var trimmed = smokerHost.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["http://", "https://"] where trimmed.lowercased().hasPrefix(prefix) {
            trimmed = String(trimmed.dropFirst(prefix.count))
        }
        trimmed = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty, let url = URL(string: "http://\(trimmed)/api/broker") else {
            sendBroker(host: host, port: port, username: username, password: password)
            return
        }
        phase = .working("Sending to the smoker over Wi-Fi…")
        Task { [weak self] in
            var request = URLRequest(url: url, timeoutInterval: 5)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: [
                "host": host.trimmingCharacters(in: .whitespaces), "port": port,
                "user": username, "password": password,
            ])
            let result = try? await URLSession.shared.data(for: request)
            guard let self else { return }
            guard let (data, response) = result, let http = response as? HTTPURLResponse else {
                // Not reachable on the network: try Bluetooth.
                self.phase = .idle
                self.sendBroker(host: host, port: port, username: username, password: password)
                return
            }
            let text = String(decoding: data, as: UTF8.self)
            switch http.statusCode {
            case 200: self.phase = .done("Sent. The smoker will connect to \(host).")
            case 403: self.phase = .failed("Hold Connect (the Down key) on the smoker for 3 seconds until it shows PAIR, then send again within 5 minutes.")
            default: self.phase = .failed("The smoker said: \(text.isEmpty ? "HTTP \(http.statusCode)" : text)")
            }
        }
    }

    private func start(writes: [(CBUUID, Data)], done: String) {
        pending = writes
        doneMessage = done
        characteristics = [:]
        phase = .working("Looking for the smoker…")
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            self?.finish(.failed("No answer from the smoker. Is it on and within Bluetooth range?"))
        }
        if let central, central.state == .poweredOn {
            central.scanForPeripherals(withServices: nil)
        } else {
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    private func finish(_ result: Phase) {
        timeout?.cancel()
        central?.stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        pending = []
        phase = result
    }

    private func startProvisioning() {
        guard let peripheral,
              characteristics[Self.applyChar] != nil,
              let statusC = characteristics[Self.statusChar] else {
            finish(.failed("This smoker doesn't have the setup service. Is it running FreeFall?"))
            return
        }
        guard pending.allSatisfy({ characteristics[$0.0] != nil }) else {
            finish(.failed("This smoker's firmware doesn't take these settings over Bluetooth."))
            return
        }
        phase = .working("Sending settings…")
        peripheral.setNotifyValue(true, for: statusC)
    }

    /// Writes the next field, or `apply` once they're all sent.
    private func writeNext(_ peripheral: CBPeripheral) {
        if pending.isEmpty {
            guard let applyC = characteristics[Self.applyChar] else { return }
            peripheral.writeValue(Data([1]), for: applyC, type: .withResponse)
            return
        }
        let (uuid, value) = pending.removeFirst()
        guard let c = characteristics[uuid] else { return }
        peripheral.writeValue(value, for: c, type: .withResponse)
    }
}

// The central manager delivers on the main queue (see `send`), so these run on the
// main actor; @preconcurrency lets them satisfy the nonisolated protocol.
extension BLEProvisioner: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if isBusy { central.scanForPeripherals(withServices: nil) }
        case .unauthorized:
            finish(.failed("Bluetooth permission is off for this app. Turn it on in Settings."))
        case .poweredOff:
            finish(.failed("Bluetooth is off."))
        case .unsupported:
            finish(.failed("This device doesn't support Bluetooth LE."))
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard self.peripheral == nil else { return }
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        guard services.contains(Self.service) || name.hasPrefix("FreeFall710") else { return }
        central.stopScan()
        self.peripheral = peripheral
        peripheral.delegate = self
        phase = .working("Connecting to \(name.isEmpty ? "the smoker" : name)…")
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                                    error: Error?) {
        finish(.failed("Couldn't connect: \(error?.localizedDescription ?? "unknown error")."))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        guard peripheral === self.peripheral, isBusy else { return }
        self.peripheral = nil
        finish(.failed("Disconnected from the smoker: \(error?.localizedDescription ?? "connection lost")."))
    }
}

extension BLEProvisioner: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            finish(.failed("Bluetooth service lookup failed: \(error.localizedDescription)."))
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.service }) else {
            finish(.failed("This smoker doesn't have the setup service. Is it running FreeFall?"))
            return
        }
        peripheral.discoverCharacteristics(
            [Self.ssidChar, Self.passwordChar, Self.applyChar, Self.statusChar,
             Self.mqttHostChar, Self.mqttUserChar, Self.mqttPasswordChar], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                                error: Error?) {
        if let error {
            finish(.failed("Bluetooth setup failed: \(error.localizedDescription)."))
            return
        }
        for c in service.characteristics ?? [] { characteristics[c.uuid] = c }
        startProvisioning()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                                error: Error?) {
        guard characteristic.uuid == Self.statusChar else { return }
        if let error {
            finish(.failed("Couldn't subscribe to smoker status: \(error.localizedDescription)."))
            return
        }
        writeNext(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        if let error {
            finish(.failed("The smoker refused the write: \(error.localizedDescription)."))
            return
        }
        if characteristic.uuid == Self.applyChar {
            phase = .working("Waiting for the smoker…")
        } else {
            writeNext(peripheral)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        guard characteristic.uuid == Self.statusChar, let value = characteristic.value else { return }
        let text = String(decoding: value, as: UTF8.self)
        if text.hasPrefix("applied") {
            finish(.done(doneMessage))
        } else if text.hasPrefix("press Connect") {
            finish(.failed("Hold Connect (the Down key) on the smoker for 3 seconds until it shows PAIR, then send again within 5 minutes."))
        } else if !text.hasPrefix("ready") {
            finish(.failed("The smoker said: \(text)"))
        }
    }
}
