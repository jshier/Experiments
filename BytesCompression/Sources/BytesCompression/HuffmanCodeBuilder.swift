internal import Bytes

/// Builds length-limited canonical Huffman codes from symbol frequencies, for the DEFLATE and Brotli
/// encoders.
///
/// libdeflate's algorithm (`make_huffman_code`): sort the used symbols by frequency with a counting sort,
/// build the tree in place in the sorted array (two queues, leaves and internal nodes, no heap), compute the
/// depth of each leaf, and limit lengths with a heuristic that keeps the code complete: when a leaf would be
/// too deep, it is placed at the deepest level that still has a free slot. Not optimal in the package-merge
/// sense, but close, and linear after the sort.
enum HuffmanCodeBuilder {
    /// Bits of each packed entry holding the symbol; the frequency, or later a node's parent and then its
    /// depth, goes above them.
    static var symbolBits: UInt32 { 10 }
    static var symbolMask: UInt32 { (1 << symbolBits) - 1 }

    /// The most symbols an alphabet can have: Brotli's insert-and-copy alphabet.
    static var maximumSymbols: Int { 704 }

    /// Computes code lengths and codewords for `frequencies`.
    ///
    /// Symbols with frequency 0 get length 0. If fewer than two symbols are used, two get 1-bit codes
    /// (the used one, if any, and symbol 0 or 1), as DEFLATE requires a complete code.
    ///
    /// - Parameters:
    ///   - frequencies: How often each symbol occurs; at most ``maximumSymbols``, each below 2^22.
    ///   - maximumLength: The longest code allowed, 1 through 15; it must fit every used symbol.
    ///   - lengths: Receives each symbol's code length; as long as `frequencies`.
    ///   - codewords: Receives each symbol's codeword, bit-reversed (least significant bit first, as DEFLATE
    ///     and Brotli write them); as long as `frequencies`. Also the scratch space.
    static func build(
        frequencies: Span<UInt32>, maximumLength: Int, lengths: inout MutableSpan<UInt8>, codewords: inout MutableSpan<UInt32>
    ) {
        let count = frequencies.count
        precondition(count <= maximumSymbols && lengths.count >= count && codewords.count >= count)
        let used = sortSymbols(frequencies, &lengths, &codewords)
        if used < 2 {
            let symbol = used == 1 ? Int(codewords[0] & symbolMask) : 0
            let other = symbol == 0 ? 1 : 0
            for index in 0..<count {
                lengths[index] = 0
            }
            lengths[symbol] = 1
            lengths[other] = 1
            for index in 0..<count {
                codewords[index] = 0
            }
            codewords[max(symbol, other)] = 1
            return
        }
        buildTree(&codewords, used)
        // A literal, not `init(repeating:)`, whose closure stayed out of line.
        var lengthCounts: InlineArray<16, Int> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        computeLengthCounts(&codewords, root: used &- 2, &lengthCounts, maximumLength)
        assignCodewords(&codewords, &lengths, lengthCounts, maximumLength, count)
    }

    /// Sorts the used symbols by increasing frequency, then symbol, into `sorted` as `frequency << 10 |
    /// symbol`, and zeroes the lengths of unused symbols.
    ///
    /// A counting sort with about `count / 4` buckets; the last bucket, for the most frequent symbols, gets
    /// a heap sort.
    ///
    /// - Returns: The number of used symbols.
    private static func sortSymbols(_ frequencies: Span<UInt32>, _ lengths: inout MutableSpan<UInt8>, _ sorted: inout MutableSpan<UInt32>) -> Int {
        let count = frequencies.count
        let bucketCount = ((count &+ 3) / 4 &+ 3) & ~3
        var buckets = InlineArray<180, Int>(repeating: 0) // At least `bucketCount`: 176 for 704 symbols.
        for symbol in 0..<count {
            buckets[min(Int(frequencies[symbol]), bucketCount &- 1)] &+= 1
        }
        // Bucket starts; bucket 0 (unused symbols) gets none.
        var used = 0
        for bucket in 1..<bucketCount {
            let size = buckets[bucket]
            buckets[bucket] = used
            used &+= size
        }
        for symbol in 0..<count {
            let frequency = frequencies[symbol]
            if frequency == 0 {
                lengths[symbol] = 0
            } else {
                let bucket = min(Int(frequency), bucketCount &- 1)
                sorted[buckets[bucket]] = UInt32(symbol) | frequency &<< symbolBits
                buckets[bucket] &+= 1
            }
        }
        // After filling, `buckets[b]` is the end of bucket b: the last bucket runs from the end of the one
        // before it to the end.
        let lastStart = buckets[bucketCount &- 2]
        heapSort(&sorted, from: lastStart, to: used)
        return used
    }

