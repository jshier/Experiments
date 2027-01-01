internal import Bytes

// Meta-blocks with several block types a category and literals modeled by context: qualities 4 and up.
//
// 1. The commands are counted in one pass, each category (literals, commands, distances) cut into blocks where its
//    statistics change: Google's greedy splitter (`BlockSplitterFinishBlock`). A block of at least so many symbols
//    starts a new type, continues the type before last, or is added to the last one, whichever its entropy says.
// 2. Literals are counted by Google's 13 static contexts (`kStaticContextMapComplexUTF8`: what kind of byte came before)
//    at once. Google chooses 1, 2, or 13 contexts from samples and codes each alone; here the histograms of all types and
//    contexts are clustered by what their codes would cost, so data without contexts ends with one code a type, or one.
// 3. The header is written, then, if all of it is smaller than the data stored, the commands.
//
// The memory is one workspace of fixed regions. Every index into it is bounded by construction: symbols by their
// alphabets, types and trees by the limits below, blocks by the symbols a meta-block can have over the smallest block.

/// A meta-block's scratch: histograms, blocks, codes. Made at the first meta-block that needs it, and kept.
@safe
struct BrotliMetablockWorkspace: ~Copyable {
    static var contexts: Int { 13 }
    static var literalTypes: Int { 19 }
    static var commandTypes: Int { 16 }
    static var distanceTypes: Int { 16 }
    /// The most prefix codes for literals: clusters of `literalTypes * contexts` histograms.
    static var literalTrees: Int { 48 }
    /// Blocks a category: a meta-block's bytes over the smallest block (512 symbols), and one.
    static var blocks: Int { BrotliEngine.splitMetablockLength / 512 &+ 2 }

    static var literalWidth: Int { contexts &* 256 }
    static var commandWidth: Int { 704 }
    static var distanceWidth: Int { 64 }

    // The regions' offsets, in bytes. Each category's histograms: its types, the block being counted, and two sums.
    static var literalHistograms: Int { 0 }
    static var commandHistograms: Int { literalHistograms &+ (literalTypes &+ 3) &* literalWidth &* 4 }
    static var distanceHistograms: Int { commandHistograms &+ (commandTypes &+ 3) &* commandWidth &* 4 }
    /// Each tree's codewords and lengths, `length << 16 | codeword`.
    static var literalCodes: Int { distanceHistograms &+ (distanceTypes &+ 3) &* distanceWidth &* 4 }
    static var commandCodes: Int { literalCodes &+ literalTrees &* 256 &* 4 }
    static var distanceCodes: Int { commandCodes &+ commandTypes &* commandWidth &* 4 }
    /// Each block's switch, `count << 56 | bits`; then its length and type: three categories of each.
    static var switches: Int { distanceCodes &+ distanceTypes &* distanceWidth &* 4 }
    static var lengths: Int { switches &+ 3 &* blocks &* 8 }
    static var types: Int { lengths &+ 3 &* blocks &* 4 }
    /// A literal's static context, times 256, by the class of the byte before the previous one and the previous byte.
    static var contextOffsets: Int { (types &+ 3 &* blocks &+ 7) & ~7 }
    /// A byte's class as the one before the previous, times 256.
    static var contextRows: Int { contextOffsets &+ 1024 &* 2 }
    static var byteCount: Int { contextRows &+ 256 &* 2 }

    private var memory = GrowableWorkspace()

    /// The memory, allocated and its context tables filled on the first call.
    mutating func prepare() -> UnsafeMutableRawPointer {
        if let base = unsafe memory.base { return unsafe base }
        memory.reserve(Self.byteCount, zeroed: false)
        // Unsafe: the allocation just made, and typed pointers into it. Safe: it holds `byteCount` bytes, the two tables at its end.
        let base = unsafe memory.base!
        let offsets = unsafe (base + Self.contextOffsets).bindMemory(to: UInt16.self, capacity: 1024)
        let rows = unsafe (base + Self.contextRows).bindMemory(to: UInt16.self, capacity: 256)
        let map = Self.staticContexts
        let lookup = brotliContextLookup // A local to borrow from, once.
        for byte in 0..<256 {
            // The UTF-8 mode's tables: the previous byte's part, then the class (0 to 3) of the one before it.
            unsafe rows[byte] = UInt16(lookup[Self.contextMode &* 512 &+ 256 &+ byte]) &<< 8
            for row in 0..<4 {
                unsafe offsets[row &* 256 &+ byte] = UInt16(map[Int(lookup[Self.contextMode &* 512 &+ byte]) | row]) &<< 8
            }
        }
        return unsafe base
    }

