import Foundation
import Network

/// Minimal MQTT 3.1.1 client over plain TCP: CONNECT, SUBSCRIBE (QoS 0), PUBLISH (QoS 0),
/// keep-alive pings and automatic reconnect. Enough for a LAN broker, nothing more.
///
/// Every packet is a fixed header (type in the top 4 bits, flags in the bottom 4), a
/// variable-length "remaining length", then the body. Strings are a 2-byte length plus UTF-8.
final class MQTTClient {
    struct Options {
        var host: String
        var port: UInt16
        var clientID: String
        var username: String
        var password: String
        var keepAlive: UInt16 = 30
    }

    enum State { case connecting, connected, disconnected }

    struct Message {
        let topic: String
        let payload: Data
    }

    /// Incoming PUBLISH packets, in order. One consumer.
    let messages: AsyncStream<Message>
    /// Connection state changes. One consumer.
    let states: AsyncStream<State>

    private let messageSink: AsyncStream<Message>.Continuation
    private let stateSink: AsyncStream<State>.Continuation
    private let options: Options
    private var connection: NWConnection?
    private var buffer: [UInt8] = []
    private var topics: [String] = []
    private var packetID: UInt16 = 0
    private var connected = false
    private var running = false
    private var lastReceive = Date()
    private var retryDelay: Double = 1
    private var keepAliveTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?

    init(options: Options) {
        self.options = options
        (messages, messageSink) = AsyncStream.makeStream(of: Message.self, bufferingPolicy: .bufferingNewest(512))
        (states, stateSink) = AsyncStream.makeStream(of: State.self, bufferingPolicy: .bufferingNewest(8))
    }

    func subscribe(_ topic: String) {
        topics.append(topic)
        if connected { sendSubscribe(topic) }
    }

    func connect() {
        running = true
        open()
    }

    /// Re-verifies the TCP link right away when the app returns to foreground.
    func refresh() {
        guard running else { return }
        if connected {
            // If iOS suspended the socket while backgrounded, a stale lastReceive
            // means we should reopen immediately; otherwise nudge with a ping.
            if Date().timeIntervalSince(lastReceive) > Double(options.keepAlive) {
                retryDelay = 1
                open()
            } else {
                send([0xC0, 0x00]) // PINGREQ
            }
        } else {
            retryDelay = 1
            reconnectTask?.cancel()
            open()
        }
    }

    func disconnect() {
        running = false
        reconnectTask?.cancel()
        if connected { send([0xE0, 0x00]) } // DISCONNECT
        teardown()
        stateSink.yield(.disconnected)
    }

    /// Disconnects for good and ends both streams.
    func shutdown() {
        disconnect()
        messageSink.finish()
        stateSink.finish()
    }

    /// QoS 0 publish. Returns false if not connected.
    @discardableResult
    func publish(topic: String, payload: Data, retain: Bool = false) -> Bool {
        guard connected else { return false }
        send(packet(type: 0x30 | (retain ? 0x01 : 0x00), body: encode(string: topic) + [UInt8](payload)))
        return true
    }

    // MARK: Connection

