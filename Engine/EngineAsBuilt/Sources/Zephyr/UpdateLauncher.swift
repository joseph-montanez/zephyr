import Foundation
import ZephyrCore

// MARK: - ElevatedLauncher (Windows installed flow)
//
// Spawns the downloaded Inno Setup exe elevated via PowerShell
// Start-Process -Verb RunAs (ShellExecuteExW "runas"). Returns true
// only when the helper process started — the caller must not quit
// until this returns true, so a UAC cancel keeps the old app running.
// Win32 registry/shell imports are avoided (unavailable in this
// toolchain); elevation goes through a child PowerShell process.

#if os(Windows)
enum ElevatedLauncher {
    static func launch(path: String, arguments: String) -> Bool {
        let windir = ProcessInfo.processInfo.environment["WINDIR"] ?? "C:\\Windows"
        let ps = windir.trimmingCharacters(in: CharacterSet(charactersIn: "\\/"))
            + "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"
        // Path/args are single-quoted (embedded ' doubled) for PowerShell.
        let p = path.replacingOccurrences(of: "'", with: "''")
        let a = arguments.replacingOccurrences(of: "'", with: "''")
        let script = "Start-Process -FilePath '\(p)' -ArgumentList '\(a)' -Verb RunAs"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ps)
        process.arguments = ["-NoProfile", "-Command", script]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            // Poll briefly: a UAC cancel makes the elevated process exit
            // almost immediately with no installer window. We cannot fully
            // distinguish cancel from fast failure, but a process that
            // stays alive is almost certainly the installer.
            Thread.sleep(forTimeInterval: 0.4)
            return process.isRunning || process.terminationStatus == 0
        } catch {
            return false
        }
    }
}
#else
enum ElevatedLauncher {
    static func launch(path: String, arguments: String) -> Bool {
        // Non-Windows: plain spawn (no elevation needed).
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments.split(separator: " ").map(String.init)
        do { try process.run(); return true } catch { return false }
    }
}
#endif

// MARK: - PortableApplier (zip / bundle flows)
//
// Extracts the downloaded payload and relaunches. The extraction
// happens in a detached helper AFTER the app quits (files are
// locked while running). We write the helper script now, launch it,
// and return immediately — the caller quits the engine, the helper
// waits for exit then swaps files.

enum PortableApplier {

    /// Launches the detached apply helper. Callback fires with the
    /// spawn result; the caller should `engine.requestStop()` only
    /// when `launched == true`.

    static func applyAndRelaunch(downloadedFile file: URL,
                                 info: UpdateInfo,
                                 originalArguments: [String],
                                 completion: (@Sendable (Bool, String?) -> Void)? = nil) {
        let mode = InstallModeDetector.detect()
        switch mode {
        case .windowsPortable, .linuxPortable:
            launchZipSwap(file: file, completion: completion)
        case .macBundle:
            launchMacSwap(file: file, completion: completion)
        default:
            completion?(false, "Update helper not available for this install type.")
        }
    }

#if os(Windows)
    private static func launchZipSwap(file: URL, completion: (@Sendable (Bool, String?) -> Void)?) {
        let helper = UpdateDownloader.stagingDirectory()
            .appendingPathComponent("apply-update.ps1")
        let installDir = Bundle.main.executableURL?.deletingLastPathComponent().path ?? ""
        let script = """
        $ErrorActionPreference = "Continue"
        $zip = '\(file.path.replacingOccurrences(of: "'", with: "''"))'
        $dest = '\(installDir.replacingOccurrences(of: "'", with: "''"))'
        $pidToWait = \(ProcessInfo.processInfo.processIdentifier)
        Wait-Process -Id $pidToWait -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 500
        $backup = "$dest.backup"
        try {
          if (Test-Path $backup) { Remove-Item $backup -Recurse -Force }
          Copy-Item $dest $backup -Recurse -Force
          $stage = "$env:TEMP\\zephyr-update-stage"
          if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
          New-Item -ItemType Directory -Force -Path $stage | Out-Null
          Expand-Archive -Path $zip -DestinationPath $stage -Force
          Copy-Item "$stage\\*" $dest -Recurse -Force
          Remove-Item $stage -Recurse -Force
          Start-Process "$dest\\Zephyr.exe" -WorkingDirectory $dest
        } catch {
          # Roll back on failure.
          try {
            if (Test-Path $backup) { Remove-Item $dest -Recurse -Force; Copy-Item $backup $dest -Recurse -Force }
          } catch {}
          Start-Process "$dest\\Zephyr.exe" -WorkingDirectory $dest
          exit 1
        }
        """
        do {
            try script.write(to: helper, atomically: true, encoding: .utf8)
        } catch {
            completion?(false, "Could not write updater helper: \(error.localizedDescription)")
            return
        }
        let powershell = (ProcessInfo.processInfo.environment["WINDIR"] ?? "C:\\Windows")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\\/")) + "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: powershell)
        process.arguments = ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", helper.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            completion?(true, nil)
        } catch {
            completion?(false, "Could not launch updater helper: \(error.localizedDescription)")
        }
    }
