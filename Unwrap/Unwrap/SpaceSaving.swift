import Disk
import Foundation

/// How much space APFS compression is saving an expansion, as its row shows it: `6.5 GB saved (61%, LZBITMAP)`.
///
/// From Disk's `ExtractionProgress`: the files finished so far at their own sizes (`finishedBytes`) against the same
/// files as stored (`storedBytes`: a plain file's size, a compressed one's `decmpfs` attribute and resource fork), and
/// the codecs of those stored compressed (`codecs`). The bytes stored aren't allocation blocks: a file's last block's
/// slack and the attributes kept in its inode aren't counted, so the Finder's figure for the result can differ.
public enum SpaceSaving {
    /// The saving, `nil` when nothing finished is stored compressed (ZIP, 7z, `--disk-compression none`) or nothing is
    /// saved: the bytes saved (Foundation's `.file` byte count, the Finder's units), the percent of the finished bytes,
    /// and the codecs by name.
    public static func label(finishedBytes: Int, storedBytes: Int, codecs: Set<DiskCodec>, locale: Locale = .current) -> LocalizedStringResource? {
        let saved = finishedBytes - storedBytes
        guard !codecs.isEmpty, finishedBytes > 0, saved > 0 else { return nil }
        let amount = Int64(saved).formatted(.byteCount(style: .file).locale(locale))
        let percent = (Double(saved) / Double(finishedBytes)).formatted(.percent.precision(.fractionLength(0)).locale(locale))
        let names = codecs.map(name).sorted().formatted(.list(type: .and).locale(locale))
        return LocalizedStringResource(
            "\(amount) saved (\(percent), \(names))", locale: locale,
            comment: "Row caption: the space APFS compression saved (such as “6.5 GB”), the percent of the files' size, and the compression method (such as “LZFSE”)."
        )
    }

    /// A codec's name as people know it.
    static func name(_ codec: DiskCodec) -> String {
        switch codec {
        case .lzbitmap: "LZBITMAP"
        case .lzfse: "LZFSE"
        case .lzvn: "LZVN"
        case .zlib: "zlib"
        }
    }
}
