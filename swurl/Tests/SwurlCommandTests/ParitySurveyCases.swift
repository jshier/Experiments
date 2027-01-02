/// What the survey of 2027-01-01 found (`Writeups/Network-Survey-2027-01-01.md`).
extension Parity {
    private static let secureCookies = bytes("""
    127.0.0.1\tFALSE\t/\tTRUE\t0\ts4\t1
    localhost\tFALSE\t/\tTRUE\t0\tsl\t1
    127.0.0.1\tFALSE\t/\tFALSE\t0\tp4\t1
    """ + "\n")
    private static let setsSecure = http("200 OK", "Set-Cookie: new=1; Secure")
    private static let setsCookie = http("200 OK", "Set-Cookie: k=v")
    /// SOCKS5 to an IPv4 address, without a password.
    private static let socks: [ScriptedServer.Step] = [.readGreeting, .send([5, 0]), .read(10), .send([5, 0, 0, 1, 127, 0, 0, 1, 0, 81])]

    static let surveyed: [Parity] = secureCookieCases + framingCases + expectationCases + nextCookieCases + familyCases + trafficClassCases + proxyAndBackCases + descriptorCases + pipeCases + rawBytes

    /// `Secure` and what counts as this machine, with proxies on the way.
    private static let secureCookieCases: [Parity] = [
        Parity("a Secure cookie for 127.0.0.1", "-sS -b jar -c out http://{0}/", [answer(setsSecure)], files: ["jar": secureCookies]),
        Parity("a Secure cookie for localhost", "-sS -b jar -c out http://localhost:{p0}/", [answer(setsSecure)], files: ["jar": secureCookies]),
        Parity("a Secure cookie for 127.0.0.1, -x", "-sS -b jar -c out -x http://{0} http://127.0.0.1/", [answer(setsSecure)], files: ["jar": secureCookies]),
        Parity("a Secure cookie for localhost, -x", "-sS -b jar -c out -x http://{0} http://localhost/", [answer(setsSecure)], files: ["jar": secureCookies]),
        Parity("a Secure cookie for 127.0.0.1, -p", "-sS -b jar -c out -p -x http://{0} http://127.0.0.1/", [[.readRequest, .send(bytes("HTTP/1.1 200 Go\r\n\r\n"))] + answer(setsSecure)],
               files: ["jar": secureCookies]),
        Parity("a Secure cookie for 127.0.0.1, --socks5", "-sS -b jar -c out --socks5 {0} http://127.0.0.1:81/", [socks + answer(setsSecure)], files: ["jar": secureCookies]),
    ]

    /// Chunks that are announced, whatever the request.
    private static let framingCases: [Parity] = [
        Parity("chunked without a body", "-sS -H Transfer-Encoding:chunked http://{0}/a http://{0}/b"),
        Parity("chunked without a body, -I", "-sS -I -H Transfer-Encoding:chunked http://{0}/a", [answer(http(body: ""))]),
        Parity("chunked without a body, DELETE", "-sS -X DELETE -H Transfer-Encoding:chunked http://{0}/a http://{0}/b"),
        Parity("chunked without a body, -G", "-sS -G -d a=b -H Transfer-Encoding:chunked http://{0}/a"),
        Parity("chunked, and a 303", "-sSL -d a=b -H Transfer-Encoding:chunked http://{0}/a", [answer(redirect(303, "/b"), http()), answer(http())]),
        Parity("chunked without a body, -0", "-sS -0 -H Transfer-Encoding:chunked http://{0}/a"),
        Parity("chunked with a body, -0", "-sS -0 -d a=b -H Transfer-Encoding:chunked http://{0}/a"),
        Parity("another coding without a body", "-sS -H Transfer-Encoding:gzip http://{0}/a http://{0}/b"),
    ]

    private static let refused = bytes("HTTP/1.1 417 No\r\nContent-Length: 0\r\n\r\n")
    private static let expectationCases: [Parity] = [
        Parity("one's own Expect, refused once", "-sS -H Expect:100-continue -d abc http://{0}/", [[.readHead, .send(refused), .readRequest, .send(http())]]),
        // (More answers than curl asks for.)
        Parity("one's own Expect, always refused", "-sS -w %{http_code} -H Expect:100-continue -d abc http://{0}/", [Array(repeating: [.readHead, .send(refused)], count: 60).flatMap(\.self)]),
    ]

    /// A jar is for those who asked for one.
    private static let nextCookieCases: [Parity] = [
        Parity("-c, then --next without", "-sS -c out http://{0}/a --next -sS http://{0}/b", [answer(setsCookie, setsCookie)]),
        Parity("-c, then --next with -b x=y", "-sS -c out http://{0}/a --next -sS -b x=y http://{0}/b", [answer(setsCookie, http())]),
        Parity("-c, without, then -c", "-sS -c out http://{0}/a --next -sS http://{0}/b --next -sS -c out2 http://{0}/c", [answer(setsCookie, http("200 OK", "Set-Cookie: l=w"), http())]),
        Parity("without, then -c", "-sS http://{0}/a --next -sS -c out http://{0}/b", [answer(setsCookie, http())]),
        Parity("-b FILE, then --next without", "-sS -b jar http://{0}/a --next -sS http://{0}/b", [answer(http(), http())], files: ["jar": secureCookies]),
        Parity("-b FILE, then --next -c", "-sS -b jar http://{0}/a --next -sS -c out http://{0}/b", [answer(http(), http())], files: ["jar": secureCookies]),
    ]

