internal import Bytes
internal import BytesCrypto
internal import BytesTestSupport
internal import CAWSLC
internal import CCryptoBoringSSL
internal import Crypto
internal import CryptoExtras
internal import CryptoKit
internal import Foundation
internal import Security

/// What an RSA row does: verify one signature over a 64-byte message (hashing included), or parse the public key.
public enum RSAOperation: String, CaseIterable, Sendable {
    case verifyPKCS1 = "verify PKCS #1 v1.5 SHA-256"
    case verifyPSS = "verify PSS SHA-256"
    case parse = "public key parse"
    /// A key parsed and one PKCS #1 v1.5 signature verified: what a parse costs where a library defers its Montgomery
    /// setup to the first verification (BoringSSL computes R² mod n then; Bytes keeps no R² and converts by division in
    /// each operation).
    case parseAndVerify = "parse and verify PKCS #1 v1.5 SHA-256"
}

/// An RSA key of `bits` (`RSAKeys`), its PKCS #1 v1.5 and PSS signatures of a message, and every library's view of it.
public final class RSAContest: @unchecked Sendable {
    public let bits: Int
    let message = seededBytes(64, seed: 71)
    let messageBuffer: Buffer
    let messageData: Data
    let messageCFData: CFData
    let pkcs1DER: [UInt8]
    let pkcs1DERData: Data
    let pkcs1DERBuffer: Buffer
    let pkcs1Signature: Buffer
    let pssSignature: Buffer
    var pkcs1SignatureData: CFData
    var pssSignatureData: CFData
    let ours: BytesCrypto.RSA.PublicKey
    let securityKey: SecKey
    let boring: OpaquePointer
    let aws: UnsafeMutableRawPointer
    let theirs: _RSA.Signing.PublicKey
    var theirPKCS1: _RSA.Signing.RSASignature
    var theirPSS: _RSA.Signing.RSASignature
    let digest = Buffer(count: 32)
    let pss = BytesCrypto.RSA.PSSParameters(digestAlgorithm: .sha256)

