import Foundation

public struct CastMessage: Equatable {
    public enum PayloadType: UInt64, Equatable {
        case string = 0
        case binary = 1
    }

    public var protocolVersion: UInt64 = 0
    public var sourceId: String
    public var destinationId: String
    public var namespace: String
    public var payloadType: PayloadType
    public var payloadUtf8: String?
    public var payloadBinary: Data?

    public init(
        sourceId: String,
        destinationId: String,
        namespace: String,
        payloadUtf8: String
    ) {
        self.protocolVersion = 0
        self.sourceId = sourceId
        self.destinationId = destinationId
        self.namespace = namespace
        self.payloadType = .string
        self.payloadUtf8 = payloadUtf8
        self.payloadBinary = nil
    }

    public init(
        sourceId: String,
        destinationId: String,
        namespace: String,
        payloadBinary: Data
    ) {
        self.protocolVersion = 0
        self.sourceId = sourceId
        self.destinationId = destinationId
        self.namespace = namespace
        self.payloadType = .binary
        self.payloadUtf8 = nil
        self.payloadBinary = payloadBinary
    }

    public func encode() -> Data {
        var out = Data()
        // Field 1: protocol_version (varint)
        Self.appendTag(fieldNumber: 1, wireType: 0, to: &out)
        Self.appendVarint(protocolVersion, to: &out)

        // Field 2: source_id (string)
        Self.appendString(sourceId, fieldNumber: 2, to: &out)

        // Field 3: destination_id (string)
        Self.appendString(destinationId, fieldNumber: 3, to: &out)

        // Field 4: namespace (string)
        Self.appendString(namespace, fieldNumber: 4, to: &out)

        // Field 5: payload_type (varint)
        Self.appendTag(fieldNumber: 5, wireType: 0, to: &out)
        Self.appendVarint(payloadType.rawValue, to: &out)

        // Field 6: payload_utf8 (optional string)
        if let utf8 = payloadUtf8 {
            Self.appendString(utf8, fieldNumber: 6, to: &out)
        }

        // Field 7: payload_binary (optional bytes)
        if let bin = payloadBinary {
            Self.appendBytes(bin, fieldNumber: 7, to: &out)
        }

        return out
    }

    /// Encode with Cast v2 4-byte big-endian length prefix.
    public func encodeFramed() -> Data {
        let body = encode()
        var lengthBE = UInt32(body.count).bigEndian
        var framed = Data(capacity: 4 + body.count)
        withUnsafeBytes(of: &lengthBE) { framed.append(contentsOf: $0) }
        framed.append(body)
        return framed
    }

    public enum DecodeError: Error, Equatable {
        case truncated
        case malformedVarint
        case invalidUTF8
        case unsupportedWireType(UInt64)
        case missingRequiredField
    }

    public static func decode(from data: Data) throws -> CastMessage {
        var idx = data.startIndex
        var protocolVersion: UInt64 = 0
        var sourceId: String?
        var destinationId: String?
        var namespace: String?
        var payloadType: PayloadType = .string
        var payloadUtf8: String?
        var payloadBinary: Data?

        while idx < data.endIndex {
            let tag = try readVarint(from: data, index: &idx)
            let fieldNumber = tag >> 3
            let wireType = tag & 0x07

            switch (fieldNumber, wireType) {
            case (1, 0):
                protocolVersion = try readVarint(from: data, index: &idx)
            case (2, 2):
                sourceId = try readString(from: data, index: &idx)
            case (3, 2):
                destinationId = try readString(from: data, index: &idx)
            case (4, 2):
                namespace = try readString(from: data, index: &idx)
            case (5, 0):
                let raw = try readVarint(from: data, index: &idx)
                payloadType = PayloadType(rawValue: raw) ?? .string
            case (6, 2):
                payloadUtf8 = try readString(from: data, index: &idx)
            case (7, 2):
                payloadBinary = try readBytes(from: data, index: &idx)
            default:
                try skipField(wireType: wireType, from: data, index: &idx)
            }
        }

        guard let src = sourceId, let dst = destinationId, let ns = namespace else {
            throw DecodeError.missingRequiredField
        }

        var msg: CastMessage
        if payloadType == .binary {
            msg = CastMessage(sourceId: src, destinationId: dst, namespace: ns, payloadBinary: payloadBinary ?? Data())
        } else {
            msg = CastMessage(sourceId: src, destinationId: dst, namespace: ns, payloadUtf8: payloadUtf8 ?? "")
        }
        msg.protocolVersion = protocolVersion
        return msg
    }

    // MARK: - Wire Helpers

    private static func appendTag(fieldNumber: UInt64, wireType: UInt64, to data: inout Data) {
        appendVarint((fieldNumber << 3) | wireType, to: &data)
    }

    private static func appendVarint(_ value: UInt64, to data: inout Data) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        data.append(UInt8(v))
    }

    private static func appendString(_ string: String, fieldNumber: UInt64, to data: inout Data) {
        appendBytes(Data(string.utf8), fieldNumber: fieldNumber, to: &data)
    }

    private static func appendBytes(_ bytes: Data, fieldNumber: UInt64, to data: inout Data) {
        appendTag(fieldNumber: fieldNumber, wireType: 2, to: &data)
        appendVarint(UInt64(bytes.count), to: &data)
        data.append(bytes)
    }

    private static func readVarint(from data: Data, index: inout Data.Index) throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while index < data.endIndex {
            let byte = data[index]
            index = data.index(after: index)
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return result
            }
            shift += 7
            if shift >= 64 {
                throw DecodeError.malformedVarint
            }
        }
        throw DecodeError.truncated
    }

    private static func readBytes(from data: Data, index: inout Data.Index) throws -> Data {
        let len = try readVarint(from: data, index: &index)
        guard len <= UInt64(data.distance(from: index, to: data.endIndex)) else {
            throw DecodeError.truncated
        }
        let end = data.index(index, offsetBy: Int(len))
        let slice = data[index..<end]
        index = end
        return Data(slice)
    }

    private static func readString(from data: Data, index: inout Data.Index) throws -> String {
        let bytes = try readBytes(from: data, index: &index)
        guard let str = String(data: bytes, encoding: .utf8) else {
            throw DecodeError.invalidUTF8
        }
        return str
    }

    private static func skipField(wireType: UInt64, from data: Data, index: inout Data.Index) throws {
        switch wireType {
        case 0:
            _ = try readVarint(from: data, index: &index)
        case 1:
            guard data.distance(from: index, to: data.endIndex) >= 8 else { throw DecodeError.truncated }
            index = data.index(index, offsetBy: 8)
        case 2:
            _ = try readBytes(from: data, index: &index)
        case 5:
            guard data.distance(from: index, to: data.endIndex) >= 4 else { throw DecodeError.truncated }
            index = data.index(index, offsetBy: 4)
        default:
            throw DecodeError.unsupportedWireType(wireType)
        }
    }
}
