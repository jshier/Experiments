public import Bytes

// StuffIt's method 5 ("LZAH"): LHarc 1's `-lh1-` coding (Okumura and Yoshizaki's LZHUF): LZ77 over a 4 KiB window, its
// literals and match lengths from one adaptive Huffman code, read most significant bit first.
//
// The adaptive code has 314 symbols: 256 literals, then matches of 3–60 bytes. It starts as a balanced tree of
// frequency 1 everywhere and, after each symbol, adds one to that symbol's frequency and its ancestors', swapping a node
// past those of lower frequency so the tree stays a Huffman tree; when the root's frequency reaches 0x8000, every
// frequency halves (rounding up) and the tree is rebuilt. A match's distance follows the symbol: a fixed code (64
// symbols, 3–8 bits, canonical with the shortest code all zeros) for its high 6 bits, then 6 raw bits; the distance is
// that plus 1. Nothing marks the end: the fork's stated size does.
//
// The window starts as 4,096 spaces, as LHarc's `lh1` and libxad's StuffIt reader start it. XADMaster starts it with
// LArc's `lz5` pattern instead (runs of each byte, ascending and descending bytes, zeros, 110 spaces), which differs only
// for a match reaching more than 110 bytes before the stream's start. The corpus doesn't settle it: no match in its
// seven LZAH forks reaches before the start (zeros decode them all to their CRC-16s too).
//
// Written from the format as XADMaster 1.10.8's `XADLZHDynamicHandle.m` and the libxad code it keeps read it (format
// knowledge; the code is this module's own), checked against the corpus's CRC-16s.

/// StuffIt's method 5 decoder ("LZAH", LHarc's adaptive Huffman), for one fork's compressed data at a time.
///
/// Start each fork with ``reset(decodedSize:)``, then push its compressed bytes through ``transform(_:into:flush:)``.
/// The stream ends at the stated size, with or without `.finish`.
///
/// **Input kept back.** A call consumes whole symbols: bytes holding a symbol it couldn't finish are left unconsumed, to
/// be passed again with more (fewer than ``maximumUnitByteCount``).
///
/// Made once and reused: its memory (about 72 KiB: a 64 KiB window and the adaptive code) is allocated at creation,
/// and decoding allocates nothing.
public struct StuffItLZAHDecoder: ~Copyable {
    /// Literals and match lengths: 256 + 58.
    static var symbols: Int { 314 }
    /// The tree's nodes; the root is the last.
    static var nodes: Int { 2 * 314 - 1 }
    static var root: Int { nodes - 1 }
    /// The frequency at the root that halves every frequency.
    static var maximumFrequency: UInt32 { 0x8000 }
    /// The format's window.
    static var history: Int { 4096 }
    static var longestMatch: Int { 60 }
    /// The window as a linear buffer: decoding runs ahead of delivery; when the next match may not fit, the last 4 KiB
    /// slide back to its start.
    static var windowCapacity: Int { 1 << 16 }

    enum Layout {
        static let window = 0
        /// The frequencies, by node in order (non-decreasing), with a sentinel past the root.
        static let frequencies = StuffItLZAHDecoder.windowCapacity
        /// Each node's children (the first; the second is next to it), or a leaf's symbol plus `nodes`.
        static let children = frequencies + 4 * (StuffItLZAHDecoder.nodes + 1)
        /// Each node's and each leaf's (`nodes + symbol`) parent.
        static let parents = children + 2 * StuffItLZAHDecoder.nodes
        /// The distance code's lookup by the next 8 bits: high bits | length << 8.
        static let distances = parents + 2 * (StuffItLZAHDecoder.nodes + StuffItLZAHDecoder.symbols)
        static let size = distances + 2 * 256
    }

    let workspace = CodecWorkspace(byteCount: Layout.size, zeroed: true)
    var decodedSize = 0
    /// The stream position of the window's start (negative while the initial spaces are in it).
    var base = 0
    /// Where the next byte is decoded to in the window, and where delivery continues from.
    var cursor = 0
    var delivered = 0
    /// Bits of the first byte not yet consumed that were read (the caller passes that byte again).
    var bitOffset = 0
    /// Everything is decoded and delivered.
    public private(set) var isFinished = false

