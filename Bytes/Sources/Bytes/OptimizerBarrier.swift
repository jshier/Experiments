#if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
public import CBytesNEON
#endif

/// `value` unchanged, and without an instruction, but with where it came from hidden from the optimizer.
///
/// For a hot loop where LLVM's own rewriting costs more than what was written: a selection between two values turned into arithmetic on them, or the reverse, a branch
/// that predicts well turned into a selection. Check with `Tools/loops` that it's still needed. Without CBytesNEON (the portable builds), it hides nothing.
@inlinable @inline(__always)
public func optimizerBarrier(_ value: UInt32) -> UInt32 {
    #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
    bytes_opaque_u32(value)
    #else
    value
    #endif
}

/// `value` unchanged, and hidden from the optimizer: ``optimizerBarrier(_:)-(UInt32)``.
@inlinable @inline(__always)
public func optimizerBarrier(_ value: Int) -> Int {
    #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
    Int(truncatingIfNeeded: bytes_opaque_u64(UInt64(truncatingIfNeeded: value)))
    #else
    value
    #endif
}

/// `value` unchanged, in its vector register, and hidden from the optimizer: ``optimizerBarrier(_:)-(UInt32)``. For a mask that LLVM would otherwise know to be all ones
/// or zero, and turn what it selects into selections a lane at a time.
@inlinable @inline(__always)
public func optimizerBarrier(_ value: SIMD2<UInt64>) -> SIMD2<UInt64> {
    #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
    // Unsafe: vectors of 16 bytes both, of which every pattern is a value.
    unsafe unsafeBitCast(bytes_opaque(unsafeBitCast(value, to: SIMD16<UInt8>.self)), to: SIMD2<UInt64>.self)
    #else
    value
    #endif
}

/// Waits a moment, for a loop that looks for what another core is about to write: about a microsecond on Apple's CPUs, where the core rests meanwhile (`wfe`), and next to nothing
/// elsewhere.
///
/// For who would otherwise go to sleep and be woken again within microseconds, which costs the one who wakes it about 5 µs: look a few times with this between, then
/// sleep. Bound the loop by its turns, and let only one wait like this at a time.
@inlinable @inline(__always)
public func pauseBriefly() {
    #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
    bytes_pause()
    #endif
}

/// `condition ? a : b`, as a conditional select (`csel`) even where LLVM would make it a branch.
///
/// For a choice between values that data decides, such as a range coder's bit, in a loop where a misprediction costs more than both sides: LLVM guesses whether a
/// selection is predictable from the code around it, so an unrelated change can turn a loop's selections into branches (LZMA's went from 15.7 to 19.1 cycles a byte).
/// This one says it isn't predictable. Both values are computed. Without CBytesNEON (the portable builds), it's `condition ? a : b`.
@inlinable @inline(__always)
public func unpredictableSelect(_ condition: Bool, _ a: UInt32, _ b: UInt32) -> UInt32 {
    #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
    bytes_select_u32(condition, a, b)
    #else
    condition ? a : b
    #endif
}

/// `condition ? a : b`, never as a branch: ``unpredictableSelect(_:_:_:)-(_,UInt32,_)``.
@inlinable @inline(__always)
public func unpredictableSelect(_ condition: Bool, _ a: Int, _ b: Int) -> Int {
    #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
    Int(truncatingIfNeeded: bytes_select_u64(condition, UInt64(truncatingIfNeeded: a), UInt64(truncatingIfNeeded: b)))
    #else
    condition ? a : b
    #endif
}
