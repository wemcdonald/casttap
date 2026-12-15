import Foundation

public enum CastSessionState: Equatable {
    case idle
    case connecting
    case launching
    case buffering
    case playing
    case error(String)
}

public protocol CastSessionDelegate: AnyObject {
    func castSession(_ session: CastSession, didChangeState state: CastSessionState)
    func castSession(_ session: CastSession, didUpdateVolume level: Float, muted: Bool)
    func castSessionDidDisconnect(_ session: CastSession, error: Error?)
}

public final class CastSession: CastChannelDelegate {
    public static let defaultMediaReceiverAppId = "CC1AD845"

    public let host: String
    public let port: UInt16
    public let streamURL: String
    public let mimeType: String
    public let streamTitle: String
    public weak var delegate: CastSessionDelegate?

    private let senderId: String
    private let queue = DispatchQueue(label: "com.casttap.castsession", qos: .userInitiated)
    private var channel: CastChannel?
    private var requestId: Int = 1
    private var activeTransportId: String?
    private var activeSessionId: String?
    private var hasSentLoad = false
    private var hasLaunchedReceiver = false
    private var isStopping = false
    private var state: CastSessionState = .idle

    public init(
        host: String,
        port: UInt16,
        streamURL: String,
        mimeType: String,
        streamTitle: String
    ) {
        self.host = host
        self.port = port
        self.streamURL = streamURL
        self.mimeType = mimeType
        self.streamTitle = streamTitle
        self.senderId = "casttap-\(UUID().uuidString.prefix(8).lowercased())"
    }

    public func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isStopping = false
            self.activeTransportId = nil
            self.activeSessionId = nil
            self.hasSentLoad = false
            self.hasLaunchedReceiver = false
            self.updateState(.connecting)

            let ch = CastChannel(host: self.host, port: self.port)
            ch.delegate = self
            self.channel = ch
            ch.connect()
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            guard !self.isStopping else { return }
            self.isStopping = true

