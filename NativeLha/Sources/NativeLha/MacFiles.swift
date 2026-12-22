import Bytes
import BytesCompression
import Disk
import NativeMacEncodings

/// A Mac file MacLHA packed whole: a MacBinary header, its data fork, and its resource fork, in one entry. Ranges are of
/// the entry's decoded bytes.
struct MacFile: Sendable {
    var data: Range<Int>
    var resource: Range<Int>
    var finderInfo: FinderInfo
    var modified: Timestamp?
    var created: Timestamp?
}

extension MacFile {
    /// The size of what's read to tell: a header's.
    static var headSize: Int { MacBinaryHeader.byteCount }

    /// Whether an entry may be one, before anything of it is decoded: marked as a Mac's, or at level 0, which has no mark,
    /// of a size MacBinary pads to.
    static func isPossible(_ header: RawHeader, kind: LhaEntry.Kind) -> Bool {
        kind == .file && header.size >= headSize && header.size % 128 == 0
            && (header.system == LhaSystem.mac || header.level == 0 && header.system == 0 && !header.method.isPMarc)
    }

    /// The Mac file an entry of `size` bytes named `name` (as stored) and modified at `modified` holds, if `head`, its first
    /// 128 bytes, are its MacBinary header.
    ///
    /// The header must be this entry's: the same name, a date within 14 hours (one is in local time), and forks that add up
    /// to its size (all lhasa's tests). A resource fork is where they say only if that's one place: writers differ in whether
    /// the data fork is padded to 128 bytes before it. Otherwise it's no Mac file here, and is written as it is.
    init?(_ head: RawSpan, size: Int, name: RawSpan, modified: Timestamp?) {
        guard let header = MacBinaryHeader(head), let modified else { return nil }
        // The entry's name may have folders before it.
        let count = header.name.count
        guard name.byteCount >= count, name.extracting((name.byteCount - count)...).bytesEqual(header.name.span.bytes) else { return nil }
        if name.byteCount > count {
            let before = name.byte(at: name.byteCount - count - 1)
            guard before == UInt8(ascii: "\\") || before == UInt8(ascii: "/") || before == 0xFF else { return nil }
        }
        let macEpoch: Int64 = 2_082_844_800
        guard abs(Int64(header.storedModificationTime) - macEpoch - modified.seconds) <= 14 * 3600 else { return nil }
        func padded(_ count: Int) -> Int { (count + 127) & ~127 }
        let contiguous = padded(Self.headSize + header.dataLength + header.resourceLength) == size
        let separate = Self.headSize + padded(header.dataLength) + padded(header.resourceLength) == size
        guard contiguous || separate else { return nil }
        let dataEnd = Self.headSize + header.dataLength
        data = Self.headSize..<dataEnd
        if header.resourceLength == 0 {
            resource = dataEnd..<dataEnd
        } else {
            guard contiguous != separate || header.dataLength % 128 == 0 else { return nil }
            let start = separate ? padded(dataEnd) : dataEnd
            resource = start..<(start + header.resourceLength)
        }
        finderInfo = header.finderInfo
        self.modified = header.modificationTime
        created = header.creationTime
    }
}

/// Reads entries' first bytes while the archive is opened, for ``MacFile``: its decoders are made if one is needed.
struct HeadReader: ~Copyable {
    private var decompressor: Decompressor?
    private var head = InlineArray<128, UInt8>(repeating: 0)

    /// The Mac file `record` holds, if it does. Decoding stops after 128 bytes.
    mutating func macFile(_ record: Record, name: Range<Int>, in bytes: RawSpan) -> MacFile? {
        let packed = bytes.extracting(record.payload)
        let name = bytes.extracting(name)
        if record.method.isStored {
            guard packed.byteCount >= MacFile.headSize else { return nil }
            return MacFile(packed.extracting(..<MacFile.headSize), size: record.size, name: name, modified: record.modified)
        }
        guard let coding = record.coding else { return nil }
        if decompressor == nil { decompressor = Decompressor() }
        do throws(BytesError) {
            try decompressor!.reset(for: .lha(coding, decodedSize: record.size))
            var span = head.mutableSpan
            var bytes = MutableRawSpan(mutating: &span)
            let count: Int = switch coding {
            case .lh5, .lh6, .lh7, .lhx, .lhark:
                // The room is the 128 bytes: decoding stops there.
                try decompressor!.decompress(packed, into: &bytes, historyCount: 0).produced
            case .lh1, .lzs, .lz5:
                // Through the decoder's window, which it fills first.
                try bytes.withUnsafeMutableBytes { buffer throws(BytesError) in
                    // Unsafe: an output span over the array's bytes. Safe: finalized before the closure returns, and not used
                    // after.
                    var output = unsafe OutputRawSpan(buffer: buffer, initializedCount: 0)
                    _ = try decompressor!.decompress(packed, into: &output)
                    return unsafe output.finalize(for: buffer)
                }
            }
            guard count == MacFile.headSize else { return nil }
        } catch {
            return nil // Damaged: its extraction says so.
        }
        return MacFile(head.span.bytes, size: record.size, name: name, modified: record.modified)
    }
}
