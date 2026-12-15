import Foundation
import CoreAudio
import Combine

public enum CastTapStatus: Equatable {
    case idle
    case waitingForSpeaker(String)
    case connecting(String)
    case buffering(String)
    case streaming(String)
    case idleSuspended(String)
    case error(String)

    public var label: String {
        switch self {
        case .idle:                        return "Idle"
        case .waitingForSpeaker(let name): return "Waiting for \(name)…"
        case .connecting(let name):        return "Connecting to \(name)…"
        case .buffering(let name):         return "Buffering on \(name)…"
        case .streaming(let name):         return "Streaming to \(name)"
        case .idleSuspended(let name):     return "Paused (idle) — \(name)"
        case .error(let msg):              return msg
        }
    }

    public var isActive: Bool {
        switch self {
        case .connecting, .buffering, .streaming:
            return true
        default:
            return false
        }
    }
}

public final class CastTapCoordinator: ObservableObject {
    @Published public private(set) var savedSpeakers: [SavedSpeaker] = []
    @Published public private(set) var discoveredDevices: [DiscoveredCastDevice] = []
    @Published public var settings: AppSettings = AppSettings()

    @Published public private(set) var isDriverInstalled: Bool = false
    @Published public private(set) var installedDriverVersion: String?
    @Published public private(set) var isFFmpegAvailable: Bool = false
    @Published public private(set) var isOpusAvailable: Bool = false
    @Published public private(set) var activeStreamFormat: AudioStreamFormat = .mp3_320
    @Published public private(set) var activeProtocol: CastStreamingProtocol = .castStreaming
    @Published public private(set) var activeReceiverPlayoutDelayMs: Int?

    @Published public private(set) var selectedSpeakerId: String?
    @Published public private(set) var status: CastTapStatus = .idle
    @Published public private(set) var audioLevel: Float = 0.0
    @Published public private(set) var currentVolume: Float = 0.7
    @Published public private(set) var isMuted: Bool = false

    public let discovery = CastDiscovery()
    public let audioBridge = CoreAudioBridge()

    private let configStore: ConfigStore
    private let httpServer = StreamHTTPServer()
    private let capture = VirtualDeviceCapture()
    private var encoder: AudioEncoder?
    private var castSession: CastSession?
    private var castStreamingSession: CastStreamingSession?
    private var castStreamingUnsupportedSpeakers: Set<String> = []

    private var activeSpeakerId: String?
    private var waitingSpeakerId: String?
    private var idleSuspendedSpeakerId: String?
    private var previousNonCastOutputDeviceID: AudioObjectID = kAudioObjectUnknown
    private var reconnectWorkItem: DispatchWorkItem?
    private var reconnectAttempt: Int = 0
    private var idleCheckTimer: Timer?
    private var lastAudioSignalDate: Date = Date()
    private var suppressVolumeEchoUntil: Date = .distantPast
    private var isStarted = false
    private let clientStateLock = NSLock()
    private var hasConnectedStreamClient = false

    public init(configStore: ConfigStore = ConfigStore()) {
        self.configStore = configStore
        let loaded = configStore.load()
        self.savedSpeakers = loaded.speakers
        self.settings = loaded.settings
        self.isFFmpegAvailable = AudioEncoder.findFFmpeg() != nil
        self.isOpusAvailable = OpusFrameEncoder.isAvailable
        self.activeStreamFormat = (loaded.settings.streamFormat.requiresFFmpeg && !self.isFFmpegAvailable)
            ? .wav
            : loaded.settings.streamFormat
        self.activeProtocol = (loaded.settings.streamingProtocol == .castStreaming && self.isOpusAvailable)
            ? .castStreaming
            : .httpProgressive
    }

    // MARK: - Lifecycle

