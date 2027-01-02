import ArgumentParser
import Darwin

/// `--help`: curl's short page, a category's options (`--help tls`), one option's (`--help -d`), or all of them (`--help all`).
///
/// An option's text is what the parser makes of its declaration; here is only which categories it's in. Made only when it's asked for.
package enum Help {
    /// curl's categories but those of other protocols, and each one's options by their names, as curl has them there.
    package static var categories: [(name: StaticString, title: StaticString, options: StaticString)] {
        [
            ("auth", "Authentication methods", """
            anyauth aws-sigv4 basic delegation digest location-trusted negotiate netrc netrc-file netrc-optional oauth2-bearer pass proxy-anyauth proxy-basic \
            proxy-negotiate proxy-pass proxy-tlsv1 proxy-user service-name socks5-basic user
            """),
            ("connection", "Manage connections", """
            connect-timeout connect-to continue-at happy-eyeballs-timeout-ms interface ip-tos ipv4 ipv6 keepalive-cnt keepalive-time limit-rate local-port \
            max-filesize max-time no-keepalive parallel parallel-immediate parallel-max parallel-max-host proto proto-default proto-redir rate request resolve \
            speed-limit speed-time no-tcp-nodelay unix-socket
            """),
            ("curl", "The command line tool itself", """
            config disable disallow-username-in-url fail-early globoff help next parallel parallel-immediate parallel-max parallel-max-host path-as-is proto \
            proto-default proto-redir retry retry-all-errors retry-connrefused retry-delay retry-max-time show-error skip-existing url variable version
            """),
            ("deprecated", "Legacy", "egd-file false-start krb metalink npn ntlm-wb random-file sslv2 sslv3"),
            ("dns", "Names and resolving", "connect-to doh-cert-status doh-insecure doh-url ipv4 ipv6 resolve"),
            ("global", "Global options", """
            fail-early parallel parallel-immediate parallel-max parallel-max-host progress-bar rate show-error stderr no-styled-output trace trace-ascii \
            trace-config trace-ids trace-time verbose
            """),
            ("http", "HTTP and HTTPS protocol", """
            alt-svc anyauth aws-sigv4 basic compressed cookie cookie-jar data data-binary data-raw data-urlencode digest dump-header etag-compare etag-save \
            expect100-timeout fail fail-with-body follow form form-escape form-string get haproxy-clientip haproxy-protocol head header hsts http0.9 http1.0 \
            http1.1 http2 http2-prior-knowledge http3 http3-only ignore-content-length json junk-session-cookies location location-trusted max-filesize \
            max-redirs negotiate no-alpn oauth2-bearer post301 post302 post303 proxy-header proxy-http2 range raw referer remote-header-name request-target show-headers \
            time-cond tr-encoding unix-socket url-query user-agent
            """),
            ("output", "File system output", """
            clobber create-dirs create-file-mode fail-with-body no-buffer no-clobber out-null output output-dir remote-header-name remote-name remote-name-all \
            remote-time remove-on-error show-headers skip-existing xattr
            """),
            ("post", "HTTP POST specific", "data data-binary data-raw data-urlencode form form-escape form-string json post301 post302 post303 url-query"),
            ("proxy", "Options for proxies", """
            anyauth digest haproxy-clientip haproxy-protocol noproxy preproxy proxy proxy-anyauth proxy-basic proxy-ca-native proxy-cacert proxy-capath \
            proxy-cert proxy-cert-type proxy-ciphers proxy-crlfile proxy-digest proxy-header proxy-http2 proxy-insecure proxy-key proxy-key-type proxy-negotiate \
            proxy-pass proxy-pinnedpubkey proxy-service-name proxy-tls13-ciphers proxy-tlsv1 proxy-user proxy1.0 proxytunnel socks4 socks4a socks5 socks5-basic socks5-hostname \
            suppress-connect-headers
            """),
            ("timeout", "Timeouts and delays", "connect-timeout expect100-timeout happy-eyeballs-timeout-ms keepalive-time max-time retry-delay retry-max-time speed-time"),
            ("tls", "TLS/SSL related", """
            ca-native cacert capath cert cert-status cert-type ciphers crlfile curves doh-cert-status doh-insecure insecure key key-type no-alpn no-sessionid \
            pass pinnedpubkey proxy-ca-native proxy-cacert proxy-capath proxy-cert proxy-cert-type proxy-ciphers proxy-crlfile proxy-insecure proxy-key \
            proxy-key-type proxy-pass proxy-pinnedpubkey proxy-service-name proxy-tls13-ciphers proxy-tlsv1 sigalgs tls-earlydata tls-max tls13-ciphers tlsv1 tlsv1.1 tlsv1.2 \
            tlsv1.3
            """),
            ("upload", "Upload, sending data", "data data-binary data-raw data-urlencode form form-escape form-string json upload-file url-query"),
            ("verbose", "Tracing, logging etc", """
            no-progress-meter progress-bar show-headers silent stderr no-styled-output trace trace-ascii trace-config trace-ids trace-time verbose write-out
            """),
        ]
    }

    /// What the short page has, in curl's order.
    private static var important: StaticString {
        "data fail head header help output remote-name show-headers silent upload-file user user-agent verbose version"
    }

    /// The options that are settled before the parser, which has no text for them.
    private static var settled: [(label: String, text: String)] {
        [
            ("-h, --help <subject>", "Help about an option, a category of them, or (with all) every one."),
            ("--trace-config <list>", "What -v and --trace have in front: ids, time, or all, with commas between them, and - before one for none."),
            ("--socks4 <host[:port]>", "A SOCKS4 proxy: as -x socks4://."),
            ("--socks4a <host[:port]>", "A SOCKS4 proxy that looks names up: as -x socks4a://."),
            ("--socks5 <host[:port]>", "A SOCKS5 proxy: as -x socks5://."),
            ("--socks5-hostname <host[:port]>", "A SOCKS5 proxy that looks names up: as -x socks5h://."),
            ("--proxy1.0 <host[:port]>", "As -x, asking in HTTP/1.0 for a tunnel."),
        ]
    }

    /// An option's names, without dashes, and its lines.
    private struct Entry {
        var names: [Substring]
        var text: String
    }

    /// Where the parser's pages have an option's text.
    private static let column = 26

    /// What's printed, and whether it's a mistake.
    package static func text(about subject: String, columns: Int) -> (text: String, isMistake: Bool) {
        // (Narrower, an option's text would have no room beside its name.)
        let columns = max(columns, 50), subjectBytes = subject.utf8
        if subject.isEmpty { return (shortPage(columns), false) }
        if subject == "all" { return (wholePage(columns), false) }
        if subject == "category" { return (titles, false) }
        if subjectBytes.first == UInt8(ascii: "-") {
            let name = subject.drop { $0 == "-" }
            // (A letter has one dash, a name two.)
            guard !name.isEmpty, subjectBytes.count - name.utf8.count == (name.utf8.count == 1 ? 1 : 2), let text = text(ofOption: name, columns) else {
                return ("Incorrect option name to show help for, see swurl -h\n", true)
            }
            return (text, false)
        }
        let name = subject.lowercased()
        guard let category = categories.first(where: { $0.name.description == name }) else {
            return ("Unknown category provided, here is a list of all categories:\n\n\(titles)", false)
        }
        return ("\(category.name): \(category.title)\n\(select(category.options, from: entries(columns), columns))", false)
    }

    private static var titles: String {
        categories.map { " \($0.name)".padded(to: 13) + "\($0.title)\n" }.joined()
    }

    private static func shortPage(_ columns: Int) -> String {
        """
        Usage: swurl [options...] <url>
        \(select(important, from: entries(columns), columns))
        This is not the full help: options are in categories. "--help category" says what
        they're about, "--help CATEGORY" shows the options of one, which are:
        \(wrapped(categories.map(\.name.description).joined(separator: ", ") + ".", columns, indent: 0))
        "--help all" lists every option, "--help -o" (or "--help --output") shows one.

        """
    }

    /// The parser's page, with the options it doesn't know at the end.
    private static func wholePage(_ columns: Int) -> String {
        let page = Swurl.helpMessage(columns: columns).split(separator: "\n", omittingEmptySubsequences: false)
        // (Its own line for help says less.)
        let own = page.firstIndex { $0.hasPrefix("  -h, --help") } ?? page.endIndex
        return page[..<own].joined(separator: "\n") + "\n" + settled.map { rendered($0.label, $0.text, columns) }.joined()
    }

    /// Every option's text, in the order of the parser's page, then those it doesn't know.
    private static func entries(_ columns: Int) -> [Entry] {
        var entries: [Entry] = []
        func add(_ line: Substring) {
            // `  -d, --data, --data-ascii <data>`: what comes before its text, or all of a longer one.
            let names = line.dropFirst(2).split(separator: " ").prefix { $0.hasPrefix("-") }
            entries.append(Entry(names: names.map { $0.drop { $0 == "-" }.prefix { $0 != "," } }, text: "\(line)\n"))
        }
        for line in Swurl.helpMessage(columns: columns).split(separator: "\n") {
            if line.hasPrefix("  -") { add(line) } else if line.hasPrefix("    "), !entries.isEmpty { entries[entries.count - 1].text += "\(line)\n" }
        }
        entries.removeAll { $0.names.contains("help") }
        for option in settled {
            let text = rendered(option.label, option.text, columns)
            add(text.prefix { $0 != "\n" })
            entries[entries.count - 1].text = text
        }
        return entries
    }

    /// Those of `options` in their order, each once.
    private static func select(_ options: StaticString, from entries: [Entry], _ columns: Int) -> String {
        options.description.split(separator: " ").map { name in
            entries.first { $0.names.contains(name) }?.text ?? rendered("--\(name)", idle(name), columns)
        }.joined()
    }

    /// An option by its name or letter, its `--no-` form too.
    private static func text(ofOption name: Substring, _ columns: Int) -> String? {
        let entries = entries(columns)
        let other = name.hasPrefix("no-") ? name.dropFirst(3) : Substring("no-\(name)")
        if let entry = entries.first(where: { $0.names.contains(name) }) ?? entries.first(where: { $0.names.contains(other) }) { return entry.text }
        if name == "include" || name == "no-include" { return text(ofOption: "show-headers", columns) }
        guard Arguments.doesNothing(name) else { return nil }
        return rendered(name.utf8.count == 1 ? "-\(name)" : "--\(name)", idle(name), columns)
    }

    private static func idle(_ name: Substring) -> String {
        name.utf8.count > 1 && Arguments.isRetired(name.utf8) ? "Taken, with a warning, and does nothing, in curl either." : "Taken, and does nothing for HTTP."
    }

    /// An option as the parser's page has one.
    private static func rendered(_ label: String, _ text: String, _ columns: Int) -> String {
        // (Without a letter it begins where the letters do, as there.)
        let text = wrapped(text, columns, indent: column), label = "  \(label)"
        return label.utf8.count < column ? label + text.dropFirst(label.utf8.count) + "\n" : "\(label)\n\(text)\n"
    }

    /// Lines of whole words, no longer than `columns`, each after so many blanks.
    private static func wrapped(_ text: String, _ columns: Int, indent: Int) -> String {
        let blanks = String(repeating: " ", count: indent)
        var lines: [String] = [], line = blanks
        for word in text.split(separator: " ") {
            if line.utf8.count > indent, line.utf8.count + 1 + word.utf8.count > columns {
                lines.append(line)
                line = blanks
            }
            line += line.utf8.count > indent ? " \(word)" : word
        }
        return (lines + [line]).joined(separator: "\n")
    }
}

private extension String {
    func padded(to count: Int) -> String { self + String(repeating: " ", count: Swift.max(0, count - utf8.count)) }
}

/// The terminal's width, as curl finds it: `$COLUMNS`, or what standard input's terminal says.
enum TerminalWidth {
    /// 79 where nothing says it.
    static var columns: Int { known ?? 79 }

    /// `nil` without a terminal or a variable. (Asked only when there's something to show: a warning, a bar, help.)
    static var known: Int? {
        // Unsafe: C's string for the variable, and a structure `ioctl` fills. Safe: the one is read at once, and nothing here changes the environment; the other is of its own.
        if let text = unsafe getenv("COLUMNS"), let count = unsafe Int(String(cString: text)), count > 20, count < 10000 { return count }
        var size = winsize()
        guard unsafe ioctl(STDIN_FILENO, TIOCGWINSZ, &size) == 0, size.ws_col > 0, size.ws_col < 10000 else { return nil }
        return Int(size.ws_col)
    }
}
