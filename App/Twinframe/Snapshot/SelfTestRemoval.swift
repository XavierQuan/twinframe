import Foundation

// Self-test of removal: where files go, which files may go, and what happens on disk and in the
// ledger when they are moved, put back and deleted. The planner is checked against a file system
// in memory; everything else runs on real files in a temporary folder.
extension SelfTest {
    static func removalTests() {
        quarantinePaths()
        plannerRefusals()
        plannerChoices()
        do {
            try closedDatabase()
            try exclusiveRename()
            try removalOnDisk()
            try removalFailures()
            try partialCopiesOnDisk()
            try putBackOnDisk()
            try purgeOnDisk()
            try reconcileOnDisk()
            try secondVolume()
        } catch {
            check("removal tests ran to the end", false, "\(error)")
        }
    }

    // MARK: Paths

    private static func quarantinePaths() {
        let q = "/lib/" + QuarantinePaths.folderName
        check("path: normalized", QuarantinePaths.normalize("/a//b/./c/../d/") == "/a/b/d" && QuarantinePaths.normalize("rel/x") == nil)
        check("path: quarantine folder", QuarantinePaths.quarantineRoot(library: "/lib/") == q && QuarantinePaths.quarantineRoot(library: "/") == nil)
        check("path: a file keeps its place below the quarantine folder",
              QuarantinePaths.destination(for: "/lib/A/B/x.mp4", library: "/lib") == q + "/A/B/x.mp4")
        check("path: dots and a trailing slash do not matter",
              QuarantinePaths.destination(for: "/lib/A/../B/./x.mp4", library: "/lib/") == q + "/B/x.mp4")
        check("path: outside the library", QuarantinePaths.destination(for: "/library2/x.mp4", library: "/lib") == nil
              && QuarantinePaths.destination(for: "/lib/../etc/x.mp4", library: "/lib") == nil
              && QuarantinePaths.destination(for: "/lib", library: "/lib") == nil
              && QuarantinePaths.destination(for: "x.mp4", library: "/lib") == nil)
        check("path: a file in the quarantine folder is not a library file",
              QuarantinePaths.destination(for: q + "/A/x.mp4", library: "/lib") == nil && QuarantinePaths.isInsideQuarantine(q + "/A/x.mp4", library: "/lib")
              && !QuarantinePaths.isInsideQuarantine("/lib/A/x.mp4", library: "/lib"))
        check("path: back from quarantine", QuarantinePaths.originalPath(forQuarantined: q + "/A/B/x.mp4", library: "/lib") == "/lib/A/B/x.mp4"
              && QuarantinePaths.originalPath(forQuarantined: "/lib/A/x.mp4", library: "/lib") == nil)
        check("path: library of a quarantined file", QuarantinePaths.libraryFolder(ofQuarantined: q + "/A/x.mp4") == "/lib"
              && QuarantinePaths.libraryFolder(ofQuarantined: "/lib/A/x.mp4") == nil)
        check("path: numbered name", QuarantinePaths.alternative("/q/A/clip.mp4", number: 2) == "/q/A/clip (2).mp4"
              && QuarantinePaths.alternative("/q/clip", number: 3) == "/q/clip (3)"
              && QuarantinePaths.alternative("/q/a.tar.gz", number: 2) == "/q/a.tar (2).gz",
              QuarantinePaths.alternative("/q/A/clip.mp4", number: 2))
        check("path: folders to create", QuarantinePaths.foldersToCreate(for: q + "/A/B/x.mp4", below: q) == [q + "/A", q + "/A/B"]
              && QuarantinePaths.foldersToCreate(for: q + "/x.mp4", below: q).isEmpty)
        check("path: one Unicode form for comparing", QuarantinePaths.comparisonKey("/q/cafe\u{301}.mp4") == QuarantinePaths.comparisonKey("/q/caf\u{e9}.mp4"))
    }

    // MARK: Planner

    private struct World {
        var ops = FakeFileOps()
        var x = PlanFile(id: 1, path: "/lib/A/x.mp4", relPath: "A/x.mp4", name: "x.mp4", size: 1000)
        var y = PlanFile(id: 2, path: "/lib/B/y.mp4", relPath: "B/y.mp4", name: "y.mp4", size: 2000)
        var facts: RemovalFacts

        /// Two copies of one video: x is marked for removal, y is the keeper.
        init() {
            ops.add("/lib", .directory)
            ops.add(x.path, size: x.size)
            ops.add(y.path, size: y.size)
            let group = PlanGroup(id: 10, kind: "same_video", confidence: 0.9, keeper: 2, members: [
                PlanMember(file: y, role: "keep", rank: 0, decision: nil, removed: false),
                PlanMember(file: x, role: "duplicate", rank: 1, decision: .remove, removed: false),
            ])
            facts = RemovalFacts(root: "/lib", marked: [x], removedIDs: [], groups: [1: [group]])
        }

        var planner: RemovalPlanner { RemovalPlanner(facts: facts, ops: ops) }

        func refusal(_ file: PlanFile? = nil) -> RemovalRefusal? {
            if case .failure(let refused) = planner.check(file ?? x) { return refused.reason }
            return nil
        }

        func move(_ file: PlanFile? = nil) -> PlannedMove? {
            if case .success(let move) = planner.check(file ?? x) { return move }
            return nil
        }

        /// Changes a member in every group of file 1 that holds it.
        mutating func setMember(_ id: Int64, decision: Decision? = nil, removed: Bool = false) {
            var groups = facts.groups[1] ?? []
            for g in groups.indices {
                for m in groups[g].members.indices where groups[g].members[m].file.id == id {
                    groups[g].members[m].decision = decision
                    groups[g].members[m].removed = removed
                }
            }
            facts.groups[1] = groups
        }
    }

