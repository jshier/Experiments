import Bytes

/// The 6-bit encodings that aren't Base64's alphabet: BinHex 4.0's and uuencode's. Both pack four 6-bit values into
/// three bytes high bits first, as Base64 does, so the kernels are BytesBase64's (64 characters to 48 bytes: every
/// fourth character with `ByteLanes.deinterleave`, shifts and ORs, `ByteLanes.interleave`) with each alphabet's own
/// values:
///
/// - **BinHex**: `!"#$%&'()*+,-012345689@ABCDEFGHIJKLMNPQRSTUVXYZ[`abcdefhijklmpqr`, 64 characters from `!` to `r`
///   with gaps. A 96-byte window from `!`, the values complemented (0 for a gap): a 64-byte `tbl`, then two 16-byte
///   `tbx`s, and an `mvn` (6 vector operations for 16 characters; BytesBase64's 80-byte window is 5).
/// - **uuencode**: a character's value is its code less 32, wrapped to 6 bits (`` ` `` is 0, as a space is), valid from
///   space through `` ` ``: arithmetic, no table.
///
/// Characters outside the alphabet set their value's high bit; the values are ORed across blocks and tested once.
enum SixBit {
    /// The two 6-bit alphabets decoded here.
    enum Alphabet {
        case binHex, uuencode
    }

    // MARK: Values

    /// BinHex's characters' values (0–63), or a value with its high bit set for a character outside the alphabet.
    @inline(__always)
    static func binHexValues(_ characters: SIMD16<UInt8>) -> SIMD16<UInt8> {
        // The window from "!" (0x21): each character's value complemented (0x00 for a gap), as `Byte16` literals (bytes
        // in memory order), which fold to constants. From make-tables' output (Perl, from the alphabet).
        let window0: Byte16 = 0xFF_FE_FD_FC_FB_FA_F9_F8_F7_F6_F5_F4_F3_00_00_F2 // "!" … "0"
        let window1: Byte16 = 0xF1_F0_EF_EE_ED_EC_00_EB_EA_00_00_00_00_00_00_E9 // "1" … "@"
        let window2: Byte16 = 0xE8_E7_E6_E5_E4_E3_E2_E1_E0_DF_DE_DD_DC_DB_00_DA // "A" … "P"
        let window3: Byte16 = 0xD9_D8_D7_D6_D5_D4_00_D3_D2_D1_D0_00_00_00_00_CF // "Q" … "`"
        let window4: Byte16 = 0xCE_CD_CC_CB_CA_C9_00_C8_C7_C6_C5_C4_C3_00_00_C2 // "a" … "p"
        let window5: Byte16 = 0xC1_C0_00_00_00_00_00_00_00_00_00_00_00_00_00_00 // "q", "r", then none
        let index = characters &- SIMD16(repeating: 0x21)
        // Indices past each table give 0 (`tbl`) or keep the last lookup (`tbx`); characters below "!" wrap to 0xDF
        // and up, past every table: 0, complemented to 0xFF.
        let low = ByteLanes(index).lookup(in: (window0.vector, window1.vector, window2.vector, window3.vector))
        let middle = ByteLanes(index &- SIMD16(repeating: 64)).lookup(in: window4.vector, keepingOutOfRange: low)
        return ~ByteLanes(index &- SIMD16(repeating: 80)).lookup(in: window5.vector, keepingOutOfRange: middle)
    }

    /// uuencode's characters' values: the code less 32, wrapped to 6 bits, with the high bit set for a character
    /// outside space through `` ` `` (0x20–0x60).
    @inline(__always)
    static func uuencodeValues(_ characters: SIMD16<UInt8>) -> SIMD16<UInt8> {
        let shifted = characters &- SIMD16(repeating: 0x20)
        // Two vectors compared: one `cmhi` (a scalar operand compiles a lane at a time on Swift 6.4).
        let outside = ByteMatches(shifted .> SIMD16(repeating: 0x40)).highBits
        return (shifted & SIMD16(repeating: 0x3F)) | outside
    }

    /// One character's value, or `nil` outside the alphabet: for the last group and for errors.
    static func value(of character: UInt8, _ alphabet: Alphabet) -> UInt8? {
        let lanes = SIMD16<UInt8>(repeating: character)
        let value = switch alphabet {
        case .binHex: binHexValues(lanes)[0]
        case .uuencode: uuencodeValues(lanes)[0]
        }
        return value < 64 ? value : nil
    }

    // MARK: Blocks