    /// Sorts `array[start..<end]` in place, ascending.
    private static func heapSort(_ array: inout MutableSpan<UInt32>, from start: Int, to end: Int) {
        let count = end &- start
        guard count > 1 else { return }
        func siftDown(_ root: Int, _ size: Int) {
            var parent = root
            let value = array[start &+ parent]
            while true {
                var child = parent &* 2 &+ 1
                if child >= size { break }
                if child &+ 1 < size, array[start &+ child &+ 1] > array[start &+ child] { child &+= 1 }
                if value >= array[start &+ child] { break }
                array[start &+ parent] = array[start &+ child]
                parent = child
            }
            array[start &+ parent] = value
        }
        var index = count / 2
        while index > 0 {
            index &-= 1
            siftDown(index, count)
        }
        var size = count
        while size > 1 {
            size &-= 1
            array.swapAt(start, start &+ size)
            siftDown(0, size)
        }
    }

    /// Builds the Huffman tree in `nodes`, whose first `count` entries are the used symbols sorted by
    /// frequency. Afterwards entry `i < count - 1` is internal node `i` (the root is `count - 2`): its
    /// frequency, then its parent's index, in the bits above the symbol, which stays in place so the
    /// sorted symbol order survives.
    private static func buildTree(_ nodes: inout MutableSpan<UInt32>, _ count: Int) {
        let frequencyMask = ~symbolMask
        let last = count &- 1
        var leaf = 0 // Next unused leaf.
        var branch = 0 // Next unused internal node.
        var next = 0 // Next internal node to create.
        repeat {
            let frequency: UInt32
            if leaf &+ 1 <= last && (branch == next || nodes[leaf &+ 1] & frequencyMask <= nodes[branch] & frequencyMask) {
                // Two leaves.
                frequency = (nodes[leaf] & frequencyMask) &+ (nodes[leaf &+ 1] & frequencyMask)
                leaf &+= 2
            } else if branch &+ 2 <= next && (leaf > last || nodes[branch &+ 1] & frequencyMask < nodes[leaf] & frequencyMask) {
                // Two internal nodes.
                frequency = (nodes[branch] & frequencyMask) &+ (nodes[branch &+ 1] & frequencyMask)
                nodes[branch] = UInt32(next) &<< symbolBits | nodes[branch] & symbolMask
                nodes[branch &+ 1] = UInt32(next) &<< symbolBits | nodes[branch &+ 1] & symbolMask
                branch &+= 2
            } else {
                // A leaf and an internal node.
                frequency = (nodes[leaf] & frequencyMask) &+ (nodes[branch] & frequencyMask)
                nodes[branch] = UInt32(next) &<< symbolBits | nodes[branch] & symbolMask
                leaf &+= 1
                branch &+= 1
            }
            nodes[next] = frequency | nodes[next] & symbolMask
            next &+= 1
        } while next < last
    }

    /// Counts the leaves at each depth, limiting depth to `maximumLength`, from the tree's internal nodes
    /// (each internal node at depth `d` turns one slot at `d` into two at `d + 1`).
    private static func computeLengthCounts(
        _ nodes: inout MutableSpan<UInt32>, root: Int, _ lengthCounts: inout InlineArray<16, Int>, _ maximumLength: Int
    ) {
        lengthCounts[1] = 2
        nodes[root] &= symbolMask // Depth 0.
        var node = root &- 1
        while node >= 0 {
            let parent = Int(nodes[node] &>> symbolBits)
            let parentDepth = Int(nodes[parent] &>> symbolBits)
            var depth = parentDepth &+ 1
            nodes[node] = nodes[node] & symbolMask | UInt32(depth) &<< symbolBits
            if depth >= maximumLength {
                // Too deep: use the deepest level with a free slot instead, keeping the code complete.
                depth = maximumLength
                repeat {
                    depth &-= 1
                } while lengthCounts[depth] == 0
            }
            lengthCounts[depth] &-= 1
            lengthCounts[depth &+ 1] &+= 2
            node &-= 1
        }
    }

