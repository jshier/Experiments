import BytesTesting
import BytesTestSupport
import Foundation
import NativeArchives
import Testing

/// ``EntrySelection``'s matcher (the selector table's CRC lookups, the one-pass subtree walk, ``GlobSet``) against
/// ``SelectorReference``, which tries each selector in order by plain logic, over names and selectors generated from
/// fixed seeds: both scopes, exact paths, globs, literal mode and literal paths, escapes, NFC and NFD forms (and names
/// mixing them), invalid UTF-8 in names, empty components, many components, every slash offset around the 16-byte
/// loads, and names past the length table's 1,023 bytes.
///
/// A name mixing forms (an NFC component beside an NFD one) matches neither of a selector's forms: the selector matches
/// its path's NFC and NFD forms, not every canonically equivalent spelling (the reference does the same).
struct SelectorDifferentialTests {
    @Test func generatedSelections() {
        let outcome = Self.run(seed: 0x5E1E_C701, selections: 150, names: 120)
        #expect(outcome.mismatches.isEmpty, "\(outcome.mismatches.count) mismatches: \(outcome.mismatches.prefix(8).joined(separator: "\n"))")
        outcome.expectCoverage()
    }

    /// Every slash offset in names of 1–49 bytes (the 16-byte loads, the overlapping last load, names shorter than one
    /// load), ancestors looked up exactly, with decoys of each length one byte off; without globs (the exact walk) and with
    /// one that matches nothing (the walk keeping ancestors).
    @Test func slashAtEveryOffset() {
        var mismatches: [String] = []
        var random = SplitMix64(seed: 0x51A5)
        for length in 1...49 {
            for _ in 0..<6 {
                var name = (0..<length).map { _ in UInt8(ascii: Bool.random(using: &random) ? "a" : "b") }
                for offset in 1..<max(1, length - 1) where Int.random(in: 0..<10, using: &random) < 3 {
                    name[offset] = 0x2F
                }
                var selectors: [[UInt8]] = []
                for end in 1..<length where name[end] == 0x2F && name[end - 1] != 0x2F {
                    let ancestor = Array(name[..<end])
                    var decoy = ancestor
                    decoy[decoy.count - 1] = decoy.last == UInt8(ascii: "a") ? UInt8(ascii: "c") : UInt8(ascii: "d")
                    selectors.append(Bool.random(using: &random) ? ancestor : decoy)
                }
                selectors.shuffle(using: &random)
                let names = [name, name + [UInt8(ascii: "/"), UInt8(ascii: "z")], Array(name.prefix(max(1, length / 2)))]
                for extra in [[], [Array("zz*q".utf8)]] {
                    for subtrees in [false, true] {
                        Self.compare(paths: selectors + extra, subtrees: subtrees, literal: false, names: names, into: &mismatches)
                    }
                }
            }
        }
        #expect(mismatches.isEmpty, "\(mismatches.count) mismatches: \(mismatches.prefix(8).joined(separator: "\n"))")
    }

    /// Names of up to 80 components (past the 32 ancestors the glob walk keeps hashes of), ancestors selected at depths
    /// around 32 and 64, exactly and by globs.
    @Test func manyComponents() {
        var mismatches: [String] = []
        let components = (0..<80).map { "c\($0 % 7)" }
        let names = [1, 2, 31, 32, 33, 34, 40, 63, 64, 65, 66, 80].map { Array(components.prefix($0).joined(separator: "/").utf8) }
        for depth in [1, 2, 30, 31, 32, 33, 34, 35, 63, 64, 65, 79] {
            let ancestor = components.prefix(depth).joined(separator: "/")
            var starred = Array(components.prefix(depth))
            starred[depth / 2] = "*"
            let selections: [[String]] = [
                [ancestor], ["zz*q", ancestor], [starred.joined(separator: "/")], ["c0/**/" + components[depth - 1]],
                ["**/" + components.prefix(depth).suffix(2).joined(separator: "/")], [ancestor + "/**"], ["nothing", "c?/" + ancestor],
            ]
            for selectors in selections {
                for subtrees in [false, true] {
                    Self.compare(paths: selectors.map { Array($0.utf8) }, subtrees: subtrees, literal: false, names: names, into: &mismatches)
                }
            }
        }
        #expect(mismatches.isEmpty, "\(mismatches.count) mismatches: \(mismatches.prefix(8).joined(separator: "\n"))")
    }

