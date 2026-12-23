public import Bytes
import BytesCompression
public import Disk

/// A StuffIt fork's compression method: the low four bits of a classic entry header's method byte (StuffIt 5 uses the
/// same numbers), or a StuffIt X stream's (its own numbering: ``number`` is the container's).
public enum StuffItMethod: Sendable, Hashable, CustomStringConvertible {
    /// 0: stored.
    case stored
    /// 1: run-length encoding (0x90 escapes).
    case rle90
    /// 2: LZW, as `compress` without its header.
    case compress
    /// 3: Huffman codes over bytes.
    case huffman
    /// 5: LZAH (LZSS with adaptive Huffman codes).
    case lzah
    /// 6: fixed Huffman codes.
    case fixedHuffman
    /// 8: Miller–Wegman.
    case mw
    /// 13: LZ77 with Huffman codes, the classic archives' default.
    case lzHuffman
    /// 14: the Installer's.
    case installer
    /// 15: Arsenic (BWT with arithmetic coding).
    case arsenic
    /// StuffIt X 0: Brimstone (PPMd variant G).
    case brimstone
    /// StuffIt X 1: Cyanide (BWT with a range coder).
    case cyanide
    /// StuffIt X 2: Darkhorse (LZ77 with a range coder).
    case darkhorse
    /// StuffIt X 3: Deflate with a wider distance count.
    case deflateX
    /// StuffIt X 4: Blend (a choice of the others per block).
    case blend
    /// StuffIt X 5: stored, obscured by RC4 with a one-byte key.
    case obscured
    /// StuffIt X 6: Iron (BWT with a range coder).
    case iron
    /// StuffIt X with no compression.
    case storedX
    /// Compact Pro: LZ77 with Huffman codes, then runs.
    case compactPro
    /// Compact Pro: runs alone.
    case compactProRuns
    /// Another classic or StuffIt 5 number.
    case other(UInt8)
    /// Another StuffIt X number.
    case otherX(Int64)
    /// A StuffIt X stream's preprocessing (its algorithm 3: 0 English, 1 Biff, 2 x86, 3 PEFF, 4 M68k, 5 Sparc, 6 TIFF,
    /// 7 WAV, 8 WRT), undone after its compression: the filter a refused stream needs, none of which has a decoder here.
    case preprocessing(Int64)

    /// The method a StuffIt X stream's compression algorithm names (-1: none).
    init(stuffItX value: Int64) {
        self = switch value {
        case -1: .storedX
        case 0: .brimstone
        case 1: .cyanide
        case 2: .darkhorse
        case 3: .deflateX
        case 4: .blend
        case 5: .obscured
        case 6: .iron
        default: .otherX(value)
        }
    }

    /// The method a classic method byte names (its low four bits).
    init(classic byte: UInt8) {
        self = switch byte & 0x0F {
        case 0: .stored
        case 1: .rle90
        case 2: .compress
        case 3: .huffman
        case 5: .lzah
        case 6: .fixedHuffman
        case 8: .mw
        case 13: .lzHuffman
        case 14: .installer
        case 15: .arsenic
        case let number: .other(number)
        }
    }

    /// The method's number in its container: classic and StuffIt 5's, or StuffIt X's own (255 for its stored); for Compact
    /// Pro, whether its forks' LZH flag is set.
    public var number: UInt8 {
        switch self {
        case .stored: 0
        case .rle90: 1
        case .compress: 2
        case .huffman: 3
        case .lzah: 5
        case .fixedHuffman: 6
        case .mw: 8
        case .lzHuffman: 13
        case .installer: 14
        case .arsenic: 15
        case let .other(number): number
        case .storedX: 0xFF
        case .compactPro: 1
        case .compactProRuns: 0
        case .brimstone: 0
        case .cyanide: 1
        case .darkhorse: 2
        case .deflateX: 3
        case .blend: 4
        case .obscured: 5
        case .iron: 6
        case let .otherX(value): UInt8(truncatingIfNeeded: value)
        case let .preprocessing(value): UInt8(truncatingIfNeeded: value)
        }
    }

    public var description: String {
        switch self {
        case .stored: "stored"
        case .rle90: "RLE"
        case .compress: "Compress"
        case .huffman: "Huffman"
        case .lzah: "LZAH"
        case .fixedHuffman: "fixed Huffman"
        case .mw: "MW"
        case .lzHuffman: "LZ+Huffman"
        case .installer: "Installer"
        case .arsenic: "Arsenic"
        case let .other(number): "method \(number)"
        case .storedX: "stored"
        case .compactPro: "LZH"
        case .compactProRuns: "RLE"
        case .brimstone: "Brimstone"
        case .cyanide: "Cyanide"
        case .darkhorse: "Darkhorse"
        case .deflateX: "Deflate"
        case .blend: "Blend"
        case .obscured: "obscured"
        case .iron: "Iron"
        case let .otherX(value): "StuffIt X method \(value)"
        case let .preprocessing(value):
            switch value {
            case 0: "English preprocessing"
            case 1: "Biff preprocessing"
            case 2: "x86 preprocessing"
            case 3: "PEFF preprocessing"
            case 4: "M68k preprocessing"
            case 5: "Sparc preprocessing"
            case 6: "TIFF preprocessing"
            case 7: "WAV preprocessing"
            case 8: "WRT preprocessing"
            default: "StuffIt X preprocessing \(value)"
            }
        }
    }
}

