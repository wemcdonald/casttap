import Foundation

/// Packetizes encrypted Opus audio frames into Google Cast Streaming RTP packets
/// (12-byte RFC 3550 RTP header + 7-byte Cast header + encrypted payload) and retains
/// a recent frame ring buffer for fast RTCP NACK retransmission.
public final class CastRtpPacketizer {
    public static let rtpHeaderLength = 12
    public static let castHeaderLength = 7
    public static let defaultPayloadType: UInt8 = 127
    public static let defaultMaxPayloadSize = 1200

    public struct StoredFrame {
        public let frameId: UInt32
        public let referenceFrameId: UInt32
        public let rtpTimestamp: UInt32
        public let encryptedPayload: Data
        public let isKeyFrame: Bool
        public let maxPacketId: UInt16
    }

    public let ssrc: UInt32
    public let payloadType: UInt8
    public let maxPayloadSize: Int
    public let crypto: CastFrameCrypto

    public private(set) var sequenceNumber: UInt16
    public private(set) var nextFrameId: UInt32 = 0
    public private(set) var totalPacketsSent: UInt32 = 0
    public private(set) var totalOctetsSent: UInt32 = 0

    private let maxStoredFrames: Int
    private var storedFrames: [UInt32: StoredFrame] = [:]

    public init(
        ssrc: UInt32,
        payloadType: UInt8 = CastRtpPacketizer.defaultPayloadType,
        crypto: CastFrameCrypto,
        initialSequenceNumber: UInt16 = UInt16.random(in: 0...UInt16.max),
        maxPayloadSize: Int = CastRtpPacketizer.defaultMaxPayloadSize,
        maxStoredFrames: Int = 256
    ) {
        self.ssrc = ssrc
        self.payloadType = payloadType
        self.crypto = crypto
        self.sequenceNumber = initialSequenceNumber
        self.maxPayloadSize = max(256, maxPayloadSize)
        self.maxStoredFrames = max(32, maxStoredFrames)
    }

    /// Encrypts and packetizes an independent audio frame (Opus).
    /// Returns the assigned `frameId` and all RTP packets to send over UDP.
    public func packetizeAudioFrame(
        opusPayload: Data,
        rtpTimestamp: UInt32
    ) -> (frameId: UInt32, packets: [Data]) {
        let frameId = nextFrameId
        nextFrameId &+= 1

        let encrypted = crypto.encrypt(opusPayload, frameId: frameId)
        let packetCount = max(1, (encrypted.count + maxPayloadSize - 1) / maxPayloadSize)
        let maxPacketId = UInt16(packetCount - 1)

        let stored = StoredFrame(
            frameId: frameId,
            referenceFrameId: frameId,
            rtpTimestamp: rtpTimestamp,
            encryptedPayload: encrypted,
            isKeyFrame: true,
            maxPacketId: maxPacketId
        )
        storeFrame(stored)

        var packets: [Data] = []
        packets.reserveCapacity(packetCount)
        for pid in 0..<packetCount {
            let pkt = buildPacket(for: stored, packetId: UInt16(pid))
            packets.append(pkt)
            totalPacketsSent &+= 1
            totalOctetsSent &+= UInt32(pkt.count - Self.rtpHeaderLength)
        }
        return (frameId, packets)
    }

    /// Builds retransmission packet(s) for a receiver RTCP Cast Feedback NACK entry.
    /// `packetId == 0xFFFF` means all packets of the frame were lost.
    public func buildRetransmissionPackets(
        truncatedFrameId: UInt8,
        packetId: UInt16,
        bitmask: UInt8
    ) -> [Data] {
        guard let frame = findRecentFrame(matchingTruncatedId: truncatedFrameId) else {
            return []
        }

        if packetId == 0xFFFF {
            var packets: [Data] = []
            for pid in 0...Int(frame.maxPacketId) {
                let pkt = buildPacket(for: frame, packetId: UInt16(pid))
                packets.append(pkt)
                totalPacketsSent &+= 1
                totalOctetsSent &+= UInt32(pkt.count - Self.rtpHeaderLength)
            }
            return packets
        }

        var packetIds: [UInt16] = []
        if packetId <= frame.maxPacketId {
            packetIds.append(packetId)
        }
        for bit in 0..<8 {
            if (bitmask & (1 << bit)) != 0 {
                let extra = packetId &+ UInt16(bit + 1)
                if extra <= frame.maxPacketId {
                    packetIds.append(extra)
                }
            }
        }

        var packets: [Data] = []
        for pid in packetIds {
            let pkt = buildPacket(for: frame, packetId: pid)
            packets.append(pkt)
            totalPacketsSent &+= 1
            totalOctetsSent &+= UInt32(pkt.count - Self.rtpHeaderLength)
        }
        return packets
    }

