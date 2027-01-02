internal import Bytes
import Darwin

/// The command line as curl reads it, spelled so that the parser reads it the same way.
///
/// The parser takes a value joined to an option's letter only when the letter is the argument's first, and drops an `=` after it;
/// it reads what isn't an option after everything else, losing its place. curl has `-sSXPUT` as three options, `-X=PUT` as the
/// method `=PUT`, and pairs each URL with the `-o`, `-O`, and `-T` in its place. So letters are taken apart, and URLs written as
/// `--url`, here. `--no-` forms are settled here too: declared to the parser, they'd slow every launch (`Swurl`).
package enum Arguments {
    /// The letters that take a value.
    package static var valueLetters: StaticString { "XHdTAeubcrCoDwmxUFzYyKE" }
    /// The names that do.
    package static var valueNames: StaticString {
        """
         url request header data data-ascii data-raw data-binary data-urlencode json url-query form form-string upload-file user-agent \
        referer user oauth2-bearer cookie cookie-jar hsts alt-svc range continue-at request-target expect100-timeout max-redirs output output-dir \
        dump-header write-out max-filesize stderr max-time connect-timeout resolve connect-to unix-socket keepalive-time \
        happy-eyeballs-timeout-ms proxy proxy-user noproxy cacert tls-max retry retry-delay retry-max-time parallel-max parallel-max-host \
        time-cond etag-compare etag-save limit-rate speed-limit speed-time rate config variable netrc-file preproxy proxy-header capath crlfile pinnedpubkey \
        interface local-port keepalive-cnt ip-tos haproxy-clientip doh-url proto proto-redir proto-default create-file-mode aws-sigv4 delegation service-name proxy-service-name \
        cert key pass cert-type key-type ciphers tls13-ciphers curves sigalgs trace trace-ascii \
        proxy-cacert proxy-capath proxy-crlfile proxy-pinnedpubkey proxy-cert proxy-cert-type proxy-key proxy-key-type proxy-pass proxy-ciphers proxy-tls13-ciphers
        """
    }

    /// The flags with a `--no-` form, each with its letter if it has one.
    package static var flagNames: StaticString {
        """
         form-escape get:G head:I junk-session-cookies:j compressed tr-encoding path-as-is globoff:g location:L location-trusted post301 post302 post303 \
        remote-name-all remote-header-name:J create-dirs clobber skip-existing remove-on-error remote-time:R show-headers:i fail:f \
        fail-with-body fail-early raw http0.9 ignore-content-length silent:s show-error:S progress-bar:# verbose:v insecure:k retry-connrefused \
        retry-all-errors parallel:Z parallel-immediate netrc:n netrc-optional basic digest negotiate proxy-basic proxy-digest proxy-negotiate proxy-anyauth \
        proxytunnel:p suppress-connect-headers ca-native cert-status doh-cert-status follow disallow-username-in-url xattr trace-time trace-ids proxy-http2 proxy-insecure proxy-ca-native haproxy-protocol socks5-basic doh-insecure tls-earlydata
        """
    }

    /// Those with a value that are settled here, the parser never seeing them.
    package static var settledValueNames: StaticString { "trace-config egd-file random-file krb" }

    /// Other names of `--proxy`, each saying what the proxy speaks.
    package static var proxyNames: StaticString {
        """
        socks4 socks4a socks5 socks5-hostname proxy1.0
        """
    }

    /// Those that are on unless told otherwise, which the parser knows by their `--no-` form.
    package static var flagNamesOnByDefault: StaticString { "styled-output progress-meter keepalive alpn tcp-nodelay sessionid buffer" }
    /// The rest: with no `--no-` form here, or read before the parser.
    package static var otherNames: StaticString { "remote-name:O out-null include version:V ipv4:4 ipv6:6 no-buffer:N disable:q anyauth proxy-tlsv1 help:h next::" }
    /// Those curl still takes, though they do nothing any more, and says so; and those that do nothing for what swurl speaks (other TLS libraries', other
    /// protocols', TLS 1.0's), which a file of options written for several servers may have.
    package static var retiredNames: StaticString { "sslv2:2 sslv3:3 false-start npn metalink ntlm-wb egd-file random-file krb" }
    package static var idleNames: StaticString {
        """
        ssl-no-revoke ssl-revoke-best-effort ssl-auto-client-cert proxy-ssl-auto-client-cert ssl-allow-beast proxy-ssl-allow-beast use-ascii:B \
        ssl ssl-reqd ftp-pasv ftp-create-dirs ftp-skip-pasv-ip ftp-pret ftp-ssl-ccc ftp-ssl-control disable-epsv disable-eprt list-only:l append:a \
        compressed-ssh sasl-ir mail-rcpt-allowfails tftp-no-options
        """
    }

    /// Those among them with a value, and the letters that some have.
    package static var idleValueNames: StaticString {
        """
        ftp-port ftp-method ftp-ssl-ccc-mode ftp-account ftp-alternative-to-user quote telnet-option sasl-authzid login-options mail-from mail-rcpt mail-auth \
        tftp-blksize upload-flags pubkey hostpubmd5 hostpubsha256 knownhosts
        """
    }

    package static var idleValueLetters: StaticString { "PQt" }

    /// The options whose value is a file's name: one like an option is likely a slip.
    private static var fileNames: StaticString {
        """
        cacert capath cert:E config:K crlfile dump-header:D etag-compare etag-save key netrc-file output:o proxy-cacert proxy-capath proxy-cert proxy-crlfile \
        proxy-key stderr trace trace-ascii unix-socket upload-file:T
        """
    }

    /// The options for the whole command, whichever `--next` they come after: curl's globals.
    package static var globalNames: StaticString {
        "silent:s show-error:S verbose:v progress-bar:# progress-meter styled-output fail-early stderr rate parallel:Z parallel-immediate parallel-max parallel-max-host trace trace-ascii trace-time trace-ids"
    }

    /// The flags for HTTP's version, of which only the last one given counts.
    package static var versionNames: StaticString { "http1.0:0 http1.1 http2 http2-prior-knowledge http3 http3-only" }
    /// The same for TLS's oldest version.
    package static var oldestTLSNames: StaticString { "tlsv1:1 tlsv1.0 tlsv1.1 tlsv1.2 tlsv1.3" }

    /// Whether an option's letter takes a value. (Bytes against one literal, here and below: this runs at every launch, where a
    /// `Set` of names, made first, or a string's characters cost more than all the rest of it.)
    fileprivate static func takesValue(letter: UInt8) -> Bool {
        valueLetters.withUTF8Buffer { unsafe $0.contains(letter) } || isIdleValue(letter: letter)
    }

    fileprivate static func isIdleValue(letter: UInt8) -> Bool { idleValueLetters.withUTF8Buffer { unsafe $0.contains(letter) } }

    /// What reads an option's value, by the option's name: `nil` for none, it takes no value.
    fileprivate enum ValueReader { case command, nobody }

    fileprivate static func valueReader(of name: Substring.UTF8View) -> ValueReader? {
        if find(name, in: valueNames) ?? find(name, in: proxyNames) ?? find(name, in: settledValueNames) != nil { return .command }
        return find(name, in: idleValueNames) == nil ? nil : .nobody
    }

    fileprivate static func takesValue(name: Substring.UTF8View) -> Bool { valueReader(of: name) != nil }

    /// Finds `name` in a table of names, each between spaces: its letter there, or 0 if it has none; `nil` if it isn't there.
    fileprivate static func find(_ name: Substring.UTF8View, in table: StaticString) -> UInt8? {
        table.withUTF8Buffer { names in
            var start = 0
            while start < names.count {
                var end = start, rest = name.makeIterator(), isSame = true
                while end < names.count, unsafe names[end] != 0x20, unsafe names[end] != UInt8(ascii: ":") {
                    if unsafe rest.next() != names[end] { isSame = false }
                    end += 1
                }
                let hasLetter = unsafe end + 1 < names.count && names[end] == UInt8(ascii: ":")
                if isSame, end > start, rest.next() == nil { return unsafe hasLetter ? names[end + 1] : 0 }
                start = hasLetter ? end + 3 : end + 1
            }
            return nil
        }
    }

    /// Reads a flag's `--no-` form, or a flag that has one: of all of them the last counts, so it takes back the ones before it.
    ///
    /// - Returns: Whether that's all there is to it, the parser needing to know nothing.
    fileprivate static func settle(_ name: Substring.UTF8View, _ output: inout [String]) -> Bool {
        if name.starts(with: "no-".utf8) {
            let flag = name.dropFirst(3)
            guard let letter = find(flag, in: flagNames) else { return false }
            remove("--\(Substring(flag))", letter, from: &output)
            // (One setting with two ways to be on, both of which either turns off.)
            if flag.elementsEqual("fail".utf8) { remove("--fail-with-body", 0, from: &output) }
            if flag.elementsEqual("fail-with-body".utf8) { remove("--fail", UInt8(ascii: "f"), from: &output) }
            // Neither form is the default: each is a flag to the parser.
            return !flag.elementsEqual("clobber".utf8)
        }
        if find(name, in: flagNamesOnByDefault) != nil {
            remove("--no-\(Substring(name))", 0, from: &output)
            return true
        }
        if find(name, in: versionNames) != nil { removeAll(versionNames, from: &output) }
        if find(name, in: oldestTLSNames) != nil { removeAll(oldestTLSNames, from: &output) }
        if name.elementsEqual("clobber".utf8) { remove("--no-clobber", 0, from: &output) }
        if name.elementsEqual("fail".utf8) { remove("--fail-with-body", 0, from: &output) }
        if name.elementsEqual("fail-with-body".utf8) { remove("--fail", UInt8(ascii: "f"), from: &output) }
        if name.elementsEqual("follow".utf8) { remove("--location", UInt8(ascii: "L"), from: &output) }
        if name.elementsEqual("location".utf8) || name.elementsEqual("location-trusted".utf8) { remove("--follow", 0, from: &output) }
        return false
    }

    /// Removes every flag in `table`.
    fileprivate static func removeAll(_ table: StaticString, from output: inout [String]) {
        for name in table.description.split(separator: " ") {
            let parts = name.split(separator: ":")
            remove("--\(parts[0])", parts.count > 1 ? parts[1].utf8.first! : 0, from: &output)
        }
    }

    /// Removes a flag, by its name and its letter (0 for none), but not the values that look like it.
    fileprivate static func remove(_ name: String, _ letter: UInt8, from output: inout [String]) {
        var index = 0
        while index < output.count {
            let argument = output[index].utf8, isLetter = argument.count == 2
            if output[index] == name || isLetter && argument.last == letter {
                output.remove(at: index)
                continue
            }
            let takesValue = isLetter ? takesValue(letter: argument.last!) : takesValue(name: argument.dropFirst(2))
            index += takesValue ? 2 : 1
        }
    }

    /// What `-O` is written as: an `-o` whose value no command line can hold.
    static let remoteName = "\u{0}remote-name"
    /// The same for `--out-null`.
    static let nothing = "\u{0}out-null"

    /// What a URL from a file of them (`--url @FILE`) begins with: it's taken as it is, without globs, and its output is named as by `-O` unless an `-o` is left
    /// for it.
    static let listed = "\u{0}"

    /// The options whose values are secrets, each with its letter if it has one: curl's, all that's asked about them.
    private static var secretNames: StaticString { "user:u proxy-user:U oauth2-bearer cert:E pass proxy-cert proxy-pass" }

    /// Whether an option, `-u` or `--user`, has a secret for its value.
    fileprivate static func isSecret(_ option: String) -> Bool {
        let bytes = option.utf8
        return bytes.count == 2 ? has(bytes.last!, in: secretNames) : find(bytes.dropFirst(2), in: secretNames) != nil
    }

    /// A secret's option by its name: `-u` is `--user`.
    fileprivate static func longName(ofSecret option: String) -> String {
        guard option.utf8.count == 2 else { return option }
        let name = secretNames.description.split(separator: " ").first { $0.utf8.count > 2 && $0.utf8.last == option.utf8.last && $0.utf8.dropLast().last == UInt8(ascii: ":") }
        return name.map { "--\($0.dropLast(2))" } ?? option
    }

    /// Whether the value of an option, `-o` or `--output`, is a file's name.
    fileprivate static func isFileName(_ option: String) -> Bool {
        let bytes = option.utf8
        return bytes.count == 2 ? has(bytes.last!, in: fileNames) : find(bytes.dropFirst(2), in: fileNames) != nil
    }

    /// Overwrites the secrets on the process's own command line, which any user can list (`ps`), as curl does. Called once they've been read.
    static func hideSecrets() {
        // Unsafe: the C arguments, written over in place. Safe: each is a C string of the process's own, only bytes before its
        // end are touched, and nothing reads them any more (Swift's copies were made when the program started parsing).
        let count = Int(CommandLine.argc), arguments = unsafe CommandLine.unsafeArgv
        func hide(_ index: Int, from start: Int) {
            guard index < count, var byte = unsafe arguments[index] else { return }
            unsafe byte += start
            while unsafe byte.pointee != 0 {
                unsafe byte.pointee = CChar(UInt8(ascii: "*"))
                unsafe byte += 1
            }
        }
        var index = 1
        while index < count, let argument = unsafe arguments[index] {
            defer { index += 1 }
            let length = unsafe strlen(argument)
            guard length > 1, unsafe argument[0] == 0x2D else { continue }
            if unsafe argument[1] == 0x2D {
                if length == 2 { return }
                let text = unsafe String(cString: argument + 2)
                var name = text[...].utf8, start = 2
                if name.starts(with: "expand-".utf8) { name = name.dropFirst(7); start += 7 }
                let equals = name.firstIndex(of: UInt8(ascii: "="))
                if let equals { name = name[..<equals] }
                guard takesValue(name: name) else { continue }
                if equals == nil { index += 1 }
                guard find(name, in: secretNames) != nil else { continue }
                if equals == nil { hide(index, from: 0) } else { hide(index, from: start + name.count + 1) }
                continue
            }
            for offset in 1..<length {
                let letter = unsafe UInt8(bitPattern: argument[offset])
                guard takesValue(letter: letter) else { continue }
                let isSecret = has(letter, in: secretNames), isJoined = offset + 1 < length
                if isSecret { hide(isJoined ? index : index + 1, from: isJoined ? offset + 1 : 0) }
                if !isJoined { index += 1 }
                break
            }
        }
    }

    /// - Throws: The option whose value is missing, or empty where it can't be; what's wrong with a file of options.
    package static func normalized(_ arguments: some Collection<String>) throws(ArgumentFailure) -> [String] { try operations(arguments)[0] }

    /// The same for each part of a command line that `--next` divides.
    ///
    /// - Parameter hideSecrets: Called if any of the arguments was a secret, and before a file is read, which can take any time.
    package static func operations(_ arguments: some Collection<String>, hideSecrets: @escaping () -> Void = {}) throws(ArgumentFailure) -> [[String]] {
        var reader = ArgumentReader()
        reader.willReadFile = hideSecrets
        reader.output.reserveCapacity(arguments.count + 8)
        var iterator = arguments.makeIterator(), takesOptions = true, next = iterator.next()
        while let argument = next {
            next = iterator.next()
            guard !argument.isEmpty else { throw ArgumentFailure("", "blank argument where content is expected") }
            guard takesOptions, argument.utf8.first == UInt8(ascii: "-") else {
                reader.warnOfSlip(argument, in: nil)
                try reader.addURL(argument, said: argument)
                continue
            }
            if argument == "--" {
                takesOptions = false
                continue
            }
            if try reader.read(argument, value: next) { next = iterator.next() }
        }
        if reader.hasSecrets { hideSecrets() }
        return reader.operations
    }

    /// The options a command line may have thousands of, taken out of what the parser reads.
    package struct Lists: Sendable, Equatable {
        package var urls: [String] = [], outputs: [String] = [], uploads: [String] = []
        /// The rest, for the parser.
        package var options: [String] = []
    }

    /// Takes the URLs, `-o`s, and `-T`s out of an operation. (For every value of an option that repeats, the parser copies the set of the places of those before
    /// it: 2,000 URLs in a file of options took 8 G instructions, nearly all of them there.)
    package static func lists(_ operation: [String]) -> Lists {
        var lists = Lists(), index = 0
        lists.options.reserveCapacity(min(operation.count, 64))
        while index < operation.count {
            let option = operation[index]
            let hasValue = option.utf8.count == 2 ? takesValue(letter: option.utf8.last!) : takesValue(name: option.utf8.dropFirst(2))
            // (`--` is a value only joined to its option: `append(_:to:)`.)
            switch option {
            case "--url": lists.urls.append(operation[index + 1])
            case "--url=--": lists.urls.append("--")
            case "-o", "--output": lists.outputs.append(operation[index + 1])
            case "-o=--", "--output=--": lists.outputs.append("--")
            case "-T", "--upload-file": lists.uploads.append(operation[index + 1])
            case "-T=--", "--upload-file=--": lists.uploads.append("--")
            default:
                lists.options.append(option)
                if hasValue { lists.options.append(operation[index + 1]) }
            }
            index += hasValue ? 2 : 1
        }
        return lists
    }

    /// Whether there's an option of this name, its `--no-` form included.
    fileprivate static func isKnown(_ name: Substring.UTF8View) -> Bool { isFlag(name) || takesValue(name: name) }

    /// The same of those without a value.
    fileprivate static func isFlag(_ name: Substring.UTF8View) -> Bool {
        // (Likelier tables first: this runs for each of them at every launch.)
        if find(name, in: flagNames) ?? find(name, in: otherNames) ?? find(name, in: versionNames)
            ?? find(name, in: oldestTLSNames) ?? find(name, in: flagNamesOnByDefault) != nil || isIgnored(name) { return true }
        guard name.starts(with: "no-".utf8) else { return false }
        return name.elementsEqual("no-include".utf8) || find(name.dropFirst(3), in: flagNames) ?? find(name.dropFirst(3), in: flagNamesOnByDefault) != nil
    }

    fileprivate static func isKnown(letter: UInt8) -> Bool {
        takesValue(letter: letter) || has(letter, in: flagNames) || has(letter, in: otherNames) || has(letter, in: versionNames) || has(letter, in: oldestTLSNames)
            || isIgnored(letter: letter)
    }

    fileprivate static func isIgnored(_ name: Substring.UTF8View) -> Bool {
        let name = name.starts(with: "no-".utf8) ? name.dropFirst(3) : name
        return find(name, in: retiredNames) ?? find(name, in: idleNames) != nil
    }

    fileprivate static func isIgnored(letter: UInt8) -> Bool { has(letter, in: retiredNames) || has(letter, in: idleNames) }
    static func isRetired(_ name: Substring.UTF8View) -> Bool { find(name.starts(with: "no-".utf8) ? name.dropFirst(3) : name, in: retiredNames) != nil }

    /// Whether an option that's taken, by its name or its letter, does nothing.
    static func doesNothing(_ name: Substring) -> Bool {
        name.utf8.count == 1 ? isIgnored(letter: name.utf8.first!) || isIdleValue(letter: name.utf8.first!) : isIgnored(name.utf8) || find(name.utf8, in: idleValueNames) != nil
    }

    fileprivate static func isGlobal(letter: UInt8) -> Bool { has(letter, in: globalNames) }
    fileprivate static func isGlobal(_ name: Substring.UTF8View) -> Bool {
        find(name.starts(with: "no-".utf8) ? name.dropFirst(3) : name, in: globalNames) != nil
    }

    private static func has(_ letter: UInt8, in table: StaticString) -> Bool {
        table.withUTF8Buffer { names in
            // Safe: every index is under the count.
            (1..<names.count).contains { unsafe names[$0] == letter && names[$0 - 1] == UInt8(ascii: ":") }
        }
    }

    /// Adds an option's value after its name. `--` alone would end the options for the parser, wherever it is: that one is joined.
    fileprivate static func append(_ value: String, to output: inout [String]) {
        guard value == "--", let option = output.last else { return output.append(value) }
        output[output.count - 1] = "\(option)=--"
    }

    fileprivate static func check(_ option: String, _ name: Substring.UTF8View, _ value: String) throws(ArgumentFailure) {
        guard value.isEmpty else { return }
        switch String(Substring(name)) {
        case "cacert", "capath", "pinnedpubkey", "interface", "proto-default", "X", "request", "url", "o", "output", "D", "dump-header", "unix-socket", "etag-compare", "etag-save", "E", "cert", "key", "proxy-cacert", "proxy-capath", "proxy-pinnedpubkey", "proxy-cert", "proxy-key", "haproxy-clientip", "ciphers", "tls13-ciphers", "curves", "sigalgs", "proxy-ciphers", "proxy-tls13-ciphers", "trace", "trace-ascii":
            throw ArgumentFailure(option, "blank argument where content is expected")
        default: break
        }
    }
}

