import BytesTestSupport

/// The command line's part of the survey of 2027-01-01: items 21 to 29 of `Writeups/Network-Survey-2027-01-01.md`.
extension Parity {
    static let commandCases: [Parity] = attributeCases + failureCases + writeOutCases + dateCases + smallCases + terminalCases + listedCases + continuedCases + idleCases + slipCases

    private static let typed = http("200 OK", "Content-Type: text/x")
    private static let missing = http("404 No", body: "no\n")
    private static let unavailable = http("503 No", body: "no\n")

    /// `--xattr`. (``Parity/check(timeout:allowsFewer:sourceLocation:)`` compares every file's attributes.)
    private static let attributeCases: [Parity] = [
        Parity("--xattr, a type", "-sS --xattr -o f {0}/a", [answer(typed)]),
        Parity("--xattr, all of a URL", "-sS --xattr -e http://u:p@r.test/ -o f http://a:b@{0}/x/../a?q=1#f", [answer(typed)]),
        Parity("--xattr, a redirect", "-sSL --xattr -e ';auto' -o f {0}/a", [answer(redirect(302, "/b"), http())]),
        Parity("--xattr, an address in short", "-sS --xattr -o f http://127.1:{p0}/a"),
        Parity("--xattr, 404", "-sS --xattr -o f {0}/a", [answer(missing)]),
        Parity("--xattr, 404 and -f", "-sS --xattr -f -o f {0}/a", [answer(missing)]),
        Parity("--xattr, 404 and --fail-with-body", "-sS --xattr --fail-with-body -o f {0}/a", [answer(missing)]),
        Parity("--xattr, cut short", "-sS --xattr -o f {0}/a", [raw("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nabc")]),
        Parity("--xattr, an empty body", "-sS --xattr -o f {0}/a", [answer(http(body: ""))]),
        Parity("--xattr, standard output", "-sS --xattr {0}/a", shell: "\"$@\" > f"),
        Parity("--xattr, -C -", "-sS --xattr -C - -o f {0}/a", [answer(http("206 Part", "Content-Range: bytes 3-5/6"))], files: ["f": bytes("abc")]),
        Parity("--xattr and -R", "-sSR --xattr -o f {0}/a", [answer(http("200 OK", "Last-Modified: Sun, 06 Nov 1994 08:49:37 GMT"))], quirks: [.times]),
        Parity("--xattr, -O twice", "-sSO --xattr {0}/a -O {0}/b"),
        Parity("--xattr, -Z", "-sSZO --parallel-max 1 --xattr {0}/a -O {0}/b"),
    ]

