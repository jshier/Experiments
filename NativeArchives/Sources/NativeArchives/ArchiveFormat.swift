import Bytes
import BytesCompression
package import Disk
import Native7z
import NativeAEA
import NativeCab
import NativeLha
public import NativeMacEncodings
import NativeRar
import NativeStuffIt
import NativeTNEF
import NativeZip

/// The archive formats `NativeArchives` reads, recognized by their first bytes (then by extension): which reader opens
/// a file. (Moved from NativeAEA's `ArchiveKind`, 2026-11-27.)
public enum ArchiveFormat: Sendable, Hashable, CustomStringConvertible {
    /// `.zip` (NativeZip): a local file header, an empty archive's end record, or a spanned archive's marker (`PK` and
    /// 3 4, 5 6, or 7 8); one after a program or a script (`.exe`, `.pyz`, `.jar`), by its end record.
    case zip
    /// `.aea` (NativeAEA's `AEAArchive`, `AEA1`).
    case appleEncryptedArchive
    /// `.aar`, `.yaa`, plain (`AA01`, `YAA1`) or `pbz`-compressed (NativeAEA's `AppleArchiveFile`).
    case appleArchive
    /// `.xip` (NativeAEA's `XIPArchive`: a XAR archive, `xar!`, named `.xip`).
    case xip
    /// A XAR archive that isn't a `.xip` or a package (NativeAEA's `XARArchive`).
    case xar
    /// An installer package (NativeAEA's `InstallerPackage`: a XAR archive named `.pkg` or `.mpkg`), extracted with its payloads and
    /// scripts as folders, as `pkgutil --expand-full` gives it. Never installed. One that's a folder isn't read.
    case installerPackage
    /// A single compressed file (NativeAEA's `CompressedFile`): gzip, bzip2, xz, or Zstandard by their magic; `.lzma`
    /// and `.br` (which have none) and the others by extension.
    case compressedFile
    /// A tar archive (v7, ustar, pax, GNU), by its first header (NativeAEA's `StreamArchive`). Compressed ones are found
    /// inside a ``compressedFile`` when it's opened.
    case tar
    /// A cpio archive (odc, newc, crc), by its magic (NativeAEA's `StreamArchive`); `.cpgz` is a ``compressedFile``.
    case cpio
    /// A classic Mac encoding (NativeMacEncodings' `MacEncodedFile`): MacBinary, BinHex, uuencode or `begin-base64`,
    /// AppleSingle, AppleDouble.
    case macEncoded(MacEncodingFormat)
    /// 7z (Native7z's `SevenZipArchive`): `7z` 0xBC 0xAF 0x27 0x1C, and self-extractors for Windows, Linux, and the Mac.
    case sevenZip
    /// RAR (NativeRar's `RarArchive`): RAR5 (`Rar!` 0x1A 0x07 0x01 0x00), any volume of a set; RAR 1.5–4.x's and 1.4's
    /// signatures too, recognized and not read.
    case rar
    /// A split file's parts (`NAME.EXT.001`, …) that make a file of no format above: read as that file.
    case splitFile
    /// StuffIt (NativeStuffIt's `StuffItArchive`): the classic container (`SIT!`, the Installer's `ST??`, with `rLau` at
    /// 10), StuffIt 5 (`StuffIt (c)1997-`), StuffIt X (`StuffIt!`), Compact Pro's archives, and Windows self-extractors (`.exe`) holding one.
    case stuffIt
    /// A Debian package (NativeAEA's `DebianPackage`): an `ar` archive whose first member is `debian-binary`.
    case debianPackage
    /// An RPM package (NativeAEA's `StreamArchive`): its lead's magic.
    case rpm
    /// `ar` (`.a`, `.ar`; NativeAEA's `StreamArchive`): `!<arch>`, and thin archives (`!<thin>`), which aren't read.
    case ar
    /// LHA (NativeLha's `LhaArchive`): `.lzh`, `.lha`, LArc's `.lzs`, a method's name at 2 (`-lh5-`) in a header whose sum
    /// checks, and Windows self-extractors (`.exe`) holding one.
    case lha
    /// Microsoft cabinets (NativeCab's `CabinetArchive`): `MSCF`, any cabinet of a set, and Windows programs (`.exe`) holding one.
    case cabinet
    /// TNEF (NativeTNEF's `TNEFArchive`): Outlook's `winmail.dat`, its signature whatever its name.
    case tnef

