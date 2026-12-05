import Foundation
import Observation

/// Everything the user sets up. Saved to UserDefaults; passwords go to the Keychain.
@Observable
final class CookConfig {
    var presets: [Preset] { didSet { save() } }
    var foods: [FoodItem] { didSet { save() } }
    var connectionMode: ConnectionMode { didSet { save() } }
    var broker: BrokerSettings { didSet { save() } }
    var pid: PIDSettings { didSet { save() } }
    var alarms: AlarmSettings { didSet { save() } }
    var demo: DemoSettings { didSet { save() } }
    var wifiSSID: String { didSet { save() } }
    /// Smoker address for Direct mode (its own web API, no broker).
    var directHost: String { didSet { save() } }
    var smokeTrayRefilledAt: Date? { didSet { save() } }
    var cookTimer: CookTimer { didSet { save() } }
    /// Home Assistant base URL, for loading the current cook's history.
    var homeAssistantURL: String { didSet { save() } }

    var brokerPassword: String { didSet { Keychain.set(brokerPassword, for: "broker") } }
    var wifiPassword: String { didSet { Keychain.set(wifiPassword, for: "wifi") } }
    var homeAssistantToken: String { didSet { Keychain.set(homeAssistantToken, for: "homeassistant") } }

    private struct Stored: Codable {
        var presets = Preset.defaults
        var foods: [FoodItem] = []
        var connectionMode = ConnectionMode.direct
        var broker = BrokerSettings()
        var pid = PIDSettings()
        var alarms = AlarmSettings()
        var demo = DemoSettings()
        var wifiSSID = ""
        var smokeTrayRefilledAt: Date?
        var directHost: String? // optional so configs saved before Direct mode still decode
        var cookTimer: CookTimer?
        var homeAssistantURL: String?
    }

    private static let key = "cookConfig.v1"

    init() {
        let stored = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode(Stored.self, from: $0) } ?? Stored()
        presets = stored.presets
        foods = stored.foods
        connectionMode = stored.connectionMode
        broker = stored.broker
        pid = stored.pid
        alarms = stored.alarms
        demo = stored.demo
        wifiSSID = stored.wifiSSID
        smokeTrayRefilledAt = stored.smokeTrayRefilledAt
        directHost = stored.directHost ?? "freefall710.local"
        cookTimer = stored.cookTimer ?? CookTimer()
        homeAssistantURL = stored.homeAssistantURL ?? ""
        brokerPassword = Keychain.get("broker")
        wifiPassword = Keychain.get("wifi")
        homeAssistantToken = Keychain.get("homeassistant")
        // One-time: the wood-chip default went from 45 to 25 min (2026-12-05).
        // didSet doesn't run in init, so save explicitly.
        if !UserDefaults.standard.bool(forKey: "smokeTray25") {
            UserDefaults.standard.set(true, forKey: "smokeTray25")
            if alarms.smokeTrayMinutes == 45 {
                alarms.smokeTrayMinutes = 25
                save()
            }
        }
    }

    /// Takes the smoker's probe targets (it's the source of truth) into the foods:
    /// each jack's target lands on the first food probe on that jack, the same one
    /// `SmokerModel.syncProbeTargets` sends. Jacks the smoker leaves unset are kept,
    /// so the app's target goes back to it.
    func adoptSmokerProbeTargets(_ targets: [Int: Double]) {
        var updated = foods
        var claimed = Set<Int>()
        for f in updated.indices {
            for p in updated[f].probes.indices {
                let number = updated[f].probes[p].number
                guard claimed.insert(number).inserted, let target = targets[number] else { continue }
                if updated[f].probes[p].targetF.rounded() != target.rounded() {
                    updated[f].probes[p].targetF = target.rounded()
                    updated[f].probes[p].nearFired = false
                    updated[f].probes[p].doneFired = false
                }
            }
        }
        if updated != foods { foods = updated }
    }

    /// Home Assistant history source, if a token is set. With no address entered it
    /// uses the broker's host, since the broker usually runs on the Home Assistant box.
    var homeAssistantHistory: HomeAssistantHistory? {
        let entered = homeAssistantURL.trimmingCharacters(in: .whitespaces)
        let text = entered.isEmpty ? broker.host.trimmingCharacters(in: .whitespaces) : entered
        guard !text.isEmpty, !homeAssistantToken.isEmpty,
              let url = URL(string: text.contains("://") ? text : "http://\(text)") else { return nil }
        return HomeAssistantHistory(baseURL: url, token: homeAssistantToken)
    }

    private func save() {
        let stored = Stored(
            presets: presets, foods: foods, connectionMode: connectionMode, broker: broker,
            pid: pid, alarms: alarms, demo: demo, wifiSSID: wifiSSID,
            smokeTrayRefilledAt: smokeTrayRefilledAt, directHost: directHost, cookTimer: cookTimer, homeAssistantURL: homeAssistantURL)
        if let data = try? JSONEncoder().encode(stored) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}

enum Keychain {
    private static let service = "local.masterbuilt.Smoker710"

    static func get(_ account: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func set(_ value: String, for account: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return }
        var item = base
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }
}
