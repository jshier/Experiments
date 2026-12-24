internal import Bytes

// TLS 1.2 (RFC 5246) as a client may still need it: the ECDHE suites with an AEAD, the PRF (5), the master secret (8.1, or
// RFC 7627's extended one), the key block (6.3), and Finished (7.4.9). The handshake is BytesTLS's; the records are in
// `TLS12Record.swift`.
//
// Each suite has the AEAD and hash of one of TLS 1.3's, which stands for them here: its AEAD protects the records, its
// transcript hashes the handshake.

/// TLS 1.2's cipher suites with forward secrecy and an AEAD (RFC 5289, 7905): the ones RFC 9325 recommends.
public enum TLS12CipherSuite: UInt16, Sendable, BitwiseCopyable, CaseIterable {
    case ecdheECDSAWithAES128GCMSHA256 = 0xC02B
    case ecdheECDSAWithAES256GCMSHA384 = 0xC02C
    case ecdheRSAWithAES128GCMSHA256 = 0xC02F
    case ecdheRSAWithAES256GCMSHA384 = 0xC030
    case ecdheRSAWithChaCha20Poly1305SHA256 = 0xCCA8
    case ecdheECDSAWithChaCha20Poly1305SHA256 = 0xCCA9

    /// The suite of TLS 1.3 with the same AEAD and hash.
    package var protection: TLSCipherSuite {
        switch self {
        case .ecdheECDSAWithAES128GCMSHA256, .ecdheRSAWithAES128GCMSHA256: .aes128GCMSHA256
        case .ecdheECDSAWithAES256GCMSHA384, .ecdheRSAWithAES256GCMSHA384: .aes256GCMSHA384
        case .ecdheRSAWithChaCha20Poly1305SHA256, .ecdheECDSAWithChaCha20Poly1305SHA256: .chaCha20Poly1305SHA256
        }
    }

    /// Whether the server signs with an elliptic curve key; else with an RSA one.
    package var isECDSA: Bool {
        switch self {
        case .ecdheECDSAWithAES128GCMSHA256, .ecdheECDSAWithAES256GCMSHA384, .ecdheECDSAWithChaCha20Poly1305SHA256: true
        case .ecdheRSAWithAES128GCMSHA256, .ecdheRSAWithAES256GCMSHA384, .ecdheRSAWithChaCha20Poly1305SHA256: false
        }
    }
}

/// TLS 1.2's PRF (RFC 5246, 5): P_hash with HMAC of the suite's hash.
package enum TLS12PRF {
    /// `PRF(secret, label, seed)` into `output`, however long; the seed in two parts.
    package static func derive(
        _ secret: RawSpan, _ label: StaticString, _ seed: RawSpan, _ rest: RawSpan = RawSpan(), suite: TLSCipherSuite, into output: inout MutableRawSpan
    ) {
        switch suite {
        case .aes128GCMSHA256, .chaCha20Poly1305SHA256: derive(HMAC<SHA256>(key: secret), label, seed, rest, into: &output)
        case .aes256GCMSHA384: derive(HMAC<SHA384>(key: secret), label, seed, rest, into: &output)
        }
    }

    private static func derive<H: HashFunction>(
        _ keyed: consuming HMAC<H>, _ label: StaticString, _ seed: RawSpan, _ rest: RawSpan, into output: inout MutableRawSpan
    ) {
        var keyed = keyed
        defer { keyed.wipe() }
        func addSeed(_ mac: inout HMAC<H>) {
            // Unsafe: the static string's bytes, read within the closure that lends them.
            label.withUTF8Buffer { mac.update(unsafe RawSpan(_unsafeElements: $0)) }
            mac.update(seed)
            mac.update(rest)
        }
        let size = H.digestByteCount
        var chain = InlineArray<64, UInt8>(repeating: 0) // A(i)
        var block = InlineArray<64, UInt8>(repeating: 0)
        defer {
            secureZero(&chain)
            secureZero(&block)
        }
        do {
            var mac = keyed
            addSeed(&mac)
            var span = chain.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            mac.finalize(into: &raw)
            mac.wipe()
        }
        var offset = 0
        while offset < output.byteCount {
            var mac = keyed
            mac.update(chain.span.bytes.extracting(first: size))
            var next = mac // A(i + 1) = HMAC(A(i)): the same beginning.
            addSeed(&mac)
            do {
                var span = block.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                mac.finalize(into: &raw)
            }
            let count = min(size, output.byteCount &- offset)
            output.copyBytes(from: block.span.bytes.extracting(first: count), toByteOffset: offset)
            offset &+= count
            var span = chain.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            next.finalize(into: &raw)
            mac.wipe()
            next.wipe()
        }
    }
}