    /// The bytes ``init(magic:pathExtension:)`` looks at: a file's first 512 (a tar header).
    package static let magicCount = 512

    /// A compression's own extensions (lowercased): what follows `.tar` or `.cpio` in a compound name (`site.tar.lz`), or
    /// ends any single compressed file's.
    static let compressionExtensions: Set<String> = ["gz", "gzip", "bz2", "bz", "xz", "zst", "lzma", "z", "lz4", "lzfse", "br", "lz"]

    /// A compressed tar's short forms, one extension for two (`site.tgz`): they decode to a `.tar`.
    static let compressedTarExtensions: Set<String> = ["tgz", "taz", "tbz", "tbz2", "tb2", "tz2", "txz", "tzst", "tz", "tlz"]

    /// Single compressed files' extensions: a compression's, a compressed tar's short form, and `.cpgz` (a compressed
    /// cpio). The one table names and detection read (``Archive/decompressedName(for:)``, `ArchiveExpansion.folderName`).
    static let compressedExtensions = compressionExtensions.union(compressedTarExtensions).union(["cpgz"])

    public var description: String {
        switch self {
        case .zip: "ZIP"
        case .appleEncryptedArchive: "Apple Encrypted Archive"
        case .appleArchive: "Apple Archive"
        case .xip: "XIP"
        case .xar: "XAR"
        case .installerPackage: "installer package"
        case .compressedFile: "compressed file"
        case .tar: "tar"
        case .cpio: "cpio"
        case let .macEncoded(format): format.description
        case .sevenZip: "7z"
        case .rar: "RAR"
        case .stuffIt: "StuffIt"
        case .debianPackage: "Debian package"
        case .rpm: "RPM package"
        case .ar: "ar archive"
        case .lha: "LHA"
        case .cabinet: "cabinet"
        case .tnef: "TNEF"
        case .splitFile: "split file"
        }
    }

