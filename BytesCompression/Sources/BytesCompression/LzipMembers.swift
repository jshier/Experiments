package import Bytes

// An lzip file's members located from its end, each trailer's member size leading to the member before (as `plzip`
// finds them), and each member decoded on its own: what decoding a multi-member file in parallel needs
// (BytesCompressionAsync's `ParallelStreamSource`). The walk lands on `LZIP` and version 1 at each member's start and
// reaches the file's start exactly, and each member's LZMA data must end exactly at its trailer; a member that doesn't
// decode on its own has the rest of the file decoded in order from its start (every member before it checked out),
// which is decoding in order's answer: trailing bytes forged as a trailer can walk to a "member" spanning the last
// real one and them (review 2026-12-12). Most files with trailing bytes, or a version 0 member (no member size to walk
// by), aren't located at all: they decode in order.

/// Where one member of an lzip file is, and what it decodes to, from its trailer.
package struct LzipMemberLocation: Sendable, Hashable {
    /// Where its header starts, from the start of the file.
    package var offset: Int
    /// Its bytes, header through trailer: the trailer's member size.
    package var memberSize: Int
    /// What it decodes to: the trailer's data size.
    package var dataSize: Int

    package init(offset: Int, memberSize: Int, dataSize: Int) {
        self.offset = offset
        self.memberSize = memberSize
        self.dataSize = dataSize
    }
}

/// Reads an lzip file's members from its end.
package enum LzipMemberIndex {
    /// The smallest member `lzip` writes (an empty one): header, 10 bytes of LZMA, trailer.
    static var minimumMemberSize: Int { 36 }
    /// The largest member the format allows (lzip's manual: 2 PiB).
    static var maximumMemberSize: Int { 1 << 51 }
    /// What one read takes: a member's header and the trailer of the member before it.
    static var boundarySize: Int { LzipDecoder.trailerSize + LzipDecoder.headerSize }

    /// Every member of the lzip file of `fileSize` bytes, in order; `nil` if the walk doesn't reach the file's start
    /// exactly through valid headers (version 1, a valid dictionary size), a member size is out of range, there are
    /// more than `maximumMembers`, or a read fails: decoding in order then reports what's wrong.
    ///
    /// One read per member: its header and the trailer before it are adjacent.
    ///
    /// - Parameters:
    ///   - maximumMembers: The most members to walk (each a read when the file isn't mapped).
    ///   - read: Reads `count` bytes at an offset of the file into the array (replacing its contents), or returns
    ///     `false` if it can't.
    package static func locate(
        fileSize: Int, maximumMembers: Int, read: (_ offset: Int, _ count: Int, _ into: inout [UInt8]) -> Bool
    ) -> [LzipMemberLocation]? {
        guard fileSize >= minimumMemberSize else { return nil }
        var buffer: [UInt8] = []
        // The last member's trailer.
        guard read(fileSize &- LzipDecoder.trailerSize, LzipDecoder.trailerSize, &buffer), buffer.count == LzipDecoder.trailerSize,
              var sizes = trailerSizes(buffer.span.bytes, at: 0)
        else { return nil }
        var members: [LzipMemberLocation] = []
        var end = fileSize
        while true {
            guard members.count < maximumMembers, sizes.member >= minimumMemberSize, sizes.member <= min(end, maximumMemberSize) else { return nil }
            let start = end &- sizes.member
            // This member's header, and the trailer before it when there's a member before it.
            let before = min(start, LzipDecoder.trailerSize)
            let count = before &+ LzipDecoder.headerSize
            guard read(start &- before, count, &buffer), buffer.count == count, validHeader(buffer.span.bytes, at: before) else { return nil }
            members.append(LzipMemberLocation(offset: start, memberSize: sizes.member, dataSize: sizes.data))
            if start == 0 { break }
            guard before == LzipDecoder.trailerSize, let previous = trailerSizes(buffer.span.bytes, at: 0) else { return nil }
            sizes = previous
            end = start
        }
        members.reverse()
        return members
    }

    /// A trailer's data and member sizes (its CRC is checked when the member decodes), if within `Int`'s quarter.
    static func trailerSizes(_ bytes: RawSpan, at offset: Int) -> (data: Int, member: Int)? {
        var reader = LittleEndianBytesReader(bytes.extracting(offset..<(offset &+ LzipDecoder.trailerSize)))
        guard (try? reader.skip(byteCount: 4)) != nil, let data = try? reader.read(UInt64.self), let member = try? reader.read(UInt64.self),
              data <= UInt64(Int.max / 4), member <= UInt64(Int.max / 4)
        else { return nil }
        return (Int(data), Int(member))
    }

    /// Whether a header at `offset` is one the streaming decoder decodes, of version 1.
    static func validHeader(_ bytes: RawSpan, at offset: Int) -> Bool {
        var reader = LittleEndianBytesReader(bytes.extracting(offset..<(offset &+ LzipDecoder.headerSize)))
        guard let magic = try? reader.read(UInt32.self), magic == LzipDecoder.magic, let version = try? reader.read(UInt8.self), version == 1,
              let coded = try? reader.read(UInt8.self)
        else { return false }
        return LzipDecoder.dictionarySize(coded) != nil
    }
}

