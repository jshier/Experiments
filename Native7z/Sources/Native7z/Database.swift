public import Bytes
internal import Disk

/// One coder of a folder: its method, properties, and packed-side inputs (7-Zip calls them the coder's streams; every
/// coder 7-Zip reads has one output).
struct Coder: Sendable, Hashable {
    /// The method ID, its bytes big-endian (`0x030101` is LZMA).
    var method: UInt64
    /// The properties' range in ``Database/properties``.
    var properties: Range<Int>
    /// How many inputs it takes (BCJ2 four, the others one).
    var inputCount: Int
    /// Its first input's index among the folder's inputs (the folder numbers them coder by coder).
    var firstInput: Int

    /// The methods this reader decodes, and the names 7-Zip gives every method it has.
    enum Method {
        static let copy: UInt64 = 0x00
        static let delta: UInt64 = 0x03
        static let x86: UInt64 = 0x0303_0103
        static let bcj2: UInt64 = 0x0303_011B
        static let ppc: UInt64 = 0x0303_0205
        static let ia64: UInt64 = 0x0303_0401
        static let arm: UInt64 = 0x0303_0501
        static let armThumb: UInt64 = 0x0303_0701
        static let sparc: UInt64 = 0x0303_0805
        static let arm64: UInt64 = 0x0A
        static let riscv: UInt64 = 0x0B
        static let swap2: UInt64 = 0x02_0302
        static let swap4: UInt64 = 0x02_0304
        static let lzma: UInt64 = 0x03_0101
        static let lzma2: UInt64 = 0x21
        static let ppmd: UInt64 = 0x03_0401
        static let deflate: UInt64 = 0x04_0108
        static let deflate64: UInt64 = 0x04_0109
        static let bzip2: UInt64 = 0x04_0202
        static let aes: UInt64 = 0x06F1_0701
        // 7-Zip-zstd's.
        static let zstandard: UInt64 = 0x04F7_1101
        static let brotli: UInt64 = 0x04F7_1102
        static let lz4: UInt64 = 0x04F7_1104
    }

    /// 7-Zip's name for `method`, for errors (`nil` for an ID it doesn't name).
    static func name(of method: UInt64) -> String? {
        switch method {
        case Method.copy: "Copy"
        case Method.delta: "Delta"
        case Method.x86: "BCJ"
        case Method.bcj2: "BCJ2"
        case Method.ppc: "PPC"
        case Method.ia64: "IA64"
        case Method.arm: "ARM"
        case Method.armThumb: "ARMT"
        case Method.sparc: "SPARC"
        case Method.arm64: "ARM64"
        case Method.riscv: "RISCV"
        case Method.swap2: "Swap2"
        case Method.swap4: "Swap4"
        case Method.lzma: "LZMA"
        case Method.lzma2: "LZMA2"
        case Method.ppmd: "PPMD"
        case Method.deflate: "Deflate"
        case Method.deflate64: "Deflate64"
        case Method.bzip2: "BZip2"
        case Method.aes: "7zAES"
        case 0x06F0_0181: "AES256CBC"
        case 0x04_0301: "Rar1"
        case 0x04_0302: "Rar2"
        case 0x04_0303: "Rar3"
        case 0x04_0305: "Rar5"
        case Method.zstandard: "ZSTD"
        case Method.brotli: "Brotli"
        case Method.lz4: "LZ4"
        case 0x04F7_1105: "LZ5"
        case 0x04F7_1106: "Lizard"
        case 0x04F7_1201: "Fast LZMA2"
        default: nil
        }
    }
}

/// A folder: a graph of coders whose packed inputs come from the archive and whose one unbound output is the folder's
/// data (its files, end to end).
struct Folder: Sendable, Hashable {
    /// Its coders' range in ``Database/coders``.
    var coders: Range<Int>
    /// For each of its inputs (the folder's numbering), the coder (folder-relative) whose output feeds it, or -1 for a
    /// packed stream.
    var inputSources: Range<Int>
    /// For each packed stream of the folder, in pack order, the input it feeds (folder-relative): a range of
    /// ``Database/packedInputs``.
    var packedInputs: Range<Int>
    /// Its first pack stream's index in ``Database/packOffsets``.
    var firstPackStream: Int
    /// Each coder's output size: a range of ``Database/unpackSizes``.
    var unpackSizes: Range<Int>
    /// The coder whose output is the folder's data (folder-relative).
    var mainCoder: Int
    /// The CRC-32 of the folder's data, if recorded.
    var crc: UInt32?
    /// Its substreams' (files') range in ``Database/substreamSizes``.
    var substreams: Range<Int>
    /// Whether a coder decrypts (7zAES).
    var isEncrypted: Bool
}

/// Everything a 7z header says, in flat arrays (one allocation per kind, not per folder or file).
struct Database: Sendable {
    var coders: [Coder] = []
    var properties: [UInt8] = []
    var inputSources: [Int32] = []
    var packedInputs: [Int32] = []
    /// Each pack stream's absolute offset in the file, and one more: the end of the last.
    var packOffsets: [Int] = []
    var unpackSizes: [Int] = []
    var folders: [Folder] = []
    var substreamSizes: [Int] = []
    var substreamCRCs: [UInt32?] = []
}

extension Folder {
    /// The size of the folder's data (its main coder's output).
    func unpackSize(in database: Database) -> Int {
        database.unpackSizes[unpackSizes.lowerBound + mainCoder]
    }
}

/// A file, directory, or symbolic link in a 7z archive.
public struct SevenZipEntry: Sendable, Hashable {
    /// What an entry is.
    public enum Kind: Sendable, Hashable {
        case file
        case directory
        /// A symbolic link (7-Zip's Unix extension: `7zz a -snl`); its data is the target.
        case symbolicLink
    }

    /// The entry's position in the archive's list.
    public let index: Int
    /// The name as stored: components separated by `/` (a `\` is part of a name, as 7-Zip on macOS reads it), no
    /// trailing `/`.
    public let path: String
    public let kind: Kind
    /// The data's size: a file's contents, a link's target. 0 for directories.
    public let size: UInt64
    /// The CRC-32 of the data, if recorded.
    public let crc: UInt32?
    public let modificationTime: Timestamp?
    public let creationTime: Timestamp?
    public let accessTime: Timestamp?
    /// The attribute word as stored: Windows' attributes in the low 16 bits, and with bit 15 (7-Zip's Unix extension)
    /// the `st_mode` in the high 16.
    public let attributes: UInt32?
    /// Whether the entry's data is encrypted (its folder has a 7zAES coder).
    public let isEncrypted: Bool
    /// An "anti" item (a deletion marker in an update archive): never extracted.
    public let isAnti: Bool

    /// The entry's folder, or -1 (no data).
    let folder: Int
    /// Where its data starts in the folder's.
    let folderOffset: Int
    /// Its substream (index in ``Database/substreamSizes``), or -1.
    let substream: Int

    /// The Unix permissions (`st_mode`'s low 12 bits) when the attributes carry 7-Zip's Unix extension.
    public var mode: UInt16? {
        guard let attributes, attributes & 0x8000 != 0 else { return nil }
        return UnixMode.permissionBits(attributes >> 16)
    }

    /// The file type and permissions (`st_mode`) when the attributes carry 7-Zip's Unix extension.
    public var unixMode: UInt32? {
        guard let attributes, attributes & 0x8000 != 0 else { return nil }
        return attributes >> 16
    }

    /// Whether the entry has data to decode (a file with contents, or a link).
    var hasData: Bool { folder >= 0 }
}
