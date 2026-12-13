internal import Bytes

// The inverse Burrows–Wheeler transform for blocks of up to 2^24 bytes, with 32-bit links: StuffIt's Arsenic, and the
// block sorters StuffIt X adds (Cyanide, Iron). bzip2 has its own, fused with its run-length coding and sized for its
// 900 k blocks (`BZip2Stream.link`).
//
// A block is the last column of its rotations' sorted matrix. Sorting its bytes stably gives the first column: row
// `j` of it holds the byte at position `i` of the block, the `k`-th occurrence of that byte going to the `k`-th row
// starting with it. `links[j]` records `i`, and the byte in its top 8 bits, so following the links from the
// transform's origin gives the original text, one dependent load per byte.

/// The inverse Burrows–Wheeler transform's memory and links: the block (the transform's last column), which the
/// decoder fills, and the links ``link(count:)`` makes from it.
///
/// Memory is allocated by ``reserve(blockSize:)``, up to the limit given at creation, and kept for later blocks.
struct InverseBWT: ~Copyable {
    /// The format's largest block: links hold a 24-bit position and a byte.
    static var largestBlock: Int { 1 << 24 }
    /// Room for 4 interleaved byte counts (`link`'s histogram), before the links.
    static var countsSize: Int { 4 * 256 * 4 }
    /// Slack past the block's bytes for 16-byte stores.
    static var blockSlack: Int { 16 }

    /// The largest block this one may allocate for.
    let maximumBlockSize: Int
    var memory = GrowableWorkspace()
    /// The block size the memory holds.
    private(set) var capacity = 0

    /// Creates an empty transform that allocates for blocks of up to `maximumBlockSize` bytes.
    ///
    /// - Precondition: `maximumBlockSize` is 0 through 2^24.
    init(maximumBlockSize: Int) {
        precondition(maximumBlockSize >= 0 && maximumBlockSize <= Self.largestBlock, "a block limit outside 0 through 2^24")
        self.maximumBlockSize = maximumBlockSize
    }

    /// Makes room for blocks of `blockSize` bytes: nothing if there is already, otherwise new memory (the old block is
    /// lost).
    ///
    /// - Throws: ``BytesError/limitExceeded`` past ``maximumBlockSize``, before allocating.
    mutating func reserve(blockSize: Int) throws(BytesError) {
        guard blockSize <= maximumBlockSize else { throw .limitExceeded }
        guard blockSize > capacity else { return }
        memory.reserve(Self.countsSize &+ 5 &* blockSize &+ Self.blockSlack, zeroed: false)
        capacity = blockSize
    }

    /// The block's bytes: ``capacity`` of them, plus 16 of slack.
    var block: UnsafeMutablePointer<UInt8> {
        // Unsafe: a pointer into the memory. Safe: the block's region, after the counts and `capacity` links.
        unsafe (memory.base! + (Self.countsSize &+ 4 &* capacity)).assumingMemoryBound(to: UInt8.self)
    }

    /// The links: ``capacity`` of them, each a position (24 bits) and its byte (the top 8).
    var links: UnsafeMutablePointer<UInt32> {
        // Unsafe: a pointer into the memory. Safe: the links' region, after the counts, aligned (64 + a multiple of 4).
        unsafe (memory.base! + Self.countsSize).assumingMemoryBound(to: UInt32.self)
    }

    /// Links the first `count` bytes of ``block``: `links[j]` is the position of the byte that sorts to row `j`, its
    /// byte in the top 8 bits.
    ///
    /// - Precondition: `count` is at most ``capacity``.
    func link(count: Int) {
        precondition(count <= capacity, "a block past the memory")
        let block = unsafe UnsafePointer(block)
        let links = unsafe links
        // Unsafe: the counts' region at the memory's start. Safe: 4 × 256 entries.
        let counts = unsafe memory.base!.assumingMemoryBound(to: UInt32.self)
        unsafe counts.initialize(repeating: 0, count: 1024)
        // Four histograms, interleaved, so a run of one byte doesn't wait on its own count's store each time.
        var index = 0
        while index &+ 4 <= count {
            // Unsafe: loads within the block and increments within the counts. Safe: `index + 3` is below `count`;
            // each count's index is a byte plus 0, 256, 512, or 768.
            let word = unsafe UnsafeRawPointer(block + index).loadUnaligned(as: UInt32.self)
            unsafe counts[Int(word & 0xFF)] &+= 1
            unsafe counts[256 | Int(word &>> 8 & 0xFF)] &+= 1
            unsafe counts[512 | Int(word &>> 16 & 0xFF)] &+= 1
            unsafe counts[768 | Int(word &>> 24)] &+= 1
            index &+= 4
        }
        while index < count {
            unsafe counts[Int(block[index])] &+= 1
            index &+= 1
        }
        // Each byte's first row: the counts of the bytes below it.
        var total: UInt32 = 0
        for byte in 0..<256 {
            let sum = unsafe counts[byte] &+ counts[256 | byte] &+ counts[512 | byte] &+ counts[768 | byte]
            unsafe counts[byte] = total
            total &+= sum
        }
        for position in 0..<count {
            // Unsafe: a block load, a count update, and a link store. Safe: `position` is below `count`; a byte's next
            // row stays below its first row plus its count, so below `count`.
            let byte = unsafe block[position]
            let row = unsafe counts[Int(byte)]
            unsafe counts[Int(byte)] = row &+ 1
            unsafe links[Int(row)] = UInt32(truncatingIfNeeded: position) | UInt32(byte) &<< 24
        }
    }

    /// Follows the link at `row`: the next row, and the byte there.
    @unsafe @inline(__always)
    static func next(_ links: UnsafePointer<UInt32>, row: inout Int) -> UInt8 {
        // Unsafe: a link load. Safe: the caller's row is a position below the block's size.
        let entry = unsafe links[row]
        row = Int(truncatingIfNeeded: entry & 0xFF_FFFF)
        return UInt8(truncatingIfNeeded: entry &>> 24)
    }
}
