/// `-z`, ETags, and the pace of transfers.
extension Parity {
    private static func dated(_ name: String, _ condition: String, _ options: String = "") -> Parity {
        Parity(name, "--no-progress-meter -z '\(condition)' \(options) {0}/a", [answer(http())])
    }

    /// A server that pays no attention to the condition.
    private static let unconditional = answer(http("200 OK", "Last-Modified: Sun, 13 Sep 2020 12:26:40 GMT"), http())

    static let conditions: [Parity] = [
        "Wed 01 Sep 2021 12:18:00", "-Wed 01 Sep 2021 12:18:00", "+Sep 1 2021", "=Sep 1 2021", "2021-09-01", "20210901", "20210901 12:18:33", "2021 1 Sep",
        "Sun, 06 Nov 1994 08:49:37 GMT", "Sunday, 06-Nov-94 08:49:37 GMT", "Sun Nov  6 08:49:37 1994", "Nov 6 94", "Nov 6 70", "Nov 6 71", "Sep 1 2021 12:18 +0200",
        "Sep 1 2021 12:18 -0130", "Sep 1 2021 12:18 +1401", "Sep 1 2021 9:5", "Sep 1 2021 9:5:7", "Sep 1 2021 9:5:61", "Sep 1 2021 24:00", "Sep 1 2021 12:60", "12:00", "x",
        "Sep 1 1500", "Sep 1 1582", "Sep 1 1583", "Sep 1 1960", "Jan 1 1970", "Sep 40 2021", "Sep 31 2021", "Feb 30 2021", "Feb 29 2020", "Sep 0 2021", "Sep 1 9999", "Sep 1 12345",
        "Sep 1 2021 Tuesday", "Sept 1 2021", "September 1 2021", "Mon Tue Sep 1 2021", "Sep Oct 1 2021", "Sep 1 2021 gmt", "Sep 1 2021 Z", "Sep 1 2021 J", "", "-", "123456789",
        "Sep 1 2021 12:00 GMT x", "Thu Sep 2 12:00:00 2021 PST 5",
    ].map { dated("-z '\($0)'", $0) } + [
        "GMT", "UT", "UTC", "WET", "BST", "WAT", "AST", "ADT", "EST", "EDT", "CST", "CDT", "MST", "MDT", "PST", "PDT", "YST", "YDT", "HST", "HDT", "CAT", "AHST", "NT", "IDLW",
        "CET", "MET", "MEWT", "MEST", "CEST", "MESZ", "FWT", "FST", "EET", "WAST", "WADT", "CCT", "JST", "EAST", "EADT", "GST", "NZT", "NZST", "NZDT", "IDLE", "BRT", "IST", "MSK",
        "A", "I", "K", "M", "N", "Y",
    ].map { dated("-z in \($0)", "Sep 2 2021 12:00:00 \($0)") } + [
        dated("-z with -d", "Sep 1 2021", "-d x"),
        dated("-z with -I", "Sep 1 2021", "-I"),
        dated("-z with a header of its own", "Sep 1 2021", "-H 'If-Modified-Since: x'"),
        dated("-z with its header left out", "Sep 1 2021", "-H 'If-Modified-Since:'"),
        dated("-z before, with a header of its own", "-Sep 1 2021", "-H 'If-Unmodified-Since: x'"),
        dated("-z before, with the other's header", "-Sep 1 2021", "-H 'If-Modified-Since: x'"),
        Parity("-z twice", "-sS -z 'Sep 1 2021' -z 'Sep 2 2021' {0}/a"),
        Parity("-z through a redirect", "-sSL -z 'Sep 1 2021' {0}/a", [answer(redirect(302, "/b"), http())]),
        Parity("-z, an old document", "-sS -z 'Sep 1 2021' -w '%{http_code} %{size_download}\\n' {0}/a", [unconditional]),
        Parity("-z, an old document into a file", "-sS -z 'Sep 1 2021' -o f {0}/a", [unconditional]),
        Parity("-z, an old document over a file", "-sS -z 'Sep 1 2021' -o f {0}/a", [unconditional], files: ["f": bytes("old")]),
        Parity("-z, an old document, -i", "-sSi -z 'Sep 1 2021' {0}/a", [unconditional]),
        Parity("-z, an old document, -v", "-sSv -z 'Sep 1 2021' {0}/a", [unconditional], quirks: [.verbose]),
        Parity("-z, an old document, then another URL", "-sS -z 'Sep 1 2021' {0}/a {0}/b", [unconditional, unconditional]),
        Parity("-z, an old document, a range", "-sS -z 'Sep 1 2021' -r 0-1 {0}/a", [unconditional]),
        Parity("-z, a new document", "-sS -z 'Sep 1 2019' {0}/a", [unconditional]),
        Parity("-z, just that old", "-sS -z 'Sep 13 2020 12:26:40' {0}/a", [unconditional]),
        Parity("-z before, a new document", "-sS -z '-Sep 1 2019' {0}/a", [unconditional]),
        Parity("-z before, just that old", "-sS -z '-Sep 13 2020 12:26:40' {0}/a", [unconditional]),
        Parity("-z before, an old document", "-sS -z '-Sep 1 2021' {0}/a", [unconditional]),
        Parity("-z, an old document that isn't there", "-sS -z 'Sep 1 2021' {0}/a", [answer(http("404 No", "Last-Modified: Sun, 13 Sep 2020 12:26:40 GMT"))]),
        Parity("-z, a 304", "-sS -z 'Sep 1 2021' -o f -w '%{http_code}\\n' {0}/a", [answer(bytes("HTTP/1.1 304 Not Modified\r\n\r\n"))]),
        Parity("-z, a 304 over a file", "-sS -z 'Sep 1 2021' -o f {0}/a", [answer(bytes("HTTP/1.1 304 Not Modified\r\n\r\n"))], files: ["f": bytes("old")]),
        Parity("-z of an old document, -d", "-sS -z 'Sep 1 2021' -d x {0}/a", [unconditional]),

        // ETags.
        saving("--etag-save", "ETag: \"abc\" "), saving("--etag-save of a weak one", "etag: W/\"w\""), saving("--etag-save without one", "X: y"),
        saving("--etag-save of an empty one", "ETag:"), saving("--etag-save of a bare word", "ETag: abc"),
        Parity("--etag-save of two", "-sS --etag-save e {0}/a", [answer(http("200 OK", "ETag: \"1\"", "ETag: \"2\""))]),
        Parity("--etag-save of a 404", "-sS --etag-save e {0}/a", [answer(http("404 No", "ETag: \"1\""))], files: ["e": bytes("old")]),
        Parity("--etag-save of a 304", "-sS --etag-save e --etag-compare e {0}/a", [answer(bytes("HTTP/1.1 304 No\r\nETag: \"new\"\r\n\r\n"))], files: ["e": bytes("\"abcdefghi\"\n")]),
        Parity("--etag-save through a redirect", "-sSL --etag-save e {0}/a", [answer(redirect(302, "/b", "ETag: \"1\""), http())]),
        Parity("--etag-save through a redirect to another", "-sSL --etag-save e {0}/a", [answer(redirect(302, "/b", "ETag: \"1\""), http("200 OK", "ETag: \"2\""))]),
        Parity("--etag-save to standard output", "-sS --etag-save - {0}/a", [answer(http("200 OK", "ETag: \"1\""))]),
        Parity("--etag-save of a body cut short", "-sS --etag-save e {0}/a", [raw("HTTP/1.1 200 OK\r\nETag: \"1\"\r\nContent-Length: 10\r\n\r\nabc")]),
        Parity("--etag-save in a folder that isn't there", "--no-progress-meter --etag-save no/dir/e -w '%{exitcode}' {0}/a", [answer(http("200 OK", "ETag: \"1\""))]),
        Parity("--etag-save with --create-dirs", "-sS --create-dirs --etag-save a/dir/e {0}/a", [answer(http("200 OK", "ETag: \"1\""))]),
        Parity("--etag-save, a server that's gone", "-sS --etag-save e http://127.0.0.1:1/", files: ["e": bytes("old")]),
        Parity("--etag-save, two URLs", "-sS --etag-save e {0}/a {0}/b"),
        Parity("--etag-compare, two URLs", "-sS --etag-compare e {0}/a {0}/b", files: ["e": bytes("\"1\"")]),
        comparing("--etag-compare", "\"abc\"\n"), comparing("--etag-compare of two lines", "\"x\"\r\n\"y\"\n"), comparing("--etag-compare of nothing", ""),
        comparing("--etag-compare of a blank line", "\n"), comparing("--etag-compare with blanks", "  \"x\"  \n"),
        Parity("--etag-compare without the file", "--no-progress-meter --etag-compare e {0}/a"),
        Parity("--etag-compare with a header of its own", "-sS --etag-compare e -H 'If-None-Match: zz' -H 'X: y' {0}/a", files: ["e": bytes("\"1\"")]),
        Parity("--etag-compare and -H after it", "-sS -H 'A: b' --etag-compare e -H 'X: y' {0}/a", files: ["e": bytes("\"1\"")]),

        // Nowhere.
        Parity("--out-null", "-sS --out-null {0}/a"),
        Parity("--out-null, then a second URL", "-sS --out-null {0}/a {0}/b"),
        Parity("--out-null for the second", "-sS -o f --out-null {0}/a {0}/b"),
        Parity("--out-null, -i and -w", "-sSi --out-null -w '%{size_download} %{filename_effective}|' {0}/a"),
        Parity("--out-null and -o for one URL", "--no-progress-meter --out-null -o f {0}/a"),
        Parity("--out-null, a body cut short", "-sS --out-null {0}/a", [raw("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc")]),

        // The pace: what isn't one.
        refused("--rate", "abc"), refused("--rate", "0/s"), refused("--rate", "1001/s"), refused("--rate", "2/x"), refused("--rate", "2/"), refused("--rate", "1.5/s"), refused("--rate", "-1/s"),
        refused("--rate", "5/0s"), refused("--rate", ""), refused("--rate", "/s"), refused("--rate", "5/2 s"),
        refused("--limit-rate", "abc"), refused("--limit-rate", "-1"), refused("--limit-rate", ""), refused("--limit-rate", "1X"), refused("--limit-rate", "1kk"),
        refused("-Y", "abc"), refused("-Y", "-1"), refused("-y", "abc"), refused("-y", "-1"), refused("-Y", ""),
        Parity("--rate for one URL", "-sS --rate 1/d {0}/a"),
        Parity("--limit-rate 0", "-sS --limit-rate 0 {0}/a"),
        Parity("--limit-rate of a small body", "-sS --limit-rate 1M {0}/a"),
        Parity("-Y 0 -y 1", "-sS -Y 0 -y 1 {0}/a"),
    ]

