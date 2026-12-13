internal import Bytes
internal import BytesCrypto
internal import Disk
internal import Dispatch
internal import Synchronization

// Encryption, as unrar does it (`crypt.cpp`, `crypt3.cpp`, `crypt5.cpp`):
//
// - Which cipher: RAR5's files AES-256-CBC; RAR 1.5–4.x's by the file's unpack version (review 10): 13 the RAR 1.3
//   cipher, 15 RAR 1.5's, 20 and 26 RAR 2.0's, every other AES-128-CBC (RAR 1.4's files: 1.3's). The old
//   ciphers: `LegacyCiphers.swift`.
// - RAR 2.9–4.x: key and IV from 2^18 rounds of SHA-1 over the UTF-16LE password, the 8-byte salt when there is one,
//   and a 3-byte round counter (``RAR3Key``). Encrypted headers (`MHD_PASSWORD`): an 8-byte salt
//   before each block, then the block padded to 16 bytes (``HeaderCrypt``).
// - RAR5: PBKDF2-HMAC-SHA256 over the UTF-8 password and the 16-byte salt, 2^`roundsLog2` iterations; 16 and 32 more
//   give the hash key (checksums MAC'd with HMAC-SHA256 when `macsChecksums`) and the password check (folded to 8
//   bytes). A file's data: AES-256-CBC with its own IV. Encrypted headers: an IV before each, then the header padded to 16 bytes.
// - Passwords: WinRAR's model for every method: at most 127 UTF-16 units (`MAXPASSWORD` less its terminator; the
//   legacy ciphers: 127 UTF-8 bytes), RAR5's then as UTF-8. An empty password is no password, as in unrar.
// - Keys are derived once per salt (and iteration count) for an archive's password: ``KeyCache``.
//
// A file's packed data is decrypted as the reader passes it (`DataReader`): CBC continues across the file's parts
// (volumes), carrying up to 15 bytes between them (parts aren't multiples of 16 bytes); the padding after the data is
// dropped (stored files are cut at their size, a decoder stops at its file's end).

/// RAR5's encryption parameters: a file's encryption record (`FHEXTRA_CRYPT`) or the archive encryption header. RAR
/// 1.5–4.x files use `salt`'s first 8 bytes (`hasSalt`) and nothing else.
struct EncryptionParameters: Sendable {
    /// unrar's `CRYPT5_KDF_LG2_COUNT_MAX`: the most PBKDF2 iterations (as a power of 2) it accepts.
    static let maximumRoundsLog2: UInt8 = 24

    /// The encryption version: 0 (AES-256) is the only one defined.
    var version: UInt64
    /// PBKDF2's iteration count, as a power of 2.
    var roundsLog2: UInt8
    /// The archive encryption header's (no IV here: each header has its own).
    var isHeader: Bool
    /// Whether the version and iteration count are ones unrar accepts: if not, nothing can decrypt it.
    var isKnown = true
    var salt = InlineArray<16, UInt8>(repeating: 0)
    /// RAR 1.5–4.x: whether the file has a salt (`LHD_SALT`), its 8 bytes first in ``salt``.
    var hasSalt = false
    /// The data's IV (a file's record; zeros in the archive encryption header's).
    var initializationVector = InlineArray<16, UInt8>(repeating: 0)
    /// The password check value, when present and its checksum matches.
    var passwordCheck: InlineArray<8, UInt8>?
    /// Whether the data's CRC-32 and BLAKE2sp are HMAC-SHA256'd with the hash key (`FHEXTRA_CRYPT_HASHMAC`).
    var macsChecksums = false

    /// Whether a password's check value (PBKDF2's third output folded to 8 bytes) is the archive's: `true` when there's
    /// none to compare with (the password is then found right or wrong by the data's checksum). Constant time: the value
    /// comes from the password.
    func accepts(passwordCheck derived: InlineArray<8, UInt8>) -> Bool {
        guard let passwordCheck else { return true }
        return constantTimeEquals(derived.span.bytes, passwordCheck.span.bytes)
    }
}

