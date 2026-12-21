package import Bytes
#if canImport(Darwin)
internal import Darwin // `log2`, as Google's `FastLog2` calls it.
#elseif canImport(Glibc)
internal import Glibc
#elseif canImport(Musl)
internal import Musl
#endif

// Ported from Google's brotli v1.2.1, `c/enc/compress_fragment_two_pass.c` (`BrotliCompressFragmentTwoPass`), with
// the parts of `c/enc/encode.c` (`BrotliEncoderCompressStreamFast`, `GetHashTable`) and `c/enc/bit_cost.c`
// (`BrotliBitsEntropy`) it runs with at quality 1. The trees it builds and writes are in `HuffmanCodeBuilder.swift`.
//
// Copyright 2015 Google Inc. All Rights Reserved. Distributed under the MIT license:
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
// documentation files (the "Software"), to deal in the Software without restriction, including without limitation the
// rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
// permit persons to whom the Software is furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all copies or substantial portions of the
// Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE
// WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
// COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
// OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

/// Google's quality 1: each piece of input (a "call", at most `1 << windowBits` bytes) compressed on its own, in
/// meta-blocks of up to 128 KB, in two passes per meta-block. The first finds matches with a one-entry hash table
/// (4- or 6-byte hashes, matches at most 256 KB − 16 back, the last distance tried first) and saves the commands and
/// literals; the second builds prefix codes from their histograms and writes them. Nothing carries between calls
/// but the bit position: no history, no last distances.
///
/// Its output is Google's, bit for bit, for the same window bits: Google's quality 1 one-shot
/// (`BrotliEncoderCompress`) is ``compressAll(_:windowBits:into:)``. The stream header says
/// `max(windowBits, 18)` while calls are `1 << windowBits` bytes, so below 18 bits a call's matches could reach past
/// the window the header declares (Google's streams are then still valid only because its calls stay inside their
/// own 2^lgwin bytes); this encoder takes 18 bits and up.
///
/// Memory: buffers sized to the largest call so far, grown, never shrunk: the hash table (2^8–2^17 entries, by the
/// call's size), commands and literals (up to 128 KB of each), the tree nodes, and the staged output. The staged
/// output's bound is Google's: `2 × call + 503` bytes, which covers a call written compressed before the whole-call
/// check rewrites it uncompressed. No allocation per call after the first of a size.
@safe
package struct BrotliFragmentEncoder: ~Copyable {
    /// The longest meta-block: `kCompressFragmentTwoPassBlockSize`.
    static var blockSize: Int { 1 << 17 }
    /// The farthest match: `BROTLI_MAX_BACKWARD_LIMIT(18)`.
    static var maximumDistance: Int { (1 << 18) &- 16 }
    /// The bytes kept from the call's end by the match finder (`BROTLI_WINDOW_GAP`): its 8-byte loads stay inside.
    static var inputMargin: Int { 16 }

    /// The buffers, made on first use: an encoder that never runs (one embedded in another, for inputs it doesn't
    /// take) allocates nothing.
    private var workspace: Workspace?

    /// Creates an encoder; it allocates nothing until its first input.
    package init() {}

    /// Encodes `input` as one Brotli stream at quality 1, as Google's `BrotliEncoderCompress(1, windowBits, …)` does:
    /// the same bytes.
    ///
    /// Google's fallback to a stream of stored blocks when the output exceeds `BrotliEncoderMaxCompressedSize` never
    /// applies here: each call's output is at most its input plus a stored meta-block's header (at most 28 bits) and
    /// the padding to a byte, 5 bytes in all, and calls of 2^18 bytes or more are allowed 4 bytes per 16 KB.
    ///
    /// - Parameters:
    ///   - input: All the data.
    ///   - windowBits: 18 through 24.
    ///   - output: Where to append the stream.
    /// - Throws: ``BytesError/insufficientCapacity`` if the stream doesn't fit (`output` then holds part of it).
    package mutating func compressAll(_ input: RawSpan, windowBits: Int, into output: inout OutputRawSpan) throws(BytesError) {
        precondition((18...24).contains(windowBits), "The fragment encoder's windows are 18 through 24 bits")
        let count = input.byteCount
        guard count > 0 else {
            // Google's empty stream: WBITS 16, ISLAST, ISLASTEMPTY.
            guard output.freeCapacity >= 1 else { throw .insufficientCapacity }
            output.append(6, as: UInt8.self)
            return
        }
        if workspace == nil { workspace = Workspace() }
        // WBITS: `max(windowBits, 18)` in Google's header for qualities 0 and 1.
        workspace!.pendingBits = UInt64(windowBits &- 17) &<< 1 | 1
        workspace!.pendingBitCount = 4
        let callLimit = 1 &<< windowBits
        var position = 0
        repeat {
            let size = min(callLimit, count &- position)
            let isLast = position &+ size == count
            let written = workspace!.compressCall(input, from: position, count: size, isLast: isLast)
            guard output.freeCapacity >= written else { throw .insufficientCapacity }
            output.append(copying: workspace!.staging.span.bytes.extracting(0..<written))
            position &+= size
        } while position < count
    }

    /// Google's `HashTableSize` at quality 1: the smallest power of two from 2^8 that covers the call, at most 2^17.
    static func tableBits(_ count: Int) -> Int {
        var bits = 8
        while bits < 17 && 1 &<< bits < count {
            bits &+= 1
        }
        return bits
    }

    /// The staged output a call of `count` bytes can need (Google's `2 × block + 503`), plus the bit writer's slack.
    static func stagingBound(_ count: Int) -> Int {
        2 &* count &+ 503 &+ 2 &* BitWriter.slack
    }
}