    /// `--fail-with-body` is a failure; of it and `-f` the last counts.
    private static let failureCases: [Parity] = [
        Parity("--fail-with-body -f", "-sS --fail-with-body -f {0}/a", [answer(missing)]),
        Parity("--fail-with-body --fail", "-sS --fail-with-body --fail {0}/a", [answer(missing)]),
        Parity("-f --fail-with-body", "-sS -f --fail-with-body {0}/a", [answer(missing)]),
        Parity("--fail-with-body --no-fail", "-sS --fail-with-body --no-fail {0}/a", [answer(missing)]),
        Parity("-f --no-fail-with-body", "-sS -f --no-fail-with-body {0}/a", [answer(missing)]),
        Parity("--fail-with-body -f --no-fail-with-body", "-sS --fail-with-body -f --no-fail-with-body {0}/a", [answer(missing)]),
        Parity("--fail-with-body --remove-on-error", "-sS --fail-with-body --remove-on-error -o f {0}/a", [answer(missing)]),
        Parity("--fail-with-body --remove-on-error, -Z", "-sSZ --fail-with-body --remove-on-error -o f {0}/a", [answer(missing)]),
        Parity("--fail-with-body --remove-on-error, all well", "-sS --fail-with-body --remove-on-error -o f {0}/a"),
        Parity("--fail-with-body -R", "-sSR --fail-with-body -o f {0}/a", [answer(http("404 No", "Last-Modified: Sun, 06 Nov 1994 08:49:37 GMT"))],
               shell: "\"$@\"; [ f -nt /usr ] && echo newer"),
        Parity("--fail-with-body, an empty body", "-sS --fail-with-body -o f {0}/a", [answer(http("404 No", body: ""))]),
        Parity("--fail-with-body --retry", "-sS --fail-with-body --retry 2 --retry-delay 0.01 {0}/a", [answer(unavailable, unavailable, http())]),
        Parity("--fail-with-body --retry, used up", "-sS --fail-with-body --retry 1 --retry-delay 0.01 -o f {0}/a", [answer(unavailable, unavailable)]),
        Parity("--fail-with-body --retry of a 404", "-sS --fail-with-body --retry 2 --retry-delay 0.01 {0}/a", [answer(missing, http())]),
        Parity("--fail-with-body --retry-all-errors", "-sS --fail-with-body --retry 2 --retry-delay 0.01 --retry-all-errors -o f {0}/a", [answer(missing, missing, http())]),
        Parity("--fail-with-body --retry-all-errors, -Z", "-sSZ --fail-with-body --retry 2 --retry-delay 0.01 --retry-all-errors -o f {0}/a", [answer(missing, missing, http())]),
    ]

    private static let numbers = "-w '%{urlnum} %{xfer_id} %{conn_id} %{num_retries}\\n'"
    private static let parts = "-w '%{url.scheme}|%{url.user}|%{url.password}|%{url.host}|%{url.port}|%{url.path}|%{url.query}|%{url.fragment}|%{urle.host}|%{urle.path}|%{url_effective}|%{scheme}\\n'"

    /// What `-w` says.
    private static let writeOutCases: [Parity] = [
        Parity("%{xfer_id} of a glob", "-sS \(numbers) {0}/[1-2] {0}/c"),
        Parity("%{xfer_id} after --next", "-sS \(numbers) {0}/a --next -sS \(numbers) {0}/b"),
        Parity("%{xfer_id} of another try", "-sS --retry 1 --retry-delay 0.01 \(numbers) {0}/a {0}/b", [answer(unavailable, http(), http())]),
        Parity("%{xfer_id}, --skip-existing", "-sS --skip-existing -o f \(numbers) {0}/a {0}/b", files: ["f": bytes("x")]),
        Parity("%{xfer_id}, a bad URL", "-sS \(numbers) 'http://a b/' {0}/b"),
        Parity("%{xfer_id}, -Z", "-sSZ --parallel-max 1 \(numbers) {0}/[1-2] {0}/c"),
        Parity("--trace-ids of a glob", "-sSv --trace-ids {0}/[1-2]", shell: "\"$@\" 2>&1 | grep GET"),
        Parity("%{referer}, ;auto", "-sSL -e 'http://x.test/;auto' -w '%{referer}' {0}/a", [answer(redirect(302, "/b"), redirect(302, "/c"), http())]),
        Parity("%{referer}, ;auto alone", "-sSL -e ';auto' -w '%{referer}' http://u:p@{0}/a#f", [answer(redirect(302, "/b"), http())]),
        Parity("%{referer}, ;auto, nothing followed", "-sSL -e 'http://x.test/;auto' -w '%{referer}' {0}/a"),
        Parity("%{referer} of a header", "-sS -H 'Referer: q' -w '%{referer}' {0}/a"),
        Parity("%{size_request} with a body", "-sS -d 12345 -w '%{size_request} %{size_upload}' {0}/a"),
        Parity("%{size_request} without one", "-sS -w '%{size_request} %{size_upload}' {0}/a"),
        Parity("%{size_request}, a 307", "-sSL -d 12345 -w '%{size_request} %{size_upload}' {0}/a", [answer(redirect(307, "/b"), http())]),
        Parity("%{size_request}, a 302", "-sSL -d 12345 -w '%{size_request} %{size_upload}' {0}/a", [answer(redirect(302, "/b"), http())]),
        Parity("%{size_request}, -Z", "-sSZL -d 12345 -w '%{size_request} %{size_upload}' {0}/a", [answer(redirect(307, "/b"), http())]),
        Parity("%{filename_effective} of /dev/null", "-sS -o /dev/null -w '[%{filename_effective}]' {0}/a"),
        Parity("%{filename_effective} of --out-null", "-sS --out-null -w '[%{filename_effective}]' {0}/a"),
        Parity("%{filename_effective} of -", "-sS -o - -w '[%{filename_effective}]' {0}/a"),
        Parity("%{url.path}, --path-as-is", "-sS --path-as-is \(parts) {0}/a/../b"),
        Parity("%{url.path}", "-sS \(parts) {0}/a/../b"),
        Parity("%{url.host}, 127.1", "-sS \(parts) http://127.1:{p0}/a"),
        Parity("%{url.host}, a number", "-sS \(parts) http://2130706433:{p0}/a"),
        Parity("%{url.host}, in hexadecimal", "-sS \(parts) http://0x7f.1:{p0}/a"),
        Parity("%{url.host}, a dot after it", "-sS \(parts) http://127.0.0.1.:{p0}/a"),
        Parity("%{url.host}, capitals", "-sS \(parts) http://LOCALHOST:{p0}/a"),
        Parity("%{url.host}, IPv6 in full", "-sSg \(parts) http://[0:0:0:0:0:0:0:1]:{p0}/a", address: .ipv6),
        Parity("%{url.…}, everything", "-sS \(parts) http://u:p%40@{0}/%41/a?b#c"),
    ]

