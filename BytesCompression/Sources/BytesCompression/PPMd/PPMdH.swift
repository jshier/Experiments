internal import Bytes

/// PPMd variant H: Dmitry Shkarin's PPMd var.H model (7-Zip's `Ppmd7.c` and the decoding half of `Ppmd7Dec.c` and
/// `Ppmd7aDec.c`, ported), generic over its range decoder: 7z's (``PPMd7zDecoder``) or RAR 2.9's carry-less one.
///
/// The model lives in one block of `memorySize` bytes, as 7-Zip's does: raw text grows up from the bottom, 12-byte units
/// (contexts, and vectors of 6-byte states) are allocated from both ends of the rest, and references between them are
/// 32-bit offsets from the block's start. When the block is full the model restarts. The input drives only which
/// symbols are chosen; every offset the model follows is one it made, so the block's accesses stay within it by the
/// model's own invariants (as in 7-Zip's C, which this follows statement for statement). Debug builds check the
/// accesses made through the offset accessors against the block; the pointer walks over a context's states (the
/// searches and the masked sums) are bounded by the counts `statePointer` checks there. With RAR's decoder (whose
/// model carries across a solid stream's files) the model also makes unrar 7.3.2's checks before each symbol
/// (`Coder.checksModel`): the context and its states within the block, `NumMasked` no more than `NumStats`, and
/// `NumStats` not 0. They reject a reference out of the block; they don't make a damaged model safe (a suffix cycle
/// would loop), and needn't: every error return comes before the model is updated, so input can't damage it.
@safe
package struct PPMdH<Coder: PPMdRangeDecoder>: ~Copyable {
    static var unitSize: Int { 12 }
    static var maxFrequency: UInt32 { 124 }
    static var indexCount: Int { 38 }
    static var intBits: Int { 7 }
    static var periodBits: Int { 7 }
    static var binScale: Int { 1 << (intBits + periodBits) }

    /// The block: `alignOffset + size` bytes (and a unit more, so a stray read at the end stays inside).
    /// The block's memory (`GrowableWorkspace`: mapped from 9 MiB, so freeing it gives it back to the system), and its
    /// start, kept for the loops.
    private var block = GrowableWorkspace()
    private var memory: UnsafeMutableRawPointer
    private(set) var allocated: Int
    package private(set) var size: UInt32
    private var alignOffset: UInt32

    // The model's state, as 7-Zip's `CPpmd7` (pointers as offsets from `memory`).
    private var minContext: UInt32 = 0
    private var maxContext: UInt32 = 0
    private var foundState: UInt32 = 0
    private var orderFall: UInt32 = 0
    private var initEscape: UInt32 = 0
    private var previousSuccess: UInt32 = 0
    private var maxOrder: UInt32 = 0
    private var hiBitsFlag: UInt32 = 0
    private var runLength: Int32 = 0
    private var initRunLength: Int32 = 0
    private var glueCount: UInt32 = 0
    private var text: UInt32 = 0
    private var unitsStart: UInt32 = 0
    private var loUnit: UInt32 = 0
    private var hiUnit: UInt32 = 0

    // The model's tables, in one allocation of their own (`tables`): written in place through pointers, where arrays
    // stored in the decoder checked their uniqueness at every write (a call each: `charMask`'s 256 at every escape).
    private let tables: UnsafeMutableRawPointer
    private let indexToUnits: PPMdTable<UInt8>
    private let unitsToIndex: PPMdTable<UInt8>
    private let freeList: PPMdTable<UInt32>
    private let ns2BSIndex: PPMdTable<UInt8>
    private let ns2Index: PPMdTable<UInt8>
    /// SEE contexts: 25 × 16, then the dummy one at 400. Each: summ, shift, count.
    private let seeSumm: PPMdTable<UInt16>
    private let seeShift: PPMdTable<UInt8>
    private let seeCount: PPMdTable<UInt8>
    private let binarySumm: PPMdTable<UInt16>
    private let charMask: PPMdTable<UInt8>
    private let expEscape: PPMdTable<UInt8>

    private typealias Layout = PPMdHLayout

    /// The range decoder, reading the input its owner stages.
    package var coder: Coder

    /// A decoder with a model of `memorySize` bytes (2 KiB to 4 GiB − 36, 7-Zip's limits; checked by the caller).
    init(allocating memorySize: UInt32) {
        size = memorySize
        alignOffset = (4 &- memorySize) & 3
        allocated = Int(alignOffset) + Int(memorySize) + Self.unitSize
        block.reserve(allocated, zeroed: false)
        // Unsafe: the block's start. Safe: `reserve` allocated it (a nonzero size), and it lives with `block`.
        unsafe memory = block.base!
        // Unsafe (the table pointers): views of one zeroed allocation, owned by this decoder and freed once in
        // `deinit`, at the offsets `Layout` gives (each table within it, aligned for its elements).
        unsafe tables = UnsafeMutableRawPointer.allocate(byteCount: Layout.size, alignment: 16)
        unsafe tables.initializeMemory(as: UInt8.self, repeating: 0, count: Layout.size)
        binarySumm = unsafe PPMdTable(tables + Layout.binarySumm, count: 128 * 64)
        seeSumm = unsafe PPMdTable(tables + Layout.seeSumm, count: 401)
        freeList = unsafe PPMdTable(tables + Layout.freeList, count: 38)
        charMask = unsafe PPMdTable(tables + Layout.charMask, count: 256)
        seeShift = unsafe PPMdTable(tables + Layout.seeShift, count: 401)
        seeCount = unsafe PPMdTable(tables + Layout.seeCount, count: 401)
        indexToUnits = unsafe PPMdTable(tables + Layout.indexToUnits, count: 40)
        unitsToIndex = unsafe PPMdTable(tables + Layout.unitsToIndex, count: 128)
        ns2BSIndex = unsafe PPMdTable(tables + Layout.ns2BSIndex, count: 256)
        ns2Index = unsafe PPMdTable(tables + Layout.ns2Index, count: 256)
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
        ns2BSIndex[0] = 0 << 1
        ns2BSIndex[1] = 1 << 1
        for index in 2..<11 {
            ns2BSIndex[index] = 2 << 1
        }
        for index in 11..<256 {
            ns2BSIndex[index] = 3 << 1
        }
        for index in 0..<3 {
            ns2Index[index] = UInt8(index)
        }
        var m = 3
        k = 1
        for index in 3..<256 {
            ns2Index[index] = UInt8(m)
            k -= 1
            if k == 0 {
                m += 1
                k = m - 2
            }
        }
    }

    deinit {
        // Unsafe: frees the tables `init` allocated, once (`block` frees itself).
        unsafe tables.deallocate()
    }

    /// Makes the block `memorySize` bytes for the next ``startModel(order:)``, reusing it when it's large enough (RAR's
    /// blocks restart with their own sizes; the memory grows only). The model must be started before decoding again.
    mutating func resize(memorySize: UInt32) {
        let offset = (4 &- memorySize) & 3
        let needed = Int(offset) + Int(memorySize) + Self.unitSize
        if needed > allocated {
            block.reserve(needed, zeroed: false)
            // Unsafe: the new block's start. Safe: as `init`'s.
            unsafe memory = block.base!
            allocated = needed
        }
        size = memorySize
        alignOffset = offset
    }

    /// Fills `charMask` with 0xFF: every symbol unmasked.
    @inline(__always)
    private func unmaskAll() {
        // Unsafe: 256 bytes at the mask's offset in `tables` (its whole extent, `Layout`).
        unsafe (tables + Layout.charMask).initializeMemory(as: UInt8.self, repeating: 0xFF, count: 256)
    }

    // MARK: The block's accesses

    @inline(__always)
    private func check(_ offset: UInt32, _ width: Int) {
        assert(Int(offset) + width <= allocated, "PPMd access outside its block")
    }

    @inline(__always)
    private func u8(_ offset: UInt32) -> UInt32 {
        check(offset, 1)
        // Unsafe: a load from the block. Safe: `offset` is one the model made, inside the block (its invariants; checked
        // in debug builds).
        return UInt32(unsafe memory.load(fromByteOffset: Int(offset), as: UInt8.self))
    }

    @inline(__always)
    private func setU8(_ offset: UInt32, _ value: UInt32) {
        check(offset, 1)
        // Unsafe and safe as `u8`: a store inside the block.
        unsafe memory.storeBytes(of: UInt8(truncatingIfNeeded: value), toByteOffset: Int(offset), as: UInt8.self)
    }

    @inline(__always)
    private func u16(_ offset: UInt32) -> UInt32 {
        check(offset, 2)
        // Unsafe and safe as `u8` (unaligned: states are 6 bytes).
        return UInt32(unsafe memory.loadUnaligned(fromByteOffset: Int(offset), as: UInt16.self))
    }

    @inline(__always)
    private func setU16(_ offset: UInt32, _ value: UInt32) {
        check(offset, 2)
        // Unsafe and safe as `u8`.
        unsafe memory.storeBytes(of: UInt16(truncatingIfNeeded: value), toByteOffset: Int(offset), as: UInt16.self)
    }

    @inline(__always)
    private func u32(_ offset: UInt32) -> UInt32 {
        check(offset, 4)
        // Unsafe and safe as `u8` (unaligned: a state's successor is at its third byte).
        return unsafe memory.loadUnaligned(fromByteOffset: Int(offset), as: UInt32.self)
    }

    @inline(__always)
    private func setU32(_ offset: UInt32, _ value: UInt32) {
        check(offset, 4)
        // Unsafe and safe as `u8`.
        unsafe memory.storeBytes(of: value, toByteOffset: Int(offset), as: UInt32.self)
    }

    /// Copies `units` 12-byte units.
    /// The states of a vector of `count` at `states`, as a pointer for the hot loops to walk (post-indexed loads, no
    /// offset arithmetic per access).
    @inline(__always)
    private func statePointer(_ states: UInt32, count: UInt32) -> UnsafeRawPointer {
        check(states, Int(count) * 6)
        // Unsafe: pointer arithmetic within the block. Safe: a vector the model allocated (checked in debug builds);
        // the walks below stay within its `count` states by the model's invariants, as `u8`'s accesses do.
        return unsafe UnsafeRawPointer(memory + Int(states))
    }

    /// The state for `symbol` in `context`, a context of several states that has it (the model's invariant).
    @inline(__always)
    private func findState(_ symbol: UInt32, in context: UInt32) -> UInt32 {
        var p = unsafe statePointer(stats(context), count: numStats(context))
        let target = UInt8(truncatingIfNeeded: symbol)
        // Unsafe: loads from the context's states, which hold the symbol.
        while unsafe p.load(as: UInt8.self) != target {
            unsafe p += 6
        }
        return unsafe stateOffset(p)
    }

    /// The offset of a state `statePointer` walked to.
    @inline(__always)
    private func stateOffset(_ pointer: UnsafeRawPointer) -> UInt32 {
        // Unsafe: the distance between two pointers into the block (`pointer` from `statePointer`).
        UInt32(truncatingIfNeeded: unsafe pointer - UnsafeRawPointer(memory))
    }

    private func copyUnits(to destination: UInt32, from source: UInt32, units: UInt32) {
        let count = Int(units) * Self.unitSize
        check(destination, count)
        check(source, count)
        // Unsafe: a copy within the block (`memmove`). Safe: both ranges are units the model allocated (checked in
        // debug builds).
        unsafe (memory + Int(destination)).copyMemory(from: memory + Int(source), byteCount: count)
    }

    // A context (12 bytes): NumStats (2), SummFreq (2) or a one-state context's symbol and frequency, Stats (4) or its
    // successor, Suffix (4). Its one state is the 6 bytes at offset 2.
    @inline(__always) private func numStats(_ context: UInt32) -> UInt32 { u16(context) }
    @inline(__always) private func setNumStats(_ context: UInt32, _ value: UInt32) { setU16(context, value) }
    @inline(__always) private func summFreq(_ context: UInt32) -> UInt32 { u16(context &+ 2) }
    @inline(__always) private func setSummFreq(_ context: UInt32, _ value: UInt32) { setU16(context &+ 2, value) }
    @inline(__always) private func stats(_ context: UInt32) -> UInt32 { u32(context &+ 4) }
    @inline(__always) private func setStats(_ context: UInt32, _ value: UInt32) { setU32(context &+ 4, value) }
    @inline(__always) private func suffix(_ context: UInt32) -> UInt32 { u32(context &+ 8) }
    @inline(__always) private func setSuffix(_ context: UInt32, _ value: UInt32) { setU32(context &+ 8, value) }
    @inline(__always) private func oneState(_ context: UInt32) -> UInt32 { context &+ 2 }

    // A state (6 bytes): Symbol, Freq, Successor (4, as two 16-bit halves, low first).
    @inline(__always) private func symbol(_ state: UInt32) -> UInt32 { u8(state) }
    @inline(__always) private func setSymbol(_ state: UInt32, _ value: UInt32) { setU8(state, value) }
    @inline(__always) private func freq(_ state: UInt32) -> UInt32 { u8(state &+ 1) }
    @inline(__always) private func setFreq(_ state: UInt32, _ value: UInt32) { setU8(state &+ 1, value) }
    @inline(__always) private func successor(_ state: UInt32) -> UInt32 { u32(state &+ 2) }
    @inline(__always) private func setSuccessor(_ state: UInt32, _ value: UInt32) { setU32(state &+ 2, value) }

    /// Swaps two adjacent states.
    private func swapStates(_ a: UInt32, _ b: UInt32) {
        let first = (u32(a), u16(a &+ 4))
        setU32(a, u32(b))
        setU16(a &+ 4, u16(b &+ 4))
        setU32(b, first.0)
        setU16(b &+ 4, first.1)
    }

    /// Copies a state.
    private func copyState(to destination: UInt32, from source: UInt32) {
        setU32(destination, u32(source))
        setU16(destination &+ 4, u16(source &+ 4))
    }

    @inline(__always) private func u2b(_ units: UInt32) -> UInt32 { units &* UInt32(Self.unitSize) }
    @inline(__always) private func u2i(_ units: UInt32) -> UInt32 { UInt32(unitsToIndex[Int(units) - 1]) }
    @inline(__always) private func i2u(_ index: UInt32) -> UInt32 { UInt32(indexToUnits[Int(index)]) }

    // MARK: The allocator

    private mutating func insertNode(_ node: UInt32, _ index: UInt32) {
        setU32(node, freeList[Int(index)])
        freeList[Int(index)] = node
    }

    private mutating func removeNode(_ index: UInt32) -> UInt32 {
        let node = freeList[Int(index)]
        freeList[Int(index)] = u32(node)
        return node
    }

    private mutating func splitBlock(_ block: UInt32, _ oldIndex: UInt32, _ newIndex: UInt32) {
        let units = i2u(oldIndex) - i2u(newIndex)
        let pointer = block &+ u2b(i2u(newIndex))
        var index = u2i(units)
        if i2u(index) != units {
            index -= 1
            let k = i2u(index)
            insertNode(pointer &+ u2b(k), units - k - 1)
        }
        insertNode(pointer, index)
    }

    /// Joins adjacent free blocks and refiles them by size (7-Zip's `Ppmd7_GlueFreeBlocks`).
    private mutating func glueFreeBlocks() {
        // A node: Stamp (2, 0 when free), NU (2), Next (4).
        glueCount = 255
        if loUnit != hiUnit { setU16(loUnit, 1) }
        var n: UInt32 = 0
        for index in 0..<UInt32(Self.indexCount) {
            let units = i2u(index)
            var next = freeList[Int(index)]
            freeList[Int(index)] = 0
            while next != 0 {
                let node = next
                next = u32(node)
                setU16(node, 0)
                setU16(node &+ 2, units)
                setU32(node &+ 4, n)
                n = node
            }
        }
        var head = n
        // Glue: `previous` is the field (head, or a node's Next) that points at `n`.
        var previousNode: UInt32 = 0
        while n != 0 {
            let node = n
            var units = u16(node &+ 2)
            n = u32(node &+ 4)
            if units == 0 {
                if previousNode == 0 { head = n } else { setU32(previousNode &+ 4, n) }
                continue
            }
            previousNode = node
            while true {
                let second = node &+ u2b(units)
                units &+= u16(second &+ 2)
                if u16(second) != 0 || units >= 0x10000 { break }
                setU16(node &+ 2, units)
                setU16(second &+ 2, 0)
            }
        }
        // Fill the lists.
        n = head
        while n != 0 {
            var node = n
            var units = u16(node &+ 2)
            n = u32(node &+ 4)
            if units == 0 { continue }
            while units > 128 {
                insertNode(node, UInt32(Self.indexCount - 1))
                units -= 128
                node &+= u2b(128)
            }
            var index = u2i(units)
            if i2u(index) != units {
                index -= 1
                let k = i2u(index)
                insertNode(node &+ u2b(k), units - k - 1)
            }
            insertNode(node, index)
        }
    }

    /// 0 when there's no room.
    private mutating func allocUnitsRare(_ index: UInt32) -> UInt32 {
        if glueCount == 0 {
            glueFreeBlocks()
            if freeList[Int(index)] != 0 { return removeNode(index) }
        }
        var i = index
        repeat {
            i += 1
            if i == UInt32(Self.indexCount) {
                let bytes = u2b(i2u(index))
                glueCount -= 1
                if unitsStart &- text > bytes {
                    unitsStart &-= bytes
                    return unitsStart
                }
                return 0
            }
        } while freeList[Int(i)] == 0
        let block = removeNode(i)
        splitBlock(block, i, index)
        return block
    }

    private mutating func allocUnits(_ index: UInt32) -> UInt32 {
        if freeList[Int(index)] != 0 { return removeNode(index) }
        let bytes = u2b(i2u(index))
        if hiUnit &- loUnit >= bytes {
            let block = loUnit
            loUnit &+= bytes
            return block
        }
        return allocUnitsRare(index)
    }

    // MARK: The model

    /// Starts the model with `order` (2–64).
    mutating func startModel(order: Int) {
        maxOrder = UInt32(order)
        restartModel()
    }

    private mutating func restartModel() {
        for index in 0..<Self.indexCount {
            freeList[index] = 0
        }
        text = alignOffset
        hiUnit = text &+ size
        loUnit = hiUnit &- size / 8 / UInt32(Self.unitSize) * 7 * UInt32(Self.unitSize)
        unitsStart = loUnit
        glueCount = 0
        orderFall = maxOrder
        initRunLength = -Int32(maxOrder < 12 ? maxOrder : 12) - 1
        runLength = initRunLength
        previousSuccess = 0

        hiUnit &-= UInt32(Self.unitSize)
        let context = hiUnit
        let states = loUnit
        loUnit &+= u2b(256 / 2)
        maxContext = context
        minContext = context
        foundState = states
        setNumStats(context, 256)
        setSummFreq(context, 256 + 1)
        setStats(context, states)
        setSuffix(context, 0)
        for index in 0..<UInt32(256) {
            let state = states &+ index &* 6
            setSymbol(state, index)
            setFreq(state, 1)
            setSuccessor(state, 0)
        }
        let initialBinaryEscapes: InlineArray<8, UInt16> = [0x3CDD, 0x1F3F, 0x59BF, 0x48F3, 0x64A1, 0x5ABC, 0x6632, 0x6051]
        for i in 0..<128 {
            for k in 0..<8 {
                let value = UInt16(Self.binScale - Int(initialBinaryEscapes[k]) / (i + 2))
                for m in stride(from: 0, to: 64, by: 8) {
                    binarySumm[i * 64 + k + m] = value
                }
            }
        }
        for i in 0..<25 {
            let summ = UInt16((5 * i + 10) << (Self.periodBits - 4))
            for k in 0..<16 {
                seeSumm[i * 16 + k] = summ
                seeShift[i * 16 + k] = UInt8(Self.periodBits - 4)
                seeCount[i * 16 + k] = 4
            }
        }
        seeSumm[400] = 0
        seeShift[400] = UInt8(Self.periodBits)
        seeCount[400] = 64
    }

    /// 0 when there's no room (the caller restarts the model).
    private mutating func createSuccessors() -> UInt32 {
        var c = minContext
        var upBranch = successor(foundState)
        var states = InlineArray<64, UInt32>(repeating: 0)
        var count = 0
        if orderFall != 0 {
            states[count] = foundState
            count += 1
        }
        while suffix(c) != 0 {
            c = suffix(c)
            let s: UInt32 = if numStats(c) != 1 {
                findState(symbol(foundState), in: c)
            } else {
                oneState(c)
            }
            let next = successor(s)
            if next != upBranch {
                c = next
                if count == 0 { return c }
                break
            }
            states[count] = s
            count += 1
        }
        let newSymbol = u8(upBranch)
        upBranch &+= 1
        let newFreq: UInt32
        if numStats(c) == 1 {
            newFreq = freq(oneState(c))
        } else {
            let s = findState(newSymbol, in: c)
            let cf = freq(s) &- 1
            let s0 = summFreq(c) &- numStats(c) &- cf
            newFreq = 1 &+ ((2 &* cf <= s0) ? (5 &* cf > s0 ? 1 : 0) : ((2 &* cf &+ s0 &- 1) / (2 &* s0) &+ 1))
        }
        repeat {
            let c1: UInt32
            if hiUnit != loUnit {
                hiUnit &-= UInt32(Self.unitSize)
                c1 = hiUnit
            } else if freeList[0] != 0 {
                c1 = removeNode(0)
            } else {
                c1 = allocUnitsRare(0)
                if c1 == 0 { return 0 }
            }
            setNumStats(c1, 1)
            setSymbol(oneState(c1), newSymbol)
            setFreq(oneState(c1), newFreq & 0xFF)
            setSuccessor(oneState(c1), upBranch)
            setSuffix(c1, c)
            count -= 1
            setSuccessor(states[count], c1)
            c = c1
        } while count != 0
        return c
    }

    private mutating func updateModel() {
        if freq(foundState) < Self.maxFrequency / 4, suffix(minContext) != 0 {
            let c = suffix(minContext)
            if numStats(c) == 1 {
                let s = oneState(c)
                if freq(s) < 32 { setFreq(s, freq(s) + 1) }
            } else {
                var s = stats(c)
                let sym = symbol(foundState)
                if symbol(s) != sym {
                    // Unsafe: loads from the context's states (`statePointer`); the found symbol is among them.
                    var p = unsafe statePointer(s, count: numStats(c))
                    let target = UInt8(truncatingIfNeeded: sym)
                    repeat {
                        unsafe p += 6
                    } while unsafe p.load(as: UInt8.self) != target
                    s = unsafe stateOffset(p)
                    if freq(s) >= freq(s &- 6) {
                        swapStates(s, s &- 6)
                        s &-= 6
                    }
                }
                if freq(s) < Self.maxFrequency - 9 {
                    setFreq(s, freq(s) + 2)
                    setSummFreq(c, summFreq(c) &+ 2)
                }
            }
        }

        if orderFall == 0 {
            minContext = createSuccessors()
            maxContext = minContext
            if minContext == 0 {
                restartModel()
                return
            }
            setSuccessor(foundState, minContext)
            return
        }

        setU8(text, symbol(foundState))
        text &+= 1
        if text >= unitsStart {
            restartModel()
            return
        }
        var maxSuccessor = text
        var minSuccessor = successor(foundState)
        if minSuccessor != 0 {
            if minSuccessor <= maxSuccessor {
                let cs = createSuccessors()
                if cs == 0 {
                    restartModel()
                    return
                }
                minSuccessor = cs
            }
            orderFall -= 1
            if orderFall == 0 {
                maxSuccessor = minSuccessor
                if maxContext != minContext { text &-= 1 }
            }
        } else {
            setSuccessor(foundState, maxSuccessor)
            minSuccessor = minContext
        }

        let mc = minContext
        var c = maxContext
        minContext = minSuccessor
        maxContext = minSuccessor
        if c == mc { return }

        let ns = numStats(mc)
        let s0 = summFreq(mc) &- ns &- (freq(foundState) &- 1)
        repeat {
            let ns1 = numStats(c)
            var sum: UInt32
            if ns1 != 1 {
                if ns1 & 1 == 0 {
                    let oldUnits = ns1 >> 1
                    let i = u2i(oldUnits)
                    if i != u2i(oldUnits + 1) {
                        let pointer = allocUnits(i + 1)
                        if pointer == 0 {
                            restartModel()
                            return
                        }
                        let old = stats(c)
                        copyUnits(to: pointer, from: old, units: oldUnits)
                        insertNode(old, i)
                        setStats(c, pointer)
                    }
                }
                sum = summFreq(c)
                let a: UInt32 = 2 &* ns1 < ns ? 1 : 0
                let b: UInt32 = (4 &* ns1 <= ns ? 1 : 0) & (sum <= 8 &* ns1 ? 1 : 0)
                sum &+= a &+ 2 &* b
            } else {
                let s = allocUnits(0)
                if s == 0 {
                    restartModel()
                    return
                }
                var f = freq(oneState(c))
                setSymbol(s, symbol(oneState(c)))
                setSuccessor(s, successor(oneState(c)))
                setStats(c, s)
                if f < Self.maxFrequency / 4 - 1 {
                    f <<= 1
                } else {
                    f = Self.maxFrequency - 4
                }
                setFreq(s, f)
                sum = f &+ initEscape &+ (ns > 3 ? 1 : 0)
            }
            let s = stats(c) &+ ns1 &* 6
            var cf = 2 &* (sum &+ 6) &* freq(foundState)
            let sf = s0 &+ sum
            setSymbol(s, symbol(foundState))
            setNumStats(c, ns1 + 1)
            setSuccessor(s, maxSuccessor)
            if cf < 6 &* sf {
                cf = 1 &+ (cf > sf ? 1 : 0) &+ (cf >= 4 &* sf ? 1 : 0)
                sum &+= 3
            } else {
                cf = 4 &+ (cf >= 9 &* sf ? 1 : 0) &+ (cf >= 12 &* sf ? 1 : 0) &+ (cf >= 15 &* sf ? 1 : 0)
                sum &+= cf
            }
            setSummFreq(c, sum)
            setFreq(s, cf)
            c = suffix(c)
        } while c != mc
    }

    private mutating func rescale() {
        let statsStart = stats(minContext)
        var s = foundState
        if s != statsStart {
            // Move the found state to the front.
            let saved = (u32(s), u16(s &+ 4))
            repeat {
                copyState(to: s, from: s &- 6)
                s &-= 6
            } while s != statsStart
            setU32(s, saved.0)
            setU16(s &+ 4, saved.1)
        }
        var sumFreq = freq(s)
        var escFreq = summFreq(minContext) &- sumFreq
        let adder: UInt32 = orderFall != 0 ? 1 : 0
        sumFreq = (sumFreq &+ 4 &+ adder) >> 1
        var i = numStats(minContext) - 1
        setFreq(s, sumFreq)
        repeat {
            s &+= 6
            var f = freq(s)
            escFreq &-= f
            f = (f &+ adder) >> 1
            sumFreq &+= f
            setFreq(s, f)
            if f > freq(s &- 6) {
                let saved = (u32(s), u16(s &+ 4))
                var s1 = s
                repeat {
                    copyState(to: s1, from: s1 &- 6)
                    s1 &-= 6
                } while s1 != statsStart && f > freq(s1 &- 6)
                setU32(s1, saved.0)
                setU16(s1 &+ 4, saved.1)
            }
            i -= 1
        } while i != 0

        if freq(s) == 0 {
            var removed: UInt32 = 0
            repeat {
                removed += 1
                s &-= 6
            } while freq(s) == 0
            escFreq &+= removed
            let mc = minContext
            let count = numStats(mc)
            let newCount = count - removed
            setNumStats(mc, newCount)
            let n0 = (count + 1) >> 1
            if newCount == 1 {
                var f = freq(statsStart)
                repeat {
                    escFreq >>= 1
                    f = (f &+ 1) >> 1
                } while escFreq > 1
                let one = oneState(mc)
                copyState(to: one, from: statsStart)
                setFreq(one, f)
                foundState = one
                insertNode(statsStart, u2i(n0))
                return
            }
            let n1 = (newCount + 1) >> 1
            if n0 != n1 {
                let i0 = u2i(n0)
                let i1 = u2i(n1)
                if i0 != i1 {
                    if freeList[Int(i1)] != 0 {
                        let pointer = removeNode(i1)
                        setStats(minContext, pointer)
                        copyUnits(to: pointer, from: statsStart, units: n1)
                        insertNode(statsStart, i0)
                    } else {
                        splitBlock(statsStart, i0, i1)
                    }
                }
            }
        }
        setSummFreq(minContext, sumFreq &+ escFreq &- (escFreq >> 1))
        foundState = stats(minContext)
    }

    /// The SEE context for an escape, and the escape frequency it gives.
    private mutating func makeEscapeFrequency(_ masked: UInt32) -> (see: Int, frequency: UInt32) {
        let mc = minContext
        let count = numStats(mc)
        guard count != 256 else { return (400, 1) }
        let nonMasked = count - masked
        var see = Int(ns2Index[Int(nonMasked) - 1]) * 16
        see += nonMasked < numStats(suffix(mc)) &- count ? 1 : 0
        see += 2 * (summFreq(mc) < 11 &* count ? 1 : 0)
        see += 4 * (masked > nonMasked ? 1 : 0)
        see += Int(hiBitsFlag)
        let summ = UInt32(seeSumm[see])
        let r = summ >> UInt32(seeShift[see])
        seeSumm[see] = UInt16(truncatingIfNeeded: summ &- r)
        return (see, r &+ (r == 0 ? 1 : 0))
    }

    private mutating func seeUpdate(_ see: Int) {
        if seeShift[see] < UInt8(Self.periodBits) {
            seeCount[see] &-= 1
            if seeCount[see] == 0 {
                seeSumm[see] = seeSumm[see] &<< 1
                seeCount[see] = UInt8(truncatingIfNeeded: 3 << Int(seeShift[see]))
                seeShift[see] += 1
            }
        }
    }

    private mutating func nextContext() {
        let c = successor(foundState)
        if orderFall == 0, c > text {
            minContext = c
            maxContext = c
        } else {
            updateModel()
        }
    }

    private mutating func update1() {
        var s = foundState
        let f = freq(s) &+ 4
        setSummFreq(minContext, summFreq(minContext) &+ 4)
        setFreq(s, f)
        if f > freq(s &- 6) {
            swapStates(s, s &- 6)
            s &-= 6
            foundState = s
            if f > Self.maxFrequency { rescale() }
        }
        nextContext()
    }

    private mutating func update1First() {
        let s = foundState
        let mc = minContext
        var f = freq(s)
        let summ = summFreq(mc)
        previousSuccess = 2 &* f > summ ? 1 : 0
        runLength &+= Int32(previousSuccess)
        setSummFreq(mc, summ &+ 4)
        f &+= 4
        setFreq(s, f)
        if f > Self.maxFrequency { rescale() }
        nextContext()
    }

    private mutating func update2() {
        let s = foundState
        let f = freq(s) &+ 4
        runLength = initRunLength
        setSummFreq(minContext, summFreq(minContext) &+ 4)
        setFreq(s, f)
        if f > Self.maxFrequency { rescale() }
        updateModel()
    }

    // MARK: Decoding

    /// Whether `context` could be a context of this block, as unrar 7.3.2 checks before using one: above the text
    /// area and a whole unit inside the block.
    @inline(__always)
    private func isContext(_ context: UInt32) -> Bool {
        context > text && context <= alignOffset &+ size &- UInt32(Self.unitSize)
    }

    /// Whether `context`'s states (`count` of them, 1 to 256) could be a vector of this block.
    @inline(__always)
    private func hasStates(_ context: UInt32, count: UInt32) -> Bool {
        let states = stats(context)
        return count &- 1 < 256 && states > text && UInt64(states) + UInt64(count) * 6 <= UInt64(alignOffset &+ size)
    }

    /// The next symbol: 0–255, −1 at the end marker (an escape out of the order-0 context), −2 for invalid data
    /// (a total the range can't divide, or with RAR's decoder, a context unrar's checks reject). RAR's `DecodeChar`
    /// returns −1 for both: any negative result.
    mutating func decodeSymbol() -> Int {
        if Coder.checksModel, !isContext(minContext) { return -2 }
        if numStats(minContext) != 1 {
            if Coder.checksModel, !hasStates(minContext, count: numStats(minContext)) { return -2 }
            var s = stats(minContext)
            let summ = summFreq(minContext)
            guard coder.isDivisible(summ) else { return -2 }
            var count = coder.threshold(summ)
            var hiCount = count
            count &-= freq(s)
            if Int32(bitPattern: count) < 0 {
                coder.decode(0, freq(s))
                coder.normalize()
                foundState = s
                let sym = symbol(s)
                update1First()
                return Int(sym)
            }
            previousSuccess = 0
            let statesCount = numStats(minContext)
            let first = unsafe statePointer(s, count: statesCount)
            // Unsafe (the loads through `p`): the context's `statesCount` states from `first`, the second to the last.
            var p = unsafe first
            var i = statesCount - 1
            repeat {
                unsafe p += 6
                let f = unsafe UInt32(p.load(fromByteOffset: 1, as: UInt8.self))
                count &-= f
                if Int32(bitPattern: count) < 0 {
                    s = unsafe stateOffset(p)
                    coder.decode((hiCount &- count) &- f, f)
                    coder.normalize()
                    foundState = s
                    let sym = unsafe Int(p.load(as: UInt8.self))
                    update1()
                    return sym
                }
                i &-= 1
            } while i != 0
            if hiCount >= summ {
                return -2
            }
            hiCount &-= count
            coder.decode(hiCount, summ &- hiCount)
            hiBitsFlag = ((symbol(foundState) &+ 0xC0) >> (8 - 3)) & (1 << 3)
            unmaskAll()
            // Unsafe (the loads through `q`): the same states, every one masked.
            let mask = charMask
            var q = unsafe first
            let end = unsafe first + Int(statesCount) * 6
            repeat {
                mask[Int(unsafe q.load(as: UInt8.self))] = 0
                unsafe q += 6
            } while unsafe q != end
        } else {
            let s = oneState(minContext)
            let suffixStats = numStats(suffix(minContext))
            hiBitsFlag = ((symbol(foundState) &+ 0xC0) >> (8 - 3)) & (1 << 3)
            var column = Int(previousSuccess)
            column += Int((runLength >> 26) & 0x20)
            column += Int(ns2BSIndex[Int(suffixStats) - 1])
            column += Int(((symbol(s) &+ 0xC0) >> (8 - 4)) & (1 << 4))
            column += Int(hiBitsFlag)
            let index = (Int(freq(s)) - 1) * 64 + column
            var probability = UInt32(binarySumm[index])
            let size0 = (coder.range >> 14) &* probability
            probability = probability &- ((probability &+ (1 << (Self.periodBits - 2))) >> Self.periodBits)
            if coder.code < size0 {
                binarySumm[index] = UInt16(truncatingIfNeeded: probability &+ (1 << Self.intBits))
                coder.decodeBit0(size0)
                let f = freq(s)
                let c = successor(s)
                let sym = symbol(s)
                foundState = s
                previousSuccess = 1
                runLength &+= 1
                setFreq(s, f &+ (f < 128 ? 1 : 0))
                if orderFall == 0, c > text {
                    minContext = c
                    maxContext = c
                } else {
                    updateModel()
                }
                return Int(sym)
            }
            binarySumm[index] = UInt16(truncatingIfNeeded: probability)
            initEscape = UInt32(expEscape[Int(probability >> 10)])
            coder.decodeBit1(size0)
            unmaskAll()
            charMask[Int(symbol(s))] = 0
            previousSuccess = 0
        }
        while true {
            coder.normalize()
            var mc = minContext
            let masked = numStats(mc)
            var fall = orderFall
            repeat {
                fall &+= 1
                let next = suffix(mc)
                if next == 0 {
                    orderFall = fall
                    return -1
                }
                mc = next
                if Coder.checksModel, !isContext(mc) { return -2 }
            } while numStats(mc) == masked
            orderFall = fall
            // unrar 7.3.2's `NumMasked > NumStats` check, and the states' extent.
            if Coder.checksModel, masked > numStats(mc) || !hasStates(mc, count: numStats(mc)) { return -2 }
            let statesCount = numStats(mc)
            let first = unsafe statePointer(stats(mc), count: statesCount)
            let mask = charMask
            var hiCount: UInt32 = 0
            minContext = mc
            // Unsafe (the loads through `p`): the context's states, `statesCount` of them from `first`
            // (`statePointer`): whole groups of 16, then the rest one at a time, cover them exactly.
            do {
                var p = unsafe first
                var groups = ByteLanes.isLookupVectorized ? statesCount >> 4 : 0
                if groups != 0 {
                    let vectors = unsafe PPMdMaskVectors(UnsafeRawPointer(tables + Layout.charMask))
                    // 16-bit lanes: at most 510 a group, 16 groups for a 256-state context (a damaged model's
                    // larger count only wraps the sum, which the coder's checks then meet).
                    var total = SIMD8<UInt16>()
                    repeat {
                        total &+= unsafe PPMdMaskVectors.pairSums(vectors.maskedFrequencies(p))
                        unsafe p += 96
                        groups &-= 1
                    } while groups != 0
                    hiCount = UInt32(total.wrappedSum())
                }
                var rest = ByteLanes.isLookupVectorized ? statesCount & 15 : statesCount
                while rest != 0 {
                    hiCount &+= unsafe UInt32(p.load(fromByteOffset: 1, as: UInt8.self)) & UInt32(mask[Int(p.load(as: UInt8.self))])
                    unsafe p += 6
                    rest &-= 1
                }
            }
            let (see, escape) = makeEscapeFrequency(masked)
            let frequencySum = escape &+ hiCount
            guard coder.isDivisible(frequencySum) else { return -2 }
            var count = coder.threshold(frequencySum)
            if count < hiCount {
                hiCount = count
                // Unsafe (the loads through `p`): the context's states from `first`; the count is below the masked
                // total, so the walk ends on one of them. Whole groups of 16 whose masked total the count passes
                // are skipped (the count stays below what's left), then the walk goes a state at a time.
                var p = unsafe first
                var groups = ByteLanes.isLookupVectorized ? statesCount >> 4 : 0
                if groups != 0 {
                    let vectors = unsafe PPMdMaskVectors(UnsafeRawPointer(tables + Layout.charMask))
                    repeat {
                        let sum = unsafe PPMdMaskVectors.sum(vectors.maskedFrequencies(p))
                        if count < sum { break }
                        count &-= sum
                        unsafe p += 96
                        groups &-= 1
                    } while groups != 0
                }
                repeat {
                    count &-= unsafe UInt32(p.load(fromByteOffset: 1, as: UInt8.self)) & UInt32(mask[Int(p.load(as: UInt8.self))])
                    unsafe p += 6
                } while Int32(bitPattern: count) >= 0
                let s = unsafe stateOffset(p - 6)
                // The state ending the walk is unmasked (a masked one subtracts 0), so its frequency is what it took.
                let f = freq(s)
                coder.decode((hiCount &- count) &- f, f)
                coder.normalize()
                seeUpdate(see)
                foundState = s
                let sym = symbol(s)
                update2()
                return Int(sym)
            }
            if count >= frequencySum { return -2 }
            coder.decode(hiCount, frequencySum &- hiCount)
            seeSumm[see] = UInt16(truncatingIfNeeded: UInt32(seeSumm[see]) &+ frequencySum)
            // Unsafe (the loads through `p`): the context's `statesCount` states from `first`.
            var p = unsafe first
            let end = unsafe first + Int(statesCount) * 6
            repeat {
                mask[Int(unsafe p.load(as: UInt8.self))] = 0
                unsafe p += 6
            } while unsafe p != end
        }
    }

    /// Why `decodeRun(into:count:stoppingAt:)` returned.
    package enum RunStatus {
        /// `count` symbols were decoded.
        case done
        /// The input position reached the limit given: refill, keeping the bytes from ``Run/position``.
        case refill
        /// A read went past the input's end.
        case overrun
        /// The stream's end marker came before its size.
        case endMarker
        /// The data is invalid.
        case invalid
    }

    package struct Run {
        package var produced: Int
        package var status: RunStatus
        /// The input position at return.
        package var position: Int
    }

    /// Decodes up to `count` symbols into `output`, stopping early once the input position reaches `limit` (a refill
    /// is due) or on an error.
    ///
    /// - Precondition: `output` has room for `count` bytes.
    mutating func decodeRun(into output: inout OutputRawSpan, count: Int, stoppingAt limit: Int) -> Run {
        precondition(count >= 0 && count <= output.freeCapacity, "Decoding more symbols than the output has room for")
        guard count > 0 else { return Run(produced: 0, status: .done, position: coder.position) }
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

    /// `decodeRun(into:count:stoppingAt:)` into raw memory: a store per symbol, no span bookkeeping.
    @unsafe
    private mutating func decodeSymbols(into output: UnsafeMutablePointer<UInt8>, count: Int, stoppingAt limit: Int) -> Run {
        var produced = 0
        while produced < count {
            if coder.position >= limit { return Run(produced: produced, status: .refill, position: coder.position) }
            let symbol = decodeSymbol()
            if coder.overrun { return Run(produced: produced, status: .overrun, position: coder.position) }
            if symbol < 0 { return Run(produced: produced, status: symbol == -1 ? .endMarker : .invalid, position: coder.position) }
            // Unsafe: a store into the caller's room. Safe: `produced` is below `count`, the room it has.
            unsafe output[produced] = UInt8(truncatingIfNeeded: symbol)
            produced &+= 1
        }
        return Run(produced: produced, status: .done, position: coder.position)
    }
}

// The entry points other files and the tests reach, one set per coder: concrete, so only the specialized model is
// compiled. `package` generic ones linked an unspecialized copy (15 KB, its coder calls through witness tables) into
// every client.

package extension PPMdH where Coder == SevenZipPPMdRangeDecoder {
    /// A decoder with a model of `memorySize` bytes (2 KiB to 4 GiB − 36, 7-Zip's limits; checked by the caller).
    init(memorySize: UInt32) { self.init(allocating: memorySize) }

    /// Starts the model with `order` (2–64).
    mutating func start(order: Int) { startModel(order: order) }

    /// Decodes up to `count` symbols into `output`, stopping early once the input position reaches `limit` (a refill
    /// is due) or on an error.
    ///
    /// - Precondition: `output` has room for `count` bytes.
    mutating func decode(into output: inout OutputRawSpan, count: Int, stoppingAt limit: Int) -> Run {
        decodeRun(into: &output, count: count, stoppingAt: limit)
    }
}

package extension PPMdH where Coder == CarrylessRangeDecoder<RARRangeBottom> {
    /// A decoder with a model of `memorySize` bytes (2 KiB to 4 GiB − 36; checked by the caller).
    init(memorySize: UInt32) { self.init(allocating: memorySize) }

    /// Starts the model with `order` (2–64).
    mutating func start(order: Int) { startModel(order: order) }

    /// Decodes up to `count` symbols into `output`, as the 7z decoder's.
    ///
    /// - Precondition: `output` has room for `count` bytes.
    mutating func decode(into output: inout OutputRawSpan, count: Int, stoppingAt limit: Int) -> Run {
        decodeRun(into: &output, count: count, stoppingAt: limit)
    }
}

/// The escape path's vector form: a context's states 16 at a time (96 bytes, six loads), their symbols and
/// frequencies pulled out with `tbl`/`tbx` on 48 bytes, and their mask bytes looked up in `charMask` held in 16
/// registers (a `tbl` and three `tbx` on 64-byte tables; each costs a micro-op per table register).
///
/// What stays scalar, and why: a context's last `numStats % 16` states (a vector would read past them); the
/// masking after an escape (a byte store per state at a symbol's index: a scatter, which NEON doesn't have); the
/// first context's search (it stops at the first state whose running total passes the count, usually within a few
/// states: the most probable come first); `rescale`'s halving and sorting and `createSuccessors`' and
/// `updateModel`'s searches (a sorted insertion and searches that end at the symbol, usually early).
@safe
private struct PPMdMaskVectors {
    typealias Table = (SIMD16<UInt8>, SIMD16<UInt8>, SIMD16<UInt8>, SIMD16<UInt8>)
    /// `charMask`'s 256 bytes as four 64-byte tables.
    let low: Table
    let lowMiddle: Table
    let highMiddle: Table
    let high: Table

    /// The 256 mask bytes at `mask`.
    @unsafe @inline(__always)
    init(_ mask: UnsafeRawPointer) {
        // Unsafe: 16 loads of 16 bytes. Safe by the caller's contract: `mask` is `charMask`, 256 bytes.
        @inline(__always) func vector(_ offset: Int) -> SIMD16<UInt8> {
            unsafe mask.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self)
        }
        low = (vector(0), vector(16), vector(32), vector(48))
        lowMiddle = (vector(64), vector(80), vector(96), vector(112))
        highMiddle = (vector(128), vector(144), vector(160), vector(176))
        high = (vector(192), vector(208), vector(224), vector(240))
    }

    /// Each lane's symbol's mask byte (0xFF unmasked, 0 masked).
    @inline(__always)
    func masks(_ symbols: SIMD16<UInt8>) -> SIMD16<UInt8> {
        ByteLanes(symbols).lookup(in: (low, lowMiddle, highMiddle, high))
    }

    /// The masked frequencies of the 16 states (6 bytes each: symbol, frequency, successor) at `states`.
    @unsafe @inline(__always)
    func maskedFrequencies(_ states: UnsafeRawPointer) -> SIMD16<UInt8> {
        // Unsafe: six 16-byte loads. Safe by the caller's contract: 16 states (96 bytes) at `states`.
        @inline(__always) func vector(_ offset: Int) -> SIMD16<UInt8> {
            unsafe states.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self)
        }
        let first = (vector(0), vector(16), vector(32))
        let second = (vector(48), vector(64), vector(80))
        // Each state's symbol (byte 6i) and frequency (6i + 1): states 0–7 from the first 48 bytes into lanes
        // 0–7, states 8–15 from the second into lanes 8–15 (0xFF is out of range: `tbx` keeps the first's lane).
        let symbolsLow: Byte16 = 0x00_06_0C_12_18_1E_24_2A_FF_FF_FF_FF_FF_FF_FF_FF
        let symbolsHigh: Byte16 = 0xFF_FF_FF_FF_FF_FF_FF_FF_00_06_0C_12_18_1E_24_2A
        let frequenciesLow: Byte16 = 0x01_07_0D_13_19_1F_25_2B_FF_FF_FF_FF_FF_FF_FF_FF
        let frequenciesHigh: Byte16 = 0xFF_FF_FF_FF_FF_FF_FF_FF_01_07_0D_13_19_1F_25_2B
        let symbols = ByteLanes(symbolsHigh.vector)
            .lookup(in: second, keepingOutOfRange: ByteLanes(symbolsLow.vector).lookup(in: first))
        let frequencies = ByteLanes(frequenciesHigh.vector)
            .lookup(in: second, keepingOutOfRange: ByteLanes(frequenciesLow.vector).lookup(in: first))
        return frequencies & masks(symbols)
    }

    /// Adjacent pairs of 16 bytes summed into 8 16-bit lanes (each at most 510): a mask, a shift, and an add, where
    /// `SIMD16<UInt16>(truncatingIfNeeded:)` is an out-of-line call.
    @inline(__always)
    static func pairSums(_ frequencies: SIMD16<UInt8>) -> SIMD8<UInt16> {
        // Unsafe: a reinterpretation. Safe: both are 16 bytes of plain integers, every bit pattern valid.
        let wide = unsafe unsafeBitCast(frequencies, to: SIMD8<UInt16>.self)
        return (wide & SIMD8(repeating: 0xFF)) &+ (wide &>> SIMD8(repeating: 8))
    }

    /// The sum of 16 masked frequencies (at most 16 × 255).
    @inline(__always)
    static func sum(_ frequencies: SIMD16<UInt8>) -> UInt32 {
        UInt32(pairSums(frequencies).wrappedSum())
    }
}