extension BrotliFragmentEncoder {
    /// The encoder's buffers and its pending bits.
    struct Workspace: ~Copyable {
        /// The hash table: call positions (from the call's start), `1 << tableBits(call)` of them used, zeroed per
        /// call.
        var table = UninitializedBuffer<Int32>(count: 0)
        /// The meta-block's commands (Google's 128-symbol command codes, extra bits above bit 8).
        var commands = UninitializedBuffer<UInt32>(count: 0)
        /// The meta-block's literals, in order.
        var literals = StagingBuffer(count: 0)
        /// Tree nodes for `HuffmanCodeBuilder.createTree`.
        var nodes = UninitializedBuffer<UInt64>(count: HuffmanCodeBuilder.treeNodeCount(symbols: 704))
        /// A complex code's run-length codes and their extra bits (`HuffmanCodeBuilder.storeBrotliTree`).
        var runItems = StagingBuffer(count: 704)
        var runExtras = StagingBuffer(count: 704)
        /// The call's output; whole bytes are delivered after each call.
        var staging = StagingBuffer(count: 0)
        /// Bits written but not delivered (fewer than 8 between calls).
        var pendingBits: UInt64 = 0
        var pendingBitCount = 0

        init() {}

        private mutating func reserve(_ count: Int) {
            let tableCount = 1 &<< BrotliFragmentEncoder.tableBits(count)
            if table.count < tableCount { table = UninitializedBuffer(count: tableCount) }
            let blockCount = min(count, BrotliFragmentEncoder.blockSize)
            if commands.count < blockCount { commands = UninitializedBuffer(count: blockCount) }
            if literals.count < blockCount { literals = StagingBuffer(count: blockCount) }
            let stagingCount = BrotliFragmentEncoder.stagingBound(count)
            if staging.count < stagingCount { staging = StagingBuffer(count: stagingCount) }
        }

        /// One call of Google's `BrotliCompressFragmentTwoPass`: `input[start..<start + count]` in meta-blocks,
        /// rewritten as one stored meta-block if that's smaller, then (if `isLast`) the stream's end.
        ///
        /// - Returns: The whole bytes staged; the rest stay pending.
        mutating func compressCall(_ input: RawSpan, from start: Int, count: Int, isLast: Bool) -> Int {
            typealias Encoder = BrotliFragmentEncoder
            reserve(count)
            let tableBits = Encoder.tableBits(count)
            // Unsafe: a fill through the table's pointer. Safe: `reserve` made the table at least `1 << tableBits`
            // entries.
            unsafe table.base.update(repeating: 0, count: 1 &<< tableBits)
            var tableSpan = table.mutableSpan
            var commandSpan = commands.mutableSpan
            var literalSpan = literals.mutableSpan
            var nodeSpan = nodes.mutableSpan
            var itemSpan = runItems.mutableSpan
            var extraSpan = runExtras.mutableSpan
            var stagingSpan = staging.mutableSpan
            let initialBits = pendingBits
            let initialBitCount = pendingBitCount
            var rewind = false
            var byteOffset = 0
            // Unsafe: unchecked flushes, here and in the functions writing codes and commands. Safe: the staging buffer
            // holds `stagingBound(count)` bytes, Google's bound for a call's output, plus the writer's slack.
            do {
                var writer = BitWriter(MutableRawSpan(mutating: &stagingSpan), byteOffset: 0, bits: initialBits, bitCount: initialBitCount)
                var position = start
                let end = start &+ count
                while position < end {
                    let size = min(end &- position, Encoder.blockSize)
                    let found = tableBits <= 15
                        ? Encoder.createCommands4(
                            input, from: position, count: size, callStart: start, callEnd: end, &tableSpan, tableBits: tableBits, &literalSpan, &commandSpan
                        )
                        : Encoder.createCommands6(
                            input, from: position, count: size, callStart: start, callEnd: end, &tableSpan, tableBits: tableBits, &literalSpan, &commandSpan
                        )
                    if Encoder.shouldCompress(input, from: position, count: size, literalCount: found.literals) {
                        Encoder.writeMetablockHeader(size, isUncompressed: false, to: &writer)
                        // No block splits, no contexts: one block type per category, NPOSTFIX 0, NDIRECT 0, context
                        // mode 0, one literal tree, one distance tree.
                        writer.add(0, bitCount: 13)
                        // Unsafe: an unchecked flush, and the meta-block's codes and commands written with them.
                        // Safe: the staging buffer's bound (above) covers the call.
                        unsafe writer.unsafeFlush()
                        unsafe Encoder.storeCommands(
                            literalSpan.span.extracting(0..<found.literals), commandSpan.span.extracting(0..<found.commands), &nodeSpan,
                            items: &itemSpan, extras: &extraSpan, to: &writer
                        )
                    } else {
                        // Few matches and literals of nearly 8 bits of entropy: stored.
                        Encoder.writeUncompressed(input.extracting(position..<(position &+ size)), to: &writer)
                    }
                    position &+= size
                }
                if writer.bitPosition &- initialBitCount > 31 &+ count &<< 3 {
                    rewind = true
                } else {
                    Encoder.finish(isLast: isLast, &writer)
                    byteOffset = writer.byteOffset
                    pendingBits = writer.pendingBits
                    pendingBitCount = writer.pendingBitCount
                }
            }
            if rewind {
                // Larger than one stored meta-block of the whole call: that instead, from where the call started.
                var writer = BitWriter(MutableRawSpan(mutating: &stagingSpan), byteOffset: 0, bits: initialBits, bitCount: initialBitCount)
                Encoder.writeUncompressed(input.extracting(start..<(start &+ count)), to: &writer)
                Encoder.finish(isLast: isLast, &writer)
                byteOffset = writer.byteOffset
                pendingBits = writer.pendingBits
                pendingBitCount = writer.pendingBitCount
            }
            return byteOffset
        }
    }
}

