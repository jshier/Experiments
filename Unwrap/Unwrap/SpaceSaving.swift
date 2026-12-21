import Disk
import Foundation
import NativeArchives

/// How much space APFS compression is saving an expansion, as its row shows it: `6.5 GB saved (61%, LZBITMAP)`.
///
/// What's saved, and when it shows, is NativeArchives' `ExpansionProgress` (`savedBytes`, `savedFraction`,
/// `codecNames`), which `unwrap`'s terminal rows read too: the files finished so far at their own sizes against the same
/// files as stored (a plain file's size, a compressed one's `decmpfs` attribute and resource fork). The bytes stored
/// aren't allocation blocks, so the Finder's figure for the result can differ.
public enum SpaceSaving {
    /// The saving, `nil` when nothing finished is stored compressed (ZIP, 7z, `--disk-compression none`) or nothing is
    /// saved: the bytes saved (Foundation's `.file` byte count, the Finder's units), the percent of the finished bytes,
    /// and the codecs by name.
    public static func label(finishedBytes: Int, storedBytes: Int, codecs: Set<DiskCodec>, locale: Locale = .current) -> LocalizedStringResource? {
        let progress = ExpansionProgress(finishedBytes: finishedBytes, storedBytes: storedBytes, codecs: codecs)
        guard let saved = progress.savedBytes, let fraction = progress.savedFraction else { return nil }
        let amount = Int64(saved).formatted(.byteCount(style: .file).locale(locale))
        let percent = fraction.formatted(.percent.precision(.fractionLength(0)).locale(locale))
        let names = progress.codecNames.formatted(.list(type: .and).locale(locale))
        var label = LocalizedStringResource.spaceSaved(amount: amount, percent: percent, codecs: names)
        label.locale = locale
        return label
    }
}
