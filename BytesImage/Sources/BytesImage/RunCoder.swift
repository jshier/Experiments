//
//  RunCoder.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesCompression

/// The fast settings' DEFLATE: matches at one distance only, and Huffman codes that 16 literals are written with at once.
///
/// Filtered rows are mostly small numbers, and zeros where nothing changes: what compresses them is the Huffman code, and runs. So only the pixel before is compared, 16 bytes
/// at a time, and nothing is looked up or remembered.
///
/// The codes are made so that registers can hold them. Bytes from 0 to 15 and from 240 to 255 (-16 to -1) have codes of their own. The others share one for each 16 with the same high half, and the low half's
/// four bits follow: symbols one after the other with codes of the same length are one after the other in DEFLATE too, so such a code is the first one's plus the low half. That's four tables of 16 entries
/// for the 32, and four for the 14 groups; and it's the best code there is with that condition, as a group is one symbol to the Huffman algorithm. Counted is one part in eight of the bytes.
///
/// Unsafe throughout: addresses without bounds. ``PNGEncoder`` gives it as much output as the longest codes make (``maximumByteCount(_:)``), and 16 bytes after the input.
enum RunCoder {
    /// The longest code of a literal, so that four fit between two flushes.
    static var maximumLength: Int { 14 }
    /// A group's code, and one of the 32's: 4 bits fewer.
    private static var maximumPrefixLength: Int { 10 }
    /// Runs of fewer bytes at the end of 16 stay literals.
    private static var leastTail: Int { 6 }
    private static var longestMatch: Int { 258 }

    /// The most output of `count` bytes, flushes' excess included.
    static func maximumByteCount(_ count: Int) -> Int { (count &* maximumLength &+ 7) &>> 3 &+ DeflateBlockCode.maximumHeaderByteCount &+ 64 }

    /// What a coder needs beside input and output.
    static var tableByteCount: Int { (256 &+ 259 &+ 286) &* 4 }

    /// Codes of single symbols, and of matches at the distance: each with its number of bits from bit 24 on. And what's counted.
    @safe private struct Tables {
        let literals: UnsafeMutablePointer<UInt32>
        let matches: UnsafeMutablePointer<UInt32>
        let counts: UnsafeMutablePointer<UInt32>

        init(_ storage: UnsafeMutableRawPointer) {
            unsafe literals = storage.assumingMemoryBound(to: UInt32.self)
            unsafe matches = literals + 256
            unsafe counts = matches + 259
        }
    }

    // MARK: Runs

    /// Where a pass over the input puts what it finds.
    private protocol Sink {
        /// The first `count` of 16 bytes.
        mutating func literals(_ bytes: SIMD16<UInt8>, _ count: Int)
        mutating func literals(_ bytes: SIMD16<UInt8>)
        mutating func literal(_ byte: UInt8)
        /// 3 to 258 bytes that repeat those at the distance.
        mutating func match(_ length: Int)
    }

    /// Four bits for each byte, the highest of them set where two vectors differ.
    @inline(__always)
    private static func differences(_ a: SIMD16<UInt8>, _ b: SIMD16<UInt8>) -> UInt64 { ByteMatches(highBits: ~ByteLanes(a).isEqual(to: ByteLanes(b)).vector).nibbleMask }

