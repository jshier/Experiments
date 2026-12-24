import Bytes

// Triple DES and RC2, decrypting only, for the key files that older tools still leave behind: PKCS #12 from OpenSSL before 3.0 and from macOS's
// Keychain Access. Both are slow, and neither is constant time (S-boxes in tables): the key comes from a password in a file of the user's own,
// decrypted once.

/// A block cipher of 8-byte blocks that only decrypts.
protocol LegacyBlockCipher {
    /// - Precondition: `key` is of a length the cipher takes.
    init(key: RawSpan)
    func decrypt(_ block: UInt64) -> UInt64
    /// Writes over the round keys; the cipher can't be used after it.
    mutating func clear()
}

extension LegacyBlockCipher {
    /// CBC over whole blocks, each read big-endian; the padding stays.
    ///
    /// - Precondition: `iv` is 8 bytes, and `ciphertext` a multiple of 8.
    func decryptCBC(_ ciphertext: RawSpan, iv: RawSpan) -> [UInt8] {
        precondition(iv.byteCount == 8 && ciphertext.byteCount.isMultiple(of: 8))
        var plaintext: [UInt8] = [], previous = iv.bigEndianWord(at: 0)
        plaintext.reserveCapacity(ciphertext.byteCount)
        for offset in stride(from: 0, to: ciphertext.byteCount, by: 8) {
            let block = ciphertext.bigEndianWord(at: offset), word = decrypt(block) ^ previous
            for shift in stride(from: 56, through: 0, by: -8) { plaintext.append(UInt8(truncatingIfNeeded: word &>> UInt64(shift))) }
            previous = block
        }
        return plaintext
    }
}

private extension RawSpan {
    func bigEndianWord(at offset: Int) -> UInt64 { (0..<8).reduce(0) { $0 &<< 8 | UInt64(byte(at: offset &+ $1)) } }
}

/// Triple DES (NIST SP 800-67): decrypts with the third key, encrypts with the second, decrypts with the first.
struct TripleDES: LegacyBlockCipher {
    /// Each key's sixteen round keys, 48 bits, in the order they're used.
    private var rounds: [UInt64] = []

    init(key: RawSpan) {
        precondition(key.byteCount == 24)
        rounds.reserveCapacity(48)
        addRoundKeys(key.bigEndianWord(at: 16), isBackwards: true)
        addRoundKeys(key.bigEndianWord(at: 8), isBackwards: false)
        addRoundKeys(key.bigEndianWord(at: 0), isBackwards: true)
    }

    mutating func clear() {
        var span = rounds.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        secureZero(&bytes)
    }

    func decrypt(_ block: UInt64) -> UInt64 {
        // (Each pass's last permutation undoes the next one's first.)
        var block = Self.permute(block, of: 64, Self.initial)
        for pass in 0..<3 {
            var left = UInt32(truncatingIfNeeded: block &>> 32), right = UInt32(truncatingIfNeeded: block)
            for round in 0..<16 { (left, right) = (right, left ^ Self.mix(right, rounds[pass &* 16 &+ round])) }
            block = UInt64(right) &<< 32 | UInt64(left)
        }
        return Self.undo(block, Self.initial)
    }

    private static func mix(_ half: UInt32, _ key: UInt64) -> UInt32 {
        var output: UInt32 = 0
        for box in 0..<8 {
            // Six bits: a box's four, and one from either side, around the ends.
            let six = UInt8(truncatingIfNeeded: half.rotated(left: 4 &* box &+ 5) & 0x3F) ^ UInt8(truncatingIfNeeded: key &>> UInt64(42 &- 6 &* box) & 0x3F)
            let row = Int(six &>> 4 & 2 | six & 1), column = Int(six &>> 1 & 15)
            output = output &<< 4 | UInt32(boxes[box &* 64 &+ row &* 16 &+ column])
        }
        return UInt32(truncatingIfNeeded: permute(UInt64(output), of: 32, spread))
    }

    private mutating func addRoundKeys(_ key: UInt64, isBackwards: Bool) {
        let chosen = Self.permute(key, of: 64, Self.keyChoice), first = rounds.count
        var high = chosen &>> 28, low = chosen & 0xFFF_FFFF
        for round in 0..<16 {
            let shift: UInt64 = round < 2 || round == 8 || round == 15 ? 1 : 2
            high = (high &<< shift | high &>> (28 &- shift)) & 0xFFF_FFFF
            low = (low &<< shift | low &>> (28 &- shift)) & 0xFFF_FFFF
            rounds.append(Self.permute(high &<< 28 | low, of: 56, Self.roundChoice))
        }
        if isBackwards { rounds[first...].reverse() }
    }

