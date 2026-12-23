public import BytesCrypto

/// Why a TLS connection failed.
public enum TLSClientError: Error, Equatable, Sendable {
    /// The peer broke the protocol, its data didn't authenticate, or its certificate was refused: the alert this side
    /// sends.
    case failed(TLSAlert)
    /// The peer ended the connection with this alert (`closeNotify` for one that closed it during the handshake).
    case peerAlert(TLSAlert)
    /// The server has none of the versions offered: it chose an older one, or answered with a `protocol_version` alert.
    case unsupportedServerVersion
    /// The transport ended without `close_notify`: what was received may be cut short.
    case truncated

    /// The alert to send the peer, or nil where none is (the peer's own alert, or no peer left).
    public var alertToSend: TLSAlert? {
        switch self {
        case let .failed(alert): alert
        case .unsupportedServerVersion: .protocolVersion
        case .peerAlert, .truncated: nil
        }
    }
}