/// The cipher a RAR 1.5–4.x file's unpack version selects (review 10).
enum RAR4Cipher: Equatable {
    case rar13
    case rar15
    case rar20
    case aes

    init(unpackVersion: Int) {
        switch unpackVersion {
        case 13: self = .rar13
        case 15: self = .rar15
        case 20, 26: self = .rar20
        default: self = .aes
        }
    }
}

/// A password's keys for one salt: the AES key schedule (as a CBC decryptor whose IV each file resets), and RAR 2.9–4.x's
/// IV or RAR5's hash key and password check.
struct DerivedKeys: Sendable {
    var decryptor: AES.CBCDecryptor
    /// RAR 2.9–4.x: the IV the key derivation gives (every file with this salt starts from it).
    var initializationVector = SIMD16<UInt8>()
    /// RAR5: the key checksums are MAC'd with.
    var hashKey: Digest32?
    /// RAR5: the password check value.
    var passwordCheck = InlineArray<8, UInt8>(repeating: 0)
}

/// An archive's derived keys, by salt (and RAR5's iteration count): the key derivation runs once per salt, however
/// many files share it (RAR 5 archives usually have one salt; RAR 4 ones one per file, or none).
///
/// Each key is derived once: the first caller derives it while later callers for the same salt wait for it (workers
/// starting together would otherwise each derive it: 8 workers took 4.66 s of CPU for one RAR5 key, one 0.53 s);
/// different salts derive in parallel. At most ``capacity`` keys are kept, the oldest dropped (unrar keeps 4).
final class KeyCache: Sendable {
    /// What a key is derived from, besides the password: the salt (16 bytes for RAR5, 8 or none for RAR 2.9–4.x) and
    /// the scheme (RAR5's iteration count, or -1 for RAR 2.9–4.x, -2 for no salt). Fixed size: a lookup allocates
    /// nothing.
    private struct Key: Equatable {
        var low: UInt64
        var high: UInt64
        var scheme: Int

        init(_ salt: InlineArray<16, UInt8>, count: Int, scheme: Int) {
            var low: UInt64 = 0, high: UInt64 = 0
            for index in 0..<count {
                if index < 8 {
                    low |= UInt64(salt[index]) << (8 * index)
                } else {
                    high |= UInt64(salt[index]) << (8 * (index - 8))
                }
            }
            self.low = low
            self.high = high
            self.scheme = scheme
        }
    }

    /// A key being derived: callers for it wait on `group`, then read `keys`.
    private final class Pending: Sendable {
        let group = DispatchGroup()
        let keys = Mutex<DerivedKeys?>(nil)
    }

    private enum Entry {
        case ready(DerivedKeys)
        case pending(Pending)
    }

    /// The most keys kept.
    static let capacity = 8

    private let entries = Mutex<[(key: Key, entry: Entry)]>([])
    /// How many keys were derived (for tests).
    let derivations = Atomic<Int>(0)

    /// The kept keys' MAC keys, check values, and IVs cleared in place (the AES schedules inside `CBCDecryptor`s can't be
    /// reached from here: they, and copies of them, aren't).
    deinit {
        entries.withLock { entries in
            for index in entries.indices {
                guard case var .ready(keys) = entries[index].entry else { continue }
                wipeValue(&keys.hashKey)
                wipeValue(&keys.passwordCheck)
                wipeValue(&keys.initializationVector)
                entries[index].entry = .ready(keys)
            }
        }
    }

    /// RAR5's keys for `parameters`, derived on the first call for their salt and iteration count.
    func rar5(password: String, _ parameters: EncryptionParameters) -> DerivedKeys {
        keys(for: Key(parameters.salt, count: 16, scheme: Int(parameters.roundsLog2))) {
            RAR5Key.derive(password: password, salt: parameters.salt, roundsLog2: parameters.roundsLog2)
        }
    }

