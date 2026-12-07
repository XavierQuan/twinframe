import Foundation

/// Command-line options.
///
///     Twinframe [--db <path>] [--read-only] [--blur-thumbnails] [--engine <path>]
///                   [--screen overview|duplicates|review|removed|files|activity]
///                   [--verbose] [--quit-after <seconds> [--self-capture <file.png>] [--out-of-sight]
///                    [--open settings,compare,start-scan,removal-sheet] [--press right,s] [--press-compare space,right]]
///     Twinframe --db <path> --snapshot <outdir> [--scale 1|2] [--blur-thumbnails] [--extras] [--groups 3,7]
///                   [--only overview,activity] [--exercise-decisions]
///     Twinframe --db <path> --run <operation> [operation options]      (see HeadlessRunner)
///     Twinframe --selftest [--verbose]
struct AppArguments {
    /// Database to open. Defaults to the engine's live database.
    var databasePath: String = AppArguments.defaultDatabasePath
    /// Render every screen to PNG files in this directory, then exit.
    var snapshotDirectory: String?
    /// Pixel scale of the snapshot images.
    var snapshotScale: Double = 1
    /// In snapshot mode, also render the screens and states beyond the five standard ones.
    var snapshotExtras = false
    /// In snapshot mode, also render these groups, at the normal and at a tall window size.
    var snapshotGroups: [Int64] = []
    /// In snapshot mode, render only the shots with these names (without the -light/-dark suffix).
    var snapshotOnly: [String] = []
    /// In snapshot mode, also write and clear a decision through the app's own code path.
    /// Refused for the live database.
    var exerciseDecisions = false
    /// Never open a writable connection; decision controls are disabled.
    var readOnly = false
    /// Replace thumbnails by a heavy blur (also available in the View menu).
    var blurThumbnails = false
    /// Screen to show at launch.
    var initialScreen: Screen?
    /// Print a line to standard error whenever a poll finds that the database changed.
    var verbose = false
    /// Quit by itself after this many seconds; for unattended smoke tests.
    var quitAfter: Double?
    /// With `--quit-after`: save a picture of the real window to this PNG file just before quitting.
    /// Further windows and sheets that are open go to files with a number added to the name.
    var selfCapturePath: String?
    /// For unattended smoke tests: the real windows are made, but kept off every screen, and the
    /// app does not come to the front.
    var outOfSight = false
    /// For smoke tests: windows and sheets to open right after launch.
    var openAtLaunch: [String] = []
    /// For smoke tests: keys to press in the main window, and in the Compare window, once they are open.
    var pressKeys: [String] = []
    var pressCompareKeys: [String] = []
    /// Run the built-in checks and exit.
    var selfTest = false
    /// The engine's `dupelim` command. Outranks the path in Settings, and is not saved.
    var enginePath: String?
    /// Run one operation without a window, print its result as JSON, and exit. For checks from a script.
    var operation: String?
    /// Options of `--run`.
    var fileIDs: [Int64] = []
    var decision: String?
    var pair: [Int64] = []
    var verdict: String?
    var allowWithoutKeptCopy = false
    var allowPartialCopies = false
    var seconds: Double?
    /// For `player-check`: the reference time to jump to.
    var seekTo: Double?
    var startRoot: String?
    var startPlan: String?
    var startMaxSizeMB: Int?
    var startWorkers: Int?
    var startUntil: String?
    /// Where preview clips go instead of the user's cache folder; for checks.
    var previewCache: String?
    var problems: [String] = []

