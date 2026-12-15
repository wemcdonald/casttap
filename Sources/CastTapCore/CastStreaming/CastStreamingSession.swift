import Foundation

public protocol CastStreamingSessionDelegate: AnyObject {
    func castStreamingSession(_ session: CastStreamingSession, didChangeState state: CastSessionState)
    func castStreamingSession(_ session: CastStreamingSession, didUpdateVolume level: Float, muted: Bool)
    func castStreamingSession(_ session: CastStreamingSession, didReportPlayoutDelayMs delayMs: Int)
    /// Called when the target Cast device reports neither `85CDB22F` nor `0F5096E8` available,
    /// allowing the coordinator to fall back cleanly to HTTP progressive streaming (`CC1AD845`).
    func castStreamingSessionUnsupported(_ session: CastStreamingSession)
    func castStreamingSessionDidDisconnect(_ session: CastStreamingSession, error: Error?)
}

/// Manages a Google Cast Streaming (real-time UDP/RTP Opus, ~400 ms latency) session:
/// 1. Queries `GET_APP_AVAILABILITY` for `85CDB22F` (Audio Mirroring) and `0F5096E8` (A/V Mirroring)
/// 2. Launches the supported Cast Streaming receiver app
/// 3. Exchanges `OFFER` / `ANSWER` over `urn:x-cast:com.google.cast.webrtc`
/// 4. Streams AES-128-CTR encrypted 10 ms Opus RTP packets + RTCP Sender Reports over UDP
public final class CastStreamingSession: CastChannelDelegate {
    public static let audioMirroringAppId = "85CDB22F"
    public static let avMirroringAppId = "0F5096E8"
    public static let defaultTargetDelayMs = 400
    public static let defaultOpusBitrate = 256_000
    public static let defaultAudioPayloadType: UInt8 = 127

    public let host: String
    public let port: UInt16
    public let targetDelayMs: Int
    public let opusBitrate: Int
    public weak var delegate: CastStreamingSessionDelegate?

    private let senderId: String
    private let queue = DispatchQueue(label: "com.casttap.caststreamingsession", qos: .userInitiated)
    private var channel: CastChannel?
    private var requestId: Int = 1
    private var offerSeqNum: Int = Int.random(in: 1...999_999)

    private var selectedAppId: String?
    private var activeTransportId: String?
    private var activeSessionId: String?
    private var hasQueriedAvailability = false
    private var hasLaunchedApp = false
    private var hasSentOffer = false
    private var hasReceivedAnswer = false
    private var hasReportedPlaying = false
    private var isStopping = false
    private var state: CastSessionState = .idle

    private var pendingCrypto: CastFrameCrypto?
    private var pendingSenderSsrc: UInt32 = 0
    private var offerTimeoutWorkItem: DispatchWorkItem?
    private var availabilityTimeoutWorkItem: DispatchWorkItem?
    private var playingFallbackWorkItem: DispatchWorkItem?

    private let mediaLock = NSLock()
    private var opusEncoder: OpusFrameEncoder?
    private var transport: CastStreamingTransport?

    public init(
        host: String,
        port: UInt16,
        targetDelayMs: Int = CastStreamingSession.defaultTargetDelayMs,
        opusBitrate: Int = CastStreamingSession.defaultOpusBitrate
    ) {
        self.host = host
        self.port = port
        self.targetDelayMs = max(150, min(1500, targetDelayMs))
        self.opusBitrate = opusBitrate
        self.senderId = "casttap-rtc-\(UUID().uuidString.prefix(8).lowercased())"
    }

