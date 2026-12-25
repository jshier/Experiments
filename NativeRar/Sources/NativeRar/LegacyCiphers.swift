internal import Bytes
internal import BytesCrypto

// RAR's ciphers before AES (unrar's `crypt1.cpp`, `crypt2.cpp`), for files whose unpack version selects them (review
// 10): 13 the RAR 1.3 cipher, 15 RAR 1.5's, 20 and 26 RAR 2.0's. Keys from the password's bytes (unrar converts its
// wide password to the multibyte locale: UTF-8 here), at most 127 of them. Table lookups indexed by secret bytes: not
// constant time (the ciphers are broken anyway; noted, not gated).

/// The cipher a file's data is decrypted with: AES-CBC, or one of the old ones.
enum DataCipher {
    case aes(AES.CBCDecryptor)
    case rar20(RAR20Cipher)
    case rar15(RAR15Cipher)
    case rar13(RAR13Cipher)

    /// 16 for the block ciphers (data is decrypted in whole blocks, the rest carried), 1 for the stream ciphers.
    var blockSize: Int {
        switch self {
        case .aes, .rar20: 16
        case .rar15, .rar13: 1
        }
    }

    /// Decrypts `bytes` in place (whole blocks for the block ciphers), continuing the cipher's state. (The copy it works on is
    /// cleared: `bytes` are a buffer's worth, the copy at most a kilobyte or two.)
    mutating func decrypt(_ bytes: inout MutableRawSpan) {
        switch self {
        case var .aes(decryptor):
            defer { secureZero(&decryptor) }
            decryptor.decrypt(&bytes)
            self = .aes(decryptor)
        case var .rar20(cipher):
            defer { secureZero(&cipher) }
            cipher.decrypt(&bytes)
            self = .rar20(cipher)
        case var .rar15(cipher):
            defer { secureZero(&cipher) }
            cipher.decrypt(&bytes)
            self = .rar15(cipher)
        case var .rar13(cipher):
            defer { secureZero(&cipher) }
            cipher.decrypt(&bytes)
            self = .rar13(cipher)
        }
    }

    /// The password's bytes as the old ciphers take them: UTF-8, at most 127 bytes.
    static func passwordBytes(_ password: String) -> [UInt8] {
        // Appended into room reserved for the most it takes: growing would leave the password in freed buffers.
        var bytes: [UInt8] = []
        bytes.reserveCapacity(127)
        for byte in password.utf8.prefix(127) {
            bytes.append(byte)
        }
        return bytes
    }

    /// A cipher keyed from `password`'s bytes (``passwordBytes(_:)``).
    static func keyed<Cipher>(_ password: SecretBytes, _ make: (RawSpan) -> Cipher) -> Cipher { password.withBytes(make) }
}

/// RAR 1.3's cipher (`SetKey13`, `Decrypt13`): a byte stream.
struct RAR13Cipher {
    var key0: UInt8 = 0, key1: UInt8 = 0, key2: UInt8 = 0

    init(password: RawSpan) {
        for index in 0..<password.byteCount {
            let byte = password.byte(at: index)
            key0 &+= byte
            key1 ^= byte
            key2 &+= byte
            key2 = key2.rotatedLeft(by: 1)
        }
    }

    mutating func decrypt(_ bytes: inout MutableRawSpan) {
        for index in 0..<bytes.byteCount {
            key1 &+= key2
            key0 &+= key1
            let value = bytes.bytes.byte(at: index)
            bytes.storeBytes(of: value &- key0, toByteOffset: index, as: UInt8.self)
        }
    }
}

/// RAR 1.5's cipher (`SetKey15`, `Crypt15`): a byte stream keyed by the password's CRC-32 and table.
struct RAR15Cipher {
    var key: InlineArray<4, UInt16>
    let table = CRC32.byteTable

    init(password: RawSpan) {
        // unrar's `CRC32(0xffffffff, …)`: the register, not inverted at the end.
        let crc = ~CRC32.checksum(password)
        key = [UInt16(truncatingIfNeeded: crc), UInt16(truncatingIfNeeded: crc >> 16), 0, 0]
        for index in 0..<password.byteCount {
            let byte = password.byte(at: index)
            let entry = table[Int(byte)]
            key[2] ^= UInt16(byte) ^ UInt16(truncatingIfNeeded: entry)
            key[3] &+= UInt16(byte) &+ UInt16(truncatingIfNeeded: entry >> 16)
        }
    }

