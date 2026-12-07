internal import Bytes
internal import BytesCrypto
internal import BytesMacros
internal import Synchronization
#if arch(arm64)
internal import CNative7z
#endif

/// AES-256 decryption in CBC mode, for 7zAES.
///
/// On Apple silicon each round is one `aesd` + `aesimc` pair (`CNative7z`), eight blocks at a time (CBC decryption's
/// blocks are independent: each XORs the previous ciphertext block after). Elsewhere, a table-based inverse cipher in
/// Swift: correct and slow, and not constant-time (it decrypts the user's own archive with the user's password, where a
/// cache-timing observer learns nothing it couldn't read).
///
/// BytesCrypto's `AES` encrypts only (counter mode and GCM never run the inverse cipher): this is the half it lacks,
/// proposed for it in RESULTS.md, with the key schedule shared.
package struct AESDecryptor: Sendable {
    /// The equivalent inverse cipher's round keys: the encryption keys in reverse, the middle ones through
    /// InvMixColumns (what `aesd`/`aesimc` take).
    private var keys: InlineArray<15, SIMD16<UInt8>>
    /// The encryption round keys (the portable path's inverse cipher uses them directly).
    private var encryptionKeys: InlineArray<15, SIMD16<UInt8>>
    private let rounds: Int

    /// A decryptor for `key`: 16, 24, or 32 bytes (7zAES uses 32).
    package init(key: RawSpan) {
        precondition(key.byteCount == 16 || key.byteCount == 24 || key.byteCount == 32, "AES keys are 16, 24, or 32 bytes")
        let wordCount = key.byteCount / 4
        rounds = wordCount + 6
        var words = InlineArray<60, UInt32>(repeating: 0)
        for index in 0..<wordCount {
            words[index] = UInt32(littleEndian: key.load(fromByteOffset: 4 * index, as: UInt32.self))
        }
        var roundConstant: UInt32 = 1
        for index in wordCount..<(4 * (rounds + 1)) {
            var word = words[index - 1]
            if index % wordCount == 0 {
                word = Self.subWord(Self.rotate(word)) ^ roundConstant
                roundConstant = UInt32(Self.double(UInt8(truncatingIfNeeded: roundConstant)))
            } else if wordCount > 6, index % wordCount == 4 {
                word = Self.subWord(word)
            }
            words[index] = words[index - wordCount] ^ word
        }
        var encryption = InlineArray<15, SIMD16<UInt8>>(repeating: .zero)
        for round in 0...rounds {
            encryption[round] = SIMD16<UInt8>(truncatingIfNeeded: SIMD16<UInt32>(
                words[4 * round], words[4 * round] >> 8, words[4 * round] >> 16, words[4 * round] >> 24,
                words[4 * round + 1], words[4 * round + 1] >> 8, words[4 * round + 1] >> 16, words[4 * round + 1] >> 24,
                words[4 * round + 2], words[4 * round + 2] >> 8, words[4 * round + 2] >> 16, words[4 * round + 2] >> 24,
                words[4 * round + 3], words[4 * round + 3] >> 8, words[4 * round + 3] >> 16, words[4 * round + 3] >> 24
            ))
        }
        encryptionKeys = encryption
        var decryption = InlineArray<15, SIMD16<UInt8>>(repeating: .zero)
        decryption[0] = encryption[rounds]
        for index in 1..<rounds {
            decryption[index] = Self.inverseMixColumns(encryption[rounds - index])
        }
        decryption[rounds] = encryption[0]
        keys = decryption
    }

    // MARK: The key schedule's helpers

    /// RotWord: the word's bytes rotated by one (little-endian in memory: right by 8 bits).
    static func rotate(_ word: UInt32) -> UInt32 { word >> 8 | word << 24 }

    /// The S-box on each byte of `word`.
    static func subWord(_ word: UInt32) -> UInt32 {
        UInt32(sBox[Int(word & 0xFF)]) | UInt32(sBox[Int((word >> 8) & 0xFF)]) << 8 | UInt32(sBox[Int((word >> 16) & 0xFF)]) << 16
            | UInt32(sBox[Int(word >> 24)]) << 24
    }

    /// `x × 2` in AES's field.
    @inline(__always)
    static func double(_ x: UInt8) -> UInt8 {
        (x &<< 1) ^ (0x1B & (0 &- (x &>> 7)))
    }

    /// `a × b` in AES's field.
    static func multiply(_ a: UInt8, _ b: UInt8) -> UInt8 {
        var a = a, b = b, product: UInt8 = 0
        while b != 0 {
            if b & 1 != 0 { product ^= a }
            a = double(a)
            b >>= 1
        }
        return product
    }

    /// InvMixColumns on a block: hardware's `aesimc`, or the field arithmetic.
    static func inverseMixColumns(_ block: SIMD16<UInt8>) -> SIMD16<UInt8> {
        #if arch(arm64)
        n7z_aesimc(block)
        #else
        portableInverseMixColumns(block)
        #endif
    }

    static func portableInverseMixColumns(_ block: SIMD16<UInt8>) -> SIMD16<UInt8> {
        var result = SIMD16<UInt8>.zero
        for column in 0..<4 {
            let a0 = block[4 * column], a1 = block[4 * column + 1], a2 = block[4 * column + 2], a3 = block[4 * column + 3]
            result[4 * column] = multiply(a0, 14) ^ multiply(a1, 11) ^ multiply(a2, 13) ^ multiply(a3, 9)
            result[4 * column + 1] = multiply(a0, 9) ^ multiply(a1, 14) ^ multiply(a2, 11) ^ multiply(a3, 13)
            result[4 * column + 2] = multiply(a0, 13) ^ multiply(a1, 9) ^ multiply(a2, 14) ^ multiply(a3, 11)
            result[4 * column + 3] = multiply(a0, 11) ^ multiply(a1, 13) ^ multiply(a2, 9) ^ multiply(a3, 14)
        }
        return result
    }

    // MARK: Decryption

    /// Decrypts one block.
    @inline(__always)
    package func decrypt(_ block: SIMD16<UInt8>) -> SIMD16<UInt8> {
        #if arch(arm64)
        var state = block
        for round in 0..<(rounds - 1) {
            state = n7z_aesd_round(state, keys[round])
        }
        return n7z_aesd(state, keys[rounds - 1]) ^ keys[rounds]
        #else
        return decryptPortably(block)
        #endif
    }

    /// The inverse cipher, by tables: InvShiftRows, InvSubBytes, AddRoundKey, InvMixColumns.
    package func decryptPortably(_ block: SIMD16<UInt8>) -> SIMD16<UInt8> {
        var state = block ^ encryptionKeys[rounds]
        var round = rounds - 1
        while true {
            // InvShiftRows: row r (bytes r, r + 4, r + 8, r + 12) rotated right by r.
            state = SIMD16(
                state[0], state[13], state[10], state[7], state[4], state[1], state[14], state[11],
                state[8], state[5], state[2], state[15], state[12], state[9], state[6], state[3]
            )
            for index in 0..<16 {
                state[index] = Self.inverseSBox[Int(state[index])]
            }
            state ^= encryptionKeys[round]
            if round == 0 { return state }
            state = Self.portableInverseMixColumns(state)
            round -= 1
        }
    }

    /// Decrypts `input` (whole blocks) into `output` in CBC mode, chaining from `iv`, which becomes the last ciphertext
    /// block.
    ///
    /// - Precondition: `input.byteCount` is a multiple of 16, and `output` holds at least that many bytes.
    package func decryptCBC(_ input: RawSpan, into output: inout MutableRawSpan, iv: inout SIMD16<UInt8>) {
        let count = input.byteCount
        precondition(count % 16 == 0 && output.byteCount >= count, "CBC decrypts whole blocks into room for them")
        var previous = iv
        var offset = 0
        #if arch(arm64)
        while count - offset >= 128 {
            let c0 = input.load(fromByteOffset: offset, as: SIMD16<UInt8>.self)
            let c1 = input.load(fromByteOffset: offset + 16, as: SIMD16<UInt8>.self)
            let c2 = input.load(fromByteOffset: offset + 32, as: SIMD16<UInt8>.self)
            let c3 = input.load(fromByteOffset: offset + 48, as: SIMD16<UInt8>.self)
            let c4 = input.load(fromByteOffset: offset + 64, as: SIMD16<UInt8>.self)
            let c5 = input.load(fromByteOffset: offset + 80, as: SIMD16<UInt8>.self)
            let c6 = input.load(fromByteOffset: offset + 96, as: SIMD16<UInt8>.self)
            let c7 = input.load(fromByteOffset: offset + 112, as: SIMD16<UInt8>.self)
            var s0 = c0, s1 = c1, s2 = c2, s3 = c3, s4 = c4, s5 = c5, s6 = c6, s7 = c7
            for round in 0..<(rounds - 1) {
                let key = keys[round]
                s0 = n7z_aesd_round(s0, key); s1 = n7z_aesd_round(s1, key); s2 = n7z_aesd_round(s2, key); s3 = n7z_aesd_round(s3, key)
                s4 = n7z_aesd_round(s4, key); s5 = n7z_aesd_round(s5, key); s6 = n7z_aesd_round(s6, key); s7 = n7z_aesd_round(s7, key)
            }
            let last = keys[rounds - 1], final = keys[rounds]
            output.storeBytes(of: n7z_aesd(s0, last) ^ final ^ previous, toByteOffset: offset, as: SIMD16<UInt8>.self)
            output.storeBytes(of: n7z_aesd(s1, last) ^ final ^ c0, toByteOffset: offset + 16, as: SIMD16<UInt8>.self)
            output.storeBytes(of: n7z_aesd(s2, last) ^ final ^ c1, toByteOffset: offset + 32, as: SIMD16<UInt8>.self)
            output.storeBytes(of: n7z_aesd(s3, last) ^ final ^ c2, toByteOffset: offset + 48, as: SIMD16<UInt8>.self)
            output.storeBytes(of: n7z_aesd(s4, last) ^ final ^ c3, toByteOffset: offset + 64, as: SIMD16<UInt8>.self)
            output.storeBytes(of: n7z_aesd(s5, last) ^ final ^ c4, toByteOffset: offset + 80, as: SIMD16<UInt8>.self)
            output.storeBytes(of: n7z_aesd(s6, last) ^ final ^ c5, toByteOffset: offset + 96, as: SIMD16<UInt8>.self)
            output.storeBytes(of: n7z_aesd(s7, last) ^ final ^ c6, toByteOffset: offset + 112, as: SIMD16<UInt8>.self)
            previous = c7
            offset += 128
        }
        #endif
        while offset < count {
            let block = input.load(fromByteOffset: offset, as: SIMD16<UInt8>.self)
            output.storeBytes(of: decrypt(block) ^ previous, toByteOffset: offset, as: SIMD16<UInt8>.self)
            previous = block
            offset += 16
        }
        iv = previous
    }

    // MARK: Tables

    /// FIPS 197's S-box.
    static let sBox: [UInt8] = [
        0x63, 0x7C, 0x77, 0x7B, 0xF2, 0x6B, 0x6F, 0xC5, 0x30, 0x01, 0x67, 0x2B, 0xFE, 0xD7, 0xAB, 0x76,
        0xCA, 0x82, 0xC9, 0x7D, 0xFA, 0x59, 0x47, 0xF0, 0xAD, 0xD4, 0xA2, 0xAF, 0x9C, 0xA4, 0x72, 0xC0,
        0xB7, 0xFD, 0x93, 0x26, 0x36, 0x3F, 0xF7, 0xCC, 0x34, 0xA5, 0xE5, 0xF1, 0x71, 0xD8, 0x31, 0x15,
        0x04, 0xC7, 0x23, 0xC3, 0x18, 0x96, 0x05, 0x9A, 0x07, 0x12, 0x80, 0xE2, 0xEB, 0x27, 0xB2, 0x75,
        0x09, 0x83, 0x2C, 0x1A, 0x1B, 0x6E, 0x5A, 0xA0, 0x52, 0x3B, 0xD6, 0xB3, 0x29, 0xE3, 0x2F, 0x84,
        0x53, 0xD1, 0x00, 0xED, 0x20, 0xFC, 0xB1, 0x5B, 0x6A, 0xCB, 0xBE, 0x39, 0x4A, 0x4C, 0x58, 0xCF,
        0xD0, 0xEF, 0xAA, 0xFB, 0x43, 0x4D, 0x33, 0x85, 0x45, 0xF9, 0x02, 0x7F, 0x50, 0x3C, 0x9F, 0xA8,
        0x51, 0xA3, 0x40, 0x8F, 0x92, 0x9D, 0x38, 0xF5, 0xBC, 0xB6, 0xDA, 0x21, 0x10, 0xFF, 0xF3, 0xD2,
        0xCD, 0x0C, 0x13, 0xEC, 0x5F, 0x97, 0x44, 0x17, 0xC4, 0xA7, 0x7E, 0x3D, 0x64, 0x5D, 0x19, 0x73,
        0x60, 0x81, 0x4F, 0xDC, 0x22, 0x2A, 0x90, 0x88, 0x46, 0xEE, 0xB8, 0x14, 0xDE, 0x5E, 0x0B, 0xDB,
        0xE0, 0x32, 0x3A, 0x0A, 0x49, 0x06, 0x24, 0x5C, 0xC2, 0xD3, 0xAC, 0x62, 0x91, 0x95, 0xE4, 0x79,
        0xE7, 0xC8, 0x37, 0x6D, 0x8D, 0xD5, 0x4E, 0xA9, 0x6C, 0x56, 0xF4, 0xEA, 0x65, 0x7A, 0xAE, 0x08,
        0xBA, 0x78, 0x25, 0x2E, 0x1C, 0xA6, 0xB4, 0xC6, 0xE8, 0xDD, 0x74, 0x1F, 0x4B, 0xBD, 0x8B, 0x8A,
        0x70, 0x3E, 0xB5, 0x66, 0x48, 0x03, 0xF6, 0x0E, 0x61, 0x35, 0x57, 0xB9, 0x86, 0xC1, 0x1D, 0x9E,
        0xE1, 0xF8, 0x98, 0x11, 0x69, 0xD9, 0x8E, 0x94, 0x9B, 0x1E, 0x87, 0xE9, 0xCE, 0x55, 0x28, 0xDF,
        0x8C, 0xA1, 0x89, 0x0D, 0xBF, 0xE6, 0x42, 0x68, 0x41, 0x99, 0x2D, 0x0F, 0xB0, 0x54, 0xBB, 0x16,
    ]

    /// The S-box's inverse.
    static let inverseSBox: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 256)
        for index in 0..<256 {
            table[Int(sBox[index])] = UInt8(index)
        }
        return table
    }()
}