    /// The bits `table` names, 1 being the first of `count`, one after the other.
    private static func permute(_ value: UInt64, of count: Int, _ table: [UInt8]) -> UInt64 {
        table.reduce(0) { $0 &<< 1 | value &>> UInt64(count &- Int($1)) & 1 }
    }

    /// Puts 64 bits back where `table` took them from.
    private static func undo(_ value: UInt64, _ table: [UInt8]) -> UInt64 {
        var result: UInt64 = 0
        for (index, place) in table.enumerated() { result |= (value &>> UInt64(63 &- index) & 1) &<< UInt64(64 &- Int(place)) }
        return result
    }

    private static let initial: [UInt8] = [
        58, 50, 42, 34, 26, 18, 10, 2, 60, 52, 44, 36, 28, 20, 12, 4, 62, 54, 46, 38, 30, 22, 14, 6, 64, 56, 48, 40, 32, 24, 16, 8,
        57, 49, 41, 33, 25, 17, 9, 1, 59, 51, 43, 35, 27, 19, 11, 3, 61, 53, 45, 37, 29, 21, 13, 5, 63, 55, 47, 39, 31, 23, 15, 7,
    ]
    private static let spread: [UInt8] = [16, 7, 20, 21, 29, 12, 28, 17, 1, 15, 23, 26, 5, 18, 31, 10, 2, 8, 24, 14, 32, 27, 3, 9, 19, 13, 30, 6, 22, 11, 4, 25]
    private static let keyChoice: [UInt8] = [
        57, 49, 41, 33, 25, 17, 9, 1, 58, 50, 42, 34, 26, 18, 10, 2, 59, 51, 43, 35, 27, 19, 11, 3, 60, 52, 44, 36,
        63, 55, 47, 39, 31, 23, 15, 7, 62, 54, 46, 38, 30, 22, 14, 6, 61, 53, 45, 37, 29, 21, 13, 5, 28, 20, 12, 4,
    ]
    private static let roundChoice: [UInt8] = [
        14, 17, 11, 24, 1, 5, 3, 28, 15, 6, 21, 10, 23, 19, 12, 4, 26, 8, 16, 7, 27, 20, 13, 2,
        41, 52, 31, 37, 47, 55, 30, 40, 51, 45, 33, 48, 44, 49, 39, 56, 34, 53, 46, 42, 50, 36, 29, 32,
    ]
    private static let boxes: [UInt8] = [
        14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7, 0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8,
        4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0, 15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13,
        15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10, 3, 13, 4, 7, 15, 2, 8, 14, 12, 0, 1, 10, 6, 9, 11, 5,
        0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15, 13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9,
        10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8, 13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1,
        13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7, 1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12,
        7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15, 13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9,
        10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4, 3, 15, 0, 6, 10, 1, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14,
        2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9, 14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6,
        4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14, 11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3,
        12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11, 10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8,
        9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6, 4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13,
        4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1, 13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6,
        1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2, 6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12,
        13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7, 1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2,
        7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8, 2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11,
    ]
}

private extension UInt32 {
    func rotated(left count: Int) -> UInt32 { self &<< UInt32(count & 31) | self &>> UInt32((32 &- count) & 31) }
}

/// RC2 (RFC 2268), its effective key as long as the key: 40 or 128 bits.
struct RC2: LegacyBlockCipher {
    private var keys: [UInt16] = []

    init(key: RawSpan) {
        let count = key.byteCount
        precondition((1...128).contains(count))
        var bytes = [UInt8](repeating: 0, count: 128)
        defer { secureZero(&bytes) }
        for index in 0..<count { bytes[index] = key.byte(at: index) }
        for index in count..<128 { bytes[index] = Self.table[Int(bytes[index &- 1] &+ bytes[index &- count])] }
        bytes[128 &- count] = Self.table[Int(bytes[128 &- count])]
        for index in stride(from: 127 &- count, through: 0, by: -1) { bytes[index] = Self.table[Int(bytes[index &+ 1] ^ bytes[index &+ count])] }
        keys = (0..<64).map { UInt16(bytes[2 &* $0]) | UInt16(bytes[2 &* $0 &+ 1]) &<< 8 }
    }

    mutating func clear() {
        var span = keys.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        secureZero(&bytes)
    }