    /// UTF-8 (RFC 7932, 7.1).
    static var contextMode: Int { 2 }

    /// Google's `kStaticContextMapComplexUTF8`: the 64 contexts of the UTF-8 mode in 13 groups.
    static var staticContexts: InlineArray<64, UInt8> {
        [
            11, 11, 12, 12, 0, 0, 0, 0, 1, 1, 9, 9, 2, 2, 2, 2, 1, 1, 1, 1, 8, 3, 3, 3, 1, 1, 1, 1, 2, 2, 2, 2,
            8, 4, 4, 4, 8, 7, 4, 4, 8, 0, 0, 0, 3, 3, 3, 3, 5, 5, 10, 5, 5, 5, 10, 5, 6, 6, 6, 6, 6, 6, 6, 6,
        ]
    }
}

/// What a histogram costs, in bits.
enum BrotliHistogram {
    /// `Σ n log2 n` of 4 counts a step, and their sum, over `count` counts (a multiple of 4) of `a`, or of `a + b`.
    ///
    /// log2 is the exponent plus a polynomial over the significand (within 1e-4). Counts are below 2^23.
    @inline(__always)
    private static func sums(
        _ a: UnsafePointer<UInt32>, _ b: UnsafePointer<UInt32>, isSum: Bool, count: Int, countsUsed: Bool
    ) -> (weighted: Float, total: Int, used: Int) {
        var weighted = SIMD4<Float>.zero
        var total = SIMD4<UInt32>.zero
        var used = SIMD4<UInt32>.zero
        var index = 0
        // 2^23 as a float's bits: or'ed with a count below 2^23, the float 2^23 plus the count.
        let bias = SIMD4<UInt32>(repeating: 0x4B00_0000)
        let biasValue = SIMD4<Float>(repeating: 8_388_608)
        let exponentBias = SIMD4<Float>(repeating: 8_388_608 + 127)
        let significandMask = SIMD4<UInt32>(repeating: 0x007F_FFFF)
        let one = SIMD4<UInt32>(repeating: 0x3F80_0000)
        let c4 = SIMD4<Float>(repeating: -0.056_570_851)
        let c3 = SIMD4<Float>(repeating: 0.447_179_55)
        let c2 = SIMD4<Float>(repeating: -1.469_956_8)
        let c1 = SIMD4<Float>(repeating: 2.821_202_6)
        let c0 = SIMD4<Float>(repeating: -1.741_793_9)
        while index < count {
            // Unsafe: unchecked loads of 4 counts. Safe: `index + 4 <= count`, a multiple of 4, which the histograms hold.
            var counts = unsafe UnsafeRawPointer(a + index).loadUnaligned(as: SIMD4<UInt32>.self)
            if isSum { counts &+= unsafe UnsafeRawPointer(b + index).loadUnaligned(as: SIMD4<UInt32>.self) }
            total &+= counts
            if countsUsed { used &+= unsafe unsafeBitCast(counts .!= SIMD4<UInt32>.zero, to: SIMD4<UInt32>.self) }
            // Unsafe: bit patterns between vectors of one size. Safe: any bits are an integer, and a float.
            let value = unsafe unsafeBitCast(counts | bias, to: SIMD4<Float>.self) - biasValue
            let bits = unsafe unsafeBitCast(value, to: SIMD4<UInt32>.self)
            let exponent = unsafe unsafeBitCast((bits &>> SIMD4<UInt32>(repeating: 23)) | bias, to: SIMD4<Float>.self) - exponentBias
            let m = unsafe unsafeBitCast(bits & significandMask | one, to: SIMD4<Float>.self)
            var log = c4
            log = c3.addingProduct(log, m)
            log = c2.addingProduct(log, m)
            log = c1.addingProduct(log, m)
            log = c0.addingProduct(log, m)
            weighted.addProduct(value, exponent + log)
            index &+= 4
        }
        return (weighted.sum(), Int(total.wrappedSum()), Int(truncatingIfNeeded: 0 &- Int32(bitPattern: used.wrappedSum())))
    }

