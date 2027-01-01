import Foundation

enum Transport: String { case http1 = "HTTP1", tls = "TLS", http2 = "HTTP2", http3 = "HTTP3" }

/// A request the libraries make and what must come back. The servers are `../servers`', in processes of their own: what's
/// counted here is the clients'.
struct Exchange: Sendable {
    enum Body { case none, small, upload, large, medium }

    var name: String
    var transport = Transport.http1
    var port: Int
    var path: String
    var body = Body.none
    /// The response body's size, decoded.
    var expected: Int
    var decodes = false
    /// Whether the response's body is taken as it comes, rather than whole.
    var isLarge = false
    /// Whether each request has a connection of its own by the client's doing, for want of a server that closes it.
    var isFresh = false
    /// Whether each request has a connection of its own, whoever sees to it. With TLS each is a full handshake: the servers give no tickets.
    var isNew: Bool { isFresh || name.contains("new connections") }
    /// Whether nginx and the client choose the cipher and the key exchange. In all other rows they're the same for every client: `../servers`.
    static let shipped = "as shipped"
    /// Requests an iteration makes, and how many at a time.
    var count = 1
    var width = 1

    /// Added to every port: `SWURL_SERVERS_SHIFT`, for servers beside the usual ones.
    private static let shift = Int(ProcessInfo.processInfo.environment["SWURL_SERVERS_SHIFT"] ?? "") ?? 0
    /// (Not `localhost`: whoever tries HTTP/3 at `::1`, where nobody listens, leaves a socket in the kernel until the next restart, and thousands of them slow every socket that isn't connected,
    /// as quinn's: `../LESSONS.md`. The certificate names the address.)
    var url: String { "\(transport == .http1 ? "http" : "https")://127.0.0.1:\(port + Self.shift)\(path)" }
    /// An iteration makes all of its requests.
    var fullName: String { "\(transport.rawValue) \(name)\(count == 1 ? "" : " ×\(count)")" }

    var bytes: [UInt8]? {
        switch body {
        case .none: nil
        case .small: Self.small
        case .upload: Self.upload
        case .medium: Self.medium
        case .large: Self.large
        }
    }

    static let directory = NSHomeDirectory() + "/Scratch/swurl.noindex/nginx", roots = directory + "/ca/ca.pem"
    private static let upload = [UInt8](repeating: 0x61, count: 100 << 10)
    private static let small = [UInt8](repeating: 0x61, count: 1 << 10), medium = [UInt8](repeating: 0x61, count: 20 << 20)
    private static let large = [UInt8](repeating: 0x61, count: 100 << 20)
    private static let hundred = 100 << 20