    func decrypt(_ block: UInt64) -> UInt64 {
        // (Its words are little-endian.)
        var words = InlineArray<4, UInt16> { UInt16(truncatingIfNeeded: block &>> UInt64(48 &- 16 &* $0)).byteSwapped }
        var next = 63
        for round in 0..<16 {
            if round == 5 || round == 11 {
                for index in stride(from: 3, through: 0, by: -1) { words[index] &-= keys[Int(words[(index &+ 3) & 3] & 63)] }
            }
            for index in stride(from: 3, through: 0, by: -1) {
                let shift = UInt16(index == 3 ? 5 : index &+ 1)
                let before = words[(index &+ 3) & 3]
                words[index] = words[index] &>> shift | words[index] &<< (16 &- shift)
                words[index] &-= keys[next] &+ (before & words[(index &+ 2) & 3]) &+ (~before & words[(index &+ 1) & 3])
                next &-= 1
            }
        }
        return (0..<4).reduce(0) { $0 &<< 16 | UInt64(words[$1].byteSwapped) }
    }

    private static let table: [UInt8] = [
        0xD9, 0x78, 0xF9, 0xC4, 0x19, 0xDD, 0xB5, 0xED, 0x28, 0xE9, 0xFD, 0x79, 0x4A, 0xA0, 0xD8, 0x9D, 0xC6, 0x7E, 0x37, 0x83, 0x2B, 0x76, 0x53, 0x8E, 0x62, 0x4C, 0x64, 0x88, 0x44, 0x8B, 0xFB, 0xA2,
        0x17, 0x9A, 0x59, 0xF5, 0x87, 0xB3, 0x4F, 0x13, 0x61, 0x45, 0x6D, 0x8D, 0x09, 0x81, 0x7D, 0x32, 0xBD, 0x8F, 0x40, 0xEB, 0x86, 0xB7, 0x7B, 0x0B, 0xF0, 0x95, 0x21, 0x22, 0x5C, 0x6B, 0x4E, 0x82,
        0x54, 0xD6, 0x65, 0x93, 0xCE, 0x60, 0xB2, 0x1C, 0x73, 0x56, 0xC0, 0x14, 0xA7, 0x8C, 0xF1, 0xDC, 0x12, 0x75, 0xCA, 0x1F, 0x3B, 0xBE, 0xE4, 0xD1, 0x42, 0x3D, 0xD4, 0x30, 0xA3, 0x3C, 0xB6, 0x26,
        0x6F, 0xBF, 0x0E, 0xDA, 0x46, 0x69, 0x07, 0x57, 0x27, 0xF2, 0x1D, 0x9B, 0xBC, 0x94, 0x43, 0x03, 0xF8, 0x11, 0xC7, 0xF6, 0x90, 0xEF, 0x3E, 0xE7, 0x06, 0xC3, 0xD5, 0x2F, 0xC8, 0x66, 0x1E, 0xD7,
        0x08, 0xE8, 0xEA, 0xDE, 0x80, 0x52, 0xEE, 0xF7, 0x84, 0xAA, 0x72, 0xAC, 0x35, 0x4D, 0x6A, 0x2A, 0x96, 0x1A, 0xD2, 0x71, 0x5A, 0x15, 0x49, 0x74, 0x4B, 0x9F, 0xD0, 0x5E, 0x04, 0x18, 0xA4, 0xEC,
        0xC2, 0xE0, 0x41, 0x6E, 0x0F, 0x51, 0xCB, 0xCC, 0x24, 0x91, 0xAF, 0x50, 0xA1, 0xF4, 0x70, 0x39, 0x99, 0x7C, 0x3A, 0x85, 0x23, 0xB8, 0xB4, 0x7A, 0xFC, 0x02, 0x36, 0x5B, 0x25, 0x55, 0x97, 0x31,
        0x2D, 0x5D, 0xFA, 0x98, 0xE3, 0x8A, 0x92, 0xAE, 0x05, 0xDF, 0x29, 0x10, 0x67, 0x6C, 0xBA, 0xC9, 0xD3, 0x00, 0xE6, 0xCF, 0xE1, 0x9E, 0xA8, 0x2C, 0x63, 0x16, 0x01, 0x3F, 0x58, 0xE2, 0x89, 0xA9,
        0x0D, 0x38, 0x34, 0x1B, 0xAB, 0x33, 0xFF, 0xB0, 0xBB, 0x48, 0x0C, 0x5F, 0xB9, 0xB1, 0xCD, 0x2E, 0xC5, 0xF3, 0xDB, 0x47, 0xE5, 0xA5, 0x9C, 0x77, 0x0A, 0xA6, 0x20, 0x68, 0xFE, 0x7F, 0xC1, 0xAD,
    ]
}
