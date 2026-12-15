import Foundation

/// RTCP packet building (Sender Reports) and parsing (Receiver Reports & Cast Feedback NACKs)
/// for Google Cast Streaming.
public enum CastRtcp {
    /// Seconds between NTP epoch (1900-01-01) and Unix epoch (1970-01-01).
    public static let ntpUnixEpochOffset: UInt64 = 2_208_988_800
    public static let payloadTypeSenderReport: UInt8 = 200
    public static let payloadTypeReceiverReport: UInt8 = 201
    public static let payloadTypePSFB: UInt8 = 206
    public static let fmtCastFeedback: UInt8 = 15
    public static let castMagic: UInt32 = 0x4341_5354 // "CAST"

    public struct NackLossField: Equatable {
        public let truncatedFrameId: UInt8
        /// `0xFFFF` means all packets in the frame are lost.
        public let packetId: UInt16
        /// Each bit `i` (0..7) set means `packetId + 1 + i` is also lost.
        public let bitmask: UInt8

        public init(truncatedFrameId: UInt8, packetId: UInt16, bitmask: UInt8) {
            self.truncatedFrameId = truncatedFrameId
            self.packetId = packetId
            self.bitmask = bitmask
        }
    }

    public struct CastFeedback: Equatable {
        public let receiverSsrc: UInt32
        public let mediaSsrc: UInt32
        public let checkpointFrameId: UInt8
        public let currentPlayoutDelayMs: UInt16
        public let lossFields: [NackLossField]
    }

    public struct ReceiverReportBlock: Equatable {
        public let receiverSsrc: UInt32
        public let mediaSsrc: UInt32
        public let fractionLost: UInt8
        public let lastSrTimestamp: UInt32
        public let delaySinceLastSr: UInt32
    }

    public struct IncomingCompound: Equatable {
        public var receiverReports: [ReceiverReportBlock] = []
        public var castFeedbacks: [CastFeedback] = []
    }

    /// Converts a wall-clock `Date` to an NTP 64-bit timestamp `(seconds, fraction)`.
    public static func ntpTimestamp(for date: Date = Date()) -> (seconds: UInt32, fraction: UInt32) {
        let unixSeconds = date.timeIntervalSince1970
        let wholeUnix = floor(unixSeconds)
        let frac = unixSeconds - wholeUnix
        let ntpSec = UInt64(max(0, wholeUnix)) + ntpUnixEpochOffset
        let ntpFrac = UInt32(min(Double(UInt32.max), max(0.0, frac * 4_294_967_296.0)))
        return (UInt32(truncatingIfNeeded: ntpSec), ntpFrac)
    }

    /// Middle 32 bits of an NTP 64-bit timestamp (used for RFC 3550 `LSR` RTT calculation).
    public static func compactNtp(seconds: UInt32, fraction: UInt32) -> UInt32 {
        ((seconds & 0xFFFF) << 16) | (fraction >> 16)
    }

    /// Builds a 28-byte RFC 3550 RTCP Sender Report (`PT = 200`).
    public static func buildSenderReport(
        senderSsrc: UInt32,
        ntpSeconds: UInt32,
        ntpFraction: UInt32,
        rtpTimestamp: UInt32,
        packetCount: UInt32,
        octetCount: UInt32
    ) -> Data {
        var out = Data(capacity: 28)
        out.append(0x80) // V=2, P=0, RC=0
        out.append(payloadTypeSenderReport) // PT=200
        appendBE(UInt16(6), to: &out) // length in 32-bit words minus 1 = (28/4) - 1 = 6
        appendBE(senderSsrc, to: &out)
        appendBE(ntpSeconds, to: &out)
        appendBE(ntpFraction, to: &out)
        appendBE(rtpTimestamp, to: &out)
        appendBE(packetCount, to: &out)
        appendBE(octetCount, to: &out)
        return out
    }

    /// Parses an incoming compound RTCP UDP datagram from a Cast Streaming receiver.
    public static func parseCompoundPacket(_ data: Data) -> IncomingCompound {
        var result = IncomingCompound()
        var offset = data.startIndex

        while offset + 4 <= data.endIndex {
            let b0 = data[offset]
            let version = b0 >> 6
            guard version == 2 else { break }

            let fmtOrCount = b0 & 0x1F
            let pt = data[offset + 1]
            let lengthWords = readBEUInt16(data, at: offset + 2)
            let packetBytes = (Int(lengthWords) + 1) * 4
            let nextOffset = offset + packetBytes
            guard nextOffset <= data.endIndex else { break }

            if pt == payloadTypeReceiverReport, offset + 8 <= nextOffset {
                let receiverSsrc = readBEUInt32(data, at: offset + 4)
                var rbOffset = offset + 8
                for _ in 0..<Int(fmtOrCount) {
                    guard rbOffset + 24 <= nextOffset else { break }
                    let mediaSsrc = readBEUInt32(data, at: rbOffset)
                    let fractionLost = data[rbOffset + 4]
                    let lsr = readBEUInt32(data, at: rbOffset + 16)
                    let dlsr = readBEUInt32(data, at: rbOffset + 20)
                    result.receiverReports.append(ReceiverReportBlock(
                        receiverSsrc: receiverSsrc,
                        mediaSsrc: mediaSsrc,
                        fractionLost: fractionLost,
                        lastSrTimestamp: lsr,
                        delaySinceLastSr: dlsr
                    ))
                    rbOffset += 24
                }
            } else if pt == payloadTypePSFB,
                      fmtOrCount == fmtCastFeedback,
                      offset + 20 <= nextOffset {
                let receiverSsrc = readBEUInt32(data, at: offset + 4)
                let mediaSsrc = readBEUInt32(data, at: offset + 8)
                let magic = readBEUInt32(data, at: offset + 12)
                if magic == castMagic {
                    let checkpointFrameId = data[offset + 16]
                    let lossCount = Int(data[offset + 17])
                    let playoutDelayMs = readBEUInt16(data, at: offset + 18)

                    var losses: [NackLossField] = []
                    losses.reserveCapacity(lossCount)
                    var lossOffset = offset + 20
                    for _ in 0..<lossCount {
                        guard lossOffset + 4 <= nextOffset else { break }
                        let fid = data[lossOffset]
                        let pid = readBEUInt16(data, at: lossOffset + 1)
                        let mask = data[lossOffset + 3]
                        losses.append(NackLossField(truncatedFrameId: fid, packetId: pid, bitmask: mask))
                        lossOffset += 4
                    }

                    result.castFeedbacks.append(CastFeedback(
                        receiverSsrc: receiverSsrc,
                        mediaSsrc: mediaSsrc,
                        checkpointFrameId: checkpointFrameId,
                        currentPlayoutDelayMs: playoutDelayMs,
                        lossFields: losses
                    ))
                }
            }

            offset = nextOffset
        }

        return result
    }

    // MARK: - Byte Helpers

    private static func appendBE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func readBEUInt16(_ data: Data, at index: Data.Index) -> UInt16 {
        (UInt16(data[index]) << 8) | UInt16(data[index + 1])
    }

    private static func readBEUInt32(_ data: Data, at index: Data.Index) -> UInt32 {
        (UInt32(data[index]) << 24)
        | (UInt32(data[index + 1]) << 16)
        | (UInt32(data[index + 2]) << 8)
        | UInt32(data[index + 3])
    }
}
