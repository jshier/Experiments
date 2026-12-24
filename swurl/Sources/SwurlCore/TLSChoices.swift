internal import BytesCrypto
internal import BytesTLS

/// `--ciphers`, `--tls13-ciphers`, `--curves`, and `--sigalgs`: what's offered, in OpenSSL's words, as curl passes them on.
///
/// Names OpenSSL has and swurl doesn't (CBC suites, finite-field groups) are passed over: a list with something left goes on with that.
public struct TLSChoices: Sendable, Equatable {
    /// `--ciphers`: TLS 1.2's.
    public var ciphers: [UInt8]?
    /// `--tls13-ciphers`.
    public var suites: [UInt8]?
    /// `--curves`.
    public var groups: [UInt8]?
    /// `--sigalgs`.
    public var signatures: [UInt8]?

    public init() {}

    func apply(to configuration: inout TLSClientConfiguration) throws(TransferError) {
        // (curl gives a version its list only if the version may come up.)
        if let ciphers, configuration.minimumVersion < .tls1_3 {
            guard let chosen = Self.ciphers(ciphers) else { throw Self.refusal("cipher list: \(String(decoding: ciphers, as: UTF8.self))") }
            configuration.tls12CipherSuites = chosen
        }
        if let suites, configuration.maximumVersion >= .tls1_3 {
            guard let chosen = Self.suites(suites) else { throw Self.refusal("TLS 1.3 cipher suite: \(String(decoding: suites, as: UTF8.self))") }
            configuration.cipherSuites = chosen
        }
        if let signatures {
            guard let chosen = Self.signatures(signatures) else { throw Self.refusal("signature algorithms: '\(String(decoding: signatures, as: UTF8.self))'") }
            guard !chosen.isEmpty else { throw TransferError(.tlsConnectError, "TLS connect error: no suitable signature algorithm") }
            configuration.signatureSchemes = chosen
        }
        guard let groups else { return }
        guard let chosen = Self.groups(groups) else { throw Self.refusal("curves list: '\(String(decoding: groups, as: UTF8.self))'") }
        guard chosen.contains(where: { $0 != .x25519MLKEM768 || configuration.maximumVersion >= .tls1_3 }) else {
            throw TransferError(.tlsConnectError, "TLS connect error: no suitable groups")
        }
        configuration.keyExchangeGroups = chosen
    }

    private static func refusal(_ what: String) -> TransferError { TransferError(.badCipher, "failed setting \(what)") }

    // MARK: TLS 1.2's list

    /// A suite, its two names, and the words that stand for it with others.
    private static let known: [(suite: TLS12CipherSuite, names: [String], words: Set<String>)] = {
        // OpenSSL's order: the stronger first.
        let ciphers: [(name: String, standard: String, ecdsa: TLS12CipherSuite, rsa: TLS12CipherSuite, words: Set<String>)] = [
            ("AES256-GCM-SHA384", "AES_256_GCM_SHA384", .ecdheECDSAWithAES256GCMSHA384, .ecdheRSAWithAES256GCMSHA384, ["AES256", "AES", "AESGCM"]),
            ("CHACHA20-POLY1305", "CHACHA20_POLY1305_SHA256", .ecdheECDSAWithChaCha20Poly1305SHA256, .ecdheRSAWithChaCha20Poly1305SHA256, ["CHACHA20"]),
            ("AES128-GCM-SHA256", "AES_128_GCM_SHA256", .ecdheECDSAWithAES128GCMSHA256, .ecdheRSAWithAES128GCMSHA256, ["AES128", "AES", "AESGCM"]),
        ]
        let all: Set = ["ALL", "HIGH", "ECDHE", "EECDH", "KECDHE", "KEECDH", "TLSV1.2"]
        return ciphers.flatMap { cipher in [
            (cipher.ecdsa, ["ECDHE-ECDSA-\(cipher.name)", "TLS_ECDHE_ECDSA_WITH_\(cipher.standard)"], cipher.words.union(all).union(["ECDSA", "AECDSA"])),
            (cipher.rsa, ["ECDHE-RSA-\(cipher.name)", "TLS_ECDHE_RSA_WITH_\(cipher.standard)"], cipher.words.union(all).union(["ARSA"])),
        ] }
    }()

