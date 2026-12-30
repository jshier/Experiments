/// `-Z`: transfers side by side. One at a time (`--parallel-max 1`) they come in order; otherwise each has its own server or file, or the order isn't
/// compared.
extension Parity {
    private static let shown = "-w '%{urlnum} %{exitcode} %{http_code} %{num_connects}\\n'"
    private static let refused = [ScriptedServer.Step.readRequest, .close]
    /// Three connections that answer one request each.
    private static let one = [answer(http())]

    static let parallel: [Parity] = [
        Parity("-Z, one URL", "-sSZ {0}/a"),
        // A success before the body is out, and the connection used again: more is read on it.
        Parity("-Z, an answer before the body, twice", "-sSZ --parallel-max 1 -T f {0}/a -T f {0}/b",
               [[.readHead, .send(http()), .readBody, .readHead, .send(http()), .readBody]], files: ["f": Array(repeating: 0x61, count: 4 << 20)]),
        Parity("-Z, two servers", "-sSZ {0}/a {1}/b", one, one, quirks: [.unordered]),
        Parity("-Z, files", "-sSZ -o f {0}/a -o g {1}/b", [answer(http(body: "one"))], [answer(http(body: "two"))]),
        Parity("-Z -O", "-sSZO {0}/a -O {1}/b", one, one),
        Parity("-Z of a glob, one at a time", "-sSZ --parallel-max 1 \(shown) -o 'f#1' {0}/[1-5]"),
        Parity("-Z of a glob, one by one to standard output", "-sSZ --parallel-max 1 \(shown) {0}/{a,b,c}"),
        Parity("-Z, three connections", "-sSZ --http1.1 {0}/[1-3]", [
            [.readRequest, .open(1), .wait(2), .wait(3), .send(http())], [.readRequest, .open(2), .wait(1), .wait(3), .send(http())],
            [.readRequest, .open(3), .wait(1), .wait(2), .send(http())],
        ], quirks: [.unordered]),
        Parity("-Z --parallel-immediate", "-sSZ --parallel-immediate {0}/a {1}/b", one, one, quirks: [.unordered]),
        Parity("-Z --parallel-max-host 1", "-sSZ --parallel-max-host 1 {0}/[1-3]", quirks: [.unordered]),
        Parity("-Z --no-parallel", "-sSZ --no-parallel \(shown) {0}/a {0}/b"),
        Parity("--parallel-immediate alone", "-sS --parallel-immediate {0}/a"),
        Parity("--parallel-max 0", "-sSZ --parallel-max 0 {0}/a"),
        Parity("--parallel-max, a word", "-sSZ --parallel-max x {0}/a"),
        Parity("--parallel-max, negative", "-sSZ --parallel-max -3 {0}/a"),
        Parity("--parallel-max-host, a word", "-sSZ --parallel-max-host x {0}/a"),
        Parity("-Z, one refused", "-sSZ --parallel-max 1 \(shown) http://127.0.0.1:1/ {0}/a"),
        Parity("-Z, the last refused", "-sSZ --parallel-max 1 \(shown) {0}/a http://127.0.0.1:1/"),
        Parity("-Z, the first failure counts", "-sSZf --parallel-max 1 \(shown) {0}/a http://127.0.0.1:1/ {0}/b", [answer(http("404 No")), answer(http())]),
        Parity("-Z, no answer", "-sSZ --parallel-max 1 \(shown) {0}/a {0}/b", [refused, answer(http())]),
        Parity("-Z, half an answer", "-sSZ --parallel-max 1 \(shown) {0}/a {0}/b", [raw("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nabc"), answer(http())]),
        Parity("-Z --fail-early", "-sSZ --fail-early --parallel-max 1 \(shown) {0}/a {0}/b {0}/c", [refused]),
        Parity("-Z --fail-early, another under way", "-sSZ --fail-early -w '%{urlnum} %{exitcode}\\n' {0}/a {1}/b", [[.readRequest, .wait(1), .close]], [[.readRequest, .open(1), .waitForClose]]),
        Parity("-Z, a scheme that isn't", "-sSZ --parallel-max 1 -w '%{urlnum} %{exitcode}\\n' foo://a/ {0}/a"),
        Parity("-Z, a bad glob", "-sSZ -w '%{urlnum} %{exitcode} %{errormsg}\\n' {0}/a '{0}/{b'"),
        Parity("-Z, nothing to upload", "-sSZ -w '%{urlnum} %{exitcode}\\n' -T none {0}/a {0}/b"),
        Parity("-ZL", "-sSZL --parallel-max 1 {0}/a {0}/b", [answer(redirect(302, "/c"), http(), http())]),
        Parity("-ZL, two chains", "-sSZL -o f {0}/a -o g {1}/b", [answer(redirect(302, "/c"), http(body: "one"))], [answer(redirect(301, "/d"), http(body: "two"))]),
        Parity("-ZL to another server", "-sSZL {0}/a", [answer(redirect(302, "http://{1}/b"))], one),
        Parity("-ZL, too many", "-sSZL --max-redirs 1 {0}/a", [answer(redirect(302, "/b"), redirect(302, "/c"))]),
        Parity("-Z -d", "-sSZ --parallel-max 1 -d a=b {0}/a {0}/b"),
        Parity("-Z -T", "-sSZ -T f {0}/a -T g {1}/b", one, one, files: ["f": bytes("one"), "g": large], quirks: [.unordered]),
        Parity("-Z -T -, chunked", "-sSZ -T - {0}/a", input: bytes("some text")),
        Parity("-Z, a large body from memory", "-sSZ --data-binary @- -H Expect: {0}/a", input: large),
        Parity("-Z -T, answered early with an error", "-sSZ -T f {0}/a", [[.readHead, .send(bytes("HTTP/1.1 413 No\r\nContent-Length: 2\r\n\r\nno")), .close]], files: ["f": huge], quirks: [.unreadBody]),
        Parity("-Z, Expect answered", "-sSZ -T f {0}/a", [[.readHead, .send(bytes("HTTP/1.1 100 Continue\r\n\r\n")), .readBody, .send(http())]], files: ["f": huge]),
        Parity("-Z, Expect refused", "-sSZ --expect100-timeout 60 -T f {0}/a", [[.readHead, .send(http("417 No")), .readRequest, .send(http())], answer(http())], files: ["f": huge]),
        Parity("-Zf, Expect refused", "-sSZf --expect100-timeout 60 -T f {0}/a", [[.readHead, .send(http("417 No")), .readRequest, .send(http())], answer(http())], files: ["f": huge]),
        Parity("-Z, Expect refused after all of standard input", "-sSZ --expect100-timeout 0.01 -T - {0}/a", [[.readHead, .readBody, .send(http("417 No"))], answer(http())], input: large, quirks: [.unreadBody]),
        Parity("-Z, Expect refused after some of standard input", "-sSZ --expect100-timeout 0.01 -T - {0}/a", [[.readHead, .read(1000), .send(http("417 No")), .waitForClose], answer(http())], input: huge, quirks: [.unreadBody]),
        Parity("-Z, an echo", "-sSZ --data-binary @f -H Expect: {0}/a", [[.readHead, .send(bytes("HTTP/1.1 200 OK\r\nContent-Length: \(huge.count)\r\n\r\n")), .echoBody]], files: ["f": huge]),
        Parity("-Z, closed when the next request comes", "-sSZ --parallel-max 1 {0}/a {0}/b", [[.readRequest, .send(http()), .readRequest, .close], answer(http())]),
        Parity("-Z, a second response at once", "-sSZ --parallel-max 1 {0}/a {0}/b", [answer(http() + http(body: "evil"), http()), answer(http(body: "good"))]),
        Parity("-Z, a cookie for the next", "-sSZ --parallel-max 1 -b none {0}/a {0}/b", [answer(http("200 OK", "Set-Cookie: a=b"), http())]),
        Parity("-Z -c", "-sSZ -c jar {0}/a", [answer(http("200 OK", "Set-Cookie: a=b; Max-Age=0"))]),
        Parity("-Z -x", "-sSZ --parallel-max 1 -x {0} http://a.test/x http://b.test/y"),
        Parity("-Z, a tunnel refused", "-sSZ -x http://{0} https://a.test/x", [[.readHead, .send(Array("HTTP/1.1 403 No\r\nContent-Length: 2\r\n\r\nno".utf8)), .close]]),
        Parity("-Z -i", "-sSZi {0}/a"),
        Parity("-Z -v", "-sSZv {0}/a", quirks: [.verbose]),
        Parity("-Z -D", "-sSZ --parallel-max 1 -D heads {0}/a {0}/b"),
        Parity("-Z --skip-existing", "-sSZ --skip-existing -w '%{urlnum}\\n' -o f {0}/a -o g {0}/b", files: ["f": bytes("old")]),
        Parity("-Z --compressed --raw", "-sSZ --raw {0}/a", [answer(bytes("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n"))]),
        Parity("-Z, a name that isn't", "-sSZ --parallel-max 1 http://nope.invalid/ {0}/a"),
        Parity("-Z --remove-on-error", "-sSZ --remove-on-error -o f {0}/a", [raw("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nabc")]),
        Parity("-Zf --fail-with-body", "-sSZ --fail-with-body {0}/a", [answer(http("404 No"))]),
    ]

    static let timedParallel: [Parity] = [
        Parity("-Z -Y and -y", "-sSZ -Y 1000 -y 1 {0}/a", [[.readRequest, .send(bytes("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc")), .waitForClose]]),
        Parity("-Z -y without an answer", "-sSZ -y 1 {0}/a", [[.readRequest, .waitForClose]]),
        Parity("-Z -m, one of two", "-sSZ -m 0.4 \(shown) {0}/a {1}/b", [[.readRequest, .waitForClose]], one),
        Parity("-Z --retry", "-sSZ --retry 1 --parallel-max 1 -w '%{urlnum} %{num_retries} %{http_code}\\n' {0}/a {0}/b", [answer(http("503 No"), http(), http())]),
        Parity("-Z --retry used up", "--no-progress-meter -Z -f --retry 1 {0}/a", [answer(http("503 No")), answer(http("503 No"))]),
    ]
}
