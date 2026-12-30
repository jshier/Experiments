internal import Bytes

/// The block a PPMd model lives in (``PPMdH``'s and ``PPMdI``'s), addressed by 32-bit offsets from its start, and what the two variants keep in it the same way: 6-byte
/// states, and of a 12-byte context all but its first two bytes.
///
/// A plain value (a pointer and a size), so that a model's functions keep it in a register: read from the model, it would be loaded again after every store to the block,
/// which the optimizer can't tell from a store to the model. Debug builds check every access against the block. In release builds the offsets are trusted: a model
/// follows only those it made, whatever its input (see ``PPMdH``).
@safe
struct PPMdMemory {
    static var unitSize: UInt32 { 12 }

    private let base: UnsafeMutableRawPointer
    private let byteCount: Int

    /// The block of `byteCount` bytes at `base`.
    @unsafe
    init(_ base: UnsafeMutableRawPointer, byteCount: Int) {
        // Unsafe: keeps the caller's pointer. Safe by the caller's contract: the memory lives as long as this is used.
        unsafe self.base = base
        self.byteCount = byteCount
    }

    @inline(__always)
    private func check(_ offset: UInt32, _ width: Int) {
        assert(Int(offset) + width <= byteCount, "PPMd access outside its block")
    }

    @inline(__always)
    func u8(_ offset: UInt32) -> UInt32 {
        check(offset, 1)
        // Unsafe: a load from the block. Safe: `offset` is one the model made, inside the block (its invariants; checked
        // in debug builds).
        return UInt32(unsafe base.load(fromByteOffset: Int(offset), as: UInt8.self))
    }

    @inline(__always)
    func setU8(_ offset: UInt32, _ value: UInt32) {
        check(offset, 1)
        // Unsafe and safe as `u8`: a store inside the block.
        unsafe base.storeBytes(of: UInt8(truncatingIfNeeded: value), toByteOffset: Int(offset), as: UInt8.self)
    }

    @inline(__always)
    func u16(_ offset: UInt32) -> UInt32 {
        check(offset, 2)
        // Unsafe and safe as `u8` (unaligned: states are 6 bytes).
        return UInt32(unsafe base.loadUnaligned(fromByteOffset: Int(offset), as: UInt16.self))
    }

    @inline(__always)
    func setU16(_ offset: UInt32, _ value: UInt32) {
        check(offset, 2)
        // Unsafe and safe as `u8`.
        unsafe base.storeBytes(of: UInt16(truncatingIfNeeded: value), toByteOffset: Int(offset), as: UInt16.self)
    }

    @inline(__always)
    func u32(_ offset: UInt32) -> UInt32 {
        check(offset, 4)
        // Unsafe and safe as `u8` (unaligned: a state's successor is at its third byte).
        return unsafe base.loadUnaligned(fromByteOffset: Int(offset), as: UInt32.self)
    }

    @inline(__always)
    func setU32(_ offset: UInt32, _ value: UInt32) {
        check(offset, 4)
        // Unsafe and safe as `u8`.
        unsafe base.storeBytes(of: value, toByteOffset: Int(offset), as: UInt32.self)
    }

    /// Copies `units` 12-byte units.
    @inline(__always)
    func copyUnits(to destination: UInt32, from source: UInt32, units: UInt32) {
        let count = Int(units &* Self.unitSize)
        check(destination, count)
        check(source, count)
        // Unsafe: a copy within the block (`memmove`). Safe: both ranges are units the model allocated (checked in
        // debug builds).
        unsafe (base + Int(destination)).copyMemory(from: base + Int(source), byteCount: count)
    }

    /// The states of a vector of `count` at `states`, as a pointer for the hot loops to walk (post-indexed loads, no
    /// offset arithmetic per access).
    @inline(__always)
    func statePointer(_ states: UInt32, count: UInt32) -> UnsafeRawPointer {
        check(states, Int(count) * 6)
        // Unsafe: pointer arithmetic within the block. Safe: a vector the model allocated (checked in debug builds);
        // the walks stay within its `count` states by the model's invariants, as `u8`'s accesses do.
        return unsafe UnsafeRawPointer(base + Int(states))
    }

    /// The offset of a state `statePointer` walked to.
    @inline(__always)
    func stateOffset(_ pointer: UnsafeRawPointer) -> UInt32 {
        // Unsafe: the distance between two pointers into the block (`pointer` from `statePointer`).
        UInt32(truncatingIfNeeded: unsafe pointer - UnsafeRawPointer(base))
    }

    /// The state for `symbol` among the `count` at `states`, which has it (the models' invariant).
    @inline(__always)
    func findState(_ symbol: UInt32, in states: UInt32, count: UInt32) -> UInt32 {
        var p = unsafe statePointer(states, count: count)
        let target = UInt8(truncatingIfNeeded: symbol)
        // Unsafe: loads from the context's states, which hold the symbol.
        while unsafe p.load(as: UInt8.self) != target {
            unsafe p += 6
        }
        return unsafe stateOffset(p)
    }

    // A context (12 bytes): 2 bytes of the variant's own (its number of states), then SummFreq (2) or a one-state context's symbol and frequency, Stats (4) or its
    // successor, Suffix (4). Its one state is the 6 bytes at offset 2.
    @inline(__always) func summFreq(_ context: UInt32) -> UInt32 { u16(context &+ 2) }
    @inline(__always) func setSummFreq(_ context: UInt32, _ value: UInt32) { setU16(context &+ 2, value) }
    @inline(__always) func stats(_ context: UInt32) -> UInt32 { u32(context &+ 4) }
    @inline(__always) func setStats(_ context: UInt32, _ value: UInt32) { setU32(context &+ 4, value) }
    @inline(__always) func suffix(_ context: UInt32) -> UInt32 { u32(context &+ 8) }
    @inline(__always) func setSuffix(_ context: UInt32, _ value: UInt32) { setU32(context &+ 8, value) }
    @inline(__always) func oneState(_ context: UInt32) -> UInt32 { context &+ 2 }

    // A state (6 bytes): Symbol, Freq, Successor (4, as two 16-bit halves, low first).
    @inline(__always) func symbol(_ state: UInt32) -> UInt32 { u8(state) }
    @inline(__always) func setSymbol(_ state: UInt32, _ value: UInt32) { setU8(state, value) }
    @inline(__always) func freq(_ state: UInt32) -> UInt32 { u8(state &+ 1) }
    @inline(__always) func setFreq(_ state: UInt32, _ value: UInt32) { setU8(state &+ 1, value) }
    @inline(__always) func successor(_ state: UInt32) -> UInt32 { u32(state &+ 2) }
    @inline(__always) func setSuccessor(_ state: UInt32, _ value: UInt32) { setU32(state &+ 2, value) }

    /// A whole state's six bytes.
    @inline(__always) func state(_ state: UInt32) -> (UInt32, UInt32) { (u32(state), u16(state &+ 4)) }

    @inline(__always)
    func setState(_ state: UInt32, _ value: (UInt32, UInt32)) {
        setU32(state, value.0)
        setU16(state &+ 4, value.1)
    }

    /// Copies a state.
    @inline(__always) func copyState(to destination: UInt32, from source: UInt32) { setState(destination, state(source)) }

    /// Swaps two states.
    @inline(__always)
    func swapStates(_ a: UInt32, _ b: UInt32) {
        let first = state(a)
        copyState(to: a, from: b)
        setState(b, first)
    }
}
