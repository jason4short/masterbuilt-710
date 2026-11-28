import CoreBluetooth
import Foundation
import Observation

/// Sends Wi-Fi settings to a FreeFall 710 over its BLE setup service
/// (firmware repo `doc/contract.md`, "BLE setup").
///
/// Flow: scan for the setup service, connect, write the network name and password,
/// write 1 to `apply`, then wait for the `status` notification. The smoker only accepts
/// the settings within 5 minutes of a press of its Connect key.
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

    @ObservationIgnored private var central: CBCentralManager?
    @ObservationIgnored private var peripheral: CBPeripheral?
    @ObservationIgnored private var characteristics: [CBUUID: CBCharacteristic] = [:]
    @ObservationIgnored private var ssid = Data()
    @ObservationIgnored private var password = Data()
    @ObservationIgnored private var timeout: Task<Void, Never>?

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
        self.ssid = ssidBytes
        self.password = passwordBytes
        characteristics = [:]
        phase = .working("Looking for the smoker…")
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            self?.finish(.failed("No answer from the smoker. Is it on and within Bluetooth range?"))
        }
        if let central, central.state == .poweredOn {
            central.scanForPeripherals(withServices: [Self.service])
        } else {
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    private func finish(_ result: Phase) {
        timeout?.cancel()
        central?.stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        password = Data()
        phase = result
    }

    private func writeAll() {
        guard let peripheral,
              let ssidC = characteristics[Self.ssidChar],
              let passC = characteristics[Self.passwordChar],
              let applyC = characteristics[Self.applyChar],
              let statusC = characteristics[Self.statusChar] else {
            finish(.failed("This smoker doesn't have the setup service. Is it running FreeFall?"))
            return
        }
        phase = .working("Sending Wi-Fi settings…")
        peripheral.setNotifyValue(true, for: statusC)
        peripheral.writeValue(ssid, for: ssidC, type: .withResponse)
        peripheral.writeValue(password, for: passC, type: .withResponse)
        peripheral.writeValue(Data([1]), for: applyC, type: .withResponse)
    }
}

// The central manager delivers on the main queue (see `send`), so these run on the
// main actor; @preconcurrency lets them satisfy the nonisolated protocol.
extension BLEProvisioner: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if isBusy { central.scanForPeripherals(withServices: [Self.service]) }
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
        central.stopScan()
        self.peripheral = peripheral
        peripheral.delegate = self
        phase = .working("Connecting to \(peripheral.name ?? "the smoker")…")
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                                    error: Error?) {
        finish(.failed("Couldn't connect: \(error?.localizedDescription ?? "unknown error")."))
    }
}

extension BLEProvisioner: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.service }) else {
            finish(.failed("This smoker doesn't have the setup service. Is it running FreeFall?"))
            return
        }
        peripheral.discoverCharacteristics(
            [Self.ssidChar, Self.passwordChar, Self.applyChar, Self.statusChar], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                                error: Error?) {
        for c in service.characteristics ?? [] { characteristics[c.uuid] = c }
        writeAll()
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        if let error {
            finish(.failed("The smoker refused the write: \(error.localizedDescription)."))
        } else if characteristic.uuid == Self.applyChar {
            phase = .working("Waiting for the smoker…")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        guard characteristic.uuid == Self.statusChar, let value = characteristic.value else { return }
        let text = String(decoding: value, as: UTF8.self)
        if text.hasPrefix("applied") {
            finish(.done("Sent. The smoker is joining the network."))
        } else if text.hasPrefix("press Connect") {
            finish(.failed("Press Connect (the Down key) on the smoker, then send again within 5 minutes."))
        } else if !text.hasPrefix("ready") {
            finish(.failed("The smoker said: \(text)"))
        }
    }
}