    private static func dated(_ name: String, _ date: String) -> Parity {
        Parity("-R, \(name)", "-sSR -o f {0}/a", [answer(http("200 OK", "Last-Modified: \(date)"))], quirks: [.times])
    }

    /// Dates that aren't HTTP's.
    private static let dateCases: [Parity] = [
        dated("a zone", "Sun, 06 Nov 1994 08:49:37 +0200"), dated("a zone's name", "Sun, 06 Nov 1994 08:49:37 PST"), dated("no weekday", "06 Nov 1994 08:49:37 GMT"),
        dated("one digit", "Sun, 6 Nov 1994 8:49:37 GMT"), dated("a plain number", "19941106"),
        // (A Retry-After in the past is none at all: nothing waits for it.)
        Parity("Retry-After, a zone", "-sS --retry 1 --retry-delay 0.01 {0}/a", [answer(http("503 No", "Retry-After: 6 Nov 1994 08:49:37 +0200", body: "no\n"), http())]),
        Parity("Retry-After, a zone, too long", "-sS --retry 1 --retry-max-time 100 {0}/a", [answer(http("503 No", "Retry-After: 6 Nov 2094 08:49:37 +0200", body: "no\n"), http())]),
    ]

    private static func named(_ name: String, _ disposition: String) -> Parity {
        Parity("-J, \(name)", "-sSOJ {0}/a", [answer(http("200 OK", "Content-Disposition: \(disposition)"))])
    }

