internal import Bytes

/// What a model does when its block is full.
package enum PPMdRestoration {
    /// Starts again with an empty model.
    case restart
    /// Cuts the model's highest order off until a quarter of the block is free.
    case cutOff
}

/// PPMd variant I, revision 1: Dmitry Shkarin's PPMd var.I model as ZIP's method 98 has it (7-Zip's `Ppmd8.c` and `Ppmd8Dec.c`, ported), with Subbotin's carry-less range
/// decoder, RAR's (a bottom of 2^15).
///
/// The model lives in one block, as variant H's does (``PPMdH``, ``PPMdMemory``), and is safe on any input for the same reason: input only chooses which symbols come, and
/// every offset followed is one the model made. What a damaged stream decodes to is something an encoder could have been given. Where H and I differ is nearly everything
/// else: a context counts its states less one and has flags; free units are stamped, counted, and joined in place; the binary and SEE contexts are chosen by other things;
/// lower orders' frequencies are updated too as contexts are made; and a full model can be cut down rather than started again.
///
/// The functions' names are 7-Zip's, to be read beside it. `Ppmd8.c`'s third way to restore a model, freezing it, isn't here, as it isn't in 7-Zip: revisions 1 and 2 of
/// the variant disagree on it.
@safe
package struct PPMdI: ~Copyable {
    package typealias Coder = CarrylessRangeDecoder<RARRangeBottom>
    private typealias Layout = PPMdILayout

    package static var orders: ClosedRange<Int> { 2...16 }
    /// The smallest block that a cut-off always gets to three quarters full: the order-0 context alone is 1,548 bytes. (ZIP's smallest is 1 MiB.)
    package static var minimumMemorySize: UInt32 { 1 << 12 }

    private static var unitSize: UInt32 { PPMdMemory.unitSize }
    private static var maxFrequency: UInt32 { 124 }
    private static var indexCount: Int { 38 }
    private static var periodBits: UInt32 { 7 }
    private static var intBits: UInt32 { 7 }
    /// A free unit's first four bytes: no context's or vector's (a context's flags and a state's frequency are never 0xFF).
    private static var emptyNode: UInt32 { 0xFFFF_FFFF }

    // A context's flags: rescaled, a symbol of 0x40 or above among its states, and one before it.
    private static var flagRescaled: UInt32 { 1 << 2 }
    private static var flagPreviousHigh: UInt32 { 1 << 4 }

    /// The block's memory: `alignOffset + size` bytes and a unit more (mapped from 9 MiB, so freeing it gives it back to the system).
    private var block = GrowableWorkspace()
    /// The block as the model's functions reach it: each copies this to a local first (a register).
    private var memory: PPMdMemory
    private var allocated: Int
    private var size: UInt32
    private var alignOffset: UInt32

    // The model's state, as 7-Zip's `CPpmd8` (pointers as offsets from the block's start).
    private var minContext: UInt32 = 0
    private var maxContext: UInt32 = 0
    private var foundState: UInt32 = 0
    private var orderFall: UInt32 = 0
    private var initEscape: UInt32 = 0
    private var previousSuccess: UInt32 = 0
    private var maxOrder: UInt32 = 0
    private var restoration = PPMdRestoration.restart
    private var runLength: Int32 = 0
    private var initRunLength: Int32 = 0
    private var glueCount: UInt32 = 0
    private var text: UInt32 = 0
    private var unitsStart: UInt32 = 0
    private var loUnit: UInt32 = 0
    private var hiUnit: UInt32 = 0

    // The model's tables, in one allocation (`tables`).
    private let tables: UnsafeMutableRawPointer
    private let indexToUnits: PPMdTable<UInt8>
    private let unitsToIndex: PPMdTable<UInt8>
    /// The first free block of each size, and how many there are.
    private let freeList: PPMdTable<UInt32>
    private let stamps: PPMdTable<UInt32>
    private let ns2BSIndex: PPMdTable<UInt8>
    private let ns2Index: PPMdTable<UInt8>
    /// SEE contexts: 24 × 32, then the dummy one. Each: summ, shift, count.
    private let seeSumm: PPMdTable<UInt16>
    private let seeShift: PPMdTable<UInt8>
    private let seeCount: PPMdTable<UInt8>
    private let binarySumm: PPMdTable<UInt16>
    private let expEscape: PPMdTable<UInt8>
    /// 0xFF for each symbol that no context escaped from had, 0 for the others.
    private let charMask: PPMdTable<UInt8>

    /// The range decoder, reading the input its owner stages.
    package var coder: Coder

    /// A decoder with a model of `memorySize` bytes.
    ///
    /// - Precondition: `memorySize` is at least ``minimumMemorySize``, and at most 1 GiB.
    package init(memorySize: UInt32) {
        precondition(memorySize >= Self.minimumMemorySize && memorySize <= 1 << 30, "A PPMd model's size")
        size = memorySize
        alignOffset = (4 &- memorySize) & 3
        allocated = Int(alignOffset + memorySize + Self.unitSize)
        block.reserve(allocated, zeroed: false)
        // Unsafe: the block's start. Safe: `reserve` allocated it (a nonzero size), and it lives with `block`.
        memory = unsafe PPMdMemory(block.base!, byteCount: allocated)
        // Unsafe (the table pointers): views of one zeroed allocation, owned by this decoder and freed once in
        // `deinit`, at the offsets `Layout` gives (each table within it, aligned for its elements).
        unsafe tables = UnsafeMutableRawPointer.allocate(byteCount: Layout.size, alignment: 16)
        unsafe tables.initializeMemory(as: UInt8.self, repeating: 0, count: Layout.size)
        binarySumm = unsafe PPMdTable(tables + Layout.binarySumm, count: 25 * 64)
        seeSumm = unsafe PPMdTable(tables + Layout.seeSumm, count: Layout.seeContexts)
        freeList = unsafe PPMdTable(tables + Layout.freeList, count: 38)
        stamps = unsafe PPMdTable(tables + Layout.stamps, count: 38)
        charMask = unsafe PPMdTable(tables + Layout.charMask, count: 256)
        seeShift = unsafe PPMdTable(tables + Layout.seeShift, count: Layout.seeContexts)
        seeCount = unsafe PPMdTable(tables + Layout.seeCount, count: Layout.seeContexts)
        indexToUnits = unsafe PPMdTable(tables + Layout.indexToUnits, count: 38)
        unitsToIndex = unsafe PPMdTable(tables + Layout.unitsToIndex, count: 128)
        ns2BSIndex = unsafe PPMdTable(tables + Layout.ns2BSIndex, count: 256)
        ns2Index = unsafe PPMdTable(tables + Layout.ns2Index, count: 260)
        expEscape = unsafe PPMdTable(tables + Layout.expEscape, count: 16)
        // Unsafe: the tables' base as the input until the owner stages some (with a count of 0: never read).
        coder = unsafe Coder(input: UnsafeRawPointer(tables))

        let escapes: InlineArray<16, UInt8> = [25, 14, 9, 7, 5, 5, 4, 4, 4, 3, 3, 3, 2, 2, 2, 2]
        for index in 0..<16 {
            expEscape[index] = escapes[index]
        }
        var k = 0
        for index in 0..<Self.indexCount {
            let step = index >= 12 ? 4 : (index >> 2) + 1
            for _ in 0..<step {
                unitsToIndex[k] = UInt8(index)
                k += 1
            }
            indexToUnits[index] = UInt8(k)
        }
        for index in 0..<256 {
            ns2BSIndex[index] = index < 2 ? UInt8(index << 1) : index < 11 ? 2 << 1 : 3 << 1
        }
        for index in 0..<5 {
            ns2Index[index] = UInt8(index)
        }
        var m = 5
        k = 1
        for index in 5..<260 {
            ns2Index[index] = UInt8(m)
            k -= 1
            if k == 0 {
                m += 1
                k = m - 4
            }
        }
    }

    deinit {
        // Unsafe: frees the tables `init` allocated, once (`block` frees itself).
        unsafe tables.deallocate()
    }

    /// Makes the block `memorySize` bytes for the next ``start(order:restoration:)``, reusing it when it's large enough (it only grows).
    /// The model must be started before decoding again.
    ///
    /// - Precondition: As ``init(memorySize:)``'s.
    package mutating func resize(memorySize: UInt32) {
        precondition(memorySize >= Self.minimumMemorySize && memorySize <= 1 << 30, "A PPMd model's size")
        size = memorySize
        alignOffset = (4 &- memorySize) & 3
        let needed = Int(alignOffset + memorySize + Self.unitSize)
        if needed > allocated {
            block.reserve(needed, zeroed: false)
            // Unsafe: the new block's start. Safe: as `init`'s.
            memory = unsafe PPMdMemory(block.base!, byteCount: needed)
            allocated = needed
        }
    }

    // A context's first two bytes: its number of states less one, and its flags.
    @inline(__always) private static func numStats(_ memory: PPMdMemory, _ context: UInt32) -> UInt32 { memory.u8(context) }
    @inline(__always) private static func setNumStats(_ memory: PPMdMemory, _ context: UInt32, _ value: UInt32) { memory.setU8(context, value) }
    @inline(__always) private static func flags(_ memory: PPMdMemory, _ context: UInt32) -> UInt32 { memory.u8(context &+ 1) }
    @inline(__always) private static func setFlags(_ memory: PPMdMemory, _ context: UInt32, _ value: UInt32) { memory.setU8(context &+ 1, value) }

    /// `1 << 3` for a symbol of 0x40 or above.
    @inline(__always) private static func highFlag3(_ symbol: UInt32) -> UInt32 { ((symbol &+ 0xC0) >> 5) & (1 << 3) }
    /// `1 << 4` for one.
    @inline(__always) private static func highFlag4(_ symbol: UInt32) -> UInt32 { ((symbol &+ 0xC0) >> 4) & (1 << 4) }

    @inline(__always) private func u2b(_ units: UInt32) -> UInt32 { units &* Self.unitSize }
    @inline(__always) private func u2i(_ units: UInt32) -> Int { Int(unitsToIndex[Int(units) &- 1]) }
    @inline(__always) private func i2u(_ index: Int) -> UInt32 { UInt32(indexToUnits[index]) }

    // MARK: The allocator

    // A free block: the stamp (4 bytes), the next one of its size (4), and its units (4).

    @inline(__always)
    private func insertNode(_ node: UInt32, _ index: Int) {
        let memory = memory
        memory.setU32(node, Self.emptyNode)
        memory.setU32(node &+ 4, freeList[index])
        memory.setU32(node &+ 8, i2u(index))
        freeList[index] = node
        stamps[index] &+= 1
    }

    @inline(__always)
    private func removeNode(_ index: Int) -> UInt32 {
        let node = freeList[index]
        freeList[index] = memory.u32(node &+ 4)
        stamps[index] &-= 1
        return node
    }

    /// Frees `units` (1 to 128) from `node`, of any count: as one block, or as two if no size of block has it.
    private func insertUnits(_ node: UInt32, _ units: UInt32) {
        var index = u2i(units)
        if i2u(index) != units {
            index -= 1
            let k = i2u(index)
            insertNode(node &+ u2b(k), Int(units &- k) - 1)
        }
        insertNode(node, index)
    }

    /// Keeps the first units of a block, as many as `newIndex` has, and frees the rest.
    private func splitBlock(_ block: UInt32, _ oldIndex: Int, _ newIndex: Int) {
        insertUnits(block &+ u2b(i2u(newIndex)), i2u(oldIndex) &- i2u(newIndex))
    }

    /// Joins adjacent free blocks and refiles them by size.
    private mutating func glueFreeBlocks() {
        let memory = memory
        glueCount = 1 << 13
        // A guard: joining stops at the units that were never given out.
        if loUnit != hiUnit { memory.setU32(loUnit, 0) }
        // The free blocks in one list, each joined with those right after it, which are left in it with no units.
        var head: UInt32 = 0
        var previous: UInt32 = 0
        for index in 0..<Self.indexCount {
            var next = freeList[index]
            freeList[index] = 0
            stamps[index] = 0
            while next != 0 {
                let node = next
                if previous == 0 { head = node } else { memory.setU32(previous &+ 4, node) }
                next = memory.u32(node &+ 4)
                var units = memory.u32(node &+ 8)
                guard units != 0 else { continue }
                previous = node
                while true {
                    let second = node &+ u2b(units)
                    guard memory.u32(second) == Self.emptyNode else { break }
                    units &+= memory.u32(second &+ 8)
                    memory.setU32(second &+ 8, 0)
                    memory.setU32(node &+ 8, units)
                }
            }
        }
        if previous == 0 { head = 0 } else { memory.setU32(previous &+ 4, 0) }
        while head != 0 {
            var node = head
            head = memory.u32(node &+ 4)
            var units = memory.u32(node &+ 8)
            guard units != 0 else { continue }
            while units > 128 {
                insertNode(node, Self.indexCount - 1)
                units &-= 128
                node &+= u2b(128)
            }
            insertUnits(node, units)
        }
    }

    /// 0 when there's no room.
    @inline(never)
    private mutating func allocUnitsRare(_ index: Int) -> UInt32 {
        if glueCount == 0 {
            glueFreeBlocks()
            if freeList[index] != 0 { return removeNode(index) }
        }
        var i = index
        repeat {
            i += 1
            if i == Self.indexCount {
                let bytes = u2b(i2u(index))
                glueCount &-= 1
                guard unitsStart &- text > bytes else { return 0 }
                unitsStart &-= bytes
                return unitsStart
            }
        } while freeList[i] == 0
        let block = removeNode(i)
        splitBlock(block, i, index)
        return block
    }

    @inline(__always)
    private mutating func allocUnits(_ index: Int) -> UInt32 {
        if freeList[index] != 0 { return removeNode(index) }
        let bytes = u2b(i2u(index))
        if hiUnit &- loUnit >= bytes {
            let block = loUnit
            loUnit &+= bytes
            return block
        }
        return allocUnitsRare(index)
    }

    /// A vector of `oldUnits` made `newUnits`, moved if there's a free block of that size.
    private func shrinkUnits(_ states: UInt32, _ oldUnits: UInt32, _ newUnits: UInt32) -> UInt32 {
        let i0 = u2i(oldUnits)
        let i1 = u2i(newUnits)
        if i0 == i1 { return states }
        if freeList[i1] != 0 {
            let moved = removeNode(i1)
            memory.copyUnits(to: moved, from: states, units: newUnits)
            insertNode(states, i0)
            return moved
        }
        splitBlock(states, i0, i1)
        return states
    }

    /// Frees one unit: to the text's room if it's the first after it.
    private mutating func specialFreeUnit(_ unit: UInt32) {
        if unit != unitsStart {
            insertNode(unit, 0)
        } else {
            unitsStart &+= Self.unitSize
        }
    }

    /// Gives the free blocks right after the text's room to it.
    private mutating func expandTextArea() {
        let memory = memory
        var count = InlineArray<38, UInt32>(repeating: 0)
        if loUnit != hiUnit { memory.setU32(loUnit, 0) }
        var node = unitsStart
        while memory.u32(node) == Self.emptyNode {
            let units = memory.u32(node &+ 8)
            memory.setU32(node, 0)
            count[u2i(units)] += 1
            node &+= u2b(units)
        }
        unitsStart = node
        for index in 0..<Self.indexCount where count[index] != 0 {
            var left = count[index]
            stamps[index] &-= left
            // Out of the list with each whose stamp was cleared: `previous` is what points at `n`.
            var previous: UInt32 = 0
            var n = freeList[index]
            while true {
                let node = n
                n = memory.u32(node &+ 4)
                if memory.u32(node) != 0 {
                    previous = node
                    continue
                }
                if previous == 0 { freeList[index] = n } else { memory.setU32(previous &+ 4, n) }
                left -= 1
                if left == 0 { break }
            }
        }
    }

    private func usedMemory() -> UInt32 {
        var units: UInt32 = 0
        for index in 0..<Self.indexCount {
            units &+= stamps[index] &* i2u(index)
        }
        return size &- (hiUnit &- loUnit) &- (unitsStart &- text) &- u2b(units)
    }

    // MARK: The model

    /// Starts the model.
    ///
    /// - Precondition: `order` is one of ``orders``.
    package mutating func start(order: Int, restoration: PPMdRestoration) {
        precondition(Self.orders.contains(order), "A PPMd model's order")
        maxOrder = UInt32(order)
        self.restoration = restoration
        restartModel()
    }

    @inline(never)
    private mutating func restartModel() {
        let memory = memory
        for index in 0..<Self.indexCount {
            freeList[index] = 0
            stamps[index] = 0
        }
        text = alignOffset
        hiUnit = text &+ size
        loUnit = hiUnit &- size / 8 / Self.unitSize * 7 * Self.unitSize
        unitsStart = loUnit
        glueCount = 0
        orderFall = maxOrder
        initRunLength = -Int32(min(maxOrder, 12)) - 1
        runLength = initRunLength
        previousSuccess = 0

        hiUnit &-= Self.unitSize
        let context = hiUnit
        let states = loUnit
        loUnit &+= u2b(256 / 2)
        maxContext = context
        minContext = context
        foundState = states
        Self.setFlags(memory, context, 0)
        Self.setNumStats(memory, context, 255)
        memory.setSummFreq(context, 256 + 1)
        memory.setStats(context, states)
        memory.setSuffix(context, 0)
        for index in 0..<UInt32(256) {
            memory.setState(states &+ index &* 6, (index | 1 << 8, 0))
        }

        let initialBinaryEscapes: InlineArray<8, UInt32> = [0x3CDD, 0x1F3F, 0x59BF, 0x48F3, 0x64A1, 0x5ABC, 0x6632, 0x6051]
        var i = 0
        for m in 0..<25 {
            while Int(ns2Index[i]) == m {
                i += 1
            }
            for k in 0..<64 {
                binarySumm[m * 64 + k] = UInt16((1 << (Self.intBits + Self.periodBits)) - initialBinaryEscapes[k & 7] / UInt32(i + 1))
            }
        }
        i = 0
        for m in 0..<24 {
            while Int(ns2Index[i + 3]) == m + 3 {
                i += 1
            }
            for k in 0..<32 {
                seeSumm[m * 32 + k] = UInt16((2 * i + 5) << 3)
                seeShift[m * 32 + k] = 3
                seeCount[m * 32 + k] = 7
            }
        }
        seeSumm[Layout.dummySee] = 0
        seeShift[Layout.dummySee] = UInt8(Self.periodBits)
        seeCount[Layout.dummySee] = 64
    }

    /// Makes a context of one state its only one's: a vector's first state, its frequency scaled down.
    private func makeBinary(_ context: UInt32, from states: UInt32) {
        let memory = memory
        let (low, high) = memory.state(states)
        Self.setFlags(memory, context, Self.flags(memory, context) & Self.flagPreviousHigh &+ Self.highFlag3(low & 0xFF))
        memory.setState(memory.oneState(context), (low, high))
        memory.setFreq(memory.oneState(context), ((low >> 8 & 0xFF) &+ 11) >> 3)
    }

    /// Fits a context's vector to its states after some were removed (their frequencies go to the escape's), and halves its frequencies if `scale` is 1.
    private mutating func refresh(_ context: UInt32, _ oldUnits: UInt32, scale: UInt32) {
        let memory = memory
        var i = Self.numStats(memory, context)
        var s = shrinkUnits(memory.stats(context), oldUnits, (i &+ 2) >> 1)
        memory.setStats(context, s)
        let summ = memory.summFreq(context)
        let scale = scale | (summ >= 1 << 15 ? 1 : 0)
        var high = memory.symbol(s) &+ 0xC0
        var f = memory.freq(s)
        var escFreq = summ &- f
        f = (f &+ scale) >> scale
        var sumFreq = f
        memory.setFreq(s, f)
        repeat {
            s &+= 6
            f = memory.freq(s)
            escFreq &-= f
            f = (f &+ scale) >> scale
            sumFreq &+= f
            memory.setFreq(s, f)
            high |= memory.symbol(s) &+ 0xC0
            i &-= 1
        } while i != 0
        memory.setSummFreq(context, sumFreq &+ ((escFreq &+ scale) >> scale))
        let kept = Self.flags(memory, context) & (Self.flagPreviousHigh &+ Self.flagRescaled &* scale)
        Self.setFlags(memory, context, kept &+ (high >> 5) & (1 << 3))
    }

    /// Cuts what's above the maximum order off a context and those that follow it: successors into the text go, and contexts left with none.
    ///
    /// It goes as deep as the model's order, at most 16.
    ///
    /// - Returns: The context, or 0 if it's gone.
    private mutating func cutOff(_ context: UInt32, _ order: UInt32) -> UInt32 {
        let memory = memory
        let count = Self.numStats(memory, context)
        if count == 0 {
            let s = memory.oneState(context)
            var next = memory.successor(s)
            if next >= unitsStart {
                next = order < maxOrder ? cutOff(next, order + 1) : 0
                memory.setSuccessor(s, next)
                if next != 0 || order <= 9 { return context }
            }
            specialFreeUnit(context)
            return 0
        }

        let units = (count + 2) >> 1
        let index = u2i(units)
        var states = memory.stats(context)
        if states &- unitsStart <= 1 << 14, states <= freeList[index] {
            // Up, so that the text's room can grow.
            let moved = removeNode(index)
            memory.setStats(context, moved)
            memory.copyUnits(to: moved, from: states, units: units)
            if states != unitsStart {
                insertNode(states, index)
            } else {
                unitsStart &+= u2b(i2u(index))
            }
            states = moved
        }

        // `last` counts the states kept, less one.
        var last = Int(count)
        var s = states &+ count &* 6
        while true {
            let next = memory.successor(s)
            if next < unitsStart {
                let end = states &+ UInt32(last) &* 6
                last -= 1
                if order != 0 {
                    if s != end { memory.copyState(to: s, from: end) }
                } else {
                    memory.swapStates(s, end)
                    memory.setSuccessor(end, 0)
                }
            } else {
                memory.setSuccessor(s, order < maxOrder ? cutOff(next, order + 1) : 0)
            }
            if s == states { break }
            s &-= 6
        }

        if last != Int(count), order != 0 {
            if last < 0 {
                insertNode(states, index)
                specialFreeUnit(context)
                return 0
            }
            Self.setNumStats(memory, context, UInt32(last))
            if last == 0 {
                makeBinary(context, from: states)
                insertNode(states, index)
            } else {
                refresh(context, units, scale: memory.summFreq(context) > 16 &* UInt32(last) ? 1 : 0)
            }
        }
        return context
    }

    /// Makes room in a full model: `errorContext` is the first the last symbol couldn't be added to.
    @inline(never)
    private mutating func restoreModel(_ errorContext: UInt32) {
        let memory = memory
        text = alignOffset
        // The symbol goes out of the contexts it was added to.
        var c = maxContext
        while c != errorContext {
            let count = Self.numStats(memory, c) &- 1
            Self.setNumStats(memory, c, count)
            if count == 0 {
                let states = memory.stats(c)
                makeBinary(c, from: states)
                specialFreeUnit(states)
            } else {
                refresh(c, (count &+ 3) >> 1, scale: 0)
            }
            c = memory.suffix(c)
        }
        // The escape becomes likelier in those it wasn't.
        while c != minContext {
            let count = Self.numStats(memory, c)
            if count == 0 {
                memory.setFreq(memory.oneState(c), (memory.freq(memory.oneState(c)) &+ 1) >> 1)
            } else {
                let summ = (memory.summFreq(c) &+ 4) & 0xFFFF
                memory.setSummFreq(c, summ)
                if summ > 128 &+ 4 &* count { refresh(c, (count &+ 2) >> 1, scale: 1) }
            }
            c = memory.suffix(c)
        }

        if restoration == .restart || usedMemory() < size >> 1 {
            restartModel()
        } else {
            c = maxContext
            while memory.suffix(c) != 0 {
                c = memory.suffix(c)
            }
            maxContext = c
            repeat {
                _ = cutOff(c, 0)
                expandTextArea()
            } while usedMemory() > 3 &* (size >> 2)
            glueCount = 0
            orderFall = maxOrder
        }
        minContext = maxContext
    }

    /// Makes the contexts that follow the found symbol in `context` and in those of lower orders with the same successor.
    ///
    /// - Parameters:
    ///   - skip: Whether the found state itself is left as it is.
    ///   - state: The symbol's state in `context`'s suffix, if it's known; or 0.
    /// - Returns: The context of the highest order, or 0 when there's no room.
    @inline(never)
    private mutating func createSuccessors(skip: Bool, _ state: UInt32, _ context: UInt32) -> UInt32 {
        let memory = memory
        let found = foundState
        let foundSymbol = memory.symbol(found)
        var upBranch = memory.successor(found)
        var known = state
        var c = context
        // One for each order and one more; the subscript is checked.
        var states = InlineArray<17, UInt32>(repeating: 0)
        var count = 0
        if !skip {
            states[0] = found
            count = 1
        }
        while true {
            let next = memory.suffix(c)
            if next == 0 { break }
            c = next
            let s: UInt32
            let statesCount = Self.numStats(memory, c)
            if known != 0 {
                s = known
                known = 0
            } else if statesCount != 0 {
                s = memory.findState(foundSymbol, in: memory.stats(c), count: statesCount &+ 1)
                let f = memory.freq(s)
                if f < Self.maxFrequency - 9 {
                    memory.setFreq(s, f &+ 1)
                    memory.setSummFreq(c, memory.summFreq(c) &+ 1)
                }
            } else {
                s = memory.oneState(c)
                let f = memory.freq(s)
                if f < 24, Self.numStats(memory, memory.suffix(c)) == 0 { memory.setFreq(s, f &+ 1) }
            }
            let successor = memory.successor(s)
            if successor != upBranch {
                c = successor
                if count == 0 { return c }
                break
            }
            states[count] = s
            count += 1
        }

        let newSymbol = memory.u8(upBranch)
        upBranch &+= 1
        let flags = Self.highFlag4(foundSymbol) &+ Self.highFlag3(newSymbol)
        let newFreq: UInt32
        let statesCount = Self.numStats(memory, c)
        if statesCount == 0 {
            newFreq = memory.freq(memory.oneState(c))
        } else {
            let s = memory.findState(newSymbol, in: memory.stats(c), count: statesCount &+ 1)
            let cf = memory.freq(s) &- 1
            let s0 = memory.summFreq(c) &- statesCount &- cf
            // `s0` isn't 0 there: a context's sum is more than its states' frequencies. (Were it, a division would trap.)
            newFreq = 1 &+ (2 &* cf <= s0 ? (5 &* cf > s0 ? 1 : 0) : (cf &+ 2 &* s0 &- 3) / max(s0, 1))
        }
        // A new context's first eight bytes: no more states, the flags, the state.
        let first = flags << 8 | newSymbol << 16 | (newFreq & 0xFF) << 24
        repeat {
            let c1: UInt32
            if hiUnit != loUnit {
                hiUnit &-= Self.unitSize
                c1 = hiUnit
            } else if freeList[0] != 0 {
                c1 = removeNode(0)
            } else {
                c1 = allocUnitsRare(0)
                if c1 == 0 { return 0 }
            }
            memory.setU32(c1, first)
            memory.setU32(c1 &+ 4, upBranch)
            memory.setSuffix(c1, c)
            count -= 1
            memory.setSuccessor(states[count], c1)
            c = c1
        } while count != 0
        return c
    }

    /// Follows a found state with no successor down the orders to one with one, each given the text's end as its successor.
    ///
    /// - Parameters: As ``createSuccessors(skip:_:_:)``'s.
    /// - Returns: The context to go on from, or 0 when there's no room.
    @inline(never)
    private mutating func reduceOrder(_ state: UInt32, _ context: UInt32) -> UInt32 {
        let memory = memory
        let found = foundState
        let foundSymbol = memory.symbol(found)
        let upBranch = text
        var c = context
        var s = state
        memory.setSuccessor(found, upBranch)
        orderFall &+= 1
        if s != 0 { c = memory.suffix(c) }
        while true {
            if s == 0 {
                let next = memory.suffix(c)
                if next == 0 { return c }
                c = next
                let statesCount = Self.numStats(memory, c)
                if statesCount != 0 {
                    s = memory.findState(foundSymbol, in: memory.stats(c), count: statesCount &+ 1)
                    let f = memory.freq(s)
                    if f < Self.maxFrequency - 9 {
                        memory.setFreq(s, f &+ 2)
                        memory.setSummFreq(c, memory.summFreq(c) &+ 2)
                    }
                } else {
                    s = memory.oneState(c)
                    let f = memory.freq(s)
                    memory.setFreq(s, f &+ (f < 32 ? 1 : 0))
                }
            }
            if memory.successor(s) != 0 { break }
            memory.setSuccessor(s, upBranch)
            orderFall &+= 1
            s = 0
        }
        if memory.successor(s) <= upBranch {
            foundState = s
            let successor = createSuccessors(skip: false, 0, c)
            memory.setSuccessor(s, successor)
            foundState = found
        }
        let successor = memory.successor(s)
        if orderFall == 1, context == maxContext {
            memory.setSuccessor(found, successor)
            text &-= 1
        }
        return successor
    }

    @inline(never)
    private mutating func updateModel() {
        let memory = memory
        let found = foundState
        let (foundLow, foundHigh) = memory.state(found)
        let foundSymbol = foundLow & 0xFF
        let foundFreq = foundLow >> 8 & 0xFF
        var minSuccessor = foundLow >> 16 | foundHigh << 16
        let mc = minContext
        var c = maxContext

        var s: UInt32 = 0
        let lower = memory.suffix(mc)
        if foundFreq < Self.maxFrequency / 4, lower != 0 {
            // The symbol's frequency in the next order's context goes up too.
            let count = Self.numStats(memory, lower)
            if count == 0 {
                s = memory.oneState(lower)
                let f = memory.freq(s)
                if f < 32 { memory.setFreq(s, f &+ 1) }
            } else {
                let states = memory.stats(lower)
                s = memory.findState(foundSymbol, in: states, count: count &+ 1)
                var f = memory.freq(s)
                if s != states, f >= memory.freq(s &- 6) {
                    memory.swapStates(s, s &- 6)
                    s &-= 6
                    f = memory.freq(s)
                }
                if f < Self.maxFrequency - 9 {
                    memory.setFreq(s, f &+ 2)
                    memory.setSummFreq(lower, memory.summFreq(lower) &+ 2)
                }
            }
        }

        if orderFall == 0, minSuccessor != 0 {
            let successor = createSuccessors(skip: true, s, mc)
            memory.setSuccessor(found, successor)
            if successor == 0 {
                restoreModel(c)
                return
            }
            minContext = successor
            maxContext = successor
            return
        }

        memory.setU8(text, foundSymbol)
        text &+= 1
        if text >= unitsStart {
            restoreModel(c)
            return
        }
        var maxSuccessor = text
        if minSuccessor == 0 {
            minSuccessor = reduceOrder(s, mc)
        } else if minSuccessor < unitsStart {
            minSuccessor = createSuccessors(skip: false, s, mc)
        }
        if minSuccessor == 0 {
            restoreModel(c)
            return
        }
        orderFall &-= 1
        if orderFall == 0 {
            maxSuccessor = minSuccessor
            if c != mc { text &-= 1 }
        }

        // The symbol goes into the contexts of higher orders, which it wasn't found in.
        let flag = Self.highFlag3(foundSymbol)
        let ns = Self.numStats(memory, mc)
        let s0 = memory.summFreq(mc) &- ns &- foundFreq
        while c != mc {
            let ns1 = Self.numStats(memory, c)
            var sum: UInt32
            var states: UInt32
            if ns1 != 0 {
                states = memory.stats(c)
                if ns1 & 1 != 0 {
                    // The vector's full: one more unit.
                    let units = (ns1 &+ 1) >> 1
                    let i = u2i(units)
                    if i != u2i(units &+ 1) {
                        let moved = allocUnits(i &+ 1)
                        if moved == 0 {
                            restoreModel(c)
                            return
                        }
                        memory.copyUnits(to: moved, from: states, units: units)
                        insertNode(states, i)
                        memory.setStats(c, moved)
                        states = moved
                    }
                }
                sum = memory.summFreq(c) &+ (3 &* ns1 &+ 1 < ns ? 1 : 0)
            } else {
                states = allocUnits(0)
                if states == 0 {
                    restoreModel(c)
                    return
                }
                memory.copyState(to: states, from: memory.oneState(c))
                memory.setStats(c, states)
                var f = memory.freq(states)
                f = f < Self.maxFrequency / 4 - 1 ? f << 1 : Self.maxFrequency - 4
                memory.setFreq(states, f)
                sum = f &+ initEscape &+ (ns > 2 ? 1 : 0)
            }
            var cf = 2 &* (sum &+ 6) &* foundFreq
            let sf = s0 &+ sum
            if cf < 6 &* sf {
                cf = 1 &+ (cf > sf ? 1 : 0) &+ (cf >= 4 &* sf ? 1 : 0)
                sum &+= 4
            } else {
                cf = 4 &+ (cf > 9 &* sf ? 1 : 0) &+ (cf > 12 &* sf ? 1 : 0) &+ (cf > 15 &* sf ? 1 : 0)
                sum &+= cf
            }
            let new = states &+ (ns1 &+ 1) &* 6
            memory.setU16(new, foundSymbol | cf << 8)
            memory.setSuccessor(new, maxSuccessor)
            Self.setNumStats(memory, c, ns1 &+ 1)
            Self.setFlags(memory, c, Self.flags(memory, c) | flag)
            memory.setSummFreq(c, sum)
            c = memory.suffix(c)
        }
        minContext = minSuccessor
        maxContext = minSuccessor
    }

    /// Halves the frequencies of the found state's context, sorted again, and drops the states left with none.
    @inline(never)
    private mutating func rescale() {
        let memory = memory
        let mc = minContext
        let states = memory.stats(mc)
        var s = foundState
        if s != states {
            let saved = memory.state(s)
            repeat {
                memory.copyState(to: s, from: s &- 6)
                s &-= 6
            } while s != states
            memory.setState(s, saved)
        }
        var sumFreq = memory.freq(s)
        var escFreq = memory.summFreq(mc) &- sumFreq
        let adder: UInt32 = orderFall != 0 ? 1 : 0
        sumFreq = (sumFreq &+ 4 &+ adder) >> 1
        let count = Self.numStats(memory, mc)
        var i = count
        memory.setFreq(s, sumFreq)
        repeat {
            s &+= 6
            var f = memory.freq(s)
            escFreq &-= f
            f = (f &+ adder) >> 1
            sumFreq &+= f
            memory.setFreq(s, f)
            if f > memory.freq(s &- 6) {
                let saved = memory.state(s)
                var s1 = s
                repeat {
                    memory.copyState(to: s1, from: s1 &- 6)
                    s1 &-= 6
                } while s1 != states && f > memory.freq(s1 &- 6)
                memory.setState(s1, saved)
            }
            i &-= 1
        } while i != 0

        if memory.freq(s) == 0 {
            var removed: UInt32 = 0
            repeat {
                removed &+= 1
                s &-= 6
            } while memory.freq(s) == 0
            escFreq &+= removed
            let newCount = count &- removed
            Self.setNumStats(memory, mc, newCount)
            let n0 = (count &+ 2) >> 1
            if newCount == 0 {
                let (low, high) = memory.state(states)
                // The escape's frequency isn't 0: a state was removed. (Were it, by wrapping, a division would trap.)
                let f = min((2 &* (low >> 8 & 0xFF) &+ escFreq &- 1) / max(escFreq, 1), Self.maxFrequency / 3)
                Self.setFlags(memory, mc, Self.flags(memory, mc) & Self.flagPreviousHigh &+ Self.highFlag3(low & 0xFF))
                let one = memory.oneState(mc)
                memory.setState(one, (low, high))
                memory.setFreq(one, f)
                foundState = one
                insertNode(states, u2i(n0))
                return
            }
            let n1 = (newCount &+ 2) >> 1
            if n0 != n1 { memory.setStats(mc, shrinkUnits(states, n0, n1)) }
        }
        memory.setSummFreq(mc, sumFreq &+ escFreq &- (escFreq >> 1))
        Self.setFlags(memory, mc, Self.flags(memory, mc) | Self.flagRescaled)
        foundState = memory.stats(mc)
    }

    /// Goes to the context after the found state: straight there if the model's at its full order and has it.
    @inline(__always)
    private mutating func nextContext(_ successor: UInt32) {
        if orderFall == 0, successor >= unitsStart {
            minContext = successor
            maxContext = successor
        } else {
            updateModel()
        }
    }

    // MARK: Decoding

    /// The next symbol: 0–255, −1 at the end marker (an escape out of the order-0 context), −2 for invalid data.
    @inline(__always)
    private mutating func decodeSymbol(_ coder: inout Coder) -> Int {
        let memory = memory
        let charMask = charMask
        let context = minContext
        // Unsafe: the mask's 256 bytes in `tables`.
        let maskBytes = unsafe tables + Layout.charMask
        var masked = Self.numStats(memory, context)
        if masked != 0 {
            let states = memory.stats(context)
            let summ = memory.summFreq(context)
            // A sum above the range is taken for the range, as 7-Zip's encoder does too.
            let total = min(summ, coder.range)
            guard total != 0 else { return -2 }
            var count = coder.threshold(total)
            var hiCount = count
            // Unsafe (the loads through `p`): the context's `masked + 1` states from `first`.
            let first = unsafe memory.statePointer(states, count: masked &+ 1)
            let firstFreq = unsafe UInt32(first.load(fromByteOffset: 1, as: UInt8.self))
            count &-= firstFreq
            if Int32(bitPattern: count) < 0 {
                coder.decode(0, firstFreq)
                coder.normalize()
                foundState = states
                let sym = memory.symbol(states)
                let success: UInt32 = 2 &* firstFreq >= summ ? 1 : 0
                previousSuccess = success
                runLength &+= Int32(bitPattern: success)
                memory.setSummFreq(context, summ &+ 4)
                let f = firstFreq &+ 4
                memory.setFreq(states, f)
                if f > Self.maxFrequency { rescale() }
                nextContext(memory.successor(foundState))
                return Int(sym)
            }
            previousSuccess = 0
            var p = unsafe first
            var previousFreq = firstFreq
            var left = masked
            repeat {
                unsafe p += 6
                let f = unsafe UInt32(p.load(fromByteOffset: 1, as: UInt8.self))
                count &-= f
                if Int32(bitPattern: count) < 0 {
                    coder.decode((hiCount &- count) &- f, f)
                    coder.normalize()
                    var s = unsafe memory.stateOffset(p)
                    let sym = unsafe Int(p.load(as: UInt8.self))
                    memory.setSummFreq(context, summ &+ 4)
                    memory.setFreq(s, f &+ 4)
                    if f &+ 4 > previousFreq {
                        memory.swapStates(s, s &- 6)
                        s &-= 6
                        foundState = s
                        if f &+ 4 > Self.maxFrequency { rescale() }
                    } else {
                        foundState = s
                    }
                    nextContext(memory.successor(foundState))
                    return sym
                }
                previousFreq = f
                left &-= 1
            } while left != 0
            if hiCount >= total { return -2 }
            hiCount &-= count
            coder.decode(hiCount, total &- hiCount)
            unsafe maskBytes.initializeMemory(as: UInt8.self, repeating: 0xFF, count: 256)
            // Unsafe (the loads through `q`): the same states, every one masked.
            var q = unsafe first
            repeat {
                charMask[Int(unsafe q.load(as: UInt8.self))] = 0
                unsafe q += 6
            } while unsafe q <= p
        } else {
            let s = memory.oneState(context)
            let (low, high) = memory.state(s)
            let f = low >> 8 & 0xFF
            let sym = Int(low & 0xFF)
            var column = Int(previousSuccess)
            column &+= Int((runLength >> 26) & 0x20)
            column &+= Int(ns2BSIndex[Int(Self.numStats(memory, memory.suffix(context)))])
            column &+= Int(Self.flags(memory, context))
            let index = Int(ns2Index[Int(f) &- 1]) &* 64 &+ column
            var probability = UInt32(binarySumm[index])
            let size0 = (coder.range >> 14) &* probability
            probability = probability &- ((probability &+ (1 << (Self.periodBits - 2))) >> Self.periodBits)
            if coder.code < size0 {
                binarySumm[index] = UInt16(truncatingIfNeeded: probability &+ (1 << Self.intBits))
                coder.decodeBit0(size0)
                foundState = s
                previousSuccess = 1
                runLength &+= 1
                memory.setFreq(s, f &+ (f < 196 ? 1 : 0))
                nextContext(low >> 16 | high << 16)
                return sym
            }
            binarySumm[index] = UInt16(truncatingIfNeeded: probability)
            initEscape = UInt32(expEscape[Int(probability >> 10)])
            coder.decodeBit1(size0)
            unsafe maskBytes.initializeMemory(as: UInt8.self, repeating: 0xFF, count: 256)
            charMask[sym] = 0
            previousSuccess = 0
        }

        var mc = context
        var fall = orderFall
        while true {
            coder.normalize()
            var statesCount: UInt32
            repeat {
                fall &+= 1
                let next = memory.suffix(mc)
                if next == 0 {
                    orderFall = fall
                    return -1
                }
                mc = next
                statesCount = Self.numStats(memory, mc)
            } while statesCount == masked
            // Unsafe (`first` and what's read from it): the context's states, and the mask's 256 bytes.
            let first = unsafe memory.statePointer(memory.stats(mc), count: statesCount &+ 1)
            let unmasked = unsafe PPMdMaskVectors.total(first, count: statesCount &+ 1, mask: UnsafeRawPointer(maskBytes))

            // The escape's frequency, from the SEE context.
            var see = Layout.dummySee
            var escape: UInt32 = 1
            if statesCount != 255 {
                see = (Int(ns2Index[Int(statesCount &+ 2)]) &- 3) &* 32
                see &+= memory.summFreq(mc) > 11 &* (statesCount &+ 1) ? 1 : 0
                see &+= 2 &* statesCount < UInt32(Self.numStats(memory, memory.suffix(mc))) &+ masked ? 2 : 0
                see &+= Int(Self.flags(memory, mc))
                let summ = UInt32(seeSumm[see])
                let r = summ >> UInt32(seeShift[see])
                seeSumm[see] = UInt16(truncatingIfNeeded: summ &- r)
                escape = r &+ (r == 0 ? 1 : 0)
            }

            let frequencySum = escape &+ unmasked
            let total = min(frequencySum, coder.range)
            guard total != 0 else { return -2 }
            var count = coder.threshold(total)
            if count < unmasked {
                let hiCount = count
                let p = unsafe PPMdMaskVectors.find(&count, in: first, count: statesCount &+ 1, mask: UnsafeRawPointer(maskBytes))
                // The state ending the walk is unmasked (a masked one subtracts 0), so its frequency is what it took.
                let f = unsafe UInt32(p.load(fromByteOffset: 1, as: UInt8.self))
                let sym = unsafe Int(p.load(as: UInt8.self))
                coder.decode((hiCount &- count) &- f, f)
                coder.normalize()
                if seeShift[see] < UInt8(Self.periodBits) {
                    seeCount[see] &-= 1
                    if seeCount[see] == 0 {
                        seeSumm[see] = seeSumm[see] &<< 1
                        seeCount[see] = UInt8(truncatingIfNeeded: 3 << Int(seeShift[see]))
                        seeShift[see] &+= 1
                    }
                }
                let s = unsafe memory.stateOffset(p)
                orderFall = fall
                minContext = mc
                foundState = s
                runLength = initRunLength
                memory.setSummFreq(mc, memory.summFreq(mc) &+ 4)
                memory.setFreq(s, f &+ 4)
                if f &+ 4 > Self.maxFrequency { rescale() }
                updateModel()
                return sym
            }
            if count >= total { return -2 }
            coder.decode(unmasked, total &- unmasked)
            seeSumm[see] = UInt16(truncatingIfNeeded: UInt32(seeSumm[see]) &+ frequencySum)
            // Unsafe (the loads through `p`): the context's states from `first`.
            var p = unsafe first
            let end = unsafe first + Int(statesCount &+ 1) * 6
            repeat {
                charMask[Int(unsafe p.load(as: UInt8.self))] = 0
                unsafe p += 6
            } while unsafe p != end
            masked = statesCount
        }
    }

    /// Decodes up to `count` symbols into `output`, stopping early once the input position reaches `limit` (a refill
    /// is due) or on an error.
    ///
    /// - Precondition: `output` has room for `count` bytes.
    package mutating func decode(into output: inout OutputRawSpan, count: Int, stoppingAt limit: Int) -> PPMdRun {
        precondition(count >= 0 && count <= output.freeCapacity, "Decoding more symbols than the output has room for")
        guard count > 0 else { return PPMdRun(produced: 0, status: .done, position: coder.position) }
        return output.withFreeCapacity(byteCount: count) { span, written in
            span.withUnsafeMutableBytes { buffer in
                // Unsafe: the output's free room, `count` > 0 bytes (so a base address), written by the run below
                // up to `count` bytes, and only what it reports as produced is counted.
                let run = unsafe decodeSymbols(into: buffer.baseAddress!.assumingMemoryBound(to: UInt8.self), count: count, stoppingAt: limit)
                written = run.produced
                return run
            }
        }
    }

    /// ``decode(into:count:stoppingAt:)`` into raw memory. The range decoder is a local for the whole run: no function called here reads it.
    @unsafe @inline(never)
    private mutating func decodeSymbols(into output: UnsafeMutablePointer<UInt8>, count: Int, stoppingAt limit: Int) -> PPMdRun {
        var coder = coder
        var produced = 0
        var status = PPMdRun.Status.done
        while produced < count {
            if coder.position >= limit {
                status = .refill
                break
            }
            let symbol = decodeSymbol(&coder)
            if coder.overrun {
                status = .overrun
                break
            }
            if symbol < 0 {
                status = symbol == -1 ? .endMarker : .invalid
                break
            }
            // Unsafe: a store into the caller's room. Safe: `produced` is below `count`, the room it has.
            unsafe output[produced] = UInt8(truncatingIfNeeded: symbol)
            produced &+= 1
        }
        self.coder = coder
        return PPMdRun(produced: produced, status: status, position: coder.position)
    }
}

/// ``PPMdI``'s tables' layout: each one's offset in its `tables` (each aligned for its element), and the total.
private enum PPMdILayout {
    /// The SEE contexts and the dummy one after them.
    static var seeContexts: Int { dummySee + 1 }
    static var dummySee: Int { 24 * 32 }

    static var charMask: Int { 0 } // 256
    static var binarySumm: Int { charMask + 256 } // 25 × 64 UInt16
    static var seeSumm: Int { binarySumm + 25 * 64 * 2 } // 769 UInt16
    static var freeList: Int { seeSumm + 772 * 2 } // 38 UInt32
    static var stamps: Int { freeList + 40 * 4 } // 38 UInt32
    static var seeShift: Int { stamps + 40 * 4 } // 769
    static var seeCount: Int { seeShift + 772 } // 769
    static var indexToUnits: Int { seeCount + 772 } // 38
    static var unitsToIndex: Int { indexToUnits + 40 } // 128
    static var ns2BSIndex: Int { unitsToIndex + 128 } // 256
    static var ns2Index: Int { ns2BSIndex + 256 } // 260
    static var expEscape: Int { ns2Index + 260 } // 16
    static var size: Int { expEscape + 16 }
}