/// An option that can't be read, and curl's words for why.
package struct ArgumentFailure: Error, Sendable {
    package var option: String
    package var reason: String
    /// It's no failure: help was asked for, about this, or nothing in particular if it's empty. (Whatever follows isn't read.)
    package var helpSubject: String?
    /// The exit code: curl's for a file that can't be read is its own.
    package var code: Int32 { reason == "error encountered when reading a file" ? 26 : 2 }

    package init(_ option: String, _ reason: String) {
        self.option = option
        self.reason = reason
    }

    static func help(_ subject: String?) -> Self {
        var help = Self("--help", "")
        help.helpSubject = subject ?? ""
        return help
    }
}

/// Reads options one at a time, in order: from the command line, and from the files `-K` names.
private struct ArgumentReader {
    /// The operation being read, without the options for all of them.
    var output: [String] = []
    private var finished: [[String]] = [], globals: [String] = []
    private var variables = Variables()
    /// Whether `--trace-config` was given.
    private var isTraceConfigured = false
    var willReadFile: () -> Void = {}
    /// Whether a value was a secret.
    private(set) var hasSecrets = false
    /// How many files deep options may name files of options (curl's).
    private static let maximumDepth = 5

    /// Every operation, each with the options for all.
    var operations: [[String]] { (finished + [output]).map { globals.isEmpty ? $0 : globals + $0 } }