    /// Names past 1,023 bytes, where the length table's last bit stands for every longer length: ancestors of 1,023 bytes
    /// and more found, decoys of those lengths not.
    @Test func longNames() {
        var mismatches: [String] = []
        var name = Array(repeating: UInt8(ascii: "n"), count: 1100)
        for slash in [500, 1022, 1023, 1024, 1040, 1099] {
            name[slash] = 0x2F
        }
        let ancestors = [1022, 1023, 1024, 1040, 1099].map { Array(name[..<$0]) }
        let decoys: [[UInt8]] = ancestors.map { Array($0.dropLast()) + [UInt8(ascii: "x")] }
        let names = [name, Array(name[..<1050]), Array(name[..<1023]), Array(name[..<1024])]
        for selectors in [ancestors, decoys, decoys + [ancestors[1]], [ancestors[3]] + decoys, [Array("n*/*".utf8)] + decoys] {
            for subtrees in [false, true] {
                Self.compare(paths: selectors, subtrees: subtrees, literal: false, names: names, into: &mismatches)
            }
        }
        #expect(mismatches.isEmpty, "\(mismatches.count) mismatches: \(mismatches.prefix(8).joined(separator: "\n"))")
    }

    /// Fixed selectors with escapes, literal mode, normalization forms, normalization of the path itself, and a
    /// glob longer than ``EntrySelection/maximumGlobLength`` (a path only), against names made to meet each.
    @Test func edgeSelectors() {
        let selectors = [
            #"a\*b"#, "a*b", #"\\"#, #"x\"#, "[abc", #"\[1].txt"#, "./a/", "/", "", "./", "é", "e\u{301}", "\u{212B}", "한", "?",
            "??", "[é]", "[!é]", #"a\/b"#, "a//b", "*//", "**", "a/**", "**/a", "a/**/b", #"[\]]"#, "[]]", "[!]]", "[a-]",
            #"!\*//"#, #"\./ab"#, #"\/ab"#, "é//", #"é\*//"#, #"a\//"#,
            String(repeating: "g", count: EntrySelection.maximumGlobLength) + "*",
        ]
        let names = [
            "a*b", "axb", "a", "a/b", "a//b", "a/x/b", #"\"#, "x", #"x\"#, "[abc", "[1].txt", "é", "e\u{301}", "\u{C5}", "A\u{30A}",
            "한", "\u{1112}\u{1161}\u{11AB}", "q", "qq", "]", "!", "-", "a/", "x/", "x/a", "[abc/d", "!*//", "!*", "ab", "é//", "é",
            "e\u{301}//", "é*//", "é*", "a//", "a//b",
            String(repeating: "g", count: EntrySelection.maximumGlobLength) + "*",
            String(repeating: "g", count: EntrySelection.maximumGlobLength) + "h",
        ].map { Array($0.utf8) }
        var mismatches: [String] = []
        for selector in selectors {
            for (literal, subtrees) in [(false, false), (false, true), (true, false), (true, true)] {
                Self.compare(paths: [Array(selector.utf8)], subtrees: subtrees, literal: literal, names: names, into: &mismatches)
            }
            Self.compare(paths: [], literalPaths: [Array(selector.utf8)], subtrees: true, literal: false, names: names, into: &mismatches)
        }
        // Every selector at once: the first matching one wins, exact before glob at each level.
        for subtrees in [false, true] {
            Self.compare(paths: selectors.map { Array($0.utf8) }, subtrees: subtrees, literal: false, names: names, into: &mismatches)
            Self.compare(paths: selectors.reversed().map { Array($0.utf8) }, subtrees: subtrees, literal: false, names: names, into: &mismatches)
        }
        #expect(mismatches.isEmpty, "\(mismatches.count) mismatches: \(mismatches.prefix(8).joined(separator: "\n"))")
    }

