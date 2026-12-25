import Bytes
import BytesCrypto
import BytesTesting
import Foundation
import HTTPBytes
import SwurlCore
import Testing

/// A running Firewalk's ports: `SWURL_FIREWALK_PORT` (`mise run test` starts one), else its usual 8080.
enum Firewalk {
    static let port = ProcessInfo.processInfo.environment["SWURL_FIREWALK_PORT"].flatMap(UInt16.init) ?? 8080

    /// Whether it was started with a TLS port (`mise run test` says so).
    static let hasTLS = ProcessInfo.processInfo.environment["SWURL_FIREWALK_TLS_PORT"] != nil

    static let isRunning: Bool = {
        guard let response = try? fetch("/get") else { return false }
        return response.status == 200 && String(decoding: response.body, as: UTF8.self).contains("\"headers\"")
    }()

    struct Response {
        var status = 0
        var body: [UInt8] = []
        var info = TransferInfo()
    }

    private struct Collector: ~Copyable, ResponseHandler, TransferObserver {
        var body: [UInt8] = []
        mutating func receiveField(_: HTTPFieldView) {}
        mutating func receiveHead(_: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition { .deliver }
        mutating func receiveBody(_ bytes: RawSpan) throws(TransferError) { body.append(copying: bytes) }
        mutating func receiveTrailer(_: HTTPFieldView) throws(TransferError) {}
        mutating func flush() throws(TransferError) {}
    }

    static func fetch(_ path: String, _ configure: (inout TransferOptions) -> Void = { _ in }) throws -> Response {
        var client = Client()
        return try fetch(path, using: &client, configure)
    }

    /// - Parameter securePort: Another port, with TLS.
    static func fetch(
        _ path: String, at securePort: UInt16? = nil, using client: inout Client, _ configure: (inout TransferOptions) -> Void = { _ in }
    ) throws -> Response {
        var options = TransferOptions(), collector = Collector(), info = TransferInfo()
        options.wantsDetails = true
        options.connection.transferTimeout = 10_000_000_000
        configure(&options)
        let base = securePort.map { "https://127.0.0.1:\($0)" } ?? "http://127.0.0.1:\(port)"
        let url = try HTTPURL(parsing: Array((base + path).utf8).span.bytes)
        try client.perform(url, options, handler: &collector, info: &info)
        return Response(status: info.status, body: collector.body, info: info)
    }
}

/// The engine against a real server.
@Suite(.enabled(if: Firewalk.isRunning, "Firewalk isn't running (mise run test starts it)")) struct LiveTests {
    @Test(arguments: [1, 1000, 100_000]) func bodiesOfASize(_ count: Int) throws {
        #expect(try Firewalk.fetch("/bytes/\(count)").body.count == count)
    }

    @Test(arguments: ["gzip", "deflate", "brotli"]) func contentCodings(_ coding: String) throws {
        let response = try Firewalk.fetch("/\(coding)") { $0.request.acceptsCompression = true }
        #expect(response.status == 200 && response.body.first == UInt8(ascii: "{") && response.body.last == UInt8(ascii: "}"))
    }

    @Test func redirectsFollowedOnOneConnection() throws {
        let response = try Firewalk.fetch("/redirect/5") { $0.redirects.follows = true }
        #expect(response.status == 200 && response.info.redirectCount == 5 && response.info.connectionCount == 1)
    }

    @Test func credentials() throws {
        #expect(try Firewalk.fetch("/basic-auth/user/password").status == 401)
        let response = try Firewalk.fetch("/basic-auth/user/password") {
            $0.request.credentials = Credentials(user: Array("user".utf8), password: SecretBytes(copying: Array("password".utf8).span.bytes))
        }
        #expect(response.status == 200)
    }

    @Test(arguments: [10, 100_000, 5_000_000]) func uploads(_ count: Int) throws {
        let response = try Firewalk.fetch("/post") {
            $0.request.kind = .post
            $0.request.body = .bytes([UInt8](repeating: 0x61, count: count))
        }
        #expect(response.status == 200 && response.info.uploaded == count && response.body.count > count)
    }

    @Test func aConnectionServesManyRequests() throws {
        var client = Client(), connections = 0
        for count in 1...50 {
            let response = try Firewalk.fetch("/bytes/\(count)", using: &client)
            #expect(response.body.count == count)
            connections += response.info.connectionCount
        }
        #expect(connections == 1)
    }
}
