import BytesTestSupport
import Foundation
import SwurlCommand
import Testing

@Suite struct ArgumentsTests {
    @Test(arguments: [
        (["-sSXPUT", "u"], ["-s", "-S", "-X", "PUT", "--url", "u"]),
        (["-X=PUT"], ["-X", "=PUT"]),
        (["-sSda"], ["-s", "-S", "-d", "a"]),
        (["-d", "-x", "-dfoo"], ["-d", "-x", "-d", "foo"]),
        (["a", "--url", "b", "-L", "c"], ["--url", "a", "--url", "b", "-L", "--url", "c"]),
        (["--data", "--json", "-i"], ["--data", "--json", "-i"]),
        (["--", "-x"], ["--url", "-x"]),
        (["-"], ["--url", "-"]),
        (["-so-", "u"], ["-s", "-o", "-", "--url", "u"]),
        (["-H", "", "u"], ["-H", "", "--url", "u"]),
        // `--` as a value, which would end the options for the parser.
        (["-d", "--", "u"], ["-d=--", "--url", "u"]),
        (["--data", "--", "u"], ["--data=--", "--url", "u"]),
        // Of a flag and its `--no-` form the last counts; what's the default isn't said.
        (["-sSf", "--silent", "--no-silent"], ["-S", "-f"]),
        (["--no-silent", "-s"], ["-s"]),
        (["-o", "-s", "--no-silent"], ["-o", "-s"]),
        (["-i", "--include", "--no-show-headers"], []),
        (["--include", "--no-include", "--include"], ["--show-headers"]),
        (["--output=x", "--expand-output", "y"], ["--output", "x", "--output", "y"]),
        (["--socks5", "a", "-x", "b"], ["--proxy", "\0socks5\0a", "-x", "b"]),
        (["--no-keepalive", "--no-alpn", "--keepalive"], ["--no-alpn"]),
        (["--clobber", "--no-clobber"], ["--no-clobber"]),
        (["--no-clobber", "--clobber"], ["--clobber"]),
        // Of the versions the last counts.
        (["-0", "--http1.1", "-s", "--http2"], ["-s", "--http2"]),
        (["--http1.1", "-0"], ["-0"]),
        (["--tlsv1.3", "--http3", "--tlsv1.2"], ["--http3", "--tlsv1.2"]),
    ])
    func spelledForTheParser(_ given: [String], _ expected: [String]) throws { #expect(try Arguments.normalized(given) == expected) }

    @Test func remoteNamesKeepTheirPlace() throws {
        let line = try Arguments.normalized(["-sLO", "-ox", "--remote-name"])
        #expect(line.count == 8 && line[2...] == ["--output", line[3], "-o", "x", "--output", line[3]] && line[3].utf8.first == 0)
    }

    @Test func operations() throws {
        #expect(try Arguments.operations(["-s", "a", "--next", "-I", "b", "-S:", "c", "-#", "--no-silent"])
            == [["-S", "-#", "--url", "a"], ["-S", "-#", "-I", "--url", "b"], ["-S", "-#", "--url", "c"]])
    }

    @Test func listsApartFromTheParser() throws {
        let lists = try Arguments.lists(Arguments.normalized(["-sTa", "u", "-o", "--url", "-H", "-o", "-d", "--", "--url", "--", "-o", "--", "-T", "--", "-L", "-O"]))
        #expect(lists.urls == ["u", "--"] && lists.uploads == ["a", "--"] && lists.options == ["-s", "-H", "-o", "-d=--", "-L"])
        #expect(lists.outputs.dropLast() == ["--url", "--"] && lists.outputs.last?.utf8.first == 0)
    }