    /// Goes through `position..<end`: the bytes up to `distance` before that have to be there.
    @unsafe @inline(__always)
    private static func parse(_ source: UnsafeRawPointer, _ start: Int, _ end: Int, distance: Int, _ sink: inout some Sink) {
        var position = start
        while end &- position >= 16 {
            // Unsafe and safe as the type says (all loads here).
            let bytes = unsafe source.loadUnaligned(fromByteOffset: position, as: SIMD16<UInt8>.self)
            let before = unsafe source.loadUnaligned(fromByteOffset: position &- distance, as: SIMD16<UInt8>.self)
            let differing = differences(bytes, before)
            var length = differing.leadingZeroBitCount &>> 2
            if length < leastTail {
                sink.literals(bytes)
                position &+= 16
                continue
            }
            if length < 16 {
                sink.literals(bytes, 16 &- length)
                position &+= 16 &- length
            }
            // A run, of which `length` bytes are known.
            while true {
                let next = position &+ length
                guard end &- next >= 16 else {
                    while position &+ length < end, unsafe source.load(fromByteOffset: position &+ length, as: UInt8.self)
                        == source.load(fromByteOffset: position &+ length &- distance, as: UInt8.self) { length &+= 1 }
                    break
                }
                let bytes = unsafe source.loadUnaligned(fromByteOffset: next, as: SIMD16<UInt8>.self)
                let before = unsafe source.loadUnaligned(fromByteOffset: next &- distance, as: SIMD16<UInt8>.self)
                let differing = differences(bytes, before)
                // (A branch, so that the next bytes' address doesn't wait for this comparison.)
                if differing != 0 {
                    length &+= differing.trailingZeroBitCount &>> 2
                    break
                }
                length &+= 16
            }
            while length >= longestMatch {
                sink.match(longestMatch)
                position &+= longestMatch
                length &-= longestMatch
            }
            // (One or two bytes are the next literals.)
            if length >= 3 {
                sink.match(length)
                position &+= length
            }
        }
        while position < end {
            unsafe sink.literal(source.load(fromByteOffset: position, as: UInt8.self))
            position &+= 1
        }
    }

    // MARK: Counting

    @safe private struct Counter: Sink {
        let counts: UnsafeMutablePointer<UInt32>
        let matches: UnsafeMutablePointer<UInt32>

        @inline(__always)
        mutating func literal(_ byte: UInt8) {
            // Unsafe and safe as `RunCoder` says: 286 counts.
            unsafe counts[Int(byte)] &+= 1
        }

        @inline(__always)
        mutating func literals(_ bytes: SIMD16<UInt8>, _ count: Int) {
            for lane in 0..<count { literal(bytes[lane]) }
        }

        @inline(__always)
        mutating func literals(_ bytes: SIMD16<UInt8>) {
            // Unsafe: one vector's bits as another's. Safe: both have 16 bytes.
            let words = unsafe unsafeBitCast(bytes, to: SIMD2<UInt64>.self)
            for half in 0..<2 {
                var word = words[half]
                for _ in 0..<8 {
                    literal(UInt8(truncatingIfNeeded: word))
                    word &>>= 8
                }
            }
        }

        @inline(__always)
        mutating func match(_ length: Int) {
            // (While counting, the table of matches has each length's symbol.)
            unsafe counts[Int(matches[length])] &+= 1
        }
    }

    @unsafe @inline(never)
    private static func count(_ source: UnsafeRawPointer, _ start: Int, _ end: Int, distance: Int, _ tables: Tables) {
        var counter = unsafe Counter(counts: tables.counts, matches: tables.matches)
        unsafe parse(source, start, end, distance: distance, &counter)
    }

    // MARK: Codes

    /// The literals' codes for registers: for the 32, and for the 14 groups by their high half. All bits are in the order in which they're written, but the groups' first codes, which begin at the highest of 16 bits.
    private struct Registers {
        var lengths = (SIMD16<UInt8>.zero, SIMD16<UInt8>.zero), low = (SIMD16<UInt8>.zero, SIMD16<UInt8>.zero), high = (SIMD16<UInt8>.zero, SIMD16<UInt8>.zero)
        var groupLengths = SIMD16<UInt8>.zero, groupLow = SIMD16<UInt8>.zero
        /// Plus 1: a comparison takes it away again where there's no carry.
        var groupHigh = SIMD16<UInt8>(repeating: 1)
        /// How far the low half goes to the left in the low byte. (16: it's gone.)
        var shifts = SIMD16<UInt8>(repeating: 16)