package extension LZMA2Decoder {
    /// Decodes one lzip member on its own, as ``LzipMemberIndex/locate(fileSize:maximumMembers:read:)`` located it:
    /// its header, its LZMA data straight into `output` (ending with its end marker exactly where its trailer starts),
    /// and its trailer's CRC-32 and sizes.
    ///
    /// - Parameters:
    ///   - member: The member's bytes, header through trailer.
    ///   - output: Exactly its trailer's data size.
    /// - Throws: ``BytesError/mismatch`` for data that ends anywhere but at the trailer, or sizes that differ from the
    ///   trailer's; ``BytesError/checksumMismatch`` for its CRC-32; the streaming decoder's errors otherwise
    ///   (``BytesError/invalidValue``, ``BytesError/unsupported``, ``BytesError/insufficientData``).
    @unsafe
    mutating func decodeLzipMember(_ member: RawSpan, into output: UnsafeMutableRawBufferPointer) throws(BytesError) {
        let trailerStart = member.byteCount &- LzipDecoder.trailerSize
        guard trailerStart >= LzipDecoder.headerSize else { throw .insufficientData }
        var header = LittleEndianBytesReader(member.extracting(0..<LzipDecoder.headerSize))
        guard try header.read(UInt32.self) == LzipDecoder.magic else { throw .invalidValue }
        guard try header.read(UInt8.self) == 1 else { throw .unsupported }
        guard let dictionary = try LzipDecoder.dictionarySize(header.read(UInt8.self)) else { throw .invalidValue }
        let properties = try LZMAProperties(dictionarySize: dictionary)
        let data = member.extracting(LzipDecoder.headerSize..<trailerStart)
        // Unsafe: an output span over the caller's output, exactly the data size, the caller's for the call; `finalize`
        // checks it was left in place.
        var span = unsafe OutputRawSpan(buffer: output, initializedCount: 0)
        let consumed: Int
        do throws(BytesError) {
            consumed = try decompressAll(data, properties: properties, into: &span, decodedSize: output.count, endsWithMarker: true)
        } catch .insufficientData {
            // The data runs into the trailer: the member is larger than its trailer says.
            _ = unsafe span.finalize(for: output)
            throw .mismatch
        } catch {
            _ = unsafe span.finalize(for: output)
            throw error
        }
        let produced = unsafe span.finalize(for: output)
        guard produced == output.count, consumed == data.byteCount else { throw .mismatch }
        var trailer = LittleEndianBytesReader(member.extracting(trailerStart..<member.byteCount))
        // Unsafe: the decoded bytes, all of the output.
        let crc = unsafe CRC32.checksum(RawSpan(_unsafeBytes: UnsafeRawBufferPointer(output)))
        guard try trailer.read(UInt32.self) == crc else {
            throw .checksumMismatch
        }
        guard try trailer.read(UInt64.self) == UInt64(output.count), try trailer.read(UInt64.self) == UInt64(member.byteCount) else {
            throw .mismatch
        }
    }
}