    /// What's said while options are read, which those before decide: `-s`, `-v`.
    private var messages: Messages {
        var isVerbose = false, isSilent = false, showsErrors = false, index = 0
        while index < globals.count {
            switch globals[index] {
            case "-s", "--silent": isSilent = true
            case "-v", "--verbose": isVerbose = true
            case "--trace", "--trace-ascii":
                isVerbose = true
                index += 1
            case "-S", "--show-error": showsErrors = true
            case let option: if takesValue(option) { index += 1 }
            }
            index += 1
        }
        return Messages(isSilent: isSilent, showsErrors: showsErrors, isVerbose: isVerbose)
    }

    private func takesValue(_ option: String) -> Bool {
        let bytes = option.utf8
        return bytes.count == 2 ? Arguments.takesValue(letter: bytes.last!) : Arguments.takesValue(name: bytes.dropFirst(2))
    }

    /// Reads one argument, an option.
    ///
    /// - Parameters:
    ///   - value: What follows it, which may be its value.
    ///   - depth: How many files deep it is.
    /// - Returns: Whether the value was used.
    mutating func read(_ argument: String, value: String?, depth: Int = 0) throws(ArgumentFailure) -> Bool {
        let bytes = argument.utf8
        // In a file, a name needs no dashes.
        guard bytes.first != UInt8(ascii: "-") || bytes.dropFirst().first == UInt8(ascii: "-") else {
            return try readLetters(argument, value: value, depth: depth)
        }
        var name = bytes.first == UInt8(ascii: "-") ? bytes.dropFirst(2) : bytes[...], value = value, isSeparate = true
        let expands = name.starts(with: "expand-".utf8)
        if expands { name = name.dropFirst(7) }
        if let equals = name.firstIndex(of: UInt8(ascii: "=")) {
            value = String(name[name.index(after: equals)...])
            name = name[..<equals]
            isSeparate = false
        }
        guard let valueReader = Arguments.valueReader(of: name) else {
            if name.elementsEqual("help".utf8), !expands { throw .help(value) }
            if expands, value != nil { throw ArgumentFailure(argument, Arguments.isKnown(name) ? "variable expansion failure" : "is unknown") }
            if name.starts(with: "no-".utf8), !Arguments.isKnown(name), Arguments.isKnown(name.dropFirst(3)) {
                throw ArgumentFailure(argument, "the given option cannot be reversed with a --no- prefix")
            }
            guard Arguments.isFlag(name) else { throw ArgumentFailure(argument, "is unknown") }
            if name.elementsEqual("next".utf8) { try startOperation(argument, depth: depth) } else { readFlag(name) }
            return false
        }
        guard var value else { throw ArgumentFailure(argument, "requires parameter") }
        if expands {
            do { value = try variables.expanding(value, messages) } catch { throw ArgumentFailure(argument, "variable expansion failure") }
        }
        let option = "--\(Substring(name))"
        warnOfSlip(value, in: option)
        if valueReader == .command { try readValue(value, of: option, said: argument, depth: depth) }
        return isSeparate
    }