    /// Gives the least frequent symbols the longest codes, then assigns canonical codewords, bit-reversed.
    private static func assignCodewords(
        _ nodes: inout MutableSpan<UInt32>, _ lengths: inout MutableSpan<UInt8>, _ lengthCounts: InlineArray<16, Int>,
        _ maximumLength: Int, _ count: Int
    ) {
        var index = 0
        var length = maximumLength
        while length >= 1 {
            for _ in 0..<lengthCounts[length] {
                lengths[Int(nodes[index] & symbolMask)] = UInt8(length)
                index &+= 1
            }
            length &-= 1
        }
        assignCanonicalCodewords(lengths.span, lengthCounts: lengthCounts, maximumLength: maximumLength, into: &nodes, count: count)
    }

    /// Assigns canonical codewords, bit-reversed, for code lengths (DEFLATE's fixed codes, and codes read or
    /// built elsewhere).
    ///
    /// - Parameters:
    ///   - lengths: Each symbol's code length, at most 15; 0 for unused symbols.
    ///   - codewords: Receives each symbol's codeword; as long as `lengths`.
    static func canonicalCodewords(_ lengths: Span<UInt8>, _ codewords: inout MutableSpan<UInt32>) {
        // Literals, not `init(repeating:)`, whose closure stayed out of line.
        var lengthCounts: InlineArray<16, Int> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        for index in lengths.indices {
            lengthCounts[Int(lengths[index])] &+= 1
        }
        lengthCounts[0] = 0
        assignCanonicalCodewords(lengths, lengthCounts: lengthCounts, maximumLength: 15, into: &codewords, count: lengths.count)
    }

    /// Assigns the canonical codewords (RFC 1951, 3.2.2), bit-reversed: shorter codes first, and in symbol order
    /// within a length.
    ///
    /// - Parameters:
    ///   - lengths: Each symbol's code length, at most `maximumLength`.
    ///   - lengthCounts: How many symbols have each length from 1 (entry 0 is ignored).
    ///   - codewords: Receives the first `count` symbols' codewords.
    @inline(__always)
    private static func assignCanonicalCodewords(
        _ lengths: Span<UInt8>, lengthCounts: InlineArray<16, Int>, maximumLength: Int, into codewords: inout MutableSpan<UInt32>,
        count: Int
    ) {
        var nextCode: InlineArray<16, UInt32> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        if maximumLength >= 2 {
            for length in 2...maximumLength {
                nextCode[length] = (nextCode[length &- 1] &+ UInt32(lengthCounts[length &- 1])) &<< 1
            }
        }
        for symbol in 0..<count {
            let length = Int(lengths[symbol])
            codewords[symbol] = reversed(nextCode[length], length: length)
            nextCode[length] &+= 1
        }
    }

    /// `code`'s low `length` bits in reverse order.
    @inline(__always)
    static func reversed(_ code: UInt32, length: Int) -> UInt32 {
        length == 0 ? 0 : code.bitReversed &>> UInt32(32 &- length)
    }
}

// MARK: - Google's trees

// Ported from Google's brotli v1.2.1, `c/enc/entropy_encode.c` (`BrotliCreateHuffmanTree`, `BrotliSetDepth`,
// `SortHuffmanTreeItems`, `BrotliWriteHuffmanTree`, `DecideOverRleUse`) and `c/enc/brotli_bit_stream.c`
// (`BrotliStoreHuffmanTree`, `BrotliBuildAndStoreHuffmanTreeFast`).
//
// Copyright 2010–2015 Google Inc. All Rights Reserved. Distributed under the MIT license:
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

/// Google's construction, a second algorithm beside ``HuffmanCodeBuilder/build(frequencies:maximumLength:lengths:codewords:)``
/// (not a mode of it): Brotli's fragment encoder (quality 1) reproduces Google's output bit for bit, so it builds its
/// trees as Google does. A real tree (two queues, leaves first on ties), its
/// depths read off it, and, when one is too deep, every count raised to at least 1, 2, 4, … and the tree rebuilt.
/// The ties make it different codes from ``build(frequencies:maximumLength:lengths:codewords:)``'s, not just
/// different lengths.
///
/// Nodes are packed in a `UInt64`: the count in the high 32 bits, the left child's index (-1 for a leaf) in bits
/// 16–31, the right child's index (or a leaf's symbol) in bits 0–15.
extension HuffmanCodeBuilder {
    /// The nodes ``createTree(_:maximumDepth:breaksTies:nodes:depths:)`` needs for `symbols` used symbols.
    static func treeNodeCount(symbols: Int) -> Int {
        2 &* symbols &+ 1
    }

    @inline(__always)
    static func node(count: UInt32, left: Int, right: Int) -> UInt64 {
        UInt64(count) &<< 32 | UInt64(UInt16(truncatingIfNeeded: left)) &<< 16 | UInt64(UInt16(truncatingIfNeeded: right))
    }

