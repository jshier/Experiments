import Bytes
import BytesCrypto

/// Clears a secret where it's kept, with stores the optimizer keeps, and lets go of it.
func forget<Secret: BitwiseCopyable>(_ secret: inout Secret?) {
    guard secret != nil else { return }
    secureZero(&secret)
    secret = nil
}

/// The private keys of the shares a ClientHello has, each until the shared secret is made.
struct TLSKeyShares {
    /// X25519's serves its own share and the hybrid's: a draft of the hybrids' design allows the one key in both.
    var x25519: X25519.PrivateKey?
    var mlkem: MLKEM768.PrivateKey?
    var p256: P256.PrivateKey?
    var p384: P384.PrivateKey?
    var p521: P521.PrivateKey?
    /// The groups with a share. (X25519's key alone doesn't say: it may be the hybrid's.)
    private(set) var groups: [TLSNamedGroup] = []

    /// No keys.
    init() {}

    /// Clears the keys, and has none. (ML-KEM's clears itself, with its last reference.)
    mutating func clear() {
        forget(&x25519)
        forget(&p256)
        forget(&p384)
        forget(&p521)
        self = TLSKeyShares()
    }

    /// Makes a key for `group`, or uses the one there is.
    mutating func add(_ group: TLSNamedGroup, using generator: inout some RandomNumberGenerator) {
        switch group {
        case .x25519MLKEM768:
            addX25519(using: &generator)
            var seeds = InlineArray<64, UInt8>(repeating: 0)
            randomFill(&seeds, count: 64, using: &generator)
            mlkem = try? MLKEM768.PrivateKey(seedRepresentation: seeds.span.bytes)
            precondition(mlkem != nil, "64 bytes are a key")
            secureZero(&seeds)
        case .x25519: addX25519(using: &generator)
        case .secp256r1: if p256 == nil { p256 = P256.PrivateKey() }
        case .secp384r1: if p384 == nil { p384 = P384.PrivateKey() }
        case .secp521r1: if p521 == nil { p521 = P521.PrivateKey() }
        }
        groups.append(group)
    }

    /// Takes a key made elsewhere.
    mutating func add(_ key: X25519.PrivateKey) {
        x25519 = key
        groups.append(.x25519)
    }

    mutating func add(_ key: P256.PrivateKey) {
        p256 = key
        groups.append(.secp256r1)
    }

    private mutating func addX25519(using generator: inout some RandomNumberGenerator) {
        guard x25519 == nil else { return }
        var seed = InlineArray<32, UInt8>(repeating: 0)
        randomFill(&seed, count: 32, using: &generator)
        x25519 = try? X25519.PrivateKey(rawRepresentation: seed.span.bytes)
        precondition(x25519 != nil, "32 bytes are a key")
        secureZero(&seed)
    }

    /// Appends this side's public key for `group`, if there's a private one.
    func appendPublicKey(_ group: TLSNamedGroup, to bytes: inout [UInt8]) {
        switch group {
        case .x25519MLKEM768:
            guard let mlkem, let x25519 else { return }
            bytes.append(copying: mlkem.publicKey.rawBytes.span.bytes)
            bytes.append(copying: x25519.publicKey.rawBytes.span.bytes)
        case .x25519: if let x25519 { bytes.append(copying: x25519.publicKey.rawBytes.span.bytes) }
        case .secp256r1: if let p256 { bytes.append(copying: p256.publicKey.x963Bytes.span.bytes) }
        case .secp384r1: if let p384 { bytes.append(copying: p384.publicKey.x963Bytes.span.bytes) }
        case .secp521r1: if let p521 { bytes.append(copying: p521.publicKey.x963Bytes.span.bytes) }
        }
    }

    /// Appends the key_share extension's entries.
    func appendShares(to bytes: inout [UInt8]) {
        for group in groups {
            bytes.append(bigEndian: group.rawValue)
            bytes.append(sectionPrefixedBy: Byte2.self, .bigEndian) { appendPublicKey(group, to: &$0) }
        }
    }
}