    private func open() {
        teardown()
        guard options.port > 0, let port = NWEndpoint.Port(rawValue: options.port) else {
            stateSink.yield(.disconnected)
            return
        }
        let conn = NWConnection(host: NWEndpoint.Host(options.host), port: port, using: .tcp)
        connection = conn
        conn.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.handle(state: state, of: conn) }
        }
        stateSink.yield(.connecting)
        conn.start(queue: .main)
    }

    private func handle(state: NWConnection.State, of conn: NWConnection) {
        guard conn === connection else { return }
        switch state {
        case .ready:
            buffer = []
            lastReceive = Date()
            sendConnect()
            receive(on: conn)
        case .failed, .waiting:
            connectionLost()
        default:
            break
        }
    }

    private func receive(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, conn === self.connection else { return }
                if let data, !data.isEmpty {
                    self.lastReceive = Date()
                    self.buffer += [UInt8](data)
                    self.parse()
                }
                if isComplete || error != nil {
                    self.connectionLost()
                } else if conn === self.connection {
                    self.receive(on: conn)
                }
            }
        }
    }

    private func connectionLost() {
        let wasOpen = connection != nil
        teardown()
        guard wasOpen else { return }
        stateSink.yield(.disconnected)
        guard running else { return }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 30)
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.running else { return }
            self.open()
        }
    }

    private func teardown() {
        keepAliveTask?.cancel()
        keepAliveTask = nil
        connected = false
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        buffer = []
    }

    private func startKeepAlive() {
        keepAliveTask?.cancel()
        let interval = Double(options.keepAlive)
        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval / 2))
                guard let self, !Task.isCancelled else { return }
                if Date().timeIntervalSince(self.lastReceive) > interval * 1.5 {
                    self.connectionLost() // broker went silent
                    return
                }
                self.send([0xC0, 0x00]) // PINGREQ
            }
        }
    }

    // MARK: Incoming packets

    private func parse() {
        while buffer.count >= 2 {
            // Remaining length: 7 bits per byte, high bit means "more bytes follow", max 4 bytes.
            var remaining = 0, multiplier = 1, index = 1, complete = false
            while index < buffer.count, index <= 4 {
                let byte = buffer[index]
                remaining += Int(byte & 0x7F) * multiplier
                multiplier *= 128
                index += 1
                if byte & 0x80 == 0 { complete = true; break }
            }
            guard complete else {
                if index > 4 || buffer.count > 5 { connectionLost() } // malformed
                return
            }
            let total = index + remaining
            guard buffer.count >= total else { return }
            let header = buffer[0]
            let body = Array(buffer[index..<total])
            buffer.removeFirst(total)
            handle(header: header, body: body)
        }
    }

    private func handle(header: UInt8, body: [UInt8]) {
        switch header >> 4 {
        case 2: // CONNACK: [session present, return code]
            guard body.count >= 2, body[1] == 0 else { connectionLost(); return }
            connected = true
            retryDelay = 1
            stateSink.yield(.connected)
            topics.forEach(sendSubscribe)
            startKeepAlive()
        case 3: // PUBLISH
            let qos = (header >> 1) & 0x03
            guard body.count >= 2 else { return }
            let topicLength = Int(body[0]) << 8 | Int(body[1])
            var index = 2 + topicLength
            guard body.count >= index else { return }
            let topic = String(decoding: body[2..<index], as: UTF8.self)
            if qos > 0 {
                guard body.count >= index + 2 else { return }
                if qos == 1 { send([0x40, 0x02, body[index], body[index + 1]]) } // PUBACK
                index += 2
            }
            messageSink.yield(Message(topic: topic, payload: Data(body[index...])))
        default:
            break // SUBACK, PINGRESP
        }
    }

    // MARK: Outgoing packets

    private func sendConnect() {
        var flags: UInt8 = 0x02 // clean session
        var payload = encode(string: options.clientID)
        if !options.username.isEmpty {
            flags |= 0x80
            payload += encode(string: options.username)
            if !options.password.isEmpty {
                flags |= 0x40
                payload += encode(string: options.password)
            }
        }
        let keepAlive = [UInt8(options.keepAlive >> 8), UInt8(options.keepAlive & 0xFF)]
        let body = encode(string: "MQTT") + [0x04, flags] + keepAlive + payload
        send(packet(type: 0x10, body: body))
    }

    private func sendSubscribe(_ topic: String) {
        packetID = packetID == .max ? 1 : packetID + 1
        let body = [UInt8(packetID >> 8), UInt8(packetID & 0xFF)] + encode(string: topic) + [0x00]
        send(packet(type: 0x82, body: body))
    }

    private func send(_ bytes: [UInt8]) {
        connection?.send(content: Data(bytes), completion: .contentProcessed { _ in })
    }

    private func packet(type: UInt8, body: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [type]
        var length = body.count
        repeat {
            var byte = UInt8(length % 128)
            length /= 128
            if length > 0 { byte |= 0x80 }
            out.append(byte)
        } while length > 0
        return out + body
    }

    private func encode(string: String) -> [UInt8] {
        let bytes = Array(string.utf8)
        return [UInt8(bytes.count >> 8), UInt8(bytes.count & 0xFF)] + bytes
    }
}