    /// `--next`.
    private mutating func startOperation(_ argument: String, depth: Int) throws(ArgumentFailure) {
        guard output.contains("--url") else {
            // (curl lets a file begin with one.)
            if depth > 0 { return }
            messages.problem("missing URL before --next")
            throw ArgumentFailure(argument, "is badly used here")
        }
        finished.append(output)
        output = []
    }

    private mutating func readFlag(_ name: Substring.UTF8View) {
        if name.elementsEqual("remote-name".utf8) {
            output.append("--output")
            output.append(Arguments.remoteName)
        } else if name.elementsEqual("out-null".utf8) {
            output.append("--output")
            output.append(Arguments.nothing)
        } else if name.elementsEqual("include".utf8) {
            // The parser knows an option by one name.
            output.append("--show-headers")
        } else if name.elementsEqual("no-include".utf8) {
            Arguments.remove("--show-headers", UInt8(ascii: "i"), from: &output)
        } else if Arguments.isIgnored(name) {
            warnOfRetired(name)
        } else if name.elementsEqual("verbose".utf8) {
            beVerbose(1)
        } else if name.elementsEqual("no-verbose".utf8) {
            configureTrace("-all")
            replaceTrace(with: nil)
        } else if Arguments.isGlobal(name) {
            if !Arguments.settle(name, &globals) { globals.append("--\(Substring(name))") }
        } else if !Arguments.settle(name, &output) {
            output.append("--\(Substring(name))")
        }
    }

