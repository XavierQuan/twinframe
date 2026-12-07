import AppKit
import SwiftUI

// MARK: - Panels

/// A titled card on the page background.
struct Panel<Accessory: View, Content: View>: View {
    var title: String?
    var subtitle: String?
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var content: () -> Content

    init(_ title: String? = nil, subtitle: String? = nil,
         @ViewBuilder accessory: @escaping () -> Accessory,
         @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.accessory = accessory
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if title != nil || subtitle != nil {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let title {
                        Text(title).font(.headline)
                    }
                    if let subtitle {
                        Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    accessory()
                }
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.subtleFill, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }
}

extension Panel where Accessory == EmptyView {
    init(_ title: String? = nil, subtitle: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.init(title, subtitle: subtitle, accessory: { EmptyView() }, content: content)
    }
}

/// Centered message for a screen or panel with nothing to show.
struct EmptyState: View {
    var symbol: String
    var title: String
    var message: String
    var compact = false

    var body: some View {
        VStack(spacing: compact ? 6 : 10) {
            Image(systemName: symbol)
                .font(.system(size: compact ? 22 : 34, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title).font(compact ? .headline : .title3.weight(.semibold))
            // No fixedSize here: asked for its smallest size, a text that may grow freely answers with
            // one word per line, and that height would become the window's minimum.
            Text(message)
                .font(compact ? .subheadline : .body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(6)
                .frame(maxWidth: 440)
        }
        .padding(compact ? 12 : 24)
        .frame(maxWidth: .infinity, maxHeight: compact ? nil : .infinity)
    }
}

// MARK: - Badges

/// A small capsule: a tinted symbol and a label in the normal text colour.
struct Chip: View {
    var text: String
    var symbol: String?
    var tint: Color = Theme.neutral
    var prominent = false

    var body: some View {
        HStack(spacing: 4) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(tint)
            }
            Text(text)
                .font(.system(size: 11, weight: prominent ? .medium : .regular))
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(tint.opacity(0.15), in: Capsule())
        .fixedSize()
    }
}

struct KindBadge: View {
    var kind: String

    var body: some View {
        let value = GroupKind(rawValue: kind)
        Chip(text: value?.title ?? kind.replacingOccurrences(of: "_", with: " ").capitalizedFirst,
             symbol: value?.symbol ?? "questionmark.square.dashed", tint: Theme.kindColor(kind), prominent: true)
            .help(value?.explanation ?? kind)
    }
}

/// The four evidence signals in fixed positions, so a column of them can be scanned.
struct SignalBadges: View {
    var signals: [String]

    static let known: [(name: String, symbol: String, width: CGFloat, help: String)] = [
        ("hash", "number", 52, "File hashes are equal"),
        ("audio", "waveform", 56, "Audio fingerprints match"),
        ("picture", "photo", 66, "Keyframe pictures agree"),
        ("name", "textformat", 54, "File names are similar"),
    ]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(SignalBadges.known, id: \.name) { signal in
                if signals.contains(signal.name) {
                    Chip(text: signal.name, symbol: signal.symbol, tint: Theme.neutral)
                        .help(signal.help)
                        .frame(width: signal.width, alignment: .leading)
                } else {
                    Color.clear.frame(width: signal.width, height: 1)
                }
            }
            ForEach(signals.filter { name in !SignalBadges.known.contains { $0.name == name } }, id: \.self) { other in
                Chip(text: other, tint: Theme.neutral)
            }
        }
    }
}

struct RoleBadge: View {
    var role: String?

    var body: some View {
        switch role {
        case "keep":
            Chip(text: "Keep", symbol: "checkmark.seal.fill", tint: Theme.good, prominent: true)
                .help("Suggested keeper")
        case "duplicate":
            Chip(text: "Duplicate", symbol: "doc.on.doc.fill", tint: Theme.neutral)
                .help("A copy of the keeper")
        case "contained":
            Chip(text: "Contained", symbol: "rectangle.inset.filled", tint: Theme.neutral)
                .help("All of this file's content is in the keeper")
        case "related":
            Chip(text: "Related", symbol: "link", tint: Theme.neutral)
                .help("Shares part of its content; not suggested for removal")
        default:
            if let role, !role.isEmpty {
                Chip(text: Fmt.roleTitle(role), tint: Theme.neutral)
            } else {
                Text("–").foregroundStyle(.tertiary)
            }
        }
    }
}