    private static let smallCases: [Parity] = [
        Parity("--buffer", "-sS --buffer {0}/a"), Parity("-N --buffer", "-sSN --buffer {0}/a"), Parity("--no-buffer --buffer", "-sS --no-buffer --buffer {0}/a"),
        named("a blank before the name", "attachment; filename= f.txt"), named("blanks before quotes", "attachment; filename=  \"f.txt\""), named("a blank in quotes", "attachment; filename=\" f.txt\""),
        named("nothing but blanks", "attachment; filename=   ; x=y"), named("a tab", "attachment; filename=\tf.txt"),
        Parity("--no-clobber, 99 there", "-sS --no-clobber -o f {0}/a", shell: "echo > f; i=1; while [ $i -le 99 ]; do echo > f.$i; i=$((i + 1)); done; \"$@\"; c=$?; cat f.100; rm f*; exit $c"),
        Parity("--no-clobber, 100 there", "-sS --no-clobber -o f {0}/a", shell: "echo > f; i=1; while [ $i -le 100 ]; do echo > f.$i; i=$((i + 1)); done; \"$@\"; c=$?; ls f.101; rm f*; exit $c"),
        Parity("-H without a name", "-sS -H ': x' -H ':' -H ';' -H ' : y' {0}/a"),
        Parity("-H from a file, without a name", "-sS -H @h {0}/a", files: ["h": bytes(": x\nA: b\n:\n")]),
        Parity("-o #<x>, no such glob", "-sS -o '#<x>' {0}/{a,b}"), Parity("-o #<x>, no glob", "-sS -o '#<x>' {0}/a"), Parity("-o #<x>, -Z", "-sSZ -o '#<x>' {0}/{a,b}"),
        Parity("-C - with -T", "-sS -C - -T f {0}/a", files: ["f": bytes("abcdef")]),
        Parity("-C 2 with -T", "-sS -C 2 -T f {0}/a", files: ["f": bytes("abcdef")]),
        Parity("-C 0 with -T", "-sS -C 0 -T f {0}/a", files: ["f": bytes("abcdef")]),
        Parity("-C - with -d", "-sS -C - -d a=b {0}/a {0}/b"), Parity("-C - with -d, -Z", "-sSZ -C - -d a=b {0}/a {0}/b"), Parity("-C - with -d, -w", "-sS -C - -d a=b -w %{exitcode} {0}/a"), Parity("-C 0 with -d", "-sS -C 0 -d a=b {0}/a"),
        Parity("-T ''", "-sS -T '' {0}/a"), Parity("-T '' before another", "-sS -T '' -T f {0}/a {0}/b", files: ["f": bytes("text")]), Parity("-T '', -Z", "-sSZ -T '' {0}/a"),
        Parity("-T '' with -d", "-sS -T '' -d a=b {0}/a"), Parity("-T '' with -I", "-sSI -T '' {0}/a", [answer(http(body: ""))]),
        Parity("- alone", "-sS -"), Parity("- before a URL", "-sS - {0}/a"),
        Parity("http://:@host", "-sS http://:@{0}/a"), Parity("http://:@host with -u", "-sS -u a:b http://:@{0}/a"), Parity("http://u:@host", "-sS http://u:@{0}/a"),
        Parity("http://:p@host", "-sS http://:p@{0}/a"), Parity("http://:@proxy", "-sS -x http://:@{0} http://a.test/a"),
        Parity("http://:@host, redirected to", "-sSL -u a:b {0}/a", [answer(redirect(302, "http://:@{0}/b"), http())]),
    ]

    private static let binary = http(data: [0, 1, 2, 3])
    /// (`script` gives a program a terminal. Its own input is one that says nothing of a width.)
    private static let terminal = "script -q /dev/null \"$@\" < /dev/null"
    private static let terminalCases: [Parity] = [
        Parity("binary to a terminal, -s", "-s {0}/a", [answer(binary)], shell: terminal), Parity("binary to a terminal, -sS", "-sS {0}/a", [answer(binary)], shell: terminal),
        Parity("binary to a terminal, -s -o -", "-s -o - {0}/a", [answer(binary)], shell: terminal), Parity("text to a terminal, -s", "-s {0}/a", shell: terminal),
        Parity("-#, 40 columns", "-# -o f {0}/a", environment: ["COLUMNS": "40"]), Parity("-#, 120 columns", "-# -o f {0}/a", environment: ["COLUMNS": "120"]),
        Parity("-#, no columns", "-# -o f {0}/a", environment: ["COLUMNS": "x"]), Parity("-#, 20 columns", "-# -o f {0}/a", environment: ["COLUMNS": "20"]),
        Parity("a warning, 40 columns", "--no-progress-meter -r 5 {0}/a", environment: ["COLUMNS": "40"]), Parity("a warning, 120 columns", "--no-progress-meter -r 5 {0}/a", environment: ["COLUMNS": "120"]),
    ]

