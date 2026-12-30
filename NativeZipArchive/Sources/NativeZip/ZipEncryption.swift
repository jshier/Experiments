internal import Bytes
internal import BytesCrypto

// Zip encryption: the traditional PKWARE stream cipher ("ZipCrypto", APPNOTE 6.1) and WinZip's AES
// (AE-1/AE-2: PBKDF2-HMAC-SHA1 keys, AES in counter mode with a little-endian counter, HMAC-SHA1 over the
// ciphertext). Both decrypt in pieces, into the decoder's own buffers: nothing is allocated per entry, and no
// payload is held whole in memory. The primitives are `BytesCrypto`'s, in Swift (AES and SHA-1 with ARM's
// instructions through its small C module).

/// How an entry is encrypted.
public enum ZipEncryption: Sendable, Hashable {
    /// The traditional PKWARE cipher. Weak, but what `zip -e` and most tools write.
    case traditional
    /// WinZip AES with a 128-, 192-, or 256-bit key. `authenticatesCRC` is AE-1, which also records the
    /// contents' CRC-32; AE-2 records 0 there and relies on the HMAC alone.
    case aes(bits: Int, authenticatesCRC: Bool)
    /// PKWARE's strong encryption or an unknown scheme, which can't be read.
    case unsupported
}

/// The traditional cipher's three keys.
struct TraditionalCipher {
    private var key0: UInt32 = 0x1234_5678
    private var key1: UInt32 = 0x2345_6789
    private var key2: UInt32 = 0x3456_7890

    /// The length of the encryption header before the data.
    static var headerSize: Int { 12 }

    /// What the decrypted header's last byte must be for `entry`: the CRC-32's high byte, or with a data descriptor (the
    /// CRC wasn't known when the header was made) the MS-DOS time's.
    static func checkByte(for entry: ZipEntry) -> UInt8 {
        entry.flags[ZipFlags.dataDescriptor] ? UInt8(truncatingIfNeeded: entry.dosTime >> 8) : UInt8(truncatingIfNeeded: entry.crc32 >> 24)
    }

    init(password: RawSpan) {
        for offset in 0..<password.byteCount {
            update(password.byte(at: offset))
        }
    }

    /// The key schedule: `crc32(key, byte)` is one step of CRC-32's register (polynomial 0xEDB88320, no
    /// complements), one `crc32b` on ARM64 (`CRC32.updateRegister`).
    @inline(__always)
    private mutating func update(_ byte: UInt8) {
        key0 = CRC32.updateRegister(key0, byte: byte)
        key1 = (key1 &+ (key0 & 0xFF)) &* 134_775_813 &+ 1
        key2 = CRC32.updateRegister(key2, byte: UInt8(truncatingIfNeeded: key1 >> 24))
    }

    @inline(__always)
    private mutating func decrypt(_ byte: UInt8) -> UInt8 {
        let temp = (key2 & 0xFFFF) | 2
        let plain = byte ^ UInt8(truncatingIfNeeded: (temp &* (temp ^ 1)) >> 8)
        update(plain)
        return plain
    }

    /// Decrypts the 12-byte header and returns its last byte, which must match the entry's check byte.
    ///
    /// - Parameter header: The first 12 bytes of the payload.
    /// - Returns: The decrypted check byte.
    mutating func checkByte(_ header: RawSpan) -> UInt8 {
        var last: UInt8 = 0
        for offset in 0..<header.byteCount {
            last = decrypt(header.byte(at: offset))
        }
        return last
    }

    /// Decrypts `input` into the start of `output`, which holds at least as many bytes. The cipher's state
    /// carries over, so a payload can be decrypted in pieces.
    mutating func decrypt(_ input: RawSpan, into output: inout MutableRawSpan) {
        precondition(output.byteCount >= input.byteCount)
        for offset in 0..<input.byteCount {
            output.storeBytes(of: decrypt(input.byte(at: offset)), toByteOffset: offset, as: UInt8.self)
        }
    }
}

/// WinZip AES for one payload: salt, a 2-byte password verifier, the ciphertext, and a 10-byte authentication code.
enum WinZipAES {
    enum Failure: Error {
        case badPassword, authenticationFailed, truncated
    }

    static func saltSize(bits: Int) -> Int { bits / 16 }
    static var verifierSize: Int { 2 }
    static var macSize: Int { 10 }
    /// PBKDF2's, for every key size.
    static var iterationCount: Int { 1000 }

    /// The PBKDF2-HMAC-SHA1 output (1,000 iterations): the encryption key, the authentication key, then the
    /// 2-byte password verifier, at most 66 bytes (for 256-bit keys).
    static func deriveKeys(salt: RawSpan, bits: Int, password: RawSpan) -> InlineArray<66, UInt8> {
        var derived = InlineArray<66, UInt8>(repeating: 0)
        var bytes = derived.mutableBytes
        var used = bytes._mutatingExtracting(0..<(2 * (bits / 8) + verifierSize))
        PBKDF2.deriveKey(SHA1.self, password: password, salt: salt, iterations: iterationCount, into: &used)
        // (Beside a thousand iterations, clearing the stack they used costs nothing.)
        eraseDeadStack()
        return derived
    }

