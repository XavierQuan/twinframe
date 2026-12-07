import Foundation

/// Where removed files go. Plain string arithmetic, checked by the self-test.
///
/// A removed file moves to `<library folder>/.twinframe-quarantine/<its path relative to the
/// library folder>`. The engine skips every folder whose name starts with a dot, so nothing in
/// there is scanned.
enum QuarantinePaths {
    static let folderName = ".twinframe-quarantine"
    /// The longest path the system calls accept.
    static let maxPathBytes = 1023

    /// The path without `.`, `..`, doubled or trailing slashes. Symbolic links are not resolved:
    /// the comparison stays between the strings the engine recorded. Nil for a relative path.
    static func normalize(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    static func quarantineRoot(library: String) -> String? {
        guard let root = normalize(library), root != "/" else { return nil }
        return root + "/" + folderName
    }

    /// The path below the root, or nil when the path is not strictly inside it.
    static func relativePath(of path: String, in root: String) -> String? {
        guard let path = normalize(path), let root = normalize(root), root != "/" else { return nil }
        let prefix = root + "/"
        guard path.hasPrefix(prefix), path.count > prefix.count else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    static func isInsideQuarantine(_ path: String, library: String) -> Bool {
        guard let root = quarantineRoot(library: library), let path = normalize(path) else { return false }
        return path == root || path.hasPrefix(root + "/")
    }

    /// Where a library file goes. Nil when the file is not inside the library folder, or is
    /// already inside the quarantine folder.
    static func destination(for path: String, library: String) -> String? {
        guard let relative = relativePath(of: path, in: library),
              let root = quarantineRoot(library: library),
              !isInsideQuarantine(path, library: library) else { return nil }
        return root + "/" + relative
    }

    /// The reverse: the library path a quarantined file came from.
    static func originalPath(forQuarantined path: String, library: String) -> String? {
        guard let root = quarantineRoot(library: library), let library = normalize(library),
              let relative = relativePath(of: path, in: root) else { return nil }
        return library + "/" + relative
    }

    /// The library folder a quarantined path lies in: everything before the quarantine folder.
    static func libraryFolder(ofQuarantined path: String) -> String? {
        guard let path = normalize(path), let range = path.range(of: "/" + folderName + "/") else { return nil }
        let library = String(path[..<range.lowerBound])
        return library.isEmpty ? nil : library
    }

    /// The path with a number before the extension: "clip.mp4" becomes "clip (2).mp4". Used when
    /// something is already at the place a file should go to; nothing is ever replaced.
    static func alternative(_ path: String, number: Int) -> String {
        let directory = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        // A name such as ".hidden" has no stem of its own.
        let numbered = stem.isEmpty ? "\(name) (\(number))" : (ext.isEmpty ? "\(stem) (\(number))" : "\(stem) (\(number)).\(ext)")
        return directory == "/" ? "/" + numbered : directory + "/" + numbered
    }

    /// Folders between `root` and the file's own folder, outermost first, for creating them one by one.
    static func foldersToCreate(for path: String, below root: String) -> [String] {
        guard let relative = relativePath(of: path, in: root), let root = normalize(root) else { return [] }
        var folders: [String] = []
        var current = root
        for part in relative.split(separator: "/").dropLast() {
            current += "/" + part
            folders.append(current)
        }
        return folders
    }

    /// Paths as the ledger and a directory listing may spell them: a network share can hand back
    /// another Unicode form than the one that was stored.
    static func comparisonKey(_ path: String) -> String {
        (normalize(path) ?? path).precomposedStringWithCanonicalMapping
    }
}
