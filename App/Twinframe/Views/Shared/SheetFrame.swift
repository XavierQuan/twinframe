import SwiftUI

/// The frame every sheet shares: what it is about on top, a scrolling body, the buttons below.
struct SheetFrame<Content: View, Buttons: View>: View {
    var symbol: String
    var tint: Color = .accentColor
    var title: String
    var subtitle: String?
    var width: CGFloat = 720
    var height: CGFloat = 580
    @ViewBuilder var content: () -> Content
    @ViewBuilder var buttons: () -> Buttons

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    Circle().fill(tint.opacity(0.16)).frame(width: 36, height: 36)
                    Image(systemName: symbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(tint)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.title3.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    if let subtitle {
                        Text(subtitle)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 14)
            Divider()
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            Divider()
            HStack(spacing: 10) {
                buttons()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: width, height: height)
    }
}

/// A coloured box for something the reader must not miss.
///
/// Inside a scrolling list the text takes the lines it needs. Outside one, give `lineLimit`: a
/// text that may grow freely would answer a question about its smallest size with one word per
/// line, and that height would become the window's minimum.
struct Notice: View {
    var symbol: String
    var tint: Color
    var text: String
    var lineLimit: Int? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
            if let lineLimit {
                Text(text)
                    .font(.callout)
                    .lineLimit(lineLimit)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(text)
            } else {
                Text(text)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(tint.opacity(0.25)))
    }
}

/// A section title inside a sheet's list: what the rows are, how many, how much.
struct SheetSectionHeader: View {
    var title: String
    var detail: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.headline)
            if let detail {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 14)
        .padding(.bottom, 6)
    }
}

/// One file in a sheet's list: its name and folder, a line that says what happens to it, its size.
struct SheetFileRow: View {
    var name: String
    var folder: String
    var size: Int64?
    var note: String?
    var noteSymbol: String?
    var noteTint: Color = Theme.neutral

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(name)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(folder)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .layoutPriority(-1)
                }
                if let note {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        if let noteSymbol {
                            Image(systemName: noteSymbol)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(noteTint)
                        }
                        Text(note)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Spacer(minLength: 8)
            if let size {
                Text(Fmt.bytes(size))
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 5)
        .help(folder.isEmpty ? name : "\(folder)/\(name)")
    }
}

/// The scrolling list of a sheet, with hairlines between the rows of a section.
struct SheetList<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                content()
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 14)
        }
    }
}

/// Rows of one section, at most `limit` of them, with a line that says how many more there are.
struct SheetRows<Item: Identifiable, Row: View>: View {
    var items: [Item]
    var limit = 400
    @ViewBuilder var row: (Item) -> Row

    var body: some View {
        ForEach(Array(items.prefix(limit).enumerated()), id: \.element.id) { index, item in
            if index > 0 { Divider().opacity(0.5) }
            row(item)
        }
        if items.count > limit {
            Text("and \(Fmt.count(items.count - limit)) more")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 6)
        }
    }
}
