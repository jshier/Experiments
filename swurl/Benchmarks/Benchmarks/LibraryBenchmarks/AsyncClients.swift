import AsyncHTTPClient
import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import Security
import SwurlRequester

/// A client whose calls suspend, for any number of tasks.
protocol AsyncClient: AnyObject, Sendable {
    init(_ exchange: Exchange)
    func run() async -> Int
    /// Where its tasks run; `nil` for the threads they have without asking.
    var executor: any TaskExecutor? { get }
    /// Makes the request and says whether a 200 came by the exchange's protocol.
    func isAsked(_ exchange: Exchange) async -> Bool
}

extension AsyncClient {
    var executor: any TaskExecutor? { nil }
}

/// URLSession: `data(for:)` and `upload(for:from:)`, and a data task with a delegate for large responses, which `data(for:)` would
/// gather in memory.
final class Session: AsyncClient {
    private let session: URLSession, request: URLRequest, body: Data?, isLarge: Bool

    init(_ exchange: Exchange) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = exchange.width
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.connectionProxyDictionary = [:]
        session = URLSession(configuration: configuration, delegate: Trust(), delegateQueue: nil)
        var request = URLRequest(url: URL(string: exchange.url)!)
        request.assumesHTTP3Capable = exchange.transport == .http3
        if !exchange.decodes { request.setValue("identity", forHTTPHeaderField: "Accept-Encoding") }
        body = exchange.bytes.map { Data($0) }
        if body != nil { request.httpMethod = "POST" }
        self.request = request
        isLarge = exchange.isLarge
    }

    func run() async -> Int {
        if let body { return try! await session.upload(for: request, from: body).0.count }
        guard isLarge else { return try! await session.data(for: request).0.count }
        return await withCheckedContinuation { continuation in
            let task = session.dataTask(with: request)
            task.delegate = Counter(continuation)
            task.resume()
        }
    }

    func isAsked(_ exchange: Exchange) async -> Bool {
        let metrics = Metrics()
        let wanted = exchange.transport == .http2 ? "h2" : exchange.transport == .http3 ? "h3" : "http/1.1"
        let answer = if let body {
            try? await session.upload(for: request, from: body, delegate: metrics)
        } else {
            try? await session.data(for: request, delegate: metrics)
        }
        return (answer?.1 as? HTTPURLResponse)?.statusCode == 200 && metrics.name == wanted
    }

    /// Trusts the servers' root, and checks their certificates against it.
    private final class Trust: NSObject, URLSessionDelegate {
        func urlSession(_: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            guard let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
            SecTrustSetAnchorCertificates(trust, [Self.root] as CFArray)
            return SecTrustEvaluateWithError(trust, nil) ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
        }

        private static let root: SecCertificate = {
            let text = try! String(contentsOfFile: Exchange.roots, encoding: .utf8)
            let base64 = text.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
            return SecCertificateCreateWithData(nil, Data(base64Encoded: base64)! as CFData)!
        }()
    }

    private final class Counter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        // (Called by the session's queue, one call at a time.)
        private var byteCount = 0
        private let continuation: CheckedContinuation<Int, Never>
        init(_ continuation: CheckedContinuation<Int, Never>) { self.continuation = continuation }
        func urlSession(_: URLSession, dataTask _: URLSessionDataTask, didReceive data: Data) { byteCount += data.count }
        func urlSession(_: URLSession, task _: URLSessionTask, didCompleteWithError error: any Error?) { continuation.resume(returning: error == nil ? byteCount : -1) }
    }

    private final class Metrics: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        var name: String?
        func urlSession(_: URLSession, task _: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            name = metrics.transactionMetrics.last?.networkProtocolName
        }
    }
}

/// AsyncHTTPClient as it comes: on macOS, over Network.framework.
class NIOClient: AsyncClient, @unchecked Sendable {
    // (Never shut down: the process ends with it.)
    private let client: HTTPClient, request: HTTPClientRequest, isLarge: Bool
    class var group: any EventLoopGroup { HTTPClient.defaultEventLoopGroup }

    required init(_ exchange: Exchange) {
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.trustRoots = .file(Exchange.roots)
        var configuration = HTTPClient.Configuration(tlsConfiguration: tls)
        configuration.httpVersion = exchange.transport == .http2 ? .automatic : .http1Only
        configuration.connectionPool.concurrentHTTP1ConnectionsPerHostSoftLimit = exchange.width
        configuration.decompression = exchange.decodes ? .enabled(limit: .none) : .disabled
        client = HTTPClient(eventLoopGroup: Self.group, configuration: configuration)
        var request = HTTPClientRequest(url: exchange.url)
        request.headers.add(name: "User-Agent", value: "bench")
        if let body = exchange.bytes {
            request.method = .POST
            request.body = .bytes(ByteBuffer(bytes: body))
        }
        self.request = request
        isLarge = exchange.isLarge
    }

    func run() async -> Int {
        let response = try! await client.execute(request, timeout: .seconds(60))
        guard isLarge else { return try! await response.body.collect(upTo: 1 << 20).readableBytes }
        var byteCount = 0
        do {
            for try await buffer in response.body { byteCount += buffer.readableBytes }
            return byteCount
        } catch {
            return -1
        }
    }

    func isAsked(_ exchange: Exchange) async -> Bool {
        guard let response = try? await client.execute(request, timeout: .seconds(60)), await (try? response.body.collect(upTo: 200 << 20)) != nil else { return false }
        return response.status == .ok && response.version == (exchange.transport == .http2 ? .http2 : .http1_1)
    }
}

/// AsyncHTTPClient as on Linux: NIO's own sockets, and BoringSSL.
final class NIOPosixClient: NIOClient, @unchecked Sendable {
    override class var group: any EventLoopGroup { MultiThreadedEventLoopGroup.singleton }
}

/// swurl's, for tasks: one thread that moves everything, as `-Z`'s.
class SwurlTasks: AsyncClient, @unchecked Sendable {
    fileprivate let requester: TaskRequester

    required init(_ exchange: Exchange) {
        requester = TaskRequester(exchange.url, width: exchange.width, isLarge: exchange.isLarge) { Swurl.configure(&$0, for: exchange) }
    }

    var executor: any TaskExecutor? { nil }

    func run() async -> Int { await requester.run() }

    func isAsked(_ exchange: Exchange) async -> Bool {
        guard let answer = await requester.ask() else { return false }
        return answer.status == 200 && answer.version == (exchange.transport == .http2 ? .http2 : exchange.transport == .http3 ? .http3 : .http1_1)
    }
}

/// The same, with the tasks on that thread too: what the Rust clients' are that have one.
final class SwurlTasksOnItsThread: SwurlTasks, @unchecked Sendable {
    override var executor: any TaskExecutor? { requester.executor }
}
