import BytesCrypto

extension TLSSignatureScheme {
    /// How a signature of this scheme is checked. (The salt of PSS is as long as the hash: RFC 8446, 4.2.3.)
    var verification: VerificationKey.Algorithm {
        switch self {
        case .ecdsaP256SHA256, .ecdsaP384SHA384, .ecdsaP521SHA512: .ecdsa(digestAlgorithm.hashAlgorithm)
        case .rsaPSSSHA256, .rsaPSSSHA384, .rsaPSSSHA512, .rsaPSSKeySHA256, .rsaPSSKeySHA384, .rsaPSSKeySHA512:
            .rsaPSS(RSA.PSSParameters(digestAlgorithm: digestAlgorithm))
        case .rsaPKCS1SHA256, .rsaPKCS1SHA384, .rsaPKCS1SHA512: .rsaPKCS1(digestAlgorithm)
        case .ed25519: .ed25519
        }
    }
}