        // Constants, here so that LLVM doesn't see them: it takes the masks and lookups apart into dozens of moves of single bytes if it does.
        /// The low halves of words of 32 and of 64 bits.
        var lowHalves = (SIMD16<UInt8>(255, 255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0), SIMD16<UInt8>(255, 255, 255, 255, 0, 0, 0, 0, 255, 255, 255, 255, 0, 0, 0, 0))
        /// For each pair of codes, the place of the first one's length, in the lowest byte of 32 bits.
        var pairPlaces = (SIMD16<UInt8>(0, 255, 255, 255, 2, 255, 255, 255, 4, 255, 255, 255, 6, 255, 255, 255), SIMD16<UInt8>(8, 255, 255, 255, 10, 255, 255, 255, 12, 255, 255, 255, 14, 255, 255, 255))
        /// For each four codes, the place of the first two's length, in the lowest byte of 64 bits.
        var fourPlaces = (SIMD16<UInt8>(0, 255, 255, 255, 255, 255, 255, 255, 2, 255, 255, 255, 255, 255, 255, 255), SIMD16<UInt8>(4, 255, 255, 255, 255, 255, 255, 255, 6, 255, 255, 255, 255, 255, 255, 255))
    }

    /// Makes codes for the block, from counts.
    @unsafe @inline(never)
    private static func makeCodes(_ tables: Tables, distance: Int, isExact: Bool) -> (DeflateBlockCode, Registers) {
        // 32 bytes, 14 groups, the end of the block, and 29 lengths of matches.
        var frequencies = InlineArray<76, UInt32>(repeating: 0)
        for symbol in 0..<256 {
            // Unsafe and safe as the type says: 286 counts.
            let count = unsafe tables.counts[symbol]
            let high = symbol &>> 4
            let place = high == 0 ? symbol : high == 15 ? 16 &+ symbol & 15 : 31 &+ high
            frequencies[place] &+= count
        }
        for symbol in 257..<286 { unsafe frequencies[symbol &- 210] = tables.counts[symbol] }
        if !isExact {
            // What wasn't seen may come all the same.
            for index in 0..<76 { frequencies[index] = frequencies[index] &* 8 &+ 1 }
        }
        frequencies[46] = 1
        var prefixes = InlineArray<76, UInt8>(repeating: 0)
        var span = prefixes.mutableSpan
        DeflateBlockCode.codeLengths(frequencies.span, maximumLength: maximumPrefixLength, into: &span)
        var lengths = InlineArray<286, UInt8>(repeating: 0)
        for symbol in 0..<256 {
            let high = symbol &>> 4
            if high == 0 || high == 15 {
                lengths[symbol] = prefixes[high == 0 ? symbol : 16 &+ symbol & 15]
            } else {
                let prefix = prefixes[31 &+ high]
                lengths[symbol] = prefix == 0 ? 0 : prefix &+ 4
            }
        }
        for symbol in 256..<286 { lengths[symbol] = prefixes[symbol &- 210] }

        // The distance's code, and one that's never used: a code of one symbol isn't complete.
        let (slot, base, extraBits): (Int, Int, Int) = distance <= 4 ? (distance &- 1, distance, 0) : distance <= 6 ? (4, 5, 1) : (5, 7, 1)
        var distanceLengths = InlineArray<30, UInt8>(repeating: 0)
        distanceLengths[slot] = 1
        distanceLengths[slot == 0 ? 1 : 0] = 1
        let code = DeflateBlockCode(literalLengths: lengths.span, distanceLengths: distanceLengths.span)

        // As tables.
        var registers = Registers()
        for symbol in 0..<256 {
            let (length, codeword) = (UInt32(lengths[symbol]), code.literalCodewords[symbol])
            unsafe tables.literals[symbol] = length &<< 24 | codeword
            let (high, low) = (symbol &>> 4, symbol & 15)
            if high == 0 {
                registers.lengths.0[low] = UInt8(length)
                registers.low.0[low] = UInt8(truncatingIfNeeded: codeword)
                registers.high.0[low] = UInt8(truncatingIfNeeded: codeword &>> 8)
            } else if high == 15 {
                registers.lengths.1[low] = UInt8(length)
                registers.low.1[low] = UInt8(truncatingIfNeeded: codeword)
                registers.high.1[low] = UInt8(truncatingIfNeeded: codeword &>> 8)
            } else if low == 0, length > 0 {
                let first = UInt16(truncatingIfNeeded: codeword).bitSwapped
                registers.groupLengths[high] = UInt8(length)
                registers.groupLow[high] = UInt8(truncatingIfNeeded: first)
                registers.groupHigh[high] = UInt8(truncatingIfNeeded: first &>> 8) &+ 1
                registers.shifts[high] = UInt8(16 &- length)
            }
        }
        let distanceCode = code.distanceCodewords[slot] | UInt32(distance &- base) &<< 1
        for length in 3...longestMatch {
            let (symbol, extra, extraCount) = lengthSymbol(length)
            let bits = UInt32(lengths[symbol])
            let codeword = code.literalCodewords[symbol] | extra &<< bits | distanceCode &<< (bits &+ extraCount)
            unsafe tables.matches[length] = (bits &+ extraCount &+ 1 &+ UInt32(extraBits)) &<< 24 | codeword
        }
        return (code, registers)
    }

