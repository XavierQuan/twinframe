import AppKit
import ImageIO

/// Loads keyframe thumbnails out of the engine's packs.
///
/// A pack is `n` JPEG files concatenated; `frames.offsets` says where each one starts. Only the bytes
/// of the requested thumbnail are read, never the whole pack. Decoded images are cached.
final class ThumbnailStore: @unchecked Sendable {
    static let shared = ThumbnailStore()

    enum Request: Hashable {
        /// A specific keyframe of a file.
        case frame(fileID: Int64, index: Int)
        /// A frame that stands for the file in lists.
        case representative(fileID: Int64)
    }

    private let images = NSCache<NSString, NSImage>()
    private let indexes = NSCache<NSNumber, IndexBox>()
    private let lock = NSLock()
    private var pendingCount = 0
    private var database: LibraryDatabase?
    private var blurred = false

    private final class IndexBox {
        let index: FrameIndex?
        init(_ index: FrameIndex?) { self.index = index }
    }

    private init() {
        images.countLimit = 3000
        images.totalCostLimit = 192 * 1024 * 1024
        indexes.countLimit = 4000
    }

    /// Number of thumbnails being loaded; the snapshot mode waits for zero.
    var pending: Int {
        lock.withLock { pendingCount }
    }

    func attach(_ database: LibraryDatabase?) {
        lock.withLock { self.database = database }
        indexes.removeAllObjects()
    }

    /// When on, thumbnails are reduced to a few blurred blobs of colour.
    var blur: Bool {
        get {
            lock.withLock { blurred }
        }
        set {
            let changed = lock.withLock { () -> Bool in
                let changed = blurred != newValue
                blurred = newValue
                return changed
            }
            if changed { images.removeAllObjects() }
        }
    }

    /// Remembers an index that was loaded with a group, so its thumbnails need no extra query.
    func remember(_ index: FrameIndex) {
        indexes.setObject(IndexBox(index), forKey: NSNumber(value: index.fileID))
    }

    /// An image that is already decoded, without waiting. Rows that reappear use this and do not flash.
    func cachedImage(for request: Request) -> NSImage? {
        switch request {
        case .frame(let fileID, let index):
            return images.object(forKey: key(fileID, index))
        case .representative(let fileID):
            guard let index = indexes.object(forKey: NSNumber(value: fileID))?.index?.representativeIndex else { return nil }
            return images.object(forKey: key(fileID, index))
        }
    }

    func image(for request: Request) async -> NSImage? {
        adjustPending(1)
        defer { adjustPending(-1) }
        let fileID: Int64
        switch request {
        case .frame(let id, _), .representative(let id): fileID = id
        }
        guard let index = await frameIndex(fileID: fileID) else { return nil }
        let frame: Int
        switch request {
        case .frame(_, let k): frame = k
        case .representative:
            guard let k = index.representativeIndex else { return nil }
            frame = k
        }
        let cacheKey = key(fileID, frame)
        if let cached = images.object(forKey: cacheKey) { return cached }
        guard let path = index.packPath, let range = index.byteRange(of: frame) else { return nil }
        let blur = self.blur
        let image = await Task.detached(priority: .userInitiated) {
            ThumbnailStore.decode(path: path, offset: range.offset, length: range.length, blur: blur)
        }.value
        if let image {
            images.setObject(image, forKey: cacheKey, cost: Int(image.size.width * image.size.height) * 4)
        }
        return image
    }

    func frameIndex(fileID: Int64) async -> FrameIndex? {
        if let box = indexes.object(forKey: NSNumber(value: fileID)) { return box.index }
        guard let database = lock.withLock({ self.database }) else { return nil }
        let index = try? await database.frameIndex(fileID: fileID)
        // A file that is not analysed yet may get its thumbnails later: do not cache the miss.
        if let index { indexes.setObject(IndexBox(index), forKey: NSNumber(value: fileID)) }
        return index
    }

    private func key(_ fileID: Int64, _ frame: Int) -> NSString {
        "\(fileID):\(frame)" as NSString
    }

    private func adjustPending(_ delta: Int) {
        lock.withLock { pendingCount += delta }
    }

    /// Reads `length` bytes at `offset` and decodes them as one JPEG.
    static func decode(path: String, offset: UInt64, length: Int, blur: Bool) -> NSImage? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: length), data.count == length else { return nil }
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            else { return nil }
            let final = blur ? (blurred(image) ?? image) : image
            return NSImage(cgImage: final, size: NSSize(width: image.width, height: image.height))
        } catch {
            return nil
        }
    }

    /// Shrinks the picture to about ten pixels and scales it back up, which leaves only soft colour.
    private static func blurred(_ image: CGImage) -> CGImage? {
        let longSide = max(image.width, image.height)
        guard longSide > 0 else { return nil }
        let scale = 10.0 / Double(longSide)
        let smallWidth = max(2, Int((Double(image.width) * scale).rounded()))
        let smallHeight = max(2, Int((Double(image.height) * scale).rounded()))
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.noneSkipLast.rawValue
        guard let small = CGContext(data: nil, width: smallWidth, height: smallHeight, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info)
        else { return nil }
        small.interpolationQuality = .medium
        small.draw(image, in: CGRect(x: 0, y: 0, width: smallWidth, height: smallHeight))
        guard let tiny = small.makeImage(),
              let large = CGContext(data: nil, width: image.width / 2, height: image.height / 2, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info)
        else { return nil }
        large.interpolationQuality = .high
        large.draw(tiny, in: CGRect(x: 0, y: 0, width: image.width / 2, height: image.height / 2))
        return large.makeImage()
    }
}
