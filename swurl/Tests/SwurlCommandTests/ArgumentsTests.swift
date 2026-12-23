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
        (["--no-keepalive", "--no-alpn", "--keepalive"], ["--no-alpn"]),
        (["--clobber", "--no-clobber"], ["--no-clobber"]),
        (["--no-clobber", "--clobber"], ["--clobber"]),
        (["--no-output", "--no-bogus"], ["--no-output", "--no-bogus"]),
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

    @Test(arguments: [["-d"], ["--data"], ["-X", ""], ["--output", ""], ["-sSo"]])
    func missingValues(_ given: [String]) { #expect(throws: ArgumentFailure.self) { _ = try Arguments.normalized(given) } }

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
        var known: Set = ["no-clobber", "remote-name", "show-version", "ipv4", "ipv6", "no-buffer", "disable", "version", "help"]
        var letters: Set = ["O", "V", "4", "6", "N", "q", "h"]
        for word in words(Arguments.flagNames) + words(Arguments.versionNames) + words(Arguments.oldestTLSNames) {
            let parts = word.split(separator: ":")
            known.insert(String(parts[0]))
            if parts.count > 1 { letters.insert(String(parts[1])) }
        }
        known.formUnion(words(Arguments.flagNamesOnByDefault).map { "no-\($0)" })
        #expect(names(of: "flag", "long") == known)
        #expect(names(of: "flag", "short") == letters)
    }
}
