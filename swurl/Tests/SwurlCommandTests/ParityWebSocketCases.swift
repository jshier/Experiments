/// `ws:` URLs. Most servers here end without a Close, which is an end like another to curl, too: with one the two differ (``Parity/exceptions``).
extension Parity {
    /// A server's frame.
    static func frame(_ opcode: UInt8, _ payload: [UInt8] = [], isLast: Bool = true, bits: UInt8 = 0) -> [UInt8] {
        let count = payload.count, first: [UInt8] = [(isLast ? 0x80 : 0) | bits | opcode]
        let length: [UInt8] = count < 126 ? [UInt8(count)] : count < 65536 ? [126, UInt8(count >> 8), UInt8(count & 255)]
            : [127] + (0..<8).reversed().map { UInt8(count >> ($0 * 8) & 255) }
        return first + length + payload
    }

    static func message(_ text: String) -> [UInt8] { frame(1, bytes(text)) }
    private static let bye = frame(8, [3, 232] + bytes("bye"))

    /// Opens, sends these, and hangs up.
    private static func opens(_ frames: [UInt8]..., pieces: Int = .max) -> [ScriptedServer.Step] { [.readRequest, .openWebSocket(frames.flatMap(\.self), pieces: pieces), .close] }

    /// Opens, sends these, and reads what the client thinks of them.
    private static func opensToHear(_ frames: [UInt8]...) -> [ScriptedServer.Step] { [.readRequest, .openWebSocket(frames.flatMap(\.self)), .readFrame] }

    static let webSockets: [Parity] = webSocketFrames + webSocketRefusals + webSocketOptions + webSocketProxies

    private static let webSocketFrames: [Parity] = [
        Parity("ws:", "-sS ws://{0}/", [opens(message("one"), message("two\n"), frame(2, [0, 1, 255]))]),
        Parity("ws: a byte at a time", "-sS ws://{0}/",
               [opens(message("one"), frame(2, [UInt8](repeating: 7, count: 200)), frame(1, bytes("th"), isLast: false), frame(0, bytes("ree")), pieces: 1)]),
        Parity("ws: fragments, and a pong between them", "-sS ws://{0}/",
               [opens(frame(1, bytes("frag"), isLast: false), frame(10, bytes("x")), frame(0, [], isLast: false), frame(0, bytes("ment")))]),
        Parity("ws: a large message", "-sS ws://{0}/ -o out", [opens(frame(2, [UInt8](repeating: 0x42, count: 300_000)), message("end"))]),
        Parity("ws: nothing", "-sS ws://{0}/", [opens()]),
        Parity("ws: an empty message", "-sS ws://{0}/", [opens(message(""))]),
        Parity("ws: a message's first part alone", "-sS ws://{0}/", [opens(frame(1, bytes("half"), isLast: false))]),
        Parity("ws: cut in a frame", "-sS ws://{0}/", [opens([0x81, 5] + bytes("ab"))]),
        Parity("ws: cut in a header", "-sS ws://{0}/", [opens(message("a"), [0x81])]),
        Parity("ws: cut in a long header", "-sS ws://{0}/", [opens([0x81, 126, 1])]),
        Parity("ws: masked", "-sS ws://{0}/", [opensToHear([0x81, 0x82, 1, 2, 3, 4, 0x69, 0x6B])]),
        Parity("ws: a fragment of nothing", "-sS ws://{0}/", [opensToHear(frame(0, bytes("x")))]),
        Parity("ws: a message within another", "-sS ws://{0}/", [opensToHear(frame(1, bytes("a"), isLast: false), message("b"))]),
        Parity("ws: a reserved bit", "-sS ws://{0}/", [opensToHear(message("a"), frame(1, bytes("x"), bits: 0x40))]),
        Parity("ws: an unknown opcode", "-sS ws://{0}/", [opensToHear(frame(3, bytes("x")))]),
        Parity("ws: text that isn't UTF-8", "-sS ws://{0}/", [opensToHear(frame(1, [0xFF, 0xFE]), bye)]),
        Parity("ws: reset", "-sS ws://{0}/", [[.readRequest, .openWebSocket(message("x") + frame(9)), .readFrame, .reset]]),
        Parity("ws: and a Close", "-sS ws://{0}/", [opensToHear(message("x"), bye)]),
        Parity("ws: an empty Close", "-sS ws://{0}/", [opensToHear(message("x"), frame(8))]),
        Parity("ws: pings", "-sS ws://{0}/", [[.readRequest, .openWebSocket(frame(9, bytes("data"))), .readFrame, .send(message("x") + bye), .readFrame]]),
    ]

