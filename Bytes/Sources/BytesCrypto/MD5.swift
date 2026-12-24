import Bytes

// MARK: - MD5

/// MD5 (RFC 1321). Broken for collision resistance and fast to brute-force: only for formats that use it, such as
/// StuffIt 5's password check and key.
public struct MD5: HashFunction {
    /// The state words A…D.
    @export(implementation) var state: InlineArray<4, UInt32> = [0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476]
    @export(implementation) var buffer = HashBuffer<64>()

    /// 64.
    @inlinable public static var blockByteCount: Int { 64 }
    /// 16.
    @inlinable public static var digestByteCount: Int { 16 }

    /// A hash of nothing yet.
    @inlinable public init() {}

    /// Adds `bytes` to the message.
    ///
    /// - Parameter bytes: The next bytes of the message.
    @inlinable
    public mutating func update(_ bytes: RawSpan) {
        var state = state
        buffer.absorb(bytes) { MD5.compress(&state, blocks: $0) }
        self.state = state
    }

    /// Finishes the message and writes its 16-byte digest to the start of `digest`.
    ///
    /// - Parameter digest: Room for at least 16 bytes.
    @inlinable
    public mutating func finalize(into digest: inout MutableRawSpan) {
        var state = state
        buffer.pad(lengthByteCount: 8, littleEndian: true) { MD5.compress(&state, blocks: $0) }
        precondition(digest.byteCount >= 16, "The digest needs 16 bytes")
        for index in 0..<4 {
            digest.storeBytes(of: state[index].littleEndian, toByteOffset: 4 &* index, as: UInt32.self)
        }
    }

    /// Finishes the message and returns its digest.
    ///
    /// - Returns: The 16-byte digest.
    @inlinable
    public mutating func finalize() -> InlineArray<16, UInt8> {
        var digest = InlineArray<16, UInt8>(repeating: 0)
        var span = digest.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        finalize(into: &bytes)
        return digest
    }

    /// The digest of `bytes`.
    ///
    /// - Parameter bytes: The whole message.
    /// - Returns: The 16-byte digest.
    @inlinable
    public static func hash(_ bytes: RawSpan) -> InlineArray<16, UInt8> {
        var hash = MD5()
        hash.update(bytes)
        return hash.finalize()
    }

