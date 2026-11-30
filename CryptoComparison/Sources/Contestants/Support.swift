internal import BytesCrypto
public import Foundation

/// The lanes Bytes' multi-core rows use: the performance cores.
public var parallelLanes: Int { ParallelCiphers.defaultLanes }

// What every contest shares: inputs and outputs in memory made once per fixture (so a "core" row allocates nothing
// itself), seeded bytes, and the implementations' names.
//
// Each contest is a class holding its inputs, keys set up beforehand, and an output buffer, with one method per
// implementation. A method does one operation and returns a small value derived from its output (for `blackHole`);
// `output` then holds what it wrote, which the tests compare across implementations.

/// The implementations, as rows name them.
public enum Implementation: String, CaseIterable, Sendable {
    case bytes = "Bytes"
    case cryptoKit = "CryptoKit"
    case security = "Security"
    case commonCrypto = "CommonCrypto"
    case boringSSL = "BoringSSL"
    case swiftCrypto = "swift-crypto"
}

/// Bytes from a fixed seed: SplitMix64's.
public func seededBytes(_ count: Int, seed: UInt64) -> [UInt8] {
    var state = seed
    var bytes = [UInt8](repeating: 0, count: count)
    for index in 0..<count {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z &>> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z &>> 27)) &* 0x94D0_49BB_1331_11EB
        bytes[index] = UInt8(truncatingIfNeeded: z ^ (z &>> 31))
    }
    return bytes
}

/// Memory for one fixture's lifetime: inputs copied in once, outputs written by every implementation.
public final class Buffer: @unchecked Sendable {
    public let pointer: UnsafeMutableRawBufferPointer

    public init(count: Int) {
        pointer = UnsafeMutableRawBufferPointer.allocate(byteCount: max(count, 1), alignment: 64)
        pointer.initializeMemory(as: UInt8.self, repeating: 0)
    }

    public convenience init(_ bytes: [UInt8], capacity: Int? = nil) {
        self.init(count: capacity ?? bytes.count)
        bytes.withUnsafeBytes { pointer.copyMemory(from: $0) }
    }

    deinit { pointer.deallocate() }

    public var count: Int { pointer.count }
    public var base: UnsafeMutableRawPointer { pointer.baseAddress! }
    public var typed: UnsafeMutablePointer<UInt8> { base.assumingMemoryBound(to: UInt8.self) }

    /// The first `count` bytes, as a span. Unchecked lifetime: valid while the buffer lives, which every contest
    /// guarantees by holding its buffers for its own lifetime and using spans only inside its methods.
    @_lifetime(immortal)
    public func span(_ count: Int) -> RawSpan {
        let span = RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: pointer[0..<count]))
        return _overrideLifetime(span, copying: ())
    }

    /// The first `count` bytes as a mutable span (the same contract as ``span(_:)``).
    @_lifetime(immortal)
    public func mutableSpan(_ count: Int) -> MutableRawSpan {
        let span = MutableRawSpan(_unsafeBytes: UnsafeMutableRawBufferPointer(rebasing: pointer[0..<count]))
        return _overrideLifetime(span, copying: ())
    }

    /// A copy of the first `count` bytes.
    public func bytes(_ count: Int) -> [UInt8] { Array(UnsafeRawBufferPointer(rebasing: pointer[0..<count])) }

    /// Fills the first `count` bytes from `bytes`.
    public func set(_ bytes: [UInt8]) { bytes.withUnsafeBytes { pointer.copyMemory(from: $0) } }

    /// The first byte, for `blackHole`.
    public var first: UInt8 { pointer[0] }

    /// Fills the buffer with 0xA5: tests poison outputs before each run, so an implementation that writes nothing (or
    /// less than it should) can't pass on the bytes the last one left.
    public func poison() { pointer.initializeMemory(as: UInt8.self, repeating: 0xA5) }
}

/// `bytes` as `Data`, made once.
public func data(_ bytes: [UInt8]) -> Data { Data(bytes) }