    static var defaultDatabasePath: String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent(AppFolder.name + "/library.sqlite").path
    }

    var isLiveDatabase: Bool {
        let a = URL(fileURLWithPath: databasePath).standardizedFileURL.resolvingSymlinksInPath().path
        let b = URL(fileURLWithPath: AppArguments.defaultDatabasePath).standardizedFileURL.resolvingSymlinksInPath().path
        return a == b
    }

    static func parse(_ argv: [String]) -> AppArguments {
        var result = AppArguments()
        var index = 1
        func value(after flag: String) -> String? {
            guard index + 1 < argv.count else {
                result.problems.append("\(flag) needs a value")
                return nil
            }
            index += 1
            return argv[index]
        }
        while index < argv.count {
            let arg = argv[index]
            switch arg {
            case "--db":
                if let v = value(after: arg) { result.databasePath = (v as NSString).expandingTildeInPath }
            case "--snapshot":
                if let v = value(after: arg) { result.snapshotDirectory = (v as NSString).expandingTildeInPath }
            case "--scale":
                if let v = value(after: arg), let d = Double(v), d >= 0.5, d <= 3 { result.snapshotScale = d }
            case "--extras":
                result.snapshotExtras = true
            case "--groups":
                if let v = value(after: arg) { result.snapshotGroups = v.split(separator: ",").compactMap { Int64($0) } }
            case "--only":
                if let v = value(after: arg) { result.snapshotOnly = v.split(separator: ",").map(String.init) }
            case "--exercise-decisions":
                result.exerciseDecisions = true
            case "--read-only":
                result.readOnly = true
            case "--blur-thumbnails":
                result.blurThumbnails = true
            case "--screen":
                if let v = value(after: arg) {
                    if let screen = Screen(rawValue: v.lowercased()) { result.initialScreen = screen } else { result.problems.append("unknown screen \(v)") }
                }
            case "--verbose":
                result.verbose = true
            case "--quit-after":
                if let v = value(after: arg), let seconds = Double(v), seconds > 0 { result.quitAfter = seconds }
            case "--self-capture":
                if let v = value(after: arg) { result.selfCapturePath = (v as NSString).expandingTildeInPath }
            case "--out-of-sight":
                result.outOfSight = true
            case "--open":
                if let v = value(after: arg) { result.openAtLaunch = v.split(separator: ",").map(String.init) }
            case "--press":
                if let v = value(after: arg) { result.pressKeys = v.split(separator: ",").map(String.init) }
            case "--press-compare":
                if let v = value(after: arg) { result.pressCompareKeys = v.split(separator: ",").map(String.init) }
            case "--selftest":
                result.selfTest = true
            case "--engine":
                if let v = value(after: arg) { result.enginePath = (v as NSString).expandingTildeInPath }
            case "--run":
                if let v = value(after: arg) { result.operation = v }
            case "--files":
                if let v = value(after: arg) { result.fileIDs = v.split(separator: ",").compactMap { Int64($0) } }
            case "--decision":
                if let v = value(after: arg) { result.decision = v }
            case "--pair":
                if let v = value(after: arg) { result.pair = v.split(separator: ",").compactMap { Int64($0) } }
            case "--verdict":
                if let v = value(after: arg) { result.verdict = v }
            case "--allow-without-kept-copy":
                result.allowWithoutKeptCopy = true
            case "--allow-partial-copies":
                result.allowPartialCopies = true
            case "--seconds":
                if let v = value(after: arg), let seconds = Double(v), seconds > 0 { result.seconds = seconds }
            case "--seek":
                if let v = value(after: arg), let seconds = Double(v), seconds >= 0 { result.seekTo = seconds }
            case "--root":
                if let v = value(after: arg) { result.startRoot = (v as NSString).expandingTildeInPath }
            case "--plan":
                if let v = value(after: arg) { result.startPlan = v }
            case "--max-size-mb":
                if let v = value(after: arg) { result.startMaxSizeMB = Int(v) }
            case "--workers":
                if let v = value(after: arg) { result.startWorkers = Int(v) }
            case "--until":
                if let v = value(after: arg) { result.startUntil = v }
            case "--preview-cache":
                if let v = value(after: arg) { result.previewCache = (v as NSString).expandingTildeInPath }
            default:
                // AppKit passes its own arguments (for example -NSDocumentRevisionsDebugMode YES); ignore them.
                break
            }
            index += 1
        }
        return result
    }
}
