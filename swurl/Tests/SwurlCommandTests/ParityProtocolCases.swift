/// What a response may be written like, and names in any script.
extension Parity {
    static let protocols: [Parity] = chunkCases + stackedCases + notHTTPCases + nameCases

    private static let shown = "-sS -w '|%{http_code} %{num_connects}|\\n'"
    private static let chunkedHead = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"

    /// A body whose first chunk has `line` for its size.
    private static func chunk(_ name: String, _ line: String) -> Parity { Parity("a chunk size " + name, "\(shown) http://{0}/", [raw(chunkedHead + line + "\r\nhello\r\n0\r\n\r\n")]) }

    private static func trailers(_ name: String, _ trailers: String) -> Parity { Parity(name, "-sS http://{0}/", [raw(chunkedHead + "5\r\nhello\r\n0\r\n\(trailers)\r\n")]) }

    private static let chunkCases: [Parity] = [
        chunk("with blanks after it", "5  "), chunk("with a tab after it", "5\t"), chunk("with a word after it", "5 junk"), chunk("with a semicolon after it", "5;"),
        chunk("with a blank after its extension", "5; a=b "), chunk("with a quote that isn't closed", "5;a=\"b"), chunk("with a blank before it", " 5"), chunk("with a letter after it", "5g"),
        chunk("with a carriage return after it", "5\r"), chunk("with a NUL after it", "5 \0"),
        Parity("the last chunk with a blank after it", "\(shown) http://{0}/", [raw(chunkedHead + "5\r\nhello\r\n0 \r\n\r\n")]),
        Parity("20 KB of extensions", "\(shown) http://{0}/", [raw(chunkedHead + String(repeating: "1;\(String(repeating: "a", count: 1000))\r\nx\r\n", count: 20) + "0\r\n\r\n")]),
        Parity("another request after a loose chunk size", "\(shown) http://{0}/a http://{0}/b", [answer(bytes(chunkedHead + "5 \r\nhello\r\n0\r\n\r\n"), http()), answer(http())]),
        trailers("200 trailers", String(repeating: "X: y\r\n", count: 200)), trailers("5,001 trailers", String(repeating: "X: y\r\n", count: 5001)),
        trailers("200 KB of trailers", String(repeating: "X: \(String(repeating: "y", count: 1000))\r\n", count: 200)), trailers("a trailer without a colon", "x\r\n"),
        trailers("400 KB of trailers", String(repeating: "X: \(String(repeating: "y", count: 1000))\r\n", count: 400)), trailers("a trailer of 5 KB", "X: \(String(repeating: "y", count: 5000))\r\n"),
        chunk("with 5 KB of extensions", "5;\(String(repeating: "a", count: 5000))"),
    ]

    // "hello stacked world", by gzip again and again.
    private static let fourTimes = hex("1f8b080000000000000393efe6600003e6c9ef9f2530303f3bf97ebeaa8181fd6e9de9efecfb9fff6a3d1faf33df7e7a5ca0c4f7faae5d9f1e2e986b2dcd6fe962f4e57975d62ae6506686fab483afcc81fa010bb0305d49000000")
    private static let fiveTimes = hex("1f8b080000000000000393efe6600003e6c9ef9f2530303f3bf97ebeaa8181bdf5cfba7dab1a1bffe6cd7df9fecdeff9ffb36ce5d71bdfafab8a5970e4fbaf75b1f3e5f46664eb9ecd7f99f4e56965e935ad6701696dbfb634af3fd3f88b917b8341ac27d044003ab686505b000000")
    private static let stackedCases: [Parity] = [
        Parity("four codings", "-sS --compressed http://{0}/", [answer(http("200 OK", "Content-Encoding: gzip, gzip, gzip, gzip", data: fourTimes))]),
        Parity("five codings, two fields", "-sS --compressed http://{0}/", [answer(http("200 OK", "Content-Encoding: gzip, gzip", "Content-Encoding: gzip, gzip, gzip", data: fiveTimes))]),
        Parity("four transfer codings", "-sS --tr-encoding http://{0}/", [answer(coded(4, fourTimes))]),
        Parity("five transfer codings", "-sS --tr-encoding http://{0}/", [answer(coded(5, fiveTimes))]),
    ]

    private static func coded(_ count: Int, _ data: [UInt8]) -> [UInt8] {
        bytes("HTTP/1.1 200 OK\r\nTransfer-Encoding: \(String(repeating: "gzip, ", count: count))chunked\r\n\r\n\(String(data.count, radix: 16))\r\n") + data + bytes("\r\n0\r\n\r\n")
    }

    /// Answers without a status line, of which there's no more to come while the connection stays open.
    private static let notHTTPCases: [Parity] = [
        Parity("not HTTP, left open: a byte", "-sS -m 10 http://{0}/", [[.readRequest, .send(bytes("X")), .waitForClose]]),
        Parity("not HTTP, left open: a line", "-sS -m 10 http://{0}/", [[.readRequest, .send(bytes("SSH-2.0-x\r\n")), .waitForClose]]),
        Parity("not HTTP, left open: five bytes that start like it", "-sS -m 10 http://{0}/", [[.readRequest, .sendInPieces(bytes("HTTPS"), 1), .waitForClose]]),
        Parity("an H, and nothing more", "-sS http://{0}/", [raw("H")]), Parity("HTTP/, and nothing more", "-sS http://{0}/", [raw("HTTP/")]),
        Parity("an H, and nothing more, --http0.9", "-sS --http0.9 http://{0}/", [raw("H")]), Parity("HTTP/, and nothing more, --http0.9", "-sS --http0.9 http://{0}/", [raw("HTTP/")]),
        Parity("HELLO in pieces, --http0.9", "-sS --http0.9 http://{0}/", [[.readRequest, .sendInPieces(bytes("HELLO"), 1), .close]]),
    ]