    @Test(arguments: [["--next"], ["a", "-:", "-:", "b"], ["--no-output"], ["--no-bogus"], ["--bogus"], ["-d"], ["--data"], ["-X", ""], ["--output", ""], ["-sSo"]])
    func unreadable(_ given: [String]) { #expect(throws: ArgumentFailure.self) { _ = try Arguments.normalized(given) } }

    /// How much is shown: as curl settles it, whichever order it's said in.
    static let verbosities: [(String, [String])] = [
        ("-v", ["--verbose"]), ("-vv", ["--verbose", "--trace-ids", "--trace-time"]), ("-vvv", ["--trace-ids", "--trace-time", "--trace-ascii", "%"]), ("-v -v", ["--verbose"]),
        ("--trace-time --trace-ids -v", ["--verbose"]), ("-v --trace-time", ["--verbose", "--trace-time"]), ("--trace-config ids,time -v", ["--trace-ids", "--trace-time", "--verbose"]),
        ("--trace-config all,-time", ["--trace-ids"]), ("--trace-config tcp,+IDS", ["--trace-ids"]), ("-vv --no-trace-ids", ["--verbose", "--trace-time"]), ("-vvv --no-verbose", []),
        ("-vv -v", ["--verbose"]), ("-2B --no-npn --egd-file x", []),
    ]

    @Test(arguments: verbosities) func verbosity(_ given: String, _ expected: [String]) throws { #expect(try Arguments.normalized(["-s"] + given.split(separator: " ").map(String.init)) == ["-s"] + expected) }

    @Test func versionAndCompletions() throws {
        let program = try #require(ParityPrograms.swurl), version = try Program.run(program, ["--version"])
        #expect(version.exitCode == 0 && version.output.hasPrefix("swurl \(SwurlVersion.version) (\(SwurlVersion.build)) "))
        #expect(try Program.run(program, ["-V"]).output == version.output)
        for (shell, start) in [("bash", "#!/bin/bash"), ("zsh", "#compdef swurl"), ("fish", "function __swurl")] {
            let script = try Program.run(program, ["--generate-completion-script", shell])
            #expect(script.exitCode == 0 && script.output.hasPrefix(start) && script.output.contains("cacert"))
        }
        #expect(try Program.run(program, ["--generate-completion-script", "tcsh"]).exitCode == 2)
    }

    /// The normalizer's tables are the parser's own options: one missing from them would take its value for a URL, or have no
    /// `--no-` form.
    @Test func everyOptionIsKnown() throws {
        let dump = try #require(try JSONSerialization.jsonObject(with: Data(SwurlTool.optionsDescription.utf8)) as? [String: Any])
        let command = try #require(dump["command"] as? [String: Any]), arguments = try #require(command["arguments"] as? [[String: Any]])
        func names(of kind: String, _ spelling: String) -> Set<String> {
            Set(arguments.filter { $0["kind"] as? String == kind }.flatMap { $0["names"] as? [[String: String]] ?? [] }
                .filter { ($0["kind"] == "short") == (spelling == "short") }.compactMap { $0["name"] })
        }
        func words(_ table: StaticString) -> [Substring] { table.description.split(separator: " ") }
        #expect(names(of: "option", "short") == Set(Arguments.valueLetters.description.map(String.init)))
        #expect(names(of: "option", "long") == Set(words(Arguments.valueNames).map(String.init)))

        // Flags, each with its letter: those with a `--no-` form, those declared by it, the versions, and the few with neither.
        var known: Set = ["no-clobber"], letters = Set<String>()
        for word in words(Arguments.otherNames) + words(Arguments.flagNames) + words(Arguments.versionNames) + words(Arguments.oldestTLSNames) {
            let parts = word.split(separator: ":")
            known.insert(String(parts[0]))
            if parts.count > 1 || word.contains("::") { letters.insert(parts.count > 1 ? String(parts[1]) : ":") }
        }
        known.formUnion(words(Arguments.flagNamesOnByDefault).map { "no-\($0)" })
        // (Written as other options before the parser sees them.)
        known.subtract(["include", "buffer"])
        #expect(names(of: "flag", "long") == known)
        #expect(names(of: "flag", "short") == letters)
    }
}