    private static func saving(_ name: String, _ field: String) -> Parity {
        Parity(name, "-sS --etag-save e {0}/a", [answer(http("200 OK", field))], files: ["e": bytes("old one, longer")])
    }

    private static func comparing(_ name: String, _ text: String) -> Parity {
        Parity(name, "-sS --etag-compare e {0}/a", files: ["e": bytes(text)])
    }

    private static func refused(_ option: String, _ value: String) -> Parity { Parity("\(option) '\(value)'", "-sS \(option) '\(value)' {0}/a") }

    /// Real time.
    static let paced: [Parity] = [
        Parity("--rate 4/s", "-sS --rate 4/s {0}/a {0}/b {0}/c -w '%{urlnum}\\n'"),
        Parity("-Y and -y", "-sS -Y 1000 -y 1 {0}/a", [[.readRequest, .send(bytes("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc")), .waitForClose]]),
        Parity("-y without an answer", "-sS -y 1 {0}/a", [[.readRequest, .waitForClose]]),
        Parity("--limit-rate", "-sS --limit-rate 200k -o f {0}/a -w '%{size_download} %{http_code}'", [answer(http(data: large))]),
        Parity("--limit-rate of an upload", "-sS --limit-rate 200k -T f {0}/a -w '%{size_upload} %{http_code}'", files: ["f": large]),
        Parity("--limit-rate past -m", "-s --limit-rate 50k -m 1 -o /dev/null -w '%{http_code}' {0}/a", [answer(http(data: large))]),
    ]
}