    public func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isStopping = false
            self.selectedAppId = nil
            self.activeTransportId = nil
            self.activeSessionId = nil
            self.hasQueriedAvailability = false
            self.hasLaunchedApp = false
            self.hasSentOffer = false
            self.hasReceivedAnswer = false
            self.hasReportedPlaying = false
            self.stopMediaPipeline()
            self.cancelTimers()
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
            self.cancelTimers()
            self.stopMediaPipeline()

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
            self.selectedAppId = nil
            self.updateState(.idle)
        }
    }

    /// Pushes 48 kHz interleaved stereo Float32 PCM captured from CoreAudio.
    /// Safe to call from CoreAudio's delivery queue; no-ops until the UDP ANSWER handshake completes.
    public func pushFloat32PCM(_ pcmData: Data) {
        mediaLock.lock()
        let enc = opusEncoder
        mediaLock.unlock()
        enc?.pushFloat32PCM(pcmData)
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

    // MARK: - Offer / Answer Builders (internal for unit testing)

    public static func makeOfferPayload(
        seqNum: Int,
        ssrc: UInt32,
        targetDelayMs: Int,
        bitRate: Int,
        crypto: CastFrameCrypto,
        payloadType: UInt8 = CastStreamingSession.defaultAudioPayloadType
    ) -> [String: Any] {
        return [
            "type": "OFFER",
            "seqNum": seqNum,
            "offer": [
                "castMode": "mirroring",
                "receiverGetStatus": true,
                "supportedStreams": [
                    [
                        "index": 0,
                        "type": "audio_source",
                        "codecName": "opus",
                        "rtpProfile": "cast",
                        "rtpPayloadType": Int(payloadType),
                        "ssrc": Int(ssrc),
                        "targetDelay": targetDelayMs,
                        "bitRate": bitRate,
                        "sampleRate": Int(OpusFrameEncoder.sampleRate),
                        "timeBase": "1/48000",
                        "channels": Int(OpusFrameEncoder.channels),
                        "aesKey": crypto.keyHex,
                        "aesIvMask": crypto.ivMaskHex,
                        "receiverRtcpEventLog": false
                    ]
                ]
            ]
        ]
    }

    public struct ParsedAnswer: Equatable {
        public let udpPort: UInt16
        public let receiverSsrc: UInt32?
        public let sendIndexes: [Int]
    }

    public static func parseAnswer(json: [String: Any]) -> ParsedAnswer? {
        guard (json["type"] as? String) == "ANSWER" else { return nil }
        if let result = json["result"] as? String, result.lowercased() != "ok" {
            return nil
        }
        guard let answer = json["answer"] as? [String: Any],
              let portNum = answer["udpPort"] as? NSNumber else {
            return nil
        }
        let portInt = portNum.intValue
        guard portInt > 0, portInt <= Int(UInt16.max) else { return nil }

        let sendIndexes = (answer["sendIndexes"] as? [NSNumber])?.map { $0.intValue } ?? []
        guard sendIndexes.contains(0) else { return nil }

        let ssrcs = (answer["ssrcs"] as? [NSNumber])?.map { $0.uint32Value } ?? []
        return ParsedAnswer(
            udpPort: UInt16(portInt),
            receiverSsrc: ssrcs.first,
            sendIndexes: sendIndexes
        )
    }

    public static func selectStreamingAppId(from availability: [String: Any]) -> String? {
        if (availability[audioMirroringAppId] as? String) == "APP_AVAILABLE" {
            return audioMirroringAppId
        }
        if (availability[avMirroringAppId] as? String) == "APP_AVAILABLE" {
            return avMirroringAppId
        }
        return nil
    }

    // MARK: - CastChannelDelegate

    public func castChannelDidConnect(_ channel: CastChannel) {
        queue.async { [weak self] in
            guard let self, !self.isStopping else { return }

            channel.sendJSON(
                sourceId: self.senderId,
                destinationId: "receiver-0",
                namespace: CastNamespace.connection,
                payload: ["type": "CONNECT"]
            )
            channel.sendJSON(
                sourceId: self.senderId,
                destinationId: "receiver-0",
                namespace: CastNamespace.receiver,
                payload: [
                    "type": "GET_STATUS",
                    "requestId": self.nextRequestId()
                ]
            )

            self.hasQueriedAvailability = true
            channel.sendJSON(
                sourceId: self.senderId,
                destinationId: "receiver-0",
                namespace: CastNamespace.receiver,
                payload: [
                    "type": "GET_APP_AVAILABILITY",
                    "requestId": self.nextRequestId(),
                    "appId": [Self.audioMirroringAppId, Self.avMirroringAppId]
                ]
            )

            let timeout = DispatchWorkItem { [weak self] in
                guard let self, !self.isStopping, !self.hasLaunchedApp else { return }
                // If GET_APP_AVAILABILITY didn't respond, try launching 85CDB22F directly
                self.launchStreamingApp(Self.audioMirroringAppId, on: channel)
            }
            self.availabilityTimeoutWorkItem = timeout
            self.queue.asyncAfter(deadline: .now() + 4.0, execute: timeout)
        }
    }

    public func castChannel(_ channel: CastChannel, didReceive message: CastMessage) {
        queue.async { [weak self] in
            guard let self, !self.isStopping else { return }
            guard let utf8 = message.payloadUtf8,
                  let data = utf8.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return
            }

            // Cast GET_APP_AVAILABILITY uses `responseType` rather than `type`
            let msgType = (json["type"] as? String) ?? (json["responseType"] as? String) ?? ""

            switch message.namespace {
            case CastNamespace.receiver:
                self.handleReceiverMessage(type: msgType, json: json, channel: channel)
            case CastNamespace.webrtc:
                self.handleWebRTCMessage(type: msgType, json: json)
            case CastNamespace.connection:
                if msgType == "CLOSE" && message.sourceId == self.activeTransportId {
                    self.stopMediaPipeline()
                    self.cancelTimers()
                    self.activeTransportId = nil
                    self.activeSessionId = nil
                    self.updateState(.idle)
                    self.delegate?.castStreamingSessionDidDisconnect(self, error: nil)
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
            self.cancelTimers()
            self.stopMediaPipeline()
            self.channel = nil
            self.activeTransportId = nil
            self.activeSessionId = nil
            if let error {
                self.updateState(.error(error.localizedDescription))
            } else {
                self.updateState(.idle)
            }
            self.delegate?.castStreamingSessionDidDisconnect(self, error: error)
        }
    }

    // MARK: - Signaling Handlers

    private func handleReceiverMessage(type: String, json: [String: Any], channel: CastChannel) {
        if type == "GET_APP_AVAILABILITY",
           let availability = json["availability"] as? [String: Any],
           !hasLaunchedApp {
            availabilityTimeoutWorkItem?.cancel()
            availabilityTimeoutWorkItem = nil

            if let appId = Self.selectStreamingAppId(from: availability) {
                launchStreamingApp(appId, on: channel)
            } else {
                // Neither 85CDB22F nor 0F5096E8 is supported by this device -> let coordinator fall back
                isStopping = true
                cancelTimers()
                channel.disconnect()
                self.channel = nil
                delegate?.castStreamingSessionUnsupported(self)
            }
            return
        }

        if type == "LAUNCH_ERROR" {
            let reason = json["reason"] as? String ?? "Launch failed"
            if selectedAppId == Self.audioMirroringAppId {
                // Retry once with A/V mirroring receiver if audio-only failed
                launchStreamingApp(Self.avMirroringAppId, on: channel)
            } else {
                updateState(.error("Cast Streaming launch error: \(reason)"))
                isStopping = true
                cancelTimers()
                channel.disconnect()
                self.channel = nil
                delegate?.castStreamingSessionUnsupported(self)
            }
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
                delegate?.castStreamingSession(self, didUpdateVolume: level, muted: muted)
            }
        }

        guard let targetAppId = selectedAppId else { return }
        let apps = status["applications"] as? [[String: Any]] ?? []
        if let app = apps.first(where: { ($0["appId"] as? String) == targetAppId }),
           let transportId = app["transportId"] as? String,
           let sessionId = app["sessionId"] as? String {
            if activeTransportId != transportId {
                activeTransportId = transportId
                activeSessionId = sessionId
                hasSentOffer = false
                hasReceivedAnswer = false

                channel.sendJSON(
                    sourceId: senderId,
                    destinationId: transportId,
                    namespace: CastNamespace.connection,
                    payload: ["type": "CONNECT"]
                )
            }

            if !hasSentOffer {
                hasSentOffer = true
                updateState(.buffering)
                sendOffer(channel: channel, transportId: transportId)
            }
        } else if hasSentOffer && activeTransportId != nil {
            // Our Cast Streaming receiver app was displaced by another cast/voice session
            stopMediaPipeline()
            cancelTimers()
            activeTransportId = nil
            activeSessionId = nil
            hasSentOffer = false
            updateState(.idle)
            delegate?.castStreamingSessionDidDisconnect(self, error: nil)
        }
    }

    private func launchStreamingApp(_ appId: String, on channel: CastChannel) {
        selectedAppId = appId
        hasLaunchedApp = true
        updateState(.launching)
        channel.sendJSON(
            sourceId: senderId,
            destinationId: "receiver-0",
            namespace: CastNamespace.receiver,
            payload: [
                "type": "LAUNCH",
                "appId": appId,
                "requestId": nextRequestId()
            ]
        )
    }

    private func sendOffer(channel: CastChannel, transportId: String) {
        let crypto = CastFrameCrypto.generateRandom()
        let ssrc = UInt32.random(in: 1...0x7FFF_FFFF)
        pendingCrypto = crypto
        pendingSenderSsrc = ssrc

        let seq = offerSeqNum
        offerSeqNum += 1

        let payload = Self.makeOfferPayload(
            seqNum: seq,
            ssrc: ssrc,
            targetDelayMs: targetDelayMs,
            bitRate: opusBitrate,
            crypto: crypto,
            payloadType: Self.defaultAudioPayloadType
        )
        channel.sendJSON(
            sourceId: senderId,
            destinationId: transportId,
            namespace: CastNamespace.webrtc,
            payload: payload
        )

        offerTimeoutWorkItem?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopping, !self.hasReceivedAnswer else { return }
            self.updateState(.error("Cast Streaming OFFER timed out"))
            self.delegate?.castStreamingSessionDidDisconnect(
                self,
                error: NSError(domain: "CastStreamingSession", code: -10, userInfo: [
                    NSLocalizedDescriptionKey: "Timed out waiting for Cast Streaming ANSWER"
                ])
            )
        }
        offerTimeoutWorkItem = timeout
        queue.asyncAfter(deadline: .now() + 8.0, execute: timeout)
    }

    private func handleWebRTCMessage(type: String, json: [String: Any]) {
        guard type == "ANSWER" else { return }
        offerTimeoutWorkItem?.cancel()
        offerTimeoutWorkItem = nil

        guard !hasReceivedAnswer else { return }
        guard let parsed = Self.parseAnswer(json: json),
              let crypto = pendingCrypto else {
            let errInfo = (json["error"] as? [String: Any])?["description"] as? String ?? "Receiver rejected OFFER"
            updateState(.error("Cast Streaming error: \(errInfo)"))
            delegate?.castStreamingSessionDidDisconnect(
                self,
                error: NSError(domain: "CastStreamingSession", code: -11, userInfo: [
                    NSLocalizedDescriptionKey: errInfo
                ])
            )
            return
        }

        hasReceivedAnswer = true
        startMediaPipeline(answer: parsed, crypto: crypto, senderSsrc: pendingSenderSsrc)
    }

    // MARK: - Real-Time Media Pipeline

    private func startMediaPipeline(
        answer: ParsedAnswer,
        crypto: CastFrameCrypto,
        senderSsrc: UInt32
    ) {
        stopMediaPipeline()

        guard let encoder = OpusFrameEncoder(bitrate: Int32(opusBitrate)) else {
            updateState(.error("Opus encoder unavailable (libopus not found)"))
            isStopping = true
            channel?.disconnect()
            channel = nil
            delegate?.castStreamingSessionUnsupported(self)
            return
        }

        let udp = CastStreamingTransport(
            host: host,
            udpPort: answer.udpPort,
            senderSsrc: senderSsrc,
            receiverSsrc: answer.receiverSsrc,
            payloadType: Self.defaultAudioPayloadType,
            crypto: crypto
        )

        udp.onReceiverFeedback = { [weak self] feedback in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, !self.isStopping else { return }
                if feedback.currentPlayoutDelayMs > 0 {
                    self.delegate?.castStreamingSession(self, didReportPlayoutDelayMs: Int(feedback.currentPlayoutDelayMs))
                }
                if !self.hasReportedPlaying {
                    self.hasReportedPlaying = true
                    self.playingFallbackWorkItem?.cancel()
                    self.playingFallbackWorkItem = nil
                    self.updateState(.playing)
                }
            }
        }

        encoder.onOpusFrame = { [weak udp] opusBytes, sampleCount in
            udp?.sendAudioFrame(opusData: opusBytes, sampleCount: sampleCount)
        }

        do {
            try udp.start()
        } catch {
            encoder.close()
            updateState(.error(error.localizedDescription))
            delegate?.castStreamingSessionDidDisconnect(self, error: error)
            return
        }

        // Prime stream with 2 silent 10 ms Opus frames so receiver locks clock immediately
        for _ in 0..<2 {
            if let silence = encoder.encodeSilenceFrame() {
                udp.sendAudioFrame(opusData: silence, sampleCount: UInt32(OpusFrameEncoder.samplesPerChannelPerFrame))
            }
        }

        mediaLock.lock()
        self.opusEncoder = encoder
        self.transport = udp
        mediaLock.unlock()

        // Mark playing shortly after UDP starts even if receiver delays its first RTCP feedback
        let fallback = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopping, !self.hasReportedPlaying else { return }
            self.hasReportedPlaying = true
            self.updateState(.playing)
        }
        playingFallbackWorkItem = fallback
        queue.asyncAfter(deadline: .now() + 0.6, execute: fallback)
    }

    private func stopMediaPipeline() {
        mediaLock.lock()
        let enc = opusEncoder
        let udp = transport
        opusEncoder = nil
        transport = nil
        mediaLock.unlock()

        enc?.onOpusFrame = nil
        enc?.close()
        udp?.onReceiverFeedback = nil
        udp?.stop()
    }

    private func cancelTimers() {
        availabilityTimeoutWorkItem?.cancel()
        availabilityTimeoutWorkItem = nil
        offerTimeoutWorkItem?.cancel()
        offerTimeoutWorkItem = nil
        playingFallbackWorkItem?.cancel()
        playingFallbackWorkItem = nil
    }

    private func nextRequestId() -> Int {
        let id = requestId
        requestId += 1
        return id
    }

    private func updateState(_ newState: CastSessionState) {
        guard state != newState else { return }
        state = newState
        delegate?.castStreamingSession(self, didChangeState: newState)
    }
}