    /// A match length's symbol, and its extra bits (RFC 1951, 3.2.5).
    @inline(__always)
    private static func lengthSymbol(_ length: Int) -> (symbol: Int, extra: UInt32, extraBits: UInt32) {
        guard length < longestMatch else { return (285, 0, 0) }
        guard length > 10 else { return (254 &+ length, 0, 0) }
        // Four symbols for each power of 2.
        let offset = length &- 3
        let extraBits = Int.bitWidth &- 3 &- offset.leadingZeroBitCount
        return (257 &+ extraBits &* 4 &+ offset &>> extraBits, UInt32(offset & (1 &<< extraBits &- 1)), UInt32(extraBits))
    }

    // MARK: Writing

    /// Bits on their way out.
    @safe private struct Output {
        var target: UnsafeMutableRawPointer
        var bits: UInt64
        var count: UInt64

        /// Adds up to 56 bits, and stores what's whole.
        @inline(__always)
        mutating func add(_ value: UInt64, _ bitCount: UInt64) {
            bits |= value &<< count
            count &+= bitCount
            // Unsafe and safe as `RunCoder` says.
            unsafe target.storeBytes(of: bits.littleEndian, as: UInt64.self)
            unsafe target += Int(truncatingIfNeeded: count &>> 3)
            bits &>>= count & 0x78
            count &= 7
        }

        /// Adds an entry of a table.
        @inline(__always)
        mutating func add(_ entry: UInt32) { add(UInt64(entry & 0xFF_FFFF), UInt64(entry &>> 24)) }
    }

    @safe private struct Writer: Sink {
        var output: Output
        let tables: Tables
        let registers: Registers

        @inline(__always)
        mutating func literal(_ byte: UInt8) { unsafe output.add(tables.literals[Int(byte)]) }

        @inline(__always)
        mutating func match(_ length: Int) { unsafe output.add(tables.matches[length]) }

        @inline(__always)
        mutating func literals(_ bytes: SIMD16<UInt8>) { literals(bytes, mask: nil) }

        @inline(__always)
        mutating func literals(_ bytes: SIMD16<UInt8>, _ count: Int) {
            let places = SIMD16<UInt8>(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15)
            literals(bytes, mask: ByteLanes(SIMD16(repeating: UInt8(truncatingIfNeeded: count))).isAtMost(ByteLanes(places)).vector)
        }

