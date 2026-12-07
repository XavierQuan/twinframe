import AppKit
import SwiftUI

/// The Settings window (⌘,): where the engine is, where the data and the quarantine folder are,
/// and whether thumbnails start out blurred.
struct SettingsView: View {
    @Environment(EngineController.self) private var engine
    @Environment(LibraryStore.self) private var store
    @Environment(AppModel.self) private var model
    @State private var path = ""

    var body: some View {
        @Bindable var model = model
        let quarantine = store.overview.root.flatMap { QuarantinePaths.quarantineRoot(library: $0) }
        Form {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        TextField("Engine command", text: $path, prompt: Text(EngineLocation.defaultPath))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { apply() }
                        Button("Choose…") { choose() }
                        Button("Check") {
                            apply()
                            Task { await engine.checkHealth() }
                        }
                        .disabled(!engine.canRun || engine.busy != nil)
                    }
                    Text(pathNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    EngineCheckResult(health: engine.health, availability: engine.availability)
                }
            } header: {
                Text("Engine")
            }
            Section {
                folder("Data folder", engine.dataDirectory,
                       note: "The engine's database and thumbnails. Another one is opened by starting the app with --db <path>.")
                folder("Quarantine folder", quarantine,
                       note: quarantine == nil ? "It is made inside the library folder, which the first scan sets."
                        : "Inside the library folder, so that removing a file is a move on the same volume. The engine never scans it.")
            } header: {
                Text("Folders")
            }
            Section {
                Toggle("Blur thumbnails", isOn: $model.blurThumbnails)
                Text("Thumbnails are replaced by soft blobs of colour. Also in the View menu (⇧⌘B). The setting is kept for the next launch.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Thumbnails")
            }
        }
        .formStyle(.grouped)
        .frame(width: 640)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { path = engine.settingPath }
    }

    private var pathNote: String {
        if engine.pathIsFromFlag {
            return "This session uses \(engine.enginePath), given with --engine. The path above applies to later launches."
        }
        return "The dupelim command of the engine. Leave it empty for the installed one: \(EngineLocation.defaultPath)"
    }

    private func apply() {
        engine.setEnginePath(path)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.prompt = "Choose"
        panel.message = "Choose the engine's dupelim command"
        if panel.runModal() == .OK, let url = panel.url {
            path = url.path
            apply()
        }
    }

    private func folder(_ label: String, _ path: String?, note: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(label)
                Spacer(minLength: 12)
                Text(path ?? "Not set yet")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(path ?? "")
                Button("Show in Finder") {
                    if let path { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                }
                .controlSize(.small)
                .disabled(path.map { !FileManager.default.fileExists(atPath: $0) } ?? true)
            }
            Text(note)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// What `dupelim doctor` said, check by check.
struct EngineCheckResult: View {
    var health: EngineController.Health
    var availability: EngineController.Availability

    var body: some View {
        if let reason = availability.reason {
            line("minus.circle.fill", Theme.neutral, reason)
        } else {
            switch health {
            case .unknown:
                line("questionmark.circle", Theme.neutral, "Not checked yet. Check runs the engine's own test of everything it needs.")
            case .checking:
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text("Checking the engine").font(.callout).foregroundStyle(.secondary)
                }
            case .missing(let path):
                line("xmark.octagon.fill", Theme.critical, "Nothing that can be run is at \(path).")
            case .failed(let message):
                line("xmark.octagon.fill", Theme.critical, message)
            case .checked(let reply, let date):
                VStack(alignment: .leading, spacing: 5) {
                    line(reply.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill", reply.ok ? Theme.good : Theme.warning,
                         (reply.ok ? "Everything is in place" : "\(reply.failed.count) of \(reply.checks.count) checks failed")
                         + (reply.version.map { "  ·  engine \($0)" } ?? "") + "  ·  checked \(Fmt.clockSeconds(date))")
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 3) {
                        ForEach(reply.checks) { check in
                            GridRow {
                                Image(systemName: check.ok ? "checkmark" : "xmark")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(check.ok ? Theme.good : Theme.critical)
                                Text(check.name)
                                    .gridColumnAlignment(.leading)
                                Text(check.detail)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(check.detail)
                            }
                        }
                    }
                    .font(.system(size: 11.5))
                    .padding(.leading, 2)
                }
            }
        }
    }

    private func line(_ symbol: String, _ tint: Color, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(tint)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}
