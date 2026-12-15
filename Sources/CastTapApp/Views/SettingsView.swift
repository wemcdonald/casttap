import SwiftUI
import CastTapCore

final class SettingsViewState: ObservableObject {
    @Published var showManualAddSheet = false
    @Published var manualName = ""
    @Published var manualHost = ""
    @Published var manualPort = "8009"
    @Published var manualIsGroup = false

    @Published var driverActionBusy = false
    @Published var driverStatusMessage: String?
    @Published var driverErrorMessage: String?
}

final class SpeakerRowState: ObservableObject {
    @Published var draftName: String = ""
}

struct SettingsView: View {
    @ObservedObject var coordinator: CastTapCoordinator
    @StateObject private var viewState = SettingsViewState()

    var body: some View {
        TabView {
            speakersTab
                .tabItem {
                    Label("Speakers & Groups", systemImage: "hifispeaker.2")
                }

            audioDriverTab
                .tabItem {
                    Label("Audio & Driver", systemImage: "waveform")
                }

            generalTab
                .tabItem {
                    Label("General", systemImage: "gearshape")
                }
        }
        .padding(16)
        .frame(width: 600, height: 500)
        .sheet(isPresented: $viewState.showManualAddSheet) {
            manualAddSheet
        }
    }

    // MARK: - Tab 1: Speakers & Groups