    @inline(__always)
    static func nodeCount(_ node: UInt64) -> UInt32 {
        UInt32(truncatingIfNeeded: node &>> 32)
    }

    @inline(__always)
    static func nodeLeft(_ node: UInt64) -> Int {
        Int(Int16(truncatingIfNeeded: node &>> 16))
    }

    @inline(__always)
    static func nodeRight(_ node: UInt64) -> Int {
        Int(Int16(truncatingIfNeeded: node))
    }

    /// Google's `BrotliCreateHuffmanTree`: sets the depth of every symbol whose count isn't 0, at most `maximumDepth`;
    /// leaves the others' alone. A single used symbol gets depth 1.
    ///
    /// - Parameters:
    ///   - counts: Each symbol's count; at most 704 symbols, at least one count not 0.
    ///   - maximumDepth: 1 through 15.
    ///   - breaksTies: Whether equal counts sort by symbol, higher first (`BrotliCreateHuffmanTree`), or stay as the
    ///     sort leaves them (`BrotliBuildAndStoreHuffmanTreeFast`, whose sort compares only counts).
    ///   - nodes: Scratch: at least ``treeNodeCount(symbols:)`` entries for the used symbols.
    ///   - depths: Receives the depths; as long as `counts`.
    static func createTree(
        _ counts: Span<UInt32>, maximumDepth: Int, breaksTies: Bool, nodes: inout MutableSpan<UInt64>, depths: inout MutableSpan<UInt8>
    ) {
        let sentinel = node(count: .max, left: -1, right: -1)
        var countLimit: UInt32 = 1
        while true {
            var n = 0
            var symbol = counts.count
            while symbol != 0 {
                symbol &-= 1
                let count = counts[symbol]
                if count != 0 {
                    nodes[n] = node(count: max(count, countLimit), left: -1, right: symbol)
                    n &+= 1
                }
            }
            if n <= 1 {
                if n == 1 { depths[nodeRight(nodes[0])] = 1 }
                return
            }
            if breaksTies {
                sortNodes(&nodes, n, breaksTies: true)
            } else {
                sortNodes(&nodes, n, breaksTies: false)
            }
            // Leaves in [0, n), a sentinel at n, parents from n + 1 (ascending as they're made), a sentinel after
            // the last.
            nodes[n] = sentinel
            nodes[n &+ 1] = sentinel
            var leaf = 0
            var branch = n &+ 1
            var remaining = n &- 1
            while remaining != 0 {
                let left: Int
                if nodeCount(nodes[leaf]) <= nodeCount(nodes[branch]) {
                    left = leaf
                    leaf &+= 1
                } else {
                    left = branch
                    branch &+= 1
                }
                let right: Int
                if nodeCount(nodes[leaf]) <= nodeCount(nodes[branch]) {
                    right = leaf
                    leaf &+= 1
                } else {
                    right = branch
                    branch &+= 1
                }
                let parent = 2 &* n &- remaining
                nodes[parent] = node(count: nodeCount(nodes[left]) &+ nodeCount(nodes[right]), left: left, right: right)
                nodes[parent &+ 1] = sentinel
                remaining &-= 1
            }
            if setDepths(root: 2 &* n &- 1, nodes.span, &depths, maximumDepth: maximumDepth) { return }
            countLimit &*= 2
        }
    }

    /// Whether `a` sorts before `b`: the smaller count first, then (if `breaksTies`) the higher symbol.
    @inline(__always)
    private static func precedes(_ a: UInt64, _ b: UInt64, breaksTies: Bool) -> Bool {
        let first = nodeCount(a)
        let second = nodeCount(b)
        guard breaksTies, first == second else { return first < second }
        return nodeRight(a) > nodeRight(b)
    }

    /// Google's `SortHuffmanTreeItems`: an insertion sort below 13 items, a Shell sort above. Not stable: without
    /// `breaksTies`, equal counts end in the order this sort leaves them, which Google's output depends on.
    @inline(__always)
    private static func sortNodes(_ nodes: inout MutableSpan<UInt64>, _ n: Int, breaksTies: Bool) {
        if n < 13 {
            var i = 1
            while i < n {
                let item = nodes[i]
                var k = i
                var j = i &- 1
                while precedes(item, nodes[j], breaksTies: breaksTies) {
                    nodes[k] = nodes[j]
                    k = j
                    if j == 0 { break }
                    j &-= 1
                }
                nodes[k] = item
                i &+= 1
            }
            return
        }
        let gaps: InlineArray<6, Int> = [132, 57, 23, 10, 4, 1]
        var g = n < 57 ? 2 : 0
        while g < 6 {
            let gap = gaps[g]
            var i = gap
            while i < n {
                var j = i
                let item = nodes[i]
                while j >= gap && precedes(item, nodes[j &- gap], breaksTies: breaksTies) {
                    nodes[j] = nodes[j &- gap]
                    j &-= gap
                }
                nodes[j] = item
                i &+= 1
            }
            g &+= 1
        }
    }