    /// Purges stored frames up to and including the receiver's acknowledged checkpoint frame.
    public func purgeAcknowledgedFrames(upToTruncatedFrameId checkpoint: UInt8) {
        guard let ackFrame = findRecentFrame(matchingTruncatedId: checkpoint) else { return }
        let threshold = ackFrame.frameId
        for key in storedFrames.keys where isFrame(key, lessThanOrEqual: threshold) {
            storedFrames.removeValue(forKey: key)
        }
    }

    // MARK: - Internal Packet Builder

    private func buildPacket(for frame: StoredFrame, packetId: UInt16) -> Data {
        let start = Int(packetId) * maxPayloadSize
        let end = min(start + maxPayloadSize, frame.encryptedPayload.count)
        let payloadSlice: Data.SubSequence
        if start < frame.encryptedPayload.count {
            payloadSlice = frame.encryptedPayload[start..<end]
        } else {
            payloadSlice = frame.encryptedPayload[frame.encryptedPayload.endIndex..<frame.encryptedPayload.endIndex]
        }

        let seq = sequenceNumber
        sequenceNumber &+= 1

        let isLastPacket = (packetId == frame.maxPacketId)
        let totalLen = Self.rtpHeaderLength + Self.castHeaderLength + payloadSlice.count
        var out = Data(capacity: totalLen)

        // --- Standard 12-byte RTP Header ---
        // Byte 0: V=2 (10), P=0, X=0, CC=0 -> 0x80
        out.append(0x80)
        // Byte 1: Marker bit (last packet of frame) | Payload Type (7-bit)
        out.append((isLastPacket ? 0x80 : 0x00) | (payloadType & 0x7F))
        // Bytes 2..3: Sequence Number (big-endian)
        appendBE(seq, to: &out)
        // Bytes 4..7: RTP Timestamp (big-endian)
        appendBE(frame.rtpTimestamp, to: &out)
        // Bytes 8..11: SSRC (big-endian)
        appendBE(ssrc, to: &out)

        // --- 7-byte Cast Header ---
        // Byte 12: bit7=isKeyFrame (0x80), bit6=hasReferenceFrameId (0x40), bits0..5=extensionCount (0)
        let castFlags: UInt8 = (frame.isKeyFrame ? 0x80 : 0x00) | 0x40
        out.append(castFlags)
        // Byte 13: Truncated Frame ID (lower 8 bits)
        out.append(UInt8(frame.frameId & 0xFF))
        // Bytes 14..15: Packet ID (big-endian)
        appendBE(packetId, to: &out)
        // Bytes 16..17: Max Packet ID (big-endian)
        appendBE(frame.maxPacketId, to: &out)
        // Byte 18: Truncated Reference Frame ID (lower 8 bits)
        out.append(UInt8(frame.referenceFrameId & 0xFF))

        // --- Encrypted Payload ---
        out.append(payloadSlice)
        return out
    }

    private func storeFrame(_ frame: StoredFrame) {
        storedFrames[frame.frameId] = frame
        if storedFrames.count > maxStoredFrames {
            let cutoff = frame.frameId &- UInt32(maxStoredFrames)
            for key in storedFrames.keys where isFrame(key, lessThanOrEqual: cutoff) {
                storedFrames.removeValue(forKey: key)
            }
        }
    }

    private func findRecentFrame(matchingTruncatedId truncated: UInt8) -> StoredFrame? {
        var best: StoredFrame?
        for (fid, frame) in storedFrames where UInt8(fid & 0xFF) == truncated {
            if let current = best {
                if !isFrame(fid, lessThanOrEqual: current.frameId) {
                    best = frame
                }
            } else {
                best = frame
            }
        }
        return best
    }

    private func isFrame(_ a: UInt32, lessThanOrEqual b: UInt32) -> Bool {
        let diff = b &- a
        return diff < 0x8000_0000
    }

    private func appendBE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }
}
