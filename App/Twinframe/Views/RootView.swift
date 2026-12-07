import AppKit
import SwiftUI

/// The window: a sidebar with the screens, and the selected screen beside it.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(LibraryStore.self) private var store
    @Environment(EngineController.self) private var engine
    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 260)
        } detail: {
            Group {
                if case .failed(let message) = store.state, store.lastRefresh != nil, store.overview.totalFiles == 0 {
                    DatabaseProblemView(message: message)
                        .navigationTitle(model.screen.title)
                } else {
                    switch model.screen {
                    case .overview: OverviewView()
                    case .duplicates: DuplicatesView()
                    case .review: ReviewView()
                    case .removed: RemovedView()
                    case .files: FilesView()
                    case .activity: ActivityView()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 1120, minHeight: 680)
        .onChange(of: model.selectedGroupID) { model.rememberSelection(in: store.openGroups) }
        .onChange(of: store.openGroupsToken) {
            model.reconcileSelection(with: store.openGroups, before: store.earlierOpenGroups, all: store.groups)
        }
        .onChange(of: store.lastRefresh) {
            engine.observe(activity: store.engine, matchUpdatedAt: store.overview.matchUpdatedAt, matcherRunning: store.matcherRunning)
        }
        // On the window, not on the Overview: a first scan is started before there is a database to show.
        .sheet(isPresented: $model.showStartScan) {
            StartScanSheet()
                .environment(store)
                .environment(engine)
        }
        .task {
            // The engine's self-check, once at launch. Snapshots run it themselves when they may.
            if !isSnapshot { await engine.checkHealth() }
        }
        .task {
            if !isSnapshot { await openForSmokeTest(Main.arguments.openAtLaunch) }
        }
    }

    /// `--open settings,compare,start-scan,removal-sheet`: opens the other windows and sheets right
    /// after launch, so that a smoke test covers them as the real app makes them.
    private func openForSmokeTest(_ names: [String]) async {
        let arguments = Main.arguments
        guard !names.isEmpty || !arguments.pressKeys.isEmpty || !arguments.pressCompareKeys.isEmpty else { return }
        // Wait for the first data.
        for _ in 0..<100 where store.state != .ready { try? await Task.sleep(for: .milliseconds(100)) }
        defer {
            Task {
                // Keys as the keyboard would send them, once the windows have had time to fill.
                try? await Task.sleep(for: .seconds(5))
                let screens = Set(Screen.allCases.map(\.title))
                if !arguments.pressKeys.isEmpty, let window = NSApp.windows.first(where: { screens.contains($0.title) }) {
                    await KeyPresser.press(arguments.pressKeys, in: window)
                }
                if !arguments.pressCompareKeys.isEmpty, let window = NSApp.windows.first(where: { $0.title.hasPrefix("Compare") }) {
                    await KeyPresser.press(arguments.pressCompareKeys, in: window)
                }
            }
        }
        for name in names {
            switch name {
            case "settings":
                openSettings()
            case "start-scan":
                model.screen = .overview
                model.showStartScan = true
            case "removal-sheet":
                model.screen = .duplicates
                model.showRemovalSheet = true
            case "compare":
                guard let database = store.database,
                      let group = store.groups.first(where: { $0.kind == "same_video" && $0.memberIDs.count >= 2 }) ?? store.groups.first(where: { $0.memberIDs.count >= 2 }),
                      let data = try? await database.groupDetail(groupID: group.id) else { continue }
                let detail = GroupDetail(group: group, data: data)
                if let first = detail.referenceID, let second = detail.members.first(where: { $0.id != first })?.id,
                   let request = CompareRequest(detail: detail, first: first, second: second) {
                    openWindow(id: CompareWindow.id, value: request)
                }
            default:
                break
            }
        }
    }
}

/// Shown instead of the screens while there is no database to read: before the first scan, or
/// when the file cannot be opened.
struct DatabaseProblemView: View {
    var message: String

    @Environment(LibraryStore.self) private var store
    @Environment(EngineController.self) private var engine
    @Environment(AppModel.self) private var model

    var body: some View {
        let missing = !FileManager.default.fileExists(atPath: store.databasePath)
        VStack(spacing: 0) {
            EngineHealthBanner()
                .frame(maxWidth: 760)
            Spacer()
            EmptyState(symbol: "externaldrive.badge.exclamationmark",
                       title: missing ? "No library database yet" : "The library database is not available",
                       message: missing ? firstScanMessage : "The app keeps trying every few seconds. Another database is opened by starting the app with --db <path>.",
                       compact: true)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .frame(maxWidth: 640)
            if missing && engine.canRun {
                Button {
                    engine.startRefusal = nil
                    model.showStartScan = true
                } label: {
                    Label("Start scan…", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(engine.busy != nil || engineMissing)
                .padding(.top, 14)
            }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var engineMissing: Bool {
        if case .missing = engine.health { return true }
        return false
    }

    private var firstScanMessage: String {
        if let reason = engine.availability.reason { return reason }
        return "The engine makes the database with the first scan. Choose the folder that holds the videos and start one; this window fills as files are analysed."
    }
}

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @Environment(LibraryStore.self) private var store
    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let selection = Binding<Screen?>(get: { model.screen }, set: { if let screen = $0 { model.screen = screen } })
        let list = List(selection: selection) {
            Section {
                ForEach(Screen.allCases) { screen in
                    row(screen).tag(screen)
                }
            } header: {
                Text("Library").foregroundStyle(secondary)
            }
        }
        Group {
            if isSnapshot {
                // The system's glass sidebar is composed by the window server and comes out empty in an
                // offscreen capture, so snapshots draw the same rows in a plain list.
                list.listStyle(.inset).scrollContentBackground(.hidden)
            } else {
                list.listStyle(.sidebar)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ScanStatusFooter(primary: primary, secondary: secondary)
        }
    }

    // Explicit colours in snapshots: vibrant label colours do not survive an offscreen capture.
    private var primary: Color {
        isSnapshot ? (colorScheme == .dark ? Color(white: 0.92) : Color(white: 0.12)) : .primary
    }

    private var secondary: Color {
        isSnapshot ? (colorScheme == .dark ? Color(white: 0.62) : Color(white: 0.42)) : .secondary
    }

    @ViewBuilder
    private func row(_ screen: Screen) -> some View {
        let label = Label {
            Text(screen.title).foregroundStyle(primary)
        } icon: {
            Image(systemName: screen.symbol)
        }
        switch screen {
        case .duplicates where !store.openGroups.isEmpty:
            label.badge(Text(Fmt.count(store.openGroups.count)).foregroundStyle(secondary))
        case .review where store.reviewCount > 0:
            label.badge(Text(Fmt.count(store.reviewCount)).foregroundStyle(secondary))
        case .removed where !store.removals.quarantined.isEmpty:
            label.badge(Text(Fmt.count(store.removals.quarantined.count)).foregroundStyle(secondary))
        case .files where store.overview.failed.files > 0:
            label.badge(Text("\(Fmt.count(store.overview.failed.files)) failed").foregroundStyle(secondary))
        default:
            label
        }
    }
}

/// Scan state at the bottom of the sidebar, visible from every screen.
struct ScanStatusFooter: View {
    var primary: Color
    var secondary: Color

    @Environment(LibraryStore.self) private var store

    var body: some View {
        let overview = store.overview
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle()
                    .fill(store.engine.isActive ? Theme.good : Theme.neutral)
                    .frame(width: 7, height: 7)
                Text(title(overview))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(primary)
            }
            if let steps = store.engine.runningSteps, let position = steps.position {
                // A running scan: where it is in its plan, and the time it still needs.
                let now = store.lastRefresh ?? Date()
                if let fraction = steps.fraction(now: now) {
                    MeterBar(fraction: fraction, height: 4)
                }
                Group {
                    Text(position)
                    if let left = steps.timeLeftText(now: now) {
                        Text(left)
                    }
                }
                .font(.system(size: 10.5))
                .monospacedDigit()
                .foregroundStyle(secondary)
                .lineLimit(1)
            } else if overview.totalFiles > 0 {
                MeterBar(fraction: Double(overview.done.files) / Double(max(1, overview.totalFiles)), height: 4)
                Text("\(Fmt.count(overview.done.files)) of \(Fmt.count(overview.totalFiles)) files")
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func title(_ overview: OverviewStats) -> String {
        switch store.state {
        case .opening: return "Opening library"
        case .failed: return "Database not available"
        case .ready:
            switch store.engine.state {
            case .running: return "Scan running"
            case .stopping: return "Scan stopping"
            case .idle: return overview.scanState == nil && store.engine.stoppedAt == nil ? "No scan yet" : "Scan stopped"
            }
        }
    }
}
