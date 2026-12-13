import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - UpdateDownloader
//
// Downloads a release asset to disk with progress. Platform split
// matches InstallODACommand: curl.exe subprocess on Windows, URLSession
// download task elsewhere. Always downloads to an ACL'd staging dir
// under %LOCALAPPDATA%/Zephyr/Updates (never %TEMP% for a file we
// later elevate).

public struct UpdateProgress: Sendable {
    public var bytesDownloaded: Int64
    public var totalBytes: Int64
    public var fraction: Double? {
        guard totalBytes > 0 else { return nil }
        return Double(bytesDownloaded) / Double(totalBytes)
    }
    public init(bytesDownloaded: Int64, totalBytes: Int64) {
        self.bytesDownloaded = bytesDownloaded; self.totalBytes = totalBytes
    }
}

public enum UpdateDownloader {

    /// Directory used to stage downloads. ACL'd, per-user.
    public static func stagingDirectory() -> URL {
        let base: URL
#if os(Windows)
        let localAppData = ProcessInfo.processInfo.environment["LOCALAPPDATA"]
            ?? (ProcessInfo.processInfo.environment["USERPROFILE"].map { $0 + "\\AppData\\Local" } ?? "C:\\Users\\Public\\AppData\\Local")
        base = URL(fileURLWithPath: localAppData)
#elseif os(macOS)
        base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
#else
        base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/share", isDirectory: true)
#endif
        return base.appendingPathComponent("Zephyr/Updates", isDirectory: true)
    }

    public static func ensureStagingDirectory() throws -> URL {
        let dir = stagingDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        return dir
    }