extension BrotliFragmentEncoder {
    /// ISLAST and ISLASTEMPTY, padded to a byte, if this is the stream's last call.
    private static func finish(isLast: Bool, _ writer: inout BitWriter) {
        guard isLast else { return }
        writer.add(0b11, bitCount: 2)
        writer.alignToByte()
    }

    /// Google's `BrotliStoreMetaBlockHeader`: ISLAST 0, MNIBBLES, MLEN − 1, ISUNCOMPRESSED.
    private static func writeMetablockHeader(_ length: Int, isUncompressed: Bool, to writer: inout BitWriter) {
        let nibbles = length <= 1 &<< 16 ? 4 : length <= 1 &<< 20 ? 5 : 6
        writer.add(UInt64(nibbles &- 4) &<< 1, bitCount: 3)
        writer.add(UInt64(length &- 1), bitCount: nibbles &* 4)
        writer.add(isUncompressed ? 1 : 0, bitCount: 1)
        // Unsafe: an unchecked flush. Safe: the staging buffer has room for the call (see `compressCall`).
        unsafe writer.unsafeFlush()
    }

    /// Google's `EmitUncompressedMetaBlock`.
    private static func writeUncompressed(_ bytes: RawSpan, to writer: inout BitWriter) {
        writeMetablockHeader(bytes.byteCount, isUncompressed: true, to: &writer)
        writer.alignToByte()
        writer.write(bytes)
    }

    // MARK: - The first pass

    // Commands are Google's: the low 8 bits a code of a 128-symbol alphabet, the extra bits above. Codes 0–23 are
    // insert lengths, 24–63 copy lengths, 64 the last distance, 80–127 distances; the second pass maps them onto
    // Brotli's insert-and-copy and distance alphabets through the order of its prefix codes.

    @inline(never)
    static func createCommands4(
        _ input: RawSpan, from start: Int, count: Int, callStart: Int, callEnd: Int, _ table: inout MutableSpan<Int32>, tableBits: Int,
        _ literals: inout MutableSpan<UInt8>, _ commands: inout MutableSpan<UInt32>
    ) -> (literals: Int, commands: Int) {
        createCommands(input, from: start, count: count, callStart: callStart, callEnd: callEnd, &table, tableBits: tableBits, minimumMatch: 4, &literals, &commands)
    }

    @inline(never)
    static func createCommands6(
        _ input: RawSpan, from start: Int, count: Int, callStart: Int, callEnd: Int, _ table: inout MutableSpan<Int32>, tableBits: Int,
        _ literals: inout MutableSpan<UInt8>, _ commands: inout MutableSpan<UInt32>
    ) -> (literals: Int, commands: Int) {
        createCommands(input, from: start, count: count, callStart: callStart, callEnd: callEnd, &table, tableBits: tableBits, minimumMatch: 6, &literals, &commands)
    }

    /// Google's `CreateCommands`: matches of at least `minimumMatch` bytes (4 for tables up to 2^15 entries, 6 above)
    /// found with one table entry per hash, skipping ahead faster the longer nothing matches, each match extended and
    /// followed by any match right after it.
    ///
    /// Loads: every 8-byte load is at most at `callEnd - 16`; a match's comparison stops at the meta-block's end.
    @inline(__always)
    static func createCommands(
        _ input: RawSpan, from start: Int, count: Int, callStart: Int, callEnd: Int, _ table: inout MutableSpan<Int32>, tableBits: Int,
        minimumMatch: Int, _ literals: inout MutableSpan<UInt8>, _ commands: inout MutableSpan<UInt32>
    ) -> (literals: Int, commands: Int) {
        let shift = UInt64(64 &- tableBits)
        let end = start &+ count
        var literalCount = 0
        var commandCount = 0
        var nextEmit = start
        if count >= inputMargin {
            // Matches stop `minimumMatch` bytes before the meta-block's end, and 16 before the call's.
            let limit = start &+ min(count &- minimumMatch, callEnd &- start &- inputMargin)
            var position = start &+ 1
            var lastDistance = -1
            var nextHash = hash(input, position, shift: shift, minimumMatch: minimumMatch)
            search: while true {
                var skip: UInt32 = 32
                var nextPosition = position
                var candidate: Int
                // Step 1: find a match, looking at every byte at first, then every second after 32 bytes without
                // one, every third after 32 more, and so on.
                while true {
                    let hash = nextHash
                    let step = Int(skip &>> 5)
                    skip &+= 1
                    position = nextPosition
                    nextPosition = position &+ step
                    if nextPosition > limit { break search }
                    nextHash = Self.hash(input, nextPosition, shift: shift, minimumMatch: minimumMatch)
                    candidate = position &- lastDistance
                    if isMatch(input, position, candidate, minimumMatch: minimumMatch) && candidate < position {
                        store(&table, hash, position &- callStart)
                    } else {
                        candidate = callStart &+ Int(load(table, hash))
                        store(&table, hash, position &- callStart)
                        guard isMatch(input, position, candidate, minimumMatch: minimumMatch) else { continue }
                    }
                    if position &- candidate > maximumDistance { continue }
                    break
                }
                // Step 2: the match, with the literals before it; then any match right after.
                do {
                    let matchStart = position
                    // Unsafe: unchecked loads. Safe: `position < limit <= end - minimumMatch`, so the comparison's
                    // `end - position` bytes are inside the meta-block from both offsets (`candidate < position`).
                    let matched = unsafe input.unsafeCommonPrefixLength(at: position, and: candidate, from: minimumMatch, maxLength: end &- position)
                    let distance = matchStart &- candidate
                    position &+= matched
                    commandCount = emitInsert(matchStart &- nextEmit, &commands, commandCount)
                    literals.copyBytes(from: input.extracting(nextEmit..<matchStart), toByteOffset: literalCount)
                    literalCount &+= matchStart &- nextEmit
                    if distance == lastDistance {
                        commands[commandCount] = 64
                        commandCount &+= 1
                    } else {
                        commandCount = emitDistance(distance, &commands, commandCount)
                        lastDistance = distance
                    }
                    commandCount = emitCopyAfterDistance(matched, &commands, commandCount)
                    nextEmit = position
                    if position >= limit { break search }
                    candidate = insertCopyEnd(input, position, callStart: callStart, &table, shift: shift, minimumMatch: minimumMatch, first: true)
                }
                while position &- candidate <= maximumDistance && isMatch(input, position, candidate, minimumMatch: minimumMatch) {
                    let matchStart = position
                    // Unsafe and safe as above.
                    let matched = unsafe input.unsafeCommonPrefixLength(at: position, and: candidate, from: minimumMatch, maxLength: end &- position)
                    position &+= matched
                    lastDistance = matchStart &- candidate
                    commandCount = emitCopy(matched, &commands, commandCount)
                    commandCount = emitDistance(lastDistance, &commands, commandCount)
                    nextEmit = position
                    if position >= limit { break search }
                    candidate = insertCopyEnd(input, position, callStart: callStart, &table, shift: shift, minimumMatch: minimumMatch, first: false)
                }
                position &+= 1
                nextHash = hash(input, position, shift: shift, minimumMatch: minimumMatch)
            }
        }
        if nextEmit < end {
            commandCount = emitInsert(end &- nextEmit, &commands, commandCount)
            literals.copyBytes(from: input.extracting(nextEmit..<end), toByteOffset: literalCount)
            literalCount &+= end &- nextEmit
        }
        return (literalCount, commandCount)
    }

