import SwiftUI
import CastTapCore

final class MenuBarViewState: ObservableObject {
    @Published var isInstallingDriver = false
    @Published var driverError: String?
}

struct MenuBarView: View {
    @ObservedObject var coordinator: CastTapCoordinator
    let openSettings: () -> Void

    @StateObject private var viewState = MenuBarViewState()

    var enabledSpeakers: [SavedSpeaker] {
        coordinator.savedSpeakers.filter { $0.isEnabled }
    }

    var needsDriverUpdate: Bool {
        coordinator.isDriverInstalled && coordinator.installedDriverVersion != CoreAudioBridge.expectedDriverVersion
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerSection

            if !coordinator.isDriverInstalled || needsDriverUpdate {
                driverBanner
            }

            if let err = viewState.driverError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            speakersSection

            if coordinator.selectedSpeakerId != nil {
                Divider()
                activeControlsSection
            }

            Divider()

            footerSection
        }
        .padding(12)
        .frame(width: 320)
    }

    private var headerSection: some View {
        HStack(spacing: 8) {
            if let appIcon = NSApplication.shared.applicationIconImage {
                Image(nsImage: appIcon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 28, height: 28)
            } else {
                Image(systemName: coordinator.status.isActive ? "hifispeaker.2.fill" : "hifispeaker.2")
                    .font(.title3)
                    .foregroundStyle(coordinator.status.isActive ? Color.accentColor : Color.secondary)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text("CastTap")
                    .font(.headline)
                Text(coordinator.status.label)
                    .font(.caption)
                    .foregroundStyle(statusColor)
                    .lineLimit(1)
            }

            Spacer()

            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
        }
    }

    private var statusColor: Color {
        switch coordinator.status {
        case .streaming:          return .green
        case .connecting, .buffering: return .orange
        case .waitingForSpeaker:  return .yellow
        case .idleSuspended:      return .secondary
        case .error:              return .red
        case .idle:               return .secondary
        }
    }

    private var driverBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(needsDriverUpdate ? "Virtual Audio Driver Update Required" : "Virtual Audio Driver Not Installed")
                    .font(.caption.weight(.semibold))
            }
            Text(needsDriverUpdate
                 ? "Update CastTap.driver so virtual speakers sync properly to System Settings and the Sound menu."
                 : "Install the CastTap driver so your Nest speakers appear in System Settings and the macOS Sound menu.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                installDriver()
            } label: {
                if viewState.isInstallingDriver {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Installing…")
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    Text(needsDriverUpdate ? "Update Virtual Audio Driver" : "Install Virtual Audio Driver")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(viewState.isInstallingDriver)
        }
        .padding(8)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var speakersSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("VIRTUAL SPEAKERS")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if coordinator.discovery.isScanning {
                    Text("\(coordinator.discoveredDevices.count) on network")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            if enabledSpeakers.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No speakers configured yet.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Add Google Nest Speakers…") {
                        openSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.vertical, 6)
            } else {
                ForEach(enabledSpeakers) { speaker in
                    speakerRow(speaker)
                }
            }
        }
    }

    private func speakerRow(_ speaker: SavedSpeaker) -> some View {
        let isSelected = coordinator.selectedSpeakerId == speaker.id
        let isOnline = coordinator.isSpeakerOnline(speaker)

        return Button {
            if isSelected {
                if case .idleSuspended = coordinator.status {
                    coordinator.reconnectSelectedSpeaker()
                }
            } else {
                coordinator.selectSpeaker(speaker)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: speaker.isGroup ? "hifispeaker.2.fill" : "homepodmini.fill")
                    .font(.body)
                    .foregroundStyle(isSelected ? Color.accentColor : (isOnline ? Color.primary : Color.secondary))
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 1) {
                    Text(speaker.effectiveDisplayName)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    HStack(spacing: 5) {
                        Circle()
                            .fill(isOnline ? Color.green : Color.gray.opacity(0.6))
                            .frame(width: 6, height: 6)
                        Text(isOnline ? (speaker.isGroup ? "Speaker Group" : speaker.modelName) : "Offline (device persisted)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var activeControlsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Audio activity bar
            HStack(spacing: 6) {
                Text("Audio")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.secondary.opacity(0.18))
                        Capsule()
                            .fill(Color.accentColor)
                            .frame(width: max(2, geo.size.width * CGFloat(coordinator.audioLevel)))
                            .animation(.linear(duration: 0.08), value: coordinator.audioLevel)
                    }
                }
                .frame(height: 5)
                if coordinator.status.isActive {
                    let delayText = coordinator.activeReceiverPlayoutDelayMs.map { " \($0)ms" }
                        ?? (coordinator.activeProtocol == .castStreaming ? " \(coordinator.settings.castTargetDelayMs)ms" : "")
                    Text(coordinator.activeProtocol == .castStreaming ? "Opus\(delayText)" : coordinator.activeStreamFormat.fileExtension.uppercased())
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            // Volume slider synced with macOS & Nest speaker
            HStack(spacing: 8) {
                Button {
                    coordinator.setMutedFromUI(!coordinator.isMuted)
                } label: {
                    Image(systemName: coordinator.isMuted || coordinator.currentVolume < 0.01
                          ? "speaker.slash.fill"
                          : "speaker.wave.2.fill")
                        .frame(width: 18)
                }
                .buttonStyle(.plain)

                Slider(
                    value: Binding(
                        get: { Double(coordinator.currentVolume) },
                        set: { coordinator.setVolumeFromUI(Float($0)) }
                    ),
                    in: 0...1
                )
                .controlSize(.small)

                Text("\(Int(round(coordinator.currentVolume * 100)))%")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 32, alignment: .trailing)
            }

            // Video lip-sync offset (CoreAudio kAudioDevicePropertyLatency)
            HStack(spacing: 8) {
                Image(systemName: "play.rectangle.on.rectangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                    .help("Video lip-sync latency reported to macOS video players")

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
                .controlSize(.small)

                Text("\(coordinator.settings.videoSyncLatencyMs)ms")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .trailing)
            }

            HStack {
                switch coordinator.status {
                case .idleSuspended:
                    Button("Resume Casting") {
                        coordinator.reconnectSelectedSpeaker()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                case .waitingForSpeaker, .error:
                    Button("Retry Now") {
                        coordinator.reconnectSelectedSpeaker()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                default:
                    EmptyView()
                }

                Spacer()

                Button("Disconnect") {
                    coordinator.disconnectAndRestoreOutput()
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            }
        }
    }

    private var footerSection: some View {
        HStack {
            Button {
                openSettings()
            } label: {
                Label("Settings…", systemImage: "gear")
            }
            .buttonStyle(.plain)
            .font(.subheadline)

            Spacer()

            Button {
                coordinator.refreshDiscovery()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.plain)
            .help("Rescan network for Nest speakers")

            Divider()
                .frame(height: 12)
                .padding(.horizontal, 4)

            Button("Quit") {
                coordinator.stop()
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.plain)
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
    }

    private func installDriver() {
        viewState.isInstallingDriver = true
        viewState.driverError = nil
        DriverInstaller.installDriver { result in
            viewState.isInstallingDriver = false
            switch result {
            case .success:
                coordinator.refreshDriverState()
            case .failure(let error):
                viewState.driverError = error.localizedDescription
            }
        }
    }
}