    /// Download `url` to stagingDir/filename, reporting progress.
    public static func download(from url: URL,
                                  filename: String,
                                  totalBytes: Int64,
                                  onProgress: (@Sendable (UpdateProgress) -> Void)? = nil) async throws -> URL {
        let dir = try ensureStagingDirectory()
        let destination = dir.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: destination)
        do {
            try await platformDownload(from: url, to: destination, totalBytes: totalBytes, onProgress: onProgress)
            return destination
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

#if os(Windows)
    private static func platformDownload(from url: URL, to destination: URL,
                                          totalBytes: Int64,
                                          onProgress: (@Sendable (UpdateProgress) -> Void)?) async throws {
        // curl.exe subprocess (reliable on Windows for large payloads).
        let windowsDirectory = ProcessInfo.processInfo.environment["WINDIR"] ?? "C:\\Windows"
        let curl = windowsDirectory.trimmingCharacters(in: CharacterSet(charactersIn: "\\/")) + "\\System32\\curl.exe"
        guard FileManager.default.fileExists(atPath: curl) else {
            throw NSError(domain: "UpdateDownloader", code: -10,
                          userInfo: [NSLocalizedDescriptionKey: "Windows curl.exe not found; cannot download update."])
        }
        let token = UUID().uuidString
        let headerFile = FileManager.default.temporaryDirectory.appendingPathComponent("zephyr-update-\(token).headers")
        let outputFile = FileManager.default.temporaryDirectory.appendingPathComponent("zephyr-update-\(token).out")
        let errorFile = FileManager.default.temporaryDirectory.appendingPathComponent("zephyr-update-\(token).err")
        for f in [destination, headerFile, outputFile, errorFile] { try? FileManager.default.removeItem(at: f) }
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        FileManager.default.createFile(atPath: headerFile.path, contents: nil)
        FileManager.default.createFile(atPath: outputFile.path, contents: nil)
        FileManager.default.createFile(atPath: errorFile.path, contents: nil)
        defer {
            for f in [headerFile, outputFile, errorFile] { try? FileManager.default.removeItem(at: f) }
        }
        let outputHandle = try FileHandle(forWritingTo: outputFile)
        let errorHandle = try FileHandle(forWritingTo: errorFile)
        defer { try? outputHandle.close(); try? errorHandle.close() }

        // Allowlist: only GitHub + release-asset CDN hosts may be fetched.
        guard allowedHost(url.host ?? "") else {
            throw NSError(domain: "UpdateDownloader", code: -11,
                          userInfo: [NSLocalizedDescriptionKey: "Refusing to download from untrusted host: \(url.host ?? "?")"])
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: curl)
        process.arguments = [
            "--location", "--fail", "--silent", "--show-error", "--compressed",
            "--tlsv1.2", "--connect-timeout", "20", "--max-time", "1800",
            "--speed-time", "60", "--speed-limit", "1", "--retry", "2", "--retry-delay", "1",
            "--user-agent", UpdateService.userAgent,
            "--header", "Accept: application/octet-stream",
            "--dump-header", headerFile.path,
            "--output", destination.path,
            url.absoluteString,
        ]
        process.standardOutput = outputHandle
        process.standardError = errorHandle
        try process.run()
        let total = totalBytes > 0 ? totalBytes : -1
        while process.isRunning {
            try Task.checkCancellation()
            let size = fileSize(destination)
            onProgress?(UpdateProgress(bytesDownloaded: size, totalBytes: total))
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        if process.terminationStatus != 0 {
            let errText = (try? String(contentsOf: errorFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw NSError(domain: "UpdateDownloader", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: errText.isEmpty ? "Download failed (curl exit \(process.terminationStatus))." : errText])
        }
        let final = fileSize(destination)
        if final <= 0 {
            throw NSError(domain: "UpdateDownloader", code: -12,
                          userInfo: [NSLocalizedDescriptionKey: "Download completed with no data."])
        }
        onProgress?(UpdateProgress(bytesDownloaded: final, totalBytes: total < 0 ? final : total))
    }
#else
    private static func platformDownload(from url: URL, to destination: URL,
                                          totalBytes: Int64,
                                          onProgress: (@Sendable (UpdateProgress) -> Void)?) async throws {
        guard allowedHost(url.host ?? "") else {
            throw NSError(domain: "UpdateDownloader", code: -11,
                          userInfo: [NSLocalizedDescriptionKey: "Refusing to download from untrusted host: \(url.host ?? "?")"])
        }
        let downloader = URLSessionDownloader(destination: destination, onProgress: onProgress)
        _ = totalBytes
        try await downloader.download(from: url)
    }
#endif

    public static func allowedHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return h == "github.com" || h.hasSuffix(".github.com")
            || h == "objects.githubusercontent.com" || h.hasSuffix(".githubusercontent.com")
            || h.contains("githubusercontent")
    }

    private static func fileSize(_ url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return 0 }
        return (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }
}

#if !os(Windows)
private final class URLSessionDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: (@Sendable (UpdateProgress) -> Void)?
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var session: URLSession?
    private var queue: OperationQueue?
    private var task: URLSessionDownloadTask?
    private var done = false
    private var capturedError: Error?

    init(destination: URL, onProgress: (@Sendable (UpdateProgress) -> Void)?) {
        self.destination = destination; self.onProgress = onProgress
    }

    func download(from url: URL) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                lock.lock()
                if done { lock.unlock(); c.resume(throwing: CancellationError()); return }
                continuation = c; lock.unlock()
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 60
                config.timeoutIntervalForResource = 1800
                let q = OperationQueue(); q.name = "Zephyr.UpdateDownload"; q.maxConcurrentOperationCount = 1
                let s = URLSession(configuration: config, delegate: self, delegateQueue: q)
                var req = URLRequest(url: url)
                req.setValue(UpdateService.userAgent, forHTTPHeaderField: "User-Agent")
                req.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
                req.timeoutInterval = 60
                let t = s.downloadTask(with: req)
                lock.lock()
                if done { lock.unlock(); t.cancel(); q.addOperation { s.invalidateAndCancel() }; return }
                session = s; queue = q; task = t; lock.unlock()
                t.resume()
            }
        } onCancel: { cancel() }
    }

    func cancel() {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        let c = continuation; let t = task; let s = session; let q = queue
        continuation = nil; task = nil; session = nil; queue = nil; lock.unlock()
        t?.cancel()
        if let s, let q { q.addOperation { s.invalidateAndCancel() } } else { s?.invalidateAndCancel() }
        try? FileManager.default.removeItem(at: destination)
        c?.resume(throwing: CancellationError())
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        onProgress?(UpdateProgress(bytesDownloaded: totalBytesWritten, totalBytes: totalBytesExpectedToWrite))
        _ = bytesWritten
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            lock.lock(); capturedError = error; lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        let c = continuation; let cap = capturedError
        let s = self.session; let q = queue
        continuation = nil; self.task = nil; self.session = nil; queue = nil; lock.unlock()
        if let s, let q { q.addOperation { s.finishTasksAndInvalidate() } } else { s?.finishTasksAndInvalidate() }
        if let error { c?.resume(throwing: error); return }
        if let http = task.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: destination)
            c?.resume(throwing: NSError(domain: "UpdateDownloader", code: http.statusCode,
                                         userInfo: [NSLocalizedDescriptionKey: "Download failed with HTTP \(http.statusCode)."]))
            return
        }
        if let cap { c?.resume(throwing: cap); return }
        c?.resume()
    }
}
#endif