    @inline(__always)
    static func load(_ table: borrowing MutableSpan<Int32>, _ index: Int) -> Int32 {
        // Unsafe: an unchecked read. Safe: hashes are below `1 << tableBits`, the entries zeroed for the call.
        unsafe table[unchecked: index]
    }

    @inline(__always)
    static func store(_ table: inout MutableSpan<Int32>, _ index: Int, _ value: Int) {
        // Unsafe: an unchecked write. Safe: hashes are below `1 << tableBits`, which the table holds.
        unsafe table[unchecked: index] = Int32(truncatingIfNeeded: value)
    }

    /// Google's `Hash`: the first `minimumMatch` bytes at `position`, times 0x1E35A7BD, the top `tableBits` bits.
    @inline(__always)
    static func hash(_ input: RawSpan, _ position: Int, shift: UInt64, minimumMatch: Int) -> Int {
        hash(WordReads.load64(input, position), offset: 0, shift: shift, minimumMatch: minimumMatch)
    }

    /// Google's `HashBytesAtOffset`.
    @inline(__always)
    static func hash(_ word: UInt64, offset: Int, shift: UInt64, minimumMatch: Int) -> Int {
        let bytes = (word &>> UInt64(8 &* offset)) &<< UInt64(8 &* (8 &- minimumMatch))
        return Int(truncatingIfNeeded: (bytes &* 0x1E35_A7BD) &>> shift)
    }

    /// Google's `IsMatch`.
    @inline(__always)
    static func isMatch(_ input: RawSpan, _ first: Int, _ second: Int, minimumMatch: Int) -> Bool {
        guard WordReads.load32(input, first) == WordReads.load32(input, second) else { return false }
        if minimumMatch == 4 { return true }
        return WordReads.byte(input, first &+ 4) == WordReads.byte(input, second &+ 4)
            && WordReads.byte(input, first &+ 5) == WordReads.byte(input, second &+ 5)
    }

    /// Inserts positions inside the copy that ended at `position` (the last 3, or 5), and `position` itself.
    ///
    /// - Parameter first: Whether this follows the first match of a run. Google's first copy of this code (4-byte
    ///   matches only) hashes the last position at offset 0 again instead of 2; kept, as it changes the output.
    /// - Returns: The table's entry for `position` before it: the next candidate.
    @inline(__always)
    static func insertCopyEnd(
        _ input: RawSpan, _ position: Int, callStart: Int, _ table: inout MutableSpan<Int32>, shift: UInt64, minimumMatch: Int, first: Bool
    ) -> Int {
        let offset = position &- callStart
        let current: Int
        if minimumMatch == 4 {
            let word = WordReads.load64(input, position &- 3)
            current = hash(word, offset: 3, shift: shift, minimumMatch: 4)
            store(&table, hash(word, offset: 0, shift: shift, minimumMatch: 4), offset &- 3)
            store(&table, hash(word, offset: 1, shift: shift, minimumMatch: 4), offset &- 2)
            store(&table, hash(word, offset: first ? 0 : 2, shift: shift, minimumMatch: 4), offset &- 1)
        } else {
            var word = WordReads.load64(input, position &- 5)
            store(&table, hash(word, offset: 0, shift: shift, minimumMatch: 6), offset &- 5)
            store(&table, hash(word, offset: 1, shift: shift, minimumMatch: 6), offset &- 4)
            store(&table, hash(word, offset: 2, shift: shift, minimumMatch: 6), offset &- 3)
            word = WordReads.load64(input, position &- 2)
            current = hash(word, offset: 2, shift: shift, minimumMatch: 6)
            store(&table, hash(word, offset: 0, shift: shift, minimumMatch: 6), offset &- 2)
            store(&table, hash(word, offset: 1, shift: shift, minimumMatch: 6), offset &- 1)
        }
        let candidate = callStart &+ Int(load(table, current))
        store(&table, current, offset)
        return candidate
    }