    static let all: [Exchange] = [
        // On a kept connection.
        Exchange(name: "GET 13 B", port: 18081, path: "/small", expected: 13, count: 1000),
        Exchange(name: "GET 2 KB of JSON", port: 18081, path: "/api", expected: 2055, count: 1000),
        Exchange(name: "POST 1 KB", port: 18082, path: "/", body: .small, expected: 5, count: 1000),
        // (Few: a closed connection's port rests for a while.)
        Exchange(name: "GET 13 B, new connections", port: 18486, path: "/small", expected: 13, count: 100),
        Exchange(name: "GET 13 B, 16 at a time", port: 18081, path: "/small", expected: 13, count: 1600, width: 16),
        Exchange(name: "GET 100 MB", port: 18081, path: "/100m.txt", expected: hundred, isLarge: true),
        Exchange(name: "GET 100 MB, chunked", port: 18081, path: "/chunked/100m.txt", expected: hundred, isLarge: true),
        Exchange(name: "GET 100 MB, gzip", port: 18081, path: "/gz/100m.txt", expected: hundred, decodes: true, isLarge: true),
        Exchange(name: "POST 100 MB", port: 18082, path: "/", body: .large, expected: 10),

        Exchange(name: "GET 13 B", transport: .tls, port: 18485, path: "/small", expected: 13, count: 1000),
        Exchange(name: "GET 13 B, new connections", transport: .tls, port: 18487, path: "/small", expected: 13, count: 100),
        Exchange(name: "GET 100 MB", transport: .tls, port: 18485, path: "/100m.txt", expected: hundred, isLarge: true),
        Exchange(name: "POST 100 MB", transport: .tls, port: 18485, path: "/sink", body: .large, expected: 10),
        Exchange(name: "GET 100 MB, \(shipped)", transport: .tls, port: 18492, path: "/100m.txt", expected: hundred, isLarge: true),
        Exchange(name: "POST 100 MB, \(shipped)", transport: .tls, port: 18492, path: "/sink", body: .large, expected: 10),

        Exchange(name: "GET 13 B", transport: .http2, port: 18483, path: "/small", expected: 13, count: 1000),
        Exchange(name: "GET 13 B, new connections", transport: .http2, port: 18483, path: "/small", expected: 13, isFresh: true, count: 100),
        Exchange(name: "GET 2 KB of JSON", transport: .http2, port: 18483, path: "/api", expected: 2055, count: 1000),
        Exchange(name: "GET 10 KB", transport: .http2, port: 18483, path: "/10k", expected: 10 << 10, count: 1000),
        Exchange(name: "GET 100 KB", transport: .http2, port: 18483, path: "/100k", expected: 100 << 10, count: 200),
        Exchange(name: "GET 500 KB", transport: .http2, port: 18483, path: "/500k", expected: 500 << 10, count: 100),
        Exchange(name: "POST 1 KB", transport: .http2, port: 18483, path: "/keep", body: .small, expected: 5, count: 200),
        Exchange(name: "GET 13 B, 16 at a time", transport: .http2, port: 18483, path: "/small", expected: 13, count: 1600, width: 16),
        // Many at a time: streams of one connection, for the clients that can (`Batch`).
        Exchange(name: "GET 13 B, 100 at a time", transport: .http2, port: 18483, path: "/small", expected: 13, count: 2000, width: 100),
        Exchange(name: "GET 2 KB of JSON, 16 at a time", transport: .http2, port: 18483, path: "/api", expected: 2055, count: 1600, width: 16),
        Exchange(name: "GET 2 KB of JSON, 100 at a time", transport: .http2, port: 18483, path: "/api", expected: 2055, count: 2000, width: 100),
        Exchange(name: "GET 10 KB, 16 at a time", transport: .http2, port: 18483, path: "/10k", expected: 10 << 10, count: 1600, width: 16),
        Exchange(name: "GET 100 KB, 16 at a time", transport: .http2, port: 18483, path: "/100k", expected: 100 << 10, count: 320, width: 16),
        Exchange(name: "GET 500 KB, 16 at a time", transport: .http2, port: 18483, path: "/500k", expected: 500 << 10, count: 160, width: 16),
        Exchange(name: "GET 13 B under 30 fields", transport: .http2, port: 18483, path: "/fields", expected: 13, count: 1000),
        Exchange(name: "GET 13 B under 30 fields, 16 at a time", transport: .http2, port: 18483, path: "/fields", expected: 13, count: 1600, width: 16),
        Exchange(name: "POST 1 KB, 16 at a time", transport: .http2, port: 18483, path: "/keep", body: .small, expected: 5, count: 1600, width: 16),
        Exchange(name: "POST 100 KB, 16 at a time", transport: .http2, port: 18483, path: "/keep", body: .upload, expected: 7, count: 320, width: 16),
        Exchange(name: "GET 13 B, new connections by the server's doing", transport: .http2, port: 18488, path: "/small", expected: 13, count: 100),
        Exchange(name: "GET 100 MB", transport: .http2, port: 18483, path: "/100m.txt", expected: hundred, isLarge: true),
        Exchange(name: "GET 100 MB, \(shipped)", transport: .http2, port: 18491, path: "/100m.txt", expected: hundred, isLarge: true),
        Exchange(name: "POST 20 MB", transport: .http2, port: 18483, path: "/keep", body: .medium, expected: 9),

        Exchange(name: "GET 13 B", transport: .http3, port: 18483, path: "/small", expected: 13, count: 1000),
        Exchange(name: "GET 13 B, new connections", transport: .http3, port: 18483, path: "/small", expected: 13, isFresh: true, count: 100),
        Exchange(name: "GET 13 B, new connections by the server's doing", transport: .http3, port: 18488, path: "/small", expected: 13, count: 100),
        Exchange(name: "GET 2 KB of JSON", transport: .http3, port: 18483, path: "/api", expected: 2055, count: 1000),
        Exchange(name: "GET 10 KB", transport: .http3, port: 18483, path: "/10k", expected: 10 << 10, count: 1000),
        Exchange(name: "GET 100 KB", transport: .http3, port: 18483, path: "/100k", expected: 100 << 10, count: 200),
        Exchange(name: "GET 500 KB", transport: .http3, port: 18483, path: "/500k", expected: 500 << 10, count: 100),
        Exchange(name: "POST 1 KB", transport: .http3, port: 18483, path: "/keep", body: .small, expected: 5, count: 200),
        Exchange(name: "GET 13 B, 16 at a time", transport: .http3, port: 18483, path: "/small", expected: 13, count: 1600, width: 16),
        Exchange(name: "GET 13 B, 100 at a time", transport: .http3, port: 18483, path: "/small", expected: 13, count: 2000, width: 100),
        Exchange(name: "GET 2 KB of JSON, 16 at a time", transport: .http3, port: 18483, path: "/api", expected: 2055, count: 1600, width: 16),
        Exchange(name: "GET 2 KB of JSON, 100 at a time", transport: .http3, port: 18483, path: "/api", expected: 2055, count: 2000, width: 100),
        Exchange(name: "GET 10 KB, 16 at a time", transport: .http3, port: 18483, path: "/10k", expected: 10 << 10, count: 1600, width: 16),
        Exchange(name: "GET 10 KB, 100 at a time", transport: .http3, port: 18483, path: "/10k", expected: 10 << 10, count: 2000, width: 100),
        Exchange(name: "GET 100 KB, 16 at a time", transport: .http3, port: 18483, path: "/100k", expected: 100 << 10, count: 320, width: 16),
        Exchange(name: "GET 500 KB, 16 at a time", transport: .http3, port: 18483, path: "/500k", expected: 500 << 10, count: 160, width: 16),
        Exchange(name: "POST 1 KB, 16 at a time", transport: .http3, port: 18483, path: "/keep", body: .small, expected: 5, count: 1600, width: 16),
        Exchange(name: "POST 100 KB, 16 at a time", transport: .http3, port: 18483, path: "/keep", body: .upload, expected: 7, count: 320, width: 16),
        Exchange(name: "GET 100 MB", transport: .http3, port: 18483, path: "/100m.txt", expected: hundred, isLarge: true),
        Exchange(name: "GET 100 MB, \(shipped)", transport: .http3, port: 18491, path: "/100m.txt", expected: hundred, isLarge: true),
        Exchange(name: "POST 20 MB", transport: .http3, port: 18483, path: "/keep", body: .medium, expected: 9),
        // Through a relay that loses larger datagrams, as an Ethernet does: on the loopback interface itself swurl and h3 use up to 9,216 bytes, the others less.
        // (The relay is one thread, and the slowest of the three: only CPU tells clients apart.)
        Exchange(name: "GET 100 MB in datagrams of 1,452 B", transport: .http3, port: 18493, path: "/100m.txt", expected: hundred, isLarge: true),
        Exchange(name: "POST 20 MB in datagrams of 1,452 B", transport: .http3, port: 18493, path: "/keep", body: .medium, expected: 9),
    ]
}