/// 7zAES's parameters: the key derivation's cycles and salt, and the IV.
package struct AESProperties: Hashable, Sendable {
    package var cyclesPower: Int
    package var salt: [UInt8]
    package var iv: SIMD16<UInt8>

    /// The properties' first byte: the key derivation's cycles, and whether a salt and an IV follow (each then one byte
    /// longer than the second byte's nibble says).
    @BitFields(Byte.self)
    struct Flags {
        @Field(bits: 0...5) var cyclesPower: Int
        @Flag(bit: 6) var hasIV: Bool
        @Flag(bit: 7) var hasSalt: Bool
    }

    /// The second byte, when the first has a salt or an IV: their sizes, less the first byte's flags.
    @BitFields(Byte.self)
    struct Sizes {
        @Field(bits: 4...7) var salt: Int
        @Field(bits: 0...3) var iv: Int
    }

    /// Parses a 7zAES coder's properties.
    package init(_ bytes: RawSpan) throws(SevenZipError) {
        salt = []
        iv = .zero
        cyclesPower = 0
        guard !bytes.isEmpty else { return }
        var reader = AlignedBytesReader(bytes)
        do throws(BytesError) {
            let flags = try reader.read(Flags.self)
            cyclesPower = flags.cyclesPower
            if flags.hasSalt || flags.hasIV {
                let sizes = try reader.read(Sizes.self)
                let saltSize = (flags.hasSalt ? 1 : 0) + sizes.salt
                let ivSize = (flags.hasIV ? 1 : 0) + sizes.iv
                guard reader.remainingByteCount == saltSize + ivSize else { throw BytesError.invalidValue }
                salt = try [UInt8](copying: reader.read(byteCount: saltSize))
                let ivBytes = try reader.read(byteCount: ivSize)
                for index in 0..<ivSize {
                    iv[index] = ivBytes.load(fromByteOffset: index, as: UInt8.self)
                }
            }
            try reader.expectEnd()
        } catch {
            throw .unsupportedFeature("7zAES properties")
        }
        guard cyclesPower <= 24 || cyclesPower == 0x3F else { throw .unsupportedFeature("7zAES with 2^\(cyclesPower) key rounds") }
    }

    /// 7-Zip's key: SHA-256 over 2^`cyclesPower` copies of the salt, the password (UTF-16LE), and a 64-bit counter
    /// (little-endian), all in one hash; or, with power 63, the salt and password themselves, zero-padded.
    func key(password: [UInt8]) -> [UInt8] {
        if cyclesPower == 0x3F {
            var key = Array(salt.prefix(32))
            key.append(contentsOf: password.prefix(32 - key.count))
            key.append(contentsOf: repeatElement(0, count: 32 - key.count))
            return key
        }
        let unitSize = salt.count + password.count + 8
        // Many units hashed per update (7-Zip unrolls 64): the counter's low 32 bits set in each.
        let unroll = 1 << min(cyclesPower, 6)
        var units = [UInt8](repeating: 0, count: unitSize * unroll)
        for copy in 0..<unroll {
            let base = copy * unitSize
            for index in 0..<salt.count {
                units[base + index] = salt[index]
            }
            for index in 0..<password.count {
                units[base + salt.count + index] = password[index]
            }
        }
        var hash = SHA256()
        let rounds = 1 << cyclesPower
        var round = 0
        while round < rounds {
            for copy in 0..<unroll {
                let counter = UInt32(truncatingIfNeeded: round + copy)
                let base = copy * unitSize + salt.count + password.count
                units[base] = UInt8(truncatingIfNeeded: counter)
                units[base + 1] = UInt8(truncatingIfNeeded: counter >> 8)
                units[base + 2] = UInt8(truncatingIfNeeded: counter >> 16)
                units[base + 3] = UInt8(truncatingIfNeeded: counter >> 24)
            }
            hash.update(units.span.bytes)
            round += unroll
        }
        let digest = hash.finalize()
        var key = [UInt8](repeating: 0, count: 32)
        for index in 0..<32 {
            key[index] = digest[index]
        }
        return key
    }

    /// A password as 7-Zip hashes it: UTF-16LE.
    static func passwordBytes(_ password: String) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(password.utf16.count * 2)
        for unit in password.utf16 {
            bytes.append(UInt8(truncatingIfNeeded: unit))
            bytes.append(UInt8(truncatingIfNeeded: unit >> 8))
        }
        return bytes
    }
}

