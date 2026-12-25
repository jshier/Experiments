import Bytes
import BytesCrypto
import BytesMacros
import Disk
import Foundation

/// The ciphers StuffIt's encrypted forks use (XADMaster's `XADStuffItDESHandle`, `XADStuffIt5Parser`, `XADRC4Handle`):
///
/// - Classic (StuffIt 1–4.5): a key and IV per archive from the password and the archive file's `MKey` resource (8
///   bytes in its resource fork, which only a wrapper, MacBinary, BinHex, or AppleSingle, or the Mac file itself
///   carries), checked by a verifier block; per fork, a key and IV from the 16 bytes at the packed fork's end, then a
///   stream of 8-byte blocks XORed with a running state (`ClassicCipher`). StuffIt's own DES variant only derives keys.
/// - StuffIt 5: RC4, keyed by the password's MD5 (its first 5 bytes, checked against the archive header's MD5 of them)
///   and the fork's 5-byte key.
/// - StuffIt X: RC4 with a key byte for "obscured" streams (not encryption); AES, Blowfish, DES, and RC4 proper aren't
///   decoded (`unar` fails on them too).
enum ForkCipher {
    case classic(ClassicCipher)
    case rc4(RC4)

    /// Deciphers `bytes` in place, continuing the stream (classic: a multiple of 8 bytes).
    /// (The copy worked on is cleared: `bytes` are a buffer's worth, the copy at most 258.)
    mutating func apply(_ bytes: UnsafeMutableRawBufferPointer) {
        switch self {
        case var .classic(cipher):
            defer { secureZero(&cipher) }
            // Unsafe: the caller's buffer. Safe: deciphered within its bounds.
            unsafe cipher.apply(bytes)
            self = .classic(cipher)
        case var .rc4(cipher):
            defer { secureZero(&cipher) }
            // Unsafe: the caller's buffer. Safe: deciphered within its bounds.
            unsafe cipher.apply(bytes)
            self = .rc4(cipher)
        }
    }

    /// The bytes a classic fork's cipher works in: deciphering goes in whole blocks.
    var blockSize: Int {
        switch self {
        case .classic: 8
        case .rc4: 1
        }
    }
}

/// RC4: StuffIt 5's cipher, and StuffIt X's "obscured" streams.
struct RC4 {
    var state = InlineArray<256, UInt8> { UInt8($0) }
    var i: UInt8 = 0
    var j: UInt8 = 0

    init(key: Span<UInt8>) {
        precondition(!key.isEmpty, "an RC4 key has at least one byte")
        var j: UInt8 = 0
        for index in 0..<256 {
            j &+= state[index] &+ key[index % key.count]
            state.swapAt(index, Int(j))
        }
    }

    /// Enciphers (and so deciphers) `bytes` in place, continuing the keystream.
    mutating func apply(_ bytes: UnsafeMutableRawBufferPointer) {
        for index in 0..<bytes.count {
            i &+= 1
            j &+= state[Int(i)]
            state.swapAt(Int(i), Int(j))
            // Unsafe: one byte of the caller's buffer. Safe: `index` is within it.
            unsafe bytes[index] ^= state[Int(state[Int(i)] &+ state[Int(j)])]
        }
    }
}

/// The classic fork cipher: each 8-byte block XORed with the state, which then takes in the ciphertext.
struct ClassicCipher {
    var a: UInt32
    var b: UInt32
    var c: UInt32
    var d: UInt32

    /// From the fork's 16-byte key and IV (`StuffItDES.forkKey`).
    init(_ key: InlineArray<16, UInt8>) {
        func word(_ at: Int) -> UInt32 {
            UInt32(key[at]) << 24 | UInt32(key[at + 1]) << 16 | UInt32(key[at + 2]) << 8 | UInt32(key[at + 3])
        }
        a = word(0)
        b = word(4)
        c = word(8)
        d = word(12)
    }