    @inline(__always)
    static func log2Floor(_ value: Int) -> Int {
        63 &- value.leadingZeroBitCount
    }

    @inline(__always)
    static func append(_ code: Int, extra: Int, _ commands: inout MutableSpan<UInt32>, _ count: Int) -> Int {
        commands[count] = UInt32(truncatingIfNeeded: code | extra &<< 8)
        return count &+ 1
    }

    /// Google's `EmitInsertLen`.
    @inline(__always)
    static func emitInsert(_ length: Int, _ commands: inout MutableSpan<UInt32>, _ count: Int) -> Int {
        if length < 6 { return append(length, extra: 0, &commands, count) }
        if length < 130 {
            let tail = length &- 2
            let bits = log2Floor(tail) &- 1
            let prefix = tail &>> bits
            return append((bits &<< 1) &+ prefix &+ 2, extra: tail &- (prefix &<< bits), &commands, count)
        }
        if length < 2114 {
            let tail = length &- 66
            let bits = log2Floor(tail)
            return append(bits &+ 10, extra: tail &- (1 &<< bits), &commands, count)
        }
        if length < 6210 { return append(21, extra: length &- 2114, &commands, count) }
        if length < 22594 { return append(22, extra: length &- 6210, &commands, count) }
        return append(23, extra: length &- 22594, &commands, count)
    }

    /// Google's `EmitCopyLen`: a copy with a new distance, which follows it.
    @inline(__always)
    static func emitCopy(_ length: Int, _ commands: inout MutableSpan<UInt32>, _ count: Int) -> Int {
        if length < 10 { return append(length &+ 38, extra: 0, &commands, count) }
        if length < 134 {
            let tail = length &- 6
            let bits = log2Floor(tail) &- 1
            let prefix = tail &>> bits
            return append((bits &<< 1) &+ prefix &+ 44, extra: tail &- (prefix &<< bits), &commands, count)
        }
        if length < 2118 {
            let tail = length &- 70
            let bits = log2Floor(tail)
            return append(bits &+ 52, extra: tail &- (1 &<< bits), &commands, count)
        }
        return append(63, extra: length &- 2118, &commands, count)
    }

    /// Google's `EmitCopyLenLastDistance`: a copy at the distance just emitted (or the last one); longer copies are
    /// followed by code 64.
    @inline(__always)
    static func emitCopyAfterDistance(_ length: Int, _ commands: inout MutableSpan<UInt32>, _ count: Int) -> Int {
        if length < 12 { return append(length &+ 20, extra: 0, &commands, count) }
        if length < 72 {
            let tail = length &- 8
            let bits = log2Floor(tail) &- 1
            let prefix = tail &>> bits
            return append((bits &<< 1) &+ prefix &+ 28, extra: tail &- (prefix &<< bits), &commands, count)
        }
        var next: Int
        if length < 136 {
            let tail = length &- 8
            next = append((tail &>> 5) &+ 54, extra: tail & 31, &commands, count)
        } else if length < 2120 {
            let tail = length &- 72
            let bits = log2Floor(tail)
            next = append(bits &+ 52, extra: tail &- (1 &<< bits), &commands, count)
        } else {
            next = append(63, extra: length &- 2120, &commands, count)
        }
        next = append(64, extra: 0, &commands, next)
        return next
    }

    /// Google's `EmitDistance`.
    @inline(__always)
    static func emitDistance(_ distance: Int, _ commands: inout MutableSpan<UInt32>, _ count: Int) -> Int {
        let d = distance &+ 3
        let bits = log2Floor(d) &- 1
        let prefix = (d &>> bits) & 1
        let offset = (2 &+ prefix) &<< bits
        return append(2 &* (bits &- 1) &+ prefix &+ 80, extra: d &- offset, &commands, count)
    }

    // MARK: - Deciding

    /// Google's `ShouldCompress`: true unless the meta-block is at least 98% literals whose entropy, sampled every
    /// 43rd byte, is at least 98% of 8 bits.
    static func shouldCompress(_ input: RawSpan, from start: Int, count: Int, literalCount: Int) -> Bool {
        let corpusSize = Double(count)
        if Double(literalCount) < 0.98 * corpusSize { return true }
        let maximumBits = corpusSize * 8 * 0.98 / 43
        var histogram = InlineArray<256, UInt32>(repeating: 0)
        var offset = 0
        while offset < count {
            histogram[Int(WordReads.byte(input, start &+ offset))] &+= 1
            offset &+= 43
        }
        return bitsEntropy(histogram.span) < maximumBits
    }

    /// Google's `BrotliBitsEntropy`, to the last bit of the `Double`: the same order of operations, Google's `FastLog2`
    /// (a table of `Float`-rounded values below 256, `log2` above), and the multiply-subtracts fused, as clang compiles
    /// Google's `retval -= p * FastLog2(p)` for arm64 (`fmsub`; C's `FP_CONTRACT` is on by default).
    static func bitsEntropy(_ population: Span<UInt32>) -> Double {
        var sum = 0
        var bits = 0.0
        for index in population.indices {
            let count = Int(population[index])
            sum &+= count
            bits.addProduct(-Double(count), fastLog2(count))
        }
        if sum != 0 { bits.addProduct(Double(sum), fastLog2(sum)) }
        // At least one bit per symbol.
        return bits < Double(sum) ? Double(sum) : bits
    }

    /// Google's `FastLog2`.
    static func fastLog2(_ value: Int) -> Double {
        value < 256 ? Double(log2Table[value]) : log2(Double(value))
    }