    /// Shannon's bits for `total` symbols, at least one each (Google's `BitsEntropy`).
    @inline(__always)
    private static func bits(weighted: Float, total: Int) -> Float {
        guard total > 0 else { return 0 }
        let n = Float(total)
        return max(n * Float(BrotliEngine.log2(Double(total))) - weighted, n)
    }

    /// The bits of the symbols `counts` counts.
    @inline(never)
    static func bits(_ counts: UnsafePointer<UInt32>, count: Int) -> Float {
        let sums = unsafe sums(counts, counts, isSum: false, count: count, countsUsed: false)
        return bits(weighted: sums.weighted, total: sums.total)
    }

    /// The same for the sum of two histograms.
    @inline(never)
    static func bits(_ a: UnsafePointer<UInt32>, plus b: UnsafePointer<UInt32>, count: Int) -> Float {
        let sums = unsafe sums(a, b, isSum: true, count: count, countsUsed: false)
        return bits(weighted: sums.weighted, total: sums.total)
    }

    /// The bits of the symbols and, about, of their code's description; 0 for none.
    @inline(never)
    static func codedBits(_ counts: UnsafePointer<UInt32>, count: Int) -> Float {
        let sums = unsafe sums(counts, counts, isSum: false, count: count, countsUsed: true)
        return sums.total == 0 ? 0 : bits(weighted: sums.weighted, total: sums.total) + description(used: sums.used)
    }

    @inline(never)
    static func codedBits(_ a: UnsafePointer<UInt32>, plus b: UnsafePointer<UInt32>, count: Int) -> Float {
        let sums = unsafe sums(a, b, isSum: true, count: count, countsUsed: true)
        return bits(weighted: sums.weighted, total: sums.total) + description(used: sums.used)
    }

    /// A literal code's description, about: 5 bits a used symbol, fewer where most are used (their lengths come in runs), and its code-length code.
    @inline(__always)
    private static func description(used: Int) -> Float { 40 + min(5 * Float(used), 400) }

    /// Adds `b` to `a`.
    static func add(_ b: UnsafePointer<UInt32>, to a: UnsafeMutablePointer<UInt32>, count: Int) {
        var index = 0
        while index < count {
            // Unsafe and safe as in `sums`.
            unsafe a[index] &+= b[index]
            index &+= 1
        }
    }
}

/// One category's blocks, found greedily as its symbols are counted.
@safe
struct BrotliBlockSplitter {
    /// `maximumTypes + 1` sets of `width` counts: a type's each, then the block's being counted; and two for sums.
    let histograms: UnsafeMutablePointer<UInt32>
    /// Each block's type and length, and how the block before it ends.
    let types: UnsafeMutablePointer<UInt8>
    let lengths: UnsafeMutablePointer<UInt32>
    let switches: UnsafeMutablePointer<UInt64>
    /// A set's counts: an alphabet for each context.
    let width: Int
    let alphabet: Int
    let maximumTypes: Int
    let minimumBlock: Int
    /// The bits a new type has to save.
    let threshold: Float

    var typeCount = 0
    var blockCount = 0
    /// How many symbols a block has before it's decided on: more after each merge.
    var target: Int
    private var merges = 0
    private var last = 0
    private var beforeLast = 0
    private var lastBits: Float = 0
    private var beforeLastBits: Float = 0

    /// The regions of `category` (0 literals, 1 commands, 2 distances) in `base`.
    @unsafe
    init(
        _ base: UnsafeMutableRawPointer, category: Int, histograms: Int, width: Int, alphabet: Int, maximumTypes: Int, minimumBlock: Int, threshold: Float
    ) {
        // Unsafe: typed pointers into the workspace. Safe: its layout has these regions, aligned for their types.
        unsafe self.histograms = (base + histograms).assumingMemoryBound(to: UInt32.self)
        unsafe types = (base + BrotliMetablockWorkspace.types + category &* BrotliMetablockWorkspace.blocks).assumingMemoryBound(to: UInt8.self)
        unsafe lengths = (base + BrotliMetablockWorkspace.lengths + category &* BrotliMetablockWorkspace.blocks &* 4).assumingMemoryBound(to: UInt32.self)
        unsafe switches = (base + BrotliMetablockWorkspace.switches + category &* BrotliMetablockWorkspace.blocks &* 8).assumingMemoryBound(to: UInt64.self)
        self.width = width
        self.alphabet = alphabet
        self.maximumTypes = maximumTypes
        self.minimumBlock = minimumBlock
        self.threshold = threshold
        target = minimumBlock
        clear(0)
    }