    mutating func apply(_ bytes: UnsafeMutableRawBufferPointer) {
        precondition(bytes.count % 8 == 0, "classic StuffIt encryption works in 8-byte blocks")
        var offset = 0
        while offset < bytes.count {
            // Unsafe: 8 bytes of the caller's buffer. Safe: `offset + 8 <= bytes.count`.
            let left = UInt32(bigEndian: unsafe bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            let right = UInt32(bigEndian: unsafe bytes.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self))
            unsafe bytes.storeBytes(of: (left ^ a ^ c).bigEndian, toByteOffset: offset, as: UInt32.self)
            unsafe bytes.storeBytes(of: (right ^ b ^ d).bigEndian, toByteOffset: offset + 4, as: UInt32.self)
            c = d
            d = (left ^ right ^ a ^ b ^ d).rotatedRight(by: 1)
            offset += 8
        }
    }
}

/// StuffIt's DES variant (no initial or final permutation, rotations instead, its own key schedule): used only to
/// derive classic keys.
package enum StuffItDES {
    package typealias Block = InlineArray<8, UInt8>
    package typealias Schedule = InlineArray<32, UInt32>

    /// The archive's key and IV from the password (high bits cleared) and the `MKey` resource, or `nil` if the verifier
    /// says the password is wrong.
    package static func archiveKey(password: RawSpan, masterKey: Block) -> (key: Block, iv: Block)? {
        var key = passwordKey(password)
        var iv = masterKey
        var schedule = schedule(key)
        // What's returned is a copy.
        defer {
            secureZero(&key)
            secureZero(&iv)
            secureZero(&schedule)
        }
        crypt(&iv, schedule, encrypting: false)
        var verifier: Block = [iv[0], iv[1], iv[2], iv[3], 0, 0, 0, 4]
        crypt(&verifier, schedule, encrypting: true)
        for index in 4..<8 where verifier[index] != iv[index] {
            return nil
        }
        return (key, iv)
    }

    /// The key a password gives, before the `MKey`: the password taken 8 bytes at a time (at least one block, the last
    /// zero-filled, high bits cleared), each XORed into the key and encrypted with the initial key's schedule: XADMaster
    /// since its PR #156, without its extra zero block for a password of exactly 8 bytes (which rejects the samples'
    /// "password").
    package static func passwordKey(_ password: RawSpan) -> Block {
        let initial: Block = [0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF]
        let initialSchedule = schedule(initial)
        var key = initial
        defer { secureZero(&key) }
        for start in stride(from: 0, to: max(1, password.byteCount), by: 8) {
            for index in 0..<8 where start + index < password.byteCount {
                key[index] ^= password.byte(at: start + index) & 0x7F
            }
            crypt(&key, initialSchedule, encrypting: true)
        }
        return key
    }

    /// A fork's 16-byte key and IV from its entry key (the packed fork's last 16 bytes) and the archive's.
    package static func forkKey(entryKey: InlineArray<16, UInt8>, archive: (key: Block, iv: Block)) -> InlineArray<16, UInt8> {
        var key = Block(repeating: 0), iv = Block(repeating: 0)
        var result = InlineArray<16, UInt8>(repeating: 0)
        defer {
            secureZero(&key)
            secureZero(&iv)
            secureZero(&result)
        }
        for index in 0..<8 {
            key[index] = entryKey[index]
            iv[index] = entryKey[8 + index]
        }
        crypt(&key, schedule(archive.key), encrypting: false)
        for index in 0..<8 {
            key[index] ^= archive.iv[index]
        }
        crypt(&iv, schedule(key), encrypting: false)
        for index in 0..<8 {
            result[index] = key[index]
            result[8 + index] = iv[index]
        }
        return result
    }

    /// Nibble `n` of the key (high nibble first), `n` taken mod 16.
    static func nibble(_ key: Block, _ n: Int) -> UInt32 {
        UInt32(key[(n & 0x0F) >> 1] >> (((n ^ 1) & 1) << 2)) & 0x0F
    }

    package static func schedule(_ key: Block) -> Schedule {
        var schedule = Schedule(repeating: 0)
        for i in 0..<16 {
            var one = (nibble(key, i) >> 2) | (nibble(key, i + 13) << 2)
            one |= ((nibble(key, i + 11) >> 2) | (nibble(key, i + 6) << 2)) << 8
            one |= ((nibble(key, i + 3) >> 2) | (nibble(key, i + 10) << 2)) << 16
            one |= ((nibble(key, i + 8) >> 2) | (nibble(key, i + 1) << 2)) << 24
            var zero = (nibble(key, i + 9) | (nibble(key, i) << 4)) & 0x3F
            zero |= ((nibble(key, i + 2) | (nibble(key, i + 11) << 4)) & 0x3F) << 8
            zero |= ((nibble(key, i + 14) | (nibble(key, i + 3) << 4)) & 0x3F) << 16
            zero |= ((nibble(key, i + 5) | (nibble(key, i + 8) << 4)) & 0x3F) << 24
            // XADMaster's DES is little-endian: bit-reversed subkeys, the pair swapped.
            schedule[2 * i] = one.bitReversed
            schedule[2 * i + 1] = zero.bitReversed
        }
        return schedule
    }

    static func round(_ left: inout UInt32, _ right: UInt32, _ schedule: Schedule, _ index: Int) {
        let u = right ^ schedule[2 * index]
        let t = right.rotatedRight(by: 4) ^ schedule[2 * index + 1]
        let table = spTable
        left ^= table[Int((u >> 2) & 0x3F)] ^ table[128 + Int((u >> 10) & 0x3F)] ^ table[256 + Int((u >> 18) & 0x3F)]
            ^ table[384 + Int((u >> 26) & 0x3F)] ^ table[64 + Int((t >> 2) & 0x3F)] ^ table[192 + Int((t >> 10) & 0x3F)]
            ^ table[320 + Int((t >> 18) & 0x3F)] ^ table[448 + Int((t >> 26) & 0x3F)]
    }

    package static func crypt(_ block: inout Block, _ schedule: Schedule, encrypting: Bool) {
        func word(_ at: Int) -> UInt32 {
            UInt32(block[at]) << 24 | UInt32(block[at + 1]) << 16 | UInt32(block[at + 2]) << 8 | UInt32(block[at + 3])
        }
        var left = word(0).bitReversed.rotatedRight(by: 29)
        var right = word(4).bitReversed.rotatedRight(by: 29)
        if encrypting {
            for i in stride(from: 0, to: 16, by: 2) {
                round(&left, right, schedule, i)
                round(&right, left, schedule, i + 1)
            }
        } else {
            for i in stride(from: 15, to: 0, by: -2) {
                round(&left, right, schedule, i)
                round(&right, left, schedule, i - 1)
            }
        }
        let first = right.rotatedRight(by: 3).bitReversed, second = left.rotatedRight(by: 3).bitReversed
        for index in 0..<4 {
            block[index] = UInt8(truncatingIfNeeded: first >> (24 - 8 * index))
            block[4 + index] = UInt8(truncatingIfNeeded: second >> (24 - 8 * index))
        }
    }

    /// DES's combined S-boxes and P permutation, eight tables of 64 (XADMaster's `DES_SPtrans`).
    static let spTable: [UInt32] = [
        0x0208_0800, 0x0008_0000, 0x0200_0002, 0x0208_0802, 0x0200_0000, 0x0008_0802, 0x0008_0002, 0x0200_0002,
        0x0008_0802, 0x0208_0800, 0x0208_0000, 0x0000_0802, 0x0200_0802, 0x0200_0000, 0x0000_0000, 0x0008_0002,
        0x0008_0000, 0x0000_0002, 0x0200_0800, 0x0008_0800, 0x0208_0802, 0x0208_0000, 0x0000_0802, 0x0200_0800,
        0x0000_0002, 0x0000_0800, 0x0008_0800, 0x0208_0002, 0x0000_0800, 0x0200_0802, 0x0208_0002, 0x0000_0000,
        0x0000_0000, 0x0208_0802, 0x0200_0800, 0x0008_0002, 0x0208_0800, 0x0008_0000, 0x0000_0802, 0x0200_0800,
        0x0208_0002, 0x0000_0800, 0x0008_0800, 0x0200_0002, 0x0008_0802, 0x0000_0002, 0x0200_0002, 0x0208_0000,
        0x0208_0802, 0x0008_0800, 0x0208_0000, 0x0200_0802, 0x0200_0000, 0x0000_0802, 0x0008_0002, 0x0000_0000,
        0x0008_0000, 0x0200_0000, 0x0200_0802, 0x0208_0800, 0x0000_0002, 0x0208_0002, 0x0000_0800, 0x0008_0802,
        0x4010_8010, 0x0000_0000, 0x0010_8000, 0x4010_0000, 0x4000_0010, 0x0000_8010, 0x4000_8000, 0x0010_8000,
        0x0000_8000, 0x4010_0010, 0x0000_0010, 0x4000_8000, 0x0010_0010, 0x4010_8000, 0x4010_0000, 0x0000_0010,
        0x0010_0000, 0x4000_8010, 0x4010_0010, 0x0000_8000, 0x0010_8010, 0x4000_0000, 0x0000_0000, 0x0010_0010,
        0x4000_8010, 0x0010_8010, 0x4010_8000, 0x4000_0010, 0x4000_0000, 0x0010_0000, 0x0000_8010, 0x4010_8010,
        0x0010_0010, 0x4010_8000, 0x4000_8000, 0x0010_8010, 0x4010_8010, 0x0010_0010, 0x4000_0010, 0x0000_0000,
        0x4000_0000, 0x0000_8010, 0x0010_0000, 0x4010_0010, 0x0000_8000, 0x4000_0000, 0x0010_8010, 0x4000_8010,
        0x4010_8000, 0x0000_8000, 0x0000_0000, 0x4000_0010, 0x0000_0010, 0x4010_8010, 0x0010_8000, 0x4010_0000,
        0x4010_0010, 0x0010_0000, 0x0000_8010, 0x4000_8000, 0x4000_8010, 0x0000_0010, 0x4010_0000, 0x0010_8000,
        0x0400_0001, 0x0404_0100, 0x0000_0100, 0x0400_0101, 0x0004_0001, 0x0400_0000, 0x0400_0101, 0x0004_0100,
        0x0400_0100, 0x0004_0000, 0x0404_0000, 0x0000_0001, 0x0404_0101, 0x0000_0101, 0x0000_0001, 0x0404_0001,
        0x0000_0000, 0x0004_0001, 0x0404_0100, 0x0000_0100, 0x0000_0101, 0x0404_0101, 0x0004_0000, 0x0400_0001,
        0x0404_0001, 0x0400_0100, 0x0004_0101, 0x0404_0000, 0x0004_0100, 0x0000_0000, 0x0400_0000, 0x0004_0101,
        0x0404_0100, 0x0000_0100, 0x0000_0001, 0x0004_0000, 0x0000_0101, 0x0004_0001, 0x0404_0000, 0x0400_0101,
        0x0000_0000, 0x0404_0100, 0x0004_0100, 0x0404_0001, 0x0004_0001, 0x0400_0000, 0x0404_0101, 0x0000_0001,
        0x0004_0101, 0x0400_0001, 0x0400_0000, 0x0404_0101, 0x0004_0000, 0x0400_0100, 0x0400_0101, 0x0004_0100,
        0x0400_0100, 0x0000_0000, 0x0404_0001, 0x0000_0101, 0x0400_0001, 0x0004_0101, 0x0000_0100, 0x0404_0000,
        0x0040_1008, 0x1000_1000, 0x0000_0008, 0x1040_1008, 0x0000_0000, 0x1040_0000, 0x1000_1008, 0x0040_0008,
        0x1040_1000, 0x1000_0008, 0x1000_0000, 0x0000_1008, 0x1000_0008, 0x0040_1008, 0x0040_0000, 0x1000_0000,
        0x1040_0008, 0x0040_1000, 0x0000_1000, 0x0000_0008, 0x0040_1000, 0x1000_1008, 0x1040_0000, 0x0000_1000,
        0x0000_1008, 0x0000_0000, 0x0040_0008, 0x1040_1000, 0x1000_1000, 0x1040_0008, 0x1040_1008, 0x0040_0000,
        0x1040_0008, 0x0000_1008, 0x0040_0000, 0x1000_0008, 0x0040_1000, 0x1000_1000, 0x0000_0008, 0x1040_0000,
        0x1000_1008, 0x0000_0000, 0x0000_1000, 0x0040_0008, 0x0000_0000, 0x1040_0008, 0x1040_1000, 0x0000_1000,
        0x1000_0000, 0x1040_1008, 0x0040_1008, 0x0040_0000, 0x1040_1008, 0x0000_0008, 0x1000_1000, 0x0040_1008,
        0x0040_0008, 0x0040_1000, 0x1040_0000, 0x1000_1008, 0x0000_1008, 0x1000_0000, 0x1000_0008, 0x1040_1000,
        0x0800_0000, 0x0001_0000, 0x0000_0400, 0x0801_0420, 0x0801_0020, 0x0800_0400, 0x0001_0420, 0x0801_0000,
        0x0001_0000, 0x0000_0020, 0x0800_0020, 0x0001_0400, 0x0800_0420, 0x0801_0020, 0x0801_0400, 0x0000_0000,
        0x0001_0400, 0x0800_0000, 0x0001_0020, 0x0000_0420, 0x0800_0400, 0x0001_0420, 0x0000_0000, 0x0800_0020,
        0x0000_0020, 0x0800_0420, 0x0801_0420, 0x0001_0020, 0x0801_0000, 0x0000_0400, 0x0000_0420, 0x0801_0400,
        0x0801_0400, 0x0800_0420, 0x0001_0020, 0x0801_0000, 0x0001_0000, 0x0000_0020, 0x0800_0020, 0x0800_0400,
        0x0800_0000, 0x0001_0400, 0x0801_0420, 0x0000_0000, 0x0001_0420, 0x0800_0000, 0x0000_0400, 0x0001_0020,
        0x0800_0420, 0x0000_0400, 0x0000_0000, 0x0801_0420, 0x0801_0020, 0x0801_0400, 0x0000_0420, 0x0001_0000,
        0x0001_0400, 0x0801_0020, 0x0800_0400, 0x0000_0420, 0x0000_0020, 0x0001_0420, 0x0801_0000, 0x0800_0020,
        0x8000_0040, 0x0020_0040, 0x0000_0000, 0x8020_2000, 0x0020_0040, 0x0000_2000, 0x8000_2040, 0x0020_0000,
        0x0000_2040, 0x8020_2040, 0x0020_2000, 0x8000_0000, 0x8000_2000, 0x8000_0040, 0x8020_0000, 0x0020_2040,
        0x0020_0000, 0x8000_2040, 0x8020_0040, 0x0000_0000, 0x0000_2000, 0x0000_0040, 0x8020_2000, 0x8020_0040,
        0x8020_2040, 0x8020_0000, 0x8000_0000, 0x0000_2040, 0x0000_0040, 0x0020_2000, 0x0020_2040, 0x8000_2000,
        0x0000_2040, 0x8000_0000, 0x8000_2000, 0x0020_2040, 0x8020_2000, 0x0020_0040, 0x0000_0000, 0x8000_2000,
        0x8000_0000, 0x0000_2000, 0x8020_0040, 0x0020_0000, 0x0020_0040, 0x8020_2040, 0x0020_2000, 0x0000_0040,
        0x8020_2040, 0x0020_2000, 0x0020_0000, 0x8000_2040, 0x8000_0040, 0x8020_0000, 0x0020_2040, 0x0000_0000,
        0x0000_2000, 0x8000_0040, 0x8000_2040, 0x8020_2000, 0x8020_0000, 0x0000_2040, 0x0000_0040, 0x8020_0040,
        0x0000_4000, 0x0000_0200, 0x0100_0200, 0x0100_0004, 0x0100_4204, 0x0000_4004, 0x0000_4200, 0x0000_0000,
        0x0100_0000, 0x0100_0204, 0x0000_0204, 0x0100_4000, 0x0000_0004, 0x0100_4200, 0x0100_4000, 0x0000_0204,
        0x0100_0204, 0x0000_4000, 0x0000_4004, 0x0100_4204, 0x0000_0000, 0x0100_0200, 0x0100_0004, 0x0000_4200,
        0x0100_4004, 0x0000_4204, 0x0100_4200, 0x0000_0004, 0x0000_4204, 0x0100_4004, 0x0000_0200, 0x0100_0000,
        0x0000_4204, 0x0100_4000, 0x0100_4004, 0x0000_0204, 0x0000_4000, 0x0000_0200, 0x0100_0000, 0x0100_4004,
        0x0100_0204, 0x0000_4204, 0x0000_4200, 0x0000_0000, 0x0000_0200, 0x0100_0004, 0x0000_0004, 0x0100_0200,
        0x0000_0000, 0x0100_0204, 0x0100_0200, 0x0000_4200, 0x0000_0204, 0x0000_4000, 0x0100_4204, 0x0100_0000,
        0x0100_4200, 0x0000_0004, 0x0000_4004, 0x0100_4204, 0x0100_0004, 0x0100_4200, 0x0100_4000, 0x0000_4004,
        0x2080_0080, 0x2082_0000, 0x0002_0080, 0x0000_0000, 0x2002_0000, 0x0080_0080, 0x2080_0000, 0x2082_0080,
        0x0000_0080, 0x2000_0000, 0x0082_0000, 0x0002_0080, 0x0082_0080, 0x2002_0080, 0x2000_0080, 0x2080_0000,
        0x0002_0000, 0x0082_0080, 0x0080_0080, 0x2002_0000, 0x2082_0080, 0x2000_0080, 0x0000_0000, 0x0082_0000,
        0x2000_0000, 0x0080_0000, 0x2002_0080, 0x2080_0080, 0x0080_0000, 0x0002_0000, 0x2082_0000, 0x0000_0080,
        0x0080_0000, 0x0002_0000, 0x2000_0080, 0x2082_0080, 0x0002_0080, 0x2000_0000, 0x0000_0000, 0x0082_0000,
        0x2080_0080, 0x2002_0080, 0x2002_0000, 0x0080_0080, 0x2082_0000, 0x0000_0080, 0x0080_0080, 0x2002_0000,
        0x2082_0080, 0x0080_0000, 0x2080_0000, 0x2000_0080, 0x0082_0000, 0x0002_0080, 0x2002_0080, 0x2080_0000,
        0x0000_0080, 0x2082_0000, 0x0082_0080, 0x0000_0000, 0x2000_0000, 0x2080_0080, 0x0002_0000, 0x0082_0080,
    ]
}