    // `kBrotliLog2Table`: C `float` literals stored as `double`.
    static let log2Table: [Float] = [
        0.0000000000000000, 0.0000000000000000, 1.0000000000000000, 1.5849625007211563,
        2.0000000000000000, 2.3219280948873622, 2.5849625007211561, 2.8073549220576042,
        3.0000000000000000, 3.1699250014423126, 3.3219280948873626, 3.4594316186372978,
        3.5849625007211565, 3.7004397181410922, 3.8073549220576037, 3.9068905956085187,
        4.0000000000000000, 4.0874628412503400, 4.1699250014423122, 4.2479275134435852,
        4.3219280948873626, 4.3923174227787607, 4.4594316186372973, 4.5235619560570131,
        4.5849625007211570, 4.6438561897747244, 4.7004397181410926, 4.7548875021634691,
        4.8073549220576037, 4.8579809951275728, 4.9068905956085187, 4.9541963103868758,
        5.0000000000000000, 5.0443941193584534, 5.0874628412503400, 5.1292830169449664,
        5.1699250014423122, 5.2094533656289501, 5.2479275134435852, 5.2854022188622487,
        5.3219280948873626, 5.3575520046180838, 5.3923174227787607, 5.4262647547020979,
        5.4594316186372973, 5.4918530963296748, 5.5235619560570131, 5.5545888516776376,
        5.5849625007211570, 5.6147098441152083, 5.6438561897747244, 5.6724253419714961,
        5.7004397181410926, 5.7279204545631996, 5.7548875021634691, 5.7813597135246599,
        5.8073549220576046, 5.8328900141647422, 5.8579809951275719, 5.8826430493618416,
        5.9068905956085187, 5.9307373375628867, 5.9541963103868758, 5.9772799234999168,
        6.0000000000000000, 6.0223678130284544, 6.0443941193584534, 6.0660891904577721,
        6.0874628412503400, 6.1085244567781700, 6.1292830169449672, 6.1497471195046822,
        6.1699250014423122, 6.1898245588800176, 6.2094533656289510, 6.2288186904958804,
        6.2479275134435861, 6.2667865406949019, 6.2854022188622487, 6.3037807481771031,
        6.3219280948873617, 6.3398500028846252, 6.3575520046180847, 6.3750394313469254,
        6.3923174227787598, 6.4093909361377026, 6.4262647547020979, 6.4429434958487288,
        6.4594316186372982, 6.4757334309663976, 6.4918530963296748, 6.5077946401986964,
        6.5235619560570131, 6.5391588111080319, 6.5545888516776376, 6.5698556083309478,
        6.5849625007211561, 6.5999128421871278, 6.6147098441152092, 6.6293566200796095,
        6.6438561897747253, 6.6582114827517955, 6.6724253419714952, 6.6865005271832185,
        6.7004397181410917, 6.7142455176661224, 6.7279204545631988, 6.7414669864011465,
        6.7548875021634691, 6.7681843247769260, 6.7813597135246599, 6.7944158663501062,
        6.8073549220576037, 6.8201789624151887, 6.8328900141647422, 6.8454900509443757,
        6.8579809951275719, 6.8703647195834048, 6.8826430493618416, 6.8948177633079437,
        6.9068905956085187, 6.9188632372745955, 6.9307373375628867, 6.9425145053392399,
        6.9541963103868758, 6.9657842846620879, 6.9772799234999168, 6.9886846867721664,
        7.0000000000000000, 7.0112272554232540, 7.0223678130284544, 7.0334230015374501,
        7.0443941193584534, 7.0552824355011898, 7.0660891904577721, 7.0768155970508317,
        7.0874628412503400, 7.0980320829605272, 7.1085244567781700, 7.1189410727235076,
        7.1292830169449664, 7.1395513523987937, 7.1497471195046822, 7.1598713367783891,
        7.1699250014423130, 7.1799090900149345, 7.1898245588800176, 7.1996723448363644,
        7.2094533656289492, 7.2191685204621621, 7.2288186904958804, 7.2384047393250794,
        7.2479275134435861, 7.2573878426926521, 7.2667865406949019, 7.2761244052742384,
        7.2854022188622487, 7.2946207488916270, 7.3037807481771031, 7.3128829552843557,
        7.3219280948873617, 7.3309168781146177, 7.3398500028846243, 7.3487281542310781,
        7.3575520046180847, 7.3663222142458151, 7.3750394313469254, 7.3837042924740528,
        7.3923174227787607, 7.4008794362821844, 7.4093909361377026, 7.4178525148858991,
        7.4262647547020979, 7.4346282276367255, 7.4429434958487288, 7.4512111118323299,
        7.4594316186372973, 7.4676055500829976, 7.4757334309663976, 7.4838157772642564,
        7.4918530963296748, 7.4998458870832057, 7.5077946401986964, 7.5156998382840436,
        7.5235619560570131, 7.5313814605163119, 7.5391588111080319, 7.5468944598876373,
        7.5545888516776376, 7.5622424242210728, 7.5698556083309478, 7.5774288280357487,
        7.5849625007211561, 7.5924570372680806, 7.5999128421871278, 7.6073303137496113,
        7.6147098441152075, 7.6220518194563764, 7.6293566200796095, 7.6366246205436488,
        7.6438561897747244, 7.6510516911789290, 7.6582114827517955, 7.6653359171851765,
        7.6724253419714952, 7.6794800995054464, 7.6865005271832185, 7.6934869574993252,
        7.7004397181410926, 7.7073591320808825, 7.7142455176661224, 7.7210991887071856,
        7.7279204545631996, 7.7347096202258392, 7.7414669864011465, 7.7481928495894596,
        7.7548875021634691, 7.7615512324444795, 7.7681843247769260, 7.7747870596011737,
        7.7813597135246608, 7.7879025593914317, 7.7944158663501062, 7.8008998999203047,
        7.8073549220576037, 7.8137811912170374, 7.8201789624151887, 7.8265484872909159,
        7.8328900141647422, 7.8392037880969445, 7.8454900509443757, 7.8517490414160571,
        7.8579809951275719, 7.8641861446542798, 7.8703647195834048, 7.8765169465650002,
        7.8826430493618425, 7.8887432488982601, 7.8948177633079446, 7.9008668079807496,
        7.9068905956085187, 7.9128893362299619, 7.9188632372745955, 7.9248125036057813,
        7.9307373375628867, 7.9366379390025719, 7.9425145053392399, 7.9483672315846778,
        7.9541963103868758, 7.9600019320680806, 7.9657842846620870, 7.9715435539507720,
        7.9772799234999168, 7.9829935746943104, 7.9886846867721664, 7.9943534368588578,
    ]