    /// RAR 2.9–4.x's keys for `parameters`' salt (or none), derived on the first call for it.
    func rar3(password: String, _ parameters: EncryptionParameters) -> DerivedKeys {
        keys(for: Key(parameters.salt, count: parameters.hasSalt ? 8 : 0, scheme: parameters.hasSalt ? -1 : -2)) {
            RAR3Key.derive(password: password, salt: parameters.hasSalt ? (0..<8).map { parameters.salt[$0] } : [])
        }
    }

    /// The keys for `key`: found, waited for (another caller is deriving them), or derived by `derive` here.
    private func keys(for key: Key, derive: () -> DerivedKeys) -> DerivedKeys {
        enum Found {
            case ready(DerivedKeys)
            case wait(Pending)
            case derive(Pending)
        }
        let found = entries.withLock { entries -> Found in
            if let index = entries.firstIndex(where: { $0.key == key }) {
                switch entries[index].entry {
                case let .ready(keys): return .ready(keys)
                case let .pending(pending): return .wait(pending)
                }
            }
            let pending = Pending()
            pending.group.enter()
            if entries.count == Self.capacity, let oldest = entries.firstIndex(where: { if case .ready = $0.entry { true } else { false } }) {
                entries.remove(at: oldest)
            }
            entries.append((key, .pending(pending)))
            return .derive(pending)
        }
        switch found {
        case let .ready(keys):
            return keys
        case let .wait(pending):
            // Another worker derives it (tens of milliseconds); this one would only repeat the work.
            pending.group.wait()
            return pending.keys.withLock { $0! }
        case let .derive(pending):
            let derived = derive()
            derivations.add(1, ordering: .relaxed)
            pending.keys.withLock { $0 = derived }
            entries.withLock { entries in
                if let index = entries.firstIndex(where: { $0.key == key }) { entries[index].entry = .ready(derived) }
            }
            pending.group.leave()
            return derived
        }
    }
}

/// RAR 2.9–4.x's key derivation (unrar's `CryptData::SetKey30`).
enum RAR3Key {
    /// SHA-1 rounds: each hashes the password (and salt), then a 3-byte little-endian round counter.
    static let rounds = 0x40000
    /// An IV byte is taken every this many rounds.
    static let ivInterval = rounds / 16

    /// The password as hashed: UTF-16LE, at most 127 units, characters past the BMP as surrogate pairs (WinRAR's and
    /// 7-Zip's reading; unrar on Unix, whose `wchar_t` is 32 bits, keeps one truncated unit and counts 127 characters: a
    /// documented difference, with no fallback tried: it matters only for passwords with characters past the BMP).
    static func passwordBytes(_ password: String) -> [UInt8] {
        PasswordEncoding.utf16LittleEndian(password, maximumUnitCount: 127)
    }

    /// The password's first 127 UTF-16 units (WinRAR's `MAXPASSWORD` less its terminator, counted in its `wchar_t`), a
    /// surrogate pair cut at the end dropped whole.
    static func passwordUnits(_ password: String) -> [UInt16] {
        PasswordEncoding.utf16Units(password, maximumUnitCount: 127)
    }

    /// The AES-128 key and IV for `password` and `salt` (8 bytes or none).
    static func derive(password: String, salt: [UInt8]) -> DerivedKeys {
        var bytes = passwordBytes(password)
        // Password and salt in one buffer reserved for both, so appending never reallocates (a reallocation would leave
        // the password in the freed buffer); the encoding's own array cleared once copied.
        var raw: [UInt8] = []
        raw.reserveCapacity(bytes.count + salt.count)
        raw.append(contentsOf: bytes)
        raw.append(contentsOf: salt)
        secureZero(&bytes)
        var (key, iv) = derive(raw: &raw)
        // The password's bytes, cleared before they're dropped.
        secureZero(&raw)
        let keys = DerivedKeys(decryptor: AES.CBCDecryptor(key: key.span.bytes, iv: iv), initializationVector: iv)
        // The key, cleared once the schedule holds it.
        wipe(&key)
        return keys
    }