/// ``PPMdH``'s tables' layout: each one's offset in its `tables` (each aligned for its element), and the total.
private enum PPMdHLayout {
    static var binarySumm: Int { 0 } // 128 × 64 UInt16
    static var seeSumm: Int { binarySumm + 128 * 64 * 2 } // 401 UInt16
    static var freeList: Int { seeSumm + 404 * 2 } // 38 UInt32
    static var charMask: Int { freeList + 40 * 4 } // 256
    static var seeShift: Int { charMask + 256 } // 401
    static var seeCount: Int { seeShift + 404 } // 401
    static var indexToUnits: Int { seeCount + 404 } // 40
    static var unitsToIndex: Int { indexToUnits + 40 } // 128
    static var ns2BSIndex: Int { unitsToIndex + 128 } // 256
    static var ns2Index: Int { ns2BSIndex + 256 } // 256
    static var expEscape: Int { ns2Index + 256 } // 16
    static var size: Int { expEscape + 16 }
}

/// A table in memory its owner allocated and frees (``PPMdH``'s `tables`): read and written in place, with no
/// uniqueness check (an array's) and no copy. Debug builds check each index.
@safe
struct PPMdTable<Element: BitwiseCopyable> {
    private let base: UnsafeMutablePointer<Element>
    private let count: Int

    /// The `count` elements at `pointer`.
    @unsafe
    init(_ pointer: UnsafeMutableRawPointer, count: Int) {
        // Unsafe: binds the caller's memory to the element type. Safe by the caller's contract: `count` elements there,
        // aligned for them, used only as this type, valid as long as the table is used.
        unsafe base = pointer.bindMemory(to: Element.self, capacity: count)
        self.count = count
    }

    @inline(__always)
    subscript(index: Int) -> Element {
        get {
            assert(index >= 0 && index < count, "PPMd table index out of range")
            // Unsafe: an unchecked load. Safe: the index is the model's (within the table by its invariants, as 7-Zip's
            // C relies on; checked in debug builds), and the memory lives while the decoder does.
            return unsafe base[index]
        }
        nonmutating set {
            assert(index >= 0 && index < count, "PPMd table index out of range")
            // Unsafe and safe as the load.
            unsafe base[index] = newValue
        }
    }
}
