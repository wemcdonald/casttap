import Foundation
import Testing
@testable import CastTapCore

@Suite("Config, Driver Serialization & Discovery Tests")
struct ConfigStoreTests {
    @Test func saveAndLoadRoundTrip() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let configURL = tempDir.appendingPathComponent("config.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ConfigStore(fileURL: configURL)
        let group = SavedSpeaker(
            id: "grp-living-room",
            castId: "a1b2c3d4-group-uuid",
            customName: "Living Room Stereo",
            discoveredName: "Nest Stereo Group",
            modelName: "Google Cast Group",
            isGroup: true,
            lastKnownHost: "192.168.1.42",
            lastKnownPort: 42123,
            isManual: false,
            isEnabled: true
        )
        let settings = AppSettings(
            streamFormat: .flac,
            syncVolume: true,
            idleDisconnect: .minutes15,
            launchAtLogin: true
        )
        let expected = CastTapConfig(speakers: [group], settings: settings)

        store.save(expected)
        let reloaded = store.load()
        #expect(reloaded == expected)
    }

    @Test func customNameFallsBackToDiscoveredNameWhenBlank() {
        let speaker = SavedSpeaker(
            id: "nest-1",
            castId: "uuid-1",
            customName: "   ",
            discoveredName: "Office Nest Pair",
            modelName: "Nest Audio",
            isGroup: false,
            lastKnownHost: "192.168.1.20"
        )
        #expect(speaker.effectiveDisplayName == "Office Nest Pair")
    }

    @Test func driverConfigSerializationExcludesDisabledAndSanitizesNames() {
        let s1 = SavedSpeaker(
            id: "stereo-1",
            castId: "c1",
            customName: "Living Room\tStereo\nPair",
            discoveredName: "Living Room",
            modelName: "Google Cast Group",
            isGroup: true,
            lastKnownHost: "192.168.1.10",
            isEnabled: true
        )
        let s2 = SavedSpeaker(
            id: "kitchen-2",
            castId: "c2",
            customName: "Kitchen",
            discoveredName: "Kitchen",
            modelName: "Nest Mini",
            isGroup: false,
            lastKnownHost: "192.168.1.11",
            isEnabled: false
        )
        let s3 = SavedSpeaker(
            id: "studio-3",
            castId: "c3",
            customName: "Studio Speakers",
            discoveredName: "Studio",
            modelName: "Nest Audio",
            isGroup: false,
            lastKnownHost: nil,
            isEnabled: true
        )

        let serialized = CoreAudioBridge.serializeDriverConfig([s1, s2, s3])
        #expect(serialized == "stereo-1\tLiving Room Stereo Pair\nstudio-3\tStudio Speakers")
    }

    @Test func discoveryTXTParsingForSpeakerGroupAndSingleSpeaker() {
        let groupTxt: [String: Data] = [
            "id": Data("group-uuid-123".utf8),
            "fn": Data("Living Room Stereo".utf8),
            "md": Data("Google Cast Group".utf8),
            "ca": Data("4100".utf8)
        ]
        let group = DiscoveredCastDevice.parseTXTRecord(
            serviceName: "Google-Cast-Group-123",
            txtDict: groupTxt,
            host: "192.168.1.55",
            port: 32089
        )
        #expect(group != nil)
        #expect(group?.castId == "group-uuid-123")
        #expect(group?.friendlyName == "Living Room Stereo")
        #expect(group?.isGroup == true)
        #expect(group?.port == 32089)

        let singleTxt: [String: Data] = [
            "id": Data("nest-audio-456".utf8),
            "fn": Data("Bedroom Nest".utf8),
            "md": Data("Nest Audio".utf8),
            "ca": Data("199172".utf8)
        ]
        let single = DiscoveredCastDevice.parseTXTRecord(
            serviceName: "Nest-Audio-456",
            txtDict: singleTxt,
            host: "192.168.1.56",
            port: 8009
        )
        #expect(single != nil)
        #expect(single?.isGroup == false)
        #expect(single?.port == 8009)
    }
}