    /// The key and IV for the bytes hashed each round (`raw`, which the quirk may change).
    static func derive(raw: inout [UInt8]) -> (key: InlineArray<16, UInt8>, iv: SIMD16<UInt8>) {
        var hash = SHA1()
        var iv = SIMD16<UInt8>()
        let length = raw.count
        if length <= 64 {
            batched(&hash, raw: raw, iv: &iv)
        } else {
            rar29(&hash, raw: &raw, iv: &iv)
        }
        var digest = hash.finalize()
        // The state, which hashed the password, cleared.
        wipeValue(&hash)
        // unrar's key: each digest word's bytes, least significant first.
        var key = InlineArray<16, UInt8>(repeating: 0)
        for word in 0..<4 {
            for byte in 0..<4 {
                key[word * 4 + byte] = digest[word * 4 + 3 - byte]
            }
        }
        wipe(&digest)
        return (key, iv)
    }

    /// An IV byte from a copy of the state finalized: unrar's `(byte)digest[4]`, the last word's low byte. The copy and
    /// its digest are cleared.
    @inline(__always)
    private static func snapshot(_ hash: borrowing SHA1, round: Int, into iv: inout SIMD16<UInt8>) {
        var state = copy hash
        var digest = state.finalize()
        iv[round / ivInterval] = digest[19]
        wipe(&digest)
        wipeValue(&state)
    }

    /// The rounds for a password and salt of at most 64 bytes, which no round can hash in place (the quirk needs a
    /// whole block of them past the buffered part): many rounds per `update`, so the hardware compression sees long
    /// runs of blocks.
    private static func batched(_ hash: inout SHA1, raw: [UInt8], iv: inout SIMD16<UInt8>) {
        let unit = raw.count + 3
        let batch = 64
        var buffer = [UInt8](repeating: 0, count: batch * unit)
        for slot in 0..<batch {
            for index in raw.indices {
                buffer[slot * unit + index] = raw[index]
            }
        }
        var round = 0
        while round < rounds {
            // Up to the next round with a snapshot after it (a multiple of `ivInterval`), or the last.
            let next = (round + ivInterval - 1) / ivInterval * ivInterval
            let end = min(next, rounds - 1)
            while round <= end {
                let count = min(batch, end - round + 1)
                for slot in 0..<count {
                    let counter = round + slot
                    let at = slot * unit + raw.count
                    buffer[at] = UInt8(truncatingIfNeeded: counter)
                    buffer[at + 1] = UInt8(truncatingIfNeeded: counter >> 8)
                    buffer[at + 2] = UInt8(truncatingIfNeeded: counter >> 16)
                }
                hash.update(buffer.span.bytes.extracting(first: count * unit))
                round += count
            }
            if end % ivInterval == 0 { snapshot(hash, round: end, into: &iv) }
        }
        // The batch's copies of the password and salt.
        secureZero(&buffer)
    }

    /// The rounds for longer passwords, one at a time, with unrar's `sha1_process_rar29` quirk: when a round's bytes
    /// fill whole blocks hashed straight from the password buffer, each such block's last sixteen schedule words are
    /// written back over it (little-endian), and later rounds hash what was written (salt bytes included).
    private static func rar29(_ hash: inout SHA1, raw: inout [UInt8], iv: inout SIMD16<UInt8>) {
        let length = raw.count
        var total = 0
        for round in 0..<rounds {
            let buffered = total & 63
            hash.update(raw.span.bytes)
            total += length
            if buffered + length > 63 {
                var offset = 64 - buffered
                while offset + 63 < length {
                    let words = SHA1.scheduleTail(of: raw.span.bytes.extracting(offset..<(offset + 64)))
                    for word in 0..<16 {
                        for byte in 0..<4 {
                            raw[offset + word * 4 + byte] = UInt8(truncatingIfNeeded: words[word] >> (byte * 8))
                        }
                    }
                    offset += 64
                }
            }
            let counter: InlineArray<3, UInt8> = [
                UInt8(truncatingIfNeeded: round), UInt8(truncatingIfNeeded: round >> 8), UInt8(truncatingIfNeeded: round >> 16),
            ]
            hash.update(counter.span.bytes)
            total += 3
            if round % ivInterval == 0 { snapshot(hash, round: round, into: &iv) }
        }
    }
}