    public func start() {
        guard !isStarted else { return }
        isStarted = true

        refreshDriverState()
        setupCallbacks()

        httpServer.start { [weak self] _ in
            DispatchQueue.main.async {
                self?.evaluateInitialOutputSelection()
            }
        }

        discovery.start()
        audioBridge.startMonitoring()

        if isDriverInstalled {
            syncSpeakersToDriver()
        }

        idleCheckTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            self?.checkIdleTimeout()
        }
    }

    public func stop() {
        guard isStarted else { return }
        isStarted = false
        idleCheckTimer?.invalidate()
        idleCheckTimer = nil
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        stopActiveStream(clearWaiting: true)
        audioBridge.stopMonitoring()
        discovery.stop()
        httpServer.stop()
    }

    public func refreshDriverState() {
        let installed = audioBridge.isDriverInstalled()
        let version = audioBridge.installedDriverVersion()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isDriverInstalled = installed
            self.installedDriverVersion = version
            if self.isStarted {
                self.audioBridge.startMonitoring()
            }
            if installed {
                self.syncSpeakersToDriver()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.evaluateInitialOutputSelection()
                }
            }
        }
    }

    public func refreshDiscovery() {
        discovery.refresh()
    }

    // MARK: - Speaker Management (Settings)

    public func addDiscoveredSpeaker(_ device: DiscoveredCastDevice, customName: String? = nil) {
        if let idx = savedSpeakers.firstIndex(where: { $0.castId == device.castId }) {
            savedSpeakers[idx].isEnabled = true
            savedSpeakers[idx].lastKnownHost = device.host
            savedSpeakers[idx].lastKnownPort = device.port
            savedSpeakers[idx].discoveredName = device.friendlyName
            savedSpeakers[idx].modelName = device.modelName
            savedSpeakers[idx].isGroup = device.isGroup
            if let customName, !customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                savedSpeakers[idx].customName = customName.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } else {
            let speaker = SavedSpeaker.fromDiscovered(device, customName: customName)
            savedSpeakers.append(speaker)
        }
        persistAndSyncDriver()
    }

    public func addManualSpeaker(name: String, host: String, port: UInt16, isGroup: Bool) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedHost.isEmpty else { return }
        let speaker = SavedSpeaker(
            id: "manual-\(UUID().uuidString.prefix(8).lowercased())",
            castId: nil,
            customName: trimmedName,
            discoveredName: trimmedName,
            modelName: isGroup ? "Google Cast Group" : "Google Cast Speaker",
            isGroup: isGroup,
            lastKnownHost: trimmedHost,
            lastKnownPort: port,
            isManual: true,
            isEnabled: true
        )
        savedSpeakers.append(speaker)
        persistAndSyncDriver()
    }

    public func renameSpeaker(id: String, newName: String) {
        guard let idx = savedSpeakers.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        savedSpeakers[idx].customName = trimmed.isEmpty ? savedSpeakers[idx].discoveredName : trimmed
        persistAndSyncDriver()
    }

    public func setSpeakerEnabled(id: String, enabled: Bool) {
        guard let idx = savedSpeakers.firstIndex(where: { $0.id == id }) else { return }
        savedSpeakers[idx].isEnabled = enabled
        if !enabled && (activeSpeakerId == id || waitingSpeakerId == id) {
            stopActiveStream(clearWaiting: true)
            selectedSpeakerId = nil
        }
        persistAndSyncDriver()
    }

    public func removeSpeaker(id: String) {
        if activeSpeakerId == id || waitingSpeakerId == id {
            stopActiveStream(clearWaiting: true)
            selectedSpeakerId = nil
        }
        savedSpeakers.removeAll { $0.id == id }
        persistAndSyncDriver()
    }

    public func updateSettings(_ transform: (inout AppSettings) -> Void) {
        let oldProtocol = settings.streamingProtocol
        let oldTargetDelay = settings.castTargetDelayMs
        let oldFormat = settings.streamFormat
        let oldLatency = settings.videoSyncLatencyMs
        transform(&settings)
        configStore.save(CastTapConfig(speakers: savedSpeakers, settings: settings))
        isFFmpegAvailable = AudioEncoder.findFFmpeg() != nil
        isOpusAvailable = OpusFrameEncoder.isAvailable
        activeStreamFormat = (settings.streamFormat.requiresFFmpeg && !isFFmpegAvailable)
            ? .wav
            : settings.streamFormat

        if oldLatency != settings.videoSyncLatencyMs {
            audioBridge.syncLatencyMs(settings.videoSyncLatencyMs)
        }

        if oldProtocol != settings.streamingProtocol {
            castStreamingUnsupportedSpeakers.removeAll()
        }

        // Restart stream cleanly if protocol, target delay, or HTTP format changed while streaming
        let streamConfigChanged = (oldProtocol != settings.streamingProtocol)
            || (oldTargetDelay != settings.castTargetDelayMs && settings.streamingProtocol == .castStreaming)
            || (oldFormat != settings.streamFormat && settings.streamingProtocol == .httpProgressive)
        if streamConfigChanged, let activeId = activeSpeakerId,
           let speaker = savedSpeakers.first(where: { $0.id == activeId }) {
            startStreaming(to: speaker)
        }
    }

    // MARK: - Online / Discovery Matching

    public func liveDevice(for speaker: SavedSpeaker) -> DiscoveredCastDevice? {
        if let castId = speaker.castId,
           let match = discoveredDevices.first(where: { $0.castId == castId }) {
            return match
        }
        return discoveredDevices.first(where: {
            $0.friendlyName.caseInsensitiveCompare(speaker.discoveredName) == .orderedSame
        })
    }

    public func isSpeakerOnline(_ speaker: SavedSpeaker) -> Bool {
        if liveDevice(for: speaker) != nil {
            return true
        }
        return speaker.isManual && (speaker.lastKnownHost?.isEmpty == false)
    }

    public func isDeviceSaved(_ device: DiscoveredCastDevice) -> Bool {
        savedSpeakers.contains(where: { $0.castId == device.castId })
    }

    // MARK: - User Actions (Menu Bar)

    public func selectSpeaker(_ speaker: SavedSpeaker) {
        guard speaker.isEnabled else { return }

        // Remember current non-CastTap system output so Disconnect can restore it
        let currentDefault = audioBridge.defaultOutputDeviceID()
        let currentUID = audioBridge.deviceUID(forDeviceID: currentDefault)
        if audioBridge.speakerId(fromOutputDeviceUID: currentUID) == nil && currentDefault != kAudioObjectUnknown {
            previousNonCastOutputDeviceID = currentDefault
        }

        if let outDevID = audioBridge.deviceID(forUID: speaker.outputDeviceUID) {
            audioBridge.setDefaultOutputDevice(outDevID)
        }

        selectedSpeakerId = speaker.id
        idleSuspendedSpeakerId = nil
        activateSpeaker(speaker)
    }

    public func disconnectAndRestoreOutput() {
        stopActiveStream(clearWaiting: true)
        idleSuspendedSpeakerId = nil
        selectedSpeakerId = nil

        if previousNonCastOutputDeviceID != kAudioObjectUnknown {
            audioBridge.setDefaultOutputDevice(previousNonCastOutputDeviceID)
        }
    }

    public func reconnectSelectedSpeaker() {
        guard let id = selectedSpeakerId,
              let speaker = savedSpeakers.first(where: { $0.id == id }) else { return }
        idleSuspendedSpeakerId = nil
        activateSpeaker(speaker)
    }

    public func setVolumeFromUI(_ volume: Float) {
        let clamped = max(0.0, min(1.0, volume))
        currentVolume = clamped
        suppressVolumeEchoUntil = Date().addingTimeInterval(0.35)
        if let id = selectedSpeakerId,
           let speaker = savedSpeakers.first(where: { $0.id == id }),
           let outDevID = audioBridge.deviceID(forUID: speaker.outputDeviceUID) {
            audioBridge.setOutputVolume(clamped, forDeviceID: outDevID)
        }
        if settings.syncVolume {
            castSession?.setVolume(clamped)
            castStreamingSession?.setVolume(clamped)
        }
    }

    public func setMutedFromUI(_ muted: Bool) {
        isMuted = muted
        suppressVolumeEchoUntil = Date().addingTimeInterval(0.35)
        if let id = selectedSpeakerId,
           let speaker = savedSpeakers.first(where: { $0.id == id }),
           let outDevID = audioBridge.deviceID(forUID: speaker.outputDeviceUID) {
            audioBridge.setOutputMute(muted, forDeviceID: outDevID)
        }
        if settings.syncVolume {
            castSession?.setMuted(muted)
            castStreamingSession?.setMuted(muted)
        }
    }

    // MARK: - Internal Orchestration

    private func setupCallbacks() {
        discovery.onDevicesChanged = { [weak self] devices in
            DispatchQueue.main.async {
                self?.handleDiscoveredDevicesUpdated(devices)
            }
        }

        audioBridge.onDefaultOutputChanged = { [weak self] deviceID, uid in
            DispatchQueue.main.async {
                self?.handleDefaultOutputChanged(deviceID: deviceID, uid: uid)
            }
        }

        audioBridge.onDevicesListChanged = { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                let wasInstalled = self.isDriverInstalled
                self.isDriverInstalled = self.audioBridge.isDriverInstalled()
                self.installedDriverVersion = self.audioBridge.installedDriverVersion()
                if self.isDriverInstalled && !wasInstalled {
                    self.syncSpeakersToDriver()
                } else if self.isDriverInstalled {
                    self.audioBridge.refreshDeviceListeners(for: self.savedSpeakers)
                }
            }
        }

        audioBridge.onDeviceRunningChanged = { [weak self] speakerId, isRunning in
            DispatchQueue.main.async {
                self?.handleDeviceRunningChanged(speakerId: speakerId, isRunning: isRunning)
            }
        }

        audioBridge.onDeviceVolumeChanged = { [weak self] speakerId, volume in
            DispatchQueue.main.async {
                guard let self, self.selectedSpeakerId == speakerId else { return }
                self.currentVolume = volume
                if self.settings.syncVolume && Date() > self.suppressVolumeEchoUntil {
                    self.castSession?.setVolume(volume)
                    self.castStreamingSession?.setVolume(volume)
                }
            }
        }

        audioBridge.onDeviceMuteChanged = { [weak self] speakerId, muted in
            DispatchQueue.main.async {
                guard let self, self.selectedSpeakerId == speakerId else { return }
                self.isMuted = muted
                if self.settings.syncVolume && Date() > self.suppressVolumeEchoUntil {
                    self.castSession?.setMuted(muted)
                    self.castStreamingSession?.setMuted(muted)
                }
            }
        }
    }

    private func persistAndSyncDriver() {
        configStore.save(CastTapConfig(speakers: savedSpeakers, settings: settings))
        syncSpeakersToDriver()
    }

    private func syncSpeakersToDriver() {
        guard audioBridge.isDriverInstalled() else { return }
        audioBridge.syncVirtualDevices(savedSpeakers)
        audioBridge.syncLatencyMs(settings.videoSyncLatencyMs)
        // CoreAudio publishes updated device objects asynchronously; refresh listeners shortly after
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            self.audioBridge.refreshDeviceListeners(for: self.savedSpeakers)
        }
    }

    private func evaluateInitialOutputSelection() {
        let devID = audioBridge.defaultOutputDeviceID()
        let uid = audioBridge.deviceUID(forDeviceID: devID)
        handleDefaultOutputChanged(deviceID: devID, uid: uid)
    }

    private func handleDiscoveredDevicesUpdated(_ devices: [DiscoveredCastDevice]) {
        discoveredDevices = devices

        // Update cached host/port/model for matching saved speakers (preserving customName!)
        var changed = false
        for i in savedSpeakers.indices {
            if let live = liveDevice(for: savedSpeakers[i]) {
                if savedSpeakers[i].lastKnownHost != live.host ||
                   savedSpeakers[i].lastKnownPort != live.port ||
                   savedSpeakers[i].discoveredName != live.friendlyName ||
                   savedSpeakers[i].modelName != live.modelName ||
                   savedSpeakers[i].isGroup != live.isGroup {
                    savedSpeakers[i].lastKnownHost = live.host
                    savedSpeakers[i].lastKnownPort = live.port
                    savedSpeakers[i].discoveredName = live.friendlyName
                    savedSpeakers[i].modelName = live.modelName
                    savedSpeakers[i].isGroup = live.isGroup
                    changed = true
                }
            }
        }
        if changed {
            configStore.save(CastTapConfig(speakers: savedSpeakers, settings: settings))
        }

        // If we were waiting for an offline speaker to come online, start streaming immediately!
        if let waitId = waitingSpeakerId,
           let speaker = savedSpeakers.first(where: { $0.id == waitId }),
           isSpeakerOnline(speaker) {
            startStreaming(to: speaker)
        }
    }

    private func handleDefaultOutputChanged(deviceID: AudioObjectID, uid: String?) {
        if let speakerId = audioBridge.speakerId(fromOutputDeviceUID: uid),
           let speaker = savedSpeakers.first(where: { $0.id == speakerId && $0.isEnabled }) {
            selectedSpeakerId = speaker.id
            if let vol = audioBridge.outputVolume(forDeviceID: deviceID) {
                currentVolume = vol
            }
            if let muted = audioBridge.outputMute(forDeviceID: deviceID) {
                isMuted = muted
            }
            if activeSpeakerId != speaker.id {
                idleSuspendedSpeakerId = nil
                activateSpeaker(speaker)
            }
        } else {
            if deviceID != kAudioObjectUnknown {
                previousNonCastOutputDeviceID = deviceID
            }
            // Switched macOS output away from our virtual devices
            if let currentActive = activeSpeakerId ?? waitingSpeakerId {
                let stillRunning = savedSpeakers
                    .first(where: { $0.id == currentActive })
                    .flatMap { audioBridge.deviceID(forUID: $0.outputDeviceUID) }
                    .map { audioBridge.isDeviceRunningSomewhere($0) } ?? false
                if !stillRunning {
                    stopActiveStream(clearWaiting: true)
                    idleSuspendedSpeakerId = nil
                    selectedSpeakerId = nil
                }
            } else {
                selectedSpeakerId = nil
            }
        }
    }

    private func handleDeviceRunningChanged(speakerId: String, isRunning: Bool) {
        if isRunning {
            lastAudioSignalDate = Date()
            if idleSuspendedSpeakerId == speakerId,
               let speaker = savedSpeakers.first(where: { $0.id == speakerId && $0.isEnabled }) {
                idleSuspendedSpeakerId = nil
                activateSpeaker(speaker)
                return
            }
            if activeSpeakerId == nil && waitingSpeakerId == nil,
               let speaker = savedSpeakers.first(where: { $0.id == speakerId && $0.isEnabled }) {
                selectedSpeakerId = speaker.id
                activateSpeaker(speaker)
            }
        } else {
            // If an app stopped playing directly to a non-default virtual device, stop casting
            let defaultUID = audioBridge.deviceUID(forDeviceID: audioBridge.defaultOutputDeviceID())
            let defaultSpeakerId = audioBridge.speakerId(fromOutputDeviceUID: defaultUID)
            if defaultSpeakerId != speakerId && (activeSpeakerId == speakerId || waitingSpeakerId == speakerId) {
                stopActiveStream(clearWaiting: true)
                selectedSpeakerId = nil
            }
        }
    }

    private func activateSpeaker(_ speaker: SavedSpeaker) {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        reconnectAttempt = 0

        if isSpeakerOnline(speaker) {
            startStreaming(to: speaker)
        } else {
            stopActiveStream(clearWaiting: false)
            waitingSpeakerId = speaker.id
            status = .waitingForSpeaker(speaker.effectiveDisplayName)
        }
    }

    private func startStreaming(to speaker: SavedSpeaker) {
        stopActiveStream(clearWaiting: true)

        let resolved = liveDevice(for: speaker)
        guard let host = resolved?.host ?? speaker.lastKnownHost, !host.isEmpty else {
            waitingSpeakerId = speaker.id
            status = .waitingForSpeaker(speaker.effectiveDisplayName)
            return
        }
        let port = resolved?.port ?? speaker.lastKnownPort

        guard let captureDevID = audioBridge.deviceID(forUID: speaker.captureDeviceUID) else {
            status = .error("Virtual audio driver not ready. Install driver in Settings.")
            return
        }

        isOpusAvailable = OpusFrameEncoder.isAvailable
        let useCastStreaming = settings.streamingProtocol == .castStreaming
            && isOpusAvailable
            && !castStreamingUnsupportedSpeakers.contains(speaker.id)

        if useCastStreaming {
            startCastStreaming(to: speaker, host: host, port: port, captureDevID: captureDevID)
        } else {
            startHTTPProgressiveStreaming(to: speaker, host: host, port: port, captureDevID: captureDevID)
        }
    }

    private func startCastStreaming(
        to speaker: SavedSpeaker,
        host: String,
        port: UInt16,
        captureDevID: AudioDeviceID
    ) {
        activeProtocol = .castStreaming
        activeReceiverPlayoutDelayMs = nil

        let session = CastStreamingSession(
            host: host,
            port: port,
            targetDelayMs: settings.castTargetDelayMs
        )
        session.delegate = self

        capture.onAudioPCM = { [weak session] pcmData in
            session?.pushFloat32PCM(pcmData)
        }
        capture.onAudioLevel = { [weak self] level, hasSignal in
            DispatchQueue.main.async {
                guard let self else { return }
                self.audioLevel = level
                if hasSignal {
                    self.lastAudioSignalDate = Date()
                }
            }
        }

        guard capture.start(captureDeviceID: captureDevID) else {
            session.delegate = nil
            status = .error("Microphone/audio capture permission needed in System Settings.")
            return
        }

        lastAudioSignalDate = Date()
        activeSpeakerId = speaker.id
        waitingSpeakerId = nil
        status = .connecting(speaker.effectiveDisplayName)

        self.castStreamingSession = session
        session.start()
    }

    private func startHTTPProgressiveStreaming(
        to speaker: SavedSpeaker,
        host: String,
        port: UInt16,
        captureDevID: AudioDeviceID
    ) {
        activeProtocol = .httpProgressive
        activeReceiverPlayoutDelayMs = nil

        if httpServer.port == 0 {
            waitingSpeakerId = speaker.id
            status = .connecting(speaker.effectiveDisplayName)
            httpServer.start { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, self.selectedSpeakerId == speaker.id else { return }
                    switch result {
                    case .success:
                        if let fresh = self.savedSpeakers.first(where: { $0.id == speaker.id && $0.isEnabled }) {
                            self.startStreaming(to: fresh)
                        }
                    case .failure(let error):
                        self.status = .error("Stream server error: \(error.localizedDescription)")
                    }
                }
            }
            return
        }

        let enc = AudioEncoder(format: settings.streamFormat)
        activeStreamFormat = enc.effectiveFormat

        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        httpServer.configureStream(token: token, format: enc.effectiveFormat)
        httpServer.headerProvider = { [weak enc] in
            enc?.streamHeaderData() ?? Data()
        }

        guard let streamURL = httpServer.streamURL(forTargetHost: host) else {
            waitingSpeakerId = speaker.id
            status = .waitingForSpeaker(speaker.effectiveDisplayName)
            scheduleReconnect(for: speaker.id)
            return
        }

        clientStateLock.lock()
        hasConnectedStreamClient = false
        clientStateLock.unlock()

        httpServer.onClientCountChanged = { [weak self] count in
            guard let self else { return }
            self.clientStateLock.lock()
            self.hasConnectedStreamClient = (count > 0)
            self.clientStateLock.unlock()
        }

        enc.onEncodedData = { [weak self] chunk in
            self?.httpServer.broadcast(chunk)
        }
        enc.start()
        self.encoder = enc

        capture.onAudioPCM = { [weak self, weak enc] pcmData in
            guard let self else { return }
            self.clientStateLock.lock()
            let connected = self.hasConnectedStreamClient
            self.clientStateLock.unlock()
            guard connected else { return }
            enc?.pushFloat32PCM(pcmData)
        }
        capture.onAudioLevel = { [weak self] level, hasSignal in
            DispatchQueue.main.async {
                guard let self else { return }
                self.audioLevel = level
                if hasSignal {
                    self.lastAudioSignalDate = Date()
                }
            }
        }

        guard capture.start(captureDeviceID: captureDevID) else {
            enc.stop()
            self.encoder = nil
            status = .error("Microphone/audio capture permission needed in System Settings.")
            return
        }

        lastAudioSignalDate = Date()
        activeSpeakerId = speaker.id
        waitingSpeakerId = nil
        status = .connecting(speaker.effectiveDisplayName)

        let session = CastSession(
            host: host,
            port: port,
            streamURL: streamURL,
            mimeType: enc.effectiveFormat.mimeType,
            streamTitle: speaker.effectiveDisplayName
        )
        session.delegate = self
        self.castSession = session
        session.start()
    }

    private func stopActiveStream(clearWaiting: Bool) {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        httpServer.onClientCountChanged = nil
        clientStateLock.lock()
        hasConnectedStreamClient = false
        clientStateLock.unlock()
        castSession?.delegate = nil
        castSession?.stop()
        castSession = nil
        castStreamingSession?.delegate = nil
        castStreamingSession?.stop()
        castStreamingSession = nil
        activeReceiverPlayoutDelayMs = nil
        capture.stop()
        encoder?.stop()
        encoder = nil
        activeSpeakerId = nil
        audioLevel = 0.0
        if clearWaiting {
            waitingSpeakerId = nil
            status = .idle
        }
    }

    private func scheduleReconnect(for speakerId: String) {
        reconnectWorkItem?.cancel()
        guard selectedSpeakerId == speakerId,
              let speaker = savedSpeakers.first(where: { $0.id == speakerId && $0.isEnabled }) else {
            return
        }

        if !isSpeakerOnline(speaker) {
            waitingSpeakerId = speaker.id
            status = .waitingForSpeaker(speaker.effectiveDisplayName)
            return
        }

        reconnectAttempt += 1
        let delay = min(15.0, pow(2.0, Double(min(reconnectAttempt, 4))))
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.selectedSpeakerId == speakerId,
                  let fresh = self.savedSpeakers.first(where: { $0.id == speakerId && $0.isEnabled }) else {
                return
            }
            self.startStreaming(to: fresh)
        }
        reconnectWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func checkIdleTimeout() {
        guard settings.idleDisconnect != .never,
              let activeId = activeSpeakerId,
              status.isActive else {
            return
        }
        let limitSeconds = TimeInterval(settings.idleDisconnect.rawValue * 60)
        if Date().timeIntervalSince(lastAudioSignalDate) >= limitSeconds {
            let name = savedSpeakers.first(where: { $0.id == activeId })?.effectiveDisplayName ?? "Speaker"
            stopActiveStream(clearWaiting: true)
            idleSuspendedSpeakerId = activeId
            status = .idleSuspended(name)
        }
    }
}

