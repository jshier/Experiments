internal import Bytes
internal import BytesCrypto
internal import Darwin
internal import HTTPBytes

/// How far a server may act for the user who shows who they are by Negotiate (`--delegation`), with a ticket of theirs that goes along.
public enum CredentialDelegation: Sendable {
    case never
    /// If the realm says that the server may be trusted with it.
    case byPolicy
    case always
}

/// What ``AuthenticationSchemes/negotiate`` goes by.
public struct NegotiationOptions: Sendable {
    /// What the service is called in the realm, before the host's name (`--service-name`); empty for `HTTP`.
    public var serviceName: [UInt8] = []
    public var delegation = CredentialDelegation.never

    public init() {}
}

/// Who it's shown to: a service on a host with a name. (An address is nobody's in any realm.)
struct NegotiationTarget: Equatable, Sendable {
    /// `HTTP@host`.
    let service: [UInt8]
    let delegation: CredentialDelegation

    /// - Returns: `nil` for an address.
    init?(_ options: NegotiationOptions, _ url: borrowing HTTPURL) {
        guard url.hostKind == .registeredName else { return nil }
        service = (options.serviceName.isEmpty ? [UInt8]("HTTP".utf8) : options.serviceName) + [UInt8(ascii: "@")] + [UInt8](copying: url.host)
        delegation = options.delegation
    }
}

/// Negotiate (RFC 4559) with one service: the tokens that say who's asking, by the tickets the user has of their Kerberos realm.
///
/// It's macOS's GSS framework that makes them, in its words SPNEGO (RFC 4178). It's loaded when it's first asked, not linked: every launch would pay for it. Asking may take as long as the realm's
/// server takes to answer, for the first ticket to a service.
///
/// A class: the framework changes its context in place. One thread at a time has it (``Authentication``).
@safe
final class Negotiation {
    /// Why there's no token, in the framework's words.
    struct Failure: Error {
        let words: String
    }

    /// The framework's own, never looked into here.
    private typealias Object = UnsafeMutableRawPointer
    private typealias ImportName = @convention(c) (UnsafeMutablePointer<UInt32>, UnsafeRawPointer, UnsafeRawPointer, UnsafeMutablePointer<Object?>) -> UInt32
    private typealias InitContext = @convention(c) (
        UnsafeMutablePointer<UInt32>, Object?, UnsafeMutablePointer<Object?>, Object?, UnsafeRawPointer, UInt32, UInt32, UnsafeRawPointer?, UnsafeRawPointer?,
        UnsafeMutablePointer<Object?>?, UnsafeMutableRawPointer, UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?
    ) -> UInt32
    private typealias DisplayStatus = @convention(c) (UnsafeMutablePointer<UInt32>, UInt32, Int32, UnsafeRawPointer?, UnsafeMutablePointer<UInt32>, UnsafeMutableRawPointer) -> UInt32
    private typealias ReleaseBuffer = @convention(c) (UnsafeMutablePointer<UInt32>, UnsafeMutableRawPointer) -> UInt32
    private typealias ReleaseName = @convention(c) (UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<Object?>) -> UInt32
    private typealias DeleteContext = @convention(c) (UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<Object?>, UnsafeMutableRawPointer?) -> UInt32

    /// `gss_buffer_desc`: what the framework is given, and what it gives, in memory of its own.
    @unsafe
    private struct Buffer {
        var byteCount = 0
        var address: UnsafeMutableRawPointer?
    }

    /// Unsafe, all of it: functions and objects of C's. Safe: the types above are the headers' declarations, objects and structures written as the pointers they are to C.
    @unsafe
    private struct Framework {
        let importName: ImportName, initContext: InitContext, displayStatus: DisplayStatus
        let releaseBuffer: ReleaseBuffer, releaseName: ReleaseName, deleteContext: DeleteContext
        /// The kind of a name that's `service@host`, and SPNEGO's own.
        let hostService: UnsafeRawPointer, mechanism: UnsafeRawPointer

        init?() {
            // (Never closed: it's the system's, and there for the next request.)
            guard let library = unsafe dlopen("/System/Library/Frameworks/GSS.framework/GSS", RTLD_LAZY | RTLD_LOCAL) else { return nil }
            func function<Function>(_ name: String, _: Function.Type) -> Function? { unsafe dlsym(library, name).map { unsafe unsafeBitCast($0, to: Function.self) } }
            guard let importName = unsafe function("gss_import_name", ImportName.self), let initContext = unsafe function("gss_init_sec_context", InitContext.self),
                  let displayStatus = unsafe function("gss_display_status", DisplayStatus.self), let releaseBuffer = unsafe function("gss_release_buffer", ReleaseBuffer.self),
                  let releaseName = unsafe function("gss_release_name", ReleaseName.self), let deleteContext = unsafe function("gss_delete_sec_context", DeleteContext.self),
                  let hostService = unsafe dlsym(library, "__gss_c_nt_hostbased_service_oid_desc"), let mechanism = unsafe dlsym(library, "__gss_spnego_mechanism_oid_desc") else { return nil }
            unsafe (self.importName, self.initContext, self.displayStatus) = (importName, initContext, displayStatus)
            unsafe (self.releaseBuffer, self.releaseName, self.deleteContext) = (releaseBuffer, releaseName, deleteContext)
            unsafe (self.hostService, self.mechanism) = (UnsafeRawPointer(hostService), UnsafeRawPointer(mechanism))
        }
    }

