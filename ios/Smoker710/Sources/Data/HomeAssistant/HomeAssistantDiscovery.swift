import Foundation
import Network
import Observation

/// Finds Home Assistant instances on the local network via Bonjour (`_home-assistant._tcp`)
/// plus a direct check of `homeassistant.local`. Uses IPv4-only probes (since the smoker
/// is IPv4-only and Home Assistant often advertises IPv6 first) and resolves live endpoints
/// rather than trusting cached `internal_url` TXT entries.
@MainActor
@Observable
final class HomeAssistantDiscovery {
    struct Match: Identifiable, Equatable {
        let id: String
        let name: String
        /// Host to store for MQTT (prefers `homeassistant.local` when it matches the live IP).
        let host: String
        /// Live IPv4 address observed when probing, for display.
        let ip: String?
        /// Home Assistant web port (80 or 8123).
        let webPort: Int
    }

    enum Phase: Equatable {
        case idle
        case searching
        case done([Match])
        case failed(String)
    }

    private(set) var phase = Phase.idle

    var isSearching: Bool { phase == .searching }

    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var activeConnections: [NWConnection] = []
    @ObservationIgnored private var timeoutTask: Task<Void, Never>?
    @ObservationIgnored private var found: [Match] = []
    @ObservationIgnored private var localHostIP: String?
    @ObservationIgnored private var permissionHint: String?

    func search() {
        stop()
        found = []
        localHostIP = nil
        permissionHint = nil
        phase = .searching

        // Probe the canonical `homeassistant.local` hostname over IPv4 (ports 80 and 8123)
        // so we can prefer the stable `.local` name over raw IPs whenever it resolves.
        probeLocalHost(port: 80)
        probeLocalHost(port: 8123)

        let params = Self.ipv4TCPParameters()
        let browser = NWBrowser(for: .bonjour(type: "_home-assistant._tcp", domain: "local."), using: params)
        self.browser = browser

        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, self.browser === browser else { return }
                switch state {
                case .waiting(let error):
                    if Self.isLocalNetworkDenied(error) {
                        self.permissionHint = "Local Network access is off for Smoker (enable it in iOS Settings → Smoker)."
                    }
                case .failed(let error):
                    if self.found.isEmpty {
                        self.finish(.failed("Discovery failed: \(error.localizedDescription)"))
                    }
                default:
                    break
                }
            }
        }

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated {
                guard let self, self.browser === browser else { return }
                for result in results {
                    if case .service(let name, _, _, _) = result.endpoint {
                        self.resolve(endpoint: result.endpoint, name: name)
                    }
                }
            }
        }

        browser.start(queue: .main)

        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled else { return }
            self.complete()
        }
    }

    func stop() {
        timeoutTask?.cancel()
        timeoutTask = nil
        browser?.cancel()
        browser = nil
        for conn in activeConnections { conn.cancel() }
        activeConnections = []
    }

    private func probeLocalHost(port: UInt16) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let conn = NWConnection(host: "homeassistant.local", port: nwPort, using: Self.ipv4TCPParameters())
        activeConnections.append(conn)
        conn.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch state {
                case .ready:
                    let ip = Self.ipv4AndPort(of: conn)?.0
                    if let ip { self.localHostIP = ip }
                    self.record(name: "Home Assistant", host: "homeassistant.local", ip: ip, webPort: Int(port))
                    conn.cancel()
                case .waiting(let error):
                    if Self.isLocalNetworkDenied(error) {
                        self.permissionHint = "Local Network access is off for Smoker (enable it in iOS Settings → Smoker)."
                    }
                case .failed:
                    conn.cancel()
                default:
                    break
                }
            }
        }
        conn.start(queue: .main)
    }

    private func resolve(endpoint: NWEndpoint, name: String) {
        let conn = NWConnection(to: endpoint, using: Self.ipv4TCPParameters())
        activeConnections.append(conn)
        conn.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch state {
                case .ready:
                    if let (ip, port) = Self.ipv4AndPort(of: conn) {
                        let host = (ip == self.localHostIP) ? "homeassistant.local" : ip
                        self.record(name: name, host: host, ip: ip, webPort: port)
                    }
                    conn.cancel()
                case .failed:
                    conn.cancel()
                default:
                    break
                }
            }
        }
        conn.start(queue: .main)
    }

    private func record(name: String, host: String, ip: String?, webPort: Int) {
        let key = ip ?? host
        let preferredHost = (ip != nil && ip == localHostIP) ? "homeassistant.local" : host
        let preferredName = name == "Home Assistant"
            ? (found.first(where: { $0.id == key })?.name ?? name)
            : name
        let match = Match(id: key, name: preferredName, host: preferredHost, ip: ip, webPort: webPort)
        if let idx = found.firstIndex(where: { $0.id == key }) {
            found[idx] = match
        } else if preferredHost == "homeassistant.local",
                  let idx = found.firstIndex(where: { $0.host == "homeassistant.local" }) {
            found[idx] = match
        } else {
            found.append(match)
        }
    }

    private func complete() {
        stop()
        if found.isEmpty {
            phase = .failed(permissionHint ?? "No Home Assistant found on this network.")
        } else {
            let sorted = found.sorted { ($0.host == "homeassistant.local" ? 0 : 1) < ($1.host == "homeassistant.local" ? 0 : 1) }
            phase = .done(sorted)
        }
    }

    private func finish(_ result: Phase) {
        stop()
        phase = result
    }

    private static func ipv4TCPParameters() -> NWParameters {
        let params = NWParameters.tcp
        params.includePeerToPeer = false
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        return params
    }

    private static func isLocalNetworkDenied(_ error: NWError) -> Bool {
        if case .dns(let code) = error, code == -65570 { return true }
        return error.localizedDescription.localizedCaseInsensitiveContains("policy")
    }

    private static func ipv4AndPort(of conn: NWConnection) -> (String, Int)? {
        guard case .hostPort(let host, let port) = conn.currentPath?.remoteEndpoint,
              case .ipv4(let addr) = host else { return nil }
        let text = addr.debugDescription.split(separator: "%").first.map(String.init) ?? addr.debugDescription
        return (text, Int(port.rawValue))
    }
}