    /// Whether `password` matches the payload's verifier, without decrypting.
    static func verify(_ payload: RawSpan, bits: Int, password: RawSpan) -> Bool {
        let saltSize = saltSize(bits: bits)
        guard payload.byteCount >= saltSize + verifierSize else { return false }
        // The verifier follows the two keys, within one of PBKDF2's blocks for every key size: only that block is derived,
        // not the keys before it. (In a frame of its own, cleared with the stack below it.)
        let (index, offset) = (2 * (bits / 8)).quotientAndRemainder(dividingBy: SHA1.digestByteCount)
        return erasingDeadStack {
            var chain = PBKDF2.Chain<SHA1>(password: password, salt: payload.extracting(0..<saltSize), blockIndex: UInt32(index + 1))
            defer { chain.wipe() }
            chain.iterate(iterationCount - 1)
            var block = InlineArray<20, UInt8>(repeating: 0)
            defer { secureZero(&block) }
            var bytes = block.mutableBytes
            chain.value(into: &bytes)
            return constantTimeEquals(block.span.bytes.extracting(offset..<(offset + verifierSize)),
                                      payload.extracting(saltSize..<(saltSize + verifierSize)))
        }
    }

    /// Checks the password and the whole payload's authentication code, and returns a decryptor for the
    /// ciphertext, which is `payload[ciphertextRange]`.
    ///
    /// The HMAC covers the ciphertext and is checked first, over the whole payload, before anything is decrypted:
    /// a corrupt or altered entry fails here, never reaching the decompressor. That reads the ciphertext twice (it's
    /// mapped, and HMAC-SHA1 with SHA instructions runs at about 3 GB/s) instead of decrypting it all into memory.
    ///
    /// - Parameters:
    ///   - payloadSize: The payload's size.
    ///   - head: Its first bytes: the salt and the verifier, at least, unless it's shorter.
    ///   - tail: Its last ``macSize`` bytes, unless it's shorter: the authentication code.
    ///   - authenticate: Runs the authentication over the payload's bytes in a range (wherever they are).
    /// - Throws: ``Failure/badPassword`` if the verifier doesn't match; ``Failure/authenticationFailed`` if the HMAC
    ///   doesn't; ``Failure/truncated`` if the payload is too short for its header and code.
    @inline(__always)
    static func open(
        payloadSize: Int, head: RawSpan, tail: RawSpan, bits: Int, password: RawSpan, authenticate: (Range<Int>, inout HMAC<SHA1>) -> Void
    ) throws(Failure) -> (cipher: AES, counter: AES.Counter, ciphertext: Range<Int>) {
        let saltSize = saltSize(bits: bits)
        let keyBytes = bits / 8
        guard payloadSize >= saltSize + verifierSize + macSize else { throw .truncated }
        let start = saltSize + verifierSize
        let ciphertext = start..<(payloadSize - macSize)

        var derived = deriveKeys(salt: head.extracting(0..<saltSize), bits: bits, password: password)
        defer { secureZero(&derived) }
        let keys = derived.span.bytes
        guard constantTimeEquals(keys.extracting((2 * keyBytes)..<(2 * keyBytes + verifierSize)), head.extracting(saltSize..<start)) else {
            throw .badPassword
        }
        var mac = HMAC<SHA1>(key: keys.extracting(keyBytes..<(2 * keyBytes)))
        defer { mac.wipe() }
        authenticate(ciphertext, &mac)
        var digest = InlineArray<20, UInt8>(repeating: 0)
        var bytes = digest.mutableBytes
        mac.finalize(into: &bytes)
        guard constantTimeEquals(digest.span.bytes.extracting(0..<macSize), tail) else {
            throw .authenticationFailed
        }
        return (AES(key: keys.extracting(0..<keyBytes)), AES.Counter(littleEndianFrom: 1), ciphertext)
    }
}

/// An entry's decryption in progress: the cipher, and how much of the ciphertext it has decrypted.
struct PayloadDecryptor {
    enum Cipher {
        case traditional(TraditionalCipher)
        case aes(AES, AES.Counter)
    }

    var cipher: Cipher
    /// The ciphertext's place in the payload.
    let ciphertext: Range<Int>
    /// Where in the payload the next piece starts.
    var position: Int

    /// Whether all the ciphertext has been decrypted.
    var isFinished: Bool { position == ciphertext.upperBound }

    /// Clears the keys (this copy's), once the entry is done with.
    mutating func wipe() { secureZero(&cipher) }

    /// Decrypts the next piece of the payload's ciphertext into the start of `output`, as much as fits.
    ///
    /// - Returns: The number of bytes decrypted.
    mutating func decryptNext(from payload: RawSpan, into output: inout MutableRawSpan) -> Int {
        let count = min(output.byteCount, ciphertext.upperBound - position)
        decrypt(payload.extracting(position..<(position + count)), into: &output)
        return count
    }

    /// ``decryptNext(from:into:)`` from a payload that parts of a split archive cut: a piece the cut goes through is joined
    /// in `scratch`.
    mutating func decryptNext(from payload: CutPayload, into output: inout MutableRawSpan, scratch: inout RawStorage?) -> Int {
        let count = min(output.byteCount, ciphertext.upperBound - position)
        payload.withBytes(position..<(position + count), scratch: &scratch) { decrypt($0, into: &output) }
        return count
    }

    /// Decrypts `piece`, the ciphertext's next bytes, into the start of `output`.
    @inline(__always)
    private mutating func decrypt(_ piece: RawSpan, into output: inout MutableRawSpan) {
        switch cipher {
        // The copies worked on are cleared: `piece` is a buffer's worth, they at most 250 bytes.
        case var .traditional(traditional):
            defer { secureZero(&traditional) }
            traditional.decrypt(piece, into: &output)
            cipher = .traditional(traditional)
        case var .aes(aes, counter):
            defer { secureZero(&aes) }
            aes.counterMode(piece, into: &output, counter: &counter)
            cipher = .aes(aes, counter)
        }
        position += piece.byteCount
    }
}

extension SecretBytes {
    /// A password's UTF-8, as both encryptions take it.
    convenience init(utf8Of password: String) {
        // One allocation, of the UTF-8's size: nothing is left behind by growing.
        var bytes = Array(password.utf8)
        self.init(clearing: &bytes)
    }
}