    /// Google's `BrotliSetDepth`: each leaf's depth under `root`, walking the tree with a stack.
    ///
    /// - Returns: False if a leaf is deeper than `maximumDepth` (some depths are then written).
    private static func setDepths(root: Int, _ nodes: Span<UInt64>, _ depths: inout MutableSpan<UInt8>, maximumDepth: Int) -> Bool {
        var stack: InlineArray<16, Int> = [-1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1]
        var level = 0
        var index = root
        while true {
            let node = nodes[index]
            let left = nodeLeft(node)
            if left >= 0 {
                level &+= 1
                if level > maximumDepth { return false }
                stack[level] = nodeRight(node)
                index = left
                continue
            }
            depths[nodeRight(node)] = UInt8(level)
            while level >= 0 && stack[level] == -1 {
                level &-= 1
            }
            if level < 0 { return true }
            index = stack[level]
            stack[level] = -1
        }
    }

    // MARK: Writing Brotli's prefix codes

    /// Google's `BrotliStoreHuffmanTree`: Brotli's complex prefix code (RFC 7932, 3.5) for `depths`, the lengths
    /// run-length coded (`BrotliWriteHuffmanTree`, with `DecideOverRleUse`) and those codes' own code built by
    /// ``createTree(_:maximumDepth:breaksTies:nodes:depths:)``.
    ///
    /// Unsafe flushes: the caller keeps room for the code (at most about 1 KB for 704 symbols) plus
    /// `BitWriter.slack`.
    ///
    /// - Parameters:
    ///   - depths: Each symbol's depth, at most 15; at most 704 symbols, some not 0.
    ///   - nodes: Scratch for ``createTree(_:maximumDepth:breaksTies:nodes:depths:)``, at least 37 entries.
    ///   - items: Scratch for the run-length codes, as long as `depths` (written before read: no zeroing).
    ///   - extras: Scratch for their extra bits, as long as `depths`.
    @unsafe
    static func storeBrotliTree(
        _ depths: Span<UInt8>, nodes: inout MutableSpan<UInt64>, items: inout MutableSpan<UInt8>, extras: inout MutableSpan<UInt8>,
        to writer: inout BitWriter
    ) {
        let (itemCount, histogram) = brotliRunLengths(depths, items: &items, extras: &extras)
        // Literals, not `init(repeating:)`, whose closure stayed out of line.
        var codeDepths: InlineArray<18, UInt8> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        var codeBits: InlineArray<18, UInt32> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        do {
            var depthSpan = codeDepths.mutableSpan
            var bitSpan = codeBits.mutableSpan
            createTree(histogram.span, maximumDepth: 5, breaksTies: true, nodes: &nodes, depths: &depthSpan)
            canonicalCodewords(depthSpan.span, &bitSpan)
        }
        // Unsafe: unchecked flushes. Safe: this function's caller keeps room for the code, as its contract says.
        unsafe writeBrotliTree(
            items: items.span.extracting(0..<itemCount), extras: extras.span.extracting(0..<itemCount), codeLengths: codeDepths.span,
            codewords: codeBits.span, to: &writer
        )
    }

