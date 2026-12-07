import Darwin
import Foundation

// The file-system calls behind removal, put back and permanent deletion.
//
// Everything that touches a video file goes through `FileOps`, so the rules are in one place:
//   - a move is a rename on one volume. Nothing here copies file contents, ever;
//   - a move never replaces what is at the destination;
//   - nothing is deleted except by `unlink` (one file) and `removeEmptyDirectory` (rmdir, which
//     cannot remove a folder that still holds anything).
// The self-test runs the same code against a temporary folder and wraps it to inject failures.

/// What `lstat` says about a path. Symbolic links are reported as links, never followed.
struct FileInfo: Equatable {
    enum Kind: Equatable {
        case regular
        case directory
        case symlink
        case other
    }

    var kind: Kind
    var size: Int64
    var device: UInt64
    var inode: UInt64

    var isRegular: Bool { kind == .regular }
    var isDirectory: Bool { kind == .directory }
}

struct FileOpsError: LocalizedError, Equatable {
    var operation: String
    var path: String
    var code: Int32

    var errorDescription: String? {
        "\(operation) failed for \(path): \(String(cString: strerror(code)))"
    }

    /// The two paths are on different volumes.
    var isCrossVolume: Bool { code == EXDEV }
    /// Something is already at the destination.
    var isOccupied: Bool { code == EEXIST }
}

protocol FileOps {
    /// `lstat`. Returns nil when nothing is at the path; throws when the path cannot be examined.
    func info(_ path: String) throws -> FileInfo?
    /// True when the current user may create entries in the directory.
    func isWritableDirectory(_ path: String) -> Bool
    /// True when the volume that holds the path is mounted read-only.
    func isReadOnlyVolume(_ path: String) -> Bool
    /// `mkdir` for one level. The parent must exist.
    func makeDirectory(_ path: String) throws
    /// Renames within one volume. Fails when something is at the destination (EEXIST) and when the
    /// two paths are on different volumes (EXDEV). Never copies.
    func renameExclusive(from source: String, to destination: String) throws
    /// Deletes one file for good.
    func unlink(_ path: String) throws
    /// `rmdir`: removes the directory only when it is empty. Returns whether it was removed.
    @discardableResult func removeEmptyDirectory(_ path: String) -> Bool
    /// Every regular file below the directory, without following symbolic links.
    func regularFiles(under directory: String) throws -> [String]
}

extension FileOps {
    /// `info`, with an unreadable path treated as "nothing usable there".
    func infoOrNil(_ path: String) -> FileInfo? {
        (try? info(path)) ?? nil
    }
}

/// The real thing: POSIX calls on the local or network file system.
struct PosixFileOps: FileOps {
    /// False takes the route for volumes that cannot rename exclusively. Only the self-test sets it.
    var useExclusiveRename = true

    func info(_ path: String) throws -> FileInfo? {
        var st = stat()
        if lstat(path, &st) != 0 {
            let code = errno
            if code == ENOENT || code == ENOTDIR { return nil }
            throw FileOpsError(operation: "Reading", path: path, code: code)
        }
        let kind: FileInfo.Kind
        switch st.st_mode & S_IFMT {
        case S_IFREG: kind = .regular
        case S_IFDIR: kind = .directory
        case S_IFLNK: kind = .symlink
        default: kind = .other
        }
        return FileInfo(kind: kind, size: Int64(st.st_size), device: UInt64(UInt32(bitPattern: st.st_dev)), inode: UInt64(st.st_ino))
    }

    func isWritableDirectory(_ path: String) -> Bool {
        access(path, W_OK | X_OK) == 0
    }

    func isReadOnlyVolume(_ path: String) -> Bool {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return false }
        return fs.f_flags & UInt32(MNT_RDONLY) != 0
    }

    func makeDirectory(_ path: String) throws {
        if mkdir(path, 0o755) != 0 {
            throw FileOpsError(operation: "Creating the folder", path: path, code: errno)
        }
    }

    func renameExclusive(from source: String, to destination: String) throws {
        if useExclusiveRename {
            if renamex_np(source, destination, UInt32(RENAME_EXCL)) == 0 { return }
            let code = errno
            guard code == ENOTSUP || code == EINVAL else {
                throw FileOpsError(operation: "Moving", path: source, code: code)
            }
        }
        // The volume cannot do an exclusive rename (some network shares). Make sure nothing is at
        // the destination, then rename. `rename` fails with EXDEV across volumes; it never copies.
        var st = stat()
        if lstat(destination, &st) == 0 {
            throw FileOpsError(operation: "Moving", path: source, code: EEXIST)
        }
        let probe = errno
        guard probe == ENOENT else {
            throw FileOpsError(operation: "Moving", path: source, code: probe)
        }
        if rename(source, destination) != 0 {
            throw FileOpsError(operation: "Moving", path: source, code: errno)
        }
    }

    func unlink(_ path: String) throws {
        if Darwin.unlink(path) != 0 {
            throw FileOpsError(operation: "Deleting", path: path, code: errno)
        }
    }

    @discardableResult
    func removeEmptyDirectory(_ path: String) -> Bool {
        rmdir(path) == 0
    }

    func regularFiles(under directory: String) throws -> [String] {
        var result: [String] = []
        var pending = [directory]
        while let current = pending.popLast() {
            guard let handle = opendir(current) else {
                throw FileOpsError(operation: "Listing", path: current, code: errno)
            }
            defer { closedir(handle) }
            while let entry = readdir(handle) {
                let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                    pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                let path = current + "/" + name
                // Not every file system fills in d_type, so ask lstat.
                guard let info = try self.info(path) else { continue }
                switch info.kind {
                case .directory: pending.append(path)
                case .regular: result.append(path)
                case .symlink, .other: break
                }
            }
        }
        return result.sorted()
    }
}