extension StuffItArchive {
    /// The password as StuffIt stores it: ASCII as is, else Mac Roman where every character has a byte, else UTF-8.
    /// Composed first (NFC), the table too: Mac Roman's accented letters are single characters, which `MacNames`
    /// decomposes, and a password may come either way.
    package static func passwordBytes(_ password: String) -> [UInt8] {
        let password = password.precomposedStringWithCanonicalMapping
        var utf8 = Array(password.utf8)
        guard utf8.contains(where: { $0 >= 0x80 }) else { return utf8 }
        var table: [Unicode.Scalar: UInt8] = [:]
        for byte in UInt8(0x80)...0xFF {
            let decoded = MacNames.macRoman([byte].span.bytes)?.precomposedStringWithCanonicalMapping
            if let scalar = decoded?.unicodeScalars.first, decoded?.unicodeScalars.count == 1 { table[scalar] = byte }
        }
        var bytes: [UInt8] = []
        // At most a byte for each of the UTF-8's: growing would leave the password in freed buffers.
        bytes.reserveCapacity(utf8.count)
        for scalar in password.unicodeScalars {
            if scalar.isASCII {
                bytes.append(UInt8(scalar.value))
            } else if let byte = table[scalar] {
                bytes.append(byte)
            } else {
                secureZero(&bytes)
                return utf8
            }
        }
        secureZero(&utf8)
        return bytes
    }

