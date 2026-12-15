import Foundation

public struct DiscoveredCastDevice: Identifiable, Equatable, Hashable {
    public var id: String { castId }
    public let castId: String
    public let serviceName: String
    public let friendlyName: String
    public let modelName: String
    public let host: String
    public let port: UInt16
    public let capabilities: Int
    public let isGroup: Bool

    public init(
        castId: String,
        serviceName: String,
        friendlyName: String,
        modelName: String,
        host: String,
        port: UInt16,
        capabilities: Int = 0,
        isGroup: Bool? = nil
    ) {
        self.castId = castId
        self.serviceName = serviceName
        self.friendlyName = friendlyName
        self.modelName = modelName
        self.host = host
        self.port = port
        self.capabilities = capabilities
        if let explicit = isGroup {
            self.isGroup = explicit
        } else {
            self.isGroup = Self.detectIsGroup(modelName: modelName, port: port)
        }
    }

    public static func detectIsGroup(modelName: String, port: UInt16) -> Bool {
        if modelName.localizedCaseInsensitiveContains("group") {
            return true
        }
        // Google Cast speaker groups advertise on dynamic ephemeral ports (not 8009)
        if port != 8009 && port != 0 {
            return true
        }
        return false
    }

    public static func parseTXTRecord(
        serviceName: String,
        txtDict: [String: Data],
        host: String,
        port: UInt16
    ) -> DiscoveredCastDevice? {
        func str(_ key: String) -> String? {
            guard let data = txtDict[key] else { return nil }
            return String(data: data, encoding: .utf8)
        }

        let castId = str("id") ?? serviceName
        guard !castId.isEmpty else { return nil }

        let friendlyName = str("fn") ?? serviceName
        let modelName = str("md") ?? "Google Cast Device"
        let capabilities = Int(str("ca") ?? "0") ?? 0

        return DiscoveredCastDevice(
            castId: castId,
            serviceName: serviceName,
            friendlyName: friendlyName,
            modelName: modelName,
            host: host,
            port: port,
            capabilities: capabilities
        )
    }
}
