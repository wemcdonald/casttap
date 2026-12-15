import Foundation
import Testing
@testable import CastTapCore

@Suite("CastProtobuf Tests")
struct CastProtobufTests {
    @Test func stringMessageRoundTrip() throws {
        let original = CastMessage(
            sourceId: "sender-0",
            destinationId: "receiver-0",
            namespace: CastNamespace.receiver,
            payloadUtf8: #"{"type":"LAUNCH","appId":"CC1AD845","requestId":1}"#
        )
        let encoded = original.encode()
        let decoded = try CastMessage.decode(from: encoded)
        #expect(decoded == original)
    }

    @Test func binaryMessageRoundTrip() throws {
        let bytes = Data([0x01, 0x02, 0xFE, 0xFF])
        let original = CastMessage(
            sourceId: "sender-1",
            destinationId: "transport-99",
            namespace: CastNamespace.media,
            payloadBinary: bytes
        )
        let encoded = original.encode()
        let decoded = try CastMessage.decode(from: encoded)
        #expect(decoded == original)
    }

    @Test func framedEncodingHasBigEndianLengthPrefix() throws {
        let msg = CastMessage(
            sourceId: "s",
            destinationId: "d",
            namespace: CastNamespace.heartbeat,
            payloadUtf8: #"{"type":"PING"}"#
        )
        let body = msg.encode()
        let framed = msg.encodeFramed()
        #expect(framed.count == body.count + 4)

        let prefixLen = framed.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
        #expect(Int(prefixLen) == body.count)

        let decoded = try CastMessage.decode(from: framed.dropFirst(4))
        #expect(decoded == msg)
    }

    @Test func skipsUnknownFutureFields() throws {
        let msg = CastMessage(
            sourceId: "sender-0",
            destinationId: "receiver-0",
            namespace: CastNamespace.connection,
            payloadUtf8: #"{"type":"CONNECT"}"#
        )
        var encoded = msg.encode()
        encoded.append(contentsOf: [(15 << 3) | 0, 42])
        encoded.append(contentsOf: [0x82, 0x01, 0x03, 0x61, 0x62, 0x63])

        let decoded = try CastMessage.decode(from: encoded)
        #expect(decoded == msg)
    }

    @Test func truncatedDataThrows() {
        let msg = CastMessage(
            sourceId: "sender-0",
            destinationId: "receiver-0",
            namespace: CastNamespace.heartbeat,
            payloadUtf8: #"{"type":"PING"}"#
        )
        let truncated = Data(msg.encode().prefix(6))
        #expect(throws: Error.self) {
            _ = try CastMessage.decode(from: truncated)
        }
    }
}