    /// ``passwordBytes(_:)`` kept for a read, an extraction, or a check, and cleared when it's over.
    static func secretPassword(_ password: String) -> SecretBytes {
        var bytes = passwordBytes(password)
        return SecretBytes(clearing: &bytes)
    }

    /// The cipher for an encrypted fork, keyed by `password`.
    ///
    /// - Throws: ``StuffItError/passwordRequired(_:)`` without a password; ``StuffItError/incorrectPassword(_:)`` when the
    ///   archive's verifier rejects it; ``StuffItError/encrypted(_:)`` for encryption this can't decrypt (StuffIt X's,
    ///   StuffIt 7's keys, a classic archive without its `MKey`); ``StuffItError/truncated(_:)`` for a key past the end.
    func cipher(for fork: StuffItFork, password: SecretBytes?, path: String) throws(StuffItError) -> ForkCipher {
        // What deriving the keys left on the stack, schedules and digests, once for them all (0.4 µs a fork).
        defer { eraseDeadStack() }
        switch format {
        case .classic:
            // A fork too short to hold its key is damage, as XADMaster says; without the `MKey`, it can't be decrypted.
            guard fork.keyCount == 16, fork.keyOffset >= 0 else { throw .invalidHeader("encryption of '\(path)'") }
            guard let masterKey else { throw .encrypted(path) }
            guard let password else { throw .passwordRequired(path) }
            guard var archiveKey = password.withBytes({ StuffItDES.archiveKey(password: $0, masterKey: masterKey) }) else { throw .incorrectPassword(path) }
            defer {
                secureZero(&archiveKey.key)
                secureZero(&archiveKey.iv)
            }
            let entryKey = try rethrowing(as: { _ in StuffItError.truncated("the key of '\(path)'") }) { () throws(BytesError) in
                try file.bytes.extracting(..<range.upperBound).read(ClassicEntryKey.self, at: fork.keyOffset).bytes
            }
            var key = StuffItDES.forkKey(entryKey: entryKey, archive: archiveKey)
            defer { secureZero(&key) }
            return .classic(ClassicCipher(key))
        case .stuffIt5:
            guard let passwordHash, fork.keyCount == 5, fork.keyOffset >= 0 else { throw .encrypted(path) }
            guard let password else { throw .passwordRequired(path) }
            guard var archiveKey = password.withBytes({ Self.stuffIt5Key($0, matching: passwordHash) }) else { throw .incorrectPassword(path) }
            defer { secureZero(&archiveKey) }
            let entryKey = try rethrowing(as: { _ in StuffItError.truncated("the key of '\(path)'") }) { () throws(BytesError) in
                try file.bytes.extracting(..<range.upperBound).read(StuffIt5EntryKey.self, at: fork.keyOffset).bytes
            }
            var key = InlineArray<10, UInt8>(repeating: 0)
            defer { secureZero(&key) }
            for index in 0..<5 {
                key[index] = archiveKey[index]
                key[5 + index] = entryKey[index]
            }
            return .rc4(RC4(key: key.span))
        case .stuffItX, .compactPro:
            throw .encrypted(path)
        }
    }