    /// The format of a file whose first bytes are `bytes` (``magicCount`` of them, or the whole file if it's
    /// shorter), named with `pathExtension` (lowercased or not): its bytes decide, its extension only where they don't
    /// (a `xar!` file is a `.xip` only when named one) or say nothing.
    ///
    /// - Parameter fileSize: The whole file's size, when `bytes` are its first ``MacEncodingFormat/detectionByteCount``
    ///   (or all of it): the Mac encodings are recognized only then, after every archive and compressed format.
    package init?(magic bytes: RawSpan, pathExtension: String?, fileSize: Int? = nil) {
        let head = [UInt8](copying: bytes.extracting(0..<min(Self.magicCount, bytes.byteCount)))
        let ext = pathExtension?.lowercased()
        func starts(_ prefix: String) -> Bool { head.starts(with: prefix.utf8) }
        // A tar header with its checksum first: its first member's name can spell another format's magic (`bvx2…`,
        // `BZh9…`, `PK…`), and a header that sums right is no accident.
        if Tar.startsAnArchive(head.span.bytes) {
            self = .tar
        } else if starts("!<arch>\n") {
            self = head.dropFirst(8).starts(with: "debian-binary".utf8) ? .debianPackage : .ar
        } else if starts("!<thin>\n") {
            self = .ar
        } else if head.starts(with: [0xED, 0xAB, 0xEE, 0xDB]) {
            self = .rpm
        } else if starts("PK\u{3}\u{4}") || starts("PK\u{5}\u{6}") || starts("PK\u{7}\u{8}") {
            self = .zip
        } else if AEAArchive.hasMagic(bytes) {
            self = .appleEncryptedArchive
        } else if XAR.hasMagic(bytes) {
            self = switch ext {
            case "xip": .xip
            case "pkg", "mpkg": .installerPackage
            default: .xar
            }
        } else if AppleArchive.hasMagic(bytes) || starts("pbz") {
            self = .appleArchive
        } else if SevenZipArchive.hasMagic(bytes) {
            self = .sevenZip
        } else if RarArchive.hasMagic(bytes) {
            self = .rar
        } else if StuffItArchive.isStuffIt(bytes) {
            self = .stuffIt
        } else if LhaArchive.hasMagic(bytes) {
            self = .lha
        } else if CabinetArchive.hasMagic(bytes) {
            self = .cabinet
        } else if TNEFArchive.hasMagic(bytes) {
            self = .tnef
        } else if let format = DecompressionFormat(detecting: bytes.extracting(0..<min(16, bytes.byteCount))), format.streamsAsAFile {
            self = .compressedFile
        } else if let kind = StreamArchive.kind(of: head) {
            self = kind == .tar ? .tar : .cpio
        } else if let fileSize, let format = MacEncodingFormat(detecting: bytes, fileSize: fileSize, pathExtension: pathExtension, holdsArchive: StuffItReading.mayHoldArchive) {
            self = .macEncoded(format)
        } else {
            switch ext {
            case "zip": self = .zip
            case "aea": self = .appleEncryptedArchive
            case "aar", "yaa": self = .appleArchive
            case "xip": self = .xip
            case "pkg", "mpkg": self = .installerPackage
            case "tar": self = .tar
            case "cpio": self = .cpio
            case "7z": self = .sevenZip
            case "rar": self = .rar
            case "sit", "sitx", "sea", "cpt": self = .stuffIt
            case "deb", "udeb": self = .debianPackage
            case "rpm": self = .rpm
            case "a", "ar": self = .ar
            case "lzh", "lha", "lzs", "pma": self = .lha
            case "cab": self = .cabinet
            case let ext? where Self.compressedExtensions.contains(ext): self = .compressedFile
            default: return nil
            }
        }
    }

    /// Whether a file starting with `head` is a program for Linux (ELF) or the Mac (Mach-O, or several in one).
    private static func isUnixProgram(_ head: [UInt8]) -> Bool {
        [[0x7F, 0x45, 0x4C, 0x46], [0xCF, 0xFA, 0xED, 0xFE], [0xCE, 0xFA, 0xED, 0xFE], [0xCA, 0xFE, 0xBA, 0xBE]].contains { head.starts(with: $0) }
    }

    /// Whether the file's last bytes are a ZIP's end record: read, as this is asked of files of any kind and size, and mapping one copies it on a volume where a
    /// mapping could fault (`MappedFile.Source.automatic`).
    private static func mayEndWithAZIP(_ path: FilePath) -> Bool {
        guard let file = try? InputFile(path) else { return false }
        defer { file.close() }
        let count = min(file.count, ZipArchive.maximumEndRecordByteCount)
        guard let tail = try? file.read(at: file.count - count, count: count) else { return false }
        return ZipArchive.isEndRecord(endOf: tail.span.bytes)
    }