extension CastTapCoordinator: CastSessionDelegate {
    public func castSession(_ session: CastSession, didChangeState state: CastSessionState) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.castSession === session,
                  let activeId = self.activeSpeakerId,
                  let speaker = self.savedSpeakers.first(where: { $0.id == activeId }) else {
                return
            }
            let name = speaker.effectiveDisplayName
            switch state {
            case .connecting, .launching:
                self.status = .connecting(name)
            case .buffering:
                self.status = .buffering(name)
            case .playing:
                self.reconnectAttempt = 0
                self.status = .streaming(name)
            case .error(let msg):
                self.status = .error(msg)
            case .idle:
                break
            }
        }
    }

    public func castSession(_ session: CastSession, didUpdateVolume level: Float, muted: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.castSession === session else { return }
            self.currentVolume = level
            self.isMuted = muted
            if self.settings.syncVolume,
               let activeId = self.activeSpeakerId,
               let speaker = self.savedSpeakers.first(where: { $0.id == activeId }),
               let outDevID = self.audioBridge.deviceID(forUID: speaker.outputDeviceUID) {
                self.suppressVolumeEchoUntil = Date().addingTimeInterval(0.35)
                self.audioBridge.setOutputVolume(level, forDeviceID: outDevID)
                self.audioBridge.setOutputMute(muted, forDeviceID: outDevID)
            }
        }
    }

    public func castSessionDidDisconnect(_ session: CastSession, error: Error?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.castSession === session else { return }
            let droppedSpeakerId = self.activeSpeakerId
            self.stopActiveStream(clearWaiting: false)

            if let droppedSpeakerId, error != nil {
                // Network drop or timeout — auto-retry if still selected
                self.scheduleReconnect(for: droppedSpeakerId)
            } else if let droppedSpeakerId {
                // Clean external takeover (e.g. voice command / Spotify on Nest)
                let name = self.savedSpeakers.first(where: { $0.id == droppedSpeakerId })?.effectiveDisplayName ?? "Speaker"
                self.idleSuspendedSpeakerId = droppedSpeakerId
                self.status = .idleSuspended(name)
            } else {
                self.status = .idle
            }
        }
    }
}

