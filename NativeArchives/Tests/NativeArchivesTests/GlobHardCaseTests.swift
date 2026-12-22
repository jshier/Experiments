import BytesTestSupport
import Foundation
import NativeArchives
import Testing

/// ``GlobSet``'s hard cases, each against ``SelectorReference/Glob`` (and the documented answer where one is stated):
/// many `*` in a component, `?` and classes on multi-byte UTF-8 (one scalar, not one byte), `]` first in a class, `!` and
/// `^`, ranges, escapes in and out of classes, empty components, non-ASCII members, a trailing `\`, an unclosed `[`, `/`
/// in a class, `**`; and patterns that would backtrack exponentially in a naive matcher, under a time limit.
struct GlobHardCaseTests {
    /// Each pattern against each name, by `Glob`, a one-glob `GlobSet`, and the reference.
    static func check(_ patterns: [String], _ names: [String], sourceLocation: SourceLocation = #_sourceLocation) {
        check(patterns.map { Array($0.utf8) }, names.map { Array($0.utf8) }, sourceLocation: sourceLocation)
    }

    static func check(_ patterns: [[UInt8]], _ names: [[UInt8]], sourceLocation: SourceLocation = #_sourceLocation) {
        var mismatches: [String] = []
        for pattern in patterns {
            let glob = Glob(pattern)
            let set = GlobSet([pattern])
            let reference = SelectorReference.Glob(pattern)
            for name in names {
                let expected = reference.matches(name)
                let actual = glob.matches(name.span.bytes)
                let inSet = set.firstMatch(name.span.bytes) == 0
                if actual != expected || inSet != expected {
                    mismatches.append("\(SelectorDifferentialTests.describe(pattern)) on \(SelectorDifferentialTests.describe(name)): expected \(expected), got \(actual), set \(inSet)")
                }
            }
        }
        #expect(mismatches.isEmpty, "\(mismatches.prefix(10).joined(separator: "\n"))", sourceLocation: sourceLocation)
    }

    /// Whether `pattern` matches `name` by the real matcher.
    static func matches(_ pattern: String, _ name: String) -> Bool {
        Glob(Array(pattern.utf8)).matches(Array(name.utf8).span.bytes)
    }

    @Test func manyStarsInOneComponent() {
        Self.check(
            ["*a*a*a*", "a*a*a", "*a*b*a*", "**a", "a**", "*?*?*", "***", "*a*", "a*", "*a", "*.*.*", "*\\**", "*[ab]*[ab]*b"],
            ["", "a", "aa", "aaa", "aaaa", "aba", "abab", "baaab", "a.b.c", "a.b", "*", "a*b", "x/a", "a/a/a", "bbb", "ab*ab"]
        )
    }

    /// `?` matches one scalar, not one byte (Glob.swift's header): `é` (2 bytes), `日` (3), `😀` (4) are one `?` each,
    /// an NFD `é` (two scalars) is two. A byte that doesn't start a whole scalar is one `?`.
    @Test func questionMarkIsOneScalar() {
        #expect(Self.matches("?", "é"))
        #expect(!Self.matches("??", "é"))
        #expect(Self.matches("?", "😀") && Self.matches("a?b", "a日b"))
        #expect(!Self.matches("?", "e\u{301}") && Self.matches("??", "e\u{301}"))
        Self.check(["?", "??", "???", "????", "*?", "?*", "a?", "?a", "*?a", "a?*", "?/?", "[é]", "[!é]", "?[!a]"],
                   ["é", "e\u{301}", "日", "😀", "a", "aé", "éa", "a😀", "😀a", "é/é", "ab", "ée\u{301}"])
        let invalid: [[UInt8]] = [[0xFF], [0x80], [0xC3], [0xC3, 0xC3, 0xA9], [0xE2, 0x82], [0x61, 0xFF, 0x62], [0xF0, 0x9F, 0x98]]
        Self.check(["?", "??", "???", "*?", "?*", "a?b", "*[!a]", "[!a]*", "*\u{E9}"].map { Array($0.utf8) }, invalid)
    }

