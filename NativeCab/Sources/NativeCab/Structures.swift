import Bytes
import BytesMacros

// The cabinet format's fixed records ("Microsoft Cabinet File Format", Cabinet SDK), little-endian. Each is followed by what its
// flags and the header's reserved sizes say.

/// CFHEADER's fixed part.
@BinaryRecord(.littleEndian)
struct CabinetHeader {
    @Magic(ascii: "MSCF") var signature: Magic
    var reserved1: Padding<4>
    /// The cabinet's size. Little relies on it: what's there is read, whatever it says.
    @Field(Byte4.self) var cabinetSize: Int
    var reserved2: Padding<4>
    @Field(Byte4.self) var filesOffset: Int
    var reserved3: Padding<4>
    @Field(Byte.self) var minorVersion: UInt8
    @Field(Byte.self) var majorVersion: UInt8
    @Field(Byte2.self) var folderCount: Int
    @Field(Byte2.self) var fileCount: Int
    @Field(Byte2.self) var flags: Int
    @Field(Byte2.self) var setID: UInt16
    @Field(Byte2.self) var number: Int

    /// `flags`: names of the previous and next cabinets, and sizes of reserved areas, follow.
    static let hasPrevious = 1, hasNext = 2, hasReserves = 4
}

/// Where a signed cabinet's signature is, at the start of its header's reserved area.
@BinaryRecord(.littleEndian)
struct SignaturePlace {
    var unknown: Padding<4>
    @Field(Byte4.self) var offset: Int
    @Field(Byte4.self) var size: Int
}

/// The reserved areas' sizes: the header's, each folder's, and each data block's.
@BinaryRecord(.littleEndian)
struct ReservedSizes {
    @Field(Byte2.self) var header: Int
    @Field(Byte.self) var folder: Int
    @Field(Byte.self) var data: Int
}

/// CFFOLDER.
@BinaryRecord(.littleEndian)
struct FolderRecord {
    @Field(Byte4.self) var dataOffset: Int
    @Field(Byte2.self) var blockCount: Int
    @Field(Byte2.self) var typeCompress: UInt16
}

/// CFFILE, before its name.
@BinaryRecord(.littleEndian)
struct FileRecord {
    @Field(Byte4.self) var size: UInt32
    @Field(Byte4.self) var folderOffset: UInt32
    @Field(Byte2.self) var folder: Int
    @Field(Byte2.self) var date: UInt16
    @Field(Byte2.self) var time: UInt16
    @Field(Byte2.self) var attributes: UInt16

    /// `folder`: the cabinet's first folder, begun in the previous one; its last, going on in the next; or both.
    static let continuedFromPrevious = 0xFFFD, continuedToNext = 0xFFFE, continuedBoth = 0xFFFF
}

/// CFDATA, before its reserved area and bytes.
@BinaryRecord(.littleEndian)
struct DataRecord {
    @Field(Byte4.self) var checksum: UInt32
    @Field(Byte2.self) var packedCount: Int
    /// 0: the block goes on in the next cabinet.
    @Field(Byte2.self) var count: Int
}

/// Data blocks' checksum (the SDK's `CSUMCompute`): the XOR of their little-endian 32-bit words.
package enum CabinetChecksum {
    /// The checksum of `bytes`: 64 at a time, then a word at a time, then the last 1–3 bytes, the first of them highest.
    package static func checksum(_ bytes: RawSpan) -> UInt32 {
        bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return 0 }
            return unsafe words(base, count: buffer.count)
        }
    }

    @unsafe @inline(never)
    private static func words(_ base: UnsafeRawPointer, count: Int) -> UInt32 {
        // Unsafe: loads. Safe: each ends at or before `count`.
        var one = SIMD4<UInt32>.zero, two = one, three = one, four = one
        var at = 0
        while at &+ 64 <= count {
            one ^= unsafe base.loadUnaligned(fromByteOffset: at, as: SIMD4<UInt32>.self)
            two ^= unsafe base.loadUnaligned(fromByteOffset: at &+ 16, as: SIMD4<UInt32>.self)
            three ^= unsafe base.loadUnaligned(fromByteOffset: at &+ 32, as: SIMD4<UInt32>.self)
            four ^= unsafe base.loadUnaligned(fromByteOffset: at &+ 48, as: SIMD4<UInt32>.self)
            at &+= 64
        }
        let all = (one ^ two) ^ (three ^ four)
        var sum = UInt32(littleEndian: all[0] ^ all[1] ^ all[2] ^ all[3])
        while at &+ 4 <= count {
            sum ^= UInt32(littleEndian: unsafe base.loadUnaligned(fromByteOffset: at, as: UInt32.self))
            at &+= 4
        }
        var rest: UInt32 = 0
        while at < count {
            rest = rest &<< 8 | UInt32(unsafe base.load(fromByteOffset: at, as: UInt8.self))
            at &+= 1
        }
        return sum ^ rest
    }

    /// Whether a block's checksum is right: 0 is none.
    ///
    /// Writers disagree on whether it covers the block's reserved area (7-Zip and libarchive check that it does, cabextract that
    /// it doesn't), so either is right.
    ///
    /// - Parameter header: The block's sizes and reserved area: its header after the checksum.
    static func matches(_ checksum: UInt32, header: RawSpan, packed: RawSpan) -> Bool {
        guard checksum != 0 else { return true }
        let data = Self.checksum(packed)
        return checksum == data ^ Self.checksum(header) || header.byteCount > 4 && checksum == data ^ Self.checksum(header.extracting(first: 4))
    }
}