    public init(bits: Int) {
        self.bits = bits
        messageBuffer = Buffer(message)
        messageData = Data(message)
        messageCFData = Data(message) as CFData
        let privateKey = RSAKeys.security(bits: bits)
        securityKey = SecKeyCopyPublicKey(privateKey)!
        pkcs1DERData = SecKeyCopyExternalRepresentation(securityKey, nil)! as Data
        pkcs1DER = Array(pkcs1DERData)
        pkcs1DERBuffer = Buffer(pkcs1DER)
        let pkcs1 = SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256, messageCFData, nil)! as Data
        let pss = SecKeyCreateSignature(privateKey, .rsaSignatureMessagePSSSHA256, messageCFData, nil)! as Data
        pkcs1Signature = Buffer(Array(pkcs1))
        pssSignature = Buffer(Array(pss))
        pkcs1SignatureData = pkcs1 as CFData
        pssSignatureData = pss as CFData
        let der = pkcs1DER
        ours = try! BytesCrypto.RSA.PublicKey(derRepresentation: der.span.bytes)
        boring = der.withUnsafeBufferPointer { RSA_public_key_from_bytes($0.baseAddress, $0.count)! }
        aws = awslc_rsa_public_new(der, der.count)!
        theirs = try! _RSA.Signing.PublicKey(derRepresentation: pkcs1DERData)
        theirPKCS1 = _RSA.Signing.RSASignature(rawRepresentation: pkcs1)
        theirPSS = _RSA.Signing.RSASignature(rawRepresentation: pss)
    }

    deinit {
        RSA_free(boring)
        awslc_rsa_free(aws)
    }

    public static let implementations: [Implementation] = [.bytes, .security, .boringSSL, .awsLC, .swiftCrypto]
    var signatureCount: Int { bits / 8 }

    /// Every implementation's answer; the tests also check them on a damaged signature (`damaged`).
    @inline(never)
    public func run(_ implementation: Implementation, _ operation: RSAOperation) -> UInt8 {
        let n = signatureCount
        switch (implementation, operation) {
        case (.bytes, .verifyPKCS1):
            return ours.isValidSignature(pkcs1Signature.span(n), for: messageBuffer.span(64), digestAlgorithm: .sha256) ? 1 : 0
        case (.bytes, .verifyPSS):
            return ours.isValidPSSSignature(pssSignature.span(n), for: messageBuffer.span(64), parameters: pss) ? 1 : 0
        case (.bytes, .parse):
            return (try? BytesCrypto.RSA.PublicKey(derRepresentation: pkcs1DERBuffer.span(pkcs1DER.count))) == nil ? 0 : 1
        case (.security, .verifyPKCS1):
            return SecKeyVerifySignature(securityKey, .rsaSignatureMessagePKCS1v15SHA256, messageCFData, pkcs1SignatureData, nil) ? 1 : 0
        case (.security, .verifyPSS):
            return SecKeyVerifySignature(securityKey, .rsaSignatureMessagePSSSHA256, messageCFData, pssSignatureData, nil) ? 1 : 0
        case (.security, .parse):
            let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
            return SecKeyCreateWithData(pkcs1DERData as CFData, attributes, nil) == nil ? 0 : 1
        case (.boringSSL, .verifyPKCS1):
            _ = SHA256(messageBuffer.typed, 64, digest.typed)
            return RSA_verify(NID_sha256, digest.typed, 32, pkcs1Signature.typed, n, boring) == 1 ? 1 : 0
        case (.boringSSL, .verifyPSS):
            _ = SHA256(messageBuffer.typed, 64, digest.typed)
            return RSA_verify_pss_mgf1(boring, digest.typed, 32, EVP_sha256(), nil, -1, pssSignature.typed, n) == 1 ? 1 : 0
        case (.boringSSL, .parse):
            guard let key = RSA_public_key_from_bytes(pkcs1DERBuffer.typed, pkcs1DER.count) else { return 0 }
            RSA_free(key)
            return 1
        case (.swiftCrypto, .verifyPKCS1):
            return theirs.isValidSignature(theirPKCS1, for: messageData, padding: .insecurePKCS1v1_5) ? 1 : 0
        case (.swiftCrypto, .verifyPSS):
            return theirs.isValidSignature(theirPSS, for: messageData, padding: .PSS) ? 1 : 0
        case (.swiftCrypto, .parse):
            return (try? _RSA.Signing.PublicKey(derRepresentation: pkcs1DERData)) == nil ? 0 : 1
        case (.bytes, .parseAndVerify):
            guard let key = try? BytesCrypto.RSA.PublicKey(derRepresentation: pkcs1DERBuffer.span(pkcs1DER.count)) else { return 0 }
            return key.isValidSignature(pkcs1Signature.span(n), for: messageBuffer.span(64), digestAlgorithm: .sha256) ? 1 : 0
        case (.security, .parseAndVerify):
            let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
            guard let key = SecKeyCreateWithData(pkcs1DERData as CFData, attributes, nil) else { return 0 }
            return SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, messageCFData, pkcs1SignatureData, nil) ? 1 : 0
        case (.boringSSL, .parseAndVerify):
            guard let key = RSA_public_key_from_bytes(pkcs1DERBuffer.typed, pkcs1DER.count) else { return 0 }
            defer { RSA_free(key) }
            _ = SHA256(messageBuffer.typed, 64, digest.typed)
            return RSA_verify(NID_sha256, digest.typed, 32, pkcs1Signature.typed, n, key) == 1 ? 1 : 0
        case (.swiftCrypto, .parseAndVerify):
            guard let key = try? _RSA.Signing.PublicKey(derRepresentation: pkcs1DERData) else { return 0 }
            return key.isValidSignature(theirPKCS1, for: messageData, padding: .insecurePKCS1v1_5) ? 1 : 0
        case (.awsLC, .verifyPKCS1):
            awslc_hash(32, messageBuffer.typed, 64, digest.typed)
            return UInt8(awslc_rsa_verify(aws, 0, digest.typed, pkcs1Signature.typed, n))
        case (.awsLC, .verifyPSS):
            awslc_hash(32, messageBuffer.typed, 64, digest.typed)
            return UInt8(awslc_rsa_verify(aws, 1, digest.typed, pssSignature.typed, n))
        case (.awsLC, .parse):
            guard let key = awslc_rsa_public_new(pkcs1DERBuffer.typed, pkcs1DER.count) else { return 0 }
            awslc_rsa_free(key)
            return 1
        case (.awsLC, .parseAndVerify):
            guard let key = awslc_rsa_public_new(pkcs1DERBuffer.typed, pkcs1DER.count) else { return 0 }
            defer { awslc_rsa_free(key) }
            awslc_hash(32, messageBuffer.typed, 64, digest.typed)
            return UInt8(awslc_rsa_verify(key, 0, digest.typed, pkcs1Signature.typed, n))
        default:
            preconditionFailure("no RSA in \(implementation)")
        }
    }

    /// Damages the stored signatures' last byte (for the tests: every library must then refuse).
    public func damage() {
        pkcs1Signature.pointer[signatureCount - 1] ^= 1
        pssSignature.pointer[signatureCount - 1] ^= 1
        // The other libraries hold their own copies: made again from the damaged bytes.
        let pkcs1 = Data(pkcs1Signature.bytes(signatureCount)), pss = Data(pssSignature.bytes(signatureCount))
        pkcs1SignatureData = pkcs1 as CFData
        pssSignatureData = pss as CFData
        theirPKCS1 = _RSA.Signing.RSASignature(rawRepresentation: pkcs1)
        theirPSS = _RSA.Signing.RSASignature(rawRepresentation: pss)
    }
}

