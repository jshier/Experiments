import Bytes

// The URLs that most programs see, `https://host/path?query` and its like, are written as `HTTPURL` keeps them already. Finding that
// out and where the parts are takes one pass, 64 bytes at a time; `HTTPURL.build`, which reads the rest (and refuses what isn't a URL),
// takes one for each part and each rule.

extension HTTPURL.Layout {
    /// Where the parts of `text` are, if parsing it with `options` would keep it unchanged; `nil` if it wouldn't, if it isn't a URL, or if
    /// telling takes more than this does (a numeric host, one of more than 56 bytes).
    ///
    /// `http://` or `https://` in lowercase, a name, perhaps a port, a path, perhaps a query and a fragment, nothing to encode or to remove.
    @inline(__always)
    init?(ofNormal text: RawSpan, _ options: HTTPURL.Options) {
        let count = text.byteCount
        // `http://`, a host, and a slash.
        guard count >= 9, count <= HTTPURL.maximumByteCount else { return nil }
        let bytes = UncheckedRawSpan(text)
        // Unsafe: an unchecked load. Safe: there are at least 9 bytes.
        let first = unsafe bytes.eightBytes(at: 0)
        // `https://`, and `http://` (without the byte after it), the first byte lowest.
        let isSecure = first == 0x2F2F_3A73_7074_7468
        guard isSecure || first &<< 8 == 0x2F2F_3A70_7474_6800 else { return nil }
        let start = isSecure ? 8 : 7

        // The first 64 bytes, or all of a shorter text: then the vectors overlap, each of them ending with the text at the latest. Beside
        // them, the bytes before each of theirs.
        let second: Int, third: Int, fourth: Int, block: ByteBlock, before: ByteBlock
        if likely(count > 16) {
            let last = count &- 16
            (second, third, fourth) = (min(16, last), min(32, last), min(48, last))
            // Unsafe: unchecked loads. Safe: they start from 0 through `count - 16`, as `last > 0`.
            block = unsafe ByteBlock(bytes.sixteenBytes(at: 0), bytes.sixteenBytes(at: second), bytes.sixteenBytes(at: third), bytes.sixteenBytes(at: fourth))
            before = unsafe ByteBlock(Self.vector(first &<< 8, bytes.eightBytes(at: 7)), bytes.sixteenBytes(at: second &- 1),
                                      bytes.sixteenBytes(at: third &- 1), bytes.sixteenBytes(at: fourth &- 1))
        } else {
            (second, third, fourth) = (0, 0, 0)
            // What follows the first eight bytes is at the end of the last eight. After it, letters: they're nothing to anyone here.
            // Unsafe: an unchecked load. Safe: there are at least 9 bytes.
            let next = unsafe bytes.eightBytes(at: count &- 8) &>> UInt64(8 &* (16 &- count))
                | (0x4141_4141_4141_4141 &<< UInt64(8 &* (count &- 9))) &<< 8
            let all = Self.vector(first, next), shifted = Self.vector(first &<< 8, next &<< 8 | first &>> 56)
            (block, before) = (ByteBlock(all, all, all, all), ByteBlock(shifted, shifted, shifted, shifted))
        }
        /// A block's mask, each vector's lanes moved to where its bytes are in the text.
        @inline(__always) func placed(_ mask: UInt64) -> UInt64 {
            mask & 0xFFFF | (mask &>> 16 & 0xFFFF) &<< UInt64(second) | (mask &>> 32 & 0xFFFF) &<< UInt64(third) | (mask &>> 48) &<< UInt64(fourth)
        }

        // The host: a name that isn't a number, and doesn't end with a dot. (No stop: it's longer than this looks for, or the path is missing.)
        let hostStops = placed(block.mask { $0.notMatching(HTTPURL.hostCharacters) }) & ~0 &<< UInt64(start)
        let hostEnd = hostStops.trailingZeroBitCount
        // Unsafe: unchecked bytes. Safe: a stop is a byte of the text, at `start` or after it; the bytes before it aren't the first.
        guard hostStops != 0, hostEnd > start, unsafe !bytes.byte(at: start).isASCIIDigit, unsafe bytes.byte(at: hostEnd &- 1) != 0x2E
        else { return nil }
        // Unsafe and safe as above.
        let stop = unsafe bytes.byte(at: hostEnd)
        var pathStart = hostEnd, port: UInt16 = isSecure ? 443 : 80
        if unlikely(stop != 0x2F) {
            guard stop == 0x3A, let (number, end) = Self.normalPort(text, from: hostEnd &+ 1) else { return nil }
            (port, pathStart) = (number, end)
        }

        // The path ends with the first `?` (none can be before it).
        let questions = placed(block.mask { $0.matching(0x3F) })
        var pathEnd = questions == 0 ? count : questions.trailingZeroBitCount
        var unusual = Self.unusual(block), hashes = Self.hashes(block)
        var pathIsNotable = false
        if let mask = Self.notable(block, after: before) { pathIsNotable = placed(mask) & (questions &- 1) & ~questions != 0 }

        if count > 64 {
            // Unsafe: unchecked loads, here and in the next loop. Safe: wherever `min` puts a block, its 64 bytes and the one before them are in the
            // text, which has more than 64.
            var offset = 64
            while pathEnd == count, offset < count {
                // The last block overlaps the one before it.
                let place = min(offset, count &- 64)
                let block = unsafe Self.block(bytes, at: place)
                (unusual, hashes) = (unusual | Self.unusual(block), hashes | Self.hashes(block))
                let questions = block.mask { $0.matching(0x3F) }
                if questions != 0 { pathEnd = place &+ questions.trailingZeroBitCount }
                if let mask = Self.notable(block, after: unsafe Self.block(bytes, at: place &- 1)), mask & (questions &- 1) & ~questions != 0 { pathIsNotable = true }
                offset &+= 64
            }
            // In a query dots mean nothing, and `%` only to whoever encodes, who looks for it below.
            while offset < count {
                let block = unsafe Self.block(bytes, at: min(offset, count &- 64))
                (unusual, hashes) = (unusual | Self.unusual(block), hashes | Self.hashes(block))
                offset &+= 64
            }
        }
        guard !unusual.any else { return nil }

        self.init()
        scheme = isSecure ? .https : .http
        self.port = port
        (userEnd, authorityHostStart, hostStart) = (UInt32(truncatingIfNeeded: start), UInt32(truncatingIfNeeded: start), UInt32(truncatingIfNeeded: start))
        (self.hostEnd, authorityHostEnd) = (UInt32(truncatingIfNeeded: hostEnd), UInt32(truncatingIfNeeded: hostEnd))
        self.pathStart = UInt32(truncatingIfNeeded: pathStart)
        self.pathEnd = UInt32(truncatingIfNeeded: pathEnd)
        queryEnd = UInt32(truncatingIfNeeded: count)
        if unlikely(pathIsNotable || hashes.any || !options.isDisjoint(with: [.dropsEmptyParts, .percentEncodes])) {
            guard settle(text, options) else { return nil }
        }
    }

