internal import Bytes
internal import BytesCrypto
internal import BytesMacros

// 7zAES: AES-256-CBC (BytesCrypto's `AES.CBCDecryptor`: `aesd`/`aesimc` on Apple silicon, the constant-time bitsliced
// inverse cipher elsewhere) with 7-Zip's SHA-256 key derivation.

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
                    iv[index] = ivBytes.byte(at: index)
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
    func key(password: RawSpan) -> [UInt8] {
        if cyclesPower == 0x3F {
            var key: [UInt8] = []
            // Reserved whole: growing would leave the password in a freed buffer.
            key.reserveCapacity(32)
            key.append(contentsOf: salt.prefix(32))
            key.append(copying: password.extracting(first: 32 - key.count))
            key.append(contentsOf: repeatElement(0, count: 32 - key.count))
            return key
        }
        let unitSize = salt.count + password.byteCount + 8
        // Many units hashed per update (7-Zip unrolls 64): the counter's low 32 bits set in each.
        let unroll = 1 << min(cyclesPower, 6)
        var units = [UInt8](repeating: 0, count: unitSize * unroll)
        for copy in 0..<unroll {
            let base = copy * unitSize
            for index in 0..<salt.count {
                units[base + index] = salt[index]
            }
            for index in 0..<password.byteCount {
                units[base + salt.count + index] = password.byte(at: index)
            }
        }
        var hash = SHA256()
        // Up to 64 copies of the password, and the state that hashed them.
        defer {
            secureZero(&units)
            secureZero(&hash)
        }
        let rounds = 1 << cyclesPower
        var round = 0
        while round < rounds {
            for copy in 0..<unroll {
                let counter = UInt32(truncatingIfNeeded: round + copy)
                let base = copy * unitSize + salt.count + password.byteCount
                units[base] = UInt8(truncatingIfNeeded: counter)
                units[base + 1] = UInt8(truncatingIfNeeded: counter >> 8)
                units[base + 2] = UInt8(truncatingIfNeeded: counter >> 16)
                units[base + 3] = UInt8(truncatingIfNeeded: counter >> 24)
            }
            hash.update(units.span.bytes)
            round += unroll
        }
        var digest = hash.finalize()
        defer { secureZero(&digest) }
        var key = [UInt8](repeating: 0, count: 32)
        for index in 0..<32 {
            key[index] = digest[index]
        }
        return key
    }

    /// A password as 7-Zip hashes it: UTF-16LE. Cleared when its last owner goes.
    static func passwordBytes(_ password: String) -> SecretBytes {
        var bytes = PasswordEncoding.utf16LittleEndian(password)
        return SecretBytes(clearing: &bytes)
    }
}

/// Keys derived for an archive's password, by salt and rounds: 7zAES's derivation is slow by design (2^19 SHA-256
/// rounds by default), and an archive's folders usually share one salt, so it runs once, however many workers need it
/// at once (BytesCrypto's `KeyDerivationCache`; the keys it keeps cleared when they go). The password is part of the
/// ID: an extraction given its own password shares the archive's cache.
final class KeyCache: Sendable {
    private let cache = KeyDerivationCache<AESProperties.KeyID, [UInt8]> { secureZero(&$0) }

    /// How many keys were derived (for tests).
    var derivations: Int { cache.derivationCount }

    func key(for properties: AESProperties, password: SecretBytes) -> [UInt8] {
        let id = AESProperties.KeyID(cyclesPower: properties.cyclesPower, salt: properties.salt, password: password)
        // (A derivation takes milliseconds: clearing the stack it used costs nothing beside it.)
        return cache.keys(for: id) { erasingDeadStack { password.withBytes { properties.key(password: $0) } } }
    }
}

extension AESProperties {
    struct KeyID: Equatable, Sendable {
        var cyclesPower: Int
        var salt: [UInt8]
        /// The archive's, or the extraction's it came with: shared, not a copy.
        var password: SecretBytes
    }
}

/// The 7zAES coder: AES-256-CBC over its input, a key derived from the password.
package final class AESStream: ByteStream {
    package let input = StreamInput()
    /// Told of every read that decrypts: ``FolderStream/fill(_:)`` clears the stack after them.
    private let residue: KeyResidue
    /// The keys and the chaining value.
    private var decryptor: AES.CBCDecryptor?
    private var remaining = 0
    /// A block decrypted for an output with less than a block's room: its bytes not yet handed on.
    private var pending = InlineArray<16, UInt8>(repeating: 0)
    private var pendingCount = 0
    /// The properties the decryptor was made for, and their IV.
    private var properties: [UInt8] = []
    private var initialIV = SIMD16<UInt8>.zero

    package init(residue: KeyResidue) { self.residue = residue }

    deinit {
        decryptor?.wipe()
        secureZero(&pending)
    }

    package func reset(key: [UInt8], iv: SIMD16<UInt8>, size: Int, properties: ArraySlice<UInt8>) {
        secureZero(&decryptor)
        erasingDeadStack { decryptor = AES.CBCDecryptor(key: key.span.bytes, iv: iv) }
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

    /// Goes on as after the ciphertext block `block`: a start in the middle of a stream, after a reset or restart.
    func chain(from block: SIMD16<UInt8>) {
        decryptor?.reset(iv: block)
    }

    private func restart(size: Int) {
        decryptor?.reset(iv: initialIV)
        remaining = size
        pendingCount = 0
    }

    package func read(into output: inout OutputRawSpan) throws(SevenZipError) -> Bool {
        guard remaining > 0 else { return false }
        guard output.freeCapacity > 0 else { return true }
        guard decryptor != nil else { return false }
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
        residue.isThere = true
        if output.freeCapacity < 16 || remaining < 16 {
            // One block into `pending`, handed on in parts.
            var block = try input.consume { span throws(SevenZipError) -> (consumed: Int, result: InlineArray<16, UInt8>) in
                (16, InlineArray { span.byte(at: $0) })
            }
            do {
                var span = block.mutableSpan
                var bytes = MutableRawSpan(mutating: &span)
                decryptor!.decrypt(&bytes)
            }
            pending = block
            pendingCount = 16
            return try read(into: &output)
        }
        let limit = min(output.freeCapacity, remaining) & ~15
        let decrypted = try input.consume { span throws(SevenZipError) -> (consumed: Int, result: Int) in
            let count = min(span.byteCount & ~15, limit)
            output.withFreeCapacity(byteCount: count) { space, written in
                // (In place: a copy of the keys would have to be cleared after each read.)
                decryptor!.decrypt(span.extracting(0..<count), into: &space)
                written = count
            }
            return (count, count)
        }
        remaining -= decrypted
        return true
    }
}
