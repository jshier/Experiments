internal import Disk
public import Foundation
public import NativeAEA

// Foundation's `URL` for NativeAEA, in a module of its own: Foundation costs every launch of a tool that links it.

public extension AEAArchive {
    /// Opens and verifies an archive.
    convenience init(url: URL, signingKey: AEASigningKey = .certificateChain, decryptionKey: AEADecryptionKey? = nil) throws(AEAError) {
        try self.init(path: FilePath(url.path(percentEncoded: false)), signingKey: signingKey, decryptionKey: decryptionKey)
    }
}

public extension AEASigningKey {
    /// Reads a public key from a PEM (`-----BEGIN PUBLIC KEY-----`) or raw X9.63 file, as `aea -sign-pub` takes.
    static func publicKey(contentsOf url: URL) throws(AEAError) -> AEASigningKey {
        try publicKey(contentsOf: FilePath(url.path(percentEncoded: false)))
    }
}

public extension AEADecryptionKey {
    /// A recipient private key from a PEM file (SEC1 `EC PRIVATE KEY` or PKCS #8 `PRIVATE KEY`), as `aea
    /// -recipient-priv` takes it, or a raw 32-byte scalar.
    static func recipientPrivateKey(contentsOf url: URL) throws(AEAError) -> AEADecryptionKey {
        try recipientPrivateKey(contentsOf: FilePath(url.path(percentEncoded: false)))
    }
}