    /// Writes a complex prefix code (RFC 7932, 3.5) from its run-length items (``brotliRunLengths(_:items:extras:)``)
    /// and their code: the code's lengths in RFC 7932's order with the fixed code
    /// (`StoreHuffmanTreeOfHuffmanTreeToBitMask`), then each item's codeword and extra bits. Both of Brotli's encoders
    /// write their complex codes here; they build the code-length code differently (the fragment encoder as Google's
    /// `BrotliCreateHuffmanTree` does, the engine with ``build(frequencies:maximumLength:lengths:codewords:)``).
    ///
    /// Unsafe flushes: the caller keeps room for the code (at most about 1 KB for 704 symbols) plus `BitWriter.slack`.
    ///
    /// - Parameters:
    ///   - items: The run-length items, codes 0–17.
    ///   - extras: Each item's extra bits (repeat codes 16 and 17).
    ///   - codeLengths: The 18 codes' lengths, at most 5; a code used alone has length 1 (its items then take no bits).
    ///   - codewords: The 18 codes' codewords, bit-reversed.
    @unsafe
    static func writeBrotliTree(
        items: Span<UInt8>, extras: Span<UInt8>, codeLengths: Span<UInt8>, codewords: Span<UInt32>, to writer: inout BitWriter
    ) {
        precondition(codeLengths.count == 18 && codewords.count == 18 && extras.count == items.count)
        var used = 0
        for code in 0..<18 where codeLengths[code] != 0 {
            used &+= 1
        }
        let order: InlineArray<18, UInt8> = [1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15]
        let fixedCodes: InlineArray<6, UInt8> = [0, 7, 3, 2, 1, 15]
        let fixedLengths: InlineArray<6, UInt8> = [2, 4, 3, 2, 2, 4]
        var stored = 18
        if used > 1 {
            while stored > 0 && codeLengths[Int(order[stored &- 1])] == 0 {
                stored &-= 1
            }
        }
        var skip = 0
        if codeLengths[Int(order[0])] == 0 && codeLengths[Int(order[1])] == 0 {
            skip = codeLengths[Int(order[2])] == 0 ? 3 : 2
        }
        writer.add(UInt64(skip), bitCount: 2)
        for position in skip..<stored {
            let length = Int(codeLengths[Int(order[position])])
            writer.add(UInt64(fixedCodes[length]), bitCount: Int(fixedLengths[length]))
            // Unsafe: an unchecked flush. Safe: the caller keeps room for the code (this function's contract).
            if position & 7 == 7 { unsafe writer.unsafeFlush() }
        }
        // Unsafe: as above.
        unsafe writer.unsafeFlush()
        // One code used: sent as length 1, its items then take no bits.
        let itemsTakeBits = used > 1
        for index in items.indices {
            let code = Int(items[index])
            writer.add(UInt64(codewords[code]), bitCount: itemsTakeBits ? Int(codeLengths[code]) : 0)
            if code == 16 { writer.add(UInt64(extras[index]), bitCount: 2) }
            if code == 17 { writer.add(UInt64(extras[index]), bitCount: 3) }
            // Unsafe: as above.
            unsafe writer.unsafeFlush()
        }
    }

    /// Google's `BrotliWriteHuffmanTree`: `depths` as code-length codes, runs as repeat codes 16 and 17 where
    /// `DecideOverRleUse` finds they pay (only for alphabets over 50 symbols), trailing zeros dropped.
    ///
    /// - Parameters:
    ///   - depths: Each symbol's code length, at most 15.
    ///   - items: Receives the codes 0–17; as long as `depths` (written before read: no zeroing).
    ///   - extras: Receives each code's extra bits; as long as `depths`.
    /// - Returns: How many items, and how many of each code.
    static func brotliRunLengths(
        _ depths: Span<UInt8>, items: inout MutableSpan<UInt8>, extras: inout MutableSpan<UInt8>
    ) -> (count: Int, histogram: InlineArray<18, UInt32>) {
        var itemCount = 0
        writeRunLengths(depths, &items, &extras, &itemCount)
        // A literal, not `init(repeating:)`, whose closure stayed out of line.
        var histogram: InlineArray<18, UInt32> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        for index in 0..<itemCount {
            histogram[Int(items[index])] &+= 1
        }
        return (itemCount, histogram)
    }

    private static func writeRunLengths(
        _ depths: Span<UInt8>, _ items: inout MutableSpan<UInt8>, _ extras: inout MutableSpan<UInt8>, _ itemCount: inout Int
    ) {
        var end = depths.count
        while end > 0 && depths[end &- 1] == 0 {
            end &-= 1
        }
        var runsForValues = false
        var runsForZeros = false
        if depths.count > 50 {
            var zeroRuns = 0
            var zeroRunCount = 1
            var valueRuns = 0
            var valueRunCount = 1
            var index = 0
            while index < end {
                let value = depths[index]
                var run = 1
                while index &+ run < end && depths[index &+ run] == value {
                    run &+= 1
                }
                if run >= 3 && value == 0 {
                    zeroRuns &+= run
                    zeroRunCount &+= 1
                }
                if run >= 4 && value != 0 {
                    valueRuns &+= run
                    valueRunCount &+= 1
                }
                index &+= run
            }
            runsForValues = valueRuns > valueRunCount &* 2
            runsForZeros = zeroRuns > zeroRunCount &* 2
        }
        var previous: UInt8 = 8
        var index = 0
        while index < end {
            let value = depths[index]
            var run = 1
            if (value != 0 && runsForValues) || (value == 0 && runsForZeros) {
                while index &+ run < end && depths[index &+ run] == value {
                    run &+= 1
                }
            }
            if value == 0 {
                appendZeros(run, &items, &extras, &itemCount)
            } else {
                appendValues(previous: previous, value, run, &items, &extras, &itemCount)
                previous = value
            }
            index &+= run
        }
    }

