// RAR5's encryption, as far as this reader goes for now: the parameters are parsed, and anything that would need
// decrypting fails with a clear error. AES-256-CBC and PBKDF2-HMAC-SHA256 come with BytesCrypto's AES decryption
// (Writeups/RAR-Plan-2026-12-09.md, step 1); they slot in where `Decryption.unavailable` is called:
//
// - The key: PBKDF2-HMAC-SHA256 over the UTF-8 password (at most 127 characters) and `salt`, 2^`rounds` iterations;
//   16 and 32 more give the hash key (checksums MAC'd with HMAC-SHA256 when `macsChecksums`) and the password check
//   (32 bytes folded to 8, compared with `passwordCheck`). Keys cached by salt and round count.
// - A file's data: AES-256-CBC with its `initializationVector`, continuing across volumes; the packed size is padded to
//   16 bytes. Headers after the archive encryption header: each preceded by its own 16-byte IV.

/// RAR5's encryption parameters: a file's encryption record (`FHEXTRA_CRYPT`) or the archive encryption header.
struct EncryptionParameters: Sendable, Hashable {
    /// unrar's `CRYPT5_KDF_LG2_COUNT_MAX`: the most PBKDF2 iterations (as a power of 2) it accepts.
    static let maximumRoundsLog2: UInt8 = 24

    /// The encryption version: 0 (AES-256) is the only one defined.
    var version: UInt64
    /// PBKDF2's iteration count, as a power of 2.
    var rounds: UInt8
    /// The archive encryption header's (no IV here: each header has its own).
    var isHeader: Bool
    /// Whether the version and iteration count are ones unrar accepts: if not, nothing can decrypt it.
    var isKnown = true
    var salt: [UInt8] = []
    var initializationVector: [UInt8] = []
    /// The password check value, when present and its checksum matches.
    var passwordCheck: [UInt8]?
    /// Whether the data's CRC-32 and BLAKE2sp are HMAC-SHA256'd with the hash key (`FHEXTRA_CRYPT_HASHMAC`).
    var macsChecksums = false
}

/// What decrypting would need, until it's implemented.
enum Decryption {
    /// The failure for an encrypted entry (or the headers, `name` = `"headers"`): the password is required, or (given
    /// one) decrypting isn't supported yet.
    static func unavailable(_ name: String, hasPassword: Bool) -> RarError {
        hasPassword ? .unsupportedFeature("encryption (AES-256-CBC) of '\(name)'") : .passwordRequired(name)
    }
}