    /// Compresses whole 64-byte blocks into `state`: 64 rounds a block, the function and message order changing every
    /// sixteen. The rounds are written out (RFC 1321, 3.4), with their constants, shifts, and word indices literal, the
    /// variables renamed instead of shifted: a rolled loop chose the function and computed the word's index every round,
    /// and read both tables (2,580 instructions a block against 64 rounds' ~600).
    @usableFromInline @inline(never)
    static func compress(_ state: inout InlineArray<4, UInt32>, blocks: RawSpan) {
        var (h0, h1, h2, h3) = (state[0], state[1], state[2], state[3])
        let chunks = SHA.wholeBlocks(blocks, of: InlineArray<64, UInt8>.self)
        for block in chunks.indices {
            // The block's sixteen little-endian words, read in place by constant index.
            let words = bitCast(chunks[block], to: InlineArray<16, UInt32>.self)
            @inline(__always) func x(_ index: Int) -> UInt32 {
                UInt32(littleEndian: words[index])
            }
            var (a, b, c, d) = (h0, h1, h2, h3)
            // a = b + ((a + f(b, c, d) + X[k] + T[i]) <<< s), for each of the four functions.
            @inline(__always) func ff(_ a: inout UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32, _ k: Int, _ s: Int, _ t: UInt32) {
                a = b &+ (a &+ (d ^ (b & (c ^ d))) &+ x(k) &+ t).rotatedLeft(by: s)
            }
            // G and H with the terms that don't need b (the last round's result) added first: G = (b & d) | (c & ~d) is the sum of
            // its two halves, which share no bit, so only `and` and one add wait for b (4 operations from b to the next b,
            // against 6 for c ^ (d & (b ^ c))); H = b ^ (c ^ d) waits for b in one `eor` (against two for (b ^ c) ^ d).
            @inline(__always) func gg(_ a: inout UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32, _ k: Int, _ s: Int, _ t: UInt32) {
                a = b &+ ((a &+ x(k) &+ t &+ (c & ~d)) &+ (b & d)).rotatedLeft(by: s)
            }
            @inline(__always) func hh(_ a: inout UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32, _ k: Int, _ s: Int, _ t: UInt32) {
                a = b &+ ((a &+ x(k) &+ t) &+ (b ^ (c ^ d))).rotatedLeft(by: s)
            }
            @inline(__always) func ii(_ a: inout UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32, _ k: Int, _ s: Int, _ t: UInt32) {
                a = b &+ (a &+ (c ^ (b | ~d)) &+ x(k) &+ t).rotatedLeft(by: s)
            }
            ff(&a, b, c, d, 0, 7, 0xD76A_A478); ff(&d, a, b, c, 1, 12, 0xE8C7_B756)
            ff(&c, d, a, b, 2, 17, 0x2420_70DB); ff(&b, c, d, a, 3, 22, 0xC1BD_CEEE)
            ff(&a, b, c, d, 4, 7, 0xF57C_0FAF); ff(&d, a, b, c, 5, 12, 0x4787_C62A)
            ff(&c, d, a, b, 6, 17, 0xA830_4613); ff(&b, c, d, a, 7, 22, 0xFD46_9501)
            ff(&a, b, c, d, 8, 7, 0x6980_98D8); ff(&d, a, b, c, 9, 12, 0x8B44_F7AF)
            ff(&c, d, a, b, 10, 17, 0xFFFF_5BB1); ff(&b, c, d, a, 11, 22, 0x895C_D7BE)
            ff(&a, b, c, d, 12, 7, 0x6B90_1122); ff(&d, a, b, c, 13, 12, 0xFD98_7193)
            ff(&c, d, a, b, 14, 17, 0xA679_438E); ff(&b, c, d, a, 15, 22, 0x49B4_0821)

            gg(&a, b, c, d, 1, 5, 0xF61E_2562); gg(&d, a, b, c, 6, 9, 0xC040_B340)
            gg(&c, d, a, b, 11, 14, 0x265E_5A51); gg(&b, c, d, a, 0, 20, 0xE9B6_C7AA)
            gg(&a, b, c, d, 5, 5, 0xD62F_105D); gg(&d, a, b, c, 10, 9, 0x0244_1453)
            gg(&c, d, a, b, 15, 14, 0xD8A1_E681); gg(&b, c, d, a, 4, 20, 0xE7D3_FBC8)
            gg(&a, b, c, d, 9, 5, 0x21E1_CDE6); gg(&d, a, b, c, 14, 9, 0xC337_07D6)
            gg(&c, d, a, b, 3, 14, 0xF4D5_0D87); gg(&b, c, d, a, 8, 20, 0x455A_14ED)
            gg(&a, b, c, d, 13, 5, 0xA9E3_E905); gg(&d, a, b, c, 2, 9, 0xFCEF_A3F8)
            gg(&c, d, a, b, 7, 14, 0x676F_02D9); gg(&b, c, d, a, 12, 20, 0x8D2A_4C8A)

            hh(&a, b, c, d, 5, 4, 0xFFFA_3942); hh(&d, a, b, c, 8, 11, 0x8771_F681)
            hh(&c, d, a, b, 11, 16, 0x6D9D_6122); hh(&b, c, d, a, 14, 23, 0xFDE5_380C)
            hh(&a, b, c, d, 1, 4, 0xA4BE_EA44); hh(&d, a, b, c, 4, 11, 0x4BDE_CFA9)
            hh(&c, d, a, b, 7, 16, 0xF6BB_4B60); hh(&b, c, d, a, 10, 23, 0xBEBF_BC70)
            hh(&a, b, c, d, 13, 4, 0x289B_7EC6); hh(&d, a, b, c, 0, 11, 0xEAA1_27FA)
            hh(&c, d, a, b, 3, 16, 0xD4EF_3085); hh(&b, c, d, a, 6, 23, 0x0488_1D05)
            hh(&a, b, c, d, 9, 4, 0xD9D4_D039); hh(&d, a, b, c, 12, 11, 0xE6DB_99E5)
            hh(&c, d, a, b, 15, 16, 0x1FA2_7CF8); hh(&b, c, d, a, 2, 23, 0xC4AC_5665)

            ii(&a, b, c, d, 0, 6, 0xF429_2244); ii(&d, a, b, c, 7, 10, 0x432A_FF97)
            ii(&c, d, a, b, 14, 15, 0xAB94_23A7); ii(&b, c, d, a, 5, 21, 0xFC93_A039)
            ii(&a, b, c, d, 12, 6, 0x655B_59C3); ii(&d, a, b, c, 3, 10, 0x8F0C_CC92)
            ii(&c, d, a, b, 10, 15, 0xFFEF_F47D); ii(&b, c, d, a, 1, 21, 0x8584_5DD1)
            ii(&a, b, c, d, 8, 6, 0x6FA8_7E4F); ii(&d, a, b, c, 15, 10, 0xFE2C_E6E0)
            ii(&c, d, a, b, 6, 15, 0xA301_4314); ii(&b, c, d, a, 13, 21, 0x4E08_11A1)
            ii(&a, b, c, d, 4, 6, 0xF753_7E82); ii(&d, a, b, c, 11, 10, 0xBD3A_F235)
            ii(&c, d, a, b, 2, 15, 0x2AD7_D2BB); ii(&b, c, d, a, 9, 21, 0xEB86_D391)
            h0 &+= a; h1 &+= b; h2 &+= c; h3 &+= d
        }
        (state[0], state[1], state[2], state[3]) = (h0, h1, h2, h3)
    }
}