struct StatusBadge: View {
    var status: String
    var hasWarning = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: Theme.statusSymbol(status))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.statusColor(status))
            Text(Fmt.statusTitle(status))
            if hasWarning {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.warning)
                    .help("Analysed with a warning")
            }
        }
        .lineLimit(1)
    }
}

/// A file's letter within its group (A is the reference), used to tie the sections of the detail together.
struct LetterTag: View {
    var letter: String
    var isReference = false

    var body: some View {
        Text(letter)
            .font(.system(size: 10.5, weight: .bold, design: .rounded))
            .foregroundStyle(isReference ? Color.white : Color.primary)
            .frame(width: 18, height: 18)
            .background(isReference ? Color.accentColor : Color.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

// MARK: - Meters

/// A thin track with a filled share.
struct MeterBar: View {
    var fraction: Double
    var tint: Color = .accentColor
    var height: CGFloat = 5

    var body: some View {
        GeometryReader { proxy in
            let clamped = min(1, max(0, fraction.isFinite ? fraction : 0))
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                Capsule().fill(tint)
                    .frame(width: clamped > 0 ? max(height, proxy.size.width * clamped) : 0)
            }
        }
        .frame(height: height)
    }
}

struct ConfidenceMeter: View {
    var value: Double?

    var body: some View {
        if let value {
            HStack(spacing: 6) {
                MeterBar(fraction: value, tint: Theme.confidenceColor(value), height: 4)
                    .frame(width: 44)
                Text(Fmt.percent(value))
                    .monospacedDigit()
            }
            .help("Confidence \(Fmt.percent(value, digits: 1)): the weakest link in the group")
        } else {
            Text("–").foregroundStyle(.tertiary)
        }
    }
}

// MARK: - Thumbnails

/// One keyframe thumbnail, loaded when the view appears and never before.
struct ThumbnailView: View {
    var request: ThumbnailStore.Request?
    var cornerRadius: CGFloat = 4

    // Optional on purpose: table cells can be updated once more after their row has left the table,
    // without the window's environment. A required lookup would stop the app there.
    @Environment(AppModel.self) private var model: AppModel?
    @State private var image: NSImage?
    @State private var finished = false

    private struct LoadKey: Equatable {
        var request: ThumbnailStore.Request?
        var blur: Bool
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(Theme.track)
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.medium)
                    .aspectRatio(contentMode: .fit)
            } else if finished {
                Image(systemName: "film")
                    .font(.system(size: 11))
                    .foregroundStyle(.quaternary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: LoadKey(request: request, blur: model?.blurThumbnails ?? ThumbnailStore.shared.blur)) {
            guard let request else {
                image = nil
                finished = true
                return
            }
            if let cached = ThumbnailStore.shared.cachedImage(for: request) {
                image = cached
                finished = true
                return
            }
            image = nil
            finished = false
            let loaded = await ThumbnailStore.shared.image(for: request)
            if !Task.isCancelled {
                image = loaded
                finished = true
            }
        }
    }
}

// MARK: - File actions

/// The only things the app does with video files: show them in Finder, or open them.
enum FileActions {
    static func reveal(_ file: FileRecord) {
        guard exists(file) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
    }

    static func open(_ file: FileRecord) {
        guard exists(file) else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: file.path))
    }

    private static func exists(_ file: FileRecord) -> Bool {
        if FileManager.default.fileExists(atPath: file.path) { return true }
        let alert = NSAlert()
        alert.messageText = "The file is not reachable"
        alert.informativeText = "\(file.path)\n\nThe volume may not be mounted."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
        return false
    }
}

struct FileActionButtons: View {
    var file: FileRecord

    var body: some View {
        HStack(spacing: 2) {
            Button {
                FileActions.reveal(file)
            } label: {
                Image(systemName: "magnifyingglass.circle")
            }
            .help("Reveal in Finder")
            .accessibilityLabel("Reveal in Finder")
            Button {
                FileActions.open(file)
            } label: {
                Image(systemName: "play.circle")
            }
            .help("Open with the default app")
            .accessibilityLabel("Open")
        }
        .buttonStyle(.borderless)
        .font(.system(size: 14))
    }
}

struct FileContextMenu: View {
    var file: FileRecord

    var body: some View {
        Button("Reveal in Finder") { FileActions.reveal(file) }
        Button("Open") { FileActions.open(file) }
    }
}
