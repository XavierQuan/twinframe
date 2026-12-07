import CryptoKit
import Foundation

/// Short preview clips for files AVFoundation cannot play (mkv, wmv, avi, some HEVC).
///
/// ffmpeg cuts 60 seconds out of the file and re-encodes them to H.264 and AAC at about 540p.
/// The clips live in ~/Library/Caches/Twinframe/previews; the oldest are deleted when the
/// folder grows past its limits. The video file itself is only read.
final class PreviewCache: @unchecked Sendable {
    static let shared = PreviewCache()

    static let ffmpegPaths = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
    /// Bump when the encoding settings change, so old clips are not reused.
    static let settingsVersion = "v1-540p-h264-aac"

    private(set) var directory: URL
    var maxBytes: Int64 = 400 * 1024 * 1024
    var maxFiles = 40

    private let lock = NSLock()
    private var running: [URL: Task<URL, Error>] = [:]

    init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches")
            self.directory = caches.appendingPathComponent("Twinframe/previews", isDirectory: true)
        }
    }

    /// Sends the clips to another folder. For checks that should not fill the user's cache.
    func overrideDirectory(_ url: URL) {
        lock.withLock { directory = url }
    }

    static var ffmpeg: String? {
        ffmpegPaths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The clip's file name: the source's path, size and date, the stretch, and the settings.
    static func key(path: String, size: Int64, modified: Double, window: PreviewWindow) -> String {
        let text = "\(path)|\(size)|\(Int(modified))|\(Int(window.start * 10))|\(Int(window.duration * 10))|\(settingsVersion)"
        return SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func url(for path: String, window: PreviewWindow) -> URL {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return directory.appendingPathComponent(PreviewCache.key(path: path, size: size, modified: modified, window: window) + ".mp4")
    }

    /// What ffmpeg is asked to do. `-ss` before the input seeks fast and still starts the clip at
    /// the exact moment; the first video and audio track are kept, everything else is dropped.
    static func arguments(input: String, output: String, window: PreviewWindow) -> [String] {
        ["-nostdin", "-hide_banner", "-loglevel", "error", "-y",
         "-ss", String(format: "%.3f", window.start), "-i", input, "-t", String(format: "%.3f", window.duration),
         "-map", "0:v:0", "-map", "0:a:0?", "-sn", "-dn",
         "-vf", "scale=-2:'min(540,ih)',format=yuv420p",
         "-c:v", "h264_videotoolbox", "-b:v", "2500k", "-g", "48",
         "-c:a", "aac", "-b:a", "128k", "-ac", "2",
         "-movflags", "+faststart", "-f", "mp4", output]
    }

    /// The clip for this stretch of the file: from the cache, or made now.
    func preview(for path: String, window: PreviewWindow) async throws -> URL {
        let url = self.url(for: path, window: window)
        if FileManager.default.fileExists(atPath: url.path) {
            // Mark it as used, so it is not the next one to go.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return url
        }
        let task: Task<URL, Error> = lock.withLock {
            if let task = running[url] { return task }
            let task = Task<URL, Error> { [self] in
                defer { lock.withLock { running[url] = nil } }
                try await make(path: path, window: window, url: url)
                trim(keeping: url)
                return url
            }
            running[url] = task
            return task
        }
        return try await task.value
    }

    private func make(path: String, window: PreviewWindow, url: URL) async throws {
        guard let ffmpeg = PreviewCache.ffmpeg else {
            throw EngineRunError(message: "ffmpeg is needed to preview this file; it was not found at \(PreviewCache.ffmpegPaths[0]).")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let part = url.deletingPathExtension().appendingPathExtension("part.mp4")
        try? FileManager.default.removeItem(at: part)
        let invocation = EngineInvocation(executable: ffmpeg, arguments: PreviewCache.arguments(input: path, output: part.path, window: window),
                                          environment: ProcessInfo.processInfo.environment)
        let output: EngineOutput
        do {
            output = try await EngineRunner.run(invocation, timeout: 240)
        } catch {
            try? FileManager.default.removeItem(at: part)
            throw error
        }
        let size = ((try? FileManager.default.attributesOfItem(atPath: part.path))?[.size] as? NSNumber)?.int64Value ?? 0
        guard output.status == 0, size > 1000 else {
            try? FileManager.default.removeItem(at: part)
            let said = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).last.map(String.init)
            throw EngineRunError(message: "ffmpeg could not make a preview" + (said.map { ": \($0)" } ?? "."))
        }
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: part, to: url)
    }

    struct Entry: Equatable {
        var url: URL
        var size: Int64
        var modified: Date
    }

    /// Which clips to delete so that the newest ones fit the limits. `keeping` is never deleted.
    static func evictions(_ entries: [Entry], maxBytes: Int64, maxFiles: Int, keeping: URL? = nil) -> [URL] {
        // One folder can be spelled in more than one way (/var and /private/var); compare what the paths resolve to.
        func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().path }
        let protected = keeping.map(resolved)
        // The clip in use counts first; the room that is left goes to the newest of the others.
        let inUse = entries.filter { resolved($0.url) == protected }
        var kept = inUse.count
        var bytes = inUse.reduce(Int64(0)) { $0 + $1.size }
        var remove: [URL] = []
        for entry in entries.sorted(by: { ($0.modified, $0.url.path) > ($1.modified, $1.url.path) }) where resolved(entry.url) != protected {
            if kept < maxFiles && bytes + entry.size <= maxBytes {
                kept += 1
                bytes += entry.size
            } else {
                remove.append(entry.url)
            }
        }
        return remove
    }

    func entries() -> [Entry] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        return urls.compactMap { url in
            guard url.pathExtension == "mp4", let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { return nil }
            return Entry(url: url, size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate ?? .distantPast)
        }
    }

    /// Deletes the oldest clips beyond the limits, and unfinished ones left by a run that was cut short.
    func trim(keeping: URL? = nil) {
        let all = entries()
        let inProgress = lock.withLock { Set(running.keys.map { $0.deletingPathExtension().appendingPathExtension("part.mp4") }) }
        let finished = all.filter { !$0.url.lastPathComponent.hasSuffix(".part.mp4") }
        let stale = all.filter { $0.url.lastPathComponent.hasSuffix(".part.mp4") && !inProgress.contains($0.url) && $0.modified < Date().addingTimeInterval(-600) }
        for url in PreviewCache.evictions(finished, maxBytes: maxBytes, maxFiles: maxFiles, keeping: keeping) + stale.map(\.url) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
