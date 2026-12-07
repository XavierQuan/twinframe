import AppKit
import SwiftUI

/// Entry point. Normally starts the SwiftUI app; `--snapshot` and `--selftest` run headless and exit.
@main
enum Main {
    static var arguments = AppArguments()

    static func main() {
        arguments = AppArguments.parse(CommandLine.arguments)
        if !arguments.problems.isEmpty {
            for problem in arguments.problems { FileHandle.standardError.write(Data("Twinframe: \(problem)\n".utf8)) }
            exit(64)
        }
        if arguments.selfTest {
            exit(SelfTest.run(verbose: arguments.verbose))
        }
        if arguments.operation != nil {
            HeadlessRunner.main(arguments)
        }
        if arguments.snapshotDirectory != nil {
            SnapshotRunner.main(arguments)
        }
        // AppKit would take a stray command-line word (a flag's value) for a file to open, and then
        // skip opening the main window. The options above are the app's own.
        UserDefaults.standard.register(defaults: ["NSTreatUnknownArgumentsAsOpen": "NO"])
        AppFolder.migrateSettings()
        TwinframeApp.main()
    }
}

struct TwinframeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store: LibraryStore
    @State private var model: AppModel
    @State private var engine: EngineController

    init() {
        let arguments = Main.arguments
        let store = LibraryStore(databasePath: arguments.databasePath, readOnly: arguments.readOnly)
        store.verbose = arguments.verbose
        let model = AppModel(blurThumbnails: arguments.blurThumbnails ? true : nil)
        if let screen = arguments.initialScreen { model.screen = screen }
        _store = State(initialValue: store)
        _model = State(initialValue: model)
        _engine = State(initialValue: EngineController(databasePath: arguments.databasePath, readOnly: arguments.readOnly,
                                                       flagPath: arguments.enginePath, store: store))
    }

    var body: some Scene {
        Window("Twinframe", id: "main") {
            RootView()
                .environment(store)
                .environment(model)
                .environment(engine)
                .onAppear { store.start() }
        }
        .defaultSize(width: 1440, height: 900)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(before: .sidebar) {
                ForEach(Screen.allCases) { screen in
                    Button(screen.title) { model.screen = screen }
                        .keyboardShortcut(KeyEquivalent(screen.shortcut), modifiers: .command)
                }
                Divider()
                Button("Refresh now") { Task { await store.refresh() } }
                    .keyboardShortcut("r", modifiers: .command)
                Toggle("Blur thumbnails", isOn: Binding(get: { model.blurThumbnails }, set: { model.blurThumbnails = $0 }))
                    .keyboardShortcut("b", modifiers: [.command, .shift])
                Divider()
            }
            CommandMenu("Scan") {
                Button("Start scan…") {
                    engine.startRefusal = nil
                    model.screen = .overview
                    model.showStartScan = true
                }
                .disabled(!engine.canRun || store.engine.isActive || engine.busy != nil)
                Button("Stop scan") { Task { await engine.stop() } }
                    .disabled(!engine.canRun || !store.engine.isActive || engine.busy != nil)
                Divider()
                Button("Run matcher now") { Task { await engine.runMatcher() } }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                    .disabled(!engine.canRun || store.matcherRunning || engine.matcherStarted || engine.busy != nil)
                Button("Check engine") {
                    model.screen = .overview
                    Task { await engine.checkHealth() }
                }
                .disabled(!engine.canRun || engine.busy != nil)
            }
        }

        // Two files side by side. Asking for the same pair again brings its window forward.
        WindowGroup("Compare", id: CompareWindow.id, for: CompareRequest.self) { $request in
            CompareWindow(request: request)
                .environment(store)
                .environment(model)
        }
        .defaultSize(width: 1180, height: 640)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Settings {
            SettingsView()
                .environment(store)
                .environment(model)
                .environment(engine)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// For smoke tests: says what the real window holds, since its glass sidebar cannot be captured.
    static func report(_ window: NSWindow) {
        var lines = ["window: \(Int(window.frame.width))x\(Int(window.frame.height)) pt, title \"\(window.title)\", toolbar items \(window.toolbar?.items.count ?? 0)"]
        func visit(_ view: NSView) {
            if let table = view as? NSTableView {
                let frame = table.convert(table.bounds, to: nil)
                lines.append("table: \(table.numberOfRows) rows, \(table.numberOfColumns) columns, selected row \(table.selectedRow), at x \(Int(frame.minX)) width \(Int(frame.width))")
            }
            for sub in view.subviews { visit(sub) }
        }
        if let root = window.contentView { visit(root) }
        FileHandle.standardError.write(Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        guard Main.arguments.outOfSight else { return }
        // A smoke test on someone's desk: real windows, but not in front of them.
        NSApp.setActivationPolicy(.accessory)
        NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: nil, queue: .main) { note in
            guard let window = note.object as? NSWindow, window.frame.origin.x > -20000, window.sheetParent == nil else { return }
            window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Main.arguments.verbose {
            let windows = NSApp.windows.map { "\($0.title.isEmpty ? "untitled" : $0.title) visible=\($0.isVisible)" }
            FileHandle.standardError.write(Data("launch: finished launching, windows: \(windows)\n".utf8))
        }
        if let seconds = Main.arguments.quitAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                // The main window first, then every other window and sheet that is open.
                let windows = NSApp.windows.filter { $0.isVisible && $0.contentView != nil && $0.frame.width > 100 }
                    .sorted { ($0.identifier?.rawValue.hasPrefix("main") ?? false ? 0 : 1, $0.windowNumber) < ($1.identifier?.rawValue.hasPrefix("main") ?? false ? 0 : 1, $1.windowNumber) }
                for (index, window) in windows.enumerated() {
                    if let path = Main.arguments.selfCapturePath, let data = WindowCapture.png(of: window, scale: 1) {
                        let url = URL(fileURLWithPath: path)
                        let target = index == 0 ? url
                            : url.deletingPathExtension().appendingPathExtension("\(index + 1).png")
                        try? data.write(to: target)
                    }
                    if Main.arguments.verbose { AppDelegate.report(window) }
                }
                // A window with a sheet on it refuses to quit; close the sheets first, and do not wait for ever.
                for window in NSApp.windows {
                    if let sheet = window.attachedSheet { window.endSheet(sheet) }
                }
                NSApp.terminate(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { exit(0) }
            }
        }
    }
}