        /// 16 literals: all but those where the mask has ones.
        @inline(__always)
        private mutating func literals(_ bytes: SIMD16<UInt8>, mask: SIMD16<UInt8>?) {
            guard ByteLanes.isLookupVectorized else {
                let mask = mask ?? .zero
                for lane in 0..<16 where mask[lane] == 0 { literal(bytes[lane]) }
                return
            }
            // Codes of the 32: from two tables, which have nothing for other indexes.
            let first = ByteLanes(bytes), last = ByteLanes(bytes &+ SIMD16(repeating: 16))
            let high = ByteLanes(bytes &>> SIMD16(repeating: 4)), low = ByteLanes(bytes & SIMD16(repeating: 15))
            var lengths = first.lookup(in: registers.lengths.0) | last.lookup(in: registers.lengths.1) | high.lookup(in: registers.groupLengths)
            // Codes of the groups: the first one plus the low half, as 16 bits in two bytes, with the carry between them by hand. Then the other way round.
            let shifts = high.lookup(in: registers.shifts), groupLow = ByteLanes(high.lookup(in: registers.groupLow))
            let sum = ByteLanes(groupLow.vector &+ low.shifted(by: ByteLanes(shifts)).vector)
            let noCarry = groupLow.isAtMost(sum)
            let rest = low.shifted(by: ByteLanes(shifts &- SIMD16(repeating: 8)))
            let sumHigh = ByteLanes(high.lookup(in: registers.groupHigh) &+ rest.vector &+ noCarry.vector)
            var codeLow = first.lookup(in: registers.low.0) | last.lookup(in: registers.low.1) | sumHigh.bitsReversed.vector
            var codeHigh = first.lookup(in: registers.high.0) | last.lookup(in: registers.high.1) | sum.bitsReversed.vector
            if let mask {
                lengths &= ~mask
                codeLow &= ~mask
                codeHigh &= ~mask
            }

            // Neighbours become one, three times: the second is moved down to where the first ends.
            let (a, b) = ByteLanes(codeLow).interleaved(with: ByteLanes(codeHigh))
            let pairShifts = ByteLanes(lengths &- SIMD16(repeating: 16))
            let pairsA = Self.join(a, ByteLanes(ByteLanes(registers.pairPlaces.0).lookup(in: pairShifts.vector)), registers.lowHalves.0)
            let pairsB = Self.join(b, ByteLanes(ByteLanes(registers.pairPlaces.1).lookup(in: pairShifts.vector)), registers.lowHalves.0)
            let pairLengths = ByteLanes(lengths).pairSums(with: ByteLanes(lengths))
            let fourShifts = pairLengths.vector &- SIMD16(repeating: 32)
            let foursA = Self.joinWords(pairsA, ByteLanes(ByteLanes(registers.fourPlaces.0).lookup(in: fourShifts)), registers.lowHalves.1)
            let foursB = Self.joinWords(pairsB, ByteLanes(ByteLanes(registers.fourPlaces.1).lookup(in: fourShifts)), registers.lowHalves.1)
            // Unsafe: one vector's bits as another's. Safe: both have 16 bytes.
            let fourLengths = UInt64(unsafe unsafeBitCast(pairLengths.pairSums(with: pairLengths).vector, to: SIMD4<UInt32>.self)[0])
            // (Eight at once, where they fit, would need a branch that noise mispredicts: slower.)
            output.add(foursA[0], fourLengths & 255)
            output.add(foursA[1], fourLengths &>> 8 & 255)
            output.add(foursB[0], fourLengths &>> 16 & 255)
            output.add(foursB[1], fourLengths &>> 24)
        }

        /// In each word of 32 bits the high half moved to the right by as much as `shifts` says, negative.
        @inline(__always)
        private static func join(_ codes: ByteLanes, _ shifts: ByteLanes, _ mask: SIMD16<UInt8>) -> ByteLanes {
            ByteLanes(codes.vector & mask | ByteLanes(codes.vector & ~mask).shiftedWords(by: shifts).vector)
        }

        @inline(__always)
        private static func joinWords(_ codes: ByteLanes, _ shifts: ByteLanes, _ mask: SIMD16<UInt8>) -> SIMD2<UInt64> {
            // Unsafe: a vector's bits as another's. Safe: both have 16 bytes.
            unsafe unsafeBitCast(codes.vector & mask | ByteLanes(codes.vector & ~mask).shiftedDoubleWords(by: shifts).vector, to: SIMD2<UInt64>.self)
        }
    }

    @unsafe @inline(never)
    private static func write(_ source: UnsafeRawPointer, _ end: Int, distance: Int, _ tables: Tables, _ registers: Registers, _ output: inout Output) {
        // (A local: what's reached through `inout` stays in memory.)
        var writer = Writer(output: output, tables: tables, registers: registers)
        for position in 0..<min(distance, end) { unsafe writer.literal(source.load(fromByteOffset: position, as: UInt8.self)) }
        unsafe parse(source, min(distance, end), end, distance: distance, &writer)
        output = writer.output
    }

