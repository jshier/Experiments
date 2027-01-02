extension Parity {
    /// `options`, a shell's words, after the other arguments: `\377` and the like are bytes, which no `String` here could say.
    private static func raw(_ name: String, _ options: String, _ command: String = "-sS http://{0}/") -> Parity {
        // (`%b`: with its escapes.)
        Parity("raw bytes, " + name, command, shell: #"b() { printf %b "$1"; }; set -- "$@" \#(options); "$@""#)
    }

    private static let odd: [UInt8] = bytes("a=") + [0xFF, 0xC3, 0x28, 0xF4, 0x8F, 0xBE, 0x80, 0xED, 0xA0, 0x80, 0xE2, 0x82]

    /// Arguments that aren't UTF-8, those that almost are, and the characters that stand for such bytes inside (`CommandLineText`).
    static let rawBytes: [Parity] = [
        raw("-d", #"-d "$(b 'x=\0377')""#),
        raw("all kinds", #"-d "$(b '\0377\0303\0050\0300\0257\0355\0240\0200\0364\0217\0276\0200\0364\0217\0277\0277\0364\0220\0200\0200\0342\0202')" -d "$(b '\0342\0202\0254\0303\0251')""#),
        raw("--data-raw", #"--data-raw "$(b '@\0377')""#),
        raw("joined", #""$(b '-dx\0377')" "$(b '--data=y\0377')""#),
        raw("--data-urlencode", #"--data-urlencode "$(b 'n\0377=v\0377')""#),
        raw("--json", #"--json "$(b '"\0377"')""#),
        raw("-H", #"-H "$(b 'X: \0377')""#),
        raw("-A and -e", #"-A "$(b 'a\0377')" -e "$(b 'e\0377')""#),
        raw("-u", #"-u "$(b '\0351:\0377')""#),
        raw("--oauth2-bearer", #"--oauth2-bearer "$(b 't\0377')""#),
        raw("-b", #"-b "$(b 'c=\0377')""#),
        raw("-F", #"-F "$(b 'n\0377=v\0377')" --form-string "$(b 'm=\0377')""#),
        raw("--url-query", #"--url-query "$(b 'q=\0377')""#),
        raw("-X", #"-X "$(b 'M\0377')""#),
        raw("a path", #""$(b 'http://{0}/p\0377?q\0377')""#, "-sS"),
        raw("a user in a URL", #""$(b 'http://u\0351:p@{0}/')""#, "-sS"),
        raw("a host", #""$(b 'http://h\0377/')""#, "-sS"),
        raw("--request-target", #"--request-target "$(b '/t\0377')""#),
        raw("-w", #"-w "$(b 'w\0377')""#),
        raw("-o", #"-o "$(b 'o\0377')""#),
        raw("-T", #"-T "$(b 't\0377')""#),
        raw("-d @", #"-d "$(b '@f\0377')""#),
        raw("--resolve", #"--resolve "$(b 'h\0377:80:127.0.0.1')""#),
        raw("an option there isn't", #""$(b '--n\0377')""#),
        raw("a letter there isn't", #""$(b '-\0377')""#),
        raw("-m", #"-m "$(b '1\0377')""#),
        raw("--expand-data of a variable", #"--variable "$(b 'v=\0377')" --expand-data "$(b '{{v}}\0376')""#),
        Parity("raw bytes, --expand-data of a file", "-sS --variable v@f --expand-data {{v}} http://{0}/", files: ["f": odd]),
        Parity("raw bytes, --expand-data of the environment", "-sS --variable %ODD --expand-data {{ODD:url}}{{ODD}} http://{0}/", shell: #"ODD="$(printf 'e\377')" "$@""#),
        Parity("raw bytes, a proxy's password in the environment", "-sS http://a.test/", shell: #"http_proxy="$(printf 'http://u\351:p\377@{0}')" "$@""#),
        Parity("raw bytes, -K", "-sS -K k http://{0}/", files: ["k": bytes("data = \"") + odd + bytes("\"\nheader=\"X: ") + [0xFF] + bytes("\"\nuser-agent=") + [0xFE] + bytes("\n")]),
    ]
}
