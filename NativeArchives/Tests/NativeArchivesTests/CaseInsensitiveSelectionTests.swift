import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeArchives
import Testing

/// `-i/--ignore-case`: selectors match names regardless of case (`EntrySelection(…, caseInsensitive:)`), with the
/// folding's documented choices, while claims and links stay case-exact.
@Suite(.diskLifetimes) struct CaseInsensitiveSelectionTests {
    static func matches(_ selector: String, _ name: String, scope: EntrySelection.Scope = .entries) -> Bool {
        EntrySelection([selector], scope: scope, caseInsensitive: true).matches(ArchivePath(name))
    }

    @Test func asciiMatchesRegardlessOfCase() {
        #expect(Self.matches("readme.TXT", "README.txt"))
        #expect(Self.matches("README.txt", "readme.txt"))
        #expect(!Self.matches("readme.txt", "readme.txt2"))
        // The case-sensitive selection is unchanged.
        #expect(!EntrySelection(["readme.TXT"]).matches(ArchivePath("README.txt")))
        #expect(EntrySelection(["README.txt"]).matches(ArchivePath("README.txt")))
        // Only letters fold: `@` (0x40) and `[` (0x5B) sit beside `A`–`Z`, `` ` `` and `{` beside `a`–`z`.
        #expect(!Self.matches("@[`{", "`{@["))
        #expect(Self.matches("AZ@[", "az@["))
    }

    @Test func subtreesAndGlobsFoldToo() {
        #expect(Self.matches("DIR", "dir/Sub/File.TXT", scope: .subtrees))
        #expect(Self.matches("Dir/SUB", "dir/sub/file", scope: .subtrees))
        #expect(!Self.matches("Dir/SU", "dir/sub/file", scope: .subtrees))
        #expect(Self.matches("*.TXT", "Notes.txt"))
        #expect(Self.matches("[A-C]*", "beta"))
        #expect(Self.matches("dir/*.Md", "DIR/Read.MD"))
        #expect(!Self.matches("*.TXT", "Notes.text"))
        let match = EntrySelection(["DIR"], scope: .subtrees, caseInsensitive: true).match(ArchivePath("dir/f"))
        #expect(match == EntrySelection.SelectorMatch(selector: 0, isWholeName: false))
    }

    /// The folding is Foundation's full case folding with no locale (``CaseFolding``), each choice as documented.
    @Test func foldingChoices() {
        // ß, ẞ, ss, SS are one (full folding).
        for (a, b) in [("ß", "ss"), ("ẞ", "SS"), ("straße", "STRASSE"), ("ẞ", "ß")] {
            #expect(Self.matches(a, b), "\(a) \(b)")
        }
        // Σ, σ, and final ς are one.
        for (a, b) in [("Σ", "σ"), ("σ", "ς"), ("ΟΔΟΣ", "οδος"), ("ΟΔΟΣ", "οδοσ")] {
            #expect(Self.matches(a, b), "\(a) \(b)")
        }
        // No Turkic rules: dotless ı matches only itself; dotted İ is i with U+0307 (its NFD folded), not i.
        #expect(!Self.matches("ı", "i") && !Self.matches("ı", "I") && Self.matches("ı", "ı"))
        #expect(Self.matches("İ", "i\u{307}") && Self.matches("İ", "I\u{307}") && !Self.matches("İ", "i"))
        // The Kelvin sign is k; normalization forms still match across case.
        #expect(Self.matches("\u{212A}", "k") && Self.matches("k", "\u{212A}"))
        #expect(Self.matches("CAFÉ", "cafe\u{301}") && Self.matches("Cafe\u{301}", "café"))
        // A name that isn't UTF-8 folds only its ASCII letters.
        let invalid = ArchivePath(bytes: [0x41, 0xFF, 0x42])
        #expect(EntrySelection(paths: [ArchivePath(bytes: [0x61, 0xFF, 0x62])], caseInsensitive: true).matches(invalid))
    }

