import Foundation
import ServiceManagement

enum DriverInstallError: LocalizedError {
    case bundleNotFound
    case userCancelled
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .bundleNotFound:
            return "CastTap.driver bundle was not found. Rebuild the app using `make build`."
        case .userCancelled:
            return "Administrator authentication was cancelled."
        case .failed(let msg):
            return msg
        }
    }
}

final class DriverInstaller {
    static let halDriverDestination = "/Library/Audio/Plug-Ins/HAL/CastTap.driver"
    static let legacyDriverDestination = "/Library/Audio/Plug-Ins/HAL/CastBridge.driver"

    static func locateDriverBundle() -> URL? {
        // 1. Embedded inside CastTap.app/Contents/Resources/CastTap.driver
        if let resourceURL = Bundle.main.resourceURL {
            let bundled = resourceURL.appendingPathComponent("CastTap.driver")
            if FileManager.default.fileExists(atPath: bundled.path) {
                return bundled
            }
        }
        // 2. Development fallback relative to current working directory
        let cwdFallback = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("build/CastTap.driver")
        if FileManager.default.fileExists(atPath: cwdFallback.path) {
            return cwdFallback
        }
        return nil
    }

    static func installDriver(completion: @escaping (Result<Void, Error>) -> Void) {
        guard let srcURL = locateDriverBundle() else {
            completion(.failure(DriverInstallError.bundleNotFound))
            return
        }

        let escapedSrc = shellEscape(srcURL.path)
        let escapedDst = shellEscape(halDriverDestination)
        let escapedLegacy = shellEscape(legacyDriverDestination)
        let script = """
        rm -rf \(escapedLegacy) \(escapedDst) && \
        cp -R \(escapedSrc) \(escapedDst) && \
        chown -R root:wheel \(escapedDst) && \
        chmod -R 755 \(escapedDst) && \
        killall -9 coreaudiod || true
        """

        runAdminShellScript(script, completion: completion)
    }

    static func uninstallDriver(completion: @escaping (Result<Void, Error>) -> Void) {
        let escapedDst = shellEscape(halDriverDestination)
        let script = """
        rm -rf \(escapedDst) && \
        killall -9 coreaudiod || true
        """
        runAdminShellScript(script, completion: completion)
    }

    static func setLaunchAtLogin(_ enabled: Bool) {
        if #available(macOS 13.0, *) {
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                // Non-fatal if running outside a signed .app bundle
            }
        }
    }

    static func isLaunchAtLoginEnabled() -> Bool {
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        }
        return false
    }

    // MARK: - Private

    private static func runAdminShellScript(_ shellCommand: String, completion: @escaping (Result<Void, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let escapedForAppleScript = shellCommand
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let appleScriptSource = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", appleScriptSource]

            let errPipe = Pipe()
            proc.standardError = errPipe

            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus == 0 {
                    // Wait briefly for coreaudiod to come back up
                    Thread.sleep(forTimeInterval: 1.5)
                    DispatchQueue.main.async {
                        completion(.success(()))
                    }
                } else {
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Unknown error"
                    let mapped: Error = errMsg.localizedCaseInsensitiveContains("cancel")
                        ? DriverInstallError.userCancelled
                        : DriverInstallError.failed(errMsg)
                    DispatchQueue.main.async {
                        completion(.failure(mapped))
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    private static func shellEscape(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
