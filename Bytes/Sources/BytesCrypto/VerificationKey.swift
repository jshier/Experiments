internal import Bytes

/// A certificate's public key of any kind here, and what it says of a signature.
///
/// It only parses and verifies. Which algorithms are good enough, whether a curve goes with a hash, and what to tell the other side are its users' to
/// say, each by its own protocol: X.509 (``X509Certificate/isSigned(by:)``), TLS 1.3, and TLS 1.2.
package enum VerificationKey: Sendable, Equatable {
    case p256(P256.PublicKey)
    case p384(P384.PublicKey)
    case p521(P521.PublicKey)
    case rsa(RSA.PublicKey)
    /// One of more than 4,096 bits.
    case largeRSA(RSA.LargePublicKey)
    case ed25519(Ed25519.PublicKey)

    /// How a signature is made.
    package enum Algorithm {
        /// ECDSA, whatever the curve, over the hash's digest; the signature is DER.
        case ecdsa(HashAlgorithm)
        case rsaPKCS1(RSA.DigestAlgorithm)
        case rsaPSS(RSA.PSSParameters)
        case ed25519
    }

    /// The key of `certificate`; nil if it's malformed, or of a kind or on a curve that isn't here.
    package init?(certificate: borrowing X509Certificate) {
        do throws(BytesError) {
            switch certificate.publicKeyAlgorithm {
            case .ecPublicKey:
                switch certificate.namedCurve {
                case .prime256v1: self = try .p256(P256.PublicKey(x963Representation: certificate.publicKey))
                case .secp384r1: self = try .p384(P384.PublicKey(x963Representation: certificate.publicKey))
                case .secp521r1: self = try .p521(P521.PublicKey(x963Representation: certificate.publicKey))
                default: return nil
                }
            case .rsaEncryption, .rsassaPSS:
                do throws(BytesError) { self = try .rsa(RSA.PublicKey(certificate: certificate)) } catch { self = try .largeRSA(RSA.LargePublicKey(certificate: certificate)) }
            case .ed25519: self = try .ed25519(Ed25519.PublicKey(certificate: certificate))
            default: return nil
            }
        } catch {
            return nil
        }
    }

    /// Whether `signature` is this key's over `message`.
    ///
    /// - Returns: `false` too for a signature that's malformed, and for an algorithm of another kind of key.
    package func isValidSignature(_ signature: RawSpan, for message: RawSpan, _ algorithm: Algorithm) -> Bool {
        switch (self, algorithm) {
        case let (.p256(key), .ecdsa(hash)):
            guard let value = try? P256.Signature(derRepresentation: signature) else { return false }
            let digest = hash.hash(message)
            return key.isValidSignature(value, digest: digest.bytes)
        case let (.p384(key), .ecdsa(hash)):
            guard let value = try? P384.Signature(derRepresentation: signature) else { return false }
            let digest = hash.hash(message)
            return key.isValidSignature(value, digest: digest.bytes)
        case let (.p521(key), .ecdsa(hash)):
            guard let value = try? P521.Signature(derRepresentation: signature) else { return false }
            let digest = hash.hash(message)
            return key.isValidSignature(value, digest: digest.bytes)
        case let (.rsa(key), .rsaPKCS1(digestAlgorithm)):
            return key.isValidSignature(signature, for: message, digestAlgorithm: digestAlgorithm)
        case let (.rsa(key), .rsaPSS(parameters)):
            return key.isValidPSSSignature(signature, for: message, parameters: parameters)
        case let (.largeRSA(key), .rsaPKCS1(digestAlgorithm)):
            return key.isValidSignature(signature, for: message, digestAlgorithm: digestAlgorithm)
        case let (.largeRSA(key), .rsaPSS(parameters)):
            return key.isValidPSSSignature(signature, for: message, parameters: parameters)
        case let (.ed25519(key), .ed25519):
            return key.isValidSignature(signature, for: message)
        default:
            return false
        }
    }
}
