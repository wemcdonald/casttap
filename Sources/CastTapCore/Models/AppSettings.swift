import Foundation

public enum CastStreamingProtocol: String, Codable, CaseIterable, Identifiable {
    case castStreaming = "cast_streaming"
    case httpProgressive = "http_progressive"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .castStreaming:
            return "Cast Streaming — Real-Time Opus (~400 ms, Best for Video)"
        case .httpProgressive:
            return "HTTP Progressive — WAV / FLAC / MP3 (Legacy)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .castStreaming:   return "Cast Streaming (Opus)"
        case .httpProgressive: return "HTTP Stream"
        }
    }
}

public enum AudioStreamFormat: String, Codable, CaseIterable, Identifiable {
    case wav = "wav"
    case flac = "flac"
    case mp3_320 = "mp3_320"
    case mp3_192 = "mp3_192"
    case aac_256 = "aac_256"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .wav:     return "WAV 16-bit PCM (Lowest Latency — Best for Video)"
        case .flac:    return "FLAC (Lossless)"
        case .mp3_320: return "MP3 320 kbps (Music)"
        case .mp3_192: return "MP3 192 kbps (Low Bandwidth)"
        case .aac_256: return "AAC 256 kbps (Higher Latency)"
        }
    }

    public var mimeType: String {
        switch self {
        case .wav:               return "audio/wav"
        case .flac:              return "audio/flac"
        case .mp3_320, .mp3_192: return "audio/mpeg"
        case .aac_256:           return "audio/aac"
        }
    }

    public var fileExtension: String {
        switch self {
        case .wav:               return "wav"
        case .flac:              return "flac"
        case .mp3_320, .mp3_192: return "mp3"
        case .aac_256:           return "aac"
        }
    }

    public var requiresFFmpeg: Bool {
        self != .wav
    }
}

public enum IdleDisconnectOption: Int, Codable, CaseIterable, Identifiable {
    case never = 0
    case minutes15 = 15
    case minutes30 = 30
    case minutes60 = 60

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .never:     return "Never while selected"
        case .minutes15: return "After 15 minutes of silence"
        case .minutes30: return "After 30 minutes of silence"
        case .minutes60: return "After 60 minutes of silence"
        }
    }
}

public struct AppSettings: Codable, Equatable {
    public var streamingProtocol: CastStreamingProtocol
    public var castTargetDelayMs: Int
    public var streamFormat: AudioStreamFormat
    public var syncVolume: Bool
    public var idleDisconnect: IdleDisconnectOption
    public var launchAtLogin: Bool
    /// Reported to macOS CoreAudio (kAudioDevicePropertyLatency) so video players
    /// (Safari, Chrome, QuickTime, VLC, IINA) delay video frames to match Cast speaker delay.
    public var videoSyncLatencyMs: Int

    public init(
        streamingProtocol: CastStreamingProtocol = .castStreaming,
        castTargetDelayMs: Int = 400,
        streamFormat: AudioStreamFormat = .wav,
        syncVolume: Bool = true,
        idleDisconnect: IdleDisconnectOption = .minutes30,
        launchAtLogin: Bool = false,
        videoSyncLatencyMs: Int = 450
    ) {
        self.streamingProtocol = streamingProtocol
        self.castTargetDelayMs = max(150, min(1500, castTargetDelayMs))
        self.streamFormat = streamFormat
        self.syncVolume = syncVolume
        self.idleDisconnect = idleDisconnect
        self.launchAtLogin = launchAtLogin
        self.videoSyncLatencyMs = videoSyncLatencyMs
    }

    enum CodingKeys: String, CodingKey {
        case streamingProtocol, castTargetDelayMs, streamFormat, syncVolume, idleDisconnect, launchAtLogin, videoSyncLatencyMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.streamingProtocol = try c.decodeIfPresent(CastStreamingProtocol.self, forKey: .streamingProtocol) ?? .castStreaming
        let decodedDelay = try c.decodeIfPresent(Int.self, forKey: .castTargetDelayMs) ?? 400
        self.castTargetDelayMs = max(150, min(1500, decodedDelay))
        self.streamFormat = try c.decodeIfPresent(AudioStreamFormat.self, forKey: .streamFormat) ?? .wav
        self.syncVolume = try c.decodeIfPresent(Bool.self, forKey: .syncVolume) ?? true
        self.idleDisconnect = try c.decodeIfPresent(IdleDisconnectOption.self, forKey: .idleDisconnect) ?? .minutes30
        self.launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
        self.videoSyncLatencyMs = try c.decodeIfPresent(Int.self, forKey: .videoSyncLatencyMs) ?? 450
    }
}

public struct CastTapConfig: Codable, Equatable {
    public var speakers: [SavedSpeaker]
    public var settings: AppSettings

    public init(speakers: [SavedSpeaker] = [], settings: AppSettings = AppSettings()) {
        self.speakers = speakers
        self.settings = settings
    }
}
