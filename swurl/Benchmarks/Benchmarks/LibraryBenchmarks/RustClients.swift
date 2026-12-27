import CRustClients
import Foundation

/// A Rust client (`../Rust`), at any width: its tasks are its own.
class RustClient: Batch, BlockingClient {
    private let client: OpaquePointer, count: Int
    private let body: [UInt8]?
    class var name: String { "hyper" }
    /// Whether Tokio has a thread for each core, or only the caller's.
    class var hasThreads: Bool { false }

    /// Whether `Rust/build` has made the library, beside the package's own products.
    static let isThere = rust_clients_load(URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../../.build-rust/release/librust_clients.dylib").standardizedFileURL.path)

    /// Whether the client can do the exchange.
    static func canDo(_ exchange: Exchange) -> Bool {
        isThere && !(exchange.decodes && name != "reqwest" && name != "ureq") && !(name == "h3" && exchange.transport != .http3)
            && !(name == "hyper" && exchange.transport == .http3) && !(name == "ureq" && (exchange.transport == .http2 || exchange.transport == .http3))
    }

    required init?(_ exchange: Exchange) {
        let body = exchange.bytes
        self.body = body
        count = exchange.width
        let isFresh = exchange.isFresh || exchange.name.contains("new connections")
        // The body stays where it is for as long as `body` does.
        let bytes = body.map { $0.withUnsafeBytes { $0.bindMemory(to: UInt8.self).baseAddress! } }
        let made = exchange.url.withCString { url in
            Exchange.roots.withCString { roots in
                var options = rust_client_options(
                    url: url, roots: roots, body: bytes, body_count: body?.count ?? 0,
                    version: exchange.transport == .http3 ? 3 : exchange.transport == .http2 ? 2 : 1,
                    decodes: exchange.decodes, is_fresh: isFresh, width: exchange.width, has_threads: Self.hasThreads
                )
                return rust_client_make(Self.name, &options)
            }
        }
        guard let made else { return nil }
        client = made
    }

    func run() -> Int { Int(rust_client_run(client, count)) }
    func run(_ count: Int) -> Int { Int(rust_client_run(client, count)) }
    func isAsked(_: Exchange) -> Bool { rust_client_is_asked(client) }
}

final class HyperThreads: RustClient { override class var hasThreads: Bool { true } }
class Reqwest: RustClient { override class var name: String { "reqwest" } }
final class ReqwestThreads: Reqwest { override class var hasThreads: Bool { true } }
final class Ureq: RustClient { override class var name: String { "ureq" } }
class H3: RustClient { override class var name: String { "h3" } }
final class H3Threads: H3 { override class var hasThreads: Bool { true } }
