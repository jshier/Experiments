public import BytesCrypto

/// Why a TLS connection failed.
public enum TLSClientError: Error, Equatable, Sendable {
    /// The peer broke the protocol, its data didn't authenticate, or its certificate was refused: the alert this side
    /// sends, and what it's about.
    case failed(TLSFailure)
    /// The peer ended the connection with this alert (`closeNotify` for one that closed it during the handshake).
    case peerAlert(TLSAlert)
    /// The server has none of the versions offered: it chose an older one, or answered with a `protocol_version` alert.
    case unsupportedServerVersion
    /// The transport ended without `close_notify`: what was received may be cut short.
    case truncated

    /// The alert to send the peer, or nil where none is (the peer's own alert, or no peer left).
    public var alertToSend: TLSAlert? {
        switch self {
        case let .failed(failure): failure.alert
        case .unsupportedServerVersion: .protocolVersion
        case .peerAlert, .truncated: nil
        }
    }
}

/// What this side ended a connection for: the alert that the server is told, which is one of a few for all there is that can be wrong, and the reason, for whoever
/// wants to know what to do about it.
public struct TLSFailure: Error, Hashable, Sendable {
    /// What the server is told.
    public let alert: TLSAlert
    /// What was wrong.
    public let reason: Reason

    /// A failure with `alert`, for `reason`; without one for what the alert mostly stands for.
    public init(_ alert: TLSAlert, _ reason: Reason? = nil) {
        self.alert = alert
        self.reason = reason ?? alert.usualReason
    }

    /// What can be wrong. `description` is a sentence for each.
    public enum Reason: Sendable, CaseIterable {
        /// The first bytes aren't a TLS record's: a server of something else, HTTP without TLS mostly.
        case notTLS
        /// A message, or a record, that doesn't belong where it came.
        case unexpectedMessage
        /// A message that can't be read.
        case malformedMessage
        /// A record that's longer than it may be.
        case recordTooLarge
        /// A record that doesn't authenticate: changed on the way, or sealed with other keys.
        case decryption
        /// A choice of the server's that wasn't offered, or that's forbidden: a cipher suite, a session, an application protocol.
        case illegalParameter
        /// An extension that wasn't asked for, or one that has to be there and isn't.
        case extensions
        /// None of the application protocols offered, where there has to be one (QUIC).
        case applicationProtocol
        /// TLS 1.2 from a server that says it has TLS 1.3: someone took that from what was offered.
        case downgrade
        /// TLS 1.2 from a server without secure renegotiation (RFC 5746).
        case insecureRenegotiation
        /// A key exchange in a group that wasn't offered, or a key that isn't one.
        case keyExchange
        /// The server's certificate isn't X.509's DER.
        case certificateForm
        /// The server's certificate has a key usage without `digitalSignature` (``TLSClientConfiguration/serverKeyUsage``).
        case certificateKeyUsage
        /// The server's certificate has a key of a kind, on a curve, or of a size there's nothing here to check signatures with.
        case certificateKey
        /// A signature with an algorithm that wasn't offered, or that isn't the certificate's key's.
        case signatureAlgorithm
        /// A signature that isn't by the certificate's key: the server doesn't have it.
        case signature
        /// The server's Finished is wrong: the two sides have seen different handshakes, or have different keys.
        case finished
        /// The caller refused the server's certificate (``TLSClientConnection/rejectCertificate(_:)``).
        case certificateRefused
        /// The caller closed the connection before the handshake was over.
        case closed
        /// Something else: the alert says what there's to say.
        case other
    }
}

extension TLSFailure: CustomStringConvertible {
    /// The reason's sentence, without a capital or a full stop.
    public var description: String { reason == .other ? "the handshake failed (\(alert))" : reason.description }
}

