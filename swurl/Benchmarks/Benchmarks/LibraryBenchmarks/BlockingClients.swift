import CCurl
import Darwin
import SwurlCore
import SwurlRequester

/// A client whose calls block, for one thread at a time.
protocol BlockingClient: AnyObject, SendableMetatype {
    init?(_ exchange: Exchange)
    /// The size of the response's body.
    func run() -> Int
    /// Whether the last response was a 200 by the exchange's protocol.
    func isAsked(_ exchange: Exchange) -> Bool
}

/// Requests side by side on one thread, over as few connections as the protocol needs.
protocol Batch: AnyObject, SendableMetatype {
    init?(_ exchange: Exchange)
    /// Makes so many requests, the exchange's width at a time; the sum of the bodies' sizes.
    func run(_ count: Int) -> Int
    func isAsked(_ exchange: Exchange) -> Bool
}

/// swurl's. In rows with new connections over TLS each is made by a client that knows nothing: with the server's certificates checked, as the others do each time.
class Swurl: BlockingClient {
    fileprivate var requester: Requester
    fileprivate let exchange: Exchange

    required init(_ exchange: Exchange) {
        self.exchange = exchange
        requester = Self.make(exchange)
    }

    private static func make(_ exchange: Exchange) -> Requester {
        Requester(exchange.url) { configure(&$0, for: exchange) }
    }

    static func configure(_ options: inout TransferOptions, for exchange: Exchange) {
        if let body = exchange.bytes {
            options.request.kind = .post
            options.request.body = .bytes(body)
        }
        options.request.acceptsCompression = exchange.decodes
        options.tls.rootFiles = [Array(Exchange.roots.utf8)]
        if exchange.isNew { options.tls.keepsSessions = false }
        options.tls.offersHTTP2 = exchange.transport == .http2
        options.http3 = exchange.transport == .http3 ? .only : .never
    }

    func run() -> Int {
        // (The last one's end closes its connection. The new one reads the file of roots, too, which most of the others do once.)
        if exchange.isNew, exchange.transport != .http1 { requester = Self.make(exchange) }
        return requester.run()
    }

    func isAsked(_ exchange: Exchange) -> Bool {
        requester.status == 200 && requester.version == (exchange.transport == .http2 ? .http2 : exchange.transport == .http3 ? .http3 : .http1_1)
    }
}

/// swurl's as it comes: one client, which doesn't check a chain of certificates again that it found good within the last five minutes.
final class SwurlKnowing: Swurl {
    override func run() -> Int {
        if exchange.isFresh { requester.closeConnections() }
        return requester.run()
    }
}

final class SwurlBatch: Batch {
    private let requester: ParallelRequester

    init(_ exchange: Exchange) { requester = ParallelRequester(exchange.url, width: exchange.width) { Swurl.configure(&$0, for: exchange) } }

    func run(_ count: Int) -> Int { requester.run(count) }
    func isAsked(_ exchange: Exchange) -> Bool {
        requester.status == 200 && requester.version == (exchange.transport == .http2 ? .http2 : exchange.transport == .http3 ? .http3 : .http1_1)
    }
}

/// libcurl's multi interface, waiting for a connection to share as the tool does.
class CurlBatch: Batch {
    private let clients: [Curl], batch: OpaquePointer
    class var type: Curl.Type { Curl.self }

    required init?(_ exchange: Exchange) {
        clients = (0..<exchange.width).map { _ in Self.type.init(exchange)! }
        guard let batch = ccurl_batch_make(clients[0].handle, Int32(exchange.width)) else { return nil }
        self.batch = batch
        for client in clients { ccurl_batch_add(batch, client.handle) }
    }

    func run(_ count: Int) -> Int { ccurl_batch_run(batch, count) }
    func isAsked(_ exchange: Exchange) -> Bool { clients.allSatisfy { $0.isAsked(exchange) } }
}

final class BrewCurlBatch: CurlBatch {
    override class var type: Curl.Type { BrewCurl.self }
}

class Curl: BlockingClient {
    let handle: OpaquePointer
    private let url: ContiguousArray<CChar>, body: [UInt8]?
    class var library: String? { nil }

    required init?(_ exchange: Exchange) {
        url = exchange.url.utf8CString
        body = exchange.bytes
        // CURL_HTTP_VERSION_1_1, _2TLS, _3ONLY.
        var options = ccurl_options()
        options.version = switch exchange.transport { case .http1, .tls: 2; case .http2: 4; case .http3: 31 }
        options.accepts = exchange.decodes ? 1 : 0
        options.fresh = exchange.isNew ? 1 : 0
        // The body stays where it is for as long as `body` does: libcurl keeps the pointer.
        options.body = body.map { $0.withUnsafeBytes { $0.baseAddress! } }
        options.body_size = body?.count ?? 0
        let made = url.withUnsafeBufferPointer { url in
            Exchange.roots.withCString { roots in
                options.url = url.baseAddress
                options.roots = roots
                guard let library = Self.library else { return ccurl_make(&options) }
                return library.withCString { options.library = $0; return ccurl_make(&options) }
            }
        }
        guard let made else { return nil }
        handle = made
    }

    func run() -> Int { ccurl_run(handle) }

    func isAsked(_ exchange: Exchange) -> Bool {
        // (libcurl says 3 for HTTP/2 and 30 for HTTP/3.)
        ccurl_status(handle) == 200 && ccurl_http_version(handle) == (exchange.transport == .http2 ? 3 : exchange.transport == .http3 ? 30 : 2)
    }
}

final class BrewCurl: Curl {
    override class var library: String? { "/opt/homebrew/opt/curl/lib/libcurl.4.dylib" }
    static var isThere: Bool { access(library!, R_OK) == 0 }
}
