// Darwin only: the availability check is `sysctlbyname`'s (a Linux build on ARM64 runs without DIT).
#if HardwareCrypto && arch(arm64) && !Portable && canImport(Darwin)
internal import CBytesCrypto
internal import Darwin
#endif

// ARM's data-independent timing (FEAT_DIT): while PSTATE.DIT is set, the instructions Arm's DIT list names take their
// worst-case time whatever their operands (Apple's "Writing ARM64 code for Apple platforms": "certain instructions …
// including but not limited to" Arm's list); it says nothing about branches or memory addresses, which the code keeps
// independent of secrets itself. Set around the operations that handle a private key or nonce: key derivation, ECDH,
// ECDSA signing (not the symmetric ciphers: an enable and restore cost about 38 ns, a third of a short AEAD message). Measured (2026-11-28, M1 Max,
// CryptoTiming): +0.08% cycles on a P-256 signature, +0.2% on a P-384 ECDH, both within noise. Only in builds with the
// `HardwareCrypto` trait on ARM64; elsewhere a plain call.

/// Runs `body` with PSTATE.DIT set, where the CPU has it, and puts it back as it was afterwards: Apple's
/// `timingsafe_enable_if_supported()` and `timingsafe_restore_if_supported(_:)` (through CBytesCrypto), which check
/// the CPU, put a speculation barrier after the write, and nest (an inner scope's restore leaves an outer one's DIT
/// set). DIT is per thread, and `body` is synchronous, so the enable, the body, and the restore run on one thread even
/// when the caller is async (Apple's functions themselves are marked unavailable from async code for that reason).
@inline(__always)
func withDataIndependentTiming<R: ~Copyable, E: Error>(_ body: () throws(E) -> R) throws(E) -> R {
    #if HardwareCrypto && arch(arm64) && !Portable && canImport(Darwin)
    let token = bytes_timingsafe_enable()
    defer { bytes_timingsafe_restore(token) }
    #endif
    return try body()
}

package enum DataIndependentTiming {
    #if HardwareCrypto && arch(arm64) && !Portable && canImport(Darwin)
    /// Whether the CPU has FEAT_DIT (`hw.optional.arm.FEAT_DIT`): read once. (Setting PSTATE.DIT traps without it.)
    package static let isAvailable: Bool = {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        // Unsafe: `sysctlbyname` writes at most `size` bytes, an `Int32`, into `value`.
        let rc = unsafe sysctlbyname("hw.optional.arm.FEAT_DIT", &value, &size, nil, 0)
        return rc == 0 && value == 1
    }()

    /// Whether PSTATE.DIT is set on this thread now (false where the CPU doesn't have it).
    package static var isSet: Bool { isAvailable && (bytes_dit_read() &>> 24) & 1 == 1 }

    /// Sets PSTATE.DIT directly (the register's bit 24) and returns the register as it was, for `restoreRegister(_:)`:
    /// CryptoTiming's `--dit`, which measures the bare `msr` pair. Traps where the CPU lacks FEAT_DIT.
    package static func setRegister() -> UInt64 {
        let previous = bytes_dit_read()
        bytes_dit_write(1 &<< 24)
        return previous
    }

    /// Puts PSTATE.DIT back as `setRegister()` found it.
    package static func restoreRegister(_ previous: UInt64) {
        bytes_dit_write(previous)
    }
    #else
    package static var isAvailable: Bool { false }
    package static var isSet: Bool { false }
    #endif

    /// For tests: `isSet` read inside a `withDataIndependentTiming` scope, and inside a scope nested in it, then
    /// right after the inner one ends (the outer's DIT must survive the inner restore).
    package static func statesInScopes() -> (outer: Bool, inner: Bool, afterInner: Bool) {
        withDataIndependentTiming {
            let outer = isSet
            let inner = withDataIndependentTiming { isSet }
            return (outer, inner, isSet)
        }
    }
}