extension TLSFailure.Reason: CustomStringConvertible {
    public var description: String {
        switch self {
        case .notTLS: "the server doesn't answer with TLS (is it a port without it?)"
        case .unexpectedMessage: "the server sent a message that doesn't belong there"
        case .malformedMessage: "the server sent a message that can't be read"
        case .recordTooLarge: "the server sent a record longer than TLS allows"
        case .decryption: "a record from the server can't be decrypted: it was changed on the way, or has other keys"
        case .illegalParameter: "the server chose something that wasn't offered, or isn't allowed"
        case .extensions: "the server's extensions don't fit what was offered"
        case .applicationProtocol: "the server has none of the application protocols offered"
        case .downgrade: "the server has a newer version of TLS than it was asked for: something in between changes what's sent"
        case .insecureRenegotiation: "the server doesn't have secure renegotiation (RFC 5746)"
        case .keyExchange: "the server's key exchange is in a group that wasn't offered, or its key is invalid"
        case .certificateForm: "the server's certificate is malformed"
        case .certificateKeyUsage: "the server's certificate isn't for signatures: its key usage has no digitalSignature"
        case .certificateKey: "the server's certificate has a key of a kind or size that isn't supported"
        case .signatureAlgorithm: "the server signed with an algorithm that wasn't offered, or that isn't its certificate's"
        case .signature: "the server's signature is wrong: it doesn't have its certificate's key"
        case .finished: "the server has seen another handshake: something in between changes what's sent"
        case .certificateRefused: "the server's certificate was refused"
        case .closed: "the connection was closed before the handshake was over"
        case .other: "the handshake failed"
        }
    }
}

private extension TLSAlert {
    /// What's wrong, mostly, when this side sends it.
    var usualReason: TLSFailure.Reason {
        switch self {
        case .unexpectedMessage: .unexpectedMessage
        case .badRecordMAC: .decryption
        case .recordOverflow: .recordTooLarge
        case .decodeError: .malformedMessage
        case .illegalParameter: .illegalParameter
        case .missingExtension, .unsupportedExtension: .extensions
        case .noApplicationProtocol: .applicationProtocol
        case .badCertificate: .certificateForm
        case .decryptError: .signature
        case .userCanceled: .closed
        case .unsupportedCertificate, .certificateRevoked, .certificateExpired, .certificateUnknown, .unknownCA, .badCertificateStatusResponse: .certificateRefused
        default: .other
        }
    }
}

/// Alerts as failures, for their usual reasons: what the messages' code throws.
package extension TLSFailure {
    static var unexpectedMessage: Self { Self(.unexpectedMessage) }
    static var badRecordMAC: Self { Self(.badRecordMAC) }
    static var recordOverflow: Self { Self(.recordOverflow) }
    static var handshakeFailure: Self { Self(.handshakeFailure) }
    static var badCertificate: Self { Self(.badCertificate) }
    static var illegalParameter: Self { Self(.illegalParameter) }
    static var decodeError: Self { Self(.decodeError) }
    static var decryptError: Self { Self(.decryptError) }
    static var protocolVersion: Self { Self(.protocolVersion) }
    static var internalError: Self { Self(.internalError) }
    static var userCanceled: Self { Self(.userCanceled) }
    static var missingExtension: Self { Self(.missingExtension) }
    static var unsupportedExtension: Self { Self(.unsupportedExtension) }
    static var noApplicationProtocol: Self { Self(.noApplicationProtocol) }

    // Those that the alert alone doesn't tell.
    static var notTLS: Self { Self(.unexpectedMessage, .notTLS) }
    static var downgrade: Self { Self(.illegalParameter, .downgrade) }
    static var insecureRenegotiation: Self { Self(.handshakeFailure, .insecureRenegotiation) }
    static var keyExchange: Self { Self(.illegalParameter, .keyExchange) }
    static var certificateKeyUsage: Self { Self(.illegalParameter, .certificateKeyUsage) }
    static var certificateKey: Self { Self(.badCertificate, .certificateKey) }
    static var signatureAlgorithm: Self { Self(.illegalParameter, .signatureAlgorithm) }
    static var finished: Self { Self(.decryptError, .finished) }
}