    /// The suites a cipher list (`openssl ciphers`) leaves, or `nil` for none.
    static func ciphers(_ text: [UInt8]) -> [TLS12CipherSuite]? {
        // Those chosen, in order, and those that may still be.
        var chosen: [TLS12CipherSuite] = [], free = known.map(\.suite)
        let separators = Array(": ,;".utf8)

        var isFirst = true
        for part in text.split(whereSeparator: { separators.contains($0) }) {
            var word = part[...], operation: UInt8?
            if let first = word.first, "!+-".utf8.contains(first) {
                operation = first
                word.removeFirst()
            }
            defer { isFirst = false }
            // (`@SECLEVEL=`: all of them are good for any.)
            if word.first == UInt8(ascii: "@") {
                if word.elementsEqual("@STRENGTH".utf8) { let shorter: [TLS12CipherSuite] = [.ecdheECDSAWithAES128GCMSHA256, .ecdheRSAWithAES128GCMSHA256]
                    chosen = chosen.filter { !shorter.contains($0) } + chosen.filter(shorter.contains)
                }
                continue
            }
            var words = String(decoding: word, as: UTF8.self).uppercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
            // (Only the first word is ever it.)
            if words == ["DEFAULT"] { words = isFirst && operation == nil ? ["ALL"] : [""] }
            let meant = known.filter { entry in words.allSatisfy { entry.words.contains($0) || entry.names.contains($0) } }.map(\.suite)
            switch operation {
            case UInt8(ascii: "!"):
                chosen.removeAll(where: meant.contains)
                free.removeAll(where: meant.contains)
            case UInt8(ascii: "-"):
                free = chosen.filter(meant.contains) + free
                chosen.removeAll(where: meant.contains)
            case UInt8(ascii: "+"):
                let moved = chosen.filter(meant.contains)
                chosen.removeAll(where: meant.contains)
                chosen += moved
            default:
                chosen += free.filter(meant.contains)
                free.removeAll(where: meant.contains)
            }
        }
        return chosen.isEmpty ? nil : chosen
    }

    /// ``ciphers(_:)`` by number, for the tests.
    package static func cipherNumbers(_ text: [UInt8]) -> [UInt16]? { ciphers(text)?.map(\.rawValue) }

    // MARK: TLS 1.3's

    /// The suites named, those unknown passed over as OpenSSL does; `nil` for none.
    static func suites(_ text: [UInt8]) -> [TLSCipherSuite]? {
        var chosen: [TLSCipherSuite] = []
        for part in text.split(separator: UInt8(ascii: ":")) {
            let suite: TLSCipherSuite
            switch String(decoding: part, as: UTF8.self).uppercased() {
            case "TLS_AES_128_GCM_SHA256": suite = .aes128GCMSHA256
            case "TLS_AES_256_GCM_SHA384": suite = .aes256GCMSHA384
            case "TLS_CHACHA20_POLY1305_SHA256": suite = .chaCha20Poly1305SHA256
            default: continue
            }
            if !chosen.contains(suite) { chosen.append(suite) }
        }
        return chosen.isEmpty ? nil : chosen
    }

    // MARK: Signatures