/// RAR5's key derivation (unrar's `CryptData::SetKey50`).
enum RAR5Key {
    /// The password as hashed: UTF-8 of its first 127 UTF-16 units (WinRAR's reading, as ``RAR3Key``'s: unrar on Unix
    /// counts 127 characters, which differs only for a password longer than that with characters past the BMP; a pair
    /// cut in half loses its first half).
    static func passwordBytes(_ password: String) -> [UInt8] {
        var units = RAR3Key.passwordUnits(password)
        // Transcoded straight into room for the longest result (3 bytes a unit), so nothing reallocates and no `String`
        // copy is made; a lone surrogate becomes U+FFFD, as `String(decoding:as:)` makes it. The units cleared after.
        var bytes: [UInt8] = []
        bytes.reserveCapacity(units.count * 3)
        _ = transcode(units.makeIterator(), from: UTF16.self, to: UTF8.self, stoppingOnError: false) { bytes.append($0) }
        wipe(&units)
        return bytes
    }

    static func derive(password: String, salt: InlineArray<16, UInt8>, roundsLog2: UInt8) -> DerivedKeys {
        var bytes = passwordBytes(password)
        var chain = PBKDF2.Chain<SHA256>(password: bytes.span.bytes, salt: salt.span.bytes)
        // The password's bytes, cleared once the chain has keyed itself.
        secureZero(&bytes)
        var key = InlineArray<32, UInt8>(repeating: 0)
        var hashKey = InlineArray<32, UInt8>(repeating: 0)
        var check = InlineArray<32, UInt8>(repeating: 0)
        chain.iterate((1 << Int(roundsLog2)) - 1)
        value(chain, into: &key)
        chain.iterate(16)
        value(chain, into: &hashKey)
        chain.iterate(16)
        value(chain, into: &check)
        chain.wipe()
        var folded = InlineArray<8, UInt8>(repeating: 0)
        for index in 0..<32 {
            folded[index & 7] ^= check[index]
        }
        let keys = DerivedKeys(
            decryptor: AES.CBCDecryptor(key: key.span.bytes, iv: SIMD16<UInt8>()), hashKey: Digest32(hashKey), passwordCheck: folded
        )
        // The derived values, cleared once the keys hold what they need (the schedule, the hash key, the folded check).
        wipe(&key)
        wipe(&hashKey)
        wipe(&check)
        return keys
    }

    private static func value(_ chain: borrowing PBKDF2.Chain<SHA256>, into output: inout InlineArray<32, UInt8>) {
        var span = output.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        chain.value(into: &bytes)
    }
}

/// A file's decryption, ready for its data: the decryptor at the file's IV, and the hash key its checksums are MAC'd
/// with (RAR5's, when the record says so).
struct FileDecryption {
    var cipher: DataCipher
    var hashKey: Digest32?

    /// A RAR 1.5–4.x (or 1.4) file's decryption: the cipher its unpack version selects (RAR 1.4's files: 1.3's), AES
    /// keyed from `cache`.
    static func rar4(version: Int, rar14: Bool, parameters: EncryptionParameters, password: String, cache: KeyCache) -> FileDecryption {
        let cipher = rar14 ? RAR4Cipher.rar13 : RAR4Cipher(unpackVersion: version)
        switch cipher {
        case .rar13: return FileDecryption(cipher: .rar13(DataCipher.keyed(password, RAR13Cipher.init)), hashKey: nil)
        case .rar15: return FileDecryption(cipher: .rar15(DataCipher.keyed(password, RAR15Cipher.init)), hashKey: nil)
        case .rar20: return FileDecryption(cipher: .rar20(DataCipher.keyed(password, RAR20Cipher.init)), hashKey: nil)
        case .aes: break
        }
        let keys = cache.rar3(password: password, parameters)
        var decryptor = keys.decryptor
        decryptor.reset(iv: keys.initializationVector)
        return FileDecryption(cipher: .aes(decryptor), hashKey: nil)
    }
}