    private static let two = bytes("http://{0}/one\nhttp://{0}/two\n")
    /// URLs from a file.
    private static let listedCases: [Parity] = [
        Parity("--url @FILE", "-sS --url @l", files: ["l": two]), Parity("@FILE", "-sS @l", files: ["l": two]), Parity("--url @-", "-sS --url @-", input: two),
        Parity("--url=@FILE", "-sS --url=@l", files: ["l": two]), Parity("@FILE after --", "-sS -- @l", files: ["l": two]),
        Parity("--url @FILE, -Z", "-sSZ --parallel-max 1 --url @l", files: ["l": two]),
        Parity("--url @FILE, -o before", "-sS -o x --url @l", files: ["l": two]), Parity("--url @FILE, -o twice after", "-sS --url @l -o x -o y", files: ["l": two]),
        Parity("--url @FILE and another", "-sS -o x --url @l {0}/c", files: ["l": two]), Parity("--url @FILE after another", "-sS -o x {0}/c --url @l", files: ["l": two]),
        Parity("--url @FILE, -O and -o", "-sS -O -o y --url @l", files: ["l": two]), Parity("--url @FILE, -o -", "-sS -o - --url @l", files: ["l": two]),
        Parity("--url @FILE, -T", "-sS -T f --url @l", files: ["l": two, "f": bytes("text")]), Parity("--url @FILE, -T twice", "-sS -T f -T g --url @l", files: ["l": two, "f": bytes("text"), "g": bytes("more")]),
        Parity("--url @FILE, -d", "-sS -d a=b --url @l", files: ["l": two]), Parity("--url @FILE, -G", "-sSG -d a=b --url @l", files: ["l": two]), Parity("--url @FILE, -I", "-sSI --url @l", files: ["l": two]),
        Parity("--url @FILE, -w", "-sS -w '%{urlnum} %{xfer_id} %{filename_effective}\\n' --url @l", files: ["l": two]),
        Parity("--url @FILE, --output-dir", "-sS --create-dirs --output-dir d --url @l", files: ["l": two]), Parity("--url @FILE, --next", "-sS --url @l --next -sS {0}/c", files: ["l": two]),
        Parity("--url @FILE, -J", "-sSJ --url @l", [answer(http("200 OK", "Content-Disposition: attachment; filename=f"), http())], files: ["l": two]),
        Parity("--url @FILE, comments and blank lines", "-sS --url @l", files: ["l": bytes("# x\n\nhttp://{0}/one\n   \n  # y\nhttp://{0}/two")]),
        Parity("--url @FILE, globs", "-sS --url @l", files: ["l": bytes("http://{0}/g[1-3]\nhttp://{0}/{a,b}\n")]), Parity("--url @FILE, -o #1", "-sS -o x#1 --url @l", files: ["l": two]),
        Parity("--url @FILE, a glob before", "-sS -o x#1 -o y#1 {0}/[1-2] --url @l", files: ["l": two]),
        Parity("--url @FILE, no file", "-sS --url @l"), Parity("@FILE, no file", "-sS @l {0}/a"), Parity("--url @", "-sS --url @"), Parity("@ alone", "-sS @"),
        Parity("--url @FILE, nothing in it", "-sS --url @l", files: ["l": []]), Parity("--url @FILE, nothing in it, and another", "-sS --url @l {0}/a", files: ["l": []]),
        Parity("--url @FOLDER", "-sS --url @d", files: ["d/": []]), Parity("url = @FILE", "-sS -K k", files: ["k": bytes("url = @l\n"), "l": two]), Parity("url = @FILE, no file", "-sS -K k", files: ["k": bytes("url = @l\n")]),
        Parity("url = @- after -K -", "-sS -K -", input: bytes("url = @-\nhttp://{0}/one\n")), Parity("--expand-url @FILE", "-sS --variable f=l --expand-url '@{{f}}'", files: ["l": two]),
        Parity("--url @FILE, no name", "-sS --url @l", files: ["l": bytes("http://{0}/\nhttp://{0}\nhttp://{0}/x/\n")]),
        Parity("--url @FILE, a folder's name twice", "-sS --no-clobber --url @l", files: ["l": bytes("http://{0}/one\nhttp://{0}/p/one\n")]),
        Parity("--url @FILE, a bad URL in it", "-sS --url @l", files: ["l": bytes("http://a b/x\nhttp://{0}/two\n")]),
        Parity("--url @FILE, blanks around", "-sS --url @l", files: ["l": bytes("  http://{0}/one \t\n")]), Parity("--url @FILE, CR LF", "-sS --url @l", files: ["l": bytes("http://{0}/one\r\nhttp://{0}/two\r\n")]),
    ]

