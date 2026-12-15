import SwiftUI
import AppKit
import CastTapCore

@main
struct CastTapApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(
                coordinator: appDelegate.coordinator,
                openSettings: {
                    appDelegate.showSettings()
                }
            )
        } label: {
            MenuBarIconLabel(coordinator: appDelegate.coordinator)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuBarIconLabel: View {
    @ObservedObject var coordinator: CastTapCoordinator

    var body: some View {
        Image(nsImage: MenuBarIconRenderer.image(for: coordinator.status))
            .accessibilityLabel("CastTap — \(coordinator.status.label)")
    }
}

private enum MenuBarIconRenderer {
    static func image(for status: CastTapStatus) -> NSImage {
        let isStreaming: Bool
        let badgeSymbol: String?

        switch status {
        case .idle:
            isStreaming = false
            badgeSymbol = nil
        case .streaming:
            isStreaming = true
            badgeSymbol = nil
        case .connecting, .buffering:
            isStreaming = false
            badgeSymbol = "ellipsis.circle.fill"
        case .waitingForSpeaker:
            isStreaming = false
            badgeSymbol = "clock.fill"
        case .idleSuspended:
            isStreaming = false
            badgeSymbol = "pause.circle.fill"
        case .error:
            isStreaming = false
            badgeSymbol = "exclamationmark.triangle.fill"
        }

        // Custom monochrome CastTap glyph echoing the Concept 1 Obsidian Acoustic Arcs icon:
        // speaker driver circle at bottom-left radiating 3 crisp Cast acoustic arcs up-right.
        let canvasSize = NSSize(width: 22, height: 18)
        let img = NSImage(size: canvasSize, flipped: false) { rect in
            let xOffset: CGFloat = (badgeSymbol == nil) ? 2.0 : 0.5
            let yOffset: CGFloat = 1.5
            let origin = NSPoint(x: xOffset + 4.8, y: yOffset + 4.8)

            NSColor.black.setStroke()
            NSColor.black.setFill()

            // Speaker driver ring (filled core when actively streaming, crisp ring + dot when idle)
            let outerRadius: CGFloat = 3.3
            let outerRing = NSBezierPath(ovalIn: NSRect(
                x: origin.x - outerRadius,
                y: origin.y - outerRadius,
                width: outerRadius * 2,
                height: outerRadius * 2
            ))
            outerRing.lineWidth = 1.6
            if isStreaming {
                outerRing.fill()
                // Crisp inner ring cutout to preserve acoustic cone silhouette when active
                NSGraphicsContext.current?.saveGraphicsState()
                NSGraphicsContext.current?.compositingOperation = .clear
                let cutoutR: CGFloat = 1.25
                NSBezierPath(ovalIn: NSRect(
                    x: origin.x - cutoutR,
                    y: origin.y - cutoutR,
                    width: cutoutR * 2,
                    height: cutoutR * 2
                )).fill()
                NSGraphicsContext.current?.restoreGraphicsState()
            } else {
                outerRing.stroke()
                let dotR: CGFloat = 1.1
                NSBezierPath(ovalIn: NSRect(
                    x: origin.x - dotR,
                    y: origin.y - dotR,
                    width: dotR * 2,
                    height: dotR * 2
                )).fill()
            }

            // Three concentric Cast acoustic arcs sweeping 0° -> 90° (right to top)
            let arcRadii: [CGFloat] = [6.3, 9.2, 12.1]
            for (idx, radius) in arcRadii.enumerated() {
                let arc = NSBezierPath()
                arc.appendArc(withCenter: origin, radius: radius, startAngle: 2, endAngle: 88, clockwise: false)
                arc.lineCapStyle = .round
                arc.lineWidth = isStreaming ? 1.75 : 1.45
                if !isStreaming && idx == 2 && badgeSymbol == nil {
                    NSColor.black.withAlphaComponent(0.55).setStroke()
                } else {
                    NSColor.black.withAlphaComponent(badgeSymbol == nil ? 1.0 : 0.85).setStroke()
                }
                arc.stroke()
            }

            if let badgeSymbol {
                let badgeConfig = NSImage.SymbolConfiguration(pointSize: 8.5, weight: .bold)
                if let badge = NSImage(systemSymbolName: badgeSymbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(badgeConfig) {
                    let s = badge.size
                    let badgeRect = NSRect(
                        x: rect.width - s.width - 0.5,
                        y: 0.5,
                        width: s.width,
                        height: s.height
                    )
                    let haloRect = badgeRect.insetBy(dx: -1.5, dy: -1.5)
                    NSGraphicsContext.current?.saveGraphicsState()
                    NSGraphicsContext.current?.compositingOperation = .clear
                    NSBezierPath(ovalIn: haloRect).fill()
                    NSGraphicsContext.current?.restoreGraphicsState()

                    badge.draw(in: badgeRect, from: .zero, operation: .sourceOver, fraction: 1.0)
                }
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let coordinator = CastTapCoordinator()
    private var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        coordinator.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator.stop()
    }

    func showSettings() {
        if let existing = settingsWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingController(rootView: SettingsView(coordinator: coordinator))
        let window = NSWindow(contentViewController: hosting)
        window.title = "CastTap Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.settingsWindow = window
    }
}
