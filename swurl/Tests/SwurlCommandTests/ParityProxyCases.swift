/// Proxies: SOCKS of every version, one before another, tunnels, and what's said to them.
extension Parity {
    /// A SOCKS4 proxy's grant.
    private static let granted4: [UInt8] = [0, 90, 0, 0, 0, 0, 0, 0]
    /// A SOCKS5 proxy's, from an IPv4 address.
    private static let granted5: [UInt8] = [5, 0, 0, 1, 127, 0, 0, 1, 0, 80]

    /// A SOCKS4 proxy that reads a request of so many bytes, answers, and then is the server.
    private static func socks4(_ count: Int, _ reply: [UInt8] = granted4, _ then: [ScriptedServer.Step] = answer(http(), http())) -> [ScriptedServer.Step] {
        [.read(count), .send(reply)] + then
    }

    /// The same for SOCKS5, without passwords.
    private static func socks5(_ count: Int, _ reply: [UInt8] = granted5, _ then: [ScriptedServer.Step] = answer(http(), http())) -> [ScriptedServer.Step] {
        [.readGreeting, .send([5, 0]), .read(count), .send(reply)] + then
    }

    /// With one: `count` bytes of name and password.
    private static func socks5(asked count: Int, _ verdict: [UInt8] = [1, 0]) -> [ScriptedServer.Step] {
        [.readGreeting, .send([5, 2]), .read(count), .send(verdict), .read(10), .send(granted5)] + answer(http())
    }

    private static let tunnel = bytes("HTTP/1.1 200 Go\r\nX-Proxy: 1\r\n\r\n")

