import AppKit
import SwiftUI

/// Headless rendering of every screen to PNG files, for checking the interface without a display.
///
///     Twinframe --db <path> --snapshot <outdir> [--scale 2] [--blur-thumbnails] [--extras] [--groups 3,7] [--only <names>]
///
/// Each screen is rendered in an offscreen window, in light and in dark appearance. The window is
/// never shown and nothing is written to the database, unless `--exercise-decisions` is given, which
/// is refused for the live database. Sheets and the other windows are rendered as views of their
/// own, with the content they would show. The live database is always opened read-only here, and
/// no engine command is run for it.
@MainActor
final class SnapshotRunner: NSObject, NSApplicationDelegate {
    private let arguments: AppArguments
    private let store: LibraryStore
    private let model: AppModel
    private let engine: EngineController
    private var failures = 0

    static func main(_ arguments: AppArguments) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let runner = SnapshotRunner(arguments)
        app.delegate = runner
        withExtendedLifetime(runner) { app.run() }
        exit(0)
    }

    init(_ arguments: AppArguments) {
        self.arguments = arguments
        // Rendering writes nothing. A test database is shown the way the window shows it; the live
        // one is never opened for writing from here.
        let writable = !arguments.isLiveDatabase && !arguments.readOnly
        store = LibraryStore(databasePath: arguments.databasePath, readOnly: !writable)
        model = AppModel(blurThumbnails: arguments.blurThumbnails, persistsSettings: false)
        engine = EngineController(databasePath: arguments.databasePath, readOnly: !writable, flagPath: arguments.enginePath,
                                  persistsSettings: false, store: store)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            let code = await run()
            exit(code)
        }
    }

    // MARK: Shots

    private struct Shot {
        var name: String
        var size = NSSize(width: 1440, height: 900)
        /// A sheet or another window, rendered by itself; nil for a screen of the main window.
        /// Returns nil when this database has nothing to show in it.
        var standalone: (@MainActor (SnapshotRunner) async -> AnyView?)?
        /// A sheet has no title bar; a window of its own has one.
        var titled = false
        var prepare: @MainActor (SnapshotRunner) async -> Void = { _ in }

        init(name: String, size: NSSize = NSSize(width: 1440, height: 900), prepare: @escaping @MainActor (SnapshotRunner) async -> Void) {
            self.name = name
            self.size = size
            self.prepare = prepare
        }

        init(name: String, size: NSSize, titled: Bool = false, standalone: @escaping @MainActor (SnapshotRunner) async -> AnyView?) {
            self.name = name
            self.size = size
            self.titled = titled
            self.standalone = standalone
        }
    }

    private static let sheetSize = NSSize(width: 720, height: 580)

    private func shots() -> [Shot] {
        var shots: [Shot] = [
            Shot(name: "overview") { $0.model.screen = .overview },
            Shot(name: "duplicates-same_video") { $0.showGroup(kind: "same_video") },
            Shot(name: "duplicates-contained") { $0.showGroup(kind: "contained") },
            Shot(name: "files-failed") { runner in
                runner.model.screen = .files
                runner.model.fileStatusFilter = "failed"
                runner.model.fileSearch = ""
                await runner.selectFirstFile(status: "failed")
            },
            Shot(name: "activity") { $0.model.screen = .activity },
            Shot(name: "review") { runner in
                runner.model.reviewPair = nil
                runner.model.screen = .review
            },
            Shot(name: "removed") { runner in
                runner.model.removedSelection = Set(runner.store.removals.quarantined.prefix(2).map(\.fileID))
                runner.model.screen = .removed
            },
            Shot(name: "start-scan-sheet", size: NSSize(width: 620, height: 540)) { _ in AnyView(StartScanSheet()) },
            Shot(name: "removal-sheet", size: SnapshotRunner.sheetSize) { runner in
                guard case .success(let plan) = await runner.store.planRemoval() else { return nil }
                if plan.moves.isEmpty && plan.refusals.isEmpty { runner.log("note: no file is marked for removal; the sheet is rendered empty") }
                var loose = plan
                if !plan.heldBack.isEmpty, case .success(let other) = await runner.store.planRemoval(allowPartialCopies: true) { loose = other }
                return AnyView(RemovalSheet(phase: .confirm(strict: plan, loose: loose)))
            },
            Shot(name: "empty-quarantine-sheet", size: SnapshotRunner.sheetSize) { runner in
                let records = runner.store.removals.quarantined
                guard !records.isEmpty else {
                    runner.log("note: nothing is in quarantine in this database; no sheet for emptying it")
                    return nil
                }
                let strict = await runner.store.purgePlan(records, allowWithoutKeptCopy: false)
                let loose = strict.withoutKeptCopy.isEmpty ? strict : await runner.store.purgePlan(records, allowWithoutKeptCopy: true)
                return AnyView(PurgeSheet(request: PurgeRequest(records: records, emptying: true), phase: .confirm(strict: strict, loose: loose)))
            },
            Shot(name: "compare", size: NSSize(width: 1180, height: 640), titled: true) { runner in
                guard let request = await runner.compareRequest() else {
                    runner.log("note: no group with two files in this database; no Compare window")
                    return nil
                }
                return AnyView(CompareWindow(request: request))
            },
            Shot(name: "settings", size: NSSize(width: 640, height: 560), titled: true) { _ in AnyView(SettingsView()) },
        ]
        if arguments.snapshotExtras {
            shots += [
                Shot(name: "duplicates-identical") { $0.showGroup(kind: "identical") },
                Shot(name: "duplicates-overlap") { $0.showGroup(kind: "overlap") },
                Shot(name: "duplicates-same_video-full", size: NSSize(width: 1440, height: 1500)) { $0.showGroup(kind: "same_video") },
                Shot(name: "duplicates-contained-full", size: NSSize(width: 1440, height: 1500)) { $0.showGroup(kind: "contained") },
                Shot(name: "duplicates-overlap-full", size: NSSize(width: 1440, height: 1500)) { $0.showGroup(kind: "overlap") },
                Shot(name: "duplicates-filtered") { runner in
                    runner.showGroup(kind: "contained")
                    runner.model.kindFilter = "contained"
                },
                Shot(name: "duplicates-no-match") { runner in
                    runner.model.screen = .duplicates
                    runner.model.kindFilter = nil
                    runner.model.groupSearch = "no file has this name"
                },
                Shot(name: "duplicates-by-name") { runner in
                    runner.showGroup(kind: "identical")
                    runner.model.groupSort = [KeyPathComparator(\GroupSummary.referenceName)]
                },
                Shot(name: "duplicates-search") { runner in
                    runner.model.groupSort = [KeyPathComparator(\GroupSummary.reclaimable, order: .reverse)]
                    runner.showGroup(kind: "contained")
                    // Search for the first word of the selected group's name.
                    let name = runner.store.groups.first { $0.id == runner.model.selectedGroupID }?.referenceName ?? ""
                    runner.model.groupSearch = String(name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).first ?? "")
                },
                Shot(name: "files-by-size") { runner in
                    runner.model.groupSearch = ""
                    runner.model.screen = .files
                    runner.model.fileStatusFilter = nil
                    runner.model.fileSearch = ""
                    runner.model.selectedFileID = nil
                    runner.model.fileSort = [KeyPathComparator(\FileRecord.size, order: .reverse)]
                },
                Shot(name: "files-search") { runner in
                    runner.model.fileSort = [KeyPathComparator(\FileRecord.name)]
                    runner.model.screen = .files
                    runner.model.fileStatusFilter = "done"
                    runner.model.fileSearch = "mp4"
                    await runner.selectFirstFile(status: "done")
                },
                Shot(name: "files-all") { runner in
                    runner.model.screen = .files
                    runner.model.fileStatusFilter = nil
                    runner.model.fileSearch = ""
                    runner.model.selectedFileID = nil
                },
                Shot(name: "files-done") { runner in
                    runner.model.screen = .files
                    runner.model.fileStatusFilter = "done"
                    await runner.selectFirstFile(status: "done")
                },
            ]
        }
        for id in arguments.snapshotGroups {
            shots.append(Shot(name: "group-\(id)") { $0.showGroup(id: id) })
            shots.append(Shot(name: "group-\(id)-full", size: NSSize(width: 1440, height: 1500)) { $0.showGroup(id: id) })
        }
        if !arguments.snapshotOnly.isEmpty {
            shots = shots.filter { arguments.snapshotOnly.contains($0.name) }
        }
        return shots
    }

    private func showGroup(kind: String) {
        model.screen = .duplicates
        model.kindFilter = nil
        model.groupSearch = ""
        let group = model.visibleGroups(store.groups).first { $0.kind == kind }
        if group == nil { log("note: no \(kind) group in this database; the screen is rendered without that selection") }
        model.selectedGroupID = group?.id ?? model.visibleGroups(store.groups).first?.id
    }

    private func showGroup(id: Int64) {
        model.screen = .duplicates
        model.kindFilter = nil
        model.groupSearch = ""
        if !store.groups.contains(where: { $0.id == id }) { log("note: no group \(id) in this database") }
        model.selectedGroupID = id
    }

    /// The keeper of the first group of re-encodes beside its next file.
    private func compareRequest() async -> CompareRequest? {
        guard let database = store.database else { return nil }
        let groups = model.visibleGroups(store.groups)
        guard let group = groups.first(where: { $0.kind == "same_video" && $0.memberIDs.count >= 2 }) ?? groups.first(where: { $0.memberIDs.count >= 2 }),
              let data = try? await database.groupDetail(groupID: group.id) else { return nil }
        for member in data.members {
            if let frames = member.frames { ThumbnailStore.shared.remember(frames) }
        }
        let detail = GroupDetail(group: group, data: data)
        guard let first = detail.referenceID, let second = detail.members.first(where: { $0.id != first })?.id else { return nil }
        return CompareRequest(detail: detail, first: first, second: second)
    }

    private func selectFirstFile(status: String) async {
        guard let database = store.database else { return }
        let page = try? await database.files(.init(status: status, limit: 1))
        model.selectedFileID = page?.rows.first?.id
        if page?.rows.isEmpty ?? true { log("note: no \(status) file in this database") }
    }

    // MARK: Run

    private func run() async -> Int32 {
        guard let directory = arguments.snapshotDirectory else { return 64 }
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        } catch {
            log("error: cannot create \(directory): \(error.localizedDescription)")
            return 73
        }
        if arguments.exerciseDecisions && store.readOnly {
            log("error: --exercise-decisions is refused for the live database and with --read-only")
            return 64
        }
        await store.refresh()
        guard store.state == .ready else {
            // Render what the app shows in this case, then report the failure.
            for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
                let window = makeWindow(appearance: appearance)
                await settle(window)
                write(window, to: output.appendingPathComponent("database-problem-\(suffix).png"))
                window.orderOut(nil)
                window.close()
            }
            log("error: cannot read \(arguments.databasePath): \(store.state)")
            return 66
        }
        log("database: \(arguments.databasePath)")

        log("files: \(store.overview.totalFiles), done: \(store.overview.done.files), groups: \(store.groups.count), log entries: \(store.activity.count), "
            + "to review: \(store.reviewCount), in quarantine: \(store.removals.quarantined.count)")
        // The engine's self-check, as at launch. Never for the live database: no engine command runs there from here.
        if engine.canRun && !arguments.isLiveDatabase {
            await engine.checkHealth()
            log("engine: \(engine.enginePath): \(SnapshotRunner.summary(engine.health))")
        } else {
            log("engine: no command is run (\(arguments.isLiveDatabase ? "live database" : engine.availability.reason ?? "not available"))")
        }

        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            let window = makeWindow(appearance: appearance)
            for shot in shots() {
                if let standalone = shot.standalone {
                    guard let view = await standalone(self) else { continue }
                    let own = makeWindow(appearance: appearance, size: shot.size, titled: shot.titled, content: view)
                    await settle(own)
                    write(own, to: output.appendingPathComponent("\(shot.name)-\(suffix).png"))
                    own.orderOut(nil)
                    own.close()
                    continue
                }
                resize(window, to: shot.size)
                await shot.prepare(self)
                await settle(window)
                write(window, to: output.appendingPathComponent("\(shot.name)-\(suffix).png"))
            }
            if arguments.exerciseDecisions {
                await exerciseDecisions(window: window, output: output, suffix: suffix)
            }
            window.orderOut(nil)
            window.close()
        }
        return failures == 0 ? 0 : 1
    }

    /// Writes two decisions through the same store method the buttons call, then clears them.
    private func exerciseDecisions(window: NSWindow, output: URL, suffix: String) async {
        resize(window, to: NSSize(width: 1440, height: 900))
        showGroup(kind: "same_video")
        await settle(window)
        guard let group = store.groups.first(where: { $0.id == model.selectedGroupID }), group.memberIDs.count >= 2 else {
            log("note: no group to exercise decisions on")
            return
        }
        let before = store.decisions
        let keep = group.memberIDs[0], remove = group.memberIDs[1]
        await store.setDecision(.keep, for: [keep])
        await store.setDecision(.remove, for: [remove])
        await settle(window)
        log("decisions after set: file \(keep) = \(store.decisions[keep]?.rawValue ?? "none"), file \(remove) = \(store.decisions[remove]?.rawValue ?? "none"), removal total \(store.removal.files) files, \(store.removal.bytes) bytes")
        write(window, to: output.appendingPathComponent("decisions-set-\(suffix).png"))
        // Put back what was there before.
        for id in [keep, remove] {
            await store.setDecision(before[id], for: [id])
        }
        await settle(window)
        log("decisions after restore: file \(keep) = \(store.decisions[keep]?.rawValue ?? "none"), file \(remove) = \(store.decisions[remove]?.rawValue ?? "none"), removal total \(store.removal.files) files")
        if let error = store.writeError {
            log("error: \(error)")
            failures += 1
        }
    }

    // MARK: Window

    private func makeWindow(appearance: NSAppearance.Name) -> NSWindow {
        SnapshotRunner.makeWindow(appearance: appearance, size: NSSize(width: 1440, height: 900), titled: true, fullSizeContent: true,
                                  content: AnyView(RootView()), store: store, model: model, engine: engine)
    }

    private func makeWindow(appearance: NSAppearance.Name, size: NSSize, titled: Bool, content: AnyView) -> NSWindow {
        SnapshotRunner.makeWindow(appearance: appearance, size: size, titled: titled, fullSizeContent: false,
                                  content: content, store: store, model: model, engine: engine)
    }

    private static func makeWindow(appearance: NSAppearance.Name, size: NSSize, titled: Bool, fullSizeContent: Bool, content: AnyView,
                                   store: LibraryStore, model: AppModel, engine: EngineController) -> NSWindow {
        var style: NSWindow.StyleMask = titled ? [.titled, .closable, .miniaturizable, .resizable] : [.borderless]
        if fullSizeContent { style.insert(.fullSizeContentView) }
        let window = OffscreenWindow(contentRect: NSRect(x: -30000, y: -30000, width: size.width, height: size.height),
                                     styleMask: style, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.backgroundColor = .windowBackgroundColor
        let root = content
            .environment(store)
            .environment(model)
            .environment(engine)
            .environment(\.isSnapshot, true)
            .transaction { $0.animation = nil }
        let hosting = NSHostingView(rootView: root)
        hosting.sceneBridgingOptions = [.all]
        window.contentView = hosting
        window.orderFrontRegardless()
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didBecomeMainNotification, object: window)
        return window
    }

    static func summary(_ health: EngineController.Health) -> String {
        switch health {
        case .unknown: return "not checked"
        case .checking: return "checking"
        case .missing: return "not installed there"
        case .failed(let message): return "could not be checked: \(message)"
        case .checked(let reply, _):
            return reply.ok ? "ok, version \(reply.version ?? "unknown")" : "problems: " + reply.failed.map { "\($0.name): \($0.detail)" }.joined(separator: "; ")
        }
    }

    /// Renders one view of its own, in light and dark, into `directory`. For results that only
    /// exist after an operation has run (see HeadlessRunner).
    static func render<Content: View>(_ view: Content, name: String, size: NSSize, into directory: String,
                                      store: LibraryStore, engine: EngineController, scale: Double) async {
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let model = AppModel(blurThumbnails: ThumbnailStore.shared.blur, persistsSettings: false)
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            let window = makeWindow(appearance: appearance, size: size, titled: false, fullSizeContent: false, content: AnyView(view),
                                    store: store, model: model, engine: engine)
            try? await Task.sleep(for: .milliseconds(500))
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try? await Task.sleep(for: .milliseconds(150))
            if let data = WindowCapture.png(of: window, scale: scale) {
                try? data.write(to: output.appendingPathComponent("\(name)-\(suffix).png"))
            }
            window.orderOut(nil)
            window.close()
        }
    }

    private func resize(_ window: NSWindow, to size: NSSize) {
        guard window.frame.size != size else { return }
        window.setFrame(NSRect(origin: window.frame.origin, size: size), display: true)
    }

    /// Waits until the screen has finished loading its data and thumbnails.
    private func settle(_ window: NSWindow) async {
        try? await Task.sleep(for: .milliseconds(350))
        let deadline = Date().addingTimeInterval(10)
        var quiet = 0
        while Date() < deadline {
            let busy = store.isBusy || model.detailLoading || model.filesLoading || ThumbnailStore.shared.pending > 0
            quiet = busy ? 0 : quiet + 1
            if quiet >= 5 { break }
            try? await Task.sleep(for: .milliseconds(60))
        }
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        try? await Task.sleep(for: .milliseconds(150))
    }

    private func write(_ window: NSWindow, to url: URL) {
        guard let data = WindowCapture.png(of: window, scale: arguments.snapshotScale) else {
            log("error: cannot render \(url.lastPathComponent)")
            failures += 1
            return
        }
        // A screen whose content demands more room than the window has is laid out past the edges.
        if let content = window.contentView, let root = content.subviews.first,
           root.frame.width > content.bounds.width + 1 || root.frame.height > content.bounds.height + 1 {
            log("warning: \(url.lastPathComponent): the content wants \(Int(root.frame.width))x\(Int(root.frame.height)) pt and does not fit the \(Int(content.bounds.width))x\(Int(content.bounds.height)) pt window")
            failures += 1
        }
        do {
            try data.write(to: url)
            log("wrote \(url.path)")
        } catch {
            log("error: cannot write \(url.path): \(error.localizedDescription)")
            failures += 1
        }
    }

    fileprivate func log(_ message: String) {
        print(message)
        fflush(stdout)
    }
}