#else
    private static func launchZipSwap(file: URL, completion: (@Sendable (Bool, String?) -> Void)?) {
        // Linux portable zip: same wait-exit-then-copy via shell.
        let installDir = Bundle.main.executableURL?.deletingLastPathComponent().path ?? ""
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done
        sleep 0.5
        backup="\(installDir).backup"
        rm -rf "$backup" && cp -a "\(installDir)" "$backup"
        stage="$(mktemp -d)"
        unzip -o "\(file.path)" -d "$stage" >/dev/null 2>&1 || exit 1
        cp -a "$stage/." "\(installDir)/" || { rm -rf "\(installDir)"; mv "$backup" "\(installDir)"; exit 1; }
        rm -rf "$stage"
        exec "\(installDir)/Zephyr" &
        """
        let helper = UpdateDownloader.stagingDirectory().appendingPathComponent("apply-update.sh")
        do {
            try script.write(to: helper, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        } catch {
            completion?(false, "Could not write updater helper: \(error.localizedDescription)")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [helper.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .utility
        do { try process.run(); completion?(true, nil) }
        catch { completion?(false, "Could not launch updater helper: \(error.localizedDescription)") }
    }
#endif

    private static func launchMacSwap(file: URL, completion: (@Sendable (Bool, String?) -> Void)?) {
        // Atomic bundle swap: stage the new .app, wait for exit, swap dirs.
        let appURL = macAppBundleURL()
        let installDir = appURL.deletingLastPathComponent()
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done
        sleep 0.5
        stage="$(mktemp -d)/Zephyr.app"
        unzip -oq "\(file.path)" -d "$(dirname "$stage")" >/dev/null 2>&1 || exit 1
        backup="\(appURL.path).backup-\(Int(Date().timeIntervalSince1970))"
        mv "\(appURL.path)" "$backup" || exit 1
        mv "$stage" "\(appURL.path)" || { mv "$backup" "\(appURL.path)"; exit 1; }
        rm -rf "$backup"
        open "\(appURL.path)" &
        """
        let helper = UpdateDownloader.stagingDirectory().appendingPathComponent("apply-update.sh")
        do {
            try script.write(to: helper, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        } catch {
            completion?(false, "Could not write updater helper: \(error.localizedDescription)")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [helper.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .utility
        do { try process.run(); completion?(true, nil) }
        catch { completion?(false, "Could not launch updater helper: \(error.localizedDescription)") }
    }

    private static func macAppBundleURL() -> URL {
        // exe is .../Zephyr.app/Contents/MacOS/Zephyr
        var dir = Bundle.main.executableURL?.deletingLastPathComponent() // MacOS
        dir = dir?.deletingLastPathComponent() // Contents
        dir = dir?.deletingLastPathComponent() // .app
        // If bundled differently (resources beside exe), fall back to exe dir parent.
        return dir ?? Bundle.main.executableURL?.deletingLastPathComponent() ?? URL(fileURLWithPath: "")
    }
}
