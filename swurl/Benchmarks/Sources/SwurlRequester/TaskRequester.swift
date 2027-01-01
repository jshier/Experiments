import Bytes
import HTTPBytes
public import SwurlCore

/// swurl's client for tasks, repeating one request, for any number of tasks at a time, on connections it keeps.
public final class TaskRequester: Sendable {
    private let client: AsyncClient, url: HTTPURL, options: TransferOptions, isLarge: Bool

    public init(_ url: String, width: Int, isLarge: Bool, _ configure: (inout TransferOptions) -> Void = { _ in }) {
        self.url = try! HTTPURL(parsing: Array(url.utf8).span.bytes)
        var options = TransferOptions(), limits = AsyncClientLimits()
        options.request.userAgent = Array("bench".utf8)
        configure(&options)
        limits.maximumConnectionsPerHost = width
        (self.options, self.isLarge) = (options, isLarge)
        client = AsyncClient(limits: limits)
    }

    /// The client's thread, for its tasks.
    public var executor: any TaskExecutor { client.executor }

    /// Makes the request; the size of the response's body, taken as it comes if it's large.
    public func run() async -> Int {
        guard isLarge else { return try! await client.response(to: url, options).body.count }
        let response = try! await client.open(url, options)
        var buffer = ByteBuffer(capacity: 0), byteCount = 0
        do throws(TransferError) {
            while try await response.body.read(into: &buffer) { byteCount &+= buffer.unreadByteCount }
            return byteCount
        } catch { return -1 }
    }

    public func ask() async -> (status: Int, version: HTTPVersion)? {
        guard let response = try? await client.response(to: url, options, atMost: 200 << 20) else { return nil }
        return (response.status.code, response.version)
    }
}