    private static func plannerRefusals() {
        let q = "/lib/" + QuarantinePaths.folderName
        var w = World()
        check("planner: a marked duplicate with its keeper on disk may go", w.refusal() == nil, "\(String(describing: w.refusal()))")

        w = World(); w.facts.root = nil
        check("refusal: no library folder", w.refusal() == .noLibraryFolder)
        w = World(); w.ops.entries["/lib"] = nil
        check("refusal: library not reachable", w.refusal() == .libraryUnreachable("/lib") && w.refusal()!.stopsTheBatch)
        w = World(); w.ops.unreadable = ["/lib"]
        check("refusal: library cannot be examined", w.refusal() == .libraryUnreachable("/lib"))
        w = World(); w.ops.unwritable = ["/lib"]
        check("refusal: library not writable", w.refusal() == .libraryNotWritable("/lib"))
        w = World(); w.ops.readOnly = true
        check("refusal: read-only volume", w.refusal() == .libraryNotWritable("/lib"))
        w = World(); w.ops.add(q, .symlink)
        check("refusal: quarantine folder is a link", { if case .quarantineFolderUnusable = w.refusal() { return true }; return false }())
        w = World(); w.ops.add(q, .directory, device: 2)
        check("refusal: quarantine folder on another volume", { if case .quarantineFolderUnusable = w.refusal() { return true }; return false }())
        w = World(); w.ops.add(q, .directory); w.ops.unwritable = [q]
        check("refusal: quarantine folder not writable", { if case .quarantineFolderUnusable = w.refusal() { return true }; return false }())
        w = World(); w.ops.add(q, .directory)
        check("planner: an existing quarantine folder is fine", w.refusal() == nil)

        w = World(); w.facts.removedIDs = [1]
        check("refusal: already removed", w.refusal() == .alreadyRemoved)
        w = World()
        let outside = PlanFile(id: 1, path: "/elsewhere/x.mp4", relPath: "x.mp4", name: "x.mp4", size: 1000)
        w.ops.add(outside.path)
        check("refusal: outside the library", w.refusal(outside) == .outsideLibrary)
        let sneaky = PlanFile(id: 1, path: "/lib/../elsewhere/x.mp4", relPath: "x.mp4", name: "x.mp4", size: 1000)
        check("refusal: outside the library through ..", w.refusal(sneaky) == .outsideLibrary)
        let sibling = PlanFile(id: 1, path: "/lib2/x.mp4", relPath: "x.mp4", name: "x.mp4", size: 1000)
        check("refusal: a folder that only starts like the library", w.refusal(sibling) == .outsideLibrary)
        let quarantined = PlanFile(id: 1, path: q + "/A/x.mp4", relPath: "A/x.mp4", name: "x.mp4", size: 1000)
        check("refusal: inside the quarantine folder", w.refusal(quarantined) == .insideQuarantine)
        let long = PlanFile(id: 1, path: "/lib/" + String(repeating: "d/", count: 520) + "x.mp4", relPath: "x.mp4", name: "x.mp4", size: 1000)
        check("refusal: path too long", w.refusal(long) == .pathTooLong)

        w = World(); w.facts.groups = [:]
        check("refusal: not in any group", w.refusal() == .notInAnyGroup)
        w = World(); w.facts.groups[1]![0].confidence = 0.6
        check("refusal: only review-level groups, pointing to the Review queue",
              w.refusal() == .onlyReviewLevel && w.refusal()!.message.contains("Review queue"))
        w = World(); w.facts.groups[1]![0].confidence = 0.6999
        check("refusal: just below 0.7", w.refusal() == .onlyReviewLevel)
        w = World(); w.facts.groups[1]![0].confidence = nil
        check("refusal: no confidence recorded", w.refusal() == .onlyReviewLevel)
        w = World(); w.facts.groups[1]![0].confidence = 0.7
        check("planner: exactly 0.7 is confident", w.refusal() == nil)
        w = World(); w.setMember(2, removed: true)
        check("refusal: the only remaining file of its group", w.refusal() == .onlyRemainingFile)
        w = World(); w.facts.removedIDs = [2]
        check("refusal: the only remaining file (other one in the removed set)", w.refusal() == .onlyRemainingFile)
        w = World(); w.setMember(2, decision: .remove)
        check("refusal: every other copy is marked for removal", w.refusal() == .everyCopyMarked)

        w = World(); w.ops.entries[w.x.path] = nil
        check("refusal: the file is missing", w.refusal() == .missing)
        w = World(); w.ops.add(w.x.path, .symlink)
        check("refusal: a link, not a regular file", w.refusal() == .notRegularFile)
        w = World(); w.ops.add(w.x.path, .directory)
        check("refusal: a folder, not a regular file", w.refusal() == .notRegularFile)
        w = World(); w.ops.unreadable = [w.x.path]
        check("refusal: the file cannot be examined", { if case .unreadable = w.refusal() { return true }; return false }())
        w = World(); w.ops.add(w.x.path, size: 999)
        check("refusal: size differs from the recorded one", w.refusal() == .sizeChanged(recorded: 1000, actual: 999))
        w = World(); w.ops.add(w.x.path, size: 1000, device: 2)
        check("refusal: on another volume than the quarantine folder", w.refusal() == .differentVolume)

        func keptProblem(_ change: (inout World) -> Void) -> String? {
            var w = World()
            change(&w)
            if case .keptCopyUnavailable(let name, let problem) = w.refusal(), name == "y.mp4" { return problem }
            return nil
        }
        check("refusal: the copy that would stay is not on disk", keptProblem { $0.ops.entries[$0.y.path] = nil } == "is not on disk")
        check("refusal: the copy that would stay changed size", keptProblem { $0.ops.add($0.y.path, size: 5) } == "has changed since it was analysed")
        check("refusal: the copy that would stay is a link", keptProblem { $0.ops.add($0.y.path, .symlink, size: 2000) } == "is not a regular file")
        check("refusal: the copy that would stay cannot be examined", keptProblem { $0.ops.unreadable = [$0.y.path] } == "cannot be examined")
        check("refusal: the copy that would stay is the same file on disk",
              keptProblem { $0.ops.add($0.x.path, size: 1000, inode: 7); $0.ops.add($0.y.path, size: 2000, inode: 7) } == "is the same file on disk under another name")

        // Every reason has words for the confirmation sheet.
        let all: [RemovalRefusal] = [.noLibraryFolder, .libraryUnreachable("/lib"), .libraryNotWritable("/lib"), .quarantineFolderUnusable("x"),
                                     .alreadyRemoved, .noLongerMarked, .outsideLibrary, .insideQuarantine, .pathTooLong, .notInAnyGroup,
                                     .onlyReviewLevel, .onlyRemainingFile, .everyCopyMarked, .missing, .notRegularFile, .unreadable("x"),
                                     .sizeChanged(recorded: 2, actual: 1), .differentVolume, .keptCopyUnavailable(name: "y", problem: "is not on disk"),
                                     .onlyPartialCopyStays(name: "y")]
        check("refusal: every reason has a message", all.allSatisfy { $0.message.count > 12 } && Set(all.map(\.message)).count == all.count)
        check("refusal: only library problems stop a batch", all.filter(\.stopsTheBatch).count == 4)
    }

