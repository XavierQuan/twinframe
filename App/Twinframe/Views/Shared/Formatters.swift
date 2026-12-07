import Foundation

/// Text formats used across the app. Sizes go through ByteCountFormatter; durations are h:mm:ss.
enum Fmt {
    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false
        return f
    }()

    private static let integerFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumFractionDigits = 0
        return f
    }()

    // Clock times follow the system's 12- or 24-hour setting.
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    private static let secondsFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .medium
        return f
    }()

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("dMMM")
        return f
    }()

    static func bytes(_ value: Int64) -> String {
        byteFormatter.string(fromByteCount: value)
    }

    static func count(_ value: Int) -> String {
        integerFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    /// h:mm:ss, for example 0:12:42 or 1:02:03. A leading minus sign for negative times.
    static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite else { return "–" }
        let total = Int(abs(seconds).rounded())
        let text = String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
        return seconds < -0.5 ? "−" + text : text
    }

    /// A position in a playing file, to a tenth of a second: 1:23.4, or 1:02:03.4 from an hour on.
    static func playerTime(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite else { return "–" }
        let tenths = Int((max(0, seconds) * 10).rounded())
        let whole = tenths / 10
        if whole >= 3600 { return String(format: "%d:%02d:%02d.%d", whole / 3600, (whole / 60) % 60, whole % 60, tenths % 10) }
        return String(format: "%d:%02d.%d", whole / 60, whole % 60, tenths % 10)
    }

    /// A length of time in words: 45 s, 12 min, 3 h 12 min, 2 d 4 h.
    static func interval(_ seconds: Double) -> String {
        let s = max(0, seconds)
        if s < 60 { return "\(Int(s.rounded())) s" }
        let minutes = Int((s / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        if hours < 48 { return minutes % 60 == 0 ? "\(hours) h" : "\(hours) h \(minutes % 60) min" }
        return hours % 24 == 0 ? "\(hours / 24) d" : "\(hours / 24) d \(hours % 24) h"
    }

    /// Hours of video: 412 h, or 11.3 h below 100 hours.
    static func hours(_ seconds: Double) -> String {
        let h = seconds / 3600
        if h >= 100 { return "\(count(Int(h.rounded()))) h" }
        return String(format: "%.1f h", h)
    }

    static func percent(_ fraction: Double?, digits: Int = 0) -> String {
        guard let fraction, fraction.isFinite else { return "–" }
        return String(format: "%.\(digits)f%%", fraction * 100)
    }

    /// Share of a whole, with one decimal while it is small.
    static func share(_ part: Double, of whole: Double) -> String {
        guard whole > 0 else { return "–" }
        let fraction = part / whole
        return percent(fraction, digits: fraction < 0.1 && fraction > 0 ? 1 : 0)
    }

    static func bitrate(_ bitsPerSecond: Int64?) -> String {
        guard let b = bitsPerSecond, b > 0 else { return "–" }
        if b >= 1_000_000 { return String(format: "%.1f Mbit/s", Double(b) / 1_000_000) }
        return "\(Int((Double(b) / 1000).rounded())) kbit/s"
    }

    static func frameRate(_ fps: Double?) -> String {
        guard let fps, fps > 0 else { return "–" }
        if abs(fps - fps.rounded()) < 0.005 { return String(format: "%.0f", fps) }
        return String(format: "%.2f", fps)
    }

    static func resolution(_ file: FileRecord) -> String {
        guard let size = file.displaySize else { return "–" }
        return "\(size.width)×\(size.height)"
    }

    static func audio(_ file: FileRecord) -> String {
        guard let codec = file.acodec, !codec.isEmpty else {
            return file.status == "done" ? "None" : "–"
        }
        var parts = [codec]
        if let channels = file.channels, channels > 0 {
            parts.append(channels == 1 ? "mono" : channels == 2 ? "stereo" : "\(channels) ch")
        }
        if let tracks = file.audioTracks, tracks > 1 { parts.append("\(tracks) tracks") }
        return parts.joined(separator: " · ")
    }

    static func rate(bytesPerSecond: Double) -> String {
        bytes(Int64(bytesPerSecond)) + "/s"
    }

    static func clock(_ date: Date) -> String { timeFormatter.string(from: date) }
    static func clockSeconds(_ date: Date) -> String { secondsFormatter.string(from: date) }

    /// Time of day, with the day when it is not today.
    static func dayAndTime(_ date: Date, seconds: Bool = false) -> String {
        let time = seconds ? clockSeconds(date) : clock(date)
        return Calendar.current.isDateInToday(date) ? time : "\(dayFormatter.string(from: date)), \(time)"
    }

    /// Seconds with a sign, for offsets: +45.0 s, −3.2 s.
    static func signedSeconds(_ seconds: Double) -> String {
        let sign = seconds < -0.05 ? "−" : seconds > 0.05 ? "+" : ""
        let magnitude = abs(seconds)
        if magnitude >= 120 { return sign + duration(magnitude) }
        return sign + String(format: "%.1f s", magnitude)
    }

    /// Turns an engine event name into words: scan_start → Scan start.
    static func eventTitle(_ event: String) -> String {
        switch event {
        case "scan_start": return "Scan started"
        case "scan_stop": return "Scan stopped"
        case "inventory": return "Inventory"
        case "removed": return "Moved to quarantine"
        case "restored": return "Put back"
        case "purged": return "Deleted for good"
        case "verdict": return "Verdict"
        default: return event.replacingOccurrences(of: "_", with: " ").capitalizedFirst
        }
    }

    static func roleTitle(_ role: String?) -> String {
        switch role {
        case "keep": return "Keep"
        case "duplicate": return "Duplicate"
        case "contained": return "Contained"
        case "related": return "Related"
        case .some(let other) where !other.isEmpty: return other.replacingOccurrences(of: "_", with: " ").capitalizedFirst
        default: return "–"
        }
    }

    static func statusTitle(_ status: String) -> String {
        status.replacingOccurrences(of: "_", with: " ").capitalizedFirst
    }
}
