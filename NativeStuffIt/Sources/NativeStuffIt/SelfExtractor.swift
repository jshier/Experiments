import Bytes
import Disk

/// StuffIt's Windows self-extractors (`.exe`, StuffIt 6.5 through 2010): a PE program with the archive appended after
/// its last section (the overlay), at its start or after a 32-byte tag (StuffIt 6.5's and StuffIt 7 for Windows'). Mac
/// self-extractors (`.sea`) need nothing of their own: their data fork is the archive.
enum SelfExtractor {
    /// Where the overlay's tag can end: the archive starts at one of these offsets past the last section.
    static let archiveOffsets = [0, 32]

    /// The archive in a Windows self-extractor `bytes`: from where it starts to the file's end, or `nil` if `bytes`
    /// aren't a PE program with a StuffIt archive (one this reads or another) at its overlay.
    static func archiveRange(_ bytes: RawSpan) -> Range<Int>? {
        guard let overlay = PortableExecutable(bytes)?.overlayStart else { return nil }
        for offset in archiveOffsets where overlay + offset < bytes.byteCount {
            let start = overlay + offset
            let head = bytes.extracting(start...)
            if StuffItArchive.hasMagic(head) || StuffItArchive.otherFormat(head) != nil { return start..<bytes.byteCount }
        }
        return nil
    }
}
