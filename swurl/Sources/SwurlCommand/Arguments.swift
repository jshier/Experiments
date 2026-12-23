import Darwin

/// The command line as curl reads it, spelled so that the parser reads it the same way.
///
/// The parser takes a value joined to an option's letter only when the letter is the argument's first, and drops an `=` after it;
/// it reads what isn't an option after everything else, losing its place. curl has `-sSXPUT` as three options, `-X=PUT` as the
/// method `=PUT`, and pairs each URL with the `-o`, `-O`, and `-T` in its place. So letters are taken apart, and URLs written as
/// `--url`, here. `--no-` forms are settled here too: declared to the parser, they'd slow every launch (`Swurl`).
package enum Arguments {
    /// The letters that take a value.
    package static var valueLetters: StaticString { "XHdTAeubcrCoDwmxUF" }
    /// The names that do.
    package static var valueNames: StaticString {
        """
         url request header data data-ascii data-raw data-binary data-urlencode json url-query form form-string upload-file user-agent \
        referer user oauth2-bearer cookie cookie-jar range continue-at request-target expect100-timeout max-redirs output output-dir \
        dump-header write-out max-filesize stderr max-time connect-timeout resolve connect-to unix-socket keepalive-time \
        happy-eyeballs-timeout-ms proxy proxy-user noproxy cacert tls-max retry retry-delay retry-max-time 
        """
    }

    /// The flags with a `--no-` form, each with its letter if it has one.
    package static var flagNames: StaticString {
        """
         form-escape get:G head:I junk-session-cookies:j compressed path-as-is globoff:g location:L location-trusted post301 post302 post303 \
        remote-name-all remote-header-name:J create-dirs clobber skip-existing remove-on-error remote-time:R show-headers:i fail:f \
        fail-with-body fail-early raw ignore-content-length silent:s show-error:S progress-bar:# verbose:v insecure:k retry-connrefused \
        retry-all-errors
        """
    }

    /// Those that are on unless told otherwise, which the parser knows by their `--no-` form.
    package static var flagNamesOnByDefault: StaticString { "basic styled-output progress-meter keepalive alpn tcp-nodelay" }
    /// The flags for HTTP's version, of which only the last one given counts.
    package static var versionNames: StaticString { "http1.0:0 http1.1 http2 http2-prior-knowledge http3 http3-only" }
    /// The same for TLS's oldest version.
    package static var oldestTLSNames: StaticString { "tlsv1.2 tlsv1.3" }

    /// Whether an option's letter takes a value. (Bytes against one literal, here and below: this runs at every launch, where a
    /// `Set` of names, made first, or a string's characters cost more than all the rest of it.)
    private static func takesValue(letter: UInt8) -> Bool {
        valueLetters.withUTF8Buffer { unsafe $0.contains(letter) }
    }

    private static func takesValue(name: Substring.UTF8View) -> Bool { find(name, in: valueNames) != nil }

    /// Finds `name` in a table of names, each between spaces: its letter there, or 0 if it has none; `nil` if it isn't there.
    private static func find(_ name: Substring.UTF8View, in table: StaticString) -> UInt8? {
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
    private static func settle(_ name: Substring.UTF8View, _ output: inout [String]) -> Bool {
        if name.starts(with: "no-".utf8) {
            let flag = name.dropFirst(3)
            guard let letter = find(flag, in: flagNames) else { return false }
            remove("--\(Substring(flag))", letter, from: &output)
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
        return false
    }

    /// Removes every flag in `table`.
    private static func removeAll(_ table: StaticString, from output: inout [String]) {
        for name in table.description.split(separator: " ") {
            let parts = name.split(separator: ":")
            remove("--\(parts[0])", parts.count > 1 ? parts[1].utf8.first! : 0, from: &output)
        }
    }

    /// Removes a flag, by its name and its letter (0 for none), but not the values that look like it.
    private static func remove(_ name: String, _ letter: UInt8, from output: inout [String]) {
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

    /// Overwrites the secrets on the process's own command line, which any user can list (`ps`), as curl does: the values of `-u`,
    /// `-U`, `--oauth2-bearer`, and the like. Called once they've been read.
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
                let name = unsafe String(cString: argument + 2)
                guard takesValue(name: name[...].utf8) else { continue }
                index += 1
                if name == "user" || name == "proxy-user" || name == "oauth2-bearer" { hide(index, from: 0) }
                continue
            }
            for offset in 1..<length {
                let letter = unsafe UInt8(bitPattern: argument[offset])
                guard takesValue(letter: letter) else { continue }
                let isSecret = letter == UInt8(ascii: "u") || letter == UInt8(ascii: "U"), isJoined = offset + 1 < length
                if isSecret { hide(isJoined ? index : index + 1, from: isJoined ? offset + 1 : 0) }
                if !isJoined { index += 1 }
                break
            }
        }
    }

    /// - Throws: The option whose value is missing, or empty where it can't be.
    package static func normalized(_ arguments: some Collection<String>) throws(ArgumentFailure) -> [String] {
        var output: [String] = []
        output.reserveCapacity(arguments.count + 8)
        var iterator = arguments.makeIterator(), takesOptions = true
        while let argument = iterator.next() {
            let bytes = argument.utf8
            guard !argument.isEmpty else { throw ArgumentFailure("", "blank argument where content is expected") }
            guard takesOptions, bytes.first == UInt8(ascii: "-"), bytes.count > 1 else {
                output.append("--url")
                output.append(argument)
                continue
            }
            if argument == "--" {
                takesOptions = false
                continue
            }
            if bytes.dropFirst().first == UInt8(ascii: "-") {
                let name = bytes.dropFirst(2)
                if name.elementsEqual("remote-name".utf8) {
                    output.append("--output")
                    output.append(remoteName)
                    continue
                }
                // The parser knows an option by one name.
                if name.elementsEqual("include".utf8) || name.elementsEqual("no-include".utf8) {
                    let isOn = name.first == UInt8(ascii: "i")
                    if isOn { output.append("--show-headers") } else { remove("--show-headers", UInt8(ascii: "i"), from: &output) }
                    continue
                }
                if settle(name, &output) { continue }
                output.append(argument)
                guard takesValue(name: name) else { continue }
                guard let value = iterator.next() else { throw ArgumentFailure(argument, "requires parameter") }
                try check(argument, name, value)
                append(value, to: &output)
                continue
            }
            // Letters, the last of which may have its value right after it.
            var rest = bytes.dropFirst()
            while let byte = rest.popFirst() {
                if byte == UInt8(ascii: "O") {
                    output.append("--output")
                    output.append(remoteName)
                    continue
                }
                if byte == UInt8(ascii: "0") { removeAll(versionNames, from: &output) }
                // (A letter beyond ASCII is several bytes, none of them an option's.)
                let option = String(decoding: [UInt8(ascii: "-"), byte], as: UTF8.self)
                output.append(option)
                guard takesValue(letter: byte) else { continue }
                if rest.isEmpty {
                    guard let value = iterator.next() else { throw ArgumentFailure(option, "requires parameter") }
                    try check(option, option.utf8.dropFirst(), value)
                    append(value, to: &output)
                } else {
                    append(String(Substring(rest)), to: &output)
                    break
                }
            }
        }
        return output
    }

    /// Adds an option's value after its name. `--` alone would end the options for the parser, wherever it is: that one is joined.
    private static func append(_ value: String, to output: inout [String]) {
        guard value == "--", let option = output.last else { return output.append(value) }
        output[output.count - 1] = "\(option)=--"
    }

    private static func check(_ option: String, _ name: Substring.UTF8View, _ value: String) throws(ArgumentFailure) {
        guard value.isEmpty else { return }
        switch String(Substring(name)) {
        case "cacert", "X", "request", "url", "o", "output", "T", "upload-file", "D", "dump-header", "unix-socket":
            throw ArgumentFailure(option, "blank argument where content is expected")
        default: break
        }
    }
}

/// An option that can't be read, and curl's words for why.
package struct ArgumentFailure: Error, Sendable {
    package var option: String
    package var reason: String

    package init(_ option: String, _ reason: String) {
        self.option = option
        self.reason = reason
    }
}