    /// `]` first is a member, `!` and `^` negate, `-` first or last is literal, ranges in both orders (a reversed one is
    /// empty), escapes inside classes, non-ASCII members and ranges.
    @Test func classes() {
        Self.check(
            ["[]]", "[]a]", "[!]]", "[^]]", "[!]a]", "[a-c]", "[c-a]", "[!a-c]", "[^a-c]", "[-a]", "[a-]", "[!-]", "[\\]]", "[\\-]",
             "[a\\-c]", "[\\!a]", "[!!]", "[^^]", "[a^]", "[é]", "[à-ü]", "[!à-ü]", "[日本]", "[😀-😂]", "[a-é]", "[\\é]", "x[]]y",
             "[[]", "[[a]", "[]-a]", "[--0]", "[\\a-\\c]", "[a-\\]]"],
            ["]", "a", "b", "c", "d", "-", "!", "^", "\\", "é", "e", "ü", "ö", "z", "日", "本", "😁", "😃", "x]y", "[", "0", ".", "/", "aa"]
        )
    }

    /// Escapes outside classes: `\*`, `\?`, `\[` are literal; an escaped ordinary character is itself; an escaped `/` still
    /// separates; a trailing `\` is a literal backslash.
    @Test func escapes() {
        #expect(Self.matches("\\*", "*") && !Self.matches("\\*", "a"))
        #expect(Self.matches("a\\", "a\\"))
        #expect(Self.matches("a\\/b", "a/b"))
        Self.check(
            ["\\*", "\\?", "\\[a]", "\\a", "a\\", "*\\", "\\\\", "\\\\*", "a\\/b", "a\\/*", "*\\*", "\\**", "[a]\\", "\\[!a]"],
            ["*", "?", "[a]", "a", "a\\", "\\", "x\\", "\\\\", "\\x", "a/b", "a/x", "x*", "**", "a\\b", "[!a]", "b"]
        )
    }

    /// Empty components (`a//b`) match empty name components; `*` matches an empty one; `**` takes them as components.
    @Test func emptyComponents() {
        Self.check(
            ["a//b", "a/*/b", "*//*", "a/**/b", "a//*", "**/b", "a/**", "a/**//", "*/", "a/*"],
            ["a//b", "a/b", "a/x/b", "a///b", "x//y", "a/", "//b", "a//", "a/x", "x/", "a"]
        )
    }

    /// An unclosed `[` is a literal `[` (the bytes after it read as a pattern again); a `/` in a class ends the members
    /// read (Darwin's `fnmatch` with `FNM_PATHNAME`), the class still ending at its `]`: a negated one matches nothing.
    @Test func unclosedAndSlashInClass() {
        #expect(Self.matches("[a", "[a") && !Self.matches("[a", "a"))
        #expect(Self.matches("[]", "[]"))
        Self.check(
            ["[a", "[", "[!", "[]", "[!]", "a[", "[a*", "[\\", "[a-", "[a\\]", "[*", "[?]", "[a/]", "[/a]", "[!a/]", "[a-/]", "x[a/b]y"],
            ["[a", "a", "[", "[!", "[]", "[!]", "a[", "[ab", "[\\", "[a-", "[a]", "[x", "?", "b", "x", "xay", "xby", "[a\\"]
        )
    }

    /// `**` as a whole component: zero or more components, a trailing one one or more; runs of them collapse; `**` inside
    /// a component is `*`.
    @Test func globstars() {
        Self.check(
            ["**", "**/a", "a/**", "a/**/b", "**/a/**", "**/**", "a/**/**/b", "a/**/**", "**/*.json", "a**/b", "**b/c", "*/**/*",
             "a/**/b/**/c", "**/a/b/**/c/**"],
            ["a", "b", "a/b", "a/x/b", "a/x/y/b", "x/a", "x/a/y", "a/b/c", "a/x/b/y/c", "c.json", "d/c.json", "ab/b", "xb/c",
             "a/a/b/b/c", "a/b/c/d", "x/a/b/y/c/z"]
        )
    }

