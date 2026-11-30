internal import Bytes

/// PPMd variant H as 7z codes it: Dmitry Shkarin's PPMd var.H model with 7-Zip's range coder (`Ppmd7.c`,
/// `Ppmd7Dec.c`), ported.
///
/// The model lives in one block of `memorySize` bytes, as 7-Zip's does: raw text grows up from the bottom, 12-byte units
/// (contexts, and vectors of 6-byte states) are allocated from both ends of the rest, and references between them are
/// 32-bit offsets from the block's start. When the block is full the model restarts. The input drives only which
/// symbols are chosen; every offset the model follows is one it made, so the block's accesses stay within it by the
/// model's own invariants (as in 7-Zip's C, which this follows statement for statement). Debug builds check every
/// access against the block.
@safe
struct PPMdDecoder: ~Copyable {
    static let unitSize = 12
    static let maxFrequency: UInt32 = 124
    static let indexCount = 38
    static let intBits = 7
    static let periodBits = 7
    static let binScale = 1 << (intBits + periodBits)
    static let initialBinaryEscapes: [UInt16] = [0x3CDD, 0x1F3F, 0x59BF, 0x48F3, 0x64A1, 0x5ABC, 0x6632, 0x6051]
    static let expEscape: [UInt8] = [25, 14, 9, 7, 5, 5, 4, 4, 4, 3, 3, 3, 2, 2, 2, 2]

    /// The block: `alignOffset + size` bytes (and a unit more, so a stray read at the end stays inside).
    private let memory: UnsafeMutableRawPointer
    private let allocated: Int
    let size: UInt32
    private let alignOffset: UInt32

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
    private let indexToUnits: RawTable<UInt8>
    private let unitsToIndex: RawTable<UInt8>
    private let freeList: RawTable<UInt32>
    private let ns2BSIndex: RawTable<UInt8>
    private let ns2Index: RawTable<UInt8>
    /// SEE contexts: 25 × 16, then the dummy one at 400. Each: summ, shift, count.
    private let seeSumm: RawTable<UInt16>
    private let seeShift: RawTable<UInt8>
    private let seeCount: RawTable<UInt8>
    private let binarySumm: RawTable<UInt16>
    private let charMask: RawTable<UInt8>

    /// The tables' layout: each one's offset in `tables` (each aligned for its element), and the total.
    private enum Layout {
        static let binarySumm = 0 // 128 × 64 UInt16
        static let seeSumm = binarySumm + 128 * 64 * 2 // 401 UInt16
        static let freeList = seeSumm + 404 * 2 // 38 UInt32
        static let charMask = freeList + 40 * 4 // 256
        static let seeShift = charMask + 256 // 401
        static let seeCount = seeShift + 404 // 401
        static let indexToUnits = seeCount + 404 // 40
        static let unitsToIndex = indexToUnits + 40 // 128
        static let ns2BSIndex = unitsToIndex + 128 // 256
        static let ns2Index = ns2BSIndex + 256 // 256
        static let size = ns2Index + 256
    }

    // The range decoder.
    private var range: UInt32 = 0
    private var code: UInt32 = 0
    /// The input being read, and whether a read went past it.
    private var input: UnsafeRawPointer?
    private var inputCount = 0
    var inputPosition = 0
    var inputOverrun = false