    // MARK: - The second pass

    /// Google's `StoreCommands`: the literal code (`BrotliBuildAndStoreHuffmanTreeFast`, depths at most 14), the
    /// command and distance codes, then the commands with their literals.
    ///
    /// Unsafe: unchecked flushes. The caller keeps room for the meta-block (Google's bound) plus `BitWriter.slack`.
    @unsafe
    static func storeCommands(
        _ literals: Span<UInt8>, _ commands: Span<UInt32>, _ nodes: inout MutableSpan<UInt64>, items: inout MutableSpan<UInt8>,
        extras: inout MutableSpan<UInt8>, to writer: inout BitWriter
    ) {
        var literalHistogram = InlineArray<256, UInt32>(repeating: 0)
        for index in literals.indices {
            literalHistogram[Int(literals[index])] &+= 1
        }
        var literalDepths = InlineArray<256, UInt8>(repeating: 0)
        var literalCodewords = InlineArray<256, UInt32>(repeating: 0)
        do {
            var depthSpan = literalDepths.mutableSpan
            var codewordSpan = literalCodewords.mutableSpan
            // Unsafe: unchecked flushes, here and below. Safe: the caller keeps room for the meta-block (this
            // function's contract), which includes its codes.
            unsafe HuffmanCodeBuilder.storeBrotliTreeFast(
                literalHistogram.span, total: literals.count, symbolBits: 8, nodes: &nodes, depths: &depthSpan, codewords: &codewordSpan, to: &writer
            )
        }
        var commandHistogram = InlineArray<128, UInt32>(repeating: 0)
        for index in commands.indices {
            commandHistogram[Int(commands[index] & 0xFF)] &+= 1
        }
        // Google's: as if each of these were used once more, so their codes exist.
        commandHistogram[1] &+= 1
        commandHistogram[2] &+= 1
        commandHistogram[64] &+= 1
        commandHistogram[84] &+= 1
        var commandDepths = InlineArray<128, UInt8>(repeating: 0)
        var commandCodewords = InlineArray<128, UInt32>(repeating: 0)
        do {
            var depthSpan = commandDepths.mutableSpan
            var codewordSpan = commandCodewords.mutableSpan
            unsafe storeCommandCodes(commandHistogram.span, &depthSpan, &codewordSpan, &nodes, items: &items, extras: &extras, to: &writer)
        }
        // Unsafe: unchecked flushes and lookups. Safe: room as above; the tables cover every literal and code (see
        // `writeCommands`).
        unsafe writeCommands(
            literals, commands, literalDepths.span, literalCodewords.span, commandDepths.span, commandCodewords.span, to: &writer
        )
    }

    /// The commands and their literals.
    ///
    /// The codes come as spans: `InlineArray` parameters (`borrowing`) were copied with `memcpy` on every access.
    @unsafe @inline(never)
    static func writeCommands(
        _ literals: Span<UInt8>, _ commands: Span<UInt32>, _ literalDepths: Span<UInt8>, _ literalCodewords: Span<UInt32>,
        _ commandDepths: Span<UInt8>, _ commandCodewords: Span<UInt32>, to writer: inout BitWriter
    ) {
        // `kNumExtraBits` and `kInsertOffset`.
        let extraBitTable: InlineArray<128, UInt8> = [
            0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 12, 14, 24, 0, 0, 0, 0, 0, 0, 0, 0,
            1, 1, 2, 2, 3, 3, 4, 4, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 24,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8,
            9, 9, 10, 10, 11, 11, 12, 12, 13, 13, 14, 14, 15, 15, 16, 16, 17, 17, 18, 18, 19, 19, 20, 20, 21, 21, 22, 22, 23, 23, 24, 24,
        ]
        let insertOffsetTable: InlineArray<24, UInt32> = [
            0, 1, 2, 3, 4, 5, 6, 8, 10, 14, 18, 26, 34, 50, 66, 98, 130, 194, 322, 578, 1090, 2114, 6210, 22594,
        ]
        let extraBits = extraBitTable.span
        let insertOffsets = insertOffsetTable.span
        // The tables' lookups below are unchecked: literals index 256 entries, codes (the low byte, from the
        // `emit` functions) 128, insert codes 24.
        precondition(literalDepths.count >= 256 && literalCodewords.count >= 256 && commandDepths.count >= 128 && commandCodewords.count >= 128)
        var literal = 0
        for index in commands.indices {
            let command = commands[index]
            let code = Int(command & 0x7F)
            let extra = command &>> 8
            // Unsafe: unchecked lookups. Safe: `code` is below 128 (masked; the `emit` functions make only codes below
            // 128), the tables' size.
            unsafe writer.add(UInt64(commandCodewords[unchecked: code]), bitCount: Int(commandDepths[unchecked: code]))
            unsafe writer.add(UInt64(extra), bitCount: Int(extraBits[unchecked: code]))
            unsafe writer.unsafeFlush()
            guard code < 24 else { continue }
            // Unsafe: an unchecked lookup. Safe: `code < 24`, the table's size.
            var remaining = unsafe Int(insertOffsets[unchecked: code] &+ extra)
            // The command's literals are in the buffer (checked once per command; then unchecked reads).
            precondition(remaining <= literals.count &- literal, "Brotli fragment: commands past their literals")
            // At most 14 bits a literal: four per flush.
            while remaining >= 4 {
                for offset in 0..<4 {
                    // Unsafe: unchecked reads. Safe: the precondition above covers `literal + offset`; symbols are
                    // bytes, below the tables' 256.
                    let symbol = unsafe Int(literals[unchecked: literal &+ offset])
                    unsafe writer.add(UInt64(literalCodewords[unchecked: symbol]), bitCount: Int(literalDepths[unchecked: symbol]))
                }
                unsafe writer.unsafeFlush()
                literal &+= 4
                remaining &-= 4
            }
            while remaining > 0 {
                // Unsafe and safe as above.
                let symbol = unsafe Int(literals[unchecked: literal])
                unsafe writer.add(UInt64(literalCodewords[unchecked: symbol]), bitCount: Int(literalDepths[unchecked: symbol]))
                literal &+= 1
                remaining &-= 1
            }
            unsafe writer.unsafeFlush()
        }
    }