/// Keys derived for an archive's password, by salt and rounds: 7zAES's derivation is slow by design (2^19 SHA-256
/// rounds by default), and an archive's folders usually share one salt, so it runs once.
final class KeyCache: Sendable {
    private let keys = Mutex<[AESProperties.KeyID: [UInt8]]>([:])

    func key(for properties: AESProperties, password: [UInt8]) -> [UInt8] {
        let id = AESProperties.KeyID(cyclesPower: properties.cyclesPower, salt: properties.salt, password: password)
        if let key = keys.withLock({ $0[id] }) { return key }
        let key = properties.key(password: password)
        keys.withLock { $0[id] = key }
        return key
    }
}

extension AESProperties {
    struct KeyID: Hashable, Sendable {
        var cyclesPower: Int
        var salt: [UInt8]
        var password: [UInt8]
    }
}

/// The 7zAES coder: AES-256-CBC over its input, a key derived from the password.
final class AESStream: ByteStream {
    let input = StreamInput()
    private var decryptor: AESDecryptor?
    private var iv = SIMD16<UInt8>.zero
    private var remaining = 0
    /// A block decrypted for an output with less than a block's room: its bytes not yet handed on.
    private var pending = SIMD16<UInt8>.zero
    private var pendingCount = 0
    /// The properties the decryptor was made for, and their IV.
    private var properties: [UInt8] = []
    private var initialIV = SIMD16<UInt8>.zero