    /// The sixteen-lane fold against the per-byte rule, at every length to 70 (the overlapping last load) and past the
    /// stack's 1,024 bytes, with uppercase letters at every offset.
    @Test func asciiFoldAtEveryLength() {
        var generator = SplitMix64(seed: 7)
        for count in Array(0...70) + [1023, 1024, 1025, 2000] {
            let bytes = (0..<count).map { _ in UInt8(truncatingIfNeeded: 0x20 &+ generator.next() % 0x5F) }.map { $0 == 0x2F ? 0x41 : $0 }
            let lower = bytes.map { $0 >= 0x41 && $0 <= 0x5A ? $0 | 0x20 : $0 }
            let selection = EntrySelection(paths: [ArchivePath(bytes: lower)], literal: true, caseInsensitive: true)
            #expect(count == 0 || selection.matches(ArchivePath(bytes: bytes)), "length \(count)")
            if let letter = lower.firstIndex(where: { $0 >= 0x61 && $0 <= 0x7A }) {
                var other = lower
                other[letter] = other[letter] == 0x7A ? 0x61 : other[letter] + 1
                #expect(!selection.matches(ArchivePath(bytes: other)), "length \(count)")
            }
        }
    }

    /// Globs over a precomposed letter: `?` and `[é]` match an NFC `é` case-sensitively, so under `-i` too (both
    /// normalization forms of the caseless pattern compiled, the folded name tried in both), in either scope and beneath
    /// a folder.
    @Test func globsMatchPrecomposedLettersUnderIgnoreCase() {
        let nfc = "caf\u{E9}", nfd = "cafe\u{301}"
        for pattern in ["caf?", "caf[\u{E9}]", "CAF?", "CAF[\u{C9}]", "caf\u{E9}*", "CAF\u{C9}*", "*\u{E9}", "*\u{C9}", "cafe\u{301}*"] {
            for name in [nfc, nfd, nfc.uppercased(), "CAFE\u{301}"] {
                #expect(Self.matches(pattern, name), "\(pattern) \(Array(name.unicodeScalars))")
                #expect(Self.matches(pattern, name, scope: .subtrees), "\(pattern) \(Array(name.unicodeScalars))")
                #expect(Self.matches("dir/" + pattern, "DIR/" + name + "/x", scope: .subtrees), "\(pattern) \(Array(name.unicodeScalars))")
            }
        }
        // Still only what the pattern allows.
        #expect(!Self.matches("caf?", "cafe\u{301}x") && !Self.matches("caf[a]", nfc) && !Self.matches("CAF???", nfc))
        // `??` takes the folded (decomposed) form's two scalars, as case-sensitively over an NFD name.
        #expect(Self.matches("CAF??", nfc))
        // Case-sensitively, as before: `?` takes one scalar, so an NFD `é` (two) needs `??`.
        #expect(EntrySelection(["caf?"]).matches(ArchivePath(nfc)) && !EntrySelection(["caf?"]).matches(ArchivePath(nfd)))
        #expect(!EntrySelection(["CAF?"]).matches(ArchivePath(nfc)))
    }

    /// `-i` takes every name the case-sensitive selection takes, on a generated set of patterns and names (letters in
    /// both cases and both normalization forms, wholly one form per name; `?`, `*`, classes and ranges, none negated
    /// or folding out of order, no letter whose folding changes length: ``EntrySelection/caseInsensitive``'s
    /// exceptions).
    @Test func ignoreCaseIsASupersetOfTheCaseSensitiveMatch() {
        var generator = SplitMix64(seed: 41)
        func pick<T>(_ items: [T]) -> T { items[Int(generator.next() % UInt64(items.count))] }
        let letters = ["a", "B", "c", "e", "E", "\u{E9}", "\u{C9}", "\u{F1}", "\u{D1}", "\u{3A3}", "\u{3C3}", "/"]
        let tokens = letters.filter { $0 != "/" } + ["?", "*", "[\u{E9}]", "[\u{C9}e]", "[a-c]", "[A-C]", "[\u{E9}-\u{F1}]", "/"]
        var checked = 0, ignoreCaseOnly = 0
        for _ in 0..<300 {
            let pattern = (0..<(1 + Int(generator.next() % 5))).map { _ in pick(tokens) }.joined()
            let sensitive = EntrySelection([pattern], scope: .subtrees)
            let insensitive = EntrySelection([pattern], scope: .subtrees, caseInsensitive: true)
            for _ in 0..<40 {
                var name = (0..<(1 + Int(generator.next() % 5))).map { _ in pick(letters) }.joined()
                name = generator.next() % 2 == 0 ? name.precomposedStringWithCanonicalMapping : name.decomposedStringWithCanonicalMapping
                let path = ArchivePath(name)
                guard path.count > 0 else { continue }
                let caseSensitive = sensitive.matches(path), ignoringCase = insensitive.matches(path)
                if caseSensitive { checked += 1 } else if ignoringCase { ignoreCaseOnly += 1 }
                #expect(!caseSensitive || ignoringCase, "\(Array(pattern.unicodeScalars)) \(Array(name.unicodeScalars))")
            }
        }
        // The set exercised both sides.
        #expect(checked > 100 && ignoreCaseOnly > 100, "\(checked) \(ignoreCaseOnly)")
    }