/// HPKE base mode, DHKEM(P-256, HKDF-SHA256), HKDF-SHA256, AES-256-GCM: a sender's setup and one 32-byte seal, and a
/// recipient's setup and one open.
public final class HPKEContest: @unchecked Sendable {
    let plaintext = seededBytes(32, seed: 81)
    let plaintextData: Data
    let plaintextBuffer: Buffer
    let info = Array("comparison".utf8)
    let infoData: Data
    let infoBuffer: Buffer
    let aad = Array("aad".utf8)
    let aadData: Data
    let aadBuffer: Buffer
    let recipientRaw: [UInt8]
    let recipientBuffer: Buffer
    let recipientPublic: [UInt8]
    let recipientPublicBuffer: Buffer
    let ours: BytesCrypto.P256.PrivateKey
    let oursPublic: BytesCrypto.P256.PublicKey
    let kitPrivate: CryptoKit.P256.KeyAgreement.PrivateKey
    let kitPublic: CryptoKit.P256.KeyAgreement.PublicKey
    let swiftPrivate: Crypto.P256.KeyAgreement.PrivateKey
    let swiftPublic: Crypto.P256.KeyAgreement.PublicKey
    /// A message sealed by Bytes' sender, for the open rows: the encapsulated key and ciphertext ‖ tag.
    let encapsulated: [UInt8]
    let encapsulatedData: Data
    let encapsulatedBuffer: Buffer
    let sealed: [UInt8]
    let sealedData: Data
    let sealedBuffer: Buffer
    public let output = Buffer(count: 256)
    /// BoringSSL's recipient key, made once (its public key derived then), as the other libraries' private keys are.
    let boringRecipient: OpaquePointer