    func reset(key: [UInt8], iv: SIMD16<UInt8>, size: Int, properties: ArraySlice<UInt8>) {
        decryptor = AESDecryptor(key: key.span.bytes)
        self.properties = Array(properties)
        initialIV = iv
        restart(size: size)
    }

    /// Starts again with the key and IV it has, if `properties` are the ones they came from (a folder like the last).
    func restart(properties: ArraySlice<UInt8>, size: Int) -> Bool {
        guard decryptor != nil, properties.elementsEqual(self.properties) else { return false }
        restart(size: size)
        return true
    }

    private func restart(size: Int) {
        iv = initialIV
        remaining = size
        pendingCount = 0
    }

    func read(into output: inout OutputRawSpan) throws(SevenZipError) -> Bool {
        guard remaining > 0 else { return false }
        guard output.freeCapacity > 0 else { return true }
        guard let decryptor else { return false }
        if pendingCount > 0 {
            let count = min(pendingCount, output.freeCapacity, remaining)
            for index in 0..<count {
                output.append(pending[16 - pendingCount + index])
            }
            pendingCount -= count
            remaining -= count
            return true
        }
        if input.availableCount < 16 {
            _ = try input.fill()
            guard input.availableCount >= 16 else { throw .decoding(.insufficientData, "") }
        }
        if output.freeCapacity < 16 || remaining < 16 {
            // One block into `pending`, handed on in parts.
            let block = try input.consume { span throws(SevenZipError) -> (consumed: Int, result: SIMD16<UInt8>) in
                (16, span.load(fromByteOffset: 0, as: SIMD16<UInt8>.self))
            }
            pending = decryptor.decrypt(block) ^ iv
            iv = block
            pendingCount = 16
            return try read(into: &output)
        }
        let limit = min(output.freeCapacity, remaining) & ~15
        var chain = iv
        let decrypted = try input.consume { span throws(SevenZipError) -> (consumed: Int, result: Int) in
            let count = min(span.byteCount & ~15, limit)
            output.withFreeCapacity(byteCount: count) { space, written in
                decryptor.decryptCBC(span.extracting(0..<count), into: &space, iv: &chain)
                written = count
            }
            return (count, count)
        }
        iv = chain
        remaining -= decrypted
        return true
    }
}
