internal import Bytes
internal import Disk

/// 7z's self-extractors: 7-Zip's modules for Windows (a program, for installers a text block between `;!@Install@!UTF-8!` and
/// `;!@InstallEnd@!`, then the archive) and for Linux and the Mac, a program with the archive after it. Nothing in the program
/// says where the archive is, so it's the first signature header that checks.
enum SelfExtractor {
    /// How far past a Windows program's sections the archive may start: room for an installer's text.
    static let maximumPreamble = 64 << 10
    /// How far into any other program it's looked for (unrar's limit for its own).
    static let maximumProgramSize = 4 << 20

    /// Where the archive in the program `bytes` starts, or `nil`. A signature counts only when the start header after it has the CRC it
    /// says, so a program that merely holds the six bytes (an archiver's own) isn't one.
    static func archiveStart(_ bytes: RawSpan) -> Int? {
        let start: Int, end: Int
        if let program = PortableExecutable(bytes) {
            guard let overlay = program.overlayStart else { return nil }
            start = overlay
            end = min(bytes.byteCount, overlay + maximumPreamble)
        } else {
            start = 0
            end = min(bytes.byteCount, maximumProgramSize)
        }
        var offset = start
        while offset < end, let found = bytes.extracting(offset..<end).firstByteOffset(where: { $0.matching(UInt8(ascii: "7")) }) {
            let place = offset + found
            let rest = bytes.extracting(place...)
            if SignatureHeader.hasMagic(rest), (try? SignatureHeader.parse(rest)) != nil { return place }
            offset = place + 1
        }
        return nil
    }
}

public extension SevenZipArchive {
    /// Whether the program `bytes` is a self-extracting 7z archive, for Windows, Linux, or the Mac: one ``init(path:password:)``
    /// opens as the archive in it.
    static func isSelfExtractor(_ bytes: RawSpan) -> Bool {
        SelfExtractor.archiveStart(bytes) != nil
    }
}