    /// A type's counts (or, at `typeCount`, the current block's).
    @inline(__always)
    func set(_ type: Int) -> UnsafeMutablePointer<UInt32> {
        // Unsafe: pointer arithmetic. Safe: `type` is at most `maximumTypes`, or one of the two sums after it.
        unsafe histograms + type &* width
    }

    /// The counts of the block being counted.
    var current: UnsafeMutablePointer<UInt32> { unsafe set(typeCount) }

    private func clear(_ type: Int) {
        // Unsafe: filling a set. Safe: as `set`.
        unsafe set(type).initialize(repeating: 0, count: width)
    }

    private func bits(_ set: UnsafePointer<UInt32>) -> Float {
        var bits: Float = 0
        var offset = 0
        while offset < width {
            unsafe bits += BrotliHistogram.bits(set + offset, count: alphabet)
            offset &+= alphabet
        }
        return bits
    }

    private func bits(_ a: UnsafePointer<UInt32>, plus b: UnsafePointer<UInt32>) -> Float {
        var bits: Float = 0
        var offset = 0
        while offset < width {
            unsafe bits += BrotliHistogram.bits(a + offset, plus: b + offset, count: alphabet)
            offset &+= alphabet
        }
        return bits
    }

    /// Ends the current block after `length` symbols (at least 1): a new type, the type before last again, or more of
    /// the last one. Google's `BlockSplitterFinishBlock`.
    @inline(never)
    mutating func finishBlock(length: Int) {
        let current = unsafe current
        let blockBits = unsafe bits(current)
        if blockCount == 0 {
            append(type: 0, length: length)
            typeCount = 1
            lastBits = blockBits
            beforeLastBits = blockBits
            clear(1)
            return
        }
        let mergedBits = unsafe bits(current, plus: set(last))
        let mergedCost = mergedBits - blockBits - lastBits
        var returnedBits = mergedBits
        var returnedCost = mergedCost
        if beforeLast != last {
            returnedBits = unsafe bits(current, plus: set(beforeLast))
            returnedCost = returnedBits - blockBits - beforeLastBits
        }
        if typeCount < maximumTypes && mergedCost > threshold && returnedCost > threshold {
            append(type: typeCount, length: length)
            beforeLast = last
            beforeLastBits = lastBits
            last = typeCount
            lastBits = blockBits
            typeCount &+= 1
            clear(typeCount)
            merges = 0
            target = minimumBlock
        } else if returnedCost < mergedCost - 20 {
            append(type: beforeLast, length: length)
            unsafe BrotliHistogram.add(current, to: set(beforeLast), count: width)
            swap(&last, &beforeLast)
            beforeLastBits = lastBits
            lastBits = returnedBits
            clear(typeCount)
            merges = 0
            target = minimumBlock
        } else {
            // Unsafe: the last block's length. Safe: there is one.
            unsafe lengths[blockCount &- 1] &+= UInt32(length)
            unsafe BrotliHistogram.add(current, to: set(last), count: width)
            lastBits = mergedBits
            if typeCount == 1 { beforeLastBits = mergedBits }
            clear(typeCount)
            merges &+= 1
            if merges > 1 { target &+= minimumBlock }
        }
    }

    private mutating func append(type: Int, length: Int) {
        // Unsafe: unchecked stores. Safe: a block has `minimumBlock` symbols (512 or more) but for the last, and a meta-block at most
        // `splitMetablockLength` of any category: at most `BrotliMetablockWorkspace.blocks` blocks.
        unsafe types[blockCount] = UInt8(truncatingIfNeeded: type)
        unsafe lengths[blockCount] = UInt32(length)
        blockCount &+= 1
    }

    /// Makes one block of one type of them all: where the types turned out to share their codes.
    mutating func joinBlocks() {
        var total: UInt32 = 0
        // Unsafe: the blocks' lengths. Safe: there are `blockCount`, at least one.
        for block in 0..<blockCount {
            unsafe total &+= lengths[block]
        }
        unsafe lengths[0] = total
        unsafe types[0] = 0
        blockCount = 1
        typeCount = 1
    }

    /// Whether blocks switch types at all.
    var isSplit: Bool { typeCount > 1 }
}