    mutating func decrypt(_ bytes: inout MutableRawSpan) {
        var k0 = key[0], k1 = key[1], k2 = key[2], k3 = key[3]
        for index in 0..<bytes.byteCount {
            k0 &+= 0x1234
            let entry = table[Int((k0 & 0x1FE) >> 1)]
            k1 ^= UInt16(truncatingIfNeeded: entry)
            k2 &-= UInt16(truncatingIfNeeded: entry >> 16)
            k0 ^= k2
            k3 = k3.rotatedRight(by: 1) ^ k1
            k3 = k3.rotatedRight(by: 1)
            k0 ^= k3
            let value = bytes.bytes.byte(at: index)
            bytes.storeBytes(of: value ^ UInt8(truncatingIfNeeded: k0 >> 8), toByteOffset: index, as: UInt8.self)
        }
        key = [k0, k1, k2, k3]
    }
}

/// RAR 2.0's cipher (`SetKey20`, `DecryptBlock20`): 32 rounds on 16-byte blocks through a password-shuffled substitution
/// table, the key updated from each ciphertext block.
struct RAR20Cipher {
    var key: InlineArray<4, UInt32> = [0xD3A3_B879, 0x3F6D_12F7, 0x7515_A235, 0xA4E7_F123]
    var substitution: InlineArray<256, UInt8>
    let table = CRC32.byteTable

    static let initialSubstitution: InlineArray<256, UInt8> = [
        215, 19, 149, 35, 73, 197, 192, 205, 249, 28, 16, 119, 48, 221, 2, 42, 232, 1, 177, 233, 14, 88, 219, 25, 223, 195, 244,
        90, 87, 239, 153, 137, 255, 199, 147, 70, 92, 66, 246, 13, 216, 40, 62, 29, 217, 230, 86, 6, 71, 24, 171, 196, 101, 113,
        218, 123, 93, 91, 163, 178, 202, 67, 44, 235, 107, 250, 75, 234, 49, 167, 125, 211, 83, 114, 157, 144, 32, 193, 143, 36,
        158, 124, 247, 187, 89, 214, 141, 47, 121, 228, 61, 130, 213, 194, 174, 251, 97, 110, 54, 229, 115, 57, 152, 94, 105, 243,
        212, 55, 209, 245, 63, 11, 164, 200, 31, 156, 81, 176, 227, 21, 76, 99, 139, 188, 127, 17, 248, 51, 207, 120, 189, 210, 8,
        226, 41, 72, 183, 203, 135, 165, 166, 60, 98, 7, 122, 38, 155, 170, 69, 172, 252, 238, 39, 134, 59, 128, 236, 27, 240, 80,
        131, 3, 85, 206, 145, 79, 154, 142, 159, 220, 201, 133, 74, 64, 20, 129, 224, 185, 138, 103, 173, 182, 43, 34, 254, 82,
        198, 151, 231, 180, 58, 10, 118, 26, 102, 12, 50, 132, 22, 191, 136, 111, 162, 179, 45, 4, 148, 108, 161, 56, 78, 126, 242,
        222, 15, 175, 146, 23, 33, 241, 181, 190, 77, 225, 0, 46, 169, 186, 68, 95, 237, 65, 53, 208, 253, 168, 9, 18, 100, 52, 116,
        184, 160, 96, 109, 37, 30, 106, 140, 104, 150, 5, 204, 117, 112, 84,
    ]

    init(password: RawSpan) {
        substitution = Self.initialSubstitution
        // unrar reads the byte after the password's last (its terminator, 0) for an odd length.
        let length = password.byteCount
        for j in 0..<256 {
            var i = 0
            while i < length {
                let next = i + 1 < length ? password.byte(at: i + 1) : 0
                var n1 = Int(UInt8(truncatingIfNeeded: table[Int(password.byte(at: i) &- UInt8(truncatingIfNeeded: j))]))
                let n2 = Int(UInt8(truncatingIfNeeded: table[Int(next &+ UInt8(truncatingIfNeeded: j))]))
                var k = 1
                while n1 != n2 {
                    substitution.swapAt(n1, (n1 + i + k) & 0xFF)
                    n1 = (n1 + 1) & 0xFF
                    k += 1
                }
                i += 2
            }
        }
        // The password, zero-padded to whole blocks, encrypted: each block updates the key.
        for start in stride(from: 0, to: length, by: 16) {
            var words = InlineArray<4, UInt32>(repeating: 0)
            for index in 0..<16 where start + index < length {
                words[index >> 2] |= UInt32(password.byte(at: start + index)) << (8 * UInt32(index & 3))
            }
            encryptBlock(words)
        }
    }