    private static func plannerChoices() {
        let q = "/lib/" + QuarantinePaths.folderName
        var w = World()
        let move = w.move()
        check("choice: the keeper stays, the file goes below the quarantine folder",
              move?.kept.id == 2 && move?.destination == q + "/A/x.mp4" && move?.keptCovers == true && move?.groupID == 10, "\(String(describing: move))")

        // A third copy z: used when the keeper cannot stay.
        func three() -> (World, PlanFile) {
            var w = World()
            let z = PlanFile(id: 3, path: "/lib/C/z.mp4", relPath: "C/z.mp4", name: "z.mp4", size: 3000)
            w.ops.add(z.path, size: z.size)
            w.facts.groups[1]![0].members.append(PlanMember(file: z, role: "duplicate", rank: 2, decision: nil, removed: false))
            return (w, z)
        }
        var (w3, _) = three()
        check("choice: the suggested keeper is preferred", w3.move()?.kept.id == 2)
        w3.setMember(2, decision: .remove)
        check("choice: a keeper that is marked for removal cannot stay; the next copy does", w3.move()?.kept.id == 3)
        (w3, _) = three()
        w3.ops.entries[w3.y.path] = nil
        check("choice: a keeper that is not on disk cannot stay; the next copy does", w3.move()?.kept.id == 3)
        (w3, _) = three()
        w3.facts.groups[1]![0].keeper = nil
        w3.setMember(3, decision: .keep)
        check("choice: without a keeper, a file marked to keep is preferred", w3.move()?.kept.id == 3)

        // Contained: y is the long file (keeper), x an excerpt of it.
        w = World(); w.facts.groups[1]![0].kind = "contained"
        check("choice: removing an excerpt while the long file stays is complete", w.move()?.keptCovers == true)
        w = World(); w.facts.groups[1]![0].kind = "contained"; w.facts.groups[1]![0].keeper = 1
        check("refusal: the long file does not go while only an excerpt would stay", w.refusal() == .onlyPartialCopyStays(name: "y.mp4"))
        var loose = RemovalPlanner(facts: w.facts, ops: w.ops, allowPartialCopies: true)
        check("choice: unless asked for, and then it is flagged", { if case .success(let move) = loose.check(w.x) { return !move.keptCovers && move.kept.id == 2 }; return false }())
        w = World(); w.facts.groups[1]![0].kind = "overlap"
        check("refusal: a file does not go while only an overlapping one would stay", w.refusal() == .onlyPartialCopyStays(name: "y.mp4"))
        loose = RemovalPlanner(facts: w.facts, ops: w.ops, allowPartialCopies: true)
        check("choice: an overlapping file stays only when asked for", { if case .success(let move) = loose.check(w.x) { return !move.keptCovers }; return false }())
        check("plan: files held back for an incomplete copy are listed", w.planner.plan().heldBack.map(\.file.id) == [1] && loose.plan().heldBack.isEmpty
              && loose.plan().partialCopies.map(\.file.id) == [1])
        // Running times: the engine picks its keeper by picture quality, so the keeper can be the shorter file.
        func timed(_ removed: Double?, _ kept: Double?) -> World {
            var w = World()
            w.x.duration = removed
            w.y.duration = kept
            w.facts.marked = [w.x]
            var group = w.facts.groups[1]![0]
            group.members = [PlanMember(file: w.y, role: "keep", rank: 0, decision: nil, removed: false),
                             PlanMember(file: w.x, role: "duplicate", rank: 1, decision: .remove, removed: false)]
            w.facts.groups[1] = [group]
            return w
        }
        check("refusal: a 3:00 file does not go while only a 1:51 copy of the same video would stay",
              timed(180, 111).refusal() == .onlyPartialCopyStays(name: "y.mp4"))
        check("choice: a copy that plays 4% faster is a complete copy", timed(180, 172.8).move()?.keptCovers == true)
        check("choice: a longer copy is a complete copy", timed(111, 180).move()?.keptCovers == true)
        check("choice: without running times the kind of group decides", timed(nil, 111).move()?.keptCovers == true && timed(180, nil).move()?.keptCovers == true)
        check("choice: the shortest complete copy is 90% of the length", timed(100, 90).move()?.keptCovers == true && timed(100, 89.9).refusal() == .onlyPartialCopyStays(name: "y.mp4"))

        // A complete copy elsewhere is always preferred to an incomplete one.
        w = World()
        let excerpt = PlanFile(id: 4, path: "/lib/C/excerpt.mp4", relPath: "C/excerpt.mp4", name: "excerpt.mp4", size: 300)
        w.ops.add(excerpt.path, size: 300)
        let containing = PlanGroup(id: 12, kind: "contained", confidence: 0.99, keeper: 1, members: [
            PlanMember(file: w.x, role: "keep", rank: 0, decision: .remove, removed: false),
            PlanMember(file: excerpt, role: "contained", rank: 1, decision: nil, removed: false),
        ])
        w.facts.groups[1] = [containing] + w.facts.groups[1]!
        check("choice: a complete copy is preferred to an excerpt, whatever the confidence", w.move()?.kept.id == 2 && w.move()?.keptCovers == true)
        w.setMember(2, decision: .remove)
        check("refusal: with the complete copy marked too, the excerpt is not enough", w.refusal() == .onlyPartialCopyStays(name: "excerpt.mp4"))

        // Two groups for one file: a review-level one and a confident one.
        w = World()
        let z = PlanFile(id: 3, path: "/lib/C/z.mp4", relPath: "C/z.mp4", name: "z.mp4", size: 3000)
        w.ops.add(z.path, size: z.size)
        let weak = PlanGroup(id: 11, kind: "same_video", confidence: 0.6, keeper: 3, members: [
            PlanMember(file: z, role: "keep", rank: 0, decision: nil, removed: false),
            PlanMember(file: w.x, role: "duplicate", rank: 1, decision: .remove, removed: false),
        ])
        w.facts.groups[1] = [weak] + w.facts.groups[1]!
        check("choice: a confident group decides, a review-level one never does", w.move()?.kept.id == 2 && w.move()?.groupID == 10)
        w.ops.entries[w.y.path] = nil
        check("choice: a review-level group does not provide the copy that stays",
              { if case .keptCopyUnavailable = w.refusal() { return true }; return false }())

        // A whole plan: moves and refusals side by side.
        w = World()
        let lone = PlanFile(id: 5, path: "/lib/A/lone.mp4", relPath: "A/lone.mp4", name: "lone.mp4", size: 10)
        w.ops.add(lone.path, size: 10)
        w.facts.marked.append(lone)
        var plan = w.planner.plan()
        check("plan: one move, one refusal, sizes added up", plan.moves.map(\.file.id) == [1] && plan.refusals.map(\.file.id) == [5]
              && plan.refusals[0].reason == .notInAnyGroup && plan.bytes == 1000 && plan.blocker == nil && plan.quarantineRoot == q, "\(plan)")
        w.ops.entries["/lib"] = nil
        plan = w.planner.plan()
        check("plan: an unreachable library blocks everything", plan.moves.isEmpty && plan.refusals.count == 2 && plan.blocker == .libraryUnreachable("/lib"))
    }

    // MARK: On disk

