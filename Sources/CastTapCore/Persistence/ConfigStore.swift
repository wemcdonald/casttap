import Foundation

public final class ConfigStore {
    public let fileURL: URL

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.fileURL = appSupport
                .appendingPathComponent("CastTap", isDirectory: true)
                .appendingPathComponent("config.json")
        }
    }

    public func load() -> CastTapConfig {
        let decoder = JSONDecoder()
        if FileManager.default.fileExists(atPath: fileURL.path) {
            do {
                let data = try Data(contentsOf: fileURL)
                return try decoder.decode(CastTapConfig.self, from: data)
            } catch {
                return CastTapConfig()
            }
        }

        // One-time seamless migration from legacy CastBridge config if present
        let legacyURL = fileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("CastBridge", isDirectory: true)
            .appendingPathComponent("config.json")
        if FileManager.default.fileExists(atPath: legacyURL.path),
           let data = try? Data(contentsOf: legacyURL),
           let migrated = try? decoder.decode(CastTapConfig.self, from: data) {
            save(migrated)
            return migrated
        }

        return CastTapConfig()
    }

    public func save(_ config: CastTapConfig) {
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(config)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            // Non-fatal persistence error
        }
    }
}