    public init() {
        plaintextData = Data(plaintext)
        plaintextBuffer = Buffer(plaintext)
        infoData = Data(info)
        infoBuffer = Buffer(info)
        aadData = Data(aad)
        aadBuffer = Buffer(aad)
        var raw = seededBytes(32, seed: 82)
        raw[0] &= 0x7F
        recipientRaw = raw
        recipientBuffer = Buffer(raw)
        ours = try! BytesCrypto.P256.PrivateKey(rawRepresentation: raw.span.bytes)
        oursPublic = ours.publicKey
        recipientPublic = oursPublic.x963Representation
        recipientPublicBuffer = Buffer(recipientPublic)
        kitPrivate = try! CryptoKit.P256.KeyAgreement.PrivateKey(rawRepresentation: raw)
        kitPublic = kitPrivate.publicKey
        swiftPrivate = try! Crypto.P256.KeyAgreement.PrivateKey(rawRepresentation: raw)
        swiftPublic = swiftPrivate.publicKey
        let info = info, plaintext = plaintext, aad = aad
        var sender = BytesCrypto.HPKE.Sender(recipientKey: oursPublic, aead: .aes256GCM, info: info.span.bytes)
        encapsulated = sender.encapsulatedKey
        sealed = sender.seal(plaintext.span.bytes, authenticating: aad.span.bytes)
        encapsulatedData = Data(encapsulated)
        encapsulatedBuffer = Buffer(encapsulated)
        sealedData = Data(sealed)
        sealedBuffer = Buffer(sealed)
        let key = EVP_HPKE_KEY_new()!
        precondition(EVP_HPKE_KEY_init(key, EVP_hpke_p256_hkdf_sha256(), recipientBuffer.typed, 32) == 1)
        boringRecipient = OpaquePointer(key)
    }

    deinit { EVP_HPKE_KEY_free(UnsafeMutablePointer(boringRecipient)) }

    public var implementations: [Implementation] { [.bytes, .cryptoKit, .boringSSL, .swiftCrypto] }

    /// Sets a sender up and seals the plaintext. (Each sender's key is new: outputs differ.)
    @inline(never)
    public func seal(_ implementation: Implementation) -> UInt8 {
        switch implementation {
        case .bytes:
            var sender = BytesCrypto.HPKE.Sender(recipientKey: oursPublic, aead: .aes256GCM, info: infoBuffer.span(info.count))
            var message = output.mutableSpan(32)
            output.set(plaintext)
            let tag = sender.seal(&message, authenticating: aadBuffer.span(aad.count))
            return tag[0]
        case .cryptoKit:
            var sender = try! CryptoKit.HPKE.Sender(recipientKey: kitPublic, ciphersuite: .P256_SHA256_AES_GCM_256, info: infoData)
            let sealed = try! sender.seal(plaintextData, authenticating: aadData)
            return sealed.first!
        case .swiftCrypto:
            var sender = try! Crypto.HPKE.Sender(recipientKey: swiftPublic, ciphersuite: .P256_SHA256_AES_GCM_256, info: infoData)
            let sealed = try! sender.seal(plaintextData, authenticating: aadData)
            return sealed.first!
        case .boringSSL:
            let context = EVP_HPKE_CTX_new()!
            defer { EVP_HPKE_CTX_free(context) }
            var encapsulatedLength = 0
            precondition(EVP_HPKE_CTX_setup_sender(
                context, output.typed.advanced(by: 128), &encapsulatedLength, 128, EVP_hpke_p256_hkdf_sha256(),
                EVP_hpke_hkdf_sha256(), EVP_hpke_aes_256_gcm(), recipientPublicBuffer.typed, recipientPublic.count,
                infoBuffer.typed, info.count
            ) == 1)
            var length = 0
            precondition(EVP_HPKE_CTX_seal(context, output.typed, &length, 128, plaintextBuffer.typed, 32, aadBuffer.typed, aad.count) == 1)
            return output.first
        case .security, .commonCrypto, .awsLC:
            preconditionFailure("no HPKE")
        }
    }