            if let sessionId = self.activeSessionId, let ch = self.channel {
                ch.sendJSON(
                    sourceId: self.senderId,
                    destinationId: "receiver-0",
                    namespace: CastNamespace.receiver,
                    payload: [
                        "type": "STOP",
                        "sessionId": sessionId,
                        "requestId": self.nextRequestId()
                    ]
                )
            }
            if let transportId = self.activeTransportId, let ch = self.channel {
                ch.sendJSON(
                    sourceId: self.senderId,
                    destinationId: transportId,
                    namespace: CastNamespace.connection,
                    payload: ["type": "CLOSE"]
                )
            }
            if let ch = self.channel {
                ch.sendJSON(
                    sourceId: self.senderId,
                    destinationId: "receiver-0",
                    namespace: CastNamespace.connection,
                    payload: ["type": "CLOSE"]
                )
                let channelToClose = ch
                self.channel = nil
                self.queue.asyncAfter(deadline: .now() + 0.12) {
                    channelToClose.disconnect()
                }
            }
            self.activeTransportId = nil
            self.activeSessionId = nil
            self.updateState(.idle)
        }
    }

    public func setVolume(_ level: Float) {
        let clamped = max(0.0, min(1.0, level))
        queue.async { [weak self] in
            guard let self, !self.isStopping, let ch = self.channel else { return }
            ch.sendJSON(
                sourceId: self.senderId,
                destinationId: "receiver-0",
                namespace: CastNamespace.receiver,
                payload: [
                    "type": "SET_VOLUME",
                    "requestId": self.nextRequestId(),
                    "volume": ["level": Double(clamped)]
                ]
            )
        }
    }

    public func setMuted(_ muted: Bool) {
        queue.async { [weak self] in
            guard let self, !self.isStopping, let ch = self.channel else { return }
            ch.sendJSON(
                sourceId: self.senderId,
                destinationId: "receiver-0",
                namespace: CastNamespace.receiver,
                payload: [
                    "type": "SET_VOLUME",
                    "requestId": self.nextRequestId(),
                    "volume": ["muted": muted]
                ]
            )
        }
    }

    // MARK: - CastChannelDelegate

    public func castChannelDidConnect(_ channel: CastChannel) {
        queue.async { [weak self] in
            guard let self, !self.isStopping else { return }
            // Connect virtual connection to receiver-0
            channel.sendJSON(
                sourceId: self.senderId,
                destinationId: "receiver-0",
                namespace: CastNamespace.connection,
                payload: ["type": "CONNECT"]
            )
            // Query initial status (volume/mute)
            channel.sendJSON(
                sourceId: self.senderId,
                destinationId: "receiver-0",
                namespace: CastNamespace.receiver,
                payload: [
                    "type": "GET_STATUS",
                    "requestId": self.nextRequestId()
                ]
            )
            // Launch Default Media Receiver
            self.updateState(.launching)
            self.hasLaunchedReceiver = true
            channel.sendJSON(
                sourceId: self.senderId,
                destinationId: "receiver-0",
                namespace: CastNamespace.receiver,
                payload: [
                    "type": "LAUNCH",
                    "appId": Self.defaultMediaReceiverAppId,
                    "requestId": self.nextRequestId()
                ]
            )
        }
    }

    public func castChannel(_ channel: CastChannel, didReceive message: CastMessage) {
        queue.async { [weak self] in
            guard let self, !self.isStopping else { return }
            guard let utf8 = message.payloadUtf8,
                  let data = utf8.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = json["type"] as? String else {
                return
            }

            switch message.namespace {
            case CastNamespace.receiver:
                self.handleReceiverMessage(type: type, json: json, channel: channel)
            case CastNamespace.media:
                self.handleMediaMessage(type: type, json: json)
            case CastNamespace.connection:
                if type == "CLOSE" && message.sourceId == self.activeTransportId {
                    // Receiver app was closed externally (e.g. voice command or another cast)
                    self.activeTransportId = nil
                    self.activeSessionId = nil
                    self.updateState(.idle)
                    self.delegate?.castSessionDidDisconnect(self, error: nil)
                }
            default:
                break
            }
        }
    }

    public func castChannel(_ channel: CastChannel, didDisconnect error: Error?) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.isStopping { return }
            self.channel = nil
            self.activeTransportId = nil
            self.activeSessionId = nil
            if let error {
                self.updateState(.error(error.localizedDescription))
            } else {
                self.updateState(.idle)
            }
            self.delegate?.castSessionDidDisconnect(self, error: error)
        }
    }

    // MARK: - Message Handlers

    private func handleReceiverMessage(type: String, json: [String: Any], channel: CastChannel) {
        if type == "LAUNCH_ERROR" {
            let reason = json["reason"] as? String ?? "Launch failed"
            updateState(.error("Cast launch error: \(reason)"))
            return
        }

        guard type == "RECEIVER_STATUS",
              let status = json["status"] as? [String: Any] else {
            return
        }

        if let volume = status["volume"] as? [String: Any] {
            let level = (volume["level"] as? Double).map { Float($0) }
            let muted = (volume["muted"] as? Bool) ?? false
            if let level {
                delegate?.castSession(self, didUpdateVolume: level, muted: muted)
            }
        }

        let apps = status["applications"] as? [[String: Any]] ?? []
        if let mediaApp = apps.first(where: { ($0["appId"] as? String) == Self.defaultMediaReceiverAppId }),
           let transportId = mediaApp["transportId"] as? String,
           let sessionId = mediaApp["sessionId"] as? String {
            if activeTransportId != transportId {
                activeTransportId = transportId
                activeSessionId = sessionId
                hasSentLoad = false

                channel.sendJSON(
                    sourceId: senderId,
                    destinationId: transportId,
                    namespace: CastNamespace.connection,
                    payload: ["type": "CONNECT"]
                )
            }

            if !hasSentLoad {
                hasSentLoad = true
                updateState(.buffering)
                sendLoadMedia(channel: channel, transportId: transportId, sessionId: sessionId)
            }
        } else if hasSentLoad && activeTransportId != nil {
            // Our receiver app was displaced by another app on the speaker
            activeTransportId = nil
            activeSessionId = nil
            hasSentLoad = false
            updateState(.idle)
            delegate?.castSessionDidDisconnect(self, error: nil)
        }
    }

    private func sendLoadMedia(channel: CastChannel, transportId: String, sessionId: String) {
        let payload: [String: Any] = [
            "type": "LOAD",
            "requestId": nextRequestId(),
            "sessionId": sessionId,
            "autoplay": true,
            "media": [
                "contentId": streamURL,
                "streamType": "LIVE",
                "contentType": mimeType,
                "metadata": [
                    "metadataType": 0,
                    "title": streamTitle,
                    "subtitle": "CastTap Mac Audio"
                ]
            ]
        ]
        channel.sendJSON(
            sourceId: senderId,
            destinationId: transportId,
            namespace: CastNamespace.media,
            payload: payload
        )
    }

    private func handleMediaMessage(type: String, json: [String: Any]) {
        if type == "LOAD_FAILED" {
            updateState(.error("Speaker failed to load audio stream"))
            return
        }
        guard type == "MEDIA_STATUS",
              let statuses = json["status"] as? [[String: Any]],
              let first = statuses.first else {
            return
        }
        let playerState = first["playerState"] as? String ?? ""
        switch playerState {
        case "PLAYING":
            updateState(.playing)
        case "BUFFERING":
            updateState(.buffering)
        case "IDLE":
            let reason = first["idleReason"] as? String ?? ""
            if reason == "ERROR" {
                updateState(.error("Audio stream playback error"))
            }
        default:
            break
        }
    }

    private func nextRequestId() -> Int {
        let id = requestId
        requestId += 1
        return id
    }

    private func updateState(_ newState: CastSessionState) {
        guard state != newState else { return }
        state = newState
        delegate?.castSession(self, didChangeState: newState)
    }
}
