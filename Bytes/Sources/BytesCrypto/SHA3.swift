import Bytes

// SHA-3 and SHAKE (FIPS 202): a sponge on Keccak-f[1600] (Keccak.swift). The message is XORed into the state's first `rate`
// bytes a block at a time, the permutation after each, so there's no buffer beside the state; the padding is two bits. The
// digest is read from the same bytes.

/// The sponge every function here is: the state, the block's size, and the place in the block. A plain value: a hash of a
/// secret is cleared with ``secureZero(_:)``.
@usableFromInline
struct KeccakSponge: Sendable, BitwiseCopyable {
    /// The 25 lanes, whose bytes in memory are the sponge's (little-endian).
    var state = Keccak.State(repeating: 0)
    /// The bytes of a block: the state's 200 less twice the security strength's.
    let rate: Int
    /// While absorbing, the bytes XORed into the current block; while squeezing, the bytes read from it.
    var position = 0
    /// Whether the message was padded: only output is left.
    @usableFromInline var isSqueezing = false

    @usableFromInline
    init(rate: Int) { self.rate = rate }

    /// Adds `bytes` to the message.
    @usableFromInline
    mutating func absorb(_ bytes: RawSpan) {
        precondition(!isSqueezing, "The message can't grow after its output was read")
        var rest = bytes
        if position > 0 {
            let take = min(rate &- position, rest.byteCount)
            add(rest.extracting(first: take))
            guard position == rate else { return }
            Keccak.permute(&state)
            position = 0
            rest = rest.extracting(droppingFirst: take)
        }
        let whole = rest.byteCount / rate * rate
        if whole > 0 { Keccak.absorb(rest.extracting(first: whole), rate: rate, into: &state) }
        add(rest.extracting(droppingFirst: whole))
    }

    /// XORs `bytes`, no more than the block's rest, into the state at `position`, and moves it.
    @inline(__always)
    private mutating func add(_ bytes: RawSpan) {
        precondition(bytes.byteCount <= rate &- position, "A block holds the rate's bytes")
        var offset = 0
        // To a lane's border, then whole lanes, then the rest.
        while offset < bytes.byteCount, position & 7 != 0 {
            add(bytes.byte(at: offset))
            offset &+= 1
        }
        while bytes.byteCount &- offset >= 8 {
            state[position &>> 3] ^= UInt64(littleEndian: bytes.load(fromByteOffset: offset, as: UInt64.self))
            position &+= 8
            offset &+= 8
        }
        while offset < bytes.byteCount {
            add(bytes.byte(at: offset))
            offset &+= 1
        }
    }

    @inline(__always)
    private mutating func add(_ byte: UInt8) {
        state[position &>> 3] ^= UInt64(byte) &<< UInt64(8 &* (position & 7))
        position &+= 1
    }

    /// Ends the message: `suffix`, the function's domain bits with the padding's first 1 after them, and the padding's last 1
    /// at the block's end; then the permutation, and the output can be read.
    @usableFromInline
    mutating func finish(suffix: UInt8) {
        state[position &>> 3] ^= UInt64(suffix) &<< UInt64(8 &* (position & 7))
        state[rate &>> 3 &- 1] ^= 0x8000_0000_0000_0000
        Keccak.permute(&state)
        position = 0
        isSqueezing = true
    }

    /// Writes the next `output.byteCount` bytes of output.
    @usableFromInline
    mutating func squeeze(into output: inout MutableRawSpan) {
        var offset = 0
        while offset < output.byteCount {
            if position == rate {
                Keccak.permute(&state)
                position = 0
            }
            let take = min(rate &- position, output.byteCount &- offset)
            output.copyBytes(from: state.span.bytes.extracting(position..<(position &+ take)), toByteOffset: offset)
            position &+= take
            offset &+= take
        }
    }

    /// `finish(suffix:)` with SHA-3's domain bits, 01, and the digest: the first `count` bytes of output.
    @usableFromInline
    mutating func finalize(count: Int, into digest: inout MutableRawSpan) {
        precondition(digest.byteCount >= count, "The digest needs \(count) bytes")
        finish(suffix: 0x06)
        var output = digest._mutatingExtracting(first: count)
        squeeze(into: &output)
    }
}

// MARK: - SHA3-224

/// SHA3-224 (FIPS 202): a 28-byte digest.
public struct SHA3_224: HashFunction {
    @usableFromInline var sponge = KeccakSponge(rate: 144)

    /// 144: what the sponge absorbs at a time.
    @inlinable public static var blockByteCount: Int { 144 }
    /// 28.
    @inlinable public static var digestByteCount: Int { 28 }

    /// A hash of nothing yet.
    @inlinable public init() {}