    /// Google's `BrotliWriteHuffmanTreeRepetitions`.
    private static func appendValues(
        previous: UInt8, _ value: UInt8, _ count: Int, _ items: inout MutableSpan<UInt8>, _ extras: inout MutableSpan<UInt8>,
        _ itemCount: inout Int
    ) {
        var repetitions = count
        if previous != value {
            append(value, 0, &items, &extras, &itemCount)
            repetitions &-= 1
        }
        if repetitions == 7 {
            append(value, 0, &items, &extras, &itemCount)
            repetitions &-= 1
        }
        if repetitions < 3 {
            for _ in 0..<repetitions {
                append(value, 0, &items, &extras, &itemCount)
            }
        } else {
            appendRepeats(16, repetitions &- 3, extraBits: 2, &items, &extras, &itemCount)
        }
    }

    /// Google's `BrotliWriteHuffmanTreeRepetitionsZeros`.
    private static func appendZeros(_ count: Int, _ items: inout MutableSpan<UInt8>, _ extras: inout MutableSpan<UInt8>, _ itemCount: inout Int) {
        var repetitions = count
        if repetitions == 11 {
            append(0, 0, &items, &extras, &itemCount)
            repetitions &-= 1
        }
        if repetitions < 3 {
            for _ in 0..<repetitions {
                append(0, 0, &items, &extras, &itemCount)
            }
        } else {
            appendRepeats(17, repetitions &- 3, extraBits: 3, &items, &extras, &itemCount)
        }
    }

    @inline(__always)
    private static func append(_ item: UInt8, _ extra: UInt8, _ items: inout MutableSpan<UInt8>, _ extras: inout MutableSpan<UInt8>, _ itemCount: inout Int) {
        items[itemCount] = item
        extras[itemCount] = extra
        itemCount &+= 1
    }

    /// Repeat codes for `repetitions` (the run less 3): each code's count builds on the one before (times 4, or 8
    /// for zeros, plus its own), so the most significant digit goes first.
    private static func appendRepeats(
        _ code: UInt8, _ repetitions: Int, extraBits: Int, _ items: inout MutableSpan<UInt8>, _ extras: inout MutableSpan<UInt8>,
        _ itemCount: inout Int
    ) {
        let first = itemCount
        var remaining = repetitions
        while true {
            append(code, UInt8(remaining & ((1 &<< extraBits) &- 1)), &items, &extras, &itemCount)
            remaining &>>= extraBits
            if remaining == 0 { break }
            remaining &-= 1
        }
        var low = first
        var high = itemCount &- 1
        while low < high {
            items.swapAt(low, high)
            extras.swapAt(low, high)
            low &+= 1
            high &-= 1
        }
    }