extension ArchiveStorage {
    /// Why entry `index`'s encryption stops it being read (`nil` when it isn't encrypted, or can be decrypted).
    func encryptionFailure(_ index: Int, named name: String) -> RarError? {
        let record = catalog.records[index]
        guard record.flags.contains(.encrypted) else { return nil }
        guard let password else { return .passwordRequired(name) }
        let parameters = catalog.encryption(record)
        // RAR 1.5–4.x: no check value; a wrong password shows in the data's checksum.
        if Catalog.rar4Version(record) != nil { return nil }
        guard let parameters, parameters.isKnown else { return .unsupportedFeature("an unknown encryption of '\(name)'") }
        let keys = keyCache.rar5(password: password, parameters)
        if !parameters.accepts(passwordCheck: keys.passwordCheck) { return .passwordIncorrect(name) }
        // A check value that matches proves the password.
        if parameters.passwordCheck != nil, !isPasswordVerified { verifyPassword() }
        return nil
    }

    /// Entry `index`'s decryption (`nil` when it isn't encrypted). Call after ``encryptionFailure(_:named:)`` passed.
    func decryption(_ index: Int) -> FileDecryption? {
        let record = catalog.records[index]
        guard record.flags.contains(.encrypted), let password else { return nil }
        let parameters = catalog.encryption(record) ?? EncryptionParameters(version: 0, roundsLog2: 0, isHeader: false)
        if let version = Catalog.rar4Version(record) {
            return .rar4(version: version, rar14: record.flags.contains(.rar14Checksum), parameters: parameters, password: password, cache: keyCache)
        }
        let keys = keyCache.rar5(password: password, parameters)
        var decryptor = keys.decryptor
        decryptor.reset(iv: parameters.initializationVector.span.bytes)
        return FileDecryption(cipher: .aes(decryptor), hashKey: parameters.macsChecksums ? keys.hashKey : nil)
    }

    /// Whether the password is proven: by RAR5's check value, by headers that decrypted to their CRCs, or by an
    /// encrypted file whose checksum matched. Until it is, an encrypted file whose data fails (its checksum, its
    /// decoding) may have been decrypted with a wrong password: ``blamingPassword(_:index:)``.
    var isPasswordVerified: Bool { passwordVerified.load(ordering: .relaxed) }

    func verifyPassword() {
        passwordVerified.store(true, ordering: .relaxed)
    }

    /// Entry `index`'s data checked out: if it's encrypted and not empty, the password is proven (an empty file's
    /// checksum matches whatever the key).
    func checked(_ index: Int) {
        guard password != nil, catalog.records[index].flags.contains(.encrypted), !isPasswordVerified, (catalog.size(index) ?? 0) > 0 else { return }
        verifyPassword()
    }

    /// `error`, a failure of entry `index`'s data, as a wrong password's while the password isn't proven: a checksum
    /// that doesn't match, or data that doesn't decode, is ``RarError/passwordIncorrect(_:)`` ("wrong password or damaged
    /// data", unrar's "Corrupt file or wrong password", Native7z's `incorrectPassword`). Once it's proven, damage is
    /// reported as damage. (A wrong key's PPMd block may also ask for more model memory than allowed: that stays
    /// `limitExceeded`, which says what it needs, not damage.)
    func blamingPassword(_ error: RarError, index: Int) -> RarError {
        let record = catalog.records[index]
        guard password != nil, record.flags.contains(.encrypted), !isPasswordVerified else { return error }
        switch error {
        case let .crcMismatch(name, _, _), let .hashMismatch(name):
            return .passwordIncorrect(name)
        case let .decoding(inner, name) where inner != .limitExceeded:
            return .passwordIncorrect(name)
        default:
            return error
        }
    }

