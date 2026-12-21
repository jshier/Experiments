import ArchiveCommandLine
import Disk
import Foundation
import NativeArchives
import Synchronization

/// An archive's row on the terminal, as Unwrap's progress window shows it: what's happening (`Expanding “X.aea”`,
/// waiting for others, finishing, stopping), a bar and the percent, then the items written, how fast, and the space
/// APFS compression saved, from NativeArchives' `ExpansionProgress` (the app's row model). Rows stack on
/// ``ProgressBoard``, one per archive running, as the app's window stacks them.
package enum ArchiveRow {
    /// What the row says is being done.
    package enum Verb {
        case expand, extract

        var present: String {
            switch self {
            case .expand: "Expanding"
            case .extract: "Extracting"
            }
        }
    }

    /// Runs `body` with a row drawn for `progress` (when `shown`), removed when `body` returns or throws.
    package static func around<R, E: Error>(
        _ progress: ExtractionProgress, name: String, verb: Verb, shown: Bool, _ body: () async throws(E) -> R
    ) async throws(E) -> R {
        guard shown else { return try await body() }
        let samples = Mutex<[Int]>([])
        let row = ProgressBoard.add { columns in
            let reading = progress.read()
            // One sample per tick of the board, as the app samples per poll.
            let rate = samples.withLock { samples in
                samples = ExtractionProgress.Rate.recording(reading.bytes, in: samples)
                return ExtractionProgress.Rate.bytesPerSecond(samples: samples, interval: ProgressBoard.interval)
            }
            return lines(ExpansionProgress(reading), rate: rate, name: name, verb: verb, columns: columns)
        }
        defer { ProgressBoard.remove(row) }
        return try await body()
    }

    /// The row's two lines: the title, then the bar, the percent, and the caption.
    package static func lines(_ status: ExpansionProgress, rate: Double?, name: String, verb: Verb, columns: Int) -> [String] {
        let stopping = status.isDiscarding || Interrupts.wasInterrupted
        let (before, after) = if stopping {
            ("Stopping “", "”…")
        } else if status.isWaiting {
            ("Waiting to \(verb == .expand ? "expand" : "extract") “", "”…")
        } else if status.isFinishing {
            ("Finishing “", "”…")
        } else {
            ("\(verb.present) “", "”")
        }
        let room = columns - 1 - TerminalText.columns(of: before) - TerminalText.columns(of: after)
        let title = before + TerminalText.cutInMiddle(name, to: max(1, room)) + after
        let width = max(10, min(40, columns / 4))
        let percent = status.barFraction.map { "\(Int($0 * 100))%" } ?? ""
        var line = bar(status.isFinishing ? 1 : status.fraction ?? 0, width: width) + " " + String(repeating: " ", count: max(0, 4 - percent.count)) + percent
        if let caption = caption(status, rate: stopping ? nil : rate) { line += "  " + caption }
        return [title, line]
    }

    /// Items written; how fast (bytes written to disk per second, as the app's `Throughput`), while entries are being
    /// written; and the space APFS compression saved so far, when it has (the app's `SpaceSaving`). `nil` until anything
    /// is counted. The rate shows from the first bytes: an archive of one large file finishes no entry until its end.
    package static func caption(_ status: ExpansionProgress, rate: Double?) -> String? {
        guard status.entries > 0 || status.bytes > 0 else { return nil }
        var parts = status.entries > 0 ? [items(status.entries)] : []
        if status.showsRate, let rate = rate.flatMap(rateText) { parts.append(rate) }
        if let saving = saving(status) { parts.append(saving) }
        return parts.isEmpty ? nil : parts.joined(separator: " — ")
    }

    /// What a finished archive's note adds: ` — 167,552 items — 1.2 GB/s — 6.5 GB saved (61%, LZFSE) — 8.4 s`, the
    /// rate the bytes over its own time; ` (after 10.1 s waiting)` when it waited for others to make room.
    package static func summary(_ reading: ExtractionProgress.Reading, seconds: Double, waited: Double = 0) -> String {
        let status = ExpansionProgress(reading)
        var parts = [items(status.entries)]
        // Over half a second at least: a rate of a few milliseconds says nothing.
        if seconds >= 0.5, let rate = rateText(Double(status.bytes) / seconds) { parts.append(rate) }
        if let saving = saving(status) { parts.append(saving) }
        let time = seconds.formatted(.number.precision(.fractionLength(1))) + " s"
        let wait = waited >= 0.05 ? " (after " + waited.formatted(.number.precision(.fractionLength(1))) + " s waiting)" : ""
        parts.append(time + wait)
        return " — " + parts.joined(separator: " — ")
    }

    /// "1 item", "1,234 items".
    private static func items(_ count: Int) -> String {
        count == 1 ? "1 item" : "\(count.formatted()) items"
    }

    /// `312.4 MB/s`: a second's bytes as the Finder writes a size (Foundation's `.file` byte count), as the app's row.
    private static func rateText(_ bytesPerSecond: Double) -> String? {
        guard bytesPerSecond >= 1, let bytes = Int64(exactly: bytesPerSecond.rounded()) else { return nil }
        return bytes.formatted(.byteCount(style: .file)) + "/s"
    }

    /// `6.5 GB saved (61%, LZFSE)`, as the app's row.
    private static func saving(_ status: ExpansionProgress) -> String? {
        guard let saved = status.savedBytes, let fraction = status.savedFraction else { return nil }
        let percent = fraction.formatted(.percent.precision(.fractionLength(0)))
        return "\(Int64(saved).formatted(.byteCount(style: .file))) saved (\(percent), \(status.codecNames.formatted(.list(type: .and))))"
    }

    /// A bar `width` columns wide, filled to `fraction` in eighths of a column.
    package static func bar(_ fraction: Double, width: Int) -> String {
        let eighths = Int((min(1, max(0, fraction)) * Double(width * 8)).rounded(.down))
        let full = eighths / 8
        let partial = eighths % 8
        let parts = ["", "▏", "▎", "▍", "▌", "▋", "▊", "▉"]
        let filled = String(repeating: "█", count: full) + parts[partial]
        return filled + String(repeating: "░", count: width - full - (partial > 0 ? 1 : 0))
    }
}