    /// The format of the file at `path`.
    ///
    /// - Returns: `nil` if neither its bytes nor its extension says.
    /// - Throws: ``ArchiveError/archiveFile(call:path:code:)`` if the file can't be opened or read.
    package init?(detecting path: FilePath) throws(ArchiveError) {
        if let ext = path.extension?.lowercased(), ext == "pkg" || ext == "mpkg", Self.isFolder(path) {
            throw .unsupported("“\(path.lastComponent?.string ?? path.string)”, an installer package that’s a folder,")
        }
        let head: [UInt8]
        let fileSize: Int
        do throws(DiskError) {
            let file = try InputFile(path)
            defer { file.close() }
            // Enough for the Mac encodings' detection (BinHex's banner can come after a mail's headers).
            head = try file.read(at: 0, count: min(max(Self.magicCount, MacEncodingFormat.detectionByteCount), file.count))
            fileSize = file.count
        } catch {
            // The call and `errno`, with the archive's own path (a message names the file, not Disk's path).
            if case let .system(call, _, code) = error { throw .archiveFile(call: call, path: path, code: code.rawValue) }
            throw .disk(error)
        }
        let ext = path.extension?.lowercased()
        let isWindowsProgram = head.starts(with: [0x4D, 0x5A])
        // A program for Linux or the Mac, or a file named `.sfx`, is an archive only as 7z's, RAR's, or ZIP's self-extractor.
        if Self.isUnixProgram(head) || (ext == "sfx" && !isWindowsProgram) {
            guard let file = try? MappedFile(path: path) else { return nil }
            if SevenZipArchive.isSelfExtractor(file.bytes) {
                self = .sevenZip
            } else if RarArchive.isSelfExtractor(file.bytes) {
                self = .rar
            } else if ZipArchive.isAppended(to: file) {
                self = .zip
            } else {
                return nil
            }
            return
        }
        // A Windows program named `.exe` or `.sfx` is an archive only as a self-extractor: StuffIt's, its archive after the program, one with
        // a cabinet, in its resources or after it (found from the section table, so the whole file is mapped), a 7z, a RAR, or a ZIP
        // archive after the program, or LHA's, last since it searches for bytes.
        if isWindowsProgram, ext == "exe" || ext == "sfx" {
            guard let file = try? MappedFile(path: path) else { return nil }
            if StuffItArchive.isSelfExtractor(file.bytes) {
                self = .stuffIt
            } else if CabinetArchive.isSelfExtractor(file.bytes) {
                self = .cabinet
            } else if SevenZipArchive.isSelfExtractor(file.bytes) {
                self = .sevenZip
            } else if RarArchive.isSelfExtractor(file.bytes) {
                self = .rar
            } else if ZipArchive.isSelfExtractor(file) {
                self = .zip
            } else if LhaArchive.isSelfExtractor(file.bytes) {
                self = .lha
            } else {
                return nil
            }
            return
        }
        // Compact Pro's only signature is a first byte of 1: its directory, at the file's end, says so by its CRC.
        if StuffItArchive.mayBeCompactPro(head.span.bytes, size: fileSize), let file = try? MappedFile(path: path), StuffItArchive.isCompactPro(file.bytes) {
            self = .stuffIt
            return
        }
        if let format = ArchiveFormat(magic: head.span.bytes, pathExtension: path.extension, fileSize: fileSize) {
            self = format
        } else if let name = path.lastComponent, ZipArchive.lastVolumeNames(ofFileNamed: name.string) != nil {
            // A split ZIP's middle files start anywhere in it (its first, and RAR's `NAME.z05`, have a signature).
            self = .zip
        } else if fileSize > 0, Self.mayEndWithAZIP(path), let file = try? MappedFile(path: path), ZipArchive.isAppended(to: file) {
            // Whatever its name: a ZIP is found from its end, so a script or anything else may come before it.
            // (Nothing without a size is opened again: a pipe's second opening waits for another writer.)
            self = .zip
        } else {
            return nil
        }
    }
}

extension DecompressionFormat {
    /// Whether a file of this format is a single compressed file NativeAEA's `CompressedFile` decodes (the formats that
    /// stream; Apple's whole-buffer ones aren't yet).
    var streamsAsAFile: Bool {
        switch self {
        case .deflate(.gzip), .bzip2, .xz, .zstd, .lzw, .lz4Frame, .lzfse, .lz4(framed: true), .lzip: true
        default: false
        }
    }
}