    /// StuffIt 5's archive key (the password's MD5, its first 5 bytes) if its MD5 starts with `hash`.
    static func stuffIt5Key(_ password: RawSpan, matching hash: InlineArray<5, UInt8>) -> InlineArray<5, UInt8>? {
        var digest = MD5.hash(password)
        var key = InlineArray<5, UInt8>(repeating: 0)
        // What's returned is a copy.
        defer {
            secureZero(&digest)
            secureZero(&key)
        }
        for index in 0..<5 {
            key[index] = digest[index]
        }
        let check = MD5.hash(key.span.bytes)
        for index in 0..<5 where check[index] != hash[index] {
            return nil
        }
        return key
    }
}

/// A Mac resource fork's map, enough to find one resource: header (data offset, map offset, data length, map length),
/// the map's type list (count − 1, then type, count − 1, reference list offset), references (ID, name offset, attributes
/// and a 3-byte data offset, handle), each resource's data a 4-byte length and its bytes.
enum ResourceFork {
    /// The bytes of resource `type` with `id`, or `nil` if the fork doesn't have it or is damaged.
    static func resource(_ type: UInt32, id: Int16, in fork: RawSpan) -> Range<Int>? {
        guard let header = try? fork.read(Header.self, at: 0), let map = try? fork.read(MapHeader.self, at: header.mapStart),
              header.dataStart <= fork.byteCount else { return nil }
        let typeList = header.mapStart + map.typeListOffset
        guard let typeCountLess1 = try? fork.read(Byte2.self, .bigEndian, at: typeList) else { return nil }
        let typeCount = (Int(typeCountLess1) + 1) & 0xFFFF
        for index in 0..<typeCount {
            guard let entry = try? fork.read(TypeEntry.self, at: typeList + 2 + 8 * index) else { return nil }
            guard entry.type == type else { continue }
            let count = (entry.countLess1 + 1) & 0xFFFF
            let references = typeList + entry.referencesOffset
            for index in 0..<count {
                guard let reference = try? fork.read(Reference.self, at: references + 12 * index) else { return nil }
                guard reference.id == id else { continue }
                let offset = header.dataStart + reference.dataOffset
                guard let length = (try? fork.read(Byte4.self, .bigEndian, at: offset)).map(Int.init),
                      length <= fork.byteCount - offset - 4 else { return nil }
                return (offset + 4)..<(offset + 4 + length)
            }
        }
        return nil
    }