    private static let webSocketRefusals: [Parity] = [
        Parity("ws: 200", "-sS ws://{0}/", [answer(http())]),
        Parity("ws: 404", "-sS -f ws://{0}/", [answer(http("404 No"))]),
        Parity("ws: 404 with -i", "-sS -i ws://{0}/ -o out", [answer(http("404 No"))]),
        Parity("ws: 404 with -D", "-sS -D - ws://{0}/", [answer(http("404 No"))]),
        Parity("ws: a redirect", "-sSL ws://{0}/", [answer(redirect(302, "/b"))]),
        Parity("ws: a redirect to ws:", "-sSL ws://{0}/", [answer(redirect(302, "ws://{0}/b"))]),
        Parity("ws: nothing at all", "-sS ws://{0}/", [[.readRequest, .close]]),
        Parity("ws: not HTTP", "-sS ws://{0}/", [raw("hello there\r\n\r\n")]),
        Parity("ws: a wrong Accept", "-sS ws://{0}/",
               [[.readRequest, .send(bytes("HTTP/1.1 101 S\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: AAAA\r\n\r\n") + message("x")), .close]]),
        Parity("ws: no Accept", "-sS ws://{0}/", [[.readRequest, .send(bytes("HTTP/1.1 101 S\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n") + message("x")), .close]]),
        Parity("ws: hints first", "-sS ws://{0}/", [[.readHead, .send(bytes("HTTP/1.1 103 Hints\r\nLink: x\r\n\r\n")), .openWebSocket(message("x")), .close]]),
        Parity("ws: --digest", "-sS --digest -u u:p ws://{0}/", [answer(http("401 No", "WWW-Authenticate: Digest realm=\"r\", nonce=\"n\"")), opens(message("x"))]),
        Parity("ws: -I", "-sS -I ws://{0}/", [answer(http("404 No", body: ""))]),
    ]