    /// Adds `bytes` to the message.
    ///
    /// - Parameter bytes: The next bytes of the message.
    @inlinable public mutating func update(_ bytes: RawSpan) { sponge.absorb(bytes) }

    /// Finishes the message and writes its 28-byte digest to the start of `digest`.
    ///
    /// - Parameter digest: Room for at least 28 bytes.
    @inlinable public mutating func finalize(into digest: inout MutableRawSpan) { sponge.finalize(count: 28, into: &digest) }

    /// Finishes the message and returns its digest.
    ///
    /// - Returns: The 28-byte digest.
    @inlinable
    public mutating func finalize() -> InlineArray<28, UInt8> {
        var digest = InlineArray<28, UInt8>(repeating: 0)
        var span = digest.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        finalize(into: &bytes)
        return digest
    }

    /// The digest of `bytes`.
    ///
    /// - Parameter bytes: The whole message.
    /// - Returns: The 28-byte digest.
    @inlinable
    public static func hash(_ bytes: RawSpan) -> InlineArray<28, UInt8> {
        var hash = SHA3_224()
        hash.update(bytes)
        return hash.finalize()
    }
}

// MARK: - SHA3-256

/// SHA3-256 (FIPS 202): a 32-byte digest. ML-KEM's hash of public keys (H).
public struct SHA3_256: HashFunction {
    @usableFromInline var sponge = KeccakSponge(rate: 136)

    /// 136: what the sponge absorbs at a time.
    @inlinable public static var blockByteCount: Int { 136 }
    /// 32.
    @inlinable public static var digestByteCount: Int { 32 }

    /// A hash of nothing yet.
    @inlinable public init() {}

    /// Adds `bytes` to the message.
    ///
    /// - Parameter bytes: The next bytes of the message.
    @inlinable public mutating func update(_ bytes: RawSpan) { sponge.absorb(bytes) }

    /// Finishes the message and writes its 32-byte digest to the start of `digest`.
    ///
    /// - Parameter digest: Room for at least 32 bytes.
    @inlinable public mutating func finalize(into digest: inout MutableRawSpan) { sponge.finalize(count: 32, into: &digest) }

    /// Finishes the message and returns its digest.
    ///
    /// - Returns: The 32-byte digest.
    @inlinable
    public mutating func finalize() -> InlineArray<32, UInt8> {
        var digest = InlineArray<32, UInt8>(repeating: 0)
        var span = digest.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        finalize(into: &bytes)
        return digest
    }

    /// The digest of `bytes`.
    ///
    /// - Parameter bytes: The whole message.
    /// - Returns: The 32-byte digest.
    @inlinable
    public static func hash(_ bytes: RawSpan) -> InlineArray<32, UInt8> {
        var hash = SHA3_256()
        hash.update(bytes)
        return hash.finalize()
    }
}

// MARK: - SHA3-384

/// SHA3-384 (FIPS 202): a 48-byte digest.
public struct SHA3_384: HashFunction {
    @usableFromInline var sponge = KeccakSponge(rate: 104)

    /// 104: what the sponge absorbs at a time.
    @inlinable public static var blockByteCount: Int { 104 }
    /// 48.
    @inlinable public static var digestByteCount: Int { 48 }

    /// A hash of nothing yet.
    @inlinable public init() {}

    /// Adds `bytes` to the message.
    ///
    /// - Parameter bytes: The next bytes of the message.
    @inlinable public mutating func update(_ bytes: RawSpan) { sponge.absorb(bytes) }

    /// Finishes the message and writes its 48-byte digest to the start of `digest`.
    ///
    /// - Parameter digest: Room for at least 48 bytes.
    @inlinable public mutating func finalize(into digest: inout MutableRawSpan) { sponge.finalize(count: 48, into: &digest) }

    /// Finishes the message and returns its digest.
    ///
    /// - Returns: The 48-byte digest.
    @inlinable
    public mutating func finalize() -> InlineArray<48, UInt8> {
        var digest = InlineArray<48, UInt8>(repeating: 0)
        var span = digest.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        finalize(into: &bytes)
        return digest
    }

    /// The digest of `bytes`.
    ///
    /// - Parameter bytes: The whole message.
    /// - Returns: The 48-byte digest.
    @inlinable
    public static func hash(_ bytes: RawSpan) -> InlineArray<48, UInt8> {
        var hash = SHA3_384()
        hash.update(bytes)
        return hash.finalize()
    }
}

// MARK: - SHA3-512

/// SHA3-512 (FIPS 202): a 64-byte digest. ML-KEM's G.
public struct SHA3_512: HashFunction {
    @usableFromInline var sponge = KeccakSponge(rate: 72)

    /// 72: what the sponge absorbs at a time.
    @inlinable public static var blockByteCount: Int { 72 }
    /// 64.
    @inlinable public static var digestByteCount: Int { 64 }