    private var speakersTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Saved Virtual Output Devices")
                        .font(.headline)
                    Spacer()
                    Button {
                        viewState.showManualAddSheet = true
                    } label: {
                        Label("Add Manually…", systemImage: "plus")
                    }
                    .controlSize(.small)
                }

                Text("Enabled speakers appear as persistent audio outputs in System Settings and the macOS Sound menu, even when offline or on another network.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if coordinator.savedSpeakers.isEmpty {
                    GroupBox {
                        HStack {
                            Spacer()
                            Text("No saved speakers yet. Add a discovered Google Nest speaker or group below.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 16)
                            Spacer()
                        }
                    }
                } else {
                    List {
                        ForEach(coordinator.savedSpeakers) { speaker in
                            SavedSpeakerRow(
                                speaker: speaker,
                                isOnline: coordinator.isSpeakerOnline(speaker),
                                onRename: { newName in
                                    coordinator.renameSpeaker(id: speaker.id, newName: newName)
                                },
                                onToggleEnabled: { enabled in
                                    coordinator.setSpeakerEnabled(id: speaker.id, enabled: enabled)
                                },
                                onRemove: {
                                    coordinator.removeSpeaker(id: speaker.id)
                                }
                            )
                        }
                    }
                    .listStyle(.bordered(alternatesRowBackgrounds: true))
                    .frame(minHeight: 150, maxHeight: 200)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Discovered on Local Network")
                        .font(.headline)
                    if coordinator.discovery.isScanning {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                    }
                    Spacer()
                    Button {
                        coordinator.refreshDiscovery()
                    } label: {
                        Label("Rescan", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                }

                if coordinator.discoveredDevices.isEmpty {
                    GroupBox {
                        HStack {
                            Spacer()
                            VStack(spacing: 4) {
                                Text("No Google Cast speakers or groups found on this network.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Text("Make sure your Mac and Google Nest speakers are on the same Wi-Fi network.")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 14)
                            Spacer()
                        }
                    }
                } else {
                    List(coordinator.discoveredDevices) { device in
                        let saved = coordinator.isDeviceSaved(device)
                        HStack(spacing: 10) {
                            Image(systemName: device.isGroup ? "hifispeaker.2.fill" : "homepodmini.fill")
                                .foregroundStyle(device.isGroup ? Color.accentColor : Color.secondary)
                                .frame(width: 22)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(device.friendlyName)
                                        .font(.body.weight(.medium))
                                    if device.isGroup {
                                        Text("Group")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.accentColor.opacity(0.16))
                                            .foregroundStyle(Color.accentColor)
                                            .clipShape(Capsule())
                                    }
                                }
                                Text("\(device.modelName) • \(device.host):\(device.port)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            if saved {
                                Label("Added", systemImage: "checkmark")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Button("Add") {
                                    coordinator.addDiscoveredSpeaker(device)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .listStyle(.bordered(alternatesRowBackgrounds: true))
                }
            }
        }
    }

    // MARK: - Tab 2: Audio & Driver

    private var audioDriverTab: some View {
        Form {
            Section("Streaming Audio") {
                Picker("Streaming Protocol", selection: Binding(
                    get: { coordinator.settings.streamingProtocol },
                    set: { proto in coordinator.updateSettings { $0.streamingProtocol = proto } }
                )) {
                    ForEach(CastStreamingProtocol.allCases) { proto in
                        Text(proto.displayName).tag(proto)
                    }
                }

                if coordinator.settings.streamingProtocol == .castStreaming {
                    if !coordinator.isOpusAvailable {
                        Label("libopus not found — automatically falling back to HTTP WAV streaming.", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Cast Playout Buffer")
                                Spacer()
                                Text("\(coordinator.settings.castTargetDelayMs) ms")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            Slider(
                                value: Binding(
                                    get: { Double(coordinator.settings.castTargetDelayMs) },
                                    set: { val in
                                        let rounded = Int((val / 50.0).rounded()) * 50
                                        coordinator.updateSettings { $0.castTargetDelayMs = rounded }
                                    }
                                ),
                                in: 200...1000,
                                step: 50
                            )
                            Text("Real-time UDP/RTP Opus (85CDB22F / 0F5096E8) — the same ~400 ms protocol Chrome uses. Automatically falls back to HTTP streaming if a device does not support Cast Streaming.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Picker("Audio Format", selection: Binding(
                        get: { coordinator.settings.streamFormat },
                        set: { fmt in coordinator.updateSettings { $0.streamFormat = fmt } }
                    )) {
                        ForEach(AudioStreamFormat.allCases) { format in
                            Text(format.displayName).tag(format)
                        }
                    }

                    if coordinator.settings.streamFormat.requiresFFmpeg && !coordinator.isFFmpegAvailable {
                        Label("ffmpeg not found — automatically falling back to native WAV streaming.", systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Video Lip-Sync Offset")
                        Spacer()
                        if coordinator.settings.streamingProtocol == .castStreaming && coordinator.settings.videoSyncLatencyMs > 900 {
                            Button("Set 450 ms") {
                                coordinator.updateSettings { $0.videoSyncLatencyMs = 450 }
                            }
                            .controlSize(.mini)
                            .buttonStyle(.bordered)
                        }
                        Text("\(coordinator.settings.videoSyncLatencyMs) ms")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(coordinator.settings.videoSyncLatencyMs) },
                            set: { val in
                                let rounded = Int((val / 50.0).rounded()) * 50
                                coordinator.updateSettings { $0.videoSyncLatencyMs = rounded }
                            }
                        ),
                        in: 0...3000,
                        step: 50
                    )
                    Text("Reported to macOS CoreAudio so Safari, Chrome, QuickTime, VLC, and IINA delay video frames to match Cast speaker latency (typical Cast Streaming offset: 400–600 ms). Pause & resume video after adjusting.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Toggle("Sync macOS volume keys & mute with Nest speaker", isOn: Binding(
                    get: { coordinator.settings.syncVolume },
                    set: { val in coordinator.updateSettings { $0.syncVolume = val } }
                ))

                Picker("Idle Auto-Disconnect", selection: Binding(
                    get: { coordinator.settings.idleDisconnect },
                    set: { opt in coordinator.updateSettings { $0.idleDisconnect = opt } }
                )) {
                    ForEach(IdleDisconnectOption.allCases) { opt in
                        Text(opt.displayName).tag(opt)
                    }
                }
            }

            Section("CoreAudio Virtual Driver") {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(coordinator.isDriverInstalled ? Color.green : Color.orange)
                                .frame(width: 8, height: 8)
                            Text(coordinator.isDriverInstalled ? "CastTap.driver Installed" : "Driver Not Installed")
                                .font(.body.weight(.medium))
                        }
                        if let ver = coordinator.installedDriverVersion {
                            Text("Version \(ver) • /Library/Audio/Plug-Ins/HAL/CastTap.driver")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Required so virtual Nest speakers appear in macOS Sound settings.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    if viewState.driverActionBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Button(coordinator.isDriverInstalled ? "Reinstall Driver" : "Install Driver") {
                            performDriverInstall()
                        }
                        .buttonStyle(.borderedProminent)

                        if coordinator.isDriverInstalled {
                            Button("Uninstall") {
                                performDriverUninstall()
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }

                if let msg = viewState.driverStatusMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                if let err = viewState.driverErrorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 3: General

    private var generalTab: some View {
        Form {
            Section("Startup") {
                Toggle("Launch CastTap at login", isOn: Binding(
                    get: { coordinator.settings.launchAtLogin },
                    set: { enabled in
                        coordinator.updateSettings { $0.launchAtLogin = enabled }
                        DriverInstaller.setLaunchAtLogin(enabled)
                    }
                ))
            }

            Section("How It Works") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("1. Install the CastTap Virtual Audio Driver (one-time admin prompt).")
                    Text("2. Add your Google Nest speakers or stereo speaker groups in Speakers & Groups and give each one any custom name you like.")
                    Text("3. Select the virtual speaker from System Settings → Sound, the macOS Sound menu bar icon, or the CastTap menu bar icon.")
                    Text("4. Your virtual speakers persist even when your speakers are powered off or you take your Mac to another Wi-Fi network — and reconnect automatically when you return.")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Manual Add Sheet

    private var manualAddSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add Cast Speaker Manually")
                .font(.headline)

            Form {
                TextField("Virtual Device Name", text: $viewState.manualName, prompt: Text("e.g. Living Room Stereo"))
                TextField("IP Address", text: $viewState.manualHost, prompt: Text("e.g. 192.168.1.50"))
                TextField("Port", text: $viewState.manualPort, prompt: Text("8009"))
                Toggle("Speaker Group", isOn: $viewState.manualIsGroup)
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") {
                    viewState.showManualAddSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Button("Add Speaker") {
                    let port = UInt16(viewState.manualPort.trimmingCharacters(in: .whitespaces)) ?? 8009
                    coordinator.addManualSpeaker(
                        name: viewState.manualName,
                        host: viewState.manualHost,
                        port: port,
                        isGroup: viewState.manualIsGroup
                    )
                    viewState.manualName = ""
                    viewState.manualHost = ""
                    viewState.manualPort = "8009"
                    viewState.manualIsGroup = false
                    viewState.showManualAddSheet = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewState.manualName.trimmingCharacters(in: .whitespaces).isEmpty ||
                          viewState.manualHost.trimmingCharacters(in: .whitespaces).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 380)
    }

    // MARK: - Driver Actions

    private func performDriverInstall() {
        viewState.driverActionBusy = true
        viewState.driverStatusMessage = nil
        viewState.driverErrorMessage = nil
        DriverInstaller.installDriver { result in
            viewState.driverActionBusy = false
            switch result {
            case .success:
                coordinator.refreshDriverState()
                viewState.driverStatusMessage = "Driver installed and virtual devices synced."
            case .failure(let error):
                viewState.driverErrorMessage = error.localizedDescription
            }
        }
    }

    private func performDriverUninstall() {
        viewState.driverActionBusy = true
        viewState.driverStatusMessage = nil
        viewState.driverErrorMessage = nil
        DriverInstaller.uninstallDriver { result in
            viewState.driverActionBusy = false
            switch result {
            case .success:
                coordinator.refreshDriverState()
                viewState.driverStatusMessage = "Driver uninstalled."
            case .failure(let error):
                viewState.driverErrorMessage = error.localizedDescription
            }
        }
    }
}

private struct SavedSpeakerRow: View {
    let speaker: SavedSpeaker
    let isOnline: Bool
    let onRename: (String) -> Void
    let onToggleEnabled: (Bool) -> Void
    let onRemove: () -> Void

    @StateObject private var rowState = SpeakerRowState()

    var body: some View {
        HStack(spacing: 10) {
            Toggle("", isOn: Binding(
                get: { speaker.isEnabled },
                set: { onToggleEnabled($0) }
            ))
            .labelsHidden()
            .toggleStyle(.checkbox)
            .help("Expose as a virtual audio output device in macOS")

            Image(systemName: speaker.isGroup ? "hifispeaker.2.fill" : "homepodmini.fill")
                .foregroundStyle(isOnline ? Color.accentColor : Color.secondary)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                TextField("Custom Name", text: $rowState.draftName, onCommit: {
                    commitRename()
                })
                .textFieldStyle(.roundedBorder)
                .font(.subheadline)
                .onAppear {
                    rowState.draftName = speaker.customName
                }
                .onChange(of: speaker.customName) { newVal in
                    if rowState.draftName != newVal {
                        rowState.draftName = newVal
                    }
                }

                HStack(spacing: 6) {
                    Circle()
                        .fill(isOnline ? Color.green : Color.gray.opacity(0.6))
                        .frame(width: 6, height: 6)
                    Text(isOnline ? "Online" : "Offline")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(isOnline ? .green : .secondary)
                    Text("•")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text(speaker.discoveredName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let host = speaker.lastKnownHost {
                        Text("(\(host):\(speaker.lastKnownPort))")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            if rowState.draftName.trimmingCharacters(in: .whitespacesAndNewlines) != speaker.customName {
                Button("Save") {
                    commitRename()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }

            Button(role: .destructive) {
                onRemove()
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Remove speaker")
        }
        .padding(.vertical, 3)
    }

    private func commitRename() {
        let trimmed = rowState.draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && trimmed != speaker.customName {
            onRename(trimmed)
        }
    }
}