extension CastTapCoordinator: CastStreamingSessionDelegate {
    public func castStreamingSession(_ session: CastStreamingSession, didChangeState state: CastSessionState) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.castStreamingSession === session,
                  let activeId = self.activeSpeakerId,
                  let speaker = self.savedSpeakers.first(where: { $0.id == activeId }) else {
                return
            }
            let name = speaker.effectiveDisplayName
            switch state {
            case .connecting, .launching:
                self.status = .connecting(name)
            case .buffering:
                self.status = .buffering(name)
            case .playing:
                self.reconnectAttempt = 0
                self.status = .streaming(name)
            case .error(let msg):
                self.status = .error(msg)
            case .idle:
                break
            }
        }
    }

    public func castStreamingSession(_ session: CastStreamingSession, didUpdateVolume level: Float, muted: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.castStreamingSession === session else { return }
            self.currentVolume = level
            self.isMuted = muted
            if self.settings.syncVolume,
               let activeId = self.activeSpeakerId,
               let speaker = self.savedSpeakers.first(where: { $0.id == activeId }),
               let outDevID = self.audioBridge.deviceID(forUID: speaker.outputDeviceUID) {
                self.suppressVolumeEchoUntil = Date().addingTimeInterval(0.35)
                self.audioBridge.setOutputVolume(level, forDeviceID: outDevID)
                self.audioBridge.setOutputMute(muted, forDeviceID: outDevID)
            }
        }
    }

    public func castStreamingSession(_ session: CastStreamingSession, didReportPlayoutDelayMs delayMs: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.castStreamingSession === session else { return }
            self.activeReceiverPlayoutDelayMs = delayMs
        }
    }

    public func castStreamingSessionUnsupported(_ session: CastStreamingSession) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.castStreamingSession === session,
                  let activeId = self.activeSpeakerId,
                  let speaker = self.savedSpeakers.first(where: { $0.id == activeId && $0.isEnabled }) else {
                return
            }
            self.castStreamingUnsupportedSpeakers.insert(activeId)
            self.startStreaming(to: speaker)
        }
    }

    public func castStreamingSessionDidDisconnect(_ session: CastStreamingSession, error: Error?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.castStreamingSession === session else { return }
            let droppedSpeakerId = self.activeSpeakerId
            self.stopActiveStream(clearWaiting: false)

            if let droppedSpeakerId, error != nil {
                self.scheduleReconnect(for: droppedSpeakerId)
            } else if let droppedSpeakerId {
                let name = self.savedSpeakers.first(where: { $0.id == droppedSpeakerId })?.effectiveDisplayName ?? "Speaker"
                self.idleSuspendedSpeakerId = droppedSpeakerId
                self.status = .idleSuspended(name)
            } else {
                self.status = .idle
            }
        }
    }
}