    /// Letters, the last of which may have its value right after it.
    private mutating func readLetters(_ argument: String, value: String?, depth: Int) throws(ArgumentFailure) -> Bool {
        var rest = argument.utf8.dropFirst(), verbosity = 0
        if rest.isEmpty { throw ArgumentFailure(argument, "is unknown") }
        while let byte = rest.popFirst() {
            if byte == UInt8(ascii: "O") {
                output.append("--output")
                output.append(Arguments.remoteName)
                continue
            }
            if byte == UInt8(ascii: "0") { Arguments.removeAll(Arguments.versionNames, from: &output) }
            if byte == UInt8(ascii: "1") { Arguments.removeAll(Arguments.oldestTLSNames, from: &output) }
            if byte == UInt8(ascii: "L") { Arguments.remove("--follow", 0, from: &output) }
            if byte == UInt8(ascii: "f") { Arguments.remove("--fail-with-body", 0, from: &output) }
            // (A letter beyond ASCII is several bytes, none of them an option's.)
            let option = String(decoding: [UInt8(ascii: "-"), byte], as: UTF8.self)
            guard Arguments.takesValue(letter: byte) else {
                guard Arguments.isKnown(letter: byte) else { throw ArgumentFailure(argument, "is unknown") }
                if byte == UInt8(ascii: ":") {
                    try startOperation(argument, depth: depth)
                } else if byte == UInt8(ascii: "h") {
                    throw .help(rest.isEmpty ? value : nil)
                } else if Arguments.isIgnored(letter: byte) {
                    if byte == UInt8(ascii: "2") || byte == UInt8(ascii: "3") { warnOfRetired(byte == UInt8(ascii: "2") ? "sslv2" : "sslv3") }
                } else if byte == UInt8(ascii: "v") {
                    verbosity += 1
                    beVerbose(verbosity)
                } else if Arguments.isGlobal(letter: byte) {
                    globals.append(option)
                } else {
                    output.append(option)
                }
                continue
            }
            guard let value = rest.isEmpty ? value : String(Substring(rest)) else { throw ArgumentFailure(argument, "requires parameter") }
            warnOfSlip(value, in: option)
            if !Arguments.isIdleValue(letter: byte) { try readValue(value, of: option, said: argument, depth: depth) }
            return rest.isEmpty
        }
        return false
    }