    /// `*//` names `X//` (a trailing empty component), selected as `X/` once normalized; normalized twice (as a selector
    /// and again as a glob), it was `*` and selected every one-component name.
    @Test func selectorNormalizedOnce() {
        let selection = EntrySelection(["*//"])
        #expect(selection.matches(ArchivePath("x//")))
        #expect(!selection.matches(ArchivePath("x")))
        #expect(!EntrySelection(["a/*//"], scope: .subtrees).matches(ArchivePath("a/b")))
        // A selector's unescaped path and its NFC and NFD forms aren't normalized again either.
        let escaped = EntrySelection([#"!\*//"#], scope: .subtrees)
        #expect(escaped.match(ArchivePath("!*//"))?.isWholeName == true)
        #expect(escaped.match(ArchivePath("!*")) == nil)
        #expect(!EntrySelection([#"\./ab"#]).matches(ArchivePath("ab")))
        let accented = EntrySelection(["\u{E9}x//"])
        #expect(accented.matches(ArchivePath("\u{E9}x//")) && accented.matches(ArchivePath("e\u{301}x//")))
        #expect(!accented.matches(ArchivePath("\u{E9}x")) && !accented.matches(ArchivePath("e\u{301}x")))
    }

    /// Random patterns and names over a small alphabet (so they meet), every construct mixed, against the reference.
    @Test func generated() {
        var random = SplitMix64(seed: 0x6105)
        let atoms = ["a", "b", "é", "e\u{301}", "日", "*", "*", "?", "**", "/", "/", "[ab]", "[!a]", "[]a]", "[a-c]", "[à-ü]", "\\*",
                     "\\", "[", "]", "!", "-"]
        let letters = ["a", "b", "c", "é", "e\u{301}", "日", "/", "*", "[", "]", "\\", "-", "!"]
        var patterns: [String] = []
        var names: [String] = []
        for _ in 0..<300 {
            patterns.append((0..<Int.random(in: 1...7, using: &random)).map { _ in atoms.randomElement(using: &random)! }.joined())
        }
        for _ in 0..<200 {
            names.append((0..<Int.random(in: 1...9, using: &random)).map { _ in letters.randomElement(using: &random)! }.joined())
        }
        Self.check(patterns, names)
    }

    /// On ASCII, Glob.swift says it is Darwin's `fnmatch(3)` with `FNM_PATHNAME`, but for `**`, an unclosed `[`, and a
    /// trailing `\`: random ASCII patterns (classes, ranges, escapes, `/` in classes) and names against `fnmatch` itself.
    @Test(.enabled(if: Self.isDarwin, "the comparison is with Darwin's fnmatch")) func asciiAgainstFnmatch() {
        var random = SplitMix64(seed: 0xF1A7)
        let atoms = ["a", "b", "c", "-", "]", "!", "^", "*", "?", "/", "[", "\\", "[ab]", "[!a]", "[]a]", "[a-c]", "[^b]", "[a-]",
                     "[\\]]", "[a/b]", "[!/]", "\\*", "\\[", "\\a"]
        let letters = ["a", "b", "c", "-", "]", "!", "^", "*", "?", "/", "[", "\\", "d"]
        let names = (0..<300).map { _ in
            SelectorReference.normalized(Array((0..<Int.random(in: 1...8, using: &random)).map { _ in letters.randomElement(using: &random)! }.joined().utf8))
        }
        var mismatches: [String] = []
        var compared = 0
        for _ in 0..<600 {
            let pattern = SelectorReference.normalized(Array((0..<Int.random(in: 1...6, using: &random)).map { _ in atoms.randomElement(using: &random)! }.joined().utf8))
            guard !Self.outsideFnmatch(pattern) else { continue }
            compared += 1
            let glob = Glob(pattern, isNormalized: true)
            for name in names {
                let expected = Self.fnmatch(pattern, name)
                if glob.matches(name.span.bytes) != expected {
                    mismatches.append("\(SelectorDifferentialTests.describe(pattern)) on \(SelectorDifferentialTests.describe(name)): fnmatch \(expected)")
                }
            }
        }
        #expect(compared > 200)
        #expect(mismatches.isEmpty, "\(mismatches.count): \(mismatches.prefix(10).joined(separator: "\n"))")
    }

    /// Where Glob.swift departs from `fnmatch` by design: a `**` component, an unclosed `[`, a trailing `\`.
    static func outsideFnmatch(_ pattern: [UInt8]) -> Bool {
        let parts = SelectorReference.Glob(pattern, isNormalized: true).parts
        if parts.contains(.globstar) { return true }
        var index = 0
        while index < pattern.count {
            switch pattern[index] {
            case UInt8(ascii: "\\"):
                if index + 1 == pattern.count { return true }
                index += 2
            case UInt8(ascii: "["):
                guard let (_, next) = SelectorReference.Glob.bracket(pattern, after: index + 1) else { return true }
                // An escape inside a class: Darwin's `fnmatch` loses the members before an escaped `]` (`[ab\]c]` matches
                // only `c` and `]`) and matches `[a\]]` against `a]`; Glob reads it as BSD's `rangematch` does.
                if pattern[(index + 1)..<next].contains(UInt8(ascii: "\\")) { return true }
                index = next
            default: index += 1
            }
        }
        return false
    }

    static var isDarwin: Bool {
        #if canImport(Darwin)
        true
        #else
        false
        #endif
    }

    static func fnmatch(_ pattern: [UInt8], _ name: [UInt8]) -> Bool {
        let pattern = String(decoding: pattern, as: UTF8.self)
        let name = String(decoding: name, as: UTF8.self)
        #if canImport(Darwin)
        return Darwin.fnmatch(pattern, name, FNM_PATHNAME) == 0
        #else
        fatalError("compared with Darwin's only")
        #endif
    }

    /// Patterns a backtracking matcher takes exponential time on, over names of 64 KiB: linear here (Glob.swift: no
    /// backtracking beyond one segment, middle chunks placed leftmost). The time limit is a hang detector.
    @Test(.timeLimit(.minutes(1))) func pathologicalBacktracking() {
        let run = String(repeating: "a", count: 1 << 16)
        #expect(!Self.matches("*a*a*a*a*b", run))
        #expect(!Self.matches("*a*a*a*a*b*", run))
        #expect(Self.matches("*a*a*a*a*b", run + "b"))
        #expect(Self.matches("*a*a*a*a*b*", run + "ba"))
        #expect(!Self.matches("*[a]*[a]*[a]*[a]*b*", run))
        #expect(!Self.matches("*?a*?a*?a*?a*b", run))
        #expect(!Self.matches("a*a*a*a*a*a*a*a*a*a*b", run))
        let components = Array(repeating: "a", count: 1 << 13).joined(separator: "/")
        #expect(!Self.matches("**/a/**/a/**/a/**/b", components))
        #expect(!Self.matches("**/a/**/a/**/a/**/b/**", components))
        #expect(!Self.matches("**/a*/a*/**/a*/a*/**/b", components))
        #expect(Self.matches("**/a/**/a/**/a/**/b", components + "/b"))
        #expect(!Self.matches("**/*a*a*a*b", components))
        // The set matches every glob it may: many globs without a keyed suffix, each tried.
        let set = GlobSet((0..<64).map { Array("*a*a*a*\($0 % 2 == 0 ? "b" : "c")*".utf8) })
        #expect(set.firstMatch(Array(run.utf8).span.bytes) == nil)
    }
}