    private static func part(_ start: Int, _ text: String, _ length: Int? = nil) -> String {
        "HTTP/1.1 206 Part\r\nContent-Range: bytes \(start)-9/10\r\nContent-Length: \(length ?? 10 - start)\r\n\r\n\(text)"
    }

    private static let again = "--retry 2 --retry-delay 0.01 --retry-all-errors"
    /// `--retry` with `-C -`: from what the file has by then.
    private static let continuedCases: [Parity] = [
        Parity("--retry -C -, cut twice", "-sS \(again) -C - -o f {0}/a", [raw(part(3, "345")), raw(part(6, "67")), raw(part(8, "89"))], files: ["f": bytes("012")]),
        Parity("--retry -C - --compressed, cut", "-sS --compressed \(again) -C - -o f {0}/a", [raw(part(3, "345")), raw(part(3, "3456789"))], files: ["f": bytes("012")]),
        Parity("--retry -C -, cut twice, -Z", "-sSZ \(again) -C - -o f {0}/a", [raw(part(3, "345")), raw(part(6, "67")), raw(part(8, "89"))], files: ["f": bytes("012")]),
        Parity("--retry -C -, cut, all there by then", "-sS \(again) -C - -o f {0}/a", [raw(part(3, "3456789", 8)), raw("HTTP/1.1 416 No\r\nContent-Range: bytes */10\r\nContent-Length: 0\r\n\r\n")], files: ["f": bytes("012")]),
        Parity("--retry -C -, no file", "-sS \(again) -C - -o f {0}/a", [raw("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nabc"), answer(http())]),
        Parity("--retry -C 3, cut", "-sS \(again) -C 3 -o f {0}/a", [raw(part(3, "345")), raw(part(3, "3456789"))], files: ["f": bytes("012")]),
        Parity("--retry -C -, no ranges", "-sS \(again) -C - -o f {0}/a", [answer(http()), answer(http()), answer(http())], files: ["f": bytes("012")]),
        Parity("--retry -C -, -f, 503", "-sS -f \(again) -C - -o f {0}/a", [answer(unavailable), raw(part(3, "3456789"))], files: ["f": bytes("012")]),
        Parity("--retry -C - of two", "-sS \(again) -C - -o f -o g {0}/a {0}/b", [raw(part(3, "345")), raw(part(6, "6789")), raw(part(1, "12")), raw(part(3, "3456789"))], files: ["f": bytes("012"), "g": bytes("0")]),
    ]

