public import Bytes

// StuffIt's method 3 ("Huffman", classic StuffIt 1.5's): one static Huffman code over bytes, the tree stored first.
//
// The stream, read most significant bit first: the tree, depth first (a 1 bit is a leaf followed by its 8-bit byte; a
// 0 bit a branch, followed by its 0 side and then its 1 side), then one code per byte, walking the tree from the root
// (a 0 bit takes the 0 side). Nothing marks the end: the fork's stated size does.
//
// Written from the format as XADMaster 1.10.8's `XADStuffItHuffmanHandle.m` reads it (format knowledge; the code is
// this module's own), checked against the corpus's CRC-16s.

/// StuffIt's method 3 decoder ("Huffman"), for one fork's compressed data at a time.
///
/// Start each fork with ``reset(decodedSize:)``, then push its compressed bytes through ``transform(_:into:flush:)``.
/// The stream ends at the stated size, with or without `.finish`.
///
/// **Input kept back.** A call consumes whole codes: bytes holding a code it couldn't finish are left unconsumed, to be
/// passed again with more (at most ``maximumUnitByteCount``: the stored tree, 20,479 bits at most).
///
/// **Limits.** The tree has at most 4,095 nodes (2,048 leaves); more throws ``BytesError/invalidValue``. StuffIt's trees
/// can repeat bytes (leaves it never uses: the corpus has trees of over 511 nodes), so 256 leaves aren't a limit. A tree
/// that's a single leaf decodes every byte as it, reading no bits.
///
/// Made once and reused: its memory (25 KiB: the tree and an 8-bit lookup) is allocated at creation, and decoding
/// allocates nothing.
public struct StuffItHuffmanDecoder: ~Copyable {
    /// The most nodes a tree may have: a full tree of 2,048 leaves (a node's 1 side has 15 bits).
    static var maximumNodes: Int { 4095 }
    /// The lookup's width: codes up to this long decode with one load.
    static var primaryBits: Int { 8 }
    /// A leaf in a node or lookup entry: bit 31; the byte in bits 0–7, and in a lookup entry the code's length in bits
    /// 8–15. A branch node holds its 0 side's index in bits 0–15 and its 1 side's in 16–30 (0 until read: the root is
    /// no one's child). A lookup entry without the leaf bit is the branch reached after 8 bits.
    static var leaf: UInt32 { 0x8000_0000 }

    enum Layout {
        static let nodes = 0
        static let primary = 4 * StuffItHuffmanDecoder.maximumNodes
        static let stack = primary + 4 << StuffItHuffmanDecoder.primaryBits
        static let size = stack + 2 * StuffItHuffmanDecoder.maximumNodes
    }

    let workspace = CodecWorkspace(byteCount: Layout.size, zeroed: true)
    var decodedSize = 0
    var produced = 0
    /// Bits of the first byte not yet consumed that were read (the caller passes that byte again).
    var bitOffset = 0
    var treeRead = false
    /// Everything is decoded and delivered.
    public private(set) var isFinished = false