    /// A hash of nothing yet.
    @inlinable public init() {}

    /// Adds `bytes` to the message.
    ///
    /// - Parameter bytes: The next bytes of the message.
    @inlinable public mutating func update(_ bytes: RawSpan) { sponge.absorb(bytes) }

    /// Finishes the message and writes its 64-byte digest to the start of `digest`.
    ///
    /// - Parameter digest: Room for at least 64 bytes.
    @inlinable public mutating func finalize(into digest: inout MutableRawSpan) { sponge.finalize(count: 64, into: &digest) }

    /// Finishes the message and returns its digest.
    ///
    /// - Returns: The 64-byte digest.
    @inlinable
    public mutating func finalize() -> InlineArray<64, UInt8> {
        var digest = InlineArray<64, UInt8>(repeating: 0)
        var span = digest.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        finalize(into: &bytes)
        return digest
    }

    /// The digest of `bytes`.
    ///
    /// - Parameter bytes: The whole message.
    /// - Returns: The 64-byte digest.
    @inlinable
    public static func hash(_ bytes: RawSpan) -> InlineArray<64, UInt8> {
        var hash = SHA3_512()
        hash.update(bytes)
        return hash.finalize()
    }
}

// MARK: - SHAKE128

/// SHAKE128 (FIPS 202): SHA-3's extendable-output function at 128-bit strength, as many bytes of output as are asked for.
///
/// ```swift
/// var shake = SHAKE128()
/// shake.update(seed)
/// shake.squeeze(into: &first)           // the output's first bytes
/// shake.squeeze(into: &second)          // the bytes after them
/// ```
public struct SHAKE128: Sendable, BitwiseCopyable {
    @usableFromInline var sponge = KeccakSponge(rate: 168)

    /// 168: the bytes absorbed, or squeezed, by each permutation.
    @inlinable public static var blockByteCount: Int { 168 }

    /// A message of nothing yet.
    @inlinable public init() {}

    /// Adds `bytes` to the message.
    ///
    /// - Precondition: No output was read yet.
    /// - Parameter bytes: The next bytes of the message.
    @inlinable public mutating func update(_ bytes: RawSpan) { sponge.absorb(bytes) }

    /// Fills `output` with the next bytes of output. The first call ends the message.
    ///
    /// - Parameter output: The room to fill, of any size.
    @inlinable
    public mutating func squeeze(into output: inout MutableRawSpan) {
        if !sponge.isSqueezing { sponge.finish(suffix: 0x1F) }
        sponge.squeeze(into: &output)
    }

    /// Fills `output` with the first bytes of `bytes`'s output.
    ///
    /// - Parameters:
    ///   - bytes: The whole message.
    ///   - output: The room to fill, of any size.
    @inlinable
    public static func hash(_ bytes: RawSpan, into output: inout MutableRawSpan) {
        var shake = SHAKE128()
        shake.update(bytes)
        shake.squeeze(into: &output)
    }
}

// MARK: - SHAKE256

/// SHAKE256 (FIPS 202): SHA-3's extendable-output function at 256-bit strength, as many bytes of output as are asked for.
///
/// ```swift
/// var shake = SHAKE256()
/// shake.update(seed)
/// shake.squeeze(into: &first)           // the output's first bytes
/// shake.squeeze(into: &second)          // the bytes after them
/// ```
public struct SHAKE256: Sendable, BitwiseCopyable {
    @usableFromInline var sponge = KeccakSponge(rate: 136)

    /// 136: the bytes absorbed, or squeezed, by each permutation.
    @inlinable public static var blockByteCount: Int { 136 }

    /// A message of nothing yet.
    @inlinable public init() {}

    /// Adds `bytes` to the message.
    ///
    /// - Precondition: No output was read yet.
    /// - Parameter bytes: The next bytes of the message.
    @inlinable public mutating func update(_ bytes: RawSpan) { sponge.absorb(bytes) }

    /// Fills `output` with the next bytes of output. The first call ends the message.
    ///
    /// - Parameter output: The room to fill, of any size.
    @inlinable
    public mutating func squeeze(into output: inout MutableRawSpan) {
        if !sponge.isSqueezing { sponge.finish(suffix: 0x1F) }
        sponge.squeeze(into: &output)
    }

    /// Fills `output` with the first bytes of `bytes`'s output.
    ///
    /// - Parameters:
    ///   - bytes: The whole message.
    ///   - output: The room to fill, of any size.
    @inlinable
    public static func hash(_ bytes: RawSpan, into output: inout MutableRawSpan) {
        var shake = SHAKE256()
        shake.update(bytes)
        shake.squeeze(into: &output)
    }
}