    /// The signature algorithms named, by their TLS 1.3 names or as `KEY+HASH`, in order, without those only OpenSSL has; `nil` if one is unknown to it too
    /// (and isn't marked with a `?`), or there's no name.
    static func signatures(_ text: [UInt8]) -> [TLSSignatureScheme]? {
        var chosen: [TLSSignatureScheme] = [], isEmpty = true
        for part in text.split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false) {
            var name = String(decoding: part, as: UTF8.self).lowercased()[...]
            let isOptional = name.first == "?"
            if isOptional { name.removeFirst() }
            let scheme: TLSSignatureScheme?
            switch name {
            case "ecdsa_secp256r1_sha256", "ecdsa+sha256": scheme = .ecdsaP256SHA256
            case "ecdsa_secp384r1_sha384", "ecdsa+sha384": scheme = .ecdsaP384SHA384
            case "ecdsa_secp521r1_sha512", "ecdsa+sha512": scheme = .ecdsaP521SHA512
            case "ed25519": scheme = .ed25519
            case "rsa_pss_rsae_sha256", "rsa-pss+sha256", "pss+sha256": scheme = .rsaPSSSHA256
            case "rsa_pss_rsae_sha384", "rsa-pss+sha384", "pss+sha384": scheme = .rsaPSSSHA384
            case "rsa_pss_rsae_sha512", "rsa-pss+sha512", "pss+sha512": scheme = .rsaPSSSHA512
            case "rsa_pss_pss_sha256": scheme = .rsaPSSKeySHA256
            case "rsa_pss_pss_sha384": scheme = .rsaPSSKeySHA384
            case "rsa_pss_pss_sha512": scheme = .rsaPSSKeySHA512
            case "rsa_pkcs1_sha256", "rsa+sha256": scheme = .rsaPKCS1SHA256
            case "rsa_pkcs1_sha384", "rsa+sha384": scheme = .rsaPKCS1SHA384
            case "rsa_pkcs1_sha512", "rsa+sha512": scheme = .rsaPKCS1SHA512
            case "ed448", "mldsa44", "mldsa65", "mldsa87", "sm2sig_sm3", "ecdsa_sha1", "ecdsa_sha224", "rsa_pkcs1_sha1", "rsa_pkcs1_sha224", "dsa_sha1", "dsa_sha224", "dsa_sha256",
                 "dsa_sha384", "dsa_sha512", "ecdsa+sha1", "ecdsa+sha224", "rsa+sha1", "rsa+sha224", "dsa+sha1", "dsa+sha224", "dsa+sha256", "dsa+sha384", "dsa+sha512",
                 "ecdsa_brainpoolp256r1tls13_sha256", "ecdsa_brainpoolp384r1tls13_sha384", "ecdsa_brainpoolp512r1tls13_sha512": scheme = nil
            default:
                guard isOptional else { return nil }
                continue
            }
            isEmpty = false
            if let scheme, !chosen.contains(scheme) { chosen.append(scheme) }
        }
        return isEmpty ? nil : chosen
    }

    // MARK: Groups

    /// The groups named, in order, without those only OpenSSL has; `nil` if one is unknown to it too, or there's no name.
    static func groups(_ text: [UInt8]) -> [TLSNamedGroup]? {
        var chosen: [TLSNamedGroup] = [], isEmpty = true
        // (A slash divides those a server may choose freely from; a star has a key sent: the first's is.)
        for part in text.split(whereSeparator: { $0 == UInt8(ascii: ":") || $0 == UInt8(ascii: "/") }) {
            var name = String(decoding: part, as: UTF8.self).lowercased()[...], isOptional = false, isRemoved = false
            isEmpty = false
            while let first = name.first, "?*-".contains(first) {
                if first == "?" { isOptional = true } else if first == "-" { isRemoved = true }
                name.removeFirst()
            }
            let groups: [TLSNamedGroup]
            switch name {
            case "x25519mlkem768": groups = [.x25519MLKEM768]
            case "x25519", "ecdh_x25519": groups = [.x25519]
            case "p-256", "prime256v1", "secp256r1": groups = [.secp256r1]
            case "p-384", "secp384r1": groups = [.secp384r1]
            case "p-521", "secp521r1": groups = [.secp521r1]
            case "default": groups = TLSNamedGroup.allCases
            case "x448", "ecdh_x448", "ffdhe2048", "ffdhe3072", "ffdhe4096", "ffdhe6144", "ffdhe8192", "secp256r1mlkem768", "secp384r1mlkem1024", "mlkem512", "mlkem768", "mlkem1024",
                 "brainpoolp256r1", "brainpoolp384r1", "brainpoolp512r1", "brainpoolp256r1tls13", "brainpoolp384r1tls13", "brainpoolp512r1tls13", "secp256k1", "secp224r1", "p-224", "prime192v1",
                 "secp192r1", "p-192": groups = []
            default:
                guard isOptional || isRemoved else { return nil }
                continue
            }
            if isRemoved { chosen.removeAll(where: groups.contains) } else { for group in groups where !chosen.contains(group) { chosen.append(group) } }
        }
        return isEmpty ? nil : chosen
    }
}