    /// Never complete or stopped when found: a later name differing in case matches too.
    @Test func neverStopsEarly() {
        let selection = EntrySelection(["a"], caseInsensitive: true)
        #expect(!selection.canStopWhenFound)
        #expect(EntrySelection(["a"]).canStopWhenFound)
        let name = ArchivePath("a")
        let filter = SelectionFilter(EntrySelection(["a"], scope: .subtrees, caseInsensitive: true))
        let selected = filter.selects(name.bytes, kind: .file, linkTarget: nil, ordinal: 0)
        #expect(selected && !filter.isComplete)
        let exact = SelectionFilter(EntrySelection(["a"], scope: .subtrees))
        let exactSelected = exact.selects(name.bytes, kind: .file, linkTarget: nil, ordinal: 0)
        #expect(exactSelected && exact.isComplete)
    }

    static let members: [ArchiveMember] = [
        .file("Foo", "1"), .file("foo", "2"), .file("other", "o"), .folder("Real"), .file("Real/f", "r"), .link("l", "Real"),
    ]

    /// ``members`` as a tar (a stream walk) or a ZIP (an index).
    static func archive(in directory: TemporaryDirectory, zip: Bool = false) throws -> Archive {
        let path = directory.url.appending(path: zip ? "case.zip" : "case.tar")
        try Data(zip ? ContentsLinkRegressionTests.zip(Self.members) : TarBuilder.tar(Self.members)).write(to: path)
        return try Archive.open(FilePath(path.path(percentEncoded: false)))
    }

    /// `cat -i`: an exact selector gives its first claimant matching (`-a` every one); a glob every match. Claims stay
    /// case-exact: `Foo` and `foo` are two entries. A stream walk and an index alike.
    @Test(arguments: [false, true]) func catGivesTheFirstMatchUnlessAll(zip: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let archive = try Self.archive(in: directory, zip: zip)
        defer { archive.close() }
        func given(_ selectors: [String], _ occurrence: ContentRequest.Occurrence) async throws -> [String] {
            var sink = ContentsLinkRegressionTests.Recorder()
            let selection = EntrySelection(selectors, caseInsensitive: true)
            try await archive.read(ContentRequest(.selection(selection), occurrence: occurrence), into: &sink)
            return sink.events.map(\.path)
        }
        #expect(try await given(["FOO"], .first) == ["Foo"])
        #expect(try await given(["FOO"], .all) == ["Foo", "foo"])
        #expect(try await given(["F*"], .first) == ["Foo", "foo"])
        // Links resolve case-exactly: `L/f` passes no link (`l` is the link), `l/F` names nothing behind it.
        #expect(try await given(["l/f"], .first) == ["Real/f"])
        #expect(try await given(["L/f", "l/F"], .first).isEmpty)
    }

    /// `extract -i`/`list -i`/`test -i` (subtrees): a selector matching two claimants takes both; on the catalog and in
    /// a stream walk alike.
    @Test func extractTakesEveryClaimantMatching() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let archive = try Self.archive(in: directory)
        defer { archive.close() }
        let catalog = try await archive.catalog()
        let selection = EntrySelection(["FOO", "real"], scope: .subtrees, caseInsensitive: true)
        let choice = catalog.extractionChoice(selection)
        #expect(choice.selected.map { catalog[$0].path.description } == ["Foo", "foo", "Real", "Real/f"])
        #expect(choice.unmatched.isEmpty)

        let filter = SelectionFilter(selection)
        for (ordinal, item) in catalog.enumerated() {
            let kind: FilteredEntryKind = switch item.kind {
            case .directory: .directory
            case .symbolicLink: .symbolicLink
            default: .file
            }
            let path = item.path
            let selected = filter.selects(path.bytes, kind: kind, linkTarget: nil, ordinal: ordinal)
            #expect(selected == choice.selected.contains(ordinal), "\(item.path)")
        }
    }
}
