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