    static let proxies: [Parity] = [
        // Version 4.
        Parity("--socks4", "-sS --socks4 {0} http://127.0.0.9:81/x", [socks4(9)]),
        Parity("--socks4, a name", "-sS --socks4 {0} http://localhost:81/x", [socks4(9)]),
        Parity("--socks4, --resolve", "-sS --resolve a.test:81:10.1.2.3 --socks4 {0} http://a.test:81/x", [socks4(9)]),
        Parity("--socks4, a name that isn't", "-sS --socks4 {0} http://nope.invalid/x", [socks4(9)]),
        Parity("--socks4, an IPv6 address", "-sSg --socks4 {0} http://[::1]:81/x", [socks4(9)]),
        Parity("--socks4, a user", "-sS --socks4 user:pw@{0} http://127.0.0.9:81/x", [socks4(13)]),
        Parity("--socks4, -U", "-sS --socks4 {0} -U user:pw http://127.0.0.9:81/x", [socks4(13)]),
        Parity("--socks4a", "-sS --socks4a {0} http://a.test:81/x", [socks4(16)]),
        Parity("--socks4a, an address", "-sS --socks4a {0} http://127.0.0.9:81/x", [socks4(19)]),
        Parity("--socks4a, a user", "-sS --socks4a u@{0} http://a.test:81/x", [socks4(17)]),
        Parity("--socks4, refused", "-sS --socks4 {0} http://127.0.0.9:81/x", [socks4(9, [0, 91, 0, 81, 127, 0, 0, 9])]),
        Parity("--socks4, identd", "-sS --socks4 {0} http://127.0.0.9:81/x", [socks4(9, [0, 92, 0, 81, 127, 0, 0, 9])]),
        Parity("--socks4, another identd", "-sS --socks4 {0} http://127.0.0.9:81/x", [socks4(9, [0, 93, 0, 81, 127, 0, 0, 9])]),
        Parity("--socks4, an unknown answer", "-sS --socks4 {0} http://127.0.0.9:81/x", [socks4(9, [0, 1, 0, 81, 127, 0, 0, 9])]),
        Parity("--socks4, another version", "-sS --socks4 {0} http://127.0.0.9:81/x", [socks4(9, [4, 90, 0, 81, 127, 0, 0, 9])]),
        Parity("--socks4, cut off", "-sS --socks4 {0} http://127.0.0.9:81/x", [[.read(9), .send([0, 90, 0]), .close]]),
        Parity("--socks4, a byte at a time", "-sS --socks4 {0} http://127.0.0.9:81/x", [[.read(9), .sendInPieces(granted4, 1)] + answer(http())]),
        // Version 5.
        Parity("--socks5", "-sS --socks5 {0} http://127.0.0.9:81/x", [socks5(10)]),
        Parity("--socks5, a name", "-sS -4 --socks5 {0} http://localhost:81/x", [socks5(10)]),
        Parity("--socks5, a name of both families", "-sS --socks5 {0} http://localhost:81/x", [socks5(22)]),
        Parity("--socks5, the other family", "-sS --socks5 {0} http://localhost:81/x", [socks5(22, [5, 8, 0, 1, 0, 0, 0, 0, 0, 0]), socks5(10)]),
        Parity("--socks5, neither family", "-sS --socks5 {0} http://localhost:81/x", [socks5(22, [5, 8, 0, 1, 0, 0, 0, 0, 0, 0]), socks5(10, [5, 8, 0, 1, 0, 0, 0, 0, 0, 0])]),
        Parity("--socks5, IPv6", "-sSg --socks5 {0} http://[::9]:81/x", [socks5(22)]),
        Parity("--socks5, a name that isn't", "-sS --socks5 {0} http://nope.invalid/x", [socks5(10)]),
        Parity("--socks5-hostname", "-sS --socks5-hostname {0} http://a.test:81/x", [socks5(13)]),
        Parity("--socks5-hostname, an address", "-sS --socks5-hostname {0} http://127.0.0.9:81/x", [socks5(10)]),
        Parity("--socks5-hostname, IPv6", "-sSg --socks5-hostname {0} http://[::9]:81/x", [socks5(22)]),
        Parity("-x socks5h", "-sS -x socks5h://{0} http://a.test:81/x", [socks5(13)]),
        Parity("-x SOCKS5", "-sS -x SOCKS5://{0}/ http://127.0.0.9:81/x", [socks5(10)]),
        Parity("-x socks4a", "-sS -x socks4a://{0} http://a.test:81/x", [socks4(16)]),
        Parity("-x socks", "-sS -x socks://{0} http://127.0.0.9:81/x", [socks4(9)]),
        Parity("--socks5 of another scheme", "-sS --socks5 socks4://{0} http://127.0.0.9:81/x", [socks4(9)]),
        Parity("--socks5, then -x", "-sS --socks5 nowhere -x {0} http://127.0.0.9:81/x"),
        Parity("--socks5, empty", "-sS --socks5 '' {0}/x"),
        Parity("all_proxy", "-sS http://a.test:81/x", [socks5(13)], environment: ["all_proxy": "socks5h://{0}"]),
        Parity("--socks5 with a password", "-sS --socks5 u:pw@{0} http://127.0.0.9:81/x", [socks5(asked: 6)]),
        Parity("--socks5, -U", "-sS --socks5 {0} -U u:pw http://127.0.0.9:81/x", [socks5(asked: 6)]),
        Parity("--socks5, both", "-sS --socks5 a:bc@{0} -U u:pw http://127.0.0.9:81/x", [socks5(asked: 6)]),
        Parity("--socks5, a wrong password", "-sS --socks5 u:pw@{0} http://127.0.0.9:81/x", [socks5(asked: 6, [1, 1])]),
        Parity("--socks5, a password nobody asks for", "-sS --socks5 u:pw@{0} http://127.0.0.9:81/x", [[.readGreeting, .send([5, 0]), .read(10), .send(granted5)] + answer(http())]),
        Parity("--socks5, a password asked for", "-sS --socks5 {0} http://127.0.0.9:81/x", [[.readGreeting, .send([5, 2]), .read(3), .send([1, 0]), .read(10), .send(granted5)] + answer(http())]),
        Parity("--socks5, no way to ask", "-sS --socks5 {0} http://127.0.0.9:81/x", [[.readGreeting, .send([5, 255])]]),
        Parity("--socks5, GSSAPI", "-sS --socks5 {0} http://127.0.0.9:81/x", [[.readGreeting, .send([5, 1]), .close]]),
        Parity("--socks5, an unknown way", "-sS --socks5 {0} http://127.0.0.9:81/x", [[.readGreeting, .send([5, 9])]]),
        Parity("--socks5, another version", "-sS --socks5 {0} http://127.0.0.9:81/x", [[.readGreeting, .send([4, 0])]]),
        Parity("--socks5, refused", "-sS --socks5-hostname {0} http://a.test:81/x", [socks5(13, [5, 5, 0, 1, 0, 0, 0, 0, 0, 0])]),
        Parity("--socks5, an unknown refusal", "-sS --socks5 {0} http://127.0.0.9:81/x", [socks5(10, [5, 77, 0, 1, 0, 0, 0, 0, 0, 0])]),
        Parity("--socks5, another version at the end", "-sS --socks5 {0} http://127.0.0.9:81/x", [socks5(10, [4, 0, 0, 1, 0, 0, 0, 0, 0, 0])]),
        Parity("--socks5, an unknown kind of address", "-sS --socks5 {0} http://127.0.0.9:81/x", [socks5(10, [5, 0, 0, 2, 0, 0, 0, 0, 0, 0])]),
        Parity("--socks5, from a name", "-sS --socks5 {0} http://127.0.0.9:81/x", [socks5(10, [5, 0, 0, 3, 5] + Array("proxy".utf8) + [0, 80])]),
        Parity("--socks5, from IPv6", "-sS --socks5 {0} http://127.0.0.9:81/x", [socks5(10, [5, 0, 0, 4] + [UInt8](repeating: 1, count: 18))]),
        Parity("--socks5, a byte at a time", "-sS --socks5 {0} http://127.0.0.9:81/x", [[.readGreeting, .sendInPieces([5, 0], 1), .read(10), .sendInPieces(granted5, 1)] + answer(http())]),
        Parity("--socks5, closed", "-sS --socks5 {0} http://127.0.0.9:81/x", [[.readGreeting, .close]]),
        Parity("--socks5, cut off", "-sS --socks5 {0} http://127.0.0.9:81/x", [socks5(10, [5, 0, 0, 1, 0, 0, 0, 0, 0], [.close])]),
        Parity("--socks5, reset", "-sS --socks5 {0} http://127.0.0.9:81/x", [[.readGreeting, .reset]]),
        Parity("--socks5, two URLs", "-sS --socks5-hostname {0} http://a.test:81/x http://a.test:81/y http://b.test:81/z", [socks5(13), socks5(13)]),
        Parity("--socks5, a redirect", "-sSL --socks5-hostname {0} http://a.test:81/x", [socks5(13, granted5, answer(redirect(302, "http://b.test:81/y"))), socks5(13)]),
        Parity("--socks5, --connect-to", "-sS --connect-to ::b.test:82 --socks5-hostname {0} http://a.test:81/x", [socks5(13)]),
        Parity("--socks5, --noproxy", "-sS --noproxy 127.0.0.1 --socks5 127.0.0.1:1 {0}/x"),
        Parity("--socks5, no proxy there", "-sS --socks5 127.0.0.1:1 http://127.0.0.9:81/x"),
        Parity("--socks5, a proxy that isn't", "-sS --socks5 nope.invalid http://127.0.0.9:81/x"),
        Parity("--socks5, https", "-sS --socks5-hostname {0} https://a.test:81/x", [socks5(13, [5, 2, 0, 1, 0, 0, 0, 0, 0, 0], [])]),
        // One before another.
        Parity("--preproxy", "-sS --preproxy socks5h://{0} -x http://p.test:82 http://a.test:81/x", [socks5(13)]),
        Parity("--preproxy without a scheme", "-sS --preproxy {0} -x http://127.0.0.8:82 http://a.test:81/x", [socks4(9)]),
        Parity("--preproxy alone", "-sS --preproxy socks5h://{0} http://a.test:81/x", [socks5(13)]),
        Parity("--preproxy of HTTP", "-sS --preproxy http://{0} http://a.test:81/x"),
        Parity("--preproxy and SOCKS", "-sS --preproxy socks5://{0} --socks5 {0} http://a.test:81/x"),
        Parity("--preproxy with -U", "-sS --preproxy socks5h://{0} -x http://p.test:82 -U u:p http://a.test:81/x", [socks5(13)]),
        Parity("--preproxy with a tunnel", "-sS --preproxy socks5h://{0} -p -x http://p.test:82 http://a.test:81/x", [socks5(13, granted5, [.readHead, .send(tunnel)] + answer(http()))]),
        // Tunnels.
        Parity("-p", "-sS -p -x {0} http://a.test/x", [[.readHead, .send(tunnel)] + answer(http())]),
        Parity("-p, two URLs", "-sS -p -x {0} http://a.test/x http://a.test/y http://b.test/z", [[.readHead, .send(tunnel)] + answer(http(), http()), [.readHead, .send(tunnel)] + answer(http())]),
        Parity("-p without a proxy", "-sS -p {0}/x"),
        Parity("--no-proxytunnel", "-sS -p --no-proxytunnel -x {0} http://a.test/x"),
        Parity("-p, IPv6", "-sSg -p -x {0} http://[::9]:81/x", [[.readHead, .send(tunnel)] + answer(http())]),
        Parity("-p, -i", "-sSi -p -x {0} http://a.test/x", [[.readHead, .send(tunnel)] + answer(http())]),
        Parity("-p, -i, --suppress-connect-headers", "-sSi --suppress-connect-headers -p -x {0} http://a.test/x", [[.readHead, .send(tunnel)] + answer(http())]),
        Parity("-p, -D, --suppress-connect-headers", "-sS -D f --suppress-connect-headers -p -x {0} http://a.test/x", [[.readHead, .send(tunnel)] + answer(http())]),
        Parity("-p, -U and -u", "-sS -p -x {0} -U a:b -u c:d http://a.test/x", [[.readHead, .send(tunnel)] + answer(http())]),
        Parity("-p, refused", "-sS -p -x {0} http://a.test/x", [[.readHead, .send(bytes("HTTP/1.1 403 No\r\nContent-Length: 0\r\n\r\n")), .close]]),
        Parity("--proxy1.0", "-sS --proxy1.0 {0} http://a.test/x"),
        Parity("--proxy1.0, -p", "-sS -p --proxy1.0 {0} http://a.test/x", [[.readHead, .send(tunnel)] + answer(http())]),
        Parity("--connect-to through a proxy", "-sS --connect-to ::b.test:82 -x {0} http://a.test/x", [[.readHead, .send(tunnel)] + answer(http())]),
        // What's said to them.
        Parity("--proxy-header", "-sS --proxy-header 'X-P: 1' -H 'X-S: 2' -x {0} http://a.test/x"),
        Parity("--proxy-header without a proxy", "-sS --proxy-header 'X-P: 1' {0}/x"),
        Parity("--proxy-header, -p", "-sS --proxy-header 'X-P: 1' -H 'X-S: 2' -p -x {0} http://a.test/x", [[.readHead, .send(tunnel)] + answer(http())]),
        Parity("--proxy-header instead of swurl's", "-sS --proxy-header 'User-Agent: me' --proxy-header Proxy-Connection: -p -x {0} http://a.test/x", [[.readHead, .send(tunnel)] + answer(http())]),
        Parity("--proxy-header instead, asked itself", "-sS --proxy-header 'User-Agent: me' --proxy-header Proxy-Connection: -x {0} http://a.test/x"),
        Parity("-H Proxy-Connection", "-sS -H Proxy-Connection: -x {0} http://a.test/x"),
        Parity("--proxy-header Host", "-sS --proxy-header 'Host: h' -p -x {0} http://a.test/x", [[.readHead, .send(tunnel)] + answer(http())]),
        Parity("--proxy-header Host, asked itself", "-sS --proxy-header 'Host: h' -x {0} http://a.test/x"),
        Parity("--proxy-header Proxy-Authorization", "-sS --proxy-header 'Proxy-Authorization: x' -U u:p -x {0} http://a.test/x"),
        Parity("--proxy-header, empty", "-sS --proxy-header 'X-P;' -p -x {0} http://a.test/x", [[.readHead, .send(tunnel)] + answer(http())]),
        Parity("--proxy-header, a file", "-sS --proxy-header @f -x {0} http://a.test/x", files: ["f": bytes("A: 1\nB: 2\n")]),
        Parity("--proxy-header, no such file", "-sS --proxy-header @f -x {0} http://a.test/x"),
        Parity("-H, a tunnel, the environment's proxy", "-sS -H 'X-S: 2' -p http://a.test/x", [[.readHead, .send(tunnel)] + answer(http())], environment: ["http_proxy": "http://{0}"]),
        Parity("-x with a password and -U", "-sS -x http://a:b@{0} -U u:p http://a.test/x"),
        Parity("-x with a bad port", "-sS -x 127.0.0.1:x http://a.test/x"),
    ]
}