    @inline(__always)
    private static func vector(_ low: UInt64, _ high: UInt64) -> SIMD16<UInt8> {
        bitCast(SIMD2(low.littleEndian, high.littleEndian), to: SIMD16<UInt8>.self)
    }

    /// The 64 bytes at `place`, which have to be in the text.
    @unsafe @inline(__always)
    private static func block(_ bytes: UncheckedRawSpan, at place: Int) -> ByteBlock {
        // Unsafe and safe: the caller's.
        unsafe ByteBlock(bytes.sixteenBytes(at: place), bytes.sixteenBytes(at: place &+ 16), bytes.sixteenBytes(at: place &+ 32), bytes.sixteenBytes(at: place &+ 48))
    }

    /// Controls, spaces, DEL, and bytes above it: refused, or encoded, or in a path that's encoded when it's sent.
    @inline(__always)
    private static func unusual(_ block: ByteBlock) -> ByteMatches {
        // One subtraction and one comparison: what's below `!` wraps.
        @inline(__always) func test(_ lanes: ByteLanes) -> ByteMatches {
            ByteMatches((lanes.vector &- SIMD16(repeating: 0x21)) .>= SIMD16(repeating: 0x5E))
        }
        return (test(block.lanes0) | test(block.lanes1)) | (test(block.lanes2) | test(block.lanes3))
    }