    // MARK: The differential

    /// What a run compared: the mismatches, described, and how the reference's answers spread (a generator whose
    /// selectors rarely match would compare nothing).
    struct Outcome {
        var mismatches: [String] = []
        var compared = 0
        var wholeNames = 0
        var ancestors = 0
        var byGlobs = 0

        /// At least a tenth of names matched whole, and some through ancestors and by globs.
        func expectCoverage(sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(wholeNames * 10 >= compared && ancestors * 50 >= compared && byGlobs * 20 >= compared,
                    "\(compared) compared: \(wholeNames) whole, \(ancestors) ancestors, \(byGlobs) by globs", sourceLocation: sourceLocation)
        }
    }

    /// `selections` random selections over a pool of `names` names from `seed`.
    static func run(seed: UInt64, selections: Int, names nameCount: Int) -> Outcome {
        var corpus = SelectorCorpus(seed: seed)
        let pool = (0..<nameCount).map { _ in corpus.name() }
        let names = pool.map(SelectorCorpus.bytes)
        var outcome = Outcome()
        for _ in 0..<selections {
            var paths: [[UInt8]] = []
            var literalPaths: [[UInt8]] = []
            let literal = corpus.chance(15)
            for _ in 0..<corpus.int(1...6) {
                let selector = corpus.chance(80) ? corpus.selector(from: pool[corpus.int(0...(pool.count - 1))]) : corpus.selector(from: corpus.name())
                // A glob with invalid UTF-8 can disagree with its own forms (Glob.swift): those go in as paths only.
                let isValid = String(validating: selector, as: UTF8.self) != nil
                if corpus.chance(15) || (!isValid && SelectorReference.hasWildcard(SelectorReference.normalized(selector))) {
                    literalPaths.append(selector)
                } else {
                    paths.append(selector)
                }
            }
            let subtrees = corpus.chance(50)
            // Names made from the selectors themselves (each selector is a path too).
            let extra = (paths + literalPaths).map { SelectorReference.unescaped($0) }
            compare(paths: paths, literalPaths: literalPaths, subtrees: subtrees, literal: literal, names: names + extra, outcome: &outcome)
            if outcome.mismatches.count > 50 { break }
        }
        return outcome
    }

    /// The matcher and the reference on every name; a line per disagreement.
    static func compare(paths: [[UInt8]], literalPaths: [[UInt8]] = [], subtrees: Bool, literal: Bool, names: [[UInt8]],
                        into mismatches: inout [String]) {
        var outcome = Outcome()
        compare(paths: paths, literalPaths: literalPaths, subtrees: subtrees, literal: literal, names: names, outcome: &outcome)
        mismatches += outcome.mismatches
    }

    static func compare(paths: [[UInt8]], literalPaths: [[UInt8]], subtrees: Bool, literal: Bool, names: [[UInt8]],
                        outcome: inout Outcome) {
        let selection = EntrySelection(
            paths: paths.map { ArchivePath(bytes: $0) }, literalPaths: literalPaths.map { ArchivePath(bytes: $0) },
            scope: subtrees ? .subtrees : .entries, literal: literal
        )
        let reference = SelectorReference.Selection(paths: paths, literalPaths: literalPaths, subtrees: subtrees, literal: literal)
        for raw in names {
            let path = ArchivePath(bytes: raw)
            let name = SelectorReference.normalized(raw)
            let expected = reference.match(name)
            outcome.compared += 1
            if let expected {
                if expected.isWholeName { outcome.wholeNames += 1 } else { outcome.ancestors += 1 }
                if !reference.selectors[expected.selector].globs.isEmpty { outcome.byGlobs += 1 }
            }
            let match = selection.match(path)
            let selector = selection.matchMatchingSelector(path)
            if match?.selector != expected?.selector || match?.isWholeName != expected?.isWholeName || selector != expected?.selector
                || selection.matches(path) != (expected != nil) {
                outcome.mismatches.append("""
                \(describe(name)): expected \(expected.map { "\($0)" } ?? "nil"), got \(match.map { "(\($0.selector), \($0.isWholeName))" } ?? "nil") \
                / \(selector.map(String.init) ?? "nil"); paths [\(paths.map(describe).joined(separator: ", "))], \
                literal paths [\(literalPaths.map(describe).joined(separator: ", "))], \
                \(subtrees ? "subtrees" : "entries")\(literal ? ", literal" : "")
                """)
            }
        }
    }

