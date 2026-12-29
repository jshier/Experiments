internal import Bytes
internal import BytesBase64
internal import BytesCrypto
internal import Darwin
internal import FileBytes

/// macOS's own judgement of a server's certificates (when no roots are named, or with `--ca-native`): by its roots, and those an administrator added to the keychain.
///
/// The Security framework is loaded when it's first asked, not linked: every launch would pay for it.
enum SystemTrust {
    private typealias Object = UnsafeRawPointer
    private typealias MakeData = @convention(c) (Object?, UnsafePointer<UInt8>?, Int) -> Object?
    private typealias MakeArray = @convention(c) (Object?, UnsafePointer<Object?>?, Int, UnsafeRawPointer?) -> Object?
    private typealias MakeString = @convention(c) (Object?, UnsafePointer<UInt8>?, Int, UInt32, UInt8) -> Object?
    private typealias Release = @convention(c) (Object) -> Void
    private typealias MakeCertificate = @convention(c) (Object?, Object) -> Object?
    private typealias MakePolicy = @convention(c) (UInt8, Object?) -> Object?
    private typealias MakeTrust = @convention(c) (Object, Object, UnsafeMutablePointer<Object?>) -> Int32
    private typealias AllowFetching = @convention(c) (Object, UInt8) -> Int32
    private typealias Evaluate = @convention(c) (Object, UnsafeMutablePointer<Object?>?) -> UInt8

    private static let encodingUTF8: UInt32 = 0x0800_0100

    /// Whether macOS trusts `chain`, the server's own certificate first, to be `host`.
    static func trusts(_ chain: [[UInt8]], host: [UInt8]) -> Bool {
        let path = "/System/Library/Frameworks/Security.framework/Security"
        guard !chain.isEmpty, let library = unsafe dlopen(path, RTLD_LAZY | RTLD_LOCAL) else { return false }
        // (Never closed: it's the system's, in memory anyway.)
        func function<Function>(_ name: String, _: Function.Type) -> Function? {
            // Unsafe: the symbol taken for a function of the type written above. Safe: those are the headers' declarations, their
            // objects and Booleans written as what they are to C (pointers and bytes). CoreFoundation comes with Security.
            unsafe dlsym(library, name).map { unsafe unsafeBitCast($0, to: Function.self) }
        }
        guard let makeData = unsafe function("CFDataCreate", MakeData.self), let makeArray = unsafe function("CFArrayCreate", MakeArray.self),
              let makeString = unsafe function("CFStringCreateWithBytes", MakeString.self), let release = unsafe function("CFRelease", Release.self),
              let makeCertificate = unsafe function("SecCertificateCreateWithData", MakeCertificate.self),
              let makePolicy = unsafe function("SecPolicyCreateSSL", MakePolicy.self),
              let makeTrust = unsafe function("SecTrustCreateWithCertificates", MakeTrust.self),
              let allowFetching = unsafe function("SecTrustSetNetworkFetchAllowed", AllowFetching.self),
              let evaluate = unsafe function("SecTrustEvaluateWithError", Evaluate.self),
              let arrayCallbacks = unsafe dlsym(library, "kCFTypeArrayCallBacks") else { return false }

        // Unsafe, all below: C calls on objects. Safe: each is one the calls returned and still owned here (released together at the
        // end, whichever way that comes), the bytes given with them are arrays' own with their counts and are copied by the calls,
        // and the array holds as many pointers as it's told.
        var owned: [Object] = unsafe []
        defer { for unsafe object in unsafe owned { unsafe release(object) } }
        func own(_ object: Object?) -> Object? {
            if let object = unsafe object { unsafe owned.append(object) }
            return unsafe object
        }
        var certificates: [Object?] = unsafe []
        for der in chain {
            guard let data = unsafe own(makeData(nil, der, der.count)), let certificate = unsafe own(makeCertificate(nil, data)) else { return false }
            unsafe certificates.append(certificate)
        }
        guard let name = unsafe own(makeString(nil, host, host.count, encodingUTF8, 0)), let policy = unsafe own(makePolicy(1, name)),
              let array = unsafe own(makeArray(nil, certificates, certificates.count, arrayCallbacks)) else { return false }
        var trust: Object?
        guard unsafe makeTrust(array, policy, &trust) == 0, let trust = unsafe own(trust) else { return false }
        // Nothing is fetched: a server must send its whole chain, as for the roots of a file.
        guard unsafe allowFetching(trust, 0) == 0 else { return false }
        return unsafe evaluate(trust, nil) != 0
    }
}

extension TLSOptions {
    /// Whether the server's key is the one pinned, if one is, by what the pin's file says now: a server that sent no certificate has none.
    func checkPin(_ chain: [[UInt8]]) throws(Connection.CertificateRefusal) {
        guard pinnedKey.isEmpty || chain.first.map(PinnedKey(text: pinnedKey).matches) ?? false else {
            throw Connection.CertificateRefusal(reason: TransferError(.pinnedKeyMismatch, "SSL: public key does not match pinned public key"), alert: .badCertificate)
        }
    }
}

/// `--pinnedpubkey`: the server's key must be one of these, whatever is thought of its certificate.
struct PinnedKey {
    /// `sha256//BASE64[;sha256//BASE64]…`, or the path of a file with the key, PEM or DER.
    var text: [UInt8]

    /// curl's limit for the file.
    private static let maximumFileByteCount = 1 << 20

    /// - Parameter certificate: The server's own, as DER.
    func matches(_ certificate: [UInt8]) -> Bool {
        guard let certificate = try? X509Certificate(derEncoded: certificate.span.bytes) else { return false }
        let key = [UInt8](copying: certificate.subjectPublicKeyInfo), prefix = [UInt8]("sha256//".utf8)
        guard text.starts(with: prefix) else { return matchesFile(key) }
        let digest = SHA256.hash(key.span.bytes)
        let hash = Base64.encodedString(digest.span.bytes).utf8
        for entry in text.split(separator: UInt8(ascii: ";")) {
            guard entry.starts(with: prefix) else { return false }
            if entry.dropFirst(prefix.count).elementsEqual(hash) { return true }
        }
        return false
    }

    private func matchesFile(_ key: [UInt8]) -> Bool {
        // (curl asks for the size by seeking, which a pipe can't do.)
        guard let file = try? FileDescriptorOwner(opening: text, O_RDONLY), lseek(file.descriptor, 0, SEEK_SET) == 0 else { return false }
        var contents: [UInt8] = []
        do { try FileIO.readAll(file.descriptor, limit: Self.maximumFileByteCount, into: &contents) } catch { return false }
        if contents == key { return true }
        return (try? PEM.decode(String(decoding: contents, as: UTF8.self), label: "PUBLIC KEY")) == key
    }
}