    /// The fork's header.
    @BinaryRecord(.bigEndian)
    struct Header {
        @Field(Byte4.self) var dataStart: Int
        @Field(Byte4.self) var mapStart: Int
        var dataLength: Padding<4>
        var mapLength: Padding<4>
    }

    /// The map's header, through the type list's count.
    @BinaryRecord(.bigEndian)
    struct MapHeader {
        var copy: Padding<16>
        var handle: Padding<4>
        var fileReference: Padding<2>
        var attributes: Padding<2>
        /// From the map's start.
        @Field(Byte2.self) var typeListOffset: Int
        var nameListOffset: Padding<2>
        var typeCount: Padding<2>
    }

    /// A type list entry.
    @BinaryRecord(.bigEndian)
    struct TypeEntry {
        @Field(Byte4.self) var type: UInt32
        @Field(Byte2.self) var countLess1: Int
        /// From the type list's start.
        @Field(Byte2.self) var referencesOffset: Int
    }

    /// A reference list entry.
    @BinaryRecord(.bigEndian)
    struct Reference {
        @Field(Byte2.self) var id: Int16
        var nameOffset: Padding<2>
        @Field(Byte.self) var attributes: UInt8
        /// From the resource data's start.
        @Field(Byte3.self) var dataOffset: Int
        var handle: Padding<4>
    }
}

/// A classic fork's key: the last 16 of its packed bytes.
@BinaryRecord(.bigEndian)
struct ClassicEntryKey {
    @Field(Byte.self, count: 16) var bytes: InlineArray<16, UInt8>
}

/// A StuffIt 5 fork's key: 5 bytes after its method.
@BinaryRecord(.bigEndian)
struct StuffIt5EntryKey {
    @Field(Byte.self, count: 5) var bytes: InlineArray<5, UInt8>
}