    /// Bytes as a quoted string, invalid UTF-8 as `\xNN`.
    static func describe(_ bytes: [UInt8]) -> String {
        if let text = String(validating: bytes, as: UTF8.self) {
            return "\"" + text.unicodeScalars.map { $0.isASCII ? String($0) : String(format: "\\u{%X}", $0.value) }.joined() + "\""
        }
        return "\"" + bytes.map { $0 < 0x80 ? String(UnicodeScalar($0)) : String(format: "\\x%02X", $0) }.joined() + "\""
    }
}

/// The large sweep: many seeds, more selections, a larger pool.
@Suite(.bulk) struct SelectorDifferentialBulkTests {
    @Test(arguments: 1...16) func generatedSelections(_ seed: Int) {
        let outcome = SelectorDifferentialTests.run(seed: 0xB01C_0000 + UInt64(seed), selections: 1500, names: 300)
        #expect(outcome.mismatches.isEmpty, "\(outcome.mismatches.count) mismatches: \(outcome.mismatches.prefix(8).joined(separator: "\n"))")
        outcome.expectCoverage()
    }
}

/// Names and selectors made of a few pieces, so selectors often meet names: ASCII, glob syntax as plain characters,
/// precomposed and decomposed forms (`é`, `ü`, `Å` and the Angstrom sign, Hangul), scalars of 2–4 bytes, and now and then
/// invalid UTF-8.
struct SelectorCorpus {
    typealias Name = [[[UInt8]]]

    var random: SplitMix64

    init(seed: UInt64) {
        random = SplitMix64(seed: seed)
    }

    static let pieces: [[UInt8]] = [
        "a", "b", "c", "ab", "x", "1", ".", "-", " ", "é", "e\u{301}", "ü", "u\u{308}", "\u{C5}", "\u{212B}", "A\u{30A}", "日", "😀",
        "한", "\u{1112}\u{1161}\u{11AB}", "[", "]", "*", "?", "\\", "!", "^",
    ].map { Array($0.utf8) }
    static let invalidPieces: [[UInt8]] = [[0xFF], [0x80], [0xC3], [0xE2, 0x82]]
    /// Pieces that are glob syntax outside a class.
    static let special: Set<[UInt8]> = ["[", "*", "?", "\\"].map { Array($0.utf8) }.reduce(into: []) { $0.insert($1) }