    @inline(__always)
    private func substituted(_ value: UInt32) -> UInt32 {
        UInt32(substitution[Int(value & 0xFF)]) | UInt32(substitution[Int((value >> 8) & 0xFF)]) << 8
            | UInt32(substitution[Int((value >> 16) & 0xFF)]) << 16 | UInt32(substitution[Int(value >> 24)]) << 24
    }

    /// Encrypts a block (four little-endian words) and updates the key with the ciphertext (unrar's `EncryptBlock20`).
    private mutating func encryptBlock(_ block: InlineArray<4, UInt32>) {
        var a = block[0] ^ key[0], b = block[1] ^ key[1]
        var c = block[2] ^ key[2], d = block[3] ^ key[3]
        for round in 0..<32 {
            let k = key[round & 3]
            let ta = a ^ substituted((c &+ d.rotatedLeft(by: 11)) ^ k)
            let tb = b ^ substituted((d ^ c.rotatedLeft(by: 17)) &+ k)
            (a, b, c, d) = (c, d, ta, tb)
        }
        updateKeys([c ^ key[0], d ^ key[1], a ^ key[2], b ^ key[3]])
    }

    /// unrar's `UpdKeys20`: each byte of a block (four little-endian words) through the CRC table into the key.
    @inline(__always)
    private mutating func updateKeys(_ block: InlineArray<4, UInt32>) {
        for word in 0..<4 {
            let value = block[word]
            key[0] ^= table[Int(value & 0xFF)]
            key[1] ^= table[Int((value >> 8) & 0xFF)]
            key[2] ^= table[Int((value >> 16) & 0xFF)]
            key[3] ^= table[Int(value >> 24)]
        }
    }

    /// Decrypts whole 16-byte blocks in place.
    mutating func decrypt(_ bytes: inout MutableRawSpan) {
        var start = 0
        while start + 16 <= bytes.byteCount {
            var input = InlineArray<4, UInt32>(repeating: 0)
            for word in 0..<4 {
                for byte in 0..<4 {
                    input[word] |= UInt32(bytes.bytes.byte(at: start + 4 * word + byte)) << (8 * UInt32(byte))
                }
            }
            var a = input[0] ^ key[0], b = input[1] ^ key[1]
            var c = input[2] ^ key[2], d = input[3] ^ key[3]
            for round in stride(from: 31, through: 0, by: -1) {
                let k = key[round & 3]
                let ta = a ^ substituted((c &+ d.rotatedLeft(by: 11)) ^ k)
                let tb = b ^ substituted((d ^ c.rotatedLeft(by: 17)) &+ k)
                (a, b, c, d) = (c, d, ta, tb)
            }
            let words: InlineArray<4, UInt32> = [c ^ key[0], d ^ key[1], a ^ key[2], b ^ key[3]]
            for word in 0..<4 {
                bytes.storeBytes(of: words[word].littleEndian, toByteOffset: start + 4 * word, as: UInt32.self)
            }
            updateKeys(input)
            start += 16
        }
    }
}

/// Encryption for tests that build encrypted archives.
package enum RarTestEncryption {
    /// `bytes` under RAR 1.5's cipher with `password` (a keystream XORed in: encrypting is decrypting).
    package static func rar15(_ bytes: [UInt8], password: String) -> [UInt8] {
        var result = bytes
        var cipher = RAR15Cipher(password: DataCipher.passwordBytes(password).span.bytes)
        do {
            var span = result.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            cipher.decrypt(&raw)
        }
        return result
    }

    /// The password as RAR 2.9–4.x's key derivation takes it: its first 127 UTF-16 units, a surrogate pair cut there
    /// dropped whole (``RAR3Key``'s `passwordUnits`).
    package static func rar3PasswordUnits(_ password: String) -> [UInt16] {
        RAR3Key.passwordUnits(password)
    }

    /// The password as RAR5's key derivation takes it: the UTF-8 of those units.
    package static func rar5PasswordBytes(_ password: String) -> [UInt8] {
        RAR5Key.passwordBytes(password)
    }
}
