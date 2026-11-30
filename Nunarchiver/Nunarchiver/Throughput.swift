import Foundation

/// How fast an expansion is writing, as its row shows it: **bytes of file contents written to disk per second**.
///
/// The bytes are the extraction's polled counter (`ExtractionProgress.bytes`): each file's own bytes as its writer
/// finishes writing them, before any APFS compression, so a compressed archive reads faster than the archive file is
/// consumed, and a `.xip`'s LZVN-stored files count at full size. Entries without contents (directories, links, a
/// `.xip`'s hard links) add nothing: the rate falls to zero while they're made.
///
/// The arithmetic is Disk's `ExtractionProgress.Rate`: one sample per tick of ``Archiver/pollInterval``, averaged over
/// its window (8 ticks, 2 s: long enough to smooth the writers' bursts, short enough to follow a change).
public enum Throughput {
    /// The rate as the row shows it, `1.25 GB/s` or `312.4 MB/s`: the bytes of one second as Foundation formats a
    /// file's size (`ByteCountFormatStyle`'s `.file` style: the Finder's decimal units, the unit and digits chosen and
    /// written for `locale`), then "per second" from a localizable format. Foundation has no format style for a data
    /// rate (checked against the macOS 27 SDK's documentation: `Measurement` has no information-per-time dimension).
    /// `nil` for nothing written in the window (under a byte a second), or a rate that isn't a number.
    public static func label(bytesPerSecond: Double, locale: Locale = .current) -> LocalizedStringResource? {
        guard bytesPerSecond >= 1, let bytes = Int64(exactly: bytesPerSecond.rounded()) else { return nil }
        let amount = bytes.formatted(.byteCount(style: .file).locale(locale))
        return LocalizedStringResource(
            "\(amount)/s", locale: locale, comment: "A rate: an amount of data (such as “312 MB”) written per second."
        )
    }
}