/// Renders a window, title bar and toolbar included, to PNG data without a screen capture.
@MainActor
enum WindowCapture {
    static func png(of window: NSWindow, scale: Double) -> Data? {
        // The frame view includes the title bar and the toolbar.
        guard let view = window.contentView?.superview ?? window.contentView else { return nil }
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        // AppKit draws into a bitmap of its own making, at the window's backing scale.
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        view.cacheDisplay(in: bounds, to: bitmap)
        // Then it is drawn onto the window background at the requested scale. Areas that only the
        // window server composes (glass) come out transparent in the capture.
        let background = NSColor.windowBackgroundColor
        var data: Data?
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            guard let canvas = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * scale), pixelsHigh: Int(bounds.height * scale),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
            // The size in points must be set before the context is made: the context takes its scale from it.
            canvas.size = bounds.size
            guard let context = NSGraphicsContext(bitmapImageRep: canvas) else { return }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.imageInterpolation = .high
            background.setFill()
            NSRect(origin: .zero, size: bounds.size).fill()
            bitmap.draw(in: NSRect(origin: .zero, size: bounds.size), from: .zero, operation: .sourceOver, fraction: 1,
                        respectFlipped: false, hints: [.interpolation: NSImageInterpolation.high.rawValue])
            NSGraphicsContext.restoreGraphicsState()
            data = canvas.representation(using: .png, properties: [:])
        }
        return data
    }
}

/// A window that stays where it is put (far off every screen) and draws its controls as if active.
private final class OffscreenWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    /// Off every screen a window would be drawn at one pixel per point; render it like a Retina window.
    override var backingScaleFactor: CGFloat { 2 }
}
