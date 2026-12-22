import Bytes
public import Disk

/// Reading the file inside: an archive wrapped for the classic Mac's transfers (`.sit.hqx`, `.sit.bin`, an AppleSingle
/// `.sit`), read as the archive, as StuffIt Expander reads it.
public extension MacEncodedFile {
    /// The first bytes of the one file's data fork, up to `count` (fewer if the fork is shorter): what a reader of the
    /// file inside looks at first. `nil` for uuencode and Base64 (their files aren't wrapped Mac files) and a file
    /// without a data fork (AppleDouble). BinHex's are decoded from the text (the fork's CRC isn't checked: it covers
    /// the whole fork).
    ///
    /// - Throws: ``MacEncodingError/closed``; BinHex's decoding errors.
    func dataForkPrefix(_ count: Int) throws(MacEncodingError) -> [UInt8]? {
        let mapped = try mapped()
        switch layout {
        case let .macBinary(header):
            return Self.prefix(of: header.data, count, in: mapped)
        case let .appleSingle(header):
            return header.data.flatMap { Self.prefix(of: $0, count, in: mapped) }
        case .uuencode:
            return nil
        case let .binHex(textStart, header):
            let wanted = min(count, header.dataLength)
            var prefix = [UInt8](repeating: 0, count: wanted)
            var staging = InlineArray<1024, UInt8>(repeating: 0)
            var stagingSpan = staging.mutableSpan
            try stagingSpan.withUnsafeMutableBytes { buffer throws(MacEncodingError) in
                // Unsafe: the decoder over the mapping and this frame's staging. Safe: both outlive it (it ends here).
                var decoder = try unsafe BinHexDecoder(text: mapped.buffer(textStart..<mapped.count), staging: buffer)
                var span = prefix.mutableSpan
                var bytes = MutableRawSpan(mutating: &span)
                _ = try bytes.withOutputRawSpan { output throws(MacEncodingError) -> Int in
                    try decoder.readData(into: &output, count: wanted)
                }
            }
            return prefix
        }
    }

    /// The file inside a wrapper, as ``dataForkMapping()`` gives it.
    struct WrappedFile {
        /// The mapping holding the data fork.
        public let file: MappedFile
        /// Where the data fork is in it.
        public let range: Range<Int>
        /// The resource fork's bytes (an archive's resources: StuffIt's `MKey` and comment), when it has one of at most
        /// ``maximumResourceForkSize`` bytes; `nil` otherwise, or if BinHex's is damaged.
        public let resourceFork: [UInt8]?
    }

    /// The largest resource fork ``dataForkMapping()`` hands back.
    static var maximumResourceForkSize: Int { 1 << 20 }

    /// The one file's data fork as a mapping and where it is in it: MacBinary's and AppleSingle's in the file's own
    /// mapping (no copy), BinHex's decoded, its CRC checked, into an unlinked temporary file that's mapped (its blocks
    /// go with the mapping); and its resource fork, copied. `nil` where ``dataForkPrefix(_:)`` is.
    ///
    /// - Throws: ``MacEncodingError/closed``; BinHex's decoding errors; ``MacEncodingError/disk(_:)`` if the temporary
    ///   file can't be made, written, or mapped.
    func dataForkMapping() throws(MacEncodingError) -> WrappedFile? {
        let mapped = try mapped()
        func copy(_ range: Range<Int>?) -> [UInt8]? {
            guard let range, !range.isEmpty, range.count <= Self.maximumResourceForkSize, range.upperBound <= mapped.count else { return nil }
            return [UInt8](copying: mapped.bytes.extracting(range))
        }
        switch layout {
        case let .macBinary(header):
            guard header.data.upperBound <= mapped.count else { return nil }
            return WrappedFile(file: mapped, range: header.data, resourceFork: copy(header.resource))
        case let .appleSingle(header):
            guard let data = header.data, data.upperBound <= mapped.count else { return nil }
            return WrappedFile(file: mapped, range: data, resourceFork: copy(header.resource))
        case .uuencode:
            return nil
        case let .binHex(textStart, header):
            let (file, resourceFork) = try Self.decodeBinHexData(mapped, textStart: textStart)
            return WrappedFile(file: file, range: 0..<header.dataLength, resourceFork: resourceFork)
        }
    }

    private static func prefix(of range: Range<Int>, _ count: Int, in mapped: MappedFile) -> [UInt8]? {
        guard range.upperBound <= mapped.count else { return nil }
        return [UInt8](copying: mapped.bytes.extracting(range.lowerBound..<(range.lowerBound + min(count, range.count))))
    }

    /// The data fork decoded into an unlinked temporary file, mapped; the resource fork after it, if it's small and
    /// whole.
    private static func decodeBinHexData(_ mapped: MappedFile, textStart: Int) throws(MacEncodingError) -> (MappedFile, [UInt8]?) {
        let descriptor = try rethrowing(as: { MacEncodingError.disk($0) }) { () throws(DiskError) in
            try MappedFile.unlinkedTemporaryFile()
        }
        defer { MappedFile.closeTemporaryFile(descriptor) }
        let pieceSize = 1 << 20
        // Unsafe: staging and a piece buffer this call owns, freed at its end, after the decoder's last use.
        let staging = UnsafeMutableRawBufferPointer.allocate(byteCount: 16 << 10, alignment: 16)
        defer { unsafe staging.deallocate() }
        let piece = UnsafeMutableRawBufferPointer.allocate(byteCount: pieceSize, alignment: 16)
        defer { unsafe piece.deallocate() }
        // Unsafe: the decoder over the mapping and the staging. Safe: both outlive it (it ends with this call).
        var decoder = try unsafe BinHexDecoder(text: mapped.buffer(textStart..<mapped.count), staging: staging)
        decoder.readAhead(of: mapped, from: textStart)
        var total = 0
        while decoder.dataRemaining > 0 {
            try checkCancellation()
            // Unsafe: an output span over the piece buffer. Safe: the buffer outlives it; finalized before it's read.
            var output = unsafe OutputRawSpan(buffer: piece, initializedCount: 0)
            let read = try decoder.readData(into: &output, count: pieceSize)
            // Unsafe: ends the span's use of the buffer. Safe: made over it above.
            _ = unsafe output.finalize(for: piece)
            do {
                // Unsafe: the bytes just decoded, to `write`. Safe: `read` bytes initialized, the buffer this call's.
                _ = try unsafe descriptor.writeAll(toAbsoluteOffset: Int64(total), UnsafeRawBufferPointer(rebasing: piece[..<read]))
            } catch {
                throw .disk(.system("write", path: "a temporary file", (error as? Errno) ?? .ioError))
            }
            total += read
        }
        try decoder.finishData()
        let resourceFork = decoder.header.resourceLength > 0 ? try? decoder.readResourceFork(limit: maximumResourceForkSize) : nil
        return try rethrowing(as: { MacEncodingError.disk(.system("mmap", path: "a temporary file", $0)) }) { () throws(Errno) in
            try (MappedFile(descriptor, count: total, access: .random), resourceFork)
        }
    }
}