    /// Warns, as curl does, of a value that begins with a dash or a quote that came from a typeset page, and of a file's name that looks like an option.
    ///
    /// - Parameter option: `nil` for a URL by itself.
    func warnOfSlip(_ value: String, in option: String?) {
        switch value.utf8.first {
        case UInt8(ascii: "-"):
            guard value.utf8.count > 1, let option, Arguments.isFileName(option) else { return }
            messages.warning("The filename argument '\(value)' looks like a flag.")
        case 0xE2:
            // U+2000 to U+203F: dashes, quotes, blanks.
            guard value.utf8.dropFirst().first == 0x80 else { return }
            // (A secret isn't shown.)
            let name = option.flatMap { Arguments.isSecret($0) ? Arguments.longName(ofSecret: $0) : nil }
            messages.warning("The argument \(name.map { "to \($0)" } ?? "'\(value)'") starts with a Unicode character. Maybe ASCII was intended?")
        default: return
        }
    }

    /// Adds a URL, or for `@FILE` those in a file, one on a line: but empty lines and comments, and without the blanks around one.
    mutating func addURL(_ value: String, said argument: String) throws(ArgumentFailure) {
        guard value.utf8.first == UInt8(ascii: "@") else {
            output.append("--url")
            return Arguments.append(value, to: &output)
        }
        willReadFile()
        guard let text = text(of: Array(value.commandLineBytes.dropFirst())) else { throw ArgumentFailure(argument, "error encountered when reading a file") }
        for line in text.split(separator: 0x0A) {
            let line = line.drop(while: \.isASCIIWhitespace)
            guard let first = line.first, first != UInt8(ascii: "#"), let end = line.lastIndex(where: { !$0.isASCIIWhitespace }) else { continue }
            output.append("--url")
            output.append(Arguments.listed + CommandLineText.string(line[...end]))
        }
    }

