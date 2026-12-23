import CCurl
import SwurlRequester

/// A client whose calls block, for one thread at a time.
protocol BlockingClient: AnyObject, SendableMetatype {
    init?(_ exchange: Exchange)
    /// The size of the response's body.
    func run() -> Int
    /// Whether the last response was a 200 by the exchange's protocol.
    func isAsked(_ exchange: Exchange) -> Bool
}

final class Swurl: BlockingClient {
    private let requester: Requester

    init(_ exchange: Exchange) {
        requester = Requester(exchange.url) { options in
            if let body = exchange.bytes {
                options.request.kind = .post
                options.request.body = .bytes(body)
            }
            options.request.acceptsCompression = exchange.decodes
            options.tls.rootFiles = [Array(Exchange.roots.utf8)]
            options.tls.offersHTTP2 = exchange.transport == .http2
            options.http3 = exchange.transport == .http3 ? .only : .never
        }
    }

    func run() -> Int { requester.run() }

    func isAsked(_ exchange: Exchange) -> Bool {
        requester.status == 200 && requester.version == (exchange.transport == .http2 ? .http2 : exchange.transport == .http3 ? .http3 : .http1_1)
    }
}

class Curl: BlockingClient {
    private let handle: OpaquePointer
    private let url: ContiguousArray<CChar>, body: [UInt8]?
    class var library: String? { nil }

    required init?(_ exchange: Exchange) {
        url = exchange.url.utf8CString
        body = exchange.bytes
        // CURL_HTTP_VERSION_1_1, _2TLS, _3ONLY.
        var options = ccurl_options()
        options.version = switch exchange.transport { case .http1, .tls: 2; case .http2: 4; case .http3: 31 }
        options.accepts = exchange.decodes ? 1 : 0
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
}