    /// Entry `index`'s running checksum, MAC'd with its hash key when its record says so.
    func checksum(_ index: Int) -> DataChecksum {
        let record = catalog.records[index]
        guard record.flags.contains(.encrypted), Catalog.rar4Version(record) == nil, let password,
              let parameters = catalog.encryption(record), parameters.macsChecksums, parameters.isKnown
        else { return DataChecksum(catalog, index) }
        return DataChecksum(catalog, index, hashKey: keyCache.rar5(password: password, parameters).hashKey)
    }
}

/// The password and key cache reading encrypted headers needs (`nil` password: they can't be read).
struct HeaderKeys: Sendable {
    let password: String?
    let cache: KeyCache
}

/// A volume's encrypted headers, decrypted into a shadow of the volume: each at its own offset, so parsing and the
/// catalog read names and fields where they'd be unencrypted (a buffer of the volume's size, only the headers' pages of
/// it touched). The data stays in the mapping.
struct HeaderCrypt {
    let password: String
    let cache: KeyCache
    let shadow: RawStorage
    /// Where the encrypted headers start: after RAR5's encryption header, or RAR 1.5–4.x's main header.
    let from: Int
    /// RAR5: the headers' key (each header restarts it at its own IV), set at the encryption header.
    var rar5: AES.CBCDecryptor?
    /// Whether a header has been decrypted yet: a wrong password shows at the first.
    var decryptedAny = false
    /// RAR5: whether the encryption header's check value proved the password (then a header that doesn't decrypt is
    /// damage, not the password).
    var proven = false

    /// Whether a header that doesn't decrypt to one (its CRC, its size) says the password is wrong: nothing has proven
    /// it yet.
    var blamesPassword: Bool { !decryptedAny && !proven }

    /// Copies `count` bytes of `raw` at `start` into the shadow and decrypts them there with `decryptor`.
    private func decrypt(_ raw: RawSpan, _ start: Int, count: Int, with decryptor: inout AES.CBCDecryptor) {
        // Unsafe: the shadow's bytes, which only this volume's parse writes. Safe: `start + count` is within the volume
        // (checked by the callers), and the shadow is the volume's size.
        unsafe shadow.withMutableBytes(start..<(start + count)) { bytes in
            bytes.copyBytes(from: raw.extracting(start..<(start + count)), toByteOffset: 0)
            decryptor.decrypt(&bytes)
        }
    }

    /// RAR5: decrypts the header whose 16-byte IV is at `position` of `raw` into the shadow (after the IV).
    ///
    /// - Returns: The header's length after the IV, padded to 16 bytes.
    mutating func decryptRAR5(_ raw: RawSpan, at position: Int) throws(RarError) -> Int {
        guard var decryptor = rar5 else { throw .invalidHeader("header at offset \(position) (encrypted without a key)") }
        guard position + 32 <= raw.byteCount else { throw .truncated("the header at offset \(position)") }
        let start = position + 16
        decryptor.reset(iv: raw.extracting(position..<start))
        decrypt(raw, start, count: 16, with: &decryptor)
        // The CRC, then the size: a vint of 1–3 bytes.
        var size = 0
        var sizeBytes = 0
        for index in 0..<3 {
            let byte = Int(shadow.bytes(start..<(start + 16)).load(fromByteOffset: 4 + index, as: UInt8.self))
            size |= (byte & 0x7F) << (7 * index)
            sizeBytes += 1
            if byte & 0x80 == 0 { break }
        }
        let padded = (4 + sizeBytes + size + 15) & ~15
        guard start + padded <= raw.byteCount else {
            // A size read from a wrong key's output.
            throw blamesPassword ? .passwordIncorrect("headers") : .truncated("the header at offset \(position)")
        }
        if padded > 16 {
            decrypt(raw, start + 16, count: padded - 16, with: &decryptor)
        }
        return padded
    }