extension StuffItFork {
    /// The decoder of a compressed fork outside StuffIt X's streams, or `nil` for a method without one.
    var decompression: DecompressionFormat? {
        switch method {
        case .compactPro: .stuffIt(.compactPro(.lzh), decodedSize: size)
        case .compactProRuns: .stuffIt(.compactPro(.runs), decodedSize: size)
        default: .stuffIt(method: method.number, decodedSize: size)
        }
    }
}

/// What reading a StuffIt archive can throw.
public enum StuffItError: DiskFailing, Sendable, CustomStringConvertible {
    /// The file doesn't start with a StuffIt signature.
    case notAStuffItArchive
    /// A StuffIt format this version doesn't read yet (StuffIt 5, StuffIt X), or one nothing reads (`StuffIt?`).
    case unsupportedFormat(String)
    /// The archive ends inside what's named (a header, a fork).
    case truncated(String)
    /// What's named is damaged: a header whose checksum doesn't match, or values that can't be.
    case invalidHeader(String)
    /// A fork compressed with a method this version can't decode: the method, then the entry's path.
    case unsupportedMethod(StuffItMethod, String)
    /// The entry's fork is encrypted in a way this can't decrypt: StuffIt X's encryption, Compact Pro's, StuffIt 7's keys, or a classic
    /// archive opened without its file's resource fork (whose `MKey` its keys need).
    case encrypted(String)
    /// The entry's fork is encrypted and no password was given.
    case passwordRequired(String)
    /// The password doesn't match the archive's check.
    case incorrectPassword(String)
    /// A fork decoded to bytes whose CRC isn't the one stored: the entry's path and fork, the stored CRC, the computed
    /// one (a fork's CRC-16; a CRC-32 of the stream holding it, StuffIt X's and Arsenic's; or of the file's two forks, Compact Pro's).
    case crcMismatch(String, expected: UInt32, actual: UInt32)
    /// A Compact Pro file's two forks don't match the one CRC-32 they have: the entry's path, the stored CRC, the computed one. Which fork is
    /// damaged can't be told, so neither is given as checked; either can be read without its check.
    case sharedCRCMismatch(String, expected: UInt32, actual: UInt32)
    /// A Compact Pro fork decoded but can't be checked, since its file's other fork, which their one CRC covers too, can't be read.
    case otherForkUnreadable(String)
    /// The Compact Pro entry has bytes in another volume of its set: sets aren't joined.
    case otherVolume(String)
    /// The fork's compressed data is damaged: the decoder's error, then the entry's path and fork.
    case decoding(BytesError, String)
    /// Reading the archive or writing the tree failed.
    case disk(DiskError)
    /// The work was cancelled.
    case cancelled

    public var description: String {
        switch self {
        case .notAStuffItArchive: "Not a StuffIt archive (no StuffIt signature)."
        case let .unsupportedFormat(format): "Unsupported archive format: \(format)."
        case let .truncated(what): "Archive is truncated while reading \(what)."
        case let .invalidHeader(what): "Invalid \(what): the archive is damaged."
        case let .unsupportedMethod(method, path): "Unsupported compression method \(method) for '\(path)'."
        case let .encrypted(path): "'\(path)' is encrypted in a way that isn't supported."
        case let .passwordRequired(path): "'\(path)' is encrypted; a password is required."
        case let .incorrectPassword(path): "The password is incorrect for '\(path)'."
        case let .crcMismatch(path, expected, actual):
            "CRC mismatch for '\(path)': expected \(String(expected, radix: 16)), got \(String(actual, radix: 16))."
        case let .sharedCRCMismatch(path, expected, actual):
            "CRC mismatch for '\(path)': expected \(String(expected, radix: 16)), got \(String(actual, radix: 16)). One checksum covers its data and resource forks, so which is damaged can't be told; either can be read unchecked."
        case let .otherForkUnreadable(path):
            "'\(path)' can't be checked: one checksum covers its data and resource forks, and the other is damaged. It can be read unchecked."
        case let .otherVolume(path): "'\(path)' isn't wholly in this volume of its Compact Pro set, and sets aren't supported."
        case let .decoding(error, path):
            error == .limitExceeded ? "'\(path)' needs more memory to decompress than allowed." : "Corrupt data in '\(path)': \(error)."
        case let .disk(error): error.sentence
        case .cancelled: "Cancelled."
        }
    }
}
