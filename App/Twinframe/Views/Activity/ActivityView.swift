import SwiftUI

/// The engine's run log, newest first.
struct ActivityView: View {
    @Environment(LibraryStore.self) private var store
    @State private var selection: Int64?

    var body: some View {
        let events = store.activity
        Group {
            if events.isEmpty {
                EmptyState(symbol: "list.bullet.rectangle", title: "No activity yet",
                           message: "The engine writes an entry here when it takes an inventory, starts or stops a scan, or runs the matcher. Removing a file, putting it back and giving a verdict are logged here too.")
            } else {
                Table(events, selection: $selection) {
                    TableColumn("Time") { event in
                        Text(Fmt.dayAndTime(event.time, seconds: true))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 96, ideal: 130, max: 170)

                    TableColumn("Event") { event in
                        HStack(spacing: 6) {
                            Image(systemName: ActivityView.symbol(for: event.event))
                                .font(.system(size: 11))
                                .foregroundStyle(ActivityView.tint(for: event.event))
                                .frame(width: 14)
                            Text(Fmt.eventTitle(event.event))
                        }
                    }
                    .width(min: 120, ideal: 170, max: 240)

                    TableColumn("Detail") { event in
                        Text(event.detail)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(event.detail)
                    }
                }
            }
        }
        .navigationTitle("Activity")
        .navigationSubtitle(events.isEmpty ? "" : "\(Fmt.count(events.count)) \(events.count == 1 ? "event" : "events"), newest first")
    }

    static func symbol(for event: String) -> String {
        let name = event.lowercased()
        if name.contains("error") || name.contains("fail") { return "exclamationmark.triangle.fill" }
        if name == "scan_start" { return "play.circle.fill" }
        if name == "scan_stop" { return "stop.circle.fill" }
        if name.hasPrefix("inventory") { return "tray.full.fill" }
        if name.hasPrefix("match") || name.hasPrefix("group") { return "square.on.square" }
        switch name {
        case "removed": return "archivebox.fill"
        case "restored": return "arrow.uturn.backward"
        case "purged": return "trash.fill"
        case "verdict": return "rectangle.and.text.magnifyingglass"
        default: return "circle.fill"
        }
    }

    static func tint(for event: String) -> Color {
        let name = event.lowercased()
        if name.contains("error") || name.contains("fail") { return Theme.critical }
        if name == "scan_start" { return Theme.good }
        if name.hasPrefix("match") || name.hasPrefix("group") { return Theme.identical }
        if name == "purged" { return Theme.critical }
        if name == "restored" { return Theme.good }
        return Theme.neutral
    }
}