    /// RAR 1.5–4.x: decrypts the block whose 8-byte salt is at `position` of `raw` into the shadow (after the salt).
    ///
    /// - Returns: The block's header length after the salt, padded to 16 bytes.
    /// - Throws: ``RarError/passwordIncorrect(_:)`` when the first block's CRC doesn't match (RAR4 has no check value: a
    ///   damaged first header reads the same, as in unrar's message).
    mutating func decryptRAR3(_ raw: RawSpan, at position: Int) throws(RarError) -> Int {
        let start = position + 8
        guard start + 16 <= raw.byteCount else { throw .truncated("the header at offset \(position)") }
        var parameters = EncryptionParameters(version: 0, roundsLog2: 0, isHeader: true)
        parameters.hasSalt = true
        for index in 0..<8 {
            parameters.salt[index] = raw.load(fromByteOffset: position + index, as: UInt8.self)
        }
        let keys = cache.rar3(password: password, parameters)
        var decryptor = keys.decryptor
        decryptor.reset(iv: keys.initializationVector)
        var first = decryptor
        decrypt(raw, start, count: 16, with: &first)
        let storage = shadow
        func byte(_ offset: Int) -> Int { Int(storage.bytes(start..<(start + 16)).load(fromByteOffset: offset, as: UInt8.self)) }
        let headSize = byte(5) | byte(6) << 8
        let crc = byte(0) | byte(1) << 8
        let padded = (max(headSize, 7) + 15) & ~15
        guard start + padded <= raw.byteCount else {
            if !decryptedAny { throw .passwordIncorrect("headers") }
            throw .truncated("the header at offset \(position)")
        }
        decrypt(raw, start, count: padded, with: &decryptor)
        if !decryptedAny {
            decryptedAny = true
            let actual = Int(CRC32.checksum(storage.bytes((start + 2)..<(start + max(headSize, 7)))) & 0xFFFF)
            if headSize < 7 || actual != crc { throw .passwordIncorrect("headers") }
        }
        return padded
    }
}

/// A volume's header bytes: the mapping's, or the shadow its encrypted headers were decrypted into.
struct HeaderBytes {
    let file: MappedFile
    let shadow: RawStorage?

    var bytes: RawSpan {
        @_lifetime(borrow self) get {
            guard let shadow else { return file.bytes }
            // Unsafe: a span over the shadow's allocation. Safe: `self` holds the storage (its owner), so the bytes live
            // as long as the span's borrow of `self`.
            let span = unsafe RawSpan(_unsafeStart: shadow.base, byteCount: shadow.byteCount)
            return unsafe _overrideLifetime(span, borrowing: self)
        }
    }
}

/// Clears a fixed-size secret (a derived key or check value) before it's dropped: BytesCrypto's `secureZero`, which the
/// optimizer can't remove.
func wipe<let count: Int>(_ secret: inout InlineArray<count, UInt8>) {
    var span = secret.mutableSpan
    var bytes = MutableRawSpan(mutating: &span)
    secureZero(&bytes)
}

/// Clears UTF-16 units of a password.
func wipe(_ units: inout [UInt16]) {
    var span = units.mutableSpan
    var bytes = MutableRawSpan(mutating: &span)
    secureZero(&bytes)
}

/// Clears a value's own bytes in place: a hash's state, a cipher's key. Only for trivial types (no references):
/// zeroing a reference would leak or crash.
func wipeValue<T>(_ value: inout T) {
    assert(_isPOD(T.self), "wipeValue of a type holding references")
    withUnsafeMutableBytes(of: &value) { buffer in
        // Unsafe: a span over the value's bytes. Safe: they live through this closure, which the span doesn't leave,
        // and a trivial type's bytes may be anything (zero included).
        var bytes = unsafe MutableRawSpan(_unsafeBytes: buffer)
        secureZero(&bytes)
    }
}