    /// Google's `BrotliBuildAndStoreHuffmanTreeFast`: a prefix code for `histogram` (depths at most 14), written
    /// simple for up to 4 used symbols, otherwise complex with a fixed code-length code and the run lengths always
    /// coded as runs.
    ///
    /// Unsafe flushes: the caller keeps room for the code (at most about 300 bytes for 256 symbols) plus
    /// `BitWriter.slack`.
    ///
    /// - Parameters:
    ///   - histogram: Each symbol's count; up to 256 symbols.
    ///   - total: The counts' sum.
    ///   - symbolBits: A simple code's symbol width: 8 for literals.
    ///   - nodes: Scratch, at least ``treeNodeCount(symbols:)`` of the alphabet.
    ///   - depths: Receives the used symbols' depths; as long as `histogram`.
    ///   - codewords: Receives the used symbols' codewords, bit-reversed; as long as `histogram`.
    @unsafe
    static func storeBrotliTreeFast(
        _ histogram: Span<UInt32>, total: Int, symbolBits: Int, nodes: inout MutableSpan<UInt64>, depths: inout MutableSpan<UInt8>,
        codewords: inout MutableSpan<UInt32>, to writer: inout BitWriter
    ) {
        // Unsafe in this function: unchecked flushes. Safe: the caller keeps room for the code (this function's
        // contract), and no flush comes more than 56 bits after the last.
        var count = 0
        var symbols: InlineArray<4, Int> = [0, 0, 0, 0]
        var length = 0
        var remaining = total
        while remaining != 0 {
            let symbolCount = Int(histogram[length])
            if symbolCount != 0 {
                if count < 4 { symbols[count] = length }
                count &+= 1
                remaining &-= symbolCount
            }
            length &+= 1
        }
        if count <= 1 {
            writer.add(1, bitCount: 4)
            writer.add(UInt64(symbols[0]), bitCount: symbolBits)
            // Unsafe: see above.
            unsafe writer.unsafeFlush()
            depths[symbols[0]] = 0
            codewords[symbols[0]] = 0
            return
        }
        for index in 0..<length {
            depths[index] = 0
        }
        createTree(histogram.extracting(0..<length), maximumDepth: 14, breaksTies: false, nodes: &nodes, depths: &depths)
        canonicalCodewords(depths.span.extracting(0..<length), &codewords)
        if count <= 4 {
            // Simple: HSKIP 1, NSYM - 1, the symbols by depth.
            writer.add(1 | UInt64(count &- 1) &<< 2, bitCount: 4)
            for i in 0..<count {
                for j in (i &+ 1)..<count where depths[symbols[j]] < depths[symbols[i]] {
                    symbols.swapAt(i, j)
                }
            }
            for i in 0..<count {
                writer.add(UInt64(symbols[i]), bitCount: symbolBits)
                // Unsafe: see above.
                unsafe writer.unsafeFlush()
            }
            if count == 4 {
                writer.add(depths[symbols[0]] == 1 ? 1 : 0, bitCount: 1) // Tree select.
            }
            // Unsafe: see above.
            unsafe writer.unsafeFlush()
            return
        }
        // Complex, with Google's static code-length code (`StoreStaticCodeLengthCode`): HSKIP 0 and its lengths.
        writer.add(0xFF_5555_5554, bitCount: 40)
        // Unsafe: see above.
        unsafe writer.unsafeFlush()
        var previous: UInt8 = 8
        var index = 0
        while index < length {
            let value = depths[index]
            var run = 1
            while index &+ run < length && depths[index &+ run] == value {
                run &+= 1
            }
            index &+= run
            if value == 0 {
                // `kZeroRepsBits`/`kZeroRepsDepth`: the codes `BrotliWriteHuffmanTreeRepetitionsZeros` makes.
                if run == 11 {
                    writeStaticCodeLength(0, to: &writer)
                    run &-= 1
                }
                if run < 3 {
                    for _ in 0..<run {
                        writeStaticCodeLength(0, to: &writer)
                    }
                } else {
                    writeStaticRepeats(17, run &- 3, extraBits: 3, to: &writer)
                }
            } else {
                if previous != value {
                    writeStaticCodeLength(value, to: &writer)
                    run &-= 1
                }
                if run < 3 {
                    for _ in 0..<run {
                        writeStaticCodeLength(value, to: &writer)
                    }
                } else {
                    // `kNonZeroRepsBits`/`kNonZeroRepsDepth`: repeat codes without the 7 case.
                    writeStaticRepeats(16, run &- 3, extraBits: 2, to: &writer)
                }
                previous = value
            }
        }
    }

    /// A code-length code in Google's static code (`kCodeLengthBits`, `kCodeLengthDepth`).
    @inline(__always)
    private static func writeStaticCodeLength(_ code: UInt8, to writer: inout BitWriter) {
        let bits: InlineArray<18, UInt8> = [0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 15, 31, 0, 11, 7]
        let depths: InlineArray<18, UInt8> = [4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 5, 5, 0, 4, 4]
        writer.add(UInt64(bits[Int(code)]), bitCount: Int(depths[Int(code)]))
        // Unsafe: an unchecked flush. Safe: the callers keep room for the code they write.
        unsafe writer.unsafeFlush()
    }

    /// Repeat code `code` (16 or 17) for `repetitions` in the static code, digits most significant first.
    private static func writeStaticRepeats(_ code: UInt8, _ repetitions: Int, extraBits: Int, to writer: inout BitWriter) {
        var digits: InlineArray<8, UInt8> = [0, 0, 0, 0, 0, 0, 0, 0]
        var digitCount = 0
        var remaining = repetitions
        while true {
            digits[digitCount] = UInt8(remaining & ((1 &<< extraBits) &- 1))
            digitCount &+= 1
            remaining &>>= extraBits
            if remaining == 0 { break }
            remaining &-= 1
        }
        while digitCount > 0 {
            digitCount &-= 1
            writeStaticCodeLength(code, to: &writer)
            writer.add(UInt64(digits[digitCount]), bitCount: extraBits)
        }
    }
}