    /// A decoder with a model of `memorySize` bytes (2 KiB to 4 GiB − 36, 7-Zip's limits; checked by the caller).
    init(memorySize: UInt32) {
        size = memorySize
        alignOffset = (4 &- memorySize) & 3
        allocated = Int(alignOffset) + Int(memorySize) + Self.unitSize
        // Unsafe: a raw allocation, owned by this decoder and freed once in `deinit`.
        unsafe memory = UnsafeMutableRawPointer.allocate(byteCount: allocated, alignment: 16)
        // Unsafe (the table pointers): views of one zeroed allocation, owned by this decoder and freed once in
        // `deinit`, at the offsets `Layout` gives (each table within it, aligned for its elements).
        unsafe tables = UnsafeMutableRawPointer.allocate(byteCount: Layout.size, alignment: 16)
        unsafe tables.initializeMemory(as: UInt8.self, repeating: 0, count: Layout.size)
        binarySumm = unsafe RawTable(tables + Layout.binarySumm, count: 128 * 64)
        seeSumm = unsafe RawTable(tables + Layout.seeSumm, count: 401)
        freeList = unsafe RawTable(tables + Layout.freeList, count: 38)
        charMask = unsafe RawTable(tables + Layout.charMask, count: 256)
        seeShift = unsafe RawTable(tables + Layout.seeShift, count: 401)
        seeCount = unsafe RawTable(tables + Layout.seeCount, count: 401)
        indexToUnits = unsafe RawTable(tables + Layout.indexToUnits, count: 40)
        unitsToIndex = unsafe RawTable(tables + Layout.unitsToIndex, count: 128)
        ns2BSIndex = unsafe RawTable(tables + Layout.ns2BSIndex, count: 256)
        ns2Index = unsafe RawTable(tables + Layout.ns2Index, count: 256)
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
        // Unsafe: frees the blocks `init` allocated, once.
        unsafe memory.deallocate()
        unsafe tables.deallocate()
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
    mutating func start(order: Int) {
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
        for i in 0..<128 {
            for k in 0..<8 {
                let value = UInt16(Self.binScale - Int(Self.initialBinaryEscapes[k]) / (i + 2))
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
            var s: UInt32
            if numStats(c) != 1 {
                let sym = symbol(foundState)
                s = stats(c)
                while symbol(s) != sym {
                    s &+= 6
                }
            } else {
                s = oneState(c)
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
            var s = stats(c)
            while symbol(s) != newSymbol {
                s &+= 6
            }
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
                    repeat {
                        s &+= 6
                    } while symbol(s) != sym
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

    // MARK: The range decoder

    /// Sets the input the next symbols are read from.
    mutating func setInput(_ base: UnsafeRawPointer, count: Int) {
        // Unsafe: keeps the caller's pointer. Safe: the caller (`PPMdStream`) keeps the buffer, and changes it only
        // through this method between calls.
        unsafe input = base
        inputCount = count
        inputPosition = 0
    }

    @inline(__always)
    private mutating func readByte() -> UInt32 {
        guard inputPosition < inputCount, let input = unsafe input else {
            inputOverrun = true
            return 0
        }
        // Unsafe: a load from the input buffer. Safe: `inputPosition` is below its count (checked above).
        let byte = unsafe input.load(fromByteOffset: inputPosition, as: UInt8.self)
        inputPosition &+= 1
        return UInt32(byte)
    }

    /// Starts the range decoder: a zero byte, then four of code.
    mutating func startRangeDecoder() -> Bool {
        code = 0
        range = 0xFFFF_FFFF
        guard readByte() == 0 else { return false }
        for _ in 0..<4 {
            code = code << 8 | readByte()
        }
        return code < 0xFFFF_FFFF
    }

    var isFinishedOK: Bool { code == 0 }

    @inline(__always)
    private mutating func normalize() {
        if range < 1 << 24 {
            code = code << 8 | readByte()
            range <<= 8
            if range < 1 << 24 {
                code = code << 8 | readByte()
                range <<= 8
            }
        }
    }

    @inline(__always)
    private mutating func threshold(_ total: UInt32) -> UInt32 {
        range /= total
        return code / range
    }

    @inline(__always)
    private mutating func decode(_ start: UInt32, _ size: UInt32) {
        code &-= start &* range
        range &*= size
    }

    // MARK: Decoding

    /// The next symbol: 0–255, −1 at the end marker, −2 for invalid data.
    mutating func decodeSymbol() -> Int {
        if numStats(minContext) != 1 {
            var s = stats(minContext)
            let summ = summFreq(minContext)
            var count = threshold(summ)
            var hiCount = count
            count &-= freq(s)
            if Int32(bitPattern: count) < 0 {
                decode(0, freq(s))
                normalize()
                foundState = s
                let sym = symbol(s)
                update1First()
                return Int(sym)
            }
            previousSuccess = 0
            var i = numStats(minContext) - 1
            repeat {
                s &+= 6
                count &-= freq(s)
                if Int32(bitPattern: count) < 0 {
                    decode((hiCount &- count) &- freq(s), freq(s))
                    normalize()
                    foundState = s
                    let sym = symbol(s)
                    update1()
                    return Int(sym)
                }
                i -= 1
            } while i != 0
            if hiCount >= summ {
                return -2
            }
            hiCount &-= count
            decode(hiCount, summ &- hiCount)
            hiBitsFlag = ((symbol(foundState) &+ 0xC0) >> (8 - 3)) & (1 << 3)
            unmaskAll()
            charMask[Int(symbol(s))] = 0
            var s2 = stats(minContext)
            while s2 < s {
                charMask[Int(symbol(s2))] = 0
                s2 &+= 6
            }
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
            let size0 = (range >> 14) &* probability
            probability = probability &- ((probability &+ (1 << (Self.periodBits - 2))) >> Self.periodBits)
            if code < size0 {
                binarySumm[index] = UInt16(truncatingIfNeeded: probability &+ (1 << Self.intBits))
                range = size0
                if range < 1 << 24 {
                    code = code << 8 | readByte()
                    range <<= 8
                }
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
            initEscape = UInt32(Self.expEscape[Int(probability >> 10)])
            code &-= size0
            range &-= size0
            unmaskAll()
            charMask[Int(symbol(s))] = 0
            previousSuccess = 0
        }
        while true {
            normalize()
            var mc = minContext
            let masked = numStats(mc)
            repeat {
                orderFall &+= 1
                if suffix(mc) == 0 { return -1 }
                mc = suffix(mc)
            } while numStats(mc) == masked
            var s = stats(mc)
            var hiCount: UInt32 = 0
            do {
                var num = numStats(mc)
                var pairs = num / 2
                num &= 1
                hiCount = (freq(s) & UInt32(charMask[Int(symbol(s))])) & (0 &- num)
                s &+= num &* 6
                minContext = mc
                repeat {
                    hiCount &+= freq(s) & UInt32(charMask[Int(symbol(s))])
                    hiCount &+= freq(s &+ 6) & UInt32(charMask[Int(symbol(s &+ 6))])
                    s &+= 12
                    pairs -= 1
                } while pairs != 0
            }
            let (see, escape) = makeEscapeFrequency(masked)
            let frequencySum = escape &+ hiCount
            var count = threshold(frequencySum)
            if count < hiCount {
                s = stats(minContext)
                hiCount = count
                while true {
                    count &-= freq(s) & UInt32(charMask[Int(symbol(s))])
                    s &+= 6
                    if Int32(bitPattern: count) < 0 { break }
                }
                s &-= 6
                decode((hiCount &- count) &- freq(s), freq(s))
                normalize()
                seeUpdate(see)
                foundState = s
                let sym = symbol(s)
                update2()
                return Int(sym)
            }
            if count >= frequencySum { return -2 }
            decode(hiCount, frequencySum &- hiCount)
            seeSumm[see] = UInt16(truncatingIfNeeded: UInt32(seeSumm[see]) &+ frequencySum)
            s = stats(minContext)
            let end = s &+ numStats(minContext) &* 6
            repeat {
                charMask[Int(symbol(s))] = 0
                s &+= 6
            } while s != end
        }
    }
}

/// A table in memory its owner allocated and frees (``PPMdDecoder``'s `tables`, ``BCJ2Stream``'s bit models): read and
/// written in place, with no uniqueness check (an array's) and no copy. Debug builds check each index.
@safe
struct RawTable<Element: BitwiseCopyable> {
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

/// The PPMd coder (method 030401): properties are the model's order (1 byte) and memory size (4 bytes, little-endian).
final class PPMdStream: ByteStream {
    let input = StreamInput()
    private var decoder: PPMdDecoder?
    private var order = 6
    private var remaining = 0
    private var started = false
    /// The coder's input, copied here a buffer at a time (the model reads it a byte at a time).
    private let buffer = RawStorage(byteCount: 64 << 10)
    private var bufferCount = 0
    private var inputDone = false

    /// Starts a stream, keeping the model's memory when its size is the same.
    func reset(properties: RawSpan, size: Int) throws(SevenZipError) {
        guard properties.byteCount >= 5 else { throw .unsupportedFeature("PPMd properties") }
        let order = Int(properties.load(fromByteOffset: 0, as: UInt8.self))
        let memorySize = UInt32(littleEndian: properties.load(fromByteOffset: 1, as: UInt32.self))
        guard order >= 2, order <= 64, memorySize >= 1 << 11, memorySize <= 0xFFFF_FFFF - 12 * 3 else {
            throw .unsupportedFeature("PPMd with order \(order) and \(memorySize) bytes of memory")
        }
        let kept = switch decoder {
        case let .some(existing): existing.size == memorySize
        case .none: false
        }
        if !kept {
            decoder = nil
            decoder = PPMdDecoder(memorySize: memorySize)
        }
        self.order = order
        remaining = size
        started = false
        bufferCount = 0
        inputDone = false
    }

    /// Frees the model (its memory can be large).
    func releaseMemory() {
        decoder = nil
    }

    /// Refills the byte buffer, keeping the bytes the decoder hasn't read.
    private func refill(keeping unread: Int) throws(SevenZipError) {
        let storage = buffer
        if unread > 0, unread < bufferCount {
            // Unsafe: the buffer's own bytes moved to its front (`memmove`); the stream is their only user.
            unsafe storage.base.copyMemory(from: storage.base + (bufferCount - unread), byteCount: unread)
        }
        bufferCount = unread
        while bufferCount < storage.byteCount, !inputDone {
            if input.availableCount == 0, try !(input.fill()) {
                inputDone = true
                break
            }
            let start = bufferCount
            bufferCount += try unsafe storage.withOutputRawSpan(overwriting: start..<storage.byteCount) { space throws(SevenZipError) -> Int in
                try input.copy(into: &space)
            }
        }
        // Unsafe: hands the decoder the buffer's base. Safe: the buffer lives as long as the stream, and is changed only
        // here, between the decoder's calls.
        unsafe decoder!.setInput(UnsafeRawPointer(storage.base), count: bufferCount)
    }

    func read(into output: inout OutputRawSpan) throws(SevenZipError) -> Bool {
        guard remaining > 0, decoder != nil else { return false }
        guard output.freeCapacity > 0 else { return true }
        if !started {
            try refill(keeping: 0)
            guard decoder!.startRangeDecoder() else { throw .decoding(.invalidValue, "") }
            decoder!.start(order: order)
            started = true
        }
        let limit = min(output.freeCapacity, remaining)
        var produced = 0
        // A symbol reads at most a few hundred bytes (two per range decoder step, a step per context it escapes):
        // refill while fewer than 1 KiB are left and more may come.
        while produced < limit {
            let run = decoder!.decode(into: &output, count: limit - produced, stoppingAt: inputDone ? .max : bufferCount - 1024)
            produced += run.produced
            switch run.status {
            case .done: break
            case .refill: try refill(keeping: bufferCount - run.position)
            case .overrun: throw .decoding(.insufficientData, "")
            case .endMarker: throw .decoding(.insufficientData, "")
            case .invalid: throw .decoding(.invalidValue, "")
            }
        }
        remaining -= produced
        return produced > 0
    }
}

extension PPMdDecoder {
    /// Why ``decode(into:count:stoppingAt:)`` returned.
    enum RunStatus {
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

    struct Run {
        var produced: Int
        var status: RunStatus
        /// The input position at return.
        var position: Int
    }

    /// Decodes up to `count` symbols into `output`, stopping early once the input position reaches `limit` (a refill
    /// is due) or on an error.
    mutating func decode(into output: inout OutputRawSpan, count: Int, stoppingAt limit: Int) -> Run {
        var produced = 0
        while produced < count {
            if inputPosition >= limit { return Run(produced: produced, status: .refill, position: inputPosition) }
            let symbol = decodeSymbol()
            if inputOverrun { return Run(produced: produced, status: .overrun, position: inputPosition) }
            if symbol < 0 { return Run(produced: produced, status: symbol == -1 ? .endMarker : .invalid, position: inputPosition) }
            output.append(UInt8(truncatingIfNeeded: symbol))
            produced += 1
        }
        return Run(produced: produced, status: .done, position: inputPosition)
    }
}