    private let framework: Framework
    private let service: [UInt8]
    private let flags: UInt32
    private var name: Object?, context: Object?

    init(_ target: NegotiationTarget) throws(Failure) {
        guard let framework = unsafe Framework() else { throw Failure(words: "The GSS framework can't be loaded") }
        unsafe self.framework = unsafe framework
        service = target.service
        // (As curl: GSS_C_MUTUAL_FLAG, that the service may say who it is, too, and GSS_C_REPLAY_FLAG, that a token sent twice is refused.)
        flags = 2 | 4 | (target.delegation == .always ? 1 : target.delegation == .byPolicy ? 32768 : 0)
        unsafe (name, context) = (nil, nil)
        var minor: UInt32 = 0, imported: Object?
        let status = target.service.withUnsafeBytes { bytes in
            // Unsafe: the framework reads the name. Safe: it's told its size, and copies it.
            var buffer = unsafe Buffer(byteCount: bytes.count, address: UnsafeMutableRawPointer(mutating: bytes.baseAddress))
            return unsafe framework.importName(&minor, &buffer, framework.hostService, &imported)
        }
        unsafe name = unsafe imported
        guard status >> 16 == 0 else { throw failure("gss_import_name", status) }
    }

    deinit {
        // Unsafe: both objects are given back. Safe: they're this one's alone, and nobody uses them any more; neither function minds one that isn't there.
        var minor: UInt32 = 0
        _ = unsafe framework.deleteContext(&minor, &context, nil)
        if unsafe name != nil { _ = unsafe framework.releaseName(&minor, &name) }
    }

    /// The next token for the service.
    ///
    /// - Parameter answer: What it said to the last one; empty for the first.
    /// - Returns: `nil` if nothing more is to be said.
    func nextToken(after answer: [UInt8] = []) throws(Failure) -> SecretBytes? {
        var minor: UInt32 = 0, output = unsafe Buffer()
        let status = answer.withUnsafeBytes { bytes in
            // Unsafe: the framework reads the answer, and writes its context and the token's place. Safe: it's told the answer's size, and the rest is this function's and this object's.
            var input = unsafe Buffer(byteCount: bytes.count, address: UnsafeMutableRawPointer(mutating: bytes.baseAddress))
            return withUnsafePointer(to: &input) { input in
                unsafe framework.initContext(&minor, nil, &context, name, framework.mechanism, flags, 0, nil, answer.isEmpty ? nil : UnsafeRawPointer(input), nil, &output, nil, nil)
            }
        }
        defer {
            // Unsafe: the token's memory, written to and given back. Safe: it's this function's from the call on, of the size it was given with.
            if let address = unsafe output.address { _ = unsafe memset_s(address, output.byteCount, 0, output.byteCount) }
            _ = unsafe framework.releaseBuffer(&minor, &output)
        }
        // (The upper half is for errors: a context that's to go on, and one that's done, have none.)
        guard status >> 16 == 0 else { throw failure("gss_init_sec_context", status) }
        guard let address = unsafe output.address, unsafe output.byteCount > 0 else { return nil }
        return unsafe SecretBytes(copying: RawSpan(_unsafeStart: address, byteCount: output.byteCount))
    }

    /// What the framework says of a failure.
    private func failure(_ function: String, _ status: UInt32) -> Failure {
        var minor: UInt32 = 0, more: UInt32 = 0, text = unsafe Buffer(), words = "error \(status)"
        // Unsafe: the framework writes where its words are. Safe: they're read with the size it gives, and given back.
        if unsafe framework.displayStatus(&minor, status, 1, nil, &more, &text) == 0, let address = unsafe text.address {
            words = unsafe String(decoding: RawSpan(_unsafeStart: address, byteCount: text.byteCount).trimmingASCIIBlanks(), as: UTF8.self)
            _ = unsafe framework.releaseBuffer(&minor, &text)
        }
        return Failure(words: "\(function)() failed for \(String(decoding: service, as: UTF8.self)): \(words)")
    }
}
