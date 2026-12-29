internal import Bytes
public import HTTPBytes

/// A response's head, once it has all been read.
public struct ResponseHead: Sendable {
    public var version: HTTPVersion
    public var status: HTTPStatus
    /// The body's size as announced, or `nil`.
    public var contentLength: Int?
    /// A redirect that will be followed, or an answer the same is asked again after: its body isn't shown.
    public var isFollowed = false
}

/// What becomes of a response's body.
public enum BodyDisposition: Sendable {
    /// Given to the handler.
    case deliver
    /// Read, so that the connection can be used again, and dropped.
    case discard
    /// Not even read: the response ends here, and the connection with it.
    case stop
}

/// Where a response goes: the command's output, or a benchmark's or test's.
///
/// Spans last for the call, except a body's: a handler may collect several and write them together until ``flush()``, which
/// comes before their bytes are overwritten.
///
/// Only ``receiveBody(_:)`` must be there: a body nobody takes would be lost without a word. The others do nothing unless implemented, and every body is
/// taken. One that's misspelt does nothing either, and the compiler says so only where the conformance is an extension with the methods in it
/// (`extension Counter: ResponseHandler { … }`): that's the way to write one.
///
/// (``Client/response(to:_:atMost:)`` needs none.)
public protocol ResponseHandler: ~Copyable {
    /// A field of a head being read, for handlers that look for some.
    mutating func receiveField(_ field: HTTPFieldView)
    /// A whole head, `bytes` being it as sent, its empty line included. Interim (1xx) heads come here too.
    mutating func receiveHead(_ head: ResponseHead, bytes: RawSpan) throws(TransferError) -> BodyDisposition
    /// Some of the body.
    mutating func receiveBody(_ bytes: RawSpan) throws(TransferError)
    /// A field after a chunked body.
    mutating func receiveTrailer(_ field: HTTPFieldView) throws(TransferError)
    /// Everything given so far must be written, or copied: its memory is about to be used again.
    mutating func flush() throws(TransferError)
}

public extension ResponseHandler where Self: ~Copyable {
    mutating func receiveField(_: HTTPFieldView) {}
    mutating func receiveHead(_: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition { .deliver }
    mutating func receiveTrailer(_: HTTPFieldView) throws(TransferError) {}
    mutating func flush() throws(TransferError) {}
}
