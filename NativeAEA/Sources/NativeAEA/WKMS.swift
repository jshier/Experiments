import Bytes
import BytesBase64
import BytesCrypto
import BytesJSON
import Disk
import Foundation

/// The key of an iOS IPSW's encrypted disk image (`.dmg.aea`, profile 1), from its auth data.
///
/// The auth data's `com.apple.wkms.fcs-response` is JSON: `enc-request`, an HPKE encapsulated key (a P-256 point),
/// and `wrapped-key`, the archive's 32-byte key sealed to it (48 bytes with the tag). The private key that opens
/// it is published at `com.apple.wkms.fcs-key-url` (a PEM file). The suite is DHKEM(P-256, HKDF-SHA256), HKDF-SHA256,
/// AES-256-GCM, base mode, empty info (blacktop/ipsw's `pkg/aea`).
public enum WKMS {
    /// What a disk image's auth data holds.
    public struct Request: Sendable {
        /// Where the private key is published.
        public var keyURL: URL?
        public var encapsulatedKey: [UInt8]
        public var wrappedKey: [UInt8]
    }

    /// The request in an archive's auth data, or `nil` if it has none.
    public static func request(in prologue: AEAPrologue) throws(AEAError) -> Request? {
        guard let entries = prologue.authDataEntries,
              let response = entries.first(where: { $0.key == "com.apple.wkms.fcs-response" })
        else { return nil }
        // A JSON object of string members, NUL-terminated in the auth data. Other members are ignored.
        // Strict Base64 (BytesBase64): padded, unused bits zero. (Foundation's `Data(base64Encoded:)`, used before,
        // also took nonzero unused bits.)
        let json = Array(response.value.prefix { $0 != 0 })
        guard let members = try? stringMembers(json.span.bytes),
              let encRequest = members["enc-request"], let wrappedKey = members["wrapped-key"],
              let encapsulated = try? Base64.decodedBytes(encRequest),
              let wrapped = try? Base64.decodedBytes(wrappedKey)
        else { throw .invalidHeader("com.apple.wkms.fcs-response") }
        // Foundation's `URL(string:)` only checks and holds the address for `Request.keyURL` (its public type):
        // fetching is the caller's.
        let url = entries.first(where: { $0.key == "com.apple.wkms.fcs-key-url" })
            .flatMap { URL(string: String(decoding: $0.value.prefix { $0 != 0 }, as: UTF8.self)) }
        return Request(keyURL: url, encapsulatedKey: encapsulated, wrappedKey: wrapped)
    }

    /// The members of a JSON object whose values are all strings, by name: the one shape a response has.
    ///
    /// The object has two members; no more than 64 are read, so that a stranger's can't take much memory.
    ///
    /// - Throws: As ``BytesJSON/JSONValue/init(parsing:maximumDepth:maximumValueCount:invalidText:)`` for what isn't JSON or UTF-8, another value than a
    ///   string in the object, or too many; ``BytesError/invalidValue`` for anything but an object of strings, and for a name that comes twice.
    package static func stringMembers(_ text: RawSpan) throws(BytesError) -> [String: String] {
        // (The object is a value itself.)
        guard let object = try JSONValue(parsing: text, maximumDepth: 1, maximumValueCount: 1 + 64).object else { throw .invalidValue }
        var members: [String: String] = [:]
        for member in object.members {
            guard let value = member.value.string, members.updateValue(value, forKey: member.name) == nil else { throw .invalidValue }
        }
        return members
    }

    /// Opens the wrapped key with the published private key (PEM).
    ///
    /// The key is cleared when its last copy goes; `privateKeyPEM`, a `String`, can't be.
    public static func key(_ request: Request, privateKeyPEM: String) throws(AEAError) -> AEADecryptionKey {
        guard var privateKey = try? P256.PrivateKey(pemRepresentation: privateKeyPEM) else {
            throw .missingKey("a P-256 private key (PEM) for the WKMS request")
        }
        defer { privateKey.wipe() }
        // BytesCrypto's HPKE: DHKEM(P-256, HKDF-SHA256), HKDF-SHA256, AES-256-GCM, empty info and associated data.
        guard var recipient = try? HPKE.Recipient(
            privateKey: privateKey, aead: .aes256GCM, info: RawSpan(), encapsulatedKey: request.encapsulatedKey.span.bytes
        ), var key = try? recipient.open(request.wrappedKey.span.bytes, authenticating: RawSpan())
        else { throw .missingKey("the private key that opens this archive's WKMS request") }
        return .symmetric(SecretBytes(clearing: &key))
    }
}

public extension AEAArchive {
    /// Reads an archive's prologue without opening it: its profile and auth data, to find what decrypts it.
    static func prologue(at path: FilePath) throws(AEAError) -> AEAPrologue {
        let file = try open(path)
        defer { file.close() }
        return try readPrologue(file)
    }

    /// ``prologue(at:)`` for an archive the caller opened: a split one's parts.
    static func prologue(of file: InputFile) throws(AEAError) -> AEAPrologue {
        try readPrologue(file)
    }
}