    /// One block's 48 bytes, and the OR of its 64 values (high bits set: a character outside the alphabet).
    @inline(__always)
    static func decodeBlock(_ block: InlineArray<64, UInt8>, _ alphabet: Alphabet) -> (InlineArray<48, UInt8>, SIMD16<UInt8>) {
        let text = bitCast(block, to: InlineArray<4, SIMD16<UInt8>>.self)
        let (c0, c1, c2, c3) = ByteLanes.deinterleave(text[0], text[1], text[2], text[3])
        let v0, v1, v2, v3: SIMD16<UInt8>
        switch alphabet {
        case .binHex: (v0, v1, v2, v3) = (binHexValues(c0), binHexValues(c1), binHexValues(c2), binHexValues(c3))
        case .uuencode: (v0, v1, v2, v3) = (uuencodeValues(c0), uuencodeValues(c1), uuencodeValues(c2), uuencodeValues(c3))
        }
        let bad = (v0 | v1) | (v2 | v3)
        let (b0, b1, b2) = ByteLanes.interleave(v0 &<< 2 | v1 &>> 4, v1 &<< 4 | v2 &>> 2, v2 &<< 6 | v3)
        return (bitCast([b0, b1, b2] as InlineArray<3, SIMD16<UInt8>>, to: InlineArray<48, UInt8>.self), bad)
    }

    /// Decodes BinHex's 64-character blocks into 48 bytes each: the OR of every value (high bits set if a character
    /// wasn't in the alphabet). Compiled once, here, with the alphabet a constant.
    ///
    /// - Precondition: `output` and `blocks` have the same count.
    @inline(never)
    static func decodeBinHexBlocks(_ blocks: Span<InlineArray<64, UInt8>>, into output: inout MutableSpan<InlineArray<48, UInt8>>) -> SIMD16<UInt8> {
        precondition(output.count == blocks.count)
        var invalid = SIMD16<UInt8>()
        for block in blocks.indices {
            let (bytes, bad) = decodeBlock(blocks[block], .binHex)
            output[block] = bytes
            invalid |= bad
        }
        return invalid
    }

    /// Decodes uuencode's 64-character blocks into 48 bytes each, as ``decodeBinHexBlocks(_:into:)``.
    @inline(never)
    static func decodeUUBlocks(_ blocks: Span<InlineArray<64, UInt8>>, into output: inout MutableSpan<InlineArray<48, UInt8>>) -> SIMD16<UInt8> {
        precondition(output.count == blocks.count)
        var invalid = SIMD16<UInt8>()
        for block in blocks.indices {
            let (bytes, bad) = decodeBlock(blocks[block], .uuencode)
            output[block] = bytes
            invalid |= bad
        }
        return invalid
    }

    // MARK: Text

    /// Decodes `text` (characters only, no line breaks) into `writer`: its 64-character blocks with the kernel, then
    /// whole groups of 4 one at a time, then a last group of 2 or 3 characters to 1 or 2 bytes (its unused bits
    /// ignored, as BinHex's decoders ignore them). A last single character, which holds no whole byte, is ignored.
    ///
    /// - Returns: Whether every character was in the alphabet (nothing is written past the first group that isn't).
    /// - Precondition: `writer` has room for `(text.byteCount * 3) / 4` bytes.
    static func decode(_ text: RawSpan, _ alphabet: Alphabet, into writer: inout AlignedBytesWriter) -> Bool {
        let count = text.byteCount
        precondition(writer.remainingByteCount >= (count &* 3) &>> 2, "no room for the decoded bytes")
        var reader = AlignedBytesReader(text)
        var invalid = SIMD16<UInt8>()
        do throws(BytesError) {
            let blocks = try reader.read(viewing: InlineArray<64, UInt8>.self, count: count &>> 6)
            invalid = try writer.write(InlineArray<48, UInt8>.self, count: blocks.count, filling: { output in
                switch alphabet {
                case .binHex: decodeBinHexBlocks(blocks, into: &output)
                case .uuencode: decodeUUBlocks(blocks, into: &output)
                }
            })
        } catch {
            // Room was checked, and the blocks are within the text: neither throws.
            preconditionFailure("decoding blocks: \(error)")
        }
        guard !ByteLanes(invalid).nonASCII.any else { return false }
        // The rest: whole groups, then a last partial one.
        var offset = (count &>> 6) &<< 6
        while offset < count {
            let available = min(4, count &- offset)
            var bits: UInt32 = 0
            for index in 0..<available {
                guard let value = value(of: text.load(fromByteOffset: offset &+ index, as: UInt8.self), alphabet) else { return false }
                bits |= UInt32(value) &<< (18 &- 6 &* index)
            }
            let bytes = available == 4 ? 3 : available &- 1
            for index in 0..<bytes {
                // Room checked above: (count * 3) / 4 covers every group's bytes.
                try? writer.write(UInt8(truncatingIfNeeded: bits &>> (16 &- 8 &* index)))
            }
            offset &+= available
        }
        return true
    }
}