    /// Names that aren't ASCII: curl takes them where the locale has them.
    private static func name(_ name: String, _ command: String, _ servers: Script..., files: [String: [UInt8]] = [:]) -> Parity {
        var parity = Parity("international: " + name, command, files: files, environment: ["LC_ALL": "en_US.UTF-8"])
        if !servers.isEmpty { parity.servers = servers }
        return parity
    }

    private static let ascii = "xn--bcher-kva.example"
    private static let nameCases: [Parity] = [
        name("a name", "-sS --connect-to ::{0} http://bücher.example/"), name("a name in capitals", "-sS --connect-to ::{0} http://BÜCHER.EXAMPLE:81/"),
        name("a name, percent-encoded", "-sS --connect-to ::{0} http://b%C3%BCcher.example/"),
        name("a name with a dot at its end", "-sS --connect-to ::{0} http://straße.example./"),
        name("a name without a scheme", "-sS --connect-to ::{0} bücher.example/a"),
        name("another name for ASCII", "-sS --connect-to ::{0} http://ｅｘａｍｐｌｅ。test/"), name("an address", "-sS http://１２７.0.0.1:{p0}/"),
        name("no name", "-sS --connect-to ::{0} http://-ü.example/"), name("no name, two dots", "-sS --connect-to ::{0} http://ü..example/"),
        name("a character no name has", "-sS --connect-to ::{0} http://a＃b.example/"), name("what was typed, shown", "-sS --connect-to ::{0} -w %{url_effective} http://bücher.example/"),
        name("credentials and a port", "-sS --connect-to ::{0} http://ü:x@bücher.example:82/ü"),
        name("a redirect", "-sSL --connect-to ::{0} http://a.test/", [answer(redirect(302, "http://bücher.example/x", "Connection: close")) + [.close], answer(http())]),
        name("a redirect without a scheme", "-sSL --connect-to ::{0} http://a.test/", [answer(redirect(302, "//bücher.example/x", "Connection: close")) + [.close], answer(http())]),
        name("a redirect, percent-encoded", "-sSL --connect-to ::{0} http://a.test/", [answer(redirect(302, "http://b%c3%bccher.example/x", "Connection: close")) + [.close], answer(http())]),
        name("a redirect to no name", "-sSL --connect-to ::{0} http://a.test/", [answer(redirect(302, "http://-ü/x"), http())]),
        name("a redirect in Latin-1", "-sSL --connect-to ::{0} http://a.test/", [answer(bytes("HTTP/1.1 302 Moved\r\nLocation: http://b") + [0xFC] + bytes("cher.example/\r\nContent-Length: 0\r\n\r\n"))]),
        name("a redirect, and who refers", "-sSL -e ';auto' --connect-to ::{0} http://bücher.example/", [answer(redirect(302, "/x"), http())]),
        name("--connect-to from a name", "-sS --connect-to bücher.example::{0} http://bücher.example/"), name("--connect-to from its ASCII form", "-sS --connect-to \(ascii)::{0} http://bücher.example/"),
        name("--connect-to to a name", "-sS --resolve \(ascii):{p0}:127.0.0.1 --connect-to ::bücher.example:{p0} http://a.test/"),
        name("through a proxy", "-sS -x http://{0} http://bücher.example/p"),
        name("through a proxy's tunnel", "-sS -p -x http://{0} http://bücher.example/p", [[.readRequest, .send(bytes("HTTP/1.1 200 Go\r\n\r\n"))] + answer(http())]),
        name("a proxy", "-sS --resolve \(ascii):{p0}:127.0.0.1 -x http://bücher.example:{p0} http://a.test/"),
        name("--noproxy with a name", "-sS --resolve \(ascii):{p0}:127.0.0.1 --noproxy bücher.example -x http://{1} http://bücher.example:{p0}/", [answer(http())], [answer(http())]),
        name("--noproxy with its ASCII form", "-sS --resolve \(ascii):{p0}:127.0.0.1 --noproxy \(ascii) -x http://{1} http://bücher.example:{p0}/", [answer(http())], [answer(http())]),
        name("cookies", "-sS -b jar -c out --connect-to ::{0} http://bücher.example/a", [answer(http("200 OK", "Set-Cookie: a=b; domain=\(ascii)", "Set-Cookie: c=d"))],
             files: ["jar": bytes("\(ascii)\tFALSE\t/\tFALSE\t0\tx\t1\n")]),
        name("--netrc-file", "-sS --netrc-file n --connect-to ::{0} http://bücher.example/a", files: ["n": bytes("machine \(ascii) login l password p\n")]),
        Parity("international: a name, in the C locale", "-sS --connect-to ::{0} http://bücher.example/", environment: ["LC_ALL": "C"]),
    ]
}
