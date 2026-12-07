import SwiftUI

/// Every file of the library with its scan status and probe data.
///
/// The table never holds the whole library: each query asks the database for one page, sorted and
/// filtered there, and more rows are fetched when the end of the list scrolls into view.
struct FilesView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(AppModel.self) private var model

    @State private var rows: [FileRecord] = []
    @State private var matching = 0
    @State private var limit = FilesView.pageSize
    @State private var failure: String?

    static let pageSize = 500

    private struct QueryKey: Equatable {
        var query: LibraryDatabase.FileQuery
        var token: Int
    }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            StatusFilterBar(shown: rows.count, matching: matching)
            Divider()
            if let failure, rows.isEmpty {
                EmptyState(symbol: "exclamationmark.triangle", title: "The file list could not be read", message: failure)
            } else if !loadedOnce {
                // Nothing to show until the first page arrives; the table is then built with its rows.
                Color.clear
            } else if rows.isEmpty {
                EmptyState(symbol: emptySymbol, title: emptyTitle, message: emptyMessage)
            } else {
                // A new result set gets a new table. Updating one table from one long list to
                // another makes AppKit log a warning about its row-height bookkeeping.
                table.id(shown)
            }
            if let file = rows.first(where: { $0.id == model.selectedFileID }) {
                Divider()
                FileDetailBar(file: file)
            }
        }
        .navigationTitle("Files")
        .navigationSubtitle(subtitle)
        .searchable(text: $model.fileSearch, placement: .toolbar, prompt: "Search names and folders")
        .task(id: QueryKey(query: query, token: store.changeToken)) {
            await load()
        }
        .onChange(of: model.fileStatusFilter) { limit = FilesView.pageSize }
        .onChange(of: model.fileSearch) { limit = FilesView.pageSize }
        .onChange(of: model.fileSort) { limit = FilesView.pageSize }
    }

    private var subtitle: String {
        let total = store.overview.totalFiles
        guard total > 0 else { return "" }
        return "\(Fmt.count(total)) files  ·  \(Fmt.bytes(store.overview.totalBytes))"
    }

    private var query: LibraryDatabase.FileQuery {
        let sort = FilesView.sort(from: model.fileSort)
        return LibraryDatabase.FileQuery(status: model.fileStatusFilter, search: model.fileSearch,
                                         sort: sort.column, ascending: sort.ascending, limit: limit)
    }

    private static func sort(from order: [KeyPathComparator<FileRecord>]) -> (column: LibraryDatabase.FileSort, ascending: Bool) {
        guard let first = order.first else { return (.name, true) }
        let column: LibraryDatabase.FileSort
        switch first.keyPath {
        case \FileRecord.relPath: column = .folder
        case \FileRecord.size: column = .size
        case \FileRecord.status: column = .status
        case \FileRecord.sortDuration: column = .duration
        case \FileRecord.pixelCount: column = .resolution
        case \FileRecord.sortCodec: column = .codec
        case \FileRecord.sortBitrate: column = .bitrate
        case \FileRecord.sortFrameRate: column = .fps
        case \FileRecord.sortAudio: column = .audio
        case \FileRecord.sortError: column = .error
        default: column = .name
        }
        return (column, first.order == .forward)
    }

    private func load() async {
        guard let database = store.database else { return }
        let query = self.query
        model.filesLoading = true
        defer { model.filesLoading = false }
        // Wait briefly while the user is still typing in the search field.
        if !query.search.isEmpty, query.search != lastSearch {
            try? await Task.sleep(for: .milliseconds(200))
            if Task.isCancelled { return }
        }
        lastSearch = query.search
        do {
            let page = try await database.files(query)
            if Task.isCancelled { return }
            if page.rows != rows { rows = page.rows }
            matching = page.matching
            failure = nil
            loadedOnce = true
            var identity = query
            identity.limit = 0
            if identity != shown { shown = identity }
        } catch {
            if Task.isCancelled { return }
            failure = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }

    @State private var lastSearch = ""
    @State private var loadedOnce = false
    /// The query whose rows are on screen, without its page size.
    @State private var shown = LibraryDatabase.FileQuery(limit: 0)

    private func loadMoreIfNeeded(_ file: FileRecord) {
        guard file.id == rows.last?.id, rows.count < matching, limit <= rows.count else { return }
        // Not while the table is building its rows: change the query on the next turn of the run loop.
        DispatchQueue.main.async {
            if limit <= rows.count { limit += FilesView.pageSize }
        }
    }

    // MARK: Empty states

    private var emptySymbol: String {
        model.fileStatusFilter == "failed" && model.fileSearch.isEmpty ? "checkmark.circle" : "magnifyingglass"
    }

    private var emptyTitle: String {
        if store.overview.totalFiles == 0 { return "No files in the library yet" }
        if model.fileStatusFilter == "failed" && model.fileSearch.isEmpty { return "No file has failed" }
        return "No files match"
    }

    private var emptyMessage: String {
        if store.overview.totalFiles == 0 { return "The engine has not taken an inventory of the library." }
        if model.fileStatusFilter == "failed" && model.fileSearch.isEmpty { return "Every file the scan has finished was analysed." }
        return "No file fits the status filter and the search text."
    }

    // MARK: Table

    private var table: some View {
        @Bindable var model = model
        // A table takes at most ten columns directly, so they are declared in two groups.
        return Table(rows, selection: $model.selectedFileID, sortOrder: $model.fileSort) {
            Group {
            TableColumn("Name", value: \FileRecord.name) { file in
                Text(file.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(file.path)
                    .onAppear { loadMoreIfNeeded(file) }
            }
            .width(min: 160, ideal: 216)

            TableColumn("Folder", value: \FileRecord.relPath) { file in
                Text(file.folder)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .width(min: 100, ideal: 132)

            TableColumn("Size", value: \FileRecord.size) { file in
                Text(Fmt.bytes(file.size)).monospacedDigit()
            }
            .width(60)
            .alignment(.trailing)

            TableColumn("Status", value: \FileRecord.status) { file in
                StatusBadge(status: file.status, hasWarning: file.status == "done" && file.error != nil)
            }
            .width(74)

            TableColumn("Duration", value: \FileRecord.sortDuration) { file in
                Text(Fmt.duration(file.duration)).monospacedDigit().foregroundStyle(file.duration == nil ? .tertiary : .primary)
            }
            .width(52)
            .alignment(.trailing)
            }
            Group {
            TableColumn("Resolution", value: \FileRecord.pixelCount) { file in
                Text(Fmt.resolution(file)).monospacedDigit().foregroundStyle(file.displaySize == nil ? .tertiary : .primary)
            }
            .width(78)
            .alignment(.trailing)

            TableColumn("Codec", value: \FileRecord.sortCodec) { file in
                Text(file.vcodec ?? "–").foregroundStyle(file.vcodec == nil ? .tertiary : .primary)
            }
            .width(42)

            TableColumn("Bitrate", value: \FileRecord.sortBitrate) { file in
                Text(Fmt.bitrate(file.bitrate)).monospacedDigit().foregroundStyle(file.bitrate == nil ? .tertiary : .primary)
            }
            .width(80)
            .alignment(.trailing)

            TableColumn("Fps", value: \FileRecord.sortFrameRate) { file in
                Text(Fmt.frameRate(file.fps)).monospacedDigit().foregroundStyle(file.fps == nil ? .tertiary : .primary)
            }
            .width(40)
            .alignment(.trailing)

            TableColumn("Audio", value: \FileRecord.sortAudio) { file in
                Text(Fmt.audio(file)).foregroundStyle(file.acodec == nil ? .tertiary : .primary).lineLimit(1)
            }
            .width(76)

            TableColumn("Error or warning", value: \FileRecord.sortError) { file in
                if let error = file.error, !error.isEmpty {
                    HStack(spacing: 5) {
                        Image(systemName: file.status == "failed" ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(file.status == "failed" ? Theme.critical : Theme.warning)
                        Text(error).lineLimit(1).truncationMode(.tail)
                    }
                    .help(error)
                }
            }
            .width(min: 120, ideal: 172)
            }
        }
        .contextMenu(forSelectionType: Int64.self) { ids in
            if let id = ids.first, let file = rows.first(where: { $0.id == id }) {
                FileContextMenu(file: file)
            }
        } primaryAction: { ids in
            if let id = ids.first, let file = rows.first(where: { $0.id == id }) {
                FileActions.reveal(file)
            }
        }
    }
}

extension FileRecord {
    // Non-optional keys so every column can offer sorting; the sorting itself happens in SQL.
    var sortDuration: Double { duration ?? -1 }
    var sortCodec: String { vcodec ?? "" }
    var sortBitrate: Int64 { bitrate ?? -1 }
    var sortFrameRate: Double { fps ?? -1 }
    var sortAudio: String { acodec ?? "" }
    var sortError: String { error ?? "" }
}

// MARK: - Filter bar

private struct StatusFilterBar: View {
    var shown: Int
    var matching: Int

    @Environment(LibraryStore.self) private var store
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let overview = store.overview
        HStack(spacing: 12) {
            Picker("Status", selection: $model.fileStatusFilter) {
                Text("All  \(Fmt.count(overview.totalFiles))").tag(String?.none)
                ForEach(["done", "pending", "running", "failed"], id: \.self) { status in
                    Text("\(Fmt.statusTitle(status))  \(Fmt.count(overview.count(status).files))").tag(String?.some(status))
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer()
            Text(summary)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var summary: String {
        if matching == 0 { return "" }
        if shown < matching { return "Showing the first \(Fmt.count(shown)) of \(Fmt.count(matching)); scroll for more" }
        return "\(Fmt.count(matching)) \(matching == 1 ? "file" : "files")"
    }
}

// MARK: - Selected file

private struct FileDetailBar: View {
    var file: FileRecord

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ThumbnailView(request: file.status == "done" ? .representative(fileID: file.id) : nil, cornerRadius: 4)
                .frame(width: 96, height: 54)
            VStack(alignment: .leading, spacing: 3) {
                Text(file.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(file.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                if let error = file.error, !error.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: file.status == "failed" ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(file.status == "failed" ? Theme.critical : Theme.warning)
                        Text("\(file.status == "failed" ? "Failed" : "Warning"): \(error)")
                            .font(.callout)
                            .textSelection(.enabled)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text(facts)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                Button("Reveal in Finder") { FileActions.reveal(file) }
                Button("Open") { FileActions.open(file) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Theme.subtleFill)
    }

    private var facts: String {
        var parts = [Fmt.statusTitle(file.status), Fmt.bytes(file.size)]
        if file.duration != nil { parts.append(Fmt.duration(file.duration)) }
        if file.displaySize != nil { parts.append(Fmt.resolution(file)) }
        if let codec = file.vcodec { parts.append(codec) }
        if let frames = file.nFrames, frames > 0 { parts.append("\(Fmt.count(frames)) thumbnails") }
        if file.attempts > 1 { parts.append("\(file.attempts) attempts") }
        if let finished = file.finishedAt { parts.append("finished \(Fmt.dayAndTime(Date(timeIntervalSince1970: finished), seconds: true))") }
        return parts.joined(separator: "  ·  ")
    }
}
