internal import Bytes
public import BytesCrypto
internal import BytesTLS
internal import Darwin
internal import FileBytes

/// `-E`, `--key`, `--pass`: where the client's own certificate and its key are.
public struct ClientCertificate: Sendable, Equatable {
    /// The certificate's file, with those that lead to the root after it, and the key's: empty for the certificate's.
    public var file: [UInt8]
    public var keyFile: [UInt8] = []
    /// `--cert-type`, `--key-type`: `PEM`, `DER`, or `P12` (PKCS #12: both in one file).
    public var type = "PEM", keyType = "PEM"
    /// What the key is encrypted with. (Cleared when the last copy of this goes: every connection made with it has one.)
    public var password: SecretBytes?

    public init(file: [UInt8]) { self.file = file }

    /// The certificate and the key, for the handshake.
    ///
    /// - Parameter files: Reads them, and takes them down.
    func load(reading files: inout SourceFiles) throws(TransferError) -> TLSClientIdentity {
        let name = String(decoding: file, as: UTF8.self)
        guard type.uppercased() != "P12" else { return try loadPKCS12(name, reading: &files) }
        guard type.uppercased() == "PEM" || type.uppercased() == "DER" else { throw TransferError(.badArgument, "not supported file type '\(type)' for certificate") }
        let kind = type.uppercased() == "PEM" ? "PEM" : "ASN1"
        var chain: [[UInt8]] = []
        var contents = files.contents(of: file)
        // (The key may be in it, in the clear; in DER it can't be.)
        defer { if kind == "PEM", contents != nil { secureZero(&contents!) } }
        if let contents, kind == "PEM" { chain = (try? X509Certificate.decodePEM(contents.span.bytes)) ?? [] } else if let contents { chain = [contents] }
        guard let own = chain.first, (try? X509Certificate(derEncoded: own.span.bytes)) != nil else {
            let reason = contents == nil ? "\(name) can't be read" : "no certificate"
            throw TransferError(.certificateProblem, "could not load \(kind) client certificate from \(name), \(reason), (no key found, wrong passphrase, or wrong file format?)")
        }
        return try identity(chain, reading: &files)
    }

    /// The identity of a certificate and those after it, with the key from its own file.
    private func identity(_ chain: [[UInt8]], reading files: inout SourceFiles) throws(TransferError) -> TLSClientIdentity {
        // (Without a file of its own, the key is in the certificate's, and of its type.)
        let keyPath = keyFile.isEmpty ? file : keyFile, keyType = keyFile.isEmpty ? type : keyType
        guard keyType.uppercased() != "P12" else { throw TransferError(.certificateProblem, "file type P12 for private key not supported") }
        guard keyType.uppercased() == "PEM" || keyType.uppercased() == "DER" else { throw TransferError(.badArgument, "not supported file type for private key") }
        var bytes = files.contents(of: keyPath) ?? []
        defer { secureZero(&bytes) }
        let unusableKey = TransferError(.badArgument, "unable to set private key file: '\(String(decoding: keyPath, as: UTF8.self))' type \(self.keyType)")
        let key: TLSClientIdentity.PrivateKey
        do throws(BytesError) {
            if keyType.uppercased() == "DER" {
                key = try TLSClientIdentity.PrivateKey(derRepresentation: bytes.span.bytes)
            } else if let password {
                key = try password.withBytes { password throws(BytesError) in try TLSClientIdentity.PrivateKey(pem: bytes.span.bytes, password: password) }
            } else {
                key = try TLSClientIdentity.PrivateKey(pem: bytes.span.bytes)
            }
        } catch {
            throw unusableKey
        }
        // (Another certificate's key is one that can't be set, to OpenSSL.)
        guard let identity = try? TLSClientIdentity(certificateChain: chain, key: key) else { throw unusableKey }
        return identity
    }

    /// A PKCS #12 file's identity: the certificate that's the first key's, then the others.
    private func loadPKCS12(_ name: String, reading files: inout SourceFiles) throws(TransferError) -> TLSClientIdentity {
        guard var contents = files.contents(of: file) else { throw TransferError(.certificateProblem, "could not open PKCS12 file '\(name)'") }
        // (The key may be in it in the clear.)
        defer { secureZero(&contents) }
        var bundle: PKCS12
        do throws(BytesError) {
            if let password {
                bundle = try password.withBytes { password throws(BytesError) in try PKCS12(contents.span.bytes, password: password) }
            } else {
                bundle = try PKCS12(contents.span.bytes, password: nil)
            }
        } catch {
            guard error == .mismatch else { throw TransferError(.certificateProblem, "error reading PKCS12 file '\(name)'") }
            throw TransferError(.certificateProblem, "could not parse PKCS12 file, check password, OpenSSL error error:11800071:PKCS12 routines::mac verify failure")
        }
        defer { bundle.clearPrivateKeys() }
        let noCertificate = TransferError(.certificateProblem, "could not load PKCS12 client certificate, OpenSSL error error:0A0C0102:SSL routines::passed a null parameter")
        guard let bytes = bundle.privateKeys.first else { throw noCertificate }
        guard let key = try? TLSClientIdentity.PrivateKey(derRepresentation: bytes.span.bytes) else {
            throw TransferError(.certificateProblem, "unable to use private key from PKCS12 file '\(name)'")
        }
        for index in bundle.certificates.indices {
            guard (try? TLSClientIdentity(certificateChain: [bundle.certificates[index]], key: key)) != nil else { continue }
            var chain = bundle.certificates
            chain.insert(chain.remove(at: index), at: 0)
            guard let own = try? TLSClientIdentity(certificateChain: chain, key: key) else { break }
            // (`--key` as well: that one is used.)
            guard !keyFile.isEmpty, keyType.uppercased() != "P12" else { return own }
            return try identity(chain, reading: &files)
        }
        throw noCertificate
    }
}
