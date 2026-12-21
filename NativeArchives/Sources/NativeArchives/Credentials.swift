/// What an archive can need from the user before it opens. (Moved from the Nunarchiver app, 2026-11-27.)
public enum CredentialKind: Hashable, Sendable {
    /// A password: an encrypted ZIP (ZipCrypto, WinZip AES), or an `.aea` of the password profile.
    case password
    /// An `.aea`'s 32-byte symmetric key, as `aea -key-value` takes it (hex or `base64:…`).
    case key
    /// The public key of whoever signed an `.aea` that carries no certificate chain (a PEM, or the X9.63 point in hex
    /// or `base64:…`). Not a secret, but the archive can't be verified or read without it.
    case signingPublicKey
    /// The P-256 private key an `.aea` of profile 3 or 4 is encrypted for, as `aea -recipient-priv` takes it: a PEM
    /// (SEC1 `EC PRIVATE KEY` or PKCS #8 `PRIVATE KEY`; its line breaks may be spaces or gone, as a one-line field
    /// leaves a pasted one), or the 32-byte scalar in hex or `base64:…`. A secret, like the symmetric key.
    case recipientPrivateKey
}

/// What the user has entered for an archive so far, by kind.
public struct ArchiveCredentials: Equatable, Sendable {
    public var values: [CredentialKind: String] = [:]

    public init(values: [CredentialKind: String] = [:]) {
        self.values = values
    }

    public subscript(kind: CredentialKind) -> String? {
        get { values[kind] }
        set { values[kind] = newValue }
    }
}

/// An archive can't be opened without `kind`. `isRetry`: one was given and didn't work.
public struct CredentialRequest: Equatable, Error, Sendable {
    public var kind: CredentialKind
    public var isRetry = false

    public init(kind: CredentialKind, isRetry: Bool = false) {
        self.kind = kind
        self.isRetry = isRetry
    }
}