    /// Creates a decoder, allocating its memory and building the distance code's lookup.
    public init() {
        // The distance code's lengths: 1 symbol of 3 bits, 3 of 4, 8 of 5, 12 of 6, 24 of 7, 16 of 8; canonical.
        let distances = unsafe workspace.pointer(Layout.distances, as: UInt16.self)
        var symbol = 0
        var code = 0
        for (length, count) in [(3, 1), (4, 3), (5, 8), (6, 12), (7, 24), (8, 16)] {
            for _ in 0..<count {
                let span = 1 << (8 - length)
                for index in (code * span)..<((code + 1) * span) {
                    // Unsafe: a lookup store. Safe: the canonical codes fill exactly the 256 entries.
                    unsafe distances[index] = UInt16(symbol | length << 8)
                }
                symbol += 1
                code += 1
            }
            code <<= 1
        }
        reset()
    }

    /// Starts a new stream (a fork) of `decodedSize` bytes.
    ///
    /// - Parameter decodedSize: The fork's size, as its header states it.
    /// - Precondition: `decodedSize` isn't negative.
    public mutating func reset(decodedSize: Int) {
        precondition(decodedSize >= 0, "A negative size")
        self.decodedSize = decodedSize
        reset()
    }

    /// Starts a new stream with the last stream's size, allocating nothing.
    public mutating func reset() {
        base = -Self.history
        cursor = Self.history
        delivered = Self.history
        bitOffset = 0
        isFinished = decodedSize == 0
        let window = unsafe workspace.pointer(Layout.window)
        // Unsafe: filling the window's first 4 KiB. Safe: within it.
        unsafe window.initializeMemory(as: UInt8.self, repeating: 0x20, count: Self.history)
        unsafe Self.startTree(
            frequencies: workspace.pointer(Layout.frequencies, as: UInt32.self), children: workspace.pointer(Layout.children, as: UInt16.self),
            parents: workspace.pointer(Layout.parents, as: UInt16.self)
        )
    }

    /// The tree's start: every symbol of frequency 1, paired in order.
    @unsafe
    static func startTree(frequencies: UnsafeMutablePointer<UInt32>, children: UnsafeMutablePointer<UInt16>, parents: UnsafeMutablePointer<UInt16>) {
        // Unsafe: the tree's arrays. Safe: indexes below their sizes (`nodes` + 1, `nodes`, `nodes + symbols`).
        for symbol in 0..<symbols {
            unsafe frequencies[symbol] = 1
            unsafe children[symbol] = UInt16(truncatingIfNeeded: symbol &+ nodes)
            unsafe parents[symbol &+ nodes] = UInt16(truncatingIfNeeded: symbol)
        }
        var child = 0
        for node in symbols..<nodes {
            unsafe frequencies[node] = frequencies[child] &+ frequencies[child &+ 1]
            unsafe children[node] = UInt16(truncatingIfNeeded: child)
            unsafe parents[child] = UInt16(truncatingIfNeeded: node)
            unsafe parents[child &+ 1] = UInt16(truncatingIfNeeded: node)
            child &+= 2
        }
        unsafe frequencies[nodes] = 0xFFFF
        unsafe parents[root] = 0
    }

