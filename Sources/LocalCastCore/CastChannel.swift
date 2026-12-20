import Foundation
import Network

/// One TLS connection to a Cast receiver (port 8009) carrying framed `CastMessage`s.
/// It answers the receiver's heartbeat PINGs and sends its own every 5 seconds.
/// All state lives on `queue`.
public final class CastChannel: @unchecked Sendable {
    public static let platformReceiver = "receiver-0"

    public let senderId: String
    public var verbose: Bool
    private var onMessage: ((CastMessage) -> Void)?
    private var onClose: ((Error) -> Void)?

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let log: (String) -> Void
    private var buffer = Data()
    private var waiters: [UUID: Waiter] = [:]
    private var heartbeatTimer: DispatchSourceTimer?
    private var closeError: Error?
    private var connectedDestinations: [String] = []
    private let idLock = NSLock()
    private var lastRequestId = 0

    private struct Waiter {
        let matches: (CastMessage) -> Bool
        let continuation: CheckedContinuation<CastMessage, Error>
    }

    public init(endpoint: NWEndpoint, senderId: String = "sender-0", verbose: Bool = false,
                log: @escaping (String) -> Void) {
        let queue = DispatchQueue(label: "localcast.cast-channel")
        self.queue = queue
        self.senderId = senderId
        self.verbose = verbose
        self.log = log

        let tls = NWProtocolTLS.Options()
        // Cast receivers present a certificate from Google's device CA, which macOS doesn't
        // trust. The connection never leaves the local network, so accept it, as every Cast
        // sender does at the TLS layer.
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in
            complete(true)
        }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 8
        tcp.enableKeepalive = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        // Bonjour can hand out the TV's IPv6 address, but the Jio box only answers media
        // packets over IPv4; the media socket goes to the same address as this connection.
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        connection = NWConnection(to: endpoint, using: parameters)
    }

    public convenience init(host: String, port: UInt16 = 8009, verbose: Bool = false,
                            log: @escaping (String) -> Void) {
        self.init(endpoint: .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!),
                  verbose: verbose, log: log)
    }

    /// The TV's address once connected, for example "192.168.1.20:8009".
    public var remoteAddress: String? {
        guard case let .hostPort(host, port)? = connection.currentPath?.remoteEndpoint else { return nil }
        return "\(host):\(port)"
    }

    /// This Mac's address on the network the TV is on, once connected (for URLs the TV fetches).
    public var localHost: NWEndpoint.Host? {
        guard case let .hostPort(host, _)? = connection.currentPath?.localEndpoint else { return nil }
        return host
    }

    /// This Mac's IPv4 address as plain text for URLs ("192.168.1.10"). A TV found by Bonjour
    /// gives an address tagged with its interface ("…%en0"), which isn't valid in a URL.
    public var localIPv4: String? {
        guard case .ipv4(let address)? = localHost else { return nil }
        return address.rawValue.map(String.init).joined(separator: ".")
    }

    /// The TV's IP address once connected; media goes to this host.
    public var remoteHost: NWEndpoint.Host? {
        guard case let .hostPort(host, _)? = connection.currentPath?.remoteEndpoint else { return nil }
        return host
    }

    /// `onMessage` sees every incoming message after any waiter has; `onClose` is called once
    /// when the connection ends, straight away if it already has. Both run on the channel's queue.
    public func setObservers(onMessage: ((CastMessage) -> Void)?, onClose: ((Error) -> Void)?) {
        queue.async {
            self.onMessage = onMessage
            self.onClose = onClose
            if let error = self.closeError { onClose?(error) }
        }
    }

    // MARK: Opening and closing

    public func open(timeout: TimeInterval = 10) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var settled = false
            func settle(_ error: Error?) {
                guard !settled else { return }
                settled = true
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    settle(nil)
                    self.receiveNext()
                    self.startHeartbeat()
                case .waiting(let error):
                    // Network.framework would retry forever here; stop so the caller can explain.
                    settle(CastError.unreachable(Self.explain(error)))
                    self.connection.cancel()
                case .failed(let error):
                    settle(CastError.unreachable(Self.explain(error)))
                    self.shutDown(CastError.closed("The connection to the TV failed: \(error)"))
                case .cancelled:
                    settle(CastError.closed("The connection was cancelled."))
                    self.shutDown(CastError.closed("The connection to the TV closed."))
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard !settled else { return }
                settle(CastError.timeout("the TV to accept the connection"))
                self?.connection.cancel()
            }
        }
    }

    /// Closes every virtual connection, then the socket.
    public func close() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                guard self.closeError == nil else { continuation.resume(); return }
                for destination in self.connectedDestinations.reversed() {
                    self.send(namespace: CastNamespace.connection, to: destination, ["type": "CLOSE"])
                }
                self.queue.asyncAfter(deadline: .now() + 0.3) {
                    self.shutDown(CastError.closed("LocalCast closed the connection."))
                    continuation.resume()
                }
            }
        }
    }

    // MARK: Sending

    public func nextRequestId() -> Int {
        idLock.lock()
        defer { idLock.unlock() }
        lastRequestId += 1
        return lastRequestId
    }

    public func send(namespace: String, to destination: String, _ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            log("Couldn't encode a message for \(destination)")
            return
        }
        if verbose, namespace != CastNamespace.heartbeat {
            log("→ \(CastNamespace.shortName(namespace)) \(destination): \(text)")
        }
        let message = CastMessage(sourceId: senderId, destinationId: destination, namespace: namespace, payloadUTF8: text)
        connection.send(content: CastFraming.frame(message), completion: .contentProcessed { [weak self] error in
            if let error { self?.log("Sending to the TV failed: \(error)") }
        })
    }

    /// Opens a virtual connection to `destination`: "receiver-0" or a running app's transportId.
    public func connect(to destination: String) {
        queue.async { self.connectedDestinations.append(destination) }
        send(namespace: CastNamespace.connection, to: destination, [
            "type": "CONNECT",
            "origin": [String: Any](),
            "userAgent": "LocalCast",
            "senderInfo": ["sdkType": 2, "version": "1.0", "platform": 4,
                           "systemVersion": "macOS", "connectionType": 1],
        ])
    }

    /// Sends `payload`, then waits for the first message `matches` accepts. The waiter is in
    /// place before the message leaves, so a fast reply can't slip past.
    public func request(namespace: String, to destination: String, _ payload: [String: Any],
                        timeout: TimeInterval, waitingFor what: String,
                        matches: @escaping (CastMessage) -> Bool) async throws -> CastMessage {
        try await wait(timeout: timeout, for: what, matches: matches) {
            self.send(namespace: namespace, to: destination, payload)
        }
    }

    /// Waits for the first incoming message `matches` accepts.
    public func waitFor(_ what: String, timeout: TimeInterval,
                        matches: @escaping (CastMessage) -> Bool) async throws -> CastMessage {
        try await wait(timeout: timeout, for: what, matches: matches, then: {})
    }

    private func wait(timeout: TimeInterval, for what: String, matches: @escaping (CastMessage) -> Bool,
                      then action: @escaping () -> Void) async throws -> CastMessage {
        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if let error = self.closeError {
                    continuation.resume(throwing: error)
                    return
                }
                self.waiters[id] = Waiter(matches: matches, continuation: continuation)
                action()
                self.queue.asyncAfter(deadline: .now() + timeout) {
                    self.waiters.removeValue(forKey: id)?.continuation.resume(throwing: CastError.timeout(what))
                }
            }
        }
    }

    // MARK: Receiving

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                do {
                    for message in try CastFraming.extractFrames(from: &self.buffer) { self.handle(message) }
                } catch {
                    self.shutDown(error)
                    return
                }
            }
            if let error {
                self.shutDown(CastError.closed("The connection to the TV broke: \(error)"))
            } else if isComplete {
                self.shutDown(CastError.closed("The TV closed the connection."))
            } else {
                self.receiveNext()
            }
        }
    }

    private func handle(_ message: CastMessage) {
        if message.namespace == CastNamespace.heartbeat {
            if message.jsonType == "PING" {
                send(namespace: CastNamespace.heartbeat, to: message.sourceId, ["type": "PONG"])
            }
            return
        }
        if verbose {
            let body = message.payloadUTF8 ?? "<\(message.payloadBinary?.count ?? 0) binary bytes>"
            log("← \(CastNamespace.shortName(message.namespace)) \(message.sourceId): \(body)")
        }
        if message.namespace == CastNamespace.connection, message.jsonType == "CLOSE" {
            // The TV ended this virtual connection, so there's nothing for close() to say goodbye to.
            connectedDestinations.removeAll { $0 == message.sourceId }
        }
        for (id, waiter) in waiters where waiter.matches(message) {
            waiters[id] = nil
            waiter.continuation.resume(returning: message)
        }
        onMessage?(message)
    }

    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            self?.send(namespace: CastNamespace.heartbeat, to: CastChannel.platformReceiver, ["type": "PING"])
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func shutDown(_ error: Error) {
        guard closeError == nil else { return }
        closeError = error
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        let pending = waiters
        waiters.removeAll()
        for waiter in pending.values { waiter.continuation.resume(throwing: error) }
        onClose?(error)
        connection.cancel()
    }

    /// Turns a Network.framework error into advice a person can act on.
    public static func explain(_ error: NWError) -> String {
        let localNetwork = "macOS may be blocking this app from the local network: allow it under "
            + "System Settings › Privacy & Security › Local Network."
        switch error {
        case .posix(.EHOSTUNREACH), .posix(.ENETUNREACH), .posix(.EHOSTDOWN):
            return "No route to the TV. Check it is switched on (not in standby) and on the same Wi-Fi. \(localNetwork)"
        case .posix(.ECONNREFUSED):
            return "The TV refused the connection on port 8009, so casting may be turned off on it."
        case .posix(.ETIMEDOUT):
            return "The TV didn't answer. Check it is switched on and on the same Wi-Fi."
        case .dns(let code) where code == -65570: // kDNSServiceErr_PolicyDenied
            return localNetwork
        default:
            return "Couldn't reach the TV: \(error)"
        }
    }
}
