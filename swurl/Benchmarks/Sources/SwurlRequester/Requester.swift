import Bytes
public import HTTPBytes
public import SwurlCore

/// Counts a response's body.
public struct Counter: ~Copyable, ResponseHandler, TransferObserver {
    public private(set) var byteCount = 0

    public init() {}

    public mutating func receiveField(_: HTTPFieldView) {}
    public mutating func receiveHead(_: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition { .deliver }
    public mutating func receiveBody(_ bytes: RawSpan) throws(TransferError) { byteCount &+= bytes.byteCount }
    public mutating func receiveTrailer(_: HTTPFieldView) throws(TransferError) {}
    public mutating func flush() throws(TransferError) {}
}

/// swurl's client and the request it repeats, on a connection it keeps. For one thread at a time.
public final class Requester {
    private let client = Client(), url: HTTPURL, options: TransferOptions
    /// The last response's.
    public private(set) var status = 0, version: HTTPVersion?

    public init(_ url: String, _ configure: (inout TransferOptions) -> Void = { _ in }) {
        self.url = try! HTTPURL(parsing: Array(url.utf8).span.bytes)
        var options = TransferOptions()
        options.request.userAgent = Array("bench".utf8)
        configure(&options)
        self.options = options
    }

    /// Makes the request; the size of the response's body.
    public func run() -> Int {
        var counter = Counter(), info = TransferInfo()
        try! client.perform(url, options, handler: &counter, info: &info)
        status = info.status
        version = info.version
        return counter.byteCount
    }
}