    /// Options of other protocols'.
    private static let idleCases: [Parity] = [
        Parity("other protocols' flags", """
        -sS --ssl --ssl-reqd --ftp-pasv --ftp-create-dirs --ftp-skip-pasv-ip --ftp-pret --ftp-ssl-ccc --ftp-ssl-control --disable-epsv --disable-eprt -l -a --list-only --append \
        --compressed-ssh --sasl-ir --mail-rcpt-allowfails --tftp-no-options {0}/a
        """),
        Parity("other protocols' values", """
        -sS --ftp-port - --ftp-method nocwd --ftp-ssl-ccc-mode active --ftp-account x --ftp-alternative-to-user x --sasl-authzid x --login-options x --mail-from x --mail-rcpt x \
        --mail-auth x --tftp-blksize 512 --upload-flags seen --pubkey x --hostpubmd5 0123456789abcdef0123456789abcdef --hostpubsha256 x -P - -Q x -t TTYPE=x --quote y {0}/a
        """),
        Parity("other protocols' letters, joined", "-sSlaP- -QNOOP -tTTYPE=x {0}/a"), Parity("other protocols', off", "-sS --no-ssl --no-list-only --no-append --no-disable-epsv {0}/a"),
        Parity("other protocols', in a file", "-sS -K k {0}/a", files: ["k": bytes("ssl-reqd\nftp-account = x\nquote: \"A B\"\n-l\nmail-from=a@b.test\n")]),
        Parity("other protocols', no value", "-sS {0}/a --ftp-account"),
    ]

    /// Slips that curl warns of.
    private static let slipCases: [Parity] = [
        Parity("a dash from a page, before a letter", "--no-progress-meter -A –x {0}/a"), Parity("a quote from a page", "--no-progress-meter -d “x” {0}/a"),
        Parity("a quote from a page, a header", "--no-progress-meter -H “X:b” {0}/a"), Parity("a quote from a page, a secret", "--no-progress-meter -u “a:b” {0}/a"),
        Parity("a quote from a page, a secret by name", "--no-progress-meter --oauth2-bearer “a {0}/a"), Parity("a quote from a page, -s", "-s -d “x” {0}/a"),
        Parity("a quote from a page, before -s", "-d “x” -s {0}/a"), Parity("a quote from a page, in a file", "--no-progress-meter -K k {0}/a", files: ["k": bytes("user-agent = “x\n")]),
        Parity("a quote from a page, another's option", "--no-progress-meter --ftp-account “x {0}/a"), Parity("an ellipsis", "--no-progress-meter -A … {0}/a"), Parity("a euro sign", "--no-progress-meter -A € {0}/a"),
        Parity("a URL in quotes from a page", "--no-progress-meter “http://{0}/a”"), Parity("a URL in quotes from a page, --url", "--no-progress-meter --url “http://{0}/a”"),
        Parity("-H without a colon, not silent", "--no-progress-meter -H novalue {0}/a"), Parity("-H without a colon, -s", "-sS -H novalue {0}/a"), Parity("-H of nothing", "--no-progress-meter -H x; {0}/a"),
        Parity("--proxy-header without a colon", "--no-progress-meter --proxy-header novalue {0}/a"), Parity("-H @FILE without a colon", "--no-progress-meter -H @h {0}/a", files: ["h": bytes("novalue\n")]),
        Parity("-o like a flag", "--no-progress-meter -o -x {0}/a"), Parity("-o like a long flag", "--no-progress-meter --output --silent {0}/a"), Parity("-oX joined like a flag", "--no-progress-meter -o-x {0}/a"),
        Parity("-T like a flag", "--no-progress-meter -T -x {0}/a", files: ["-x": bytes("text")]), Parity("-K like a flag", "--no-progress-meter -K -x {0}/a", files: ["-x": bytes("user-agent = y\n")]),
        Parity("-d like a flag", "--no-progress-meter -d -x {0}/a"), Parity("-c like a flag", "--no-progress-meter -c -x {0}/a"), Parity("-D like a flag", "--no-progress-meter -D -x {0}/a"),
    ]
}
