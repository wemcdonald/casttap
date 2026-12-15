import Foundation
import Network
import Security

public enum CastNamespace {
    public static let connection = "urn:x-cast:com.google.cast.tp.connection"
    public static let heartbeat  = "urn:x-cast:com.google.cast.tp.heartbeat"
    public static let receiver   = "urn:x-cast:com.google.cast.receiver"
    public static let media      = "urn:x-cast:com.google.cast.media"
    public static let webrtc     = "urn:x-cast:com.google.cast.webrtc"
}

public protocol CastChannelDelegate: AnyObject {
    func castChannelDidConnect(_ channel: CastChannel)
    func castChannel(_ channel: CastChannel, didReceive message: CastMessage)
    func castChannel(_ channel: CastChannel, didDisconnect error: Error?)
}

public final class CastChannel {
    public let host: String
    public let port: UInt16
    public weak var delegate: CastChannelDelegate?

    private let queue = DispatchQueue(label: "com.casttap.castchannel", qos: .userInitiated)
    private var connection: NWConnection?
    private var heartbeatTimer: DispatchSourceTimer?
    private var lastActivityTime: Date = Date()
    private var isStopped = false
    private var hasConnected = false

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    public func connect() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isStopped = false
            self.hasConnected = false

            let tlsOptions = NWProtocolTLS.Options()
            sec_protocol_options_set_verify_block(
                tlsOptions.securityProtocolOptions,
                { _, _, completion in
                    // Google Cast devices use self-signed device certificates on LAN
                    completion(true)
                },
                self.queue
            )

            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = 10
            tcpOptions.connectionTimeout = 8

            let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
            guard let nwPort = NWEndpoint.Port(rawValue: self.port) else {
                self.finishWithError(NSError(domain: "CastChannel", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid port \(self.port)"]))
                return
            }

            let conn = NWConnection(host: NWEndpoint.Host(self.host), port: nwPort, using: params)
            self.connection = conn

            conn.stateUpdateHandler = { [weak self] state in
                guard let self, !self.isStopped else { return }
                switch state {
                case .ready:
                    self.hasConnected = true
                    self.lastActivityTime = Date()
                    self.startHeartbeat()
                    self.readNextFrameHeader()
                    self.delegate?.castChannelDidConnect(self)
                case .failed(let error):
                    self.finishWithError(error)
                case .cancelled:
                    self.finishWithError(nil)
                default:
                    break
                }
            }

            conn.start(queue: self.queue)
        }
    }

    public func disconnect() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isStopped = true
            self.stopHeartbeat()
            self.connection?.stateUpdateHandler = nil
            self.connection?.cancel()
            self.connection = nil
        }
    }

    public func send(_ message: CastMessage) {
        queue.async { [weak self] in
            guard let self, !self.isStopped, let conn = self.connection else { return }
            let framed = message.encodeFramed()
            conn.send(content: framed, completion: .contentProcessed { [weak self] error in
                if let error, let self, !self.isStopped {
                    self.finishWithError(error)
                }
            })
        }
    }

    public func sendJSON(
        sourceId: String,
        destinationId: String,
        namespace: String,
        payload: [String: Any]
    ) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        let msg = CastMessage(
            sourceId: sourceId,
            destinationId: destinationId,
            namespace: namespace,
            payloadUtf8: json
        )
        send(msg)
    }

    // MARK: - Framing & Heartbeat

    private func readNextFrameHeader() {
        guard !isStopped, let conn = connection else { return }
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, isComplete, error in
            guard let self, !self.isStopped else { return }
            if let error {
                self.finishWithError(error)
                return
            }
            guard let data, data.count == 4 else {
                if isComplete {
                    self.finishWithError(nil)
                }
                return
            }
            let length = data.withUnsafeBytes { raw -> UInt32 in
                raw.loadUnaligned(as: UInt32.self).bigEndian
            }
            guard length > 0, length <= 1_048_576 else {
                self.finishWithError(NSError(domain: "CastChannel", code: -2, userInfo: [NSLocalizedDescriptionKey: "Invalid Cast frame length \(length)"]))
                return
            }
            self.readFrameBody(length: Int(length))
        }
    }

    private func readFrameBody(length: Int) {
        guard !isStopped, let conn = connection else { return }
        conn.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, isComplete, error in
            guard let self, !self.isStopped else { return }
            if let error {
                self.finishWithError(error)
                return
            }
            guard let data, data.count == length else {
                if isComplete {
                    self.finishWithError(nil)
                }
                return
            }
            self.lastActivityTime = Date()
            if let msg = try? CastMessage.decode(from: data) {
                self.handleIncoming(msg)
            }
            self.readNextFrameHeader()
        }
    }

    private func handleIncoming(_ msg: CastMessage) {
        if msg.namespace == CastNamespace.heartbeat,
           let utf8 = msg.payloadUtf8,
           let data = utf8.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let type = json["type"] as? String {
            if type == "PING" {
                sendJSON(
                    sourceId: msg.destinationId,
                    destinationId: msg.sourceId,
                    namespace: CastNamespace.heartbeat,
                    payload: ["type": "PONG"]
                )
            }
            return
        }
        delegate?.castChannel(self, didReceive: msg)
    }

    private func startHeartbeat() {
        stopHeartbeat()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self, !self.isStopped else { return }
            if Date().timeIntervalSince(self.lastActivityTime) > 16 {
                self.finishWithError(NSError(domain: "CastChannel", code: -3, userInfo: [NSLocalizedDescriptionKey: "Cast heartbeat timed out"]))
                return
            }
            self.sendJSON(
                sourceId: "sender-0",
                destinationId: "receiver-0",
                namespace: CastNamespace.heartbeat,
                payload: ["type": "PING"]
            )
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func stopHeartbeat() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    private func finishWithError(_ error: Error?) {
        guard !isStopped else { return }
        isStopped = true
        stopHeartbeat()
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        delegate?.castChannel(self, didDisconnect: error)
    }
}