    /// Sets a recipient up from the stored encapsulated key and opens the stored message: the plaintext in `output`.
    @inline(never)
    public func open(_ implementation: Implementation) -> UInt8 {
        switch implementation {
        case .bytes:
            var recipient = try! BytesCrypto.HPKE.Recipient(
                privateKey: ours, aead: .aes256GCM, info: infoBuffer.span(info.count), encapsulatedKey: encapsulatedBuffer.span(encapsulated.count)
            )
            UnsafeMutableRawBufferPointer(rebasing: output.pointer[0..<32]).copyMemory(from: UnsafeRawBufferPointer(rebasing: sealedBuffer.pointer[0..<32]))
            var message = output.mutableSpan(32)
            try! recipient.open(&message, authenticating: aadBuffer.span(aad.count), tag: sealedBuffer.span(48).extracting(32..<48))
        case .cryptoKit:
            var recipient = try! CryptoKit.HPKE.Recipient(privateKey: kitPrivate, ciphersuite: .P256_SHA256_AES_GCM_256, info: infoData, encapsulatedKey: encapsulatedData)
            let opened = try! recipient.open(sealedData, authenticating: aadData)
            opened.withUnsafeBytes { output.pointer.copyMemory(from: $0) }
        case .swiftCrypto:
            var recipient = try! Crypto.HPKE.Recipient(privateKey: swiftPrivate, ciphersuite: .P256_SHA256_AES_GCM_256, info: infoData, encapsulatedKey: encapsulatedData)
            let opened = try! recipient.open(sealedData, authenticating: aadData)
            opened.withUnsafeBytes { output.pointer.copyMemory(from: $0) }
        case .boringSSL:
            let context = EVP_HPKE_CTX_new()!
            defer { EVP_HPKE_CTX_free(context) }
            precondition(EVP_HPKE_CTX_setup_recipient(
                context, UnsafePointer(boringRecipient), EVP_hpke_hkdf_sha256(), EVP_hpke_aes_256_gcm(), encapsulatedBuffer.typed, encapsulated.count,
                infoBuffer.typed, info.count
            ) == 1)
            var length = 0
            precondition(EVP_HPKE_CTX_open(context, output.typed, &length, 128, sealedBuffer.typed, sealed.count, aadBuffer.typed, aad.count) == 1)
        case .security, .commonCrypto, .awsLC:
            preconditionFailure("no HPKE")
        }
        return output.first
    }

    public var openedPlaintext: [UInt8] { output.bytes(32) }
    public var expectedPlaintext: [UInt8] { plaintext }
}

/// A system root certificate: parsed (with the fields a chain check reads), and its self-signature checked.
public final class X509Contest: @unchecked Sendable {
    public let name: String
    let der: [UInt8]
    let derBuffer: Buffer
    let derData: CFData
    let boringKey: OpaquePointer

    /// `name`, from the system's roots (`security find-certificate`).
    public init(_ name: String) throws {
        self.name = name
        let pem = try ExternalTool.output("/usr/bin/security", ["find-certificate", "-c", name, "-p", "/System/Library/Keychains/SystemRootCertificates.keychain"])
        der = try X509Certificate.decodePEM(pem.span.bytes)[0]
        derBuffer = Buffer(der)
        derData = Data(der) as CFData
        var pointer: UnsafePointer<UInt8>? = UnsafePointer(derBuffer.typed)
        let certificate = d2i_X509(nil, &pointer, der.count)!
        boringKey = X509_get_pubkey(certificate)!
        X509_free(certificate)
    }

    deinit { EVP_PKEY_free(boringKey) }

    public var parseImplementations: [Implementation] { [.bytes, .security, .boringSSL] }
    public var verifyImplementations: [Implementation] { [.bytes, .boringSSL] }