    /// The server has IPv4 only.
    private static let familyCases: [Parity] = [
        Parity("-4, then -6", "-sS -4 http://localhost:{p0}/a --next -sS -6 http://localhost:{p0}/b"),
        Parity("-4, then either", "-sS -4 http://localhost:{p0}/a --next -sS http://localhost:{p0}/b"),
        Parity("either, then -4", "-sS http://localhost:{p0}/a --next -sS -4 http://localhost:{p0}/b"),
        Parity("-4, then -4", "-sS -4 http://localhost:{p0}/a --next -sS -4 http://localhost:{p0}/b"),
        Parity("-4, then either, then -4, -x", "-sS -4 -x http://{0} http://a.test/a --next -sS -x http://{0} http://a.test/b --next -sS -4 -x http://{0} http://a.test/c"),
    ]

    private static let trafficClassCases: [Parity] = [
        Parity("--ip-tos, then another", "-sS --ip-tos CS5 http://{0}/a --next -sS --ip-tos CS1 http://{0}/b"),
        Parity("--ip-tos, then none", "-sS --ip-tos CS5 http://{0}/a --next -sS http://{0}/b"),
        Parity("--ip-tos, then the same", "-sS --ip-tos CS5 http://{0}/a --next -sS --ip-tos 160 http://{0}/b"),
        Parity("-Z, --ip-tos twice", "-sSZ --parallel-max 1 --ip-tos CS5 http://{0}/a http://{0}/b"),
    ]

    /// What one hop had, the next doesn't, unless it's decided for it anew.
    private static let proxyAndBackCases: [Parity] = [
        Parity("through a proxy, past it, and through it again", "-sSL -x {0} --noproxy 127.0.0.1 -w %{num_connects}:%{proxy_used} http://a.test/x",
               [answer(redirect(302, "http://{1}/y"), http())], [answer(redirect(302, "http://b.test/z"))]),
        Parity("the same with -U", "-sSL -x {0} -U u:p --noproxy 127.0.0.1 http://a.test/x", [answer(redirect(302, "http://{1}/y"), http())], [answer(redirect(302, "http://b.test/z"))]),
        Parity("--connect-to for one hop", "-sSL --connect-to a.test:80:{0} -w %{num_connects} http://a.test/x", [answer(redirect(302, "http://{1}/y"), http())],
               [answer(redirect(302, "http://a.test/z"))]),
        Parity("-Z, --connect-to for one hop", "-sSLZ --connect-to a.test:80:{0} -w %{num_connects} http://a.test/x", [answer(redirect(302, "http://{1}/y"), http())],
               [answer(redirect(302, "http://a.test/z"))]),
    ]

    private static let long = http(data: [UInt8](repeating: 0x78, count: 300_000))
    /// Started with some of the first three descriptors closed, as daemons do.
    private static let descriptorCases: [Parity] = [
        Parity("no stderr", "http://{0}/a http://{0}/b -o x -o y", [answer(long, long)], shell: "\"$@\" 2>&-"),
        Parity("no stderr, -v", "-v http://{0}/a http://{0}/b -o x -o y", [answer(long, long)], shell: "\"$@\" 2>&-"),
        Parity("no stdout", "-sS http://{0}/a http://{0}/b", [answer(long, long)], shell: "\"$@\" >&-"),
        Parity("no stdin, -T -", "-sS -T - http://{0}/a", shell: "\"$@\" <&-"),
        Parity("no stdin, -d @-", "-sS -d @- http://{0}/a", shell: "\"$@\" <&-"),
        Parity("none at all", "http://{0}/a http://{0}/b -o x -o y", [answer(long, long)], shell: "\"$@\" <&- >&- 2>&-"),
    ]

    /// Bodies from pipes that have a name.
    private static let pipeCases: [Parity] = [
        Parity("-T a named pipe", "-sS -T p http://{0}/", shell: "mkfifo p; (printf abc > p) & \"$@\"; rm p"),
        Parity("-T a named pipe, in pieces", "-sS -T p http://{0}/", shell: "mkfifo p; (printf abc; sleep 0.05; printf def) > p & \"$@\"; rm p"),
        Parity("-T a named pipe, nothing in it", "-sS -T p http://{0}/", shell: "mkfifo p; (: > p) & \"$@\"; rm p"),
        Parity("-T - from a named pipe", "-sS -T - http://{0}/", shell: "mkfifo p; (sleep 0.05; printf abc) > p & \"$@\" < p; rm p"),
        Parity("-T . from a named pipe", "-sS -T . http://{0}/", shell: "mkfifo p; (sleep 0.05; printf abc) > p & \"$@\" < p; rm p"),
        Parity("-F from a named pipe", "-sS -F x=@p -F y=1 http://{0}/", shell: "mkfifo p; (printf abc; sleep 0.05; printf def) > p & \"$@\"; rm p"),
        Parity("-d from a named pipe", "-sS -d @p http://{0}/", shell: "mkfifo p; (printf abc; sleep 0.05; printf def) > p & \"$@\"; rm p"),
        Parity("-T - twice from a named pipe", "-sS -T - http://{0}/a --next -sS -T - http://{0}/b", shell: "mkfifo p; (sleep 0.05; printf abc) > p & \"$@\" < p; rm p"),
        // (The first server hasn't asked for the body, which is there for the second.)
        Parity("-T a named pipe, and a 307", "-sSL -T p http://{0}/a", [answer(redirect(307, "/b"), http())], shell: "mkfifo p; (sleep 0.05; printf abc) > p & \"$@\"; rm p"),
        Parity("-T a pipe without a name", "-sS -T - http://{0}/", shell: "(printf abc; sleep 0.05; printf def) | \"$@\""),
    ]
}