    /// Decodes as much of `input` as it can into `output`: ``transform(_:into:flush:)`` with `.none`.
    ///
    /// - Parameters:
    ///   - input: Compressed data, starting with any bytes not consumed last time.
    ///   - output: Receives the fork's bytes.
    /// - Returns: What was consumed and produced, and why it returned: ``TransformStatus/finished`` at the stated size.
    public mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        let before = output.byteCount
        var position = bitOffset
        let window = unsafe workspace.pointer(Layout.window)
        let room = Self.windowCapacity &- Self.longestMatch &- LZCopy.overrun
        while true {
            if delivered < deliverable {
                let count = min(deliverable &- delivered, output.freeCapacity)
                // Unsafe: a view of the window's bytes. Safe: `delivered + count` is at most the cursor, within it.
                output.append(copying: unsafe RawSpan(_unsafeStart: window + delivered, byteCount: count))
                delivered &+= count
                if delivered < deliverable { break }
            }
            if base &+ cursor >= decodedSize {
                isFinished = true
                position = (position &+ 7) & ~7
                break
            }
            if cursor > room {
                // Everything is delivered: the last 4 KiB move to the start.
                // Unsafe: a move within the window. Safe: `cursor - history ..< cursor` is within it.
                unsafe window.copyMemory(from: window + (cursor &- Self.history), byteCount: Self.history)
                base &+= cursor &- Self.history
                cursor = Self.history
                delivered = Self.history
            }
            // The stated size as a window index, from stream positions (`decodedSize - base` overflows near `Int.max`).
            let limit = cursor &+ min(room &+ 1 &- cursor, decodedSize &- (base &+ cursor))
            let before = cursor
            let start = position
            let tree = (
                unsafe workspace.pointer(Layout.frequencies, as: UInt32.self), unsafe workspace.pointer(Layout.children, as: UInt16.self),
                unsafe workspace.pointer(Layout.parents, as: UInt16.self), unsafe workspace.pointer(Layout.distances, as: UInt16.self)
            )
            (position, cursor) = input.withUnsafeBytes { buffer in
                // Unsafe: the input's and the tree's memory. Safe: the buffer's own size; the workspace's regions.
                unsafe Self.decode(
                    buffer.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!, buffer.count, from: start, window: window,
                    cursor: before, limit: limit, frequencies: tree.0, children: tree.1, parents: tree.2, distances: tree.3
                )
            }
            if cursor == before { break }
        }
        bitOffset = position & 7
        let produced = output.byteCount &- before
        let status: TransformStatus = isFinished ? .finished : delivered < deliverable ? .needsOutput : .needsInput
        return TransformProgress(consumed: position &>> 3, produced: produced, status: status)
    }

    /// Where the decoded bytes the caller gets end in the window: at the cursor, or the stated size.
    /// (`base + cursor` is a stream position, at least 0, so neither difference overflows.)
    var deliverable: Int { cursor &- max(0, (base &+ cursor) &- decodedSize) }

    /// Decodes symbols from bit `start` into the window until the cursor reaches `limit` or a symbol runs past the input.
    ///
    /// - Returns: The bit position after the last whole symbol, and the cursor.
    @unsafe @inline(never)
    static func decode(
        _ input: UnsafeRawPointer, _ count: Int, from start: Int, window: UnsafeMutableRawPointer, cursor: Int, limit: Int,
        frequencies: UnsafeMutablePointer<UInt32>, children: UnsafeMutablePointer<UInt16>, parents: UnsafeMutablePointer<UInt16>,
        distances: UnsafePointer<UInt16>
    ) -> (Int, Int) {
        // Unsafe: input loads, the tree's and lookup's loads, window stores. Safe: refills read below `count` (zeros
        // past it); tree indexes are the tree's own (below `nodes`, or a leaf's `nodes + symbol`); lookup indexes are 8
        // bits; a match starts at most 4,096 back (the window keeps that much before the cursor) and ends, with its
        // overrun, before the window's end (`limit` is at most `room` + 1).
        let end = count &<< 3
        var bits = BitRegister<MostSignificantFirst>(byteOffset: start &>> 3)
        unsafe bits.refill(from: input, byteCount: count)
        bits.consume(bitCount: start & 7)
        var cursor = cursor
        while cursor < limit {
            let mark = bits
            if bits.bitCount < 32 { unsafe bits.refill(from: input, byteCount: count) }
            var node = Int(unsafe children[root])
            while node < nodes {
                if unlikely(bits.bitCount == 0) { unsafe bits.refill(from: input, byteCount: count) }
                node = Int(unsafe children[node &+ Int(truncatingIfNeeded: bits.read(bitCount: 1))])
            }
            let symbol = node &- nodes
            var distance = 0
            if symbol >= 256 {
                if bits.bitCount < 14 { unsafe bits.refill(from: input, byteCount: count) }
                let entry = Int(unsafe distances[Int(truncatingIfNeeded: bits.peek(bitCount: 8))])
                let length = entry &>> 8
                distance = (entry & 63) &<< 6 | Int(truncatingIfNeeded: bits.peek(bitCount: length &+ 6) & 63)
                bits.consume(bitCount: length &+ 6)
            }
            // A symbol read partly from the zeros past the input waits for more.
            if unlikely(bits.bitPosition > end) {
                bits = mark
                break
            }
            unsafe update(symbol, frequencies: frequencies, children: children, parents: parents)
            if symbol < 256 {
                unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: symbol), toByteOffset: cursor, as: UInt8.self)
                cursor &+= 1
            } else {
                let length = symbol &- 253
                unsafe LZCopy.match(window + cursor, offset: distance &+ 1, count: length)
                cursor &+= length
            }
        }
        return (bits.bitPosition, cursor)
    }

    /// Counts `symbol` once more: its leaf's and its ancestors' frequencies go up, each node swapping with the last of
    /// lower frequency before it, so frequencies stay in order.
    @unsafe @inline(__always)
    static func update(
        _ symbol: Int, frequencies: UnsafeMutablePointer<UInt32>, children: UnsafeMutablePointer<UInt16>, parents: UnsafeMutablePointer<UInt16>
    ) {
        // Unsafe: the tree's arrays. Safe: node indexes below `nodes`, the sentinel at `nodes` stopping the search.
        if unlikely(unsafe frequencies[root] == maximumFrequency) {
            unsafe rebuild(frequencies: frequencies, children: children, parents: parents)
        }
        var node = Int(unsafe parents[symbol &+ nodes])
        repeat {
            unsafe frequencies[node] &+= 1
            let frequency = unsafe frequencies[node]
            var last = node &+ 1
            if unsafe frequency > frequencies[last] {
                repeat { last &+= 1 } while unsafe frequency > frequencies[last]
                last &-= 1
                unsafe frequencies[node] = frequencies[last]
                unsafe frequencies[last] = frequency
                let child = Int(unsafe children[node])
                unsafe parents[child] = UInt16(truncatingIfNeeded: last)
                if child < nodes { unsafe parents[child &+ 1] = UInt16(truncatingIfNeeded: last) }
                let other = Int(unsafe children[last])
                unsafe children[last] = UInt16(truncatingIfNeeded: child)
                unsafe parents[other] = UInt16(truncatingIfNeeded: node)
                if other < nodes { unsafe parents[other &+ 1] = UInt16(truncatingIfNeeded: node) }
                unsafe children[node] = UInt16(truncatingIfNeeded: other)
                node = last
            }
            node = Int(unsafe parents[node])
        } while node != 0
    }

    /// Halves every leaf's frequency (rounding up) and rebuilds the tree from them. Rare: out of line.
    @unsafe @inline(never)
    static func rebuild(frequencies: UnsafeMutablePointer<UInt32>, children: UnsafeMutablePointer<UInt16>, parents: UnsafeMutablePointer<UInt16>) {
        // Unsafe: the tree's arrays. Safe: indexes below `nodes` (moves within `k ..< node + 1`).
        var leaf = 0
        for node in 0..<nodes where unsafe children[node] >= nodes {
            unsafe frequencies[leaf] = (frequencies[node] &+ 1) / 2
            unsafe children[leaf] = children[node]
            leaf &+= 1
        }
        var child = 0
        for node in symbols..<nodes {
            let frequency = unsafe frequencies[child] &+ frequencies[child &+ 1]
            var at = node &- 1
            while unsafe frequency < frequencies[at] { at &-= 1 }
            at &+= 1
            var move = node
            while move > at {
                unsafe frequencies[move] = frequencies[move &- 1]
                unsafe children[move] = children[move &- 1]
                move &-= 1
            }
            unsafe frequencies[at] = frequency
            unsafe children[at] = UInt16(truncatingIfNeeded: child)
            child &+= 2
        }
        for node in 0..<nodes {
            let child = Int(unsafe children[node])
            unsafe parents[child] = UInt16(truncatingIfNeeded: node)
            if child < nodes { unsafe parents[child &+ 1] = UInt16(truncatingIfNeeded: node) }
        }
    }
}

