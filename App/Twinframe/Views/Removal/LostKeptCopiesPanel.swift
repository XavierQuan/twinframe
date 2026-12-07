import SwiftUI

/// Which lost kept copies the owner has already seen and dismissed, kept as file ids in the user defaults.
/// A dismissed entry stays dismissed; a copy that goes missing later is reported again.
enum LostKeptCopyAcknowledgement {
    static let key = "lostKeptCopiesDismissed"

    static func dismissed(_ stored: String) -> Set<Int64> {
        Set(stored.split(separator: ",").compactMap { Int64($0) })
    }

    static func unseen(_ all: [LostKeptCopy], stored: String) -> [LostKeptCopy] {
        let seen = dismissed(stored)
        return all.filter { !seen.contains($0.fileID) }
    }

    static func adding(_ entries: [LostKeptCopy], to stored: String) -> String {
        dismissed(stored).union(entries.map(\.fileID)).sorted().map(String.init).joined(separator: ",")
    }

    static func summary(_ entries: [LostKeptCopy]) -> String {
        let n = entries.count
        let bytes = entries.reduce(Int64(0)) { $0 + $1.size }
        let deleted = entries.filter(\.purged).count
        var text = "The copy kept for \(Fmt.count(n)) removed \(n == 1 ? "file" : "files") (\(Fmt.bytes(bytes))) is no longer in the library. "
        text += "The last scan did not find it at its place and recognised no moved copy of it. "
        if deleted == n {
            text += "\(n == 1 ? "That file was" : "Those files were") deleted for good, so unless you moved or deleted the kept \(n == 1 ? "copy" : "copies") yourself, \(n == 1 ? "this video" : "these videos") may now exist nowhere."
        } else {
            text += "\(Fmt.count(n - deleted)) of them \(n - deleted == 1 ? "is" : "are") still in quarantine and can be put back."
        }
        return text
    }
}

/// On the Removed screen: removed files whose kept copy has left the library, with the copy that is gone.
struct LostKeptCopiesPanel: View {
    var entries: [LostKeptCopy]
    var dismiss: () -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Notice(symbol: "exclamationmark.triangle.fill", tint: Theme.warning, text: LostKeptCopyAcknowledgement.summary(entries), lineLimit: 4)
            HStack {
                Button(expanded ? "Hide the files" : "Show the files") { expanded.toggle() }
                    .controlSize(.small)
                Button("Dismiss") { dismiss() }
                    .controlSize(.small)
                    .help("Hide this notice for these files. A kept copy that goes missing later is reported again.")
                Spacer()
            }
            if expanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(entries) { entry in
                            HStack(spacing: 6) {
                                Text(entry.name)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(entry.originalPath)
                                Text(entry.purged ? "deleted" : "in quarantine")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Image(systemName: "arrow.right")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text("kept copy gone: \(entry.keptName)")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(entry.keptPath)
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// On Overview: a line that points to the Removed screen while any lost kept copy has not been dismissed.
struct LostKeptCopiesNotice: View {
    @Environment(LibraryStore.self) private var store
    @Environment(AppModel.self) private var model
    @AppStorage(LostKeptCopyAcknowledgement.key) private var dismissed = ""

    var body: some View {
        let unseen = LostKeptCopyAcknowledgement.unseen(store.removals.lostKeptCopies, stored: dismissed)
        if !unseen.isEmpty {
            HStack(alignment: .center, spacing: 10) {
                Notice(symbol: "exclamationmark.triangle.fill", tint: Theme.warning,
                       text: "The kept copy of \(Fmt.count(unseen.count)) removed \(unseen.count == 1 ? "file" : "files") is no longer in the library.",
                       lineLimit: 1)
                Button("Show") { model.screen = .removed }
            }
        }
    }
}