    @inline(__always)
    private static func hashes(_ block: ByteBlock) -> ByteMatches {
        (block.lanes0.matching(0x23) | block.lanes1.matching(0x23)) | (block.lanes2.matching(0x23) | block.lanes3.matching(0x23))
    }

    /// `%`, and a dot after a slash: `settle` looks at a path that has them. `nil` without any. (`before` is `block`'s bytes, each a place later.)
    @inline(__always)
    private static func notable(_ block: ByteBlock, after before: ByteBlock) -> UInt64? {
        @inline(__always) func test(_ lanes: ByteLanes, _ before: ByteLanes) -> ByteMatches {
            lanes.matching(0x25) | lanes.matching(0x2E) & before.matching(0x2F)
        }
        let (a, b) = (test(block.lanes0, before.lanes0), test(block.lanes1, before.lanes1))
        let (c, d) = (test(block.lanes2, before.lanes2), test(block.lanes3, before.lanes3))
        return unlikely(((a | b) | (c | d)).any) ? ByteBlock.gather(a, b, c, d) : nil
    }

    /// The port at `start`, and the `/` after it: `nil` unless that's how a URL's port is written.
    @inline(never)
    private static func normalPort(_ text: RawSpan, from start: Int) -> (UInt16, Int)? {
        guard let (number, end) = FieldGrammar.saturatingNumber(text, from: start), let port = UInt16(exactly: number), end < text.byteCount,
              text.byte(at: end) == 0x2F, text.byte(at: start) != 0x30 else { return nil }
        return (port, end)
    }

    /// Finds the fragment, and whether the path and what follows it stay as they are; `false` if not.
    @inline(never)
    private mutating func settle(_ text: RawSpan, _ options: HTTPURL.Options) -> Bool {
        let start = Int(pathStart), count = text.byteCount
        let fragment = text.firstByteOffset(where: { $0.matching(0x23) }, from: start) ?? count
        // (A `?` in the fragment isn't a query's.)
        let end = min(Int(pathEnd), fragment)
        (pathEnd, queryEnd) = (UInt32(truncatingIfNeeded: end), UInt32(truncatingIfNeeded: fragment))
        if options.contains(.dropsEmptyParts), fragment == end &+ 1 || fragment == count &- 1 { return false }
        if options.contains(.percentEncodes), !HTTPPercentEncoding.isNormalized(text.extracting(droppingFirst: start)) { return false }
        let path = text.extracting(start..<end)
        if path.containsByte(where: { $0.matching(0x25) }) {
            pathIsNormalized = HTTPPercentEncoding.isNormalized(path)
        }
        return options.contains(.pathAsIs) || !Self.hasDotSegment(path)
    }

    /// Whether one of the path's segments is one or two dots, `%2e` a dot.
    private static func hasDotSegment(_ path: RawSpan) -> Bool {
        var position = 0
        while let slash = path.firstByteOffset(where: { $0.matching(0x2F) }, from: position) {
            position = slash &+ 1
            var dots = 0, offset = position
            while offset < path.byteCount {
                if path.byte(at: offset) == 0x2E {
                    offset &+= 1
                } else if HTTPPercentEncoding.hasEscape(path, at: offset), path.byte(at: offset &+ 1) == 0x32, path.byte(at: offset &+ 2) | 0x20 == 0x65 {
                    offset &+= 3
                } else {
                    break
                }
                dots &+= 1
            }
            if 1...2 ~= dots, offset == path.byteCount || path.byte(at: offset) == 0x2F { return true }
        }
        return false
    }
}