    /// A file's bytes, `-` being standard input. (A folder is a file with nothing in it, to curl.)
    private func text(of path: [UInt8]) -> [UInt8]? { contents(of: path) ?? (!path.contains(0) && errno == EISDIR ? [] : nil) }

    private func warnOfRetired(_ name: some StringProtocol) { warnOfRetired(Substring(name).utf8) }
    private func warnOfRetired(_ name: Substring.UTF8View) {
        guard Arguments.isRetired(name) else { return }
        messages.warning("--\(Substring(name.starts(with: "no-".utf8) ? name.dropFirst(3) : name)) is deprecated and has no function anymore")
    }

    /// `-v`, `-vv`, `-vvv` (in one argument): the exchange; whose each line is, and when; the bodies as well. The first takes back what was asked for
    /// before, unless `--trace-config` did.
    private mutating func beVerbose(_ level: Int) {
        switch level {
        case 1:
            if !isTraceConfigured { configureTrace("-all") }
            replaceTrace(with: "--verbose")
        case 2: configureTrace("ids,time")
        case 3:
            globals.removeAll { $0 == "--verbose" }
            globals += ["--trace-ascii", "%"]
        default: break
        }
    }

    /// `--trace-config`: names between commas, each with a `-` in front to turn it off. (What curl tells of its own insides has no like here.)
    private mutating func configureTrace(_ list: String) {
        for item in list.split(separator: ",") {
            let isOn = item.first != "-", name = item.drop { $0 == "-" || $0 == "+" }.lowercased()
            for (option, others) in [("--trace-ids", "ids"), ("--trace-time", "time")] where name == others || name == "all" {
                Arguments.remove(option, 0, from: &globals)
                if isOn { globals.append(option) }
            }
        }
    }

