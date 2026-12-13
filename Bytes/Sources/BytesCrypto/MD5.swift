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

    /// The per-round shifts, four per group of sixteen rounds.
    static let shifts: InlineArray<16, UInt32> = [7, 12, 17, 22, 5, 9, 14, 20, 4, 11, 16, 23, 6, 10, 15, 21]
    /// The round constants: floor(|sin(i + 1)| × 2^32).
    static let constants: InlineArray<64, UInt32> = [
        0xD76A_A478, 0xE8C7_B756, 0x2420_70DB, 0xC1BD_CEEE, 0xF57C_0FAF, 0x4787_C62A, 0xA830_4613, 0xFD46_9501,
        0x6980_98D8, 0x8B44_F7AF, 0xFFFF_5BB1, 0x895C_D7BE, 0x6B90_1122, 0xFD98_7193, 0xA679_438E, 0x49B4_0821,
        0xF61E_2562, 0xC040_B340, 0x265E_5A51, 0xE9B6_C7AA, 0xD62F_105D, 0x0244_1453, 0xD8A1_E681, 0xE7D3_FBC8,
        0x21E1_CDE6, 0xC337_07D6, 0xF4D5_0D87, 0x455A_14ED, 0xA9E3_E905, 0xFCEF_A3F8, 0x676F_02D9, 0x8D2A_4C8A,
        0xFFFA_3942, 0x8771_F681, 0x6D9D_6122, 0xFDE5_380C, 0xA4BE_EA44, 0x4BDE_CFA9, 0xF6BB_4B60, 0xBEBF_BC70,
        0x289B_7EC6, 0xEAA1_27FA, 0xD4EF_3085, 0x0488_1D05, 0xD9D4_D039, 0xE6DB_99E5, 0x1FA2_7CF8, 0xC4AC_5665,
        0xF429_2244, 0x432A_FF97, 0xAB94_23A7, 0xFC93_A039, 0x655B_59C3, 0x8F0C_CC92, 0xFFEF_F47D, 0x8584_5DD1,
        0x6FA8_7E4F, 0xFE2C_E6E0, 0xA301_4314, 0x4E08_11A1, 0xF753_7E82, 0xBD3A_F235, 0x2AD7_D2BB, 0xEB86_D391,
    ]

    /// Compresses whole 64-byte blocks into `state`: 64 rounds a block, the function and message order changing every
    /// sixteen.
    @usableFromInline @inline(never)
    static func compress(_ state: inout InlineArray<4, UInt32>, blocks: RawSpan) {
        var (h0, h1, h2, h3) = (state[0], state[1], state[2], state[3])
        let chunks = SHA.wholeBlocks(blocks, of: InlineArray<64, UInt8>.self)
        for block in chunks.indices {
            let raw = bitCast(chunks[block], to: InlineArray<16, UInt32>.self)
            var words = InlineArray<16, UInt32>(repeating: 0)
            for index in 0..<16 {
                words[index] = UInt32(littleEndian: raw[index])
            }
            var (a, b, c, d) = (h0, h1, h2, h3)
            for round in 0..<64 {
                let f: UInt32, word: Int
                switch round >> 4 {
                case 0: f = d ^ (b & (c ^ d)); word = round
                case 1: f = c ^ (d & (b ^ c)); word = (5 &* round &+ 1) & 15
                case 2: f = b ^ c ^ d; word = (3 &* round &+ 5) & 15
                default: f = c ^ (b | ~d); word = (7 &* round) & 15
                }
                let sum = a &+ f &+ constants[round] &+ words[word]
                (a, d, c) = (d, c, b)
                b = b &+ sum.rotatedLeft(by: Int(shifts[(round >> 4) << 2 | round & 3]))
            }
            h0 &+= a; h1 &+= b; h2 &+= c; h3 &+= d
        }
        (state[0], state[1], state[2], state[3]) = (h0, h1, h2, h3)
    }
}