    private static let w = "%{http_code} %{size_download} %{size_upload} %{size_header} %{scheme} %{url_effective} %{url.scheme} %{url.port} %{method} %{http_version} %{num_connects}"
    private static let webSocketOptions: [Parity] = [
        Parity("ws: -w", "-sS -w '\(w)' ws://u:p@{0}/a?b", [opens(message("x"))]),
        Parity("ws: -i", "-sS -i ws://{0}/", [opens(message("x"))]),
        Parity("ws: -v", "-sSv ws://{0}/", [opens(message("x"))], quirks: [.verbose]),
        Parity("ws: -D", "-sS -D head ws://{0}/", [opens(message("x"))]),
        Parity("ws: -T -", "-sS -T - ws://{0}/", [[.readRequest, .openWebSocket([]), .readFrame, .send(message("x")), .close]], input: bytes("hello\n")),
        Parity("ws: -T a file", "-sS -T f -w ' %{size_upload}' ws://{0}/", [[.readRequest, .openWebSocket([]), .readFrame, .send(message("x")), .close]], files: ["f": bytes("hello\n")]),
        Parity("ws: -T a large file", "-sS -T f ws://{0}/", [[.readRequest, .openWebSocket([]), .readFrame, .readFrame, .readFrame, .send(message("x")), .close]],
               files: ["f": [UInt8](repeating: 0x61, count: 150_000)]),
        // (Neither end reads before it has sent: each has more to say than the sockets hold.)
        Parity("ws: both at once", "-sS -T f -o out ws://{0}/", [[.readRequest, .openWebSocket(frame(2, [UInt8](repeating: 0x42, count: 3_000_000)))] + Array(repeating: .readFrame, count: 46) + [.send(message("x")), .close]],
               files: ["f": [UInt8](repeating: 0x61, count: 3_000_000)]),
        Parity("ws: -T and an echo", "-sS -T f ws://{0}/", [[.readRequest, .openWebSocket([]), .readFrame, .send(message("hello") + bye), .readFrame]], files: ["f": bytes("hello")]),
        Parity("ws: -d", "-sS -d a=b ws://{0}/", [opens(message("x"))]),
        Parity("ws: -G -d", "-sS -G -d a=b ws://{0}/", [opens(message("x"))]),
        Parity("ws: headers of one's own", "-sS -H Origin:http://x -H Sec-WebSocket-Protocol:chat -H Connection:close ws://{0}/", [opens(message("x"))]),
        Parity("ws: an empty Connection", "-sS -H Connection; ws://{0}/", [opens(message("x"))]),
        Parity("ws: a key of one's own", "-sS -H Sec-WebSocket-Key:AAAAAAAAAAAAAAAAAAAAAA== -H Upgrade:websocket -H Sec-WebSocket-Version:13 ws://{0}/", [opens(message("x"))]),
        Parity("ws: what's about a body", "-sS --compressed --tr-encoding --raw -z 2020-01-01 -r 0-3 -e ref ws://{0}/", [opens(message("x"))]),
        Parity("ws: -u", "-sS -u u:p ws://{0}/", [opens(message("x"))]),
        Parity("ws: -b", "-sS -b a=b ws://{0}/", [opens(message("x"))]),
        Parity("ws: --http2, --http1.0", "-sS --http2 ws://{0}/a --next -sS --http1.0 ws://{0}/b --next -sS --http2-prior-knowledge ws://{0}/c",
               [opens(message("x")), opens(message("y")), opens(message("z"))]),
        Parity("ws: -O, and -J", "-sS -OJ ws://{0}/name", [opens(message("x"))]),
        Parity("ws: several, and http:", "-sS http://{0}/a ws://{0}/b http://{0}/c ws://{0}/d", [answer(http(), http()), opens(message("x")), opens(message("y"))]),
        Parity("ws: -Z", "-sS -Z ws://{0}/a ws://{0}/b -o a -o b", [opens(message("x")), opens(message("x"))], quirks: [.unordered]),
        Parity("ws: --max-filesize", "-sS --max-filesize 4 ws://{0}/", [opens(message("one"), message("two"))]),
        Parity("ws: --proto", "-sS --proto -ws ws://{0}/", [opens(message("x"))]),
        Parity("ws: --proto, others", "-sS --proto =ws,-http ws://{0}/", [opens(message("x"))]),
        Parity("ws: --proto-default", "-sS --proto-default ws {0}/", [opens(message("x"))]),
        Parity("ws: a URL that can't be", "-sS ws:///x"),
        Parity("ws: --xattr", "-sS --xattr -o out ws://{0}/", [opens(message("x"))]),
        Parity("ws: --retry", "-sS --retry 1 --retry-delay 0 --retry-all-errors ws://{0}/", [answer(http("404 No")), opens(message("x"))]),
    ]

    private static let webSocketProxies: [Parity] = [
        Parity("ws: -x", "-sS -x http://{0} ws://a.test/b", [[.readRequest, .send(bytes("HTTP/1.1 200 Go\r\n\r\n"))] + opens(message("x"))]),
        Parity("ws: -x that refuses", "-sS -x http://{0} ws://a.test/b", [answer(http("403 No"))]),
        Parity("ws: http_proxy", "-sS ws://a.test/b", [answer(http("403 No"))], environment: ["http_proxy": "http://{0}"]),
        Parity("ws: ws_proxy", "-sS ws://a.test/b", [answer(http("403 No"))], [answer(http("404 No"))], environment: ["http_proxy": "http://{0}", "ws_proxy": "http://{1}"]),
        Parity("ws: WSS_PROXY isn't for it", "-sS ws://{0}/", [opens(message("x"))], [answer(http("404 No"))], environment: ["WSS_PROXY": "http://{1}"]),
    ]
}