/// TLS 1.2's master secret, and what comes from it.
package struct TLS12MasterSecret: Sendable, BitwiseCopyable {
    package let suite: TLS12CipherSuite
    package private(set) var storage = InlineArray<48, UInt8>(repeating: 0)

    /// RFC 5246, 8.1: from the ECDHE secret and both randoms.
    package init(sharedSecret: RawSpan, clientRandom: InlineArray<32, UInt8>, serverRandom: InlineArray<32, UInt8>, suite: TLS12CipherSuite) {
        self.suite = suite
        var span = storage.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        TLS12PRF.derive(sharedSecret, "master secret", clientRandom.span.bytes, serverRandom.span.bytes, suite: suite.protection, into: &raw)
    }

    /// An earlier connection's.
    package init(_ bytes: RawSpan, suite: TLS12CipherSuite) {
        self.suite = suite
        var span = storage.mutableSpan
        span.copyBytes(from: bytes, toByteOffset: 0)
    }

    /// RFC 7627, 4: the extended one, from the ECDHE secret and the hash of the handshake through ClientKeyExchange.
    package init(sharedSecret: RawSpan, sessionHash: RawSpan, suite: TLS12CipherSuite) {
        self.suite = suite
        var span = storage.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        TLS12PRF.derive(sharedSecret, "extended master secret", sessionHash, suite: suite.protection, into: &raw)
    }

    /// Both directions' keys and IVs (RFC 5246, 6.3; an AEAD has no MAC keys).
    ///
    /// AES-GCM's IV is four bytes, the nonce's first; the other eight, zero here, are where each record's own part goes
    /// (RFC 5288, 3). ChaCha20-Poly1305's is all twelve (RFC 7905, 2).
    package func keys(clientRandom: InlineArray<32, UInt8>, serverRandom: InlineArray<32, UInt8>) -> (client: TLSTrafficKeys, server: TLSTrafficKeys) {
        let protection = suite.protection
        let keySize = protection.keyByteCount, ivSize = protection == .chaCha20Poly1305SHA256 ? 12 : 4
        var block = InlineArray<88, UInt8>(repeating: 0)
        do {
            var span = block.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            var used = raw._mutatingExtracting(0..<(2 &* (keySize &+ ivSize)))
            TLS12PRF.derive(storage.span.bytes, "key expansion", serverRandom.span.bytes, clientRandom.span.bytes, suite: protection, into: &used)
        }
        func keys(_ index: Int) -> TLSTrafficKeys {
            var key = InlineArray<32, UInt8>(repeating: 0)
            var iv = InlineArray<12, UInt8>(repeating: 0)
            var keySpan = key.mutableSpan
            keySpan.copyBytes(from: block.span.bytes.extracting((index &* keySize)..<((index &+ 1) &* keySize)), toByteOffset: 0)
            let start = 2 &* keySize &+ index &* ivSize
            var ivSpan = iv.mutableSpan
            ivSpan.copyBytes(from: block.span.bytes.extracting(start..<(start &+ ivSize)), toByteOffset: 0)
            return TLSTrafficKeys(suite: protection, key: key, iv: iv)
        }
        defer { secureZero(&block) }
        return (client: keys(0), server: keys(1))
    }

    /// Finished's `verify_data` (RFC 5246, 7.4.9): `PRF(master_secret, label, Hash(handshake_messages))`, 12 bytes.
    ///
    /// - Parameters:
    ///   - isClient: Whose Finished it is.
    ///   - transcriptHash: The hash of every handshake message before it.
    package func verifyData(isClient: Bool, transcriptHash: RawSpan) -> InlineArray<12, UInt8> {
        var data = InlineArray<12, UInt8>(repeating: 0)
        var span = data.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        TLS12PRF.derive(storage.span.bytes, isClient ? "client finished" : "server finished", transcriptHash, suite: suite.protection, into: &raw)
        return data
    }
}

extension TLSTrafficKeys {
    /// Keys derived elsewhere than by TLS 1.3's schedule.
    init(suite: TLSCipherSuite, key: InlineArray<32, UInt8>, iv: InlineArray<12, UInt8>) {
        self.suite = suite
        self.key = key
        self.iv = iv
    }
}