    /// `-v`, `--trace`, and `--trace-ascii` say how one thing is shown: the last one counts.
    private mutating func replaceTrace(with option: String?) {
        for earlier in ["--verbose", "--trace", "--trace-ascii"] {
            guard let index = globals.firstIndex(of: earlier) else { continue }
            if let option, option != earlier { messages.warning(option == "--verbose" ? "-v, --verbose overrides an earlier trace option" : "\(option) overrides an earlier trace/verbose option") }
            globals.removeSubrange(index...(earlier == "--verbose" ? index : index + 1))
        }
        if let option { globals.append(option) }
    }

    private mutating func readValue(_ value: String, of option: String, said argument: String, depth: Int) throws(ArgumentFailure) {
        if !hasSecrets, Arguments.isSecret(option) { hasSecrets = true }
        switch option {
        case "-K", "--config":
            guard depth < Self.maximumDepth else {
                messages.problem("Max config file recursion level reached (\(Self.maximumDepth))")
                throw ArgumentFailure(argument, "is badly used here")
            }
            do { try readFile(value, depth: depth + 1) } catch {
                if error.helpSubject != nil { throw error }
                throw ArgumentFailure(argument, error.reason == "is unknown" ? "found an unknown config option" : error.reason)
            }
        case "--url":
            try Arguments.check(argument, option.utf8.dropFirst(2), value)
            try addURL(value, said: argument)
        case "--variable":
            willReadFile()
            if let reason = variables.set(value, messages) { throw ArgumentFailure(argument, reason) }
        case "--socks4", "--socks4a", "--socks5", "--socks5-hostname", "--proxy1.0":
            guard !value.isEmpty else { throw ArgumentFailure(argument, "blank argument where content is expected") }
            // One option to the parser, of which the last counts; no command line can hold the value it's given.
            output.append("--proxy")
            output.append("\u{0}\(option.dropFirst(2))\u{0}\(value)")
        case "--trace", "--trace-ascii":
            try Arguments.check(argument, option.utf8.dropFirst(2), value)
            replaceTrace(with: option)
            Arguments.append(value, to: &globals)
        case "--egd-file", "--random-file", "--krb": warnOfRetired(option.dropFirst(2))
        case "--trace-config":
            isTraceConfigured = true
            configureTrace(value)
        case "--stderr", "--rate", "--parallel-max", "--parallel-max-host":
            globals.append(option)
            Arguments.append(value, to: &globals)
        default:
            output.append(option)
            try Arguments.check(argument, option.utf8.count == 2 ? option.utf8.dropFirst() : option.utf8.dropFirst(2), value)
            Arguments.append(value, to: &output)
        }
    }

    /// The options in a file, each on a line of its own.
    private mutating func readFile(_ path: String, depth: Int) throws(ArgumentFailure) {
        let isStandardInput = path == "-", name = isStandardInput ? "<stdin>" : path
        willReadFile()
        guard let text = text(of: path.commandLineBytes) else {
            messages.problem("cannot read config from '\(name)'")
            throw ArgumentFailure(path, "error encountered when reading a file")
        }
        for line in ConfigFile.lines(of: text) {
            let place = "\(name):\(line.number)"
            if line.startsWithSingleQuote {
                messages.warning("\(place) Option '\(line.option)' uses argument with leading single quote. It is probably a mistake. Consider double quotes.")
            }
            if line.hasMore {
                messages.warning("\(place) Option '\(line.option)' uses argument with unquoted whitespace. This may cause side-effects. Consider double quotes.")
            }
            do throws(ArgumentFailure) {
                let isUsed = try read(line.option, value: line.value, depth: depth)
                if !isUsed, let value = line.value, !value.isEmpty { throw ArgumentFailure(line.option, "had unsupported trailing garbage") }
            } catch {
                if error.helpSubject != nil { throw error }
                messages.problem("\(place) config file option '\(line.option)' \(error.reason)")
                if error.code == 26 { messages.problem("cannot read config from '\(name)'") }
                throw error
            }
        }
    }
}