    /// Parses the certificate and reads its validity's end year (what each library exposes cheaply).
    @inline(never)
    public func parse(_ implementation: Implementation) -> UInt8 {
        switch implementation {
        case .bytes:
            let certificate = try! X509Certificate(derEncoded: derBuffer.span(der.count))
            return UInt8(truncatingIfNeeded: certificate.notAfter.year &+ certificate.subjectPublicKeyInfo.byteCount)
        case .security:
            let certificate = SecCertificateCreateWithData(nil, derData)!
            return UInt8(truncatingIfNeeded: CFHash(certificate))
        case .boringSSL:
            var pointer: UnsafePointer<UInt8>? = UnsafePointer(derBuffer.typed)
            let certificate = d2i_X509(nil, &pointer, der.count)!
            let year = X509_get_version(certificate)
            X509_free(certificate)
            return UInt8(truncatingIfNeeded: year)
        default:
            preconditionFailure("no X.509 parser in \(implementation)")
        }
    }

    /// Parses the certificate and checks its self-signature.
    @inline(never)
    public func verify(_ implementation: Implementation) -> UInt8 {
        switch implementation {
        case .bytes:
            let certificate = try! X509Certificate(derEncoded: derBuffer.span(der.count))
            return certificate.isSigned(by: certificate) ? 1 : 0
        case .boringSSL:
            var pointer: UnsafePointer<UInt8>? = UnsafePointer(derBuffer.typed)
            let certificate = d2i_X509(nil, &pointer, der.count)!
            defer { X509_free(certificate) }
            // The key from the certificate just parsed, as Bytes takes it (a key prepared once kept BoringSSL's cached
            // Montgomery constants across iterations).
            return X509_verify(certificate, X509_get0_pubkey(certificate)) == 1 ? 1 : 0
        default:
            preconditionFailure("no X.509 verification in \(implementation)")
        }
    }
}

/// A P-256 public key's SubjectPublicKeyInfo, parsed from DER and from PEM.
public final class KeyParsingContest: @unchecked Sendable {
    let der: [UInt8]
    let derData: Data
    let derBuffer: Buffer
    let pem: String

    public init() {
        var raw = seededBytes(32, seed: 91)
        raw[0] &= 0x7F
        let key = try! BytesCrypto.P256.PrivateKey(rawRepresentation: raw.span.bytes).publicKey
        der = key.derRepresentation
        derData = Data(der)
        derBuffer = Buffer(der)
        pem = key.pemRepresentation
    }

    public var derImplementations: [Implementation] { [.bytes, .cryptoKit, .boringSSL, .swiftCrypto] }
    public var pemImplementations: [Implementation] { [.bytes, .cryptoKit, .swiftCrypto] }

    @inline(never)
    public func parseDER(_ implementation: Implementation) -> UInt8 {
        switch implementation {
        case .bytes: return (try! BytesCrypto.P256.PublicKey(derRepresentation: derBuffer.span(der.count))).x963Bytes[1]
        case .cryptoKit: return (try! CryptoKit.P256.Signing.PublicKey(derRepresentation: derData)).x963Representation[1]
        case .swiftCrypto: return (try! Crypto.P256.Signing.PublicKey(derRepresentation: derData)).x963Representation[1]
        case .boringSSL:
            var pointer: UnsafePointer<UInt8>? = UnsafePointer(derBuffer.typed)
            let key = d2i_PUBKEY(nil, &pointer, der.count)!
            EVP_PKEY_free(key)
            return 1
        default:
            preconditionFailure("no key parser in \(implementation)")
        }
    }

    @inline(never)
    public func parsePEM(_ implementation: Implementation) -> UInt8 {
        switch implementation {
        case .bytes: (try! BytesCrypto.P256.PublicKey(pemRepresentation: pem)).x963Bytes[1]
        case .cryptoKit: (try! CryptoKit.P256.Signing.PublicKey(pemRepresentation: pem)).x963Representation[1]
        case .swiftCrypto: (try! Crypto.P256.Signing.PublicKey(pemRepresentation: pem)).x963Representation[1]
        default:
            preconditionFailure("no PEM parser in \(implementation)")
        }
    }
}
