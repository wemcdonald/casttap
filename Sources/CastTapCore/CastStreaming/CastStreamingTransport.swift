import Foundation
import Darwin

/// Real-time UDP transport for Google Cast Streaming.
/// Multiplexes outgoing encrypted Cast RTP audio packets and periodic RTCP Sender Reports
/// with incoming RTCP Receiver Reports and Cast Feedback (ACK / NACK retransmission)
/// over a single connected UDP socket.
public final class CastStreamingTransport {
    public struct Stats: Equatable {
        public var packetsSent: UInt32 = 0
        public var retransmissionsSent: UInt32 = 0
        public var senderReportsSent: UInt32 = 0
        public var receiverFeedbackCount: UInt32 = 0
        public var lastCheckpointFrameId: UInt8 = 0
        public var receiverPlayoutDelayMs: UInt16 = 0
    }

    public let host: String
    public let udpPort: UInt16
    public let senderSsrc: UInt32
    public let receiverSsrc: UInt32?
    public let sampleRate: Double = 48_000.0

    public var onReceiverFeedback: ((CastRtcp.CastFeedback) -> Void)?
    public var onError: ((Error) -> Void)?

    private let queue = DispatchQueue(label: "com.casttap.caststreaming.udp", qos: .userInteractive)
    private let packetizer: CastRtpPacketizer
    private var socketFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var srTimer: DispatchSourceTimer?
    private var isRunning = false

    // RTP / NTP clock synchronization state
    private let initialRtpTimestamp: UInt32
    private var currentRtpTimestamp: UInt32
    private var totalSamplesSent: UInt64 = 0
    private var smoothedOriginUnix: Double?
    private var hasSentInitialSR = false

    private var stats = Stats()

    public init(
        host: String,
        udpPort: UInt16,
        senderSsrc: UInt32,
        receiverSsrc: UInt32?,
        payloadType: UInt8 = CastRtpPacketizer.defaultPayloadType,
        crypto: CastFrameCrypto
    ) {
        self.host = host
        self.udpPort = udpPort
        self.senderSsrc = senderSsrc
        self.receiverSsrc = receiverSsrc
        self.packetizer = CastRtpPacketizer(
            ssrc: senderSsrc,
            payloadType: payloadType,
            crypto: crypto
        )
        let startTs = UInt32.random(in: 0...UInt32.max)
        self.initialRtpTimestamp = startTs
        self.currentRtpTimestamp = startTs
    }

    deinit {
        stop()
    }

    public func start() throws {
        var startError: Error?
        queue.sync {
            guard !isRunning else { return }
            do {
                let fd = try openConnectedUDPSocket(host: host, port: udpPort)
                self.socketFD = fd
                self.isRunning = true
                self.smoothedOriginUnix = nil
                self.totalSamplesSent = 0
                self.hasSentInitialSR = false
                self.stats = Stats()
                startReadLoop(fd: fd)
                startSenderReportTimer()
            } catch {
                startError = error
            }
        }
        if let startError {
            throw startError
        }
    }

    public func stop() {
        queue.sync {
            guard isRunning else { return }
            isRunning = false

            srTimer?.cancel()
            srTimer = nil

            if let rs = readSource {
                rs.cancel()
                readSource = nil
            } else if socketFD >= 0 {
                Darwin.close(socketFD)
                socketFD = -1
            }
        }
    }

    public func snapshotStats() -> Stats {
        queue.sync { stats }
    }

    /// Sends one encoded Opus audio frame (typically 10 ms = 480 samples at 48 kHz).
    public func sendAudioFrame(opusData: Data, sampleCount: UInt32) {
        let captureTime = Date()
        queue.async { [weak self] in
            guard let self, self.isRunning, self.socketFD >= 0 else { return }

            let rtpTs = self.currentRtpTimestamp
            self.updateClockOrigin(frameTime: captureTime, samplesElapsed: self.totalSamplesSent)

            // Send initial RTCP Sender Report right before/with the very first audio frame
            // so the Cast receiver immediately locks its NTP-to-RTP clock mapping.
            if !self.hasSentInitialSR {
                self.hasSentInitialSR = true
                self.sendSenderReportLocked(at: captureTime)
            }

            let (_, packets) = self.packetizer.packetizeAudioFrame(
                opusPayload: opusData,
                rtpTimestamp: rtpTs
            )
            for packet in packets {
                self.sendUDPPacketLocked(packet)
                self.stats.packetsSent &+= 1
            }

            self.currentRtpTimestamp &+= sampleCount
            self.totalSamplesSent &+= UInt64(sampleCount)
        }
    }

    // MARK: - Clock Correlation & RTCP Sender Reports

    private func updateClockOrigin(frameTime: Date, samplesElapsed: UInt64) {
        let observedOrigin = frameTime.timeIntervalSince1970 - (Double(samplesElapsed) / sampleRate)
        if let existing = smoothedOriginUnix {
            // If wall clock jumped (e.g. sleep/wake or NTP step), re-anchor cleanly
            if abs(observedOrigin - existing) > 0.25 {
                smoothedOriginUnix = observedOrigin
            } else {
                smoothedOriginUnix = existing * 0.99 + observedOrigin * 0.01
            }
        } else {
            smoothedOriginUnix = observedOrigin
        }
    }

