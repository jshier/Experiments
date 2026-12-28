internal import WebSocket
internal import WebTransport

// What failures say when they're printed: a sentence for people, without the types they're made of.

extension TransferError: CustomStringConvertible {
    /// What `swurl: (N) …` says.
    public var description: String { message }
}

extension WebSocketFailure: CustomStringConvertible {
    public var description: String {
        switch self {
        case let .transfer(error): error.description
        case let .invalidRequest(error): "The WebSocket's request can't be made: \(error)"
        case let .refused(refusal): "The server refused the WebSocket: \(refusal.status)"
        case let .upgrade(error): "The server's answer to the WebSocket's handshake is wrong: \(error)"
        case let .violation(error): "The server broke the WebSocket protocol: \(error)"
        case .cut: "The connection ended without the server closing the WebSocket"
        case .timedOut: "The WebSocket's time is over"
        case .closing: "The WebSocket is closed, or being closed"
        case .inUse: "The WebSocket is giving a message to a closure, which has to return first"
        case .cancelled: "The task was cancelled"
        }
    }
}

extension WebTransportFailure: CustomStringConvertible {
    public var description: String {
        switch self {
        case let .transfer(error): error.description
        case .unavailable(.unsupported): "The server has no WebTransport, or a draft of it that isn't known"
        case .unavailable(.requirementsNotMet): "The server has WebTransport, but not all that a session needs"
        case let .unavailable(error): "The WebTransport session can't be asked for: \(error)"
        case let .refused(status): "The server refused the WebTransport session: \(status)"
        case let .violation(code): "The server broke HTTP/3's or WebTransport's rules: \(code)"
        case let .closed(code, message): "The WebTransport session was closed with code \(code)\(message.isEmpty ? "" : ": \(message)")"
        case .cut: "The connection ended without the server closing the WebTransport session"
        case .timedOut: "The WebTransport session's time is over"
        case .cancelled: "The task was cancelled"
        }
    }
}

extension AsyncWebTransport.StreamFailure: CustomStringConvertible {
    public var description: String {
        switch self {
        case let .reset(code): "The server gave the stream up\(Self.with(code))"
        case let .stopped(code): "The server wants no more of the stream\(Self.with(code))"
        case .ended: "This end has ended the stream, or given it up"
        case .tooLong: "More came on the stream than was to be read"
        case let .session(failure): failure.description
        }
    }

    private static func with(_ code: UInt32?) -> String { code.map { ", with code \($0)" } ?? "" }
}
