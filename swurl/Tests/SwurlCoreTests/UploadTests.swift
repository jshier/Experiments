import Bytes
import BytesTestSupport
import Foundation
import HTTPBytes
import SwurlCore
import Testing

/// Bodies in memory, echoed by a real server: HTTP/2 and HTTP/3 send them from where they are.
@Suite(.enabled(if: Firewalk.isRunning && Firewalk.hasTLS, "Firewalk isn't running with TLS (mise run test starts it)")) struct UploadTests {
    enum Version: String, CaseIterable { case http1, tls, http2, http3 }

    private static let ports = (tls: port("SWURL_FIREWALK_TLS_PORT") ?? 8443, http3: port("SWURL_HTTP3_PORT"))

    private static func port(_ name: String) -> UInt16? { ProcessInfo.processInfo.environment[name].flatMap(UInt16.init) }

    /// Numbers one after another, eight digits each: a piece that's missing, twice there, or elsewhere shows.
    private static func body(_ count: Int, from start: Int = 10_000_000) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count + 8)
        while bytes.count < count { bytes += String(start + bytes.count / 8).utf8 }
        return Array(bytes.prefix(count))
    }

    private static func post(_ body: RequestBody, _ version: Version, using client: inout Client) throws -> Firewalk.Response {
        let base = version == .http1 ? nil : version == .http3 ? ports.http3 : ports.tls
        let response = try Firewalk.fetch("/post", at: base, using: &client) {
            $0.request.kind = .post
            $0.request.body = body
            $0.request.contentType = "text/plain"
            $0.tls.verifies = false
            $0.tls.offersHTTP2 = version == .http2
            if version == .http3 { $0.http3 = .only }
        }
        #expect(response.info.version == (version == .http2 ? .http2 : version == .http3 ? .http3 : .http1_1))
        return response
    }

    private static func has(_ version: Version) -> Bool { version != .http3 || ports.http3 != nil }

    /// Sizes around a frame's, a batch's, and a window's, one after another on one connection.
    @Test(arguments: Version.allCases.filter(has)) func echoed(_ version: Version) throws {
        var client = Client(), connections = 0
        for (index, count) in [1, 16_383, 16_384, 16_385, 65_535, 131_073, 262_145, 3_000_001, 7].enumerated() {
            let body = Self.body(count, from: 10_000_000 * (index + 1))
            let response = try Self.post(.bytes(body), version, using: &client)
            #expect(response.status == 200 && response.info.uploaded == count, "\(count)")
            #expect(Data(response.body).range(of: Data(body)) != nil, "\(count)")
            connections += response.info.connectionCount
        }
        #expect(connections == 1)
    }

    /// Files, read in pieces whose sizes have nothing to do with a record's or a batch's: from their start, and from the middle.
    @Test(arguments: Version.allCases.filter(has)) func ofFiles(_ version: Version) throws {
        let directory = try TemporaryDirectory(prefix: "swurl"), file = directory.url.appending(path: "body")
        defer { directory.remove() }
        let bytes = Self.body(2_500_003)
        try Data(bytes).write(to: file)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var client = Client()
        for (offset, count) in [(0, bytes.count), (1001, 1_200_000), (0, 131_072), (5, 131_073)] {
            let response = try Self.post(.file(descriptor: handle.fileDescriptor, offset: offset, count: count), version, using: &client)
            #expect(response.status == 200 && response.info.uploaded == count, "\(count) from \(offset)")
            #expect(Data(response.body).range(of: Data(bytes[offset..<(offset + count)])) != nil, "\(count) from \(offset)")
        }
    }

    /// A connection that's kept doesn't keep the body: it's the caller's alone again, and changing it copies nothing.
    @Test(arguments: Version.allCases.filter(has)) func letGoOf(_ version: Version) throws {
        var client = Client(), body = Self.body(1_000_000)
        #expect(try Self.post(.bytes(body), version, using: &client).status == 200)
        let before = body.withUnsafeBytes { Int(bitPattern: $0.baseAddress) }
        body[0] = 0
        let after = body.withUnsafeBytes { Int(bitPattern: $0.baseAddress) }
        #expect(before == after)
        #expect(try Self.post(.bytes([1]), version, using: &client).info.connectionCount == 0)
    }
}