    private func startSenderReportTimer() {
        srTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning, self.hasSentInitialSR else { return }
            self.sendSenderReportLocked(at: Date())
        }
        timer.resume()
        srTimer = timer
    }

    private func sendSenderReportLocked(at now: Date) {
        guard socketFD >= 0, let origin = smoothedOriginUnix else { return }

        let elapsed = max(0.0, now.timeIntervalSince1970 - origin)
        let rtpOffset = Int64((elapsed * sampleRate).rounded())
        let srRtpTs = initialRtpTimestamp &+ UInt32(truncatingIfNeeded: rtpOffset)
        let (ntpSec, ntpFrac) = CastRtcp.ntpTimestamp(for: now)

        let srPacket = CastRtcp.buildSenderReport(
            senderSsrc: senderSsrc,
            ntpSeconds: ntpSec,
            ntpFraction: ntpFrac,
            rtpTimestamp: srRtpTs,
            packetCount: packetizer.totalPacketsSent,
            octetCount: packetizer.totalOctetsSent
        )
        sendUDPPacketLocked(srPacket)
        stats.senderReportsSent &+= 1
    }

    // MARK: - Socket I/O

    private func openConnectedUDPSocket(host: String, port: UInt16) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP

        var res: UnsafeMutablePointer<addrinfo>?
        let portStr = String(port)
        let gai = getaddrinfo(host, portStr, &hints, &res)
        guard gai == 0, let firstAddr = res else {
            let msg = String(cString: gai_strerror(gai))
            throw NSError(domain: "CastStreamingTransport", code: Int(gai), userInfo: [
                NSLocalizedDescriptionKey: "Failed to resolve UDP target \(host):\(port) (\(msg))"
            ])
        }
        defer { freeaddrinfo(res) }

        var lastErrno: Int32 = 0
        var ptr: UnsafeMutablePointer<addrinfo>? = firstAddr
        while let addr = ptr {
            let fd = Darwin.socket(addr.pointee.ai_family, addr.pointee.ai_socktype, addr.pointee.ai_protocol)
            if fd >= 0 {
                let flags = fcntl(fd, F_GETFL, 0)
                if flags >= 0 {
                    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                }
                var sndBuf: Int32 = 262_144
                _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size))

                // Best-effort Expedited Forwarding DSCP for low-latency Wi-Fi audio
                if addr.pointee.ai_family == AF_INET {
                    var tos: Int32 = 0xB8
                    _ = setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))
                }

                if Darwin.connect(fd, addr.pointee.ai_addr, addr.pointee.ai_addrlen) == 0 {
                    return fd
                }
                lastErrno = errno
                Darwin.close(fd)
            } else {
                lastErrno = errno
            }
            ptr = addr.pointee.ai_next
        }

        throw NSError(domain: "CastStreamingTransport", code: Int(lastErrno), userInfo: [
            NSLocalizedDescriptionKey: "Failed to connect UDP socket to \(host):\(port) (errno \(lastErrno))"
        ])
    }

    private func startReadLoop(fd: Int32) {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.drainIncomingRTCP()
        }
        source.setCancelHandler { [weak self] in
            if fd >= 0 {
                Darwin.close(fd)
            }
            if self?.socketFD == fd {
                self?.socketFD = -1
            }
        }
        source.resume()
        readSource = source
    }

    private func drainIncomingRTCP() {
        guard isRunning, socketFD >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 2048)

        while true {
            let n = buf.withUnsafeMutableBytes { raw -> ssize_t in
                Darwin.recv(socketFD, raw.baseAddress, raw.count, 0)
            }
            if n <= 0 {
                break
            }
            let packet = Data(bytes: buf, count: n)
            handleIncomingRTCP(packet)
        }
    }

    private func handleIncomingRTCP(_ data: Data) {
        let compound = CastRtcp.parseCompoundPacket(data)
        for feedback in compound.castFeedbacks {
            // Verify feedback is for our audio media SSRC
            guard feedback.mediaSsrc == senderSsrc else { continue }

            stats.receiverFeedbackCount &+= 1
            stats.lastCheckpointFrameId = feedback.checkpointFrameId
            if feedback.currentPlayoutDelayMs > 0 {
                stats.receiverPlayoutDelayMs = feedback.currentPlayoutDelayMs
            }

            packetizer.purgeAcknowledgedFrames(upToTruncatedFrameId: feedback.checkpointFrameId)

            for loss in feedback.lossFields {
                let retransmits = packetizer.buildRetransmissionPackets(
                    truncatedFrameId: loss.truncatedFrameId,
                    packetId: loss.packetId,
                    bitmask: loss.bitmask
                )
                for pkt in retransmits {
                    sendUDPPacketLocked(pkt)
                    stats.retransmissionsSent &+= 1
                }
            }

            onReceiverFeedback?(feedback)
        }
    }

    private func sendUDPPacketLocked(_ data: Data) {
        guard socketFD >= 0, !data.isEmpty else { return }
        _ = data.withUnsafeBytes { raw in
            Darwin.send(socketFD, raw.baseAddress, raw.count, 0)
        }
    }
}