    /// Compresses `count` bytes into blocks that end at a byte.
    ///
    /// - Parameters:
    ///   - distance: How far back matches reach: a pixel, 1 to 8 bytes.
    ///   - isLast: Whether the stream ends here.
    ///   - storage: ``tableByteCount`` bytes, aligned for `UInt32`.
    /// - Returns: How many bytes it wrote.
    @unsafe
    static func compress(
        _ source: UnsafeRawPointer, count: Int, distance: Int, isLast: Bool, storage: UnsafeMutableRawPointer, into target: UnsafeMutableRawPointer
    ) -> Int {
        // Unsafe and safe as the type says, all of it.
        let tables = unsafe Tables(storage)
        unsafe tables.counts.update(repeating: 0, count: 286)
        for length in 3...longestMatch { unsafe tables.matches[length] = UInt32(truncatingIfNeeded: lengthSymbol(length).symbol) }
        // All of it if it isn't much, else 1 KB of 8, or fewer: 256 at most.
        let isExact = count <= 32 << 10
        if isExact {
            for position in 0..<min(distance, count) { unsafe tables.counts[Int(source.load(fromByteOffset: position, as: UInt8.self))] &+= 1 }
            unsafe self.count(source, min(distance, count), count, distance: distance, tables)
        } else {
            let step = max(8 << 10, count / 256)
            for start in stride(from: 1 << 10, to: count &- 1 << 10, by: step) { unsafe self.count(source, start, start &+ 1 << 10, distance: distance, tables) }
        }
        let (code, registers) = unsafe makeCodes(tables, distance: distance, isExact: isExact)

        let header = unsafe MutableRawSpan(_unsafeStart: target, byteCount: DeflateBlockCode.maximumHeaderByteCount &+ 64)
        var writer = BitWriter(header)
        code.writeHeader(isFinal: isLast, to: &writer)
        var output = unsafe Output(target: target + writer.byteOffset, bits: writer.pendingBits, count: UInt64(writer.pendingBitCount))
        unsafe write(source, count, distance: distance, tables, registers, &output)
        let end = code.literalCodewords[256]
        // The end of the block, and an empty stored one, which ends at a byte.
        output.add(UInt64(end), UInt64(code.literalLengths[256]))
        if !isLast { output.add(0, 3) }
        output.add(0, (8 &- output.count) & 7)
        if !isLast { output.add(0xFFFF_0000, 32) }
        let byteCount = unsafe target.distance(to: output.target)
        return byteCount <= storedByteCount(count) ? byteCount : unsafe store(source, count: count, isLast: isLast, into: target)
    }

    // MARK: Stored

    static func storedByteCount(_ count: Int) -> Int { count &+ max(1, (count &+ 65534) / 65535) &* 5 }

    /// The bytes as they are, for what doesn't compress. (Stored blocks end at bytes.)
    @unsafe
    private static func store(_ source: UnsafeRawPointer, count: Int, isLast: Bool, into target: UnsafeMutableRawPointer) -> Int {
        // Unsafe and safe as the type says.
        var (from, to) = (0, 0)
        repeat {
            let length = min(65535, count &- from)
            unsafe target.storeBytes(of: isLast && from &+ length == count ? 1 : 0, toByteOffset: to, as: UInt8.self)
            unsafe target.storeBytes(of: (UInt32(length) | ~UInt32(length) &<< 16).littleEndian, toByteOffset: to &+ 1, as: UInt32.self)
            unsafe (target + to + 5).copyMemory(from: source + from, byteCount: length)
            from &+= length
            to &+= 5 &+ length
        } while from < count
        return to
    }
}

private extension UInt16 {
    /// The bits in the opposite order.
    var bitSwapped: UInt16 {
        var (result, rest) = (UInt16(0), self)
        for _ in 0..<16 {
            result = result &<< 1 | rest & 1
            rest &>>= 1
        }
        return result
    }
}