    /// Creates a decoder, allocating its memory.
    public init() {}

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
        produced = 0
        bitOffset = 0
        treeRead = false
        isFinished = decodedSize == 0
    }

    /// Decodes as much of `input` as it can into `output`: ``transform(_:into:flush:)`` with `.none`.
    ///
    /// - Parameters:
    ///   - input: Compressed data, starting with any bytes not consumed last time.
    ///   - output: Receives the fork's bytes.
    /// - Returns: What was consumed and produced, and why it returned: ``TransformStatus/finished`` at the stated size.
    /// - Throws: ``BytesError/invalidValue`` for a tree of more than 4,095 nodes.
    public mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        if isFinished { return TransformProgress(consumed: 0, produced: 0, status: .finished) }
        let nodes = unsafe workspace.pointer(Layout.nodes, as: UInt32.self)
        let primary = unsafe workspace.pointer(Layout.primary, as: UInt32.self)
        let stack = unsafe workspace.pointer(Layout.stack, as: UInt16.self)
        let wanted = decodedSize &- produced
        var position = bitOffset
        var treeRead = treeRead
        let written = try unsafe LZBuffers.with(input, &output, byteCount: min(wanted, output.freeCapacity)) {
            input, count, output, capacity throws(BytesError) -> (Int, Int) in
            if !treeRead {
                guard let end = try unsafe Self.readTree(input, count, from: position, nodes: nodes, stack: stack) else { return (0, 0) }
                unsafe Self.buildPrimary(nodes: nodes, primary: primary)
                position = end
                treeRead = true
            }
            let (end, written) = unsafe Self.decode(input, count, from: position, output, capacity, nodes: nodes, primary: primary)
            position = end
            return (written, written)
        }
        self.treeRead = treeRead
        produced &+= written
        let status: TransformStatus
        if produced == decodedSize {
            isFinished = true
            status = .finished
            // The last code's partly read byte is the stream's too.
            position = (position &+ 7) & ~7
        } else {
            status = output.freeCapacity == 0 ? .needsOutput : .needsInput
        }
        bitOffset = position & 7
        return TransformProgress(consumed: position &>> 3, produced: written, status: status)
    }

    /// Reads the tree from bit `start` of the input: the bit position after it, or `nil` if the input ends first.
    @unsafe
    static func readTree(
        _ input: UnsafeRawPointer, _ count: Int, from start: Int, nodes: UnsafeMutablePointer<UInt32>,
        stack: UnsafeMutablePointer<UInt16>
    ) throws(BytesError) -> Int? {
        let end = count &<< 3
        var bits = BitRegister<MostSignificantFirst>(byteOffset: start &>> 3)
        unsafe bits.refill(from: input, byteCount: count)
        bits.consume(bitCount: start & 7)
        // Unsafe: node and stack accesses. Safe: indexes below `nodeCount`, at most `maximumNodes`; the stack holds the
        // open branches, fewer than the nodes.
        var nodeCount = 1
        var current = 0
        var depth = 0
        outer: while true {
            if bits.bitCount < 9 { unsafe bits.refill(from: input, byteCount: count) }
            if bits.read(bitCount: 1) == 0 {
                // A branch: its 0 side next, its 1 side once that's done.
                guard nodeCount < maximumNodes else {
                    if bits.bitPosition > end { return nil }
                    throw .invalidValue
                }
                unsafe nodes[current] = UInt32(truncatingIfNeeded: nodeCount)
                unsafe stack[depth] = UInt16(truncatingIfNeeded: current)
                depth &+= 1
                current = nodeCount
                nodeCount &+= 1
                continue
            }
            unsafe nodes[current] = leaf | UInt32(truncatingIfNeeded: bits.read(bitCount: 8))
            // Up to the nearest branch whose 1 side is still to read.
            while depth > 0 {
                let parent = Int(unsafe stack[depth &- 1])
                if unsafe nodes[parent] &>> 16 == 0 {
                    guard nodeCount < maximumNodes else {
                        if bits.bitPosition > end { return nil }
                        throw .invalidValue
                    }
                    unsafe nodes[parent] |= UInt32(truncatingIfNeeded: nodeCount) &<< 16
                    current = nodeCount
                    nodeCount &+= 1
                    continue outer
                }
                depth &-= 1
            }
            return bits.bitPosition <= end ? bits.bitPosition : nil
        }
    }

    /// Fills the lookup: for each 8-bit prefix, the leaf its code reaches and the code's length, or the branch it
    /// reaches after 8 bits.
    @unsafe
    static func buildPrimary(nodes: UnsafePointer<UInt32>, primary: UnsafeMutablePointer<UInt32>) {
        // Unsafe: node loads and lookup stores. Safe: a read tree's indexes are its nodes'; 256 lookup entries.
        for index in 0..<(1 << primaryBits) {
            var node = 0
            var length = 0
            while length < primaryBits, unsafe nodes[node] & leaf == 0 {
                let entry = unsafe nodes[node]
                node = Int(index &>> (primaryBits &- 1 &- length) & 1 == 0 ? entry & 0xFFFF : entry &>> 16)
                length &+= 1
            }
            let entry = unsafe nodes[node]
            unsafe primary[index] = entry & leaf != 0 ? entry | UInt32(truncatingIfNeeded: length) &<< 8 : UInt32(truncatingIfNeeded: node)
        }
    }

    /// Decodes codes from bit `start` until `capacity` bytes are written or a code runs past the input.
    ///
    /// - Returns: The bit position after the last whole code, and the bytes written.
    @unsafe @inline(never)
    static func decode(
        _ input: UnsafeRawPointer, _ count: Int, from start: Int, _ output: UnsafeMutableRawPointer, _ capacity: Int,
        nodes: UnsafePointer<UInt32>, primary: UnsafePointer<UInt32>
    ) -> (Int, Int) {
        // Unsafe: input loads, lookup and node loads, output stores. Safe: refills read below `count` (zeros past
        // it); lookup indexes are 8 bits; node indexes are a read tree's; stores below `capacity`.
        let end = count &<< 3
        var bits = BitRegister<MostSignificantFirst>(byteOffset: start &>> 3)
        unsafe bits.refill(from: input, byteCount: count)
        bits.consume(bitCount: start & 7)
        var op = 0
        while op < capacity {
            let mark = bits
            if bits.bitCount < primaryBits { unsafe bits.refill(from: input, byteCount: count) }
            let entry = unsafe primary[Int(truncatingIfNeeded: bits.peek(bitCount: primaryBits))]
            var value = entry
            if likely(entry & leaf != 0) {
                bits.consume(bitCount: Int(truncatingIfNeeded: entry &>> 8 & 0xFF))
            } else {
                bits.consume(bitCount: primaryBits)
                value = unsafe nodes[Int(truncatingIfNeeded: entry)]
                while value & leaf == 0 {
                    if bits.bitCount == 0 { unsafe bits.refill(from: input, byteCount: count) }
                    let side = bits.read(bitCount: 1) == 0 ? value & 0xFFFF : value &>> 16
                    value = unsafe nodes[Int(truncatingIfNeeded: side)]
                }
            }
            // A code read partly from the zeros past the input waits for more.
            if unlikely(bits.bitPosition > end) {
                bits = mark
                break
            }
            unsafe output.storeBytes(of: UInt8(truncatingIfNeeded: value), toByteOffset: op, as: UInt8.self)
            op &+= 1
        }
        return (bits.bitPosition, op)
    }
}

