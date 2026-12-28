import Benchmark
import Bytes
import HTTP2
import HTTP3
import HTTPBytes
import HTTPPayload
import WebSocket
import WebSocketDeflate
import WebTransport

/// Every noncopyable type of HTTPBytes' stored in a type of ours, as clients do: whoever ends such a value destroys what's in it, and in a release build refers to the
/// metadata of types that the library may have thought its own. One that isn't at least `@usableFromInline` there doesn't link, here first.
///
/// (A new public noncopyable type gets a line.)
struct StoredByAClient: ~Copyable {
    var webSocket = WebSocketConnection(role: .client)
    var deflate = WebSocketDeflate(PerMessageDeflate(), role: .client, maximumMessageByteCount: 1 << 10)
    var coders = WebSocketDeflateCoders()
    var http2 = HTTP2ClientConnection()
    var block = HTTP2FieldBlockBuffer()
    var hpackEncoder = HPACKEncoder()
    var hpackDecoder = HPACKDecoder()
    var http3 = HTTP3ClientConnection(control: HTTP3StreamID(2), encoder: HTTP3StreamID(6), decoder: HTTP3StreamID(10))
    var qpackEncoder = QPACKEncoder()
    var qpackDecoder = QPACKDecoder()
    var capsules = HTTP3CapsuleReader()
    var body = try! HTTPBodyDecoder(framing: .chunked, contentEncoding: ("gzip" as StaticString).bytes)
    var contentEncoder = try! HTTPContentEncoder(.gzip)
    /// (None is made, which takes a server's settings; but nobody knows here.)
    var session: WebTransportSession?

    @inline(never) init() { session = Self.noSession() }

    @inline(never)
    private static func noSession() -> WebTransportSession? { nil }

    /// Makes some, one among them in place of another, and ends them.
    @inline(never)
    static func areMade() -> Bool {
        var many = UniqueArray<StoredByAClient>()
        for _ in 0..<2 { many.append(StoredByAClient()) }
        many[0] = StoredByAClient()
        many[1].webSocket = WebSocketConnection(role: .server)
        let last = many.removeLast()
        blackHole(last.http2.streamCount &+ last.http3.streamCount)
        return many.count == 1
    }
}
