import Bytes

// Where a stream's sent bytes are until they're acknowledged: in blocks of one size, which all streams of a connection take from one pool and give back as soon as
// what's in them is acknowledged. So the memory follows the bytes that are kept, growing copies nothing, and malloc sees one size, whatever the streams do.

/// Free memory for what streams send, in three sizes: small messages', a few datagrams', and that of a block of a longer stream.
///
/// The blocks have no header, so each is exactly one of malloc's sizes. A free one has the address of the next in its first 8 bytes.
@safe
package struct BlockPool: ~Copyable {
    /// A stream's first bytes, if they're few, are in one of these.
    package static var smallest: Int { 1 << 10 }
    package static var middle: Int { 1 << 12 }
    /// All of a longer stream's blocks. (Uploading on 100 streams, 8 KB take half a megabyte less than 16 KB, and more cycles; 32 KB take 2 MB more.)
    package static var blockByteCount: Int { 1 << blockShift }
    package static var blockShift: UInt64 { 14 }

    /// Memory that's nobody else's: whoever has it gives it back, or frees it.
    @unsafe
    package struct Block {
        package var address: UnsafeMutableRawPointer
        package var byteCount: Int
    }

    private var small: UnsafeMutableRawPointer?
    private var medium: UnsafeMutableRawPointer?
    private var large: UnsafeMutableRawPointer?
    package private(set) var byteCount = 0
    /// The most kept.
    package let limit: Int
    /// What the pool of rings beside it keeps, which counts against it too.
    package var reservedByteCount = 0

    /// - Parameter limit: The most bytes kept: with 0 nothing is, and all that's taken is new.
    package init(limit: Int) {
        unsafe (small, medium, large) = (nil, nil, nil)
        self.limit = limit
    }

    deinit {
        // Unsafe: frees memory by its address. Safe: what's in the lists is the pool's alone, each block once.
        for unsafe first in unsafe [small, medium, large] {
            var next = unsafe first
            while let block = unsafe next {
                unsafe next = block.load(as: UnsafeMutableRawPointer?.self)
                unsafe block.deallocate()
            }
        }
    }

    /// The size of the block that `needed` bytes go in, or begin in.
    package static func byteCount(for needed: Int) -> Int { needed <= smallest ? smallest : needed <= middle ? middle : blockByteCount }

    /// A block with room for `needed` bytes, or for the first of them: a kept one, or a new one. (Few bytes may get a middle one, never a large one.)
    package mutating func take(_ needed: Int) -> Block {
        // Unsafe: the lists' addresses. Safe: a block leaves its list here, and is the caller's from then on.
        if needed > Self.middle { return unsafe Block(address: takeLarge(), byteCount: Self.blockByteCount) }
        if needed <= Self.smallest, let block = unsafe Self.pop(&small) { return unsafe taken(block, Self.smallest) }
        if let block = unsafe Self.pop(&medium) { return unsafe taken(block, Self.middle) }
        return unsafe Self.allocate(Self.byteCount(for: needed))
    }

    /// One of a longer stream's blocks.
    @inline(__always)
    package mutating func takeLarge() -> UnsafeMutableRawPointer {
        guard let block = unsafe Self.pop(&large) else { return unsafe Self.allocate(Self.blockByteCount).address }
        byteCount &-= Self.blockByteCount
        return unsafe block
    }

    /// Gives it back.
    @inline(__always)
    package mutating func keepLarge(_ block: UnsafeMutableRawPointer) {
        guard byteCount &+ reservedByteCount &+ Self.blockByteCount <= limit else {
            // Unsafe (and below): as in `keep`.
            unsafe block.deallocate()
            return
        }
        byteCount &+= Self.blockByteCount
        unsafe Self.push(block, on: &large)
    }

    /// Keeps a block for the next that needs one, or frees it if there's enough. (A small one goes before a large one: a thousand streams may want one next.)
    package mutating func keep(_ block: Block) {
        let size = unsafe block.byteCount
        if size == Self.blockByteCount { return unsafe keepLarge(block.address) }
        guard size < Self.blockByteCount, makeRoom(for: size) else {
            // Unsafe: frees the block. Safe: it's the caller's, who gives it away.
            unsafe block.address.deallocate()
            return
        }
        byteCount &+= size
        // Unsafe: as above, and the block, of 1 KB at least, has room for an address.
        if size == Self.middle {
            unsafe Self.push(block.address, on: &medium)
        } else {
            unsafe Self.push(block.address, on: &small)
        }
    }

    /// Frees large blocks until `count` bytes more can be kept, if that's enough; returns whether it is.
    @inline(__always)
    package mutating func makeRoom(for count: Int) -> Bool {
        if byteCount &+ reservedByteCount &+ count <= limit { return true }
        return freeLargeBlocks(for: count)
    }

    @inline(never)
    private mutating func freeLargeBlocks(for count: Int) -> Bool {
        while byteCount &+ reservedByteCount &+ count > limit {
            // Unsafe: frees a block. Safe: it has just left the pool's list.
            guard let block = unsafe Self.pop(&large) else { return false }
            unsafe block.deallocate()
            byteCount &-= Self.blockByteCount
        }
        return true
    }

    /// New memory of `byteCount` bytes: a table of blocks' addresses may be larger than they are, and isn't kept then.
    @inline(never)
    package static func allocate(_ byteCount: Int) -> Block {
        unsafe Block(address: .allocate(byteCount: byteCount, alignment: 16), byteCount: byteCount)
    }

    private mutating func taken(_ address: UnsafeMutableRawPointer, _ size: Int) -> Block {
        byteCount &-= size
        return unsafe Block(address: address, byteCount: size)
    }

    @inline(__always)
    private static func pop(_ list: inout UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
        guard let block = unsafe list else { return nil }
        // Unsafe: reads the block's first bytes. Safe: they're the address that `push` wrote.
        unsafe list = block.load(as: UnsafeMutableRawPointer?.self)
        return unsafe block
    }

    @inline(__always)
    private static func push(_ block: UnsafeMutableRawPointer, on list: inout UnsafeMutableRawPointer?) {
        unsafe block.storeBytes(of: list, as: UnsafeMutableRawPointer?.self)
        unsafe list = block
    }
}

