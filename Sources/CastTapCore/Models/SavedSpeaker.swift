import Foundation

public struct SavedSpeaker: Identifiable, Codable, Equatable, Hashable {
    public var id: String
    public var castId: String?
    public var customName: String
    public var discoveredName: String
    public var modelName: String
    public var isGroup: Bool
    public var lastKnownHost: String?
    public var lastKnownPort: UInt16
    public var isManual: Bool
    public var isEnabled: Bool

    public init(
        id: String,
        castId: String?,
        customName: String,
        discoveredName: String,
        modelName: String,
        isGroup: Bool,
        lastKnownHost: String?,
        lastKnownPort: UInt16 = 8009,
        isManual: Bool = false,
        isEnabled: Bool = true
    ) {
        self.id = Self.sanitizeIdentifier(id)
        self.castId = castId
        self.customName = customName
        self.discoveredName = discoveredName
        self.modelName = modelName
        self.isGroup = isGroup
        self.lastKnownHost = lastKnownHost
        self.lastKnownPort = lastKnownPort
        self.isManual = isManual
        self.isEnabled = isEnabled
    }

    public var effectiveDisplayName: String {
        let trimmed = customName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? discoveredName : trimmed
    }

    public var outputDeviceUID: String {
        "com.casttap.output.\(id)"
    }

    public var captureDeviceUID: String {
        "com.casttap.capture.\(id)"
    }

    public static func sanitizeIdentifier(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let result = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return result.isEmpty ? UUID().uuidString.lowercased() : String(result.prefix(64))
    }

    public static func fromDiscovered(_ device: DiscoveredCastDevice, customName: String? = nil) -> SavedSpeaker {
        let chosenName = (customName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? device.friendlyName
        return SavedSpeaker(
            id: sanitizeIdentifier(device.castId),
            castId: device.castId,
            customName: chosenName,
            discoveredName: device.friendlyName,
            modelName: device.modelName,
            isGroup: device.isGroup,
            lastKnownHost: device.host,
            lastKnownPort: device.port,
            isManual: false,
            isEnabled: true
        )
    }
}
