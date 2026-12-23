public import BytesCrypto
public import BytesTLS

/// A QUIC transport error code (RFC 9000, 20.1).
public struct QUICTransportErrorCode: RawRepresentable, Hashable, Error, Sendable {
    public var rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public static var noError: Self { Self(rawValue: 0x00) }
    public static var internalError: Self { Self(rawValue: 0x01) }
    public static var connectionRefused: Self { Self(rawValue: 0x02) }
    public static var flowControlError: Self { Self(rawValue: 0x03) }
    public static var streamLimitError: Self { Self(rawValue: 0x04) }
    public static var streamStateError: Self { Self(rawValue: 0x05) }
    public static var finalSizeError: Self { Self(rawValue: 0x06) }
    public static var frameEncodingError: Self { Self(rawValue: 0x07) }
    public static var transportParameterError: Self { Self(rawValue: 0x08) }
    public static var connectionIDLimitError: Self { Self(rawValue: 0x09) }
    public static var protocolViolation: Self { Self(rawValue: 0x0A) }
    public static var invalidToken: Self { Self(rawValue: 0x0B) }
    public static var applicationError: Self { Self(rawValue: 0x0C) }
    public static var cryptoBufferExceeded: Self { Self(rawValue: 0x0D) }
    public static var keyUpdateError: Self { Self(rawValue: 0x0E) }
    public static var aeadLimitReached: Self { Self(rawValue: 0x0F) }
    public static var noViablePath: Self { Self(rawValue: 0x10) }

    /// A TLS alert as QUIC sends it.
    public static func crypto(_ alert: TLSAlert) -> Self { Self(rawValue: 0x100 + UInt64(alert.rawValue)) }

    /// The TLS alert's number, if it stands for one.
    public var tlsAlertNumber: UInt8? { rawValue >> 8 == 1 ? UInt8(truncatingIfNeeded: rawValue) : nil }
}

extension QUICTransportErrorCode: CustomStringConvertible {
    public var description: String {
        let names = [
            "NO_ERROR", "INTERNAL_ERROR", "CONNECTION_REFUSED", "FLOW_CONTROL_ERROR", "STREAM_LIMIT_ERROR", "STREAM_STATE_ERROR",
            "FINAL_SIZE_ERROR", "FRAME_ENCODING_ERROR", "TRANSPORT_PARAMETER_ERROR", "CONNECTION_ID_LIMIT_ERROR", "PROTOCOL_VIOLATION",
            "INVALID_TOKEN", "APPLICATION_ERROR", "CRYPTO_BUFFER_EXCEEDED", "KEY_UPDATE_ERROR", "AEAD_LIMIT_REACHED", "NO_VIABLE_PATH",
        ]
        if rawValue < UInt64(names.count) { return names[Int(rawValue)] }
        if let alert = tlsAlertNumber { return "CRYPTO_ERROR \(alert)" }
        return "0x" + String(rawValue, radix: 16)
    }
}

/// Why a QUIC connection ended.
public enum QUICConnectionError: Error, Equatable, Sendable {
    /// The server broke the protocol: this side closed the connection with the code.
    case protocolError(QUICTransportErrorCode)
    /// The TLS handshake failed, or the certificate was refused.
    case tls(TLSClientError)
    /// The server closed the connection with a transport error, and its reason (UTF-8, by the RFC).
    case peerClosed(QUICTransportErrorCode, reason: [UInt8])
    /// The server's application closed the connection with a code of its protocol's.
    case peerApplicationClosed(UInt64, reason: [UInt8])
    /// The server doesn't speak QUIC version 1: the versions it said it does. Try another protocol.
    case versionNegotiation([UInt32])
    /// Nothing came from the server for the idle timeout.
    case idleTimeout
    /// The server lost the connection's state.
    case statelessReset
    /// This side closed the connection.
    case closed
}