// @unchecked: the free blocks are the pool's own, changed only through `mutating` access.
extension BlockPool: @unchecked Sendable {}

/// The bytes a stream sent, or will, by their places in the stream: in one block, small if they're few, or in as many as it takes, whose addresses are in a table then.
///
/// It doesn't know which bytes are kept: its owner says from where to where whenever they change, and has nothing here once there are none.
///
/// (Not internal: a client's array of streams names its type to destroy it, and Swift 6.4 doesn't export an internal one, "Undefined symbols".)
@safe
package struct SendBlocks: ~Copyable {
    /// The only block, or the table: a ring of `tableCapacity` addresses, those of the blocks from `tableHead` on. Nil without any.
    private var memory: UnsafeMutableRawPointer?
    /// Where in the stream the first block begins.
    private var start: UInt64 = 0
    /// The blocks' size: smaller than `BlockPool.blockByteCount` only for one that's alone.
    private var blockByteCount: UInt32 = 0
    private var count: UInt32 = 0
    /// A power of two, or 0 without a table.
    private var tableCapacity: UInt32 = 0
    private var tableHead: UInt32 = 0

    init() { unsafe memory = nil }

    deinit {
        guard let memory = unsafe memory else { return }
        // Unsafe: frees memory by its address. Safe: the blocks and the table are this value's alone.
        if tableCapacity > 0 {
            for index in 0..<count { unsafe Self.entry(index, memory, tableHead, tableCapacity).pointee.deallocate() }
        }
        unsafe memory.deallocate()
    }

    /// The bytes there's memory for, kept or not.
    var capacity: Int { Int(count) &* Int(blockByteCount) }

    @inline(__always)
    private static func entry(_ index: UInt32, _ table: UnsafeMutableRawPointer, _ head: UInt32, _ capacity: UInt32) -> UnsafeMutablePointer<UnsafeMutableRawPointer> {
        // Unsafe: an address in the table. Safe: the mask keeps it within its `capacity` entries.
        unsafe table.assumingMemoryBound(to: UnsafeMutableRawPointer.self) + Int((head &+ index) & (capacity &- 1))
    }

    /// The memory of the byte at `offset`, and how many bytes from there on are in one piece.
    ///
    /// Unsafe: the caller knows that there's a block for it.
    @unsafe @inline(__always)
    private func piece(at offset: UInt64) -> UnsafeMutableRawBufferPointer {
        let position = offset &- start, size = UInt64(blockByteCount)
        // Unsafe (all of it): addresses in blocks. Safe: `position` is in one of them, and the rest of that one is what's returned.
        guard let memory = unsafe memory else { return unsafe UnsafeMutableRawBufferPointer(start: nil, count: 0) }
        if tableCapacity == 0 { return unsafe UnsafeMutableRawBufferPointer(start: memory + Int(position), count: Int(size &- position)) }
        let within = Int(position & (1 &<< BlockPool.blockShift &- 1))
        let block = unsafe Self.entry(UInt32(truncatingIfNeeded: position &>> BlockPool.blockShift), memory, tableHead, tableCapacity).pointee
        return unsafe UnsafeMutableRawBufferPointer(start: block + within, count: BlockPool.blockByteCount &- within)
    }

    /// Copies `range` into `output`.
    ///
    /// - Precondition: It's within `kept`, which is what's kept.
    @inline(__always)
    func copy(_ range: Range<UInt64>, of kept: Range<UInt64>, into output: inout MutableRawSpan, at position: Int) {
        precondition(range.lowerBound >= kept.lowerBound && range.upperBound <= kept.upperBound, "Bytes a stream doesn't keep")
        guard range.lowerBound < range.upperBound else { return }
        let count = Int(range.upperBound &- range.lowerBound)
        // Unsafe: a span made from an address. Safe: within a block, which nothing changes meanwhile: there's one for every byte kept.
        let piece = unsafe piece(at: range.lowerBound), length = min(piece.count, count)
        output.copyBytes(from: unsafe RawSpan(_unsafeStart: piece.baseAddress!, byteCount: length), toByteOffset: position)
        if length < count { copyRest(range.lowerBound &+ UInt64(length)..<range.upperBound, into: &output, at: position &+ length) }
    }

    /// The same from the first border on, which one packet in several has.
    @inline(never)
    private func copyRest(_ range: Range<UInt64>, into output: inout MutableRawSpan, at position: Int) {
        var (offset, position) = (range.lowerBound, position)
        while offset < range.upperBound {
            // Unsafe: as in `copy`, which checked the range.
            let piece = unsafe piece(at: offset), length = min(piece.count, Int(range.upperBound &- offset))
            output.copyBytes(from: unsafe RawSpan(_unsafeStart: piece.baseAddress!, byteCount: length), toByteOffset: position)
            (offset, position) = (offset &+ UInt64(length), position &+ length)
        }
    }

    /// Room for up to `count` bytes at `end`, in one piece: all of them if they're few and the first, fewer where a block ends, never none.
    ///
    /// - Parameters:
    ///   - kept: What's kept, which ends where the room begins.
    ///   - pool: Where blocks come from.
    @inline(__always)
    mutating func room(for count: Int, after kept: Range<UInt64>, from pool: inout BlockPool) -> UnsafeMutableRawBufferPointer {
        let position = kept.upperBound &- start, capacity = UInt64(capacity)
        // (Small blocks give way to a larger one rather than have a second beside them.)
        let isEnough = blockByteCount == UInt32(BlockPool.blockByteCount) ? position < capacity : self.count > 0 && position &+ UInt64(count) <= capacity
        if !isEnough { grow(for: count, after: kept, from: &pool) }
        // Unsafe: memory by its address, and a shorter piece of it. Safe: there's room at the end now, if not for all.
        let piece = unsafe piece(at: kept.upperBound)
        return unsafe UnsafeMutableRawBufferPointer(start: piece.baseAddress, count: min(piece.count, count))
    }

    @inline(never)
    private mutating func grow(for count: Int, after kept: Range<UInt64>, from pool: inout BlockPool) {
        // Unsafe (all of it): blocks by their addresses. Safe: each one taken is this value's alone until it's given back.
        guard let memory = unsafe memory else {
            let block = unsafe pool.take(count)
            unsafe memory = block.address
            (start, blockByteCount, self.count) = (kept.lowerBound, UInt32(unsafe block.byteCount), 1)
            return
        }
        guard blockByteCount == UInt32(BlockPool.blockByteCount) else {
            // As much room again as is copied, so that the next copy is as far away, however little is written at a time.
            let byteCount = Int(kept.upperBound &- kept.lowerBound), block = unsafe pool.take(2 &* byteCount &+ count)
            unsafe block.address.copyMemory(from: memory + Int(kept.lowerBound &- start), byteCount: byteCount)
            unsafe pool.keep(BlockPool.Block(address: memory, byteCount: Int(blockByteCount)))
            unsafe self.memory = block.address
            (start, blockByteCount) = (kept.lowerBound, UInt32(unsafe block.byteCount))
            return
        }
        if self.count == tableCapacity || tableCapacity == 0 { growTable(from: &pool) }
        unsafe Self.entry(self.count, self.memory!, tableHead, tableCapacity).initialize(to: pool.takeLarge())
        self.count &+= 1
    }

    /// Makes the table, or a larger one: a block of the pool too, unless it's for a very large buffer.
    private mutating func growTable(from pool: inout BlockPool) {
        let needed = 2 &* Int(tableCapacity) &* MemoryLayout<UInt>.stride
        // Unsafe: as in `grow`. Safe: a new table has room for twice as many addresses as the one before it, or for 128.
        let table = unsafe needed <= BlockPool.blockByteCount ? pool.take(needed) : BlockPool.allocate(needed)
        let capacity = UInt32(unsafe table.byteCount / MemoryLayout<UInt>.stride)
        if tableCapacity == 0 {
            unsafe Self.entry(0, table.address, 0, capacity).initialize(to: memory!)
        } else {
            for index in 0..<count {
                unsafe Self.entry(index, table.address, 0, capacity).initialize(to: Self.entry(index, memory!, tableHead, tableCapacity).pointee)
            }
            unsafe pool.keep(BlockPool.Block(address: memory!, byteCount: Int(tableCapacity) &* MemoryLayout<UInt>.stride))
        }
        unsafe memory = table.address
        (tableCapacity, tableHead) = (capacity, 0)
    }

    /// Gives back the blocks before what's `kept`, which begins later than it did. (Asked for every packet that arrives.)
    @inline(__always)
    mutating func trimStart(to kept: Range<UInt64>, givingBackTo pool: inout BlockPool) {
        if kept.lowerBound == kept.upperBound || kept.lowerBound &- start >= UInt64(blockByteCount) { trim(to: kept, givingBackTo: &pool) }
    }

    /// Gives back the blocks that have none of the bytes `kept`.
    @inline(never)
    mutating func trim(to kept: Range<UInt64>, givingBackTo pool: inout BlockPool) {
        if kept.lowerBound == kept.upperBound { return removeAll(givingBackTo: &pool) }
        // (One that's alone has some of them.)
        guard tableCapacity > 0, let memory = unsafe memory else { return }
        let size = UInt64(BlockPool.blockByteCount)
        // Unsafe: gives blocks away. Safe: each leaves the table as it goes; what's kept isn't empty, so one stays.
        while kept.lowerBound &- start >= size {
            unsafe pool.keepLarge(Self.entry(0, memory, tableHead, tableCapacity).pointee)
            tableHead = (tableHead &+ 1) & (tableCapacity &- 1)
            (count, start) = (count &- 1, start &+ size)
        }
        while UInt64(count) &* size &- (kept.upperBound &- start) >= size {
            count &-= 1
            unsafe pool.keepLarge(Self.entry(count, memory, tableHead, tableCapacity).pointee)
        }
    }

    /// Gives back everything.
    @inline(never)
    mutating func removeAll(givingBackTo pool: inout BlockPool) {
        guard let memory = unsafe memory else { return }
        // Unsafe: gives the blocks and the table away. Safe: this value forgets them here.
        if tableCapacity == 0 {
            unsafe pool.keep(BlockPool.Block(address: memory, byteCount: Int(blockByteCount)))
        } else {
            for index in 0..<count { unsafe pool.keepLarge(Self.entry(index, memory, tableHead, tableCapacity).pointee) }
            unsafe pool.keep(BlockPool.Block(address: memory, byteCount: Int(tableCapacity) &* MemoryLayout<UInt>.stride))
        }
        unsafe self.memory = nil
        (blockByteCount, count, tableCapacity, tableHead) = (0, 0, 0, 0)
    }
}

// @unchecked: the blocks are the value's own, changed only through `mutating` access.
extension SendBlocks: @unchecked Sendable {}