    mutating func int(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &random) }
    mutating func chance(_ percent: Int) -> Bool { int(0...99) < percent }
    mutating func piece() -> [UInt8] { Self.pieces[int(0...(Self.pieces.count - 1))] }

    /// A name: 1–5 components (now and then up to 40, or an empty one) of 1–4 pieces, sometimes with invalid UTF-8.
    mutating func name() -> Name {
        let count = chance(5) ? int(20...40) : int(1...5)
        let invalid = chance(8)
        var name: Name = []
        for _ in 0..<count {
            if chance(4) {
                name.append([])
                continue
            }
            var component = (0..<int(1...4)).map { _ in piece() }
            if invalid, chance(40) { component.insert(Self.invalidPieces[int(0...(Self.invalidPieces.count - 1))], at: int(0...component.count)) }
            name.append(component)
        }
        return name
    }

    static func bytes(_ name: Name) -> [UInt8] {
        Array(name.map { $0.joined() }.map(Array.init).joined(separator: [0x2F]))
    }

    /// A selector from `name`: its whole path or an ancestor's, each component kept (escaped or not), or made a glob
    /// (`*`, `**`, `?` for pieces, a class for a piece, a leading or trailing `*`), then perhaps written in NFC or NFD,
    /// with a leading `./` or `/`, or a trailing `/`.
    mutating func selector(from name: Name) -> [UInt8] {
        var components: [[UInt8]] = []
        for component in name.prefix(int(1...name.count)) {
            switch int(0...11) {
            case 0: components.append(Array("*".utf8))
            case 1: components.append(Array("**".utf8))
            case 2:
                // `?` for every invalid piece and one other (or `??`).
                let replaced = int(0...max(0, component.count - 1))
                components.append(Array(component.enumerated().map { index, piece -> [UInt8] in
                    if Self.invalidPieces.contains(piece) || index == replaced { return Array((chance(20) ? "??" : "?").utf8) }
                    return escaped(piece)
                }.joined()))
            case 3 where !component.isEmpty:
                let replaced = int(0...(component.count - 1))
                components.append(Array(component.enumerated().map { index, piece -> [UInt8] in
                    if Self.invalidPieces.contains(piece) { return Array("*".utf8) }
                    return index == replaced ? bracket(for: piece) : escaped(piece)
                }.joined()))
            case 4 where !component.isEmpty:
                components.append(Array("*".utf8) + component.suffix(int(1...component.count)).flatMap { escaped($0) })
            case 5 where !component.isEmpty:
                components.append(component.prefix(int(1...component.count)).flatMap { escaped($0) } + Array("*".utf8))
            default:
                components.append(component.flatMap { escaped($0) })
            }
        }
        var selector = Array(components.joined(separator: [0x2F]))
        if let text = String(validating: selector, as: UTF8.self), chance(30) {
            selector = Array((chance(50) ? text.precomposedStringWithCanonicalMapping : text.decomposedStringWithCanonicalMapping).utf8)
        }
        switch int(0...9) {
        case 0: selector = Array("./".utf8) + selector
        case 1: selector = [0x2F] + selector
        case 2: selector += [0x2F]
        default: break
        }
        return selector
    }

    /// `piece` as a selector writes it: glob syntax escaped (usually), now and then an ordinary character escaped too.
    mutating func escaped(_ piece: [UInt8]) -> [UInt8] {
        if Self.special.contains(piece) { return chance(85) ? [UInt8(ascii: "\\")] + piece : piece }
        if piece.count == 1, piece[0] < 0x80, chance(5) { return [UInt8(ascii: "\\")] + piece }
        return piece
    }

    /// A class for `piece`'s first scalar (its other scalars after it, literally): the scalar itself, escaped, after a
    /// `]`, in a range, negated around another, or after a `/` (which ends the members).
    mutating func bracket(for piece: [UInt8]) -> [UInt8] {
        let first = SelectorReference.scalar(piece, at: 0).length
        let scalar = Array(piece[..<first])
        let rest = Array(piece[first...]).flatMap { [UInt8](escaped([$0])) }
        let member = scalar.count == 1 && !(scalar[0] >= UInt8(ascii: "a") && scalar[0] <= UInt8(ascii: "z")) ? [UInt8(ascii: "\\")] + scalar : scalar
        let forms: [String] = [
            "[\(text(member))]", "[]\(text(member))]", "[!\(text(member))]", "[^q]", "[a-c]", "[!a-c]", "[à-ü]", "[\(text(member))-]",
            "[x\(text(member))y]", "[\(text(member))/]", "[!/\(text(member))]", "[\u{1100}-\u{11FF}\u{AC00}-\u{D7A3}]",
            "[\\]\(text(member))]",
        ]
        return Array(forms[int(0...(forms.count - 1))].utf8) + rest
    }

    func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }
}