    /// Google's `BuildAndStoreCommandPrefixCode`: the command codes (0–63, depths at most 15) and distance codes
    /// (64–127, at most 14), written as Brotli's 704-symbol insert-and-copy alphabet and 64-symbol distance alphabet.
    ///
    /// The 64 command codes are Brotli symbols in another order: insert codes 0–23 are symbols 128 + 8i (0–7), 256 +
    /// 8i (8–15), 448 + 8i (16–23), with copy code 0 and the explicit distance; copy codes 24–63 are symbols 0–7, 64–71,
    /// 128–135, 192–199, 384–391 (insert code 0). Their codewords are assigned in Brotli's order, then put back.
    /// (Symbols 128–135 hold both insert codes and copy codes 40–47; the insert codes win, as in Google's.)
    @unsafe
    static func storeCommandCodes(
        _ histogram: Span<UInt32>, _ depths: inout MutableSpan<UInt8>, _ codewords: inout MutableSpan<UInt32>, _ nodes: inout MutableSpan<UInt64>,
        items: inout MutableSpan<UInt8>, extras: inout MutableSpan<UInt8>, to writer: inout BitWriter
    ) {
        // The distance codes' depths and codewords apart, then copied up to 64–127.
        var distanceDepths = InlineArray<64, UInt8>(repeating: 0)
        var distanceCodewords = InlineArray<64, UInt32>(repeating: 0)
        do {
            HuffmanCodeBuilder.createTree(histogram.extracting(0..<64), maximumDepth: 15, breaksTies: true, nodes: &nodes, depths: &depths)
            var depthSpan = distanceDepths.mutableSpan
            var codewordSpan = distanceCodewords.mutableSpan
            HuffmanCodeBuilder.createTree(histogram.extracting(64..<128), maximumDepth: 14, breaksTies: true, nodes: &nodes, depths: &depthSpan)
            HuffmanCodeBuilder.canonicalCodewords(depthSpan.span, &codewordSpan)
        }
        for i in 0..<64 {
            depths[64 &+ i] = distanceDepths[i]
            codewords[64 &+ i] = distanceCodewords[i]
        }
        // The command codes in Brotli's symbol order, for their codewords.
        var ordered = InlineArray<64, UInt8>(repeating: 0)
        for i in 0..<24 {
            ordered[i] = depths[24 &+ i]
        }
        for i in 0..<8 {
            ordered[24 &+ i] = depths[i]
            ordered[32 &+ i] = depths[48 &+ i]
            ordered[40 &+ i] = depths[8 &+ i]
            ordered[48 &+ i] = depths[56 &+ i]
            ordered[56 &+ i] = depths[16 &+ i]
        }
        var orderedCodewords = InlineArray<64, UInt32>(repeating: 0)
        do {
            var span = orderedCodewords.mutableSpan
            HuffmanCodeBuilder.canonicalCodewords(ordered.span, &span)
        }
        for i in 0..<8 {
            codewords[i] = orderedCodewords[24 &+ i]
            codewords[8 &+ i] = orderedCodewords[40 &+ i]
            codewords[16 &+ i] = orderedCodewords[56 &+ i]
            codewords[48 &+ i] = orderedCodewords[32 &+ i]
            codewords[56 &+ i] = orderedCodewords[48 &+ i]
        }
        for i in 0..<24 {
            codewords[24 &+ i] = orderedCodewords[i]
        }
        // The insert-and-copy alphabet's depths.
        var full = InlineArray<704, UInt8>(repeating: 0)
        for i in 0..<8 {
            full[i] = depths[24 &+ i]
            full[64 &+ i] = depths[32 &+ i]
            full[128 &+ i] = depths[40 &+ i]
            full[192 &+ i] = depths[48 &+ i]
            full[384 &+ i] = depths[56 &+ i]
        }
        for i in 0..<8 {
            full[128 &+ 8 &* i] = depths[i]
            full[256 &+ 8 &* i] = depths[8 &+ i]
            full[448 &+ 8 &* i] = depths[16 &+ i]
        }
        // Unsafe: unchecked flushes. Safe: the caller keeps room for the meta-block, codes included (this function's
        // contract).
        unsafe HuffmanCodeBuilder.storeBrotliTree(full.span, nodes: &nodes, items: &items, extras: &extras, to: &writer)
        unsafe HuffmanCodeBuilder.storeBrotliTree(distanceDepths.span, nodes: &nodes, items: &items, extras: &extras, to: &writer)
    }
}