extension StuffItHuffmanDecoder: @unchecked Sendable {}

extension StuffItHuffmanDecoder: ByteTransform {
    /// What decoding throws: a malformed or cut-short stream.
    public typealias Failure = BytesError

    /// 2,561: the most a call keeps back unconsumed, the stored tree (20,479 bits) and a partly read byte before it.
    public static var maximumUnitByteCount: Int { 2561 }

    /// Decodes as much of `input` as it can into `output`: ``decompress(_:into:)`` as a pipeline stage, `.finish`
    /// saying the fork's compressed data ends with `input`.
    ///
    /// - Parameters:
    ///   - input: The fork's next compressed bytes, starting with any not consumed last time.
    ///   - output: Where to append the decoded bytes.
    ///   - flush: `.finish` when `input` ends the fork's compressed data: it then decodes to the end or throws.
    /// - Returns: What was consumed and produced, and why it returned: at `.finish`, ``TransformStatus/finished`` or
    ///   ``TransformStatus/needsOutput``, never ``TransformStatus/needsInput``.
    /// - Throws: As ``decompress(_:into:)``; ``BytesError/insufficientData`` at `.finish` for a stream cut short.
    public mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        let progress = try decompress(input, into: &output)
        if flush == .finish && progress.status == .needsInput { throw .insufficientData }
        return progress
    }
}

extension StuffItHuffmanDecoder: ResettableByteTransform {}