extension StuffItLZAHDecoder: @unchecked Sendable {}

extension StuffItLZAHDecoder: ByteTransform {
    /// What decoding throws: a cut-short stream.
    public typealias Failure = BytesError

    /// 16: the most a call keeps back unconsumed, a symbol (a code of the adaptive tree, whose frequencies, below
    /// 0x8000, keep it within 24 bits, then a distance of up to 14) and a partly read byte before it.
    public static var maximumUnitByteCount: Int { 16 }

    /// Decodes as much of `input` as it can into `output`: ``decompress(_:into:)`` as a pipeline stage, `.finish`
    /// saying the fork's compressed data ends with `input`.
    ///
    /// - Parameters:
    ///   - input: The fork's next compressed bytes, starting with any not consumed last time.
    ///   - output: Where to append the decoded bytes.
    ///   - flush: `.finish` when `input` ends the fork's compressed data: it then decodes to the end or throws.
    /// - Returns: What was consumed and produced, and why it returned: at `.finish`, ``TransformStatus/finished`` or
    ///   ``TransformStatus/needsOutput``, never ``TransformStatus/needsInput``.
    /// - Throws: ``BytesError/insufficientData`` at `.finish` for a stream cut short.
    public mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        let progress = try decompress(input, into: &output)
        if flush == .finish && progress.status == .needsInput { throw .insufficientData }
        return progress
    }
}

extension StuffItLZAHDecoder: ResettableByteTransform {}
