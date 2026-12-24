import Bytes
import HTTPBytes
public import SwurlCore

/// swurl's client for many at once (`-Z`), repeating one request, so many at a time, on connections it keeps. For one thread at a time.
public final class ParallelRequester: ParallelSupply {
    private let client: ParallelClient, url: HTTPURL, options: TransferOptions
    private var free: [ParallelTransfer] = []
    private var left = 0, byteCount = 0
    /// The last response's.
    public private(set) var status = 0, version: HTTPVersion?

    public init(_ url: String, width: Int, _ configure: (inout TransferOptions) -> Void = { _ in }) {
        self.url = try! HTTPURL(parsing: Array(url.utf8).span.bytes)
        var options = TransferOptions()
        options.request.userAgent = Array("bench".utf8)
        configure(&options)
        self.options = options
        var limits = ParallelLimits()
        limits.maximumCount = width
        client = ParallelClient(Client(), limits)!
    }

    /// Makes so many requests; the sum of the bodies' sizes, or -1 if any failed.
    public func run(_ count: Int) -> Int {
        left = count
        byteCount = 0
        client.run(self)
        return byteCount
    }

    public func nextTransfer() -> ParallelNext {
        guard left > 0 else { return .none }
        left -= 1
        return .transfer(free.popLast() ?? ParallelTransfer(url, options, handler: BodyCounter()))
    }

    public func didEnd(_ transfer: ParallelTransfer, failure: TransferError?) -> ParallelVerdict {
        guard failure == nil else {
            byteCount = -1
            return .stop
        }
        let counter = transfer.handler as! BodyCounter
        byteCount += counter.byteCount
        counter.byteCount = 0
        (status, version) = (transfer.info.status, transfer.info.version)
        free.append(transfer)
        return .done
    }

    public func didAbandon(_: ParallelTransfer) {}
    public func tick(_: ParallelProgress) {}
}

private final class BodyCounter: ParallelHandler {
    var byteCount = 0

    func receiveField(_: HTTPFieldView) {}
    func receiveHead(_: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition { .deliver }
    func receiveBody(_ bytes: RawSpan) throws(TransferError) { byteCount &+= bytes.byteCount }
    func receiveTrailer(_: HTTPFieldView) throws(TransferError) {}
    func flush() throws(TransferError) {}
}