    /// A WAL database that no program has open: the reader still gets in.
    private static func closedDatabase() throws {
        let folder = (NSTemporaryDirectory() as NSString).appendingPathComponent("twinframe-selftest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let path = folder + "/library.sqlite"
        // Made, filled and closed, as after the engine has ended cleanly.
        try DatabaseMaker.make(path: path)
        check("closed database: no log files beside it", !FileManager.default.fileExists(atPath: path + "-shm") && !FileManager.default.fileExists(atPath: path + "-wal"))
        let readOnly = try LibraryDatabase(path: path)
        let count = try Blocking.run { try await readOnly.poll(.init(lastDataVersion: nil, lastGroupSignature: nil, now: Date())) }.overview.totalFiles
        check("closed database: read-only access reads the file as it stands", readOnly.isStatic && count == 2
              && !FileManager.default.fileExists(atPath: path + "-shm"), "static \(readOnly.isStatic), files \(count)")
        check("database file: the open connection knows which file it has", readOnly.identity != nil && readOnly.identity == LibraryDatabase.identity(of: path)
              && LibraryDatabase.identity(of: path + ".nothing") == nil)
        var writer: LibraryWriter?
        let normal = try LibraryDatabase(path: path, makeWritable: { writer = try LibraryWriter(path: path) })
        let again = try Blocking.run { try await normal.poll(.init(lastDataVersion: nil, lastGroupSignature: nil, now: Date())) }.overview.totalFiles
        check("closed database: with the app's writer open it is read the normal way", !normal.isStatic && again == 2 && writer != nil && LibraryDatabase.inUse(path))
        // Another file takes the database's place: the connection that is open is told apart from it.
        try FileManager.default.moveItem(atPath: path, toPath: path + ".old")
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        try DatabaseMaker.make(path: path)
        check("database file: a file that replaced the open one is noticed", normal.identity != LibraryDatabase.identity(of: path)
              && normal.identity == LibraryDatabase.identity(of: path + ".old"))
    }

    private static func exclusiveRename() throws {
        let lib = try SelfTestLibrary()
        for ops in [PosixFileOps(), PosixFileOps(useExclusiveRename: false)] {
            let label = ops.useExclusiveRename ? "exclusive rename" : "rename on a volume without exclusive rename"
            let source = lib.path("source-\(ops.useExclusiveRename).bin"), taken = lib.path("taken-\(ops.useExclusiveRename).bin")
            try Data("source".utf8).write(to: URL(fileURLWithPath: source))
            try Data("occupant".utf8).write(to: URL(fileURLWithPath: taken))
            var refused = false
            do { try ops.renameExclusive(from: source, to: taken) } catch let error as FileOpsError { refused = error.isOccupied }
            check("\(label): never replaces what is there", refused
                  && (try? Data(contentsOf: URL(fileURLWithPath: taken))) == Data("occupant".utf8) && lib.exists(source))
            let free = lib.path("free-\(ops.useExclusiveRename).bin")
            try ops.renameExclusive(from: source, to: free)
            check("\(label): moves to a free name", !lib.exists(source) && (try? Data(contentsOf: URL(fileURLWithPath: free))) == Data("source".utf8))
        }
        let ops = PosixFileOps()
        let kinds = try [lib.path("free-true.bin"), lib.root, lib.path("nothing"), lib.path("free-true.bin/below")].map { try ops.info($0)?.kind }
        check("file info: regular file, folder, nothing", kinds == [.regular, .directory, nil, nil], "\(kinds)")
        symlink(lib.path("free-true.bin"), lib.path("link"))
        let link = try ops.info(lib.path("link"))
        check("file info: a link is reported as a link", link?.kind == .symlink)
        try FileManager.default.createDirectory(atPath: lib.path("d/e"), withIntermediateDirectories: true)
        check("rmdir leaves a folder that holds something", !ops.removeEmptyDirectory(lib.path("d")) && lib.exists(lib.path("d/e"))
              && ops.removeEmptyDirectory(lib.path("d/e")) && ops.removeEmptyDirectory(lib.path("d")))
        let listing = try ops.regularFiles(under: lib.root).map { ($0 as NSString).lastPathComponent }
        check("listing: regular files only, links not followed", listing == ["free-false.bin", "free-true.bin", "taken-false.bin", "taken-true.bin"], "\(listing)")
    }

    private static func poll(_ database: LibraryDatabase) throws -> LibraryDatabase.PollResult {
        try Blocking.run { try await database.poll(.init(lastDataVersion: nil, lastGroupSignature: nil, now: Date())) }
    }

    private static func service(_ lib: SelfTestLibrary, ops: FileOps = PosixFileOps()) throws -> QuarantineService {
        let service = QuarantineService(ops: ops, ledger: try LibraryWriter(path: lib.databasePath))
        service.settleDelay = 1000
        return service
    }

    private static func removalOnDisk() throws {
        // A database as an older engine made it: without the app's tables.
        let lib = try SelfTestLibrary()
        let one = try lib.addFile(1, "Alpha/one.mp4", bytes: 64)
        let two = try lib.addFile(2, "Alpha/Deep/two.mp4", bytes: 80)
        let keeper = try lib.addFile(3, "Beta/keeper.mp4", bytes: 96)
        let uncertain = try lib.addFile(4, "Beta/uncertain.mp4", bytes: 50)
        try lib.addFile(5, "Beta/uncertain-other.mp4", bytes: 50)
        try lib.addGroup(100, keeper: 3, members: [3, 1, 2])
        try lib.addGroup(101, confidence: 0.6, keeper: 5, members: [5, 4])
        try lib.mark([1, 2, 4])
        try lib.mark([3], "keep")

        let database = try LibraryDatabase(path: lib.databasePath)
        let before = try poll(database)
        check("before: three files marked, nothing removed, no ledger table yet",
              before.removal?.files == 3 && before.removals?.quarantined.isEmpty == true && lib.int("SELECT COUNT(*) FROM sqlite_master WHERE name = 'removals'") == 0)
        let facts = try Blocking.run { try await database.removalFacts() }
        check("facts: the marked files in folder order, with their groups",
              facts.marked.map(\.id) == [2, 1, 4] && facts.root == lib.root && facts.groups[1]?.map(\.id) == [100] && facts.groups[4]?.map(\.id) == [101]
              && facts.groups[1]?[0].members.map(\.file.id) == [3, 1, 2], "\(facts.marked.map(\.id))")
        let plan = RemovalPlanner(facts: facts, ops: PosixFileOps()).plan()
        check("plan on disk: two files go, the uncertain one stays",
              plan.moves.map(\.file.id) == [2, 1] && plan.moves.allSatisfy { $0.kept.id == 3 } && plan.bytes == 144
              && plan.refusals.map(\.file.id) == [4] && plan.refusals.first?.reason == .onlyReviewLevel, "\(plan)")
        check("planning touches nothing", lib.exists(one.path) && lib.exists(two.path) && !lib.exists(lib.root + "/" + QuarantinePaths.folderName))

        let service = try service(lib)
        var steps: [RemovalProgress] = []
        let outcome = service.remove(plan.moves.map(\.file) + [uncertain], facts: facts, progress: { steps.append($0) })
        check("remove: two moved, one refused, no error", outcome.moved.map(\.file.id) == [2, 1] && outcome.refused.map(\.file.id) == [4]
              && outcome.failure == nil && outcome.notAttempted.isEmpty && !outcome.stoppedByUser && outcome.movedBytes == 144, "\(outcome)")
        check("remove: progress for every file", steps.map(\.index) == [0, 1, 2] && steps.allSatisfy { $0.total == 3 })
        check("remove: the files are in the quarantine folder, under their own folders",
              lib.holds(lib.quarantinePath("Alpha/one.mp4"), file: 1) && lib.holds(lib.quarantinePath("Alpha/Deep/two.mp4"), file: 2, bytes: 80)
              && outcome.moved.map(\.quarantinePath) == [lib.quarantinePath("Alpha/Deep/two.mp4"), lib.quarantinePath("Alpha/one.mp4")])
        check("remove: the sources are gone, the others untouched",
              !lib.exists(one.path) && !lib.exists(two.path) && lib.holds(keeper.path, file: 3, bytes: 96) && lib.holds(uncertain.path, file: 4, bytes: 50))
        check("ledger: one row per moved file",
              lib.int("SELECT COUNT(*) FROM removals") == 2
              && lib.text("SELECT original_path FROM removals WHERE file_id = 1") == one.path
              && lib.text("SELECT quarantine_path FROM removals WHERE file_id = 1") == lib.quarantinePath("Alpha/one.mp4")
              && lib.int("SELECT size FROM removals WHERE file_id = 2") == 80
              && lib.int("SELECT kept_file_id FROM removals WHERE file_id = 2") == 3
              && lib.int("SELECT COUNT(*) FROM removals WHERE removed_at > 1700000000 AND restored_at IS NULL AND purged_at IS NULL") == 2)
        check("ledger: the app made its own tables", lib.int("SELECT COUNT(*) FROM sqlite_master WHERE name IN ('removals', 'verdicts')") == 2)
        check("log: one 'removed' event per file", lib.int("SELECT COUNT(*) FROM run_log WHERE event = 'removed'") == 2
              && (lib.text("SELECT detail FROM run_log WHERE event = 'removed' ORDER BY rowid LIMIT 1") ?? "").contains("Alpha/Deep/two.mp4"))
        check("decisions: carried out for the moved files, kept for the others",
              lib.int("SELECT COUNT(*) FROM decisions WHERE file_id IN (1, 2)") == 0 && lib.text("SELECT decision FROM decisions WHERE file_id = 4") == "remove"
              && lib.text("SELECT decision FROM decisions WHERE file_id = 3") == "keep")
        // What the engine leaves out (lab/dupelim/scan.py, ACTIVE).
        check("engine view: removed files are not active",
              lib.int("SELECT COUNT(*) FROM files WHERE id NOT IN (SELECT file_id FROM removals WHERE restored_at IS NULL)") == 3)

        let after = try poll(database)
        check("poll: quarantined files with the copy that stayed",
              after.removals?.quarantined.map(\.fileID).sorted() == [1, 2] && after.removals?.quarantined.allSatisfy { $0.keptName == "keeper.mp4" && $0.keptFileID == 3 } == true
              && after.removals?.states == [1: .quarantined, 2: .quarantined] && after.removals?.quarantinedBytes == 144)
        check("poll: removed files are out of the marked-for-removal total", after.removal?.files == 1 && after.removal?.bytes == 50 && after.removal?.kept == 1)

        // A stale mark on a removed file (written by something else) still counts for nothing.
        try lib.mark([1])
        let stale = try poll(database)
        check("poll: a mark on a removed file is left out", stale.removal?.files == 1 && stale.decisions?[1] == nil && stale.decisions?[4] == .remove)
        let again = try Blocking.run { try await database.removalFacts() }
        check("facts: a removed file is not a candidate again", again.marked.map(\.id) == [4] && again.removedIDs == [1, 2])
        let second = service.remove([one], facts: again)
        check("remove: a file that is removed already is refused", second.moved.isEmpty && second.refused.first?.reason == .alreadyRemoved)
        let unmarked = service.remove([keeper], facts: again)
        check("remove: a file that is not marked is refused", unmarked.moved.isEmpty && unmarked.refused.first?.reason == .noLongerMarked && lib.exists(keeper.path))

        // Something already sits where a file should go: it is not replaced.
        try lib.addFile(6, "Alpha/clash.mp4", bytes: 70)
        try lib.addFile(7, "Beta/clash-keeper.mp4", bytes: 71)
        try lib.addGroup(102, keeper: 7, members: [7, 6])
        try lib.mark([6])
        try Data("occupant".utf8).write(to: URL(fileURLWithPath: lib.quarantinePath("Alpha/clash.mp4")))
        let clashFacts = try Blocking.run { try await database.removalFacts() }
        let clash = service.remove(clashFacts.marked.filter { $0.id == 6 }, facts: clashFacts)
        check("collision: the file gets a numbered name, the occupant stays as it is",
              clash.moved.first?.quarantinePath == lib.quarantinePath("Alpha/clash (2).mp4") && lib.holds(lib.quarantinePath("Alpha/clash (2).mp4"), file: 6, bytes: 70)
              && (try? Data(contentsOf: URL(fileURLWithPath: lib.quarantinePath("Alpha/clash.mp4")))) == Data("occupant".utf8)
              && lib.text("SELECT quarantine_path FROM removals WHERE file_id = 6") == lib.quarantinePath("Alpha/clash (2).mp4"), "\(clash)")

        // The file changed between the confirmation and the move.
        let changing = try lib.addFile(8, "Alpha/changing.mp4", bytes: 40)
        try lib.addFile(9, "Beta/changing-keeper.mp4", bytes: 41)
        try lib.addGroup(103, keeper: 9, members: [9, 8])
        try lib.mark([8])
        let changingFacts = try Blocking.run { try await database.removalFacts() }
        try Data("now something else".utf8).write(to: URL(fileURLWithPath: changing.path))
        let changed = service.remove([changing], facts: changingFacts)
        check("moment of removal: a file that changed since it was analysed stays",
              changed.moved.isEmpty && changed.refused.first?.reason == .sizeChanged(recorded: 40, actual: 18) && lib.exists(changing.path), "\(changed)")
    }

    private static func removalFailures() throws {
        func library() throws -> (SelfTestLibrary, [PlanFile], RemovalFacts) {
            let lib = try SelfTestLibrary(appTables: true)
            let files = try (1...3).map { try lib.addFile(Int64($0), "Alpha/f\($0).mp4", bytes: 60 + $0) }
            try lib.addFile(9, "Beta/keeper.mp4", bytes: 99)
            try lib.addGroup(100, keeper: 9, members: [9, 1, 2, 3])
            try lib.mark([1, 2, 3])
            let database = try LibraryDatabase(path: lib.databasePath)
            return (lib, files, try Blocking.run { try await database.removalFacts() })
        }
        func intact(_ lib: SelfTestLibrary, _ file: PlanFile) -> Bool {
            lib.holds(file.path, file: file.id, bytes: Int(file.size)) && !lib.exists(lib.quarantinePath(file.relPath))
        }

        // The rename of the second file fails.
        var (lib, files, facts) = try library()
        var faulty = FaultyFileOps()
        faulty.renameFailure[files[1].path] = EIO
        var outcome = try service(lib, ops: faulty).remove(files, facts: facts)
        check("failure: the batch stops at the first unexpected error",
              outcome.moved.map(\.file.id) == [1] && outcome.failure?.file?.id == 2 && outcome.notAttempted.map(\.id) == [3] && outcome.refused.isEmpty, "\(outcome)")
        check("failure: the report matches the disk and the ledger",
              lib.holds(lib.quarantinePath("Alpha/f1.mp4"), file: 1, bytes: 61) && intact(lib, files[1]) && intact(lib, files[2])
              && lib.int("SELECT COUNT(*) FROM removals") == 1 && lib.int("SELECT COUNT(*) FROM decisions WHERE decision = 'remove'") == 2
              && lib.int("SELECT COUNT(*) FROM run_log WHERE event = 'removed'") == 1)

        // The rename says the destination is on another volume: nothing is copied.
        (lib, files, facts) = try library()
        faulty = FaultyFileOps()
        faulty.renameFailure[files[0].path] = EXDEV
        outcome = try service(lib, ops: faulty).remove(files, facts: facts)
        check("failure: another volume is an error, never a copy",
              outcome.moved.isEmpty && (outcome.failure?.message.contains("another volume") ?? false) && outcome.notAttempted.count == 2
              && files.allSatisfy { intact(lib, $0) } && lib.int("SELECT COUNT(*) FROM removals") == 0, "\(outcome)")
        check("failure: no empty folders are left in the quarantine folder", !lib.exists(lib.root + "/" + QuarantinePaths.folderName))

        // The move cannot be confirmed afterwards: the file is taken back.
        (lib, files, facts) = try library()
        faulty = FaultyFileOps()
        faulty.invisibleAfterRename = [lib.quarantinePath("Alpha/f1.mp4")]
        outcome = try service(lib, ops: faulty).remove(files, facts: facts)
        check("failure: a move that cannot be confirmed is undone and stops the batch",
              outcome.moved.isEmpty && outcome.failure?.file?.id == 1 && (outcome.failure?.message.contains("moved back") ?? false)
              && files.allSatisfy { intact(lib, $0) } && lib.int("SELECT COUNT(*) FROM removals") == 0, "\(outcome)")

        // The ledger does not take the row: the file is taken back.
        (lib, files, facts) = try library()
        let unrecorded = QuarantineService(ops: PosixFileOps(), ledger: FailingLedger())
        unrecorded.settleDelay = 1000
        outcome = unrecorded.remove(files, facts: facts)
        check("failure: a move that cannot be recorded is undone and stops the batch",
              outcome.moved.isEmpty && outcome.failure?.file?.id == 1 && (outcome.failure?.message.contains("moved back") ?? false)
              && outcome.notAttempted.map(\.id) == [2, 3] && files.allSatisfy { intact(lib, $0) } && lib.int("SELECT COUNT(*) FROM removals") == 0, "\(outcome)")

        // The user stops the run.
        (lib, files, facts) = try library()
        var asked = 0
        outcome = try service(lib).remove(files, facts: facts, shouldStop: { asked += 1; return asked > 1 })
        check("stop: the run ends after the file it was on",
              outcome.moved.map(\.file.id) == [1] && outcome.stoppedByUser && outcome.notAttempted.map(\.id) == [2, 3] && outcome.failure == nil
              && intact(lib, files[1]) && intact(lib, files[2]))

        // The library stops being writable in the middle.
        (lib, files, facts) = try library()
        faulty = FaultyFileOps()
        faulty.unwritableAfter = 1
        outcome = try service(lib, ops: faulty).remove(files, facts: facts)
        check("failure: a library that stops being writable ends the batch",
              outcome.moved.map(\.file.id) == [1] && outcome.failure != nil && outcome.failure?.file == nil && outcome.notAttempted.map(\.id) == [2, 3]
              && intact(lib, files[1]) && intact(lib, files[2]), "\(outcome)")
    }

    /// The copy that would stay is only an excerpt: held back unless the user asked for it.
    private static func partialCopiesOnDisk() throws {
        let lib = try SelfTestLibrary(appTables: true)
        let long = try lib.addFile(1, "Alpha/long.mp4", bytes: 90)
        let excerpt = try lib.addFile(2, "Alpha/excerpt.mp4", bytes: 30)
        try lib.addGroup(100, kind: "contained", confidence: 0.99, keeper: 1, members: [1, 2])
        try lib.mark([1])
        let database = try LibraryDatabase(path: lib.databasePath)
        let facts = try Blocking.run { try await database.removalFacts() }
        let service = try service(lib)
        var outcome = service.remove(facts.marked, facts: facts)
        check("partial copy: the long file stays by default", outcome.moved.isEmpty && outcome.refused.first?.reason == .onlyPartialCopyStays(name: "excerpt.mp4")
              && lib.holds(long.path, file: 1, bytes: 90) && lib.int("SELECT COUNT(*) FROM removals") == 0, "\(outcome)")
        outcome = service.remove(facts.marked, facts: facts, allowPartialCopies: true)
        check("partial copy: moved when asked for, with the excerpt recorded as what stayed",
              outcome.moved.map(\.file.id) == [1] && lib.holds(lib.quarantinePath("Alpha/long.mp4"), file: 1, bytes: 90)
              && lib.int("SELECT kept_file_id FROM removals WHERE file_id = 1") == 2 && lib.holds(excerpt.path, file: 2, bytes: 30), "\(outcome)")
    }

    private static func putBackOnDisk() throws {
        let lib = try SelfTestLibrary(appTables: true)
        let one = try lib.addFile(1, "Alpha/Deep/one.mp4", bytes: 61)
        let two = try lib.addFile(2, "Alpha/two.mp4", bytes: 62)
        let three = try lib.addFile(3, "Alpha/three.mp4", bytes: 63)
        try lib.addFile(9, "Beta/keeper.mp4", bytes: 99)
        try lib.addGroup(100, keeper: 9, members: [9, 1, 2, 3])
        try lib.mark([1, 2, 3])
        let database = try LibraryDatabase(path: lib.databasePath)
        let service = try service(lib)
        let facts = try Blocking.run { try await database.removalFacts() }
        let removed = service.remove(facts.marked, facts: facts)
        check("put back: three files in quarantine to start with", removed.moved.count == 3 && removed.isClean)
        let records = try poll(database).removals?.quarantined.sorted { $0.fileID < $1.fileID } ?? []

        // Something took the place of file 2, and the folder of file 1 is gone.
        try Data("occupant".utf8).write(to: URL(fileURLWithPath: two.path))
        check("put back: the emptied folder can be removed", rmdir(lib.path("Alpha/Deep")) == 0)
        let outcome = service.putBack(records)
        check("put back: two return, the one whose place is taken stays in quarantine",
              outcome.done.map(\.fileID) == [1, 3] && outcome.skipped.map(\.record.fileID) == [2]
              && outcome.skipped.first?.reason == "Something is at its original place." && outcome.failure == nil, "\(outcome)")
        check("put back: the files are where they were, the folder is made again",
              lib.holds(one.path, file: 1, bytes: 61) && lib.holds(three.path, file: 3, bytes: 63)
              && !lib.exists(lib.quarantinePath("Alpha/Deep/one.mp4")) && !lib.exists(lib.quarantinePath("Alpha/three.mp4")))
        check("put back: nothing is replaced",
              (try? Data(contentsOf: URL(fileURLWithPath: two.path))) == Data("occupant".utf8) && lib.holds(lib.quarantinePath("Alpha/two.mp4"), file: 2, bytes: 62))
        check("put back: recorded in the ledger and the log",
              lib.int("SELECT COUNT(*) FROM removals WHERE restored_at IS NOT NULL AND file_id IN (1, 3)") == 2
              && lib.int("SELECT COUNT(*) FROM removals WHERE restored_at IS NULL AND file_id = 2") == 1
              && lib.int("SELECT COUNT(*) FROM run_log WHERE event = 'restored'") == 2)
        check("put back: emptied quarantine folders go, others stay",
              !lib.exists(lib.quarantinePath("Alpha/Deep")) && lib.exists(lib.quarantinePath("Alpha")))
        let after = try poll(database)
        check("put back: a restored file is in the library again, without a decision",
              after.removals?.states == [2: .quarantined] && after.decisions?[1] == nil
              && lib.int("SELECT COUNT(*) FROM files WHERE id NOT IN (SELECT file_id FROM removals WHERE restored_at IS NULL)") == 3)
        // The same, out-of-date record once more.
        let twice = service.putBack(records.filter { $0.fileID == 1 })
        check("put back: a file that is back already stays as it is", twice.done.isEmpty && twice.skipped.count == 1 && twice.failure == nil
              && lib.holds(one.path, file: 1, bytes: 61) && lib.int("SELECT COUNT(*) FROM run_log WHERE event = 'restored'") == 2, "\(twice)")

        // Moved back by hand: the file is at its place, only the ledger is behind.
        try FileManager.default.removeItem(atPath: two.path)
        try PosixFileOps().renameExclusive(from: lib.quarantinePath("Alpha/two.mp4"), to: two.path)
        let byHand = service.putBack(records.filter { $0.fileID == 2 })
        check("put back: a file moved back by hand is recorded as back",
              byHand.done.map(\.fileID) == [2] && lib.int("SELECT COUNT(*) FROM removals WHERE restored_at IS NULL") == 0 && lib.holds(two.path, file: 2, bytes: 62))
        // Neither here nor there.
        try lib.execute("UPDATE removals SET restored_at = NULL WHERE file_id = 3")
        try FileManager.default.removeItem(atPath: three.path)
        let lost = service.putBack(try poll(database).removals?.quarantined ?? [])
        check("put back: a file that is in neither place is reported",
              lost.done.isEmpty && lost.skipped.first?.reason == "It is not in the quarantine folder any more.", "\(lost)")

        // Removing a file again replaces its row.
        try lib.mark([1])
        let facts2 = try Blocking.run { try await database.removalFacts() }
        let again = service.remove(facts2.marked, facts: facts2)
        check("ledger: removing a file again replaces its row",
              again.moved.map(\.file.id) == [1] && lib.int("SELECT COUNT(*) FROM removals WHERE file_id = 1") == 1
              && lib.int("SELECT COUNT(*) FROM removals WHERE file_id = 1 AND restored_at IS NULL AND purged_at IS NULL") == 1
              && lib.holds(lib.quarantinePath("Alpha/Deep/one.mp4"), file: 1, bytes: 61), "\(again)")
    }

    private static func purgeOnDisk() throws {
        let lib = try SelfTestLibrary(appTables: true)
        let files = try (1...5).map { try lib.addFile(Int64($0), "Alpha/f\($0).mp4", bytes: 60 + $0) }
        let keeper = try lib.addFile(9, "Beta/keeper.mp4", bytes: 99)
        try lib.addGroup(100, keeper: 9, members: [9, 1, 2, 3, 4, 5])
        try lib.mark([1, 2, 3, 4, 5])
        let database = try LibraryDatabase(path: lib.databasePath)
        let service = try service(lib)
        let facts = try Blocking.run { try await database.removalFacts() }
        _ = service.remove(facts.marked, facts: facts)
        let records = try poll(database).removals?.quarantined.sorted { $0.fileID < $1.fileID } ?? []
        let kept = try Blocking.run { try await database.keptCopies(for: records) }
        func record(_ id: Int64) -> RemovalRecord { records.first { $0.fileID == id }! }
        func quarantined(_ id: Int64) -> String { lib.quarantinePath("Alpha/f\(id).mp4") }
        check("delete: five files in quarantine, each with its kept copy", records.count == 5 && kept.count == 5 && kept.values.allSatisfy { $0.file.id == 9 })
        var plan = service.purgePlan(records, kept: kept)
        check("delete plan: all five, with their size", plan.delete.count == 5 && plan.deleteBytes == 315 && plan.withoutKeptCopy.isEmpty && plan.skipped.isEmpty)
        check("delete plan: planning deletes nothing", (1...5).allSatisfy { lib.exists(quarantined(Int64($0))) })

        // The copy that was kept is not there any more.
        let away = lib.path("Beta/keeper-moved.mp4")
        try PosixFileOps().renameExclusive(from: keeper.path, to: away)
        plan = service.purgePlan(records, kept: kept)
        check("delete plan: held back when the kept copy is gone", plan.delete.isEmpty && plan.withoutKeptCopy.count == 5)
        var outcome = service.purge([record(1)], kept: kept)
        check("delete: a file whose kept copy is gone stays in quarantine",
              outcome.done.isEmpty && outcome.skipped.count == 1 && lib.holds(quarantined(1), file: 1, bytes: 61) && lib.int("SELECT COUNT(*) FROM removals WHERE purged_at IS NOT NULL") == 0)
        outcome = service.purge([record(1)], kept: kept, allowWithoutKeptCopy: true)
        check("delete: only when asked for explicitly without a kept copy",
              outcome.done.map(\.fileID) == [1] && !lib.exists(quarantined(1)) && lib.int("SELECT COUNT(*) FROM removals WHERE file_id = 1 AND purged_at IS NOT NULL") == 1)
        try PosixFileOps().renameExclusive(from: away, to: keeper.path)

        // Changed in quarantine.
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: quarantined(2)))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("more".utf8))
        try handle.close()
        outcome = service.purge([record(2)], kept: kept)
        check("delete: a quarantined file that changed in size stays", outcome.done.isEmpty && outcome.skipped.count == 1 && lib.exists(quarantined(2)))

        // Gone from quarantine already; and one moved back by hand.
        try FileManager.default.removeItem(atPath: quarantined(3))
        try PosixFileOps().renameExclusive(from: quarantined(4), to: files[3].path)
        plan = service.purgePlan([record(3), record(4), record(5)], kept: kept)
        check("delete plan: gone, back at its place, and still there are told apart",
              plan.alreadyGone.map(\.fileID) == [3] && plan.skipped.map(\.record.fileID) == [4] && plan.delete.map(\.fileID) == [5], "\(plan)")
        outcome = service.purge([record(3), record(4), record(5)], kept: kept)
        check("delete: the file is gone for good, the ledger and the log say so",
              outcome.done.map(\.fileID) == [3, 5] && outcome.skipped.map(\.record.fileID) == [4] && outcome.doneBytes == 128
              && !lib.exists(quarantined(5)) && lib.holds(files[3].path, file: 4, bytes: 64)
              && lib.int("SELECT COUNT(*) FROM removals WHERE purged_at IS NOT NULL") == 3 && lib.int("SELECT COUNT(*) FROM run_log WHERE event = 'purged'") == 3, "\(outcome)")
        check("delete: the kept copy is never touched", lib.holds(keeper.path, file: 9, bytes: 99))
        let after = try poll(database)
        check("poll: freed for good, and what still waits",
              after.removals?.purgedFiles == 3 && after.removals?.purgedBytes == 61 + 63 + 65 && after.removals?.quarantined.map(\.fileID).sorted() == [2, 4]
              && after.removals?.states[1] == .purged && after.removals?.states[2] == .quarantined)
        let twice = service.purge([record(5)], kept: kept)
        check("delete: a record that is not in quarantine any more is left alone", twice.done.isEmpty && twice.skipped.count == 1 && twice.failure == nil
              && lib.int("SELECT COUNT(*) FROM run_log WHERE event = 'purged'") == 3, "\(twice)")

        // A deletion that fails stops the run.
        let lib2 = try SelfTestLibrary(appTables: true)
        _ = try (1...3).map { try lib2.addFile(Int64($0), "Alpha/f\($0).mp4", bytes: 60 + $0) }
        try lib2.addFile(9, "Beta/keeper.mp4", bytes: 99)
        try lib2.addGroup(100, keeper: 9, members: [9, 1, 2, 3])
        try lib2.mark([1, 2, 3])
        let database2 = try LibraryDatabase(path: lib2.databasePath)
        let faulty = FaultyFileOps()
        let service2 = try self.service(lib2, ops: faulty)
        let facts2 = try Blocking.run { try await database2.removalFacts() }
        _ = service2.remove(facts2.marked, facts: facts2)
        let records2 = try poll(database2).removals?.quarantined.sorted { $0.fileID < $1.fileID } ?? []
        let kept2 = try Blocking.run { try await database2.keptCopies(for: records2) }
        faulty.unlinkFailure[lib2.quarantinePath("Alpha/f2.mp4")] = EIO
        let stopped = service2.purge(records2, kept: kept2)
        check("delete: stops at the first unexpected error and says what is left",
              stopped.done.map(\.fileID) == [1] && stopped.failure != nil && stopped.notAttempted.map(\.fileID) == [3]
              && lib2.exists(lib2.quarantinePath("Alpha/f2.mp4")) && lib2.exists(lib2.quarantinePath("Alpha/f3.mp4"))
              && lib2.int("SELECT COUNT(*) FROM removals WHERE purged_at IS NOT NULL") == 1, "\(stopped)")
        faulty.unlinkFailure = [:]
        let rest = service2.purge(records2.filter { $0.fileID != 1 }, kept: kept2)
        check("delete: emptying the quarantine removes its folders too",
              rest.done.count == 2 && !lib2.exists(lib2.root + "/" + QuarantinePaths.folderName) && lib2.exists(lib2.path("Beta/keeper.mp4")))

        // A record that is out of date, or that points outside a quarantine folder, deletes nothing.
        let lib4 = try SelfTestLibrary(appTables: true)
        let victim = try lib4.addFile(1, "Alpha/victim.mp4", bytes: 70)
        let other = try lib4.addFile(9, "Beta/keeper.mp4", bytes: 99)
        try lib4.addGroup(100, keeper: 9, members: [9, 1])
        try lib4.mark([1])
        let database4 = try LibraryDatabase(path: lib4.databasePath)
        let service4 = try self.service(lib4)
        let facts4 = try Blocking.run { try await database4.removalFacts() }
        _ = service4.remove(facts4.marked, facts: facts4)
        let listed = try poll(database4).removals?.quarantined ?? []
        let kept4 = try Blocking.run { try await database4.keptCopies(for: listed) }
        // The row is marked as put back behind the app's back; the list on screen still says "in quarantine".
        try lib4.execute("UPDATE removals SET restored_at = 5 WHERE file_id = 1")
        var guarded = service4.purge(listed, kept: kept4)
        check("delete: a file whose row is not in quarantine any more is not deleted",
              guarded.done.isEmpty && guarded.skipped.count == 1 && guarded.failure == nil && lib4.holds(lib4.quarantinePath("Alpha/victim.mp4"), file: 1, bytes: 70), "\(guarded)")
        let unmoved = service4.putBack(listed)
        check("put back: a file whose row is not in quarantine any more is not moved",
              unmoved.done.isEmpty && unmoved.skipped.count == 1 && unmoved.failure == nil && lib4.holds(lib4.quarantinePath("Alpha/victim.mp4"), file: 1, bytes: 70)
              && !lib4.exists(victim.path), "\(unmoved)")
        try lib4.execute("UPDATE removals SET restored_at = NULL WHERE file_id = 1")
        var forged = listed[0]
        forged.quarantinePath = other.path
        forged.size = 99
        guarded = service4.purge([forged], kept: kept4, allowWithoutKeptCopy: true)
        check("delete: a record that points at a library file deletes nothing",
              guarded.done.isEmpty && guarded.skipped.first?.reason == "Its recorded place is not inside a quarantine folder." && lib4.holds(other.path, file: 9, bytes: 99), "\(guarded)")
        check("put back: a record that points at a library file moves nothing",
              service4.putBack([forged]).skipped.first?.reason == "Its recorded place is not inside a quarantine folder." && lib4.holds(other.path, file: 9, bytes: 99))

        // The kept copy was itself removed later: the copy kept for it counts.
        let lib3 = try SelfTestLibrary(appTables: true)
        try lib3.addFile(1, "x.mp4"); try lib3.addFile(2, "y.mp4"); try lib3.addFile(3, "z.mp4")
        try lib3.execute("INSERT INTO removals(file_id, original_path, quarantine_path, size, kept_file_id, removed_at) VALUES(1, 'x', 'qx', 64, 2, 1), (2, 'y', 'qy', 64, 3, 2)")
        let database3 = try LibraryDatabase(path: lib3.databasePath)
        let chain = try poll(database3).removals?.quarantined ?? []
        let resolved = try Blocking.run { try await database3.keptCopies(for: chain) }
        check("kept copy: followed through a copy that was removed later", resolved[1]?.file.id == 3 && resolved[2]?.file.id == 3, "\(resolved)")
    }

    private static func reconcileOnDisk() throws {
        let lib = try SelfTestLibrary(appTables: true)
        try lib.addFile(1, "Alpha/one.mp4", bytes: 61)
        let two = try lib.addFile(2, "Alpha/Deep/two.mp4", bytes: 62)
        try lib.addFile(9, "Beta/keeper.mp4", bytes: 99)
        try lib.addGroup(100, keeper: 9, members: [9, 1, 2])
        try lib.mark([1, 2])
        let database = try LibraryDatabase(path: lib.databasePath)
        let service = try service(lib)
        let none = try service.orphans(root: lib.root, recorded: [])
        check("reconcile: no quarantine folder, nothing to list", none.isEmpty)
        let facts = try Blocking.run { try await database.removalFacts() }
        _ = service.remove(facts.marked, facts: facts)
        var recorded = try poll(database).removals?.quarantined ?? []
        let complete = try service.orphans(root: lib.root, recorded: recorded)
        check("reconcile: every quarantined file has its record", complete.isEmpty)

        // As after a crash between the move and the record: the file is there, the row is not.
        try lib.execute("DELETE FROM removals WHERE file_id = 2")
        try Data("x".utf8).write(to: URL(fileURLWithPath: lib.quarantinePath(".DS_Store")))
        try Data("x".utf8).write(to: URL(fileURLWithPath: lib.quarantinePath("Alpha/._one.mp4")))
        recorded = try poll(database).removals?.quarantined ?? []
        var orphans = try service.orphans(root: lib.root, recorded: recorded)
        check("reconcile: a file without a record is listed with the place it came from",
              orphans.map(\.path) == [lib.quarantinePath("Alpha/Deep/two.mp4")] && orphans.first?.originalPath == two.path
              && orphans.first?.size == 62 && orphans.first?.blocked == nil, "\(orphans)")

        try Data("occupant".utf8).write(to: URL(fileURLWithPath: two.path))
        orphans = try service.orphans(root: lib.root, recorded: recorded)
        check("reconcile: says when the original place is taken", orphans.first?.blocked != nil)
        var outcome = service.putBackOrphans(orphans)
        check("reconcile: nothing is replaced", outcome.done.isEmpty && outcome.skipped.count == 1
              && (try? Data(contentsOf: URL(fileURLWithPath: two.path))) == Data("occupant".utf8) && lib.holds(lib.quarantinePath("Alpha/Deep/two.mp4"), file: 2, bytes: 62))
        try FileManager.default.removeItem(atPath: two.path)
        outcome = service.putBackOrphans(try service.orphans(root: lib.root, recorded: recorded))
        check("reconcile: the file is put back and the log says so",
              outcome.done.count == 1 && outcome.failure == nil && lib.holds(two.path, file: 2, bytes: 62) && !lib.exists(lib.quarantinePath("Alpha/Deep"))
              && lib.int("SELECT COUNT(*) FROM run_log WHERE event = 'restored'") == 1, "\(outcome)")
        let left = try service.orphans(root: lib.root, recorded: recorded)
        check("reconcile: the recorded file is not touched", lib.holds(lib.quarantinePath("Alpha/one.mp4"), file: 1, bytes: 61) && left.isEmpty)

        // A record that says "put back" does not cover a file that sits in the quarantine folder.
        try lib.execute("UPDATE removals SET restored_at = 5 WHERE file_id = 1")
        recorded = try poll(database).removals?.quarantined ?? []
        let stale = try service.orphans(root: lib.root, recorded: recorded).map(\.path)
        check("reconcile: only records in the quarantined state count", stale == [lib.quarantinePath("Alpha/one.mp4")], "\(stale)")

        // A share may hand names back in another Unicode form than the one recorded.
        try Data("x".utf8).write(to: URL(fileURLWithPath: lib.quarantinePath("Alpha/cafe\u{301}.mp4")))
        let listed = try PosixFileOps().regularFiles(under: lib.quarantinePath("Alpha")).first { $0.contains("caf") } ?? ""
        let other = listed.unicodeScalars.contains("\u{301}") ? listed.precomposedStringWithCanonicalMapping : listed.decomposedStringWithCanonicalMapping
        let record = RemovalRecord(fileID: 50, originalPath: lib.path("Alpha/café.mp4"), quarantinePath: other, size: 1, keptFileID: nil, removedAt: Date())
        let forms = try service.orphans(root: lib.root, recorded: [record])
        // Swift compares strings by meaning, so the two spellings are told apart by their scalars.
        check("reconcile: the Unicode form of a name does not make a file unrecorded",
              Array(listed.unicodeScalars) != Array(other.unicodeScalars) && !forms.contains { $0.path.contains("caf") }, "\(forms.map(\.path))")
    }

    /// A real second volume, mounted inside the library: the planner refuses, and so does the
    /// rename itself. Skipped when a disk image cannot be attached here.
    private static func secondVolume() throws {
        let lib = try SelfTestLibrary(appTables: true)
        let image = lib.base + "/second.dmg"
        let mount = lib.path("Mounted")
        try FileManager.default.createDirectory(atPath: mount, withIntermediateDirectories: true)
        func hdiutil(_ arguments: [String]) -> Bool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
        guard hdiutil(["create", "-size", "24m", "-fs", "HFS+", "-volname", "TwinframeSelfTest", "-o", image]),
              hdiutil(["attach", image, "-nobrowse", "-mountpoint", mount]) else {
            print("note: the check on a real second volume was skipped (a test disk image could not be attached)")
            return
        }
        defer { _ = hdiutil(["detach", mount, "-force"]) }
        let far = try lib.addFile(1, "Mounted/far.mp4", bytes: 70)
        try lib.addFile(9, "Beta/keeper.mp4", bytes: 99)
        try lib.addGroup(100, keeper: 9, members: [9, 1])
        try lib.mark([1])
        let database = try LibraryDatabase(path: lib.databasePath)
        let facts = try Blocking.run { try await database.removalFacts() }
        let plan = RemovalPlanner(facts: facts, ops: PosixFileOps()).plan()
        check("second volume: the planner refuses a file on another volume", plan.moves.isEmpty && plan.refusals.first?.reason == .differentVolume, "\(plan)")
        let outcome = try service(lib).remove(facts.marked, facts: facts)
        check("second volume: nothing is moved", outcome.moved.isEmpty && outcome.refused.first?.reason == .differentVolume && lib.holds(far.path, file: 1, bytes: 70))
        // Past the planner, the system call itself refuses, with and without exclusive rename.
        for ops in [PosixFileOps(), PosixFileOps(useExclusiveRename: false)] {
            let target = lib.path("Beta/far-\(ops.useExclusiveRename).mp4")
            var crossVolume = false
            do { try ops.renameExclusive(from: far.path, to: target) } catch let error as FileOpsError { crossVolume = error.isCrossVolume }
            check("second volume: the rename refuses and copies nothing (\(ops.useExclusiveRename ? "exclusive" : "plain"))",
                  crossVolume && !lib.exists(target) && lib.holds(far.path, file: 1, bytes: 70))
        }
    }
}
