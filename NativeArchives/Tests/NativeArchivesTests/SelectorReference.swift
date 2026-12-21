import Foundation
import NativeArchives

/// A plain reference for ``EntrySelection``'s matching and ``GlobSet``, written from their documentation (Glob.swift's
/// header, ``EntrySelection``'s) with none of their structure: every selector tried in order, globs by a recursive
/// matcher over whole components, ancestors by slicing the name. Slow on purpose; the differential tests compare the
/// real matcher against it.
enum SelectorReference {
    // MARK: Names

    /// A leading `/` or `./` (repeated) and one trailing `/` dropped, as names and patterns are normalized.
    static func normalized(_ name: [UInt8]) -> [UInt8] {
        var name = name[...]
        while true {
            if name.first == 0x2F {
                name = name.dropFirst()
            } else if name.count >= 2, name.first == 0x2E, name.dropFirst().first == 0x2F {
                name = name.dropFirst(2)
            } else {
                break
            }
        }
        if name.last == 0x2F { name = name.dropLast() }
        return Array(name)
    }

    /// The scalar at `index` and its length, leniently: a lead byte with its continuation bytes (no check for overlong
    /// or surrogate forms), else the byte alone, valued past every scalar.
    static func scalar(_ bytes: [UInt8], at index: Int) -> (value: UInt32, length: Int) {
        let lead = bytes[index]
        if lead < 0x80 { return (UInt32(lead), 1) }
        let invalid = (0x11_0000 + UInt32(lead), 1)
        let length: Int
        switch lead {
        case 0xC2...0xDF: length = 2
        case 0xE0...0xEF: length = 3
        case 0xF0...0xF4: length = 4
        default: return invalid
        }
        guard bytes.count - index >= length else { return invalid }
        var value = UInt32(lead) & (0x7F >> UInt32(length))
        for byte in bytes[(index + 1)..<(index + length)] {
            guard byte & 0xC0 == 0x80 else { return invalid }
            value = value << 6 | UInt32(byte & 0x3F)
        }
        return (value, length)
    }

    // MARK: Globs

    /// A bracket expression: its members (scalar ranges) and whether it's negated.
    struct Bracket: Equatable {
        var members: [ClosedRange<UInt32>] = []
        var negated = false

        func contains(_ value: UInt32) -> Bool {
            members.contains { $0.contains(value) } != negated
        }
    }

    enum Token: Equatable {
        case byte(UInt8), anyScalar, star, slash, bracket(Bracket)
    }

    enum Part: Equatable {
        /// `**` (a component of two or more `*` and nothing else).
        case globstar
        case component([Token])
    }

    /// A glob compiled to its components.
    struct Glob {
        let parts: [Part]

        /// `pattern`, normalized (unless `isNormalized`: a selector's, normalized once as a name is), read as Glob.swift
        /// documents: `\` escapes the next byte (an escaped `/` still separates; a trailing `\` is literal), `*`, `?`,
        /// `[…]` (an unclosed `[` is literal), components split at `/`, runs of `**` components collapsed.
        init(_ pattern: [UInt8], isNormalized: Bool = false) {
            let pattern = isNormalized ? pattern : SelectorReference.normalized(pattern)
            var tokens: [Token] = []
            var index = 0
            while index < pattern.count {
                let byte = pattern[index]
                switch byte {
                case UInt8(ascii: "\\"):
                    if index + 1 < pattern.count {
                        tokens.append(pattern[index + 1] == 0x2F ? .slash : .byte(pattern[index + 1]))
                        index += 2
                    } else {
                        tokens.append(.byte(byte))
                        index += 1
                    }
                case UInt8(ascii: "*"): tokens.append(.star); index += 1
                case UInt8(ascii: "?"): tokens.append(.anyScalar); index += 1
                case UInt8(ascii: "/"): tokens.append(.slash); index += 1
                case UInt8(ascii: "["):
                    if let (bracket, next) = Self.bracket(pattern, after: index + 1) {
                        tokens.append(.bracket(bracket))
                        index = next
                    } else {
                        tokens.append(.byte(byte))
                        index += 1
                    }
                default: tokens.append(.byte(byte)); index += 1
                }
            }
            var components: [[Token]] = [[]]
            for token in tokens {
                if token == .slash { components.append([]) } else { components[components.count - 1].append(token) }
            }
            var parts: [Part] = []
            for component in components {
                if component.count >= 2, component.allSatisfy({ $0 == .star }) {
                    if parts.last != .globstar { parts.append(.globstar) }
                } else {
                    parts.append(.component(component))
                }
            }
            self.parts = parts
        }

        /// A bracket expression after its `[`, as `fnmatch`'s `rangematch` reads one: `!` or `^` negates; a `]` first is a
        /// member; `\` escapes; `x-y` is a range unless the `-` is last; members after an unescaped `/` aren't read (a
        /// negated class with one matches nothing); `nil` if no `]` closes it.
        static func bracket(_ pattern: [UInt8], after start: Int) -> (Bracket, next: Int)? {
            var bracket = Bracket()
            var index = start
            if index < pattern.count, pattern[index] == UInt8(ascii: "!") || pattern[index] == UInt8(ascii: "^") {
                bracket.negated = true
                index += 1
            }
            var first = true
            var sawSlash = false
            while true {
                guard index < pattern.count else { return nil }
                if pattern[index] == UInt8(ascii: "]"), !first {
                    if sawSlash, bracket.negated { bracket = Bracket() }
                    return (bracket, index + 1)
                }
                first = false
                if pattern[index] == 0x2F { sawSlash = true }
                if pattern[index] == UInt8(ascii: "\\") {
                    index += 1
                    guard index < pattern.count else { return nil }
                }
                let low = SelectorReference.scalar(pattern, at: index)
                index += low.length
                var high = low.value
                if index + 1 < pattern.count, pattern[index] == UInt8(ascii: "-"), pattern[index + 1] != UInt8(ascii: "]") {
                    index += 1
                    if pattern[index] == UInt8(ascii: "\\") {
                        index += 1
                        guard index < pattern.count else { return nil }
                    }
                    let upper = SelectorReference.scalar(pattern, at: index)
                    index += upper.length
                    high = upper.value
                }
                if !sawSlash, low.value <= high { bracket.members.append(low.value...high) }
            }
        }

        /// Whether `name` (normalized) matches: components one for one, `**` taking zero or more (a trailing one, one or
        /// more).
        func matches(_ name: [UInt8]) -> Bool {
            let components = name.split(separator: 0x2F, omittingEmptySubsequences: false).map(Array.init)
            return Self.match(parts[...], components[...])
        }

        static func match(_ parts: ArraySlice<Part>, _ names: ArraySlice<[UInt8]>) -> Bool {
            guard let part = parts.first else { return names.isEmpty }
            switch part {
            case .globstar:
                if parts.count == 1 { return !names.isEmpty }
                var rest = names
                while true {
                    if match(parts.dropFirst(), rest) { return true }
                    guard !rest.isEmpty else { return false }
                    rest = rest.dropFirst()
                }
            case let .component(tokens):
                guard let name = names.first, componentMatches(tokens, name, 0, 0) else { return false }
                return match(parts.dropFirst(), names.dropFirst())
            }
        }

        /// One component against one name component: `*` takes whole scalars, `?` and a class one scalar each.
        static func componentMatches(_ tokens: [Token], _ name: [UInt8], _ token: Int, _ position: Int) -> Bool {
            guard token < tokens.count else { return position == name.count }
            switch tokens[token] {
            case .star:
                var position = position
                while true {
                    if componentMatches(tokens, name, token + 1, position) { return true }
                    guard position < name.count else { return false }
                    position += SelectorReference.scalar(name, at: position).length
                }
            case .anyScalar:
                guard position < name.count else { return false }
                return componentMatches(tokens, name, token + 1, position + SelectorReference.scalar(name, at: position).length)
            case let .bracket(bracket):
                guard position < name.count else { return false }
                let scalar = SelectorReference.scalar(name, at: position)
                return bracket.contains(scalar.value) && componentMatches(tokens, name, token + 1, position + scalar.length)
            case let .byte(byte):
                guard position < name.count, name[position] == byte else { return false }
                return componentMatches(tokens, name, token + 1, position + 1)
            case .slash:
                return false
            }
        }
    }

    // MARK: Selections

    /// A selection as ``EntrySelection`` documents it: each selector normalized; a selector with an unescaped `*`, `?`,
    /// or `[` (and no longer than ``EntrySelection/maximumGlobLength``) is a glob and also its path with escapes removed;
    /// `literal` selectors are paths as given; each path and glob in its NFC and NFD forms.
    struct Selection {
        struct Selector {
            var paths: [[UInt8]]
            var globs: [Glob]
        }

        let selectors: [Selector]
        let subtrees: Bool

        init(paths: [[UInt8]], literalPaths: [[UInt8]] = [], subtrees: Bool, literal: Bool) {
            self.subtrees = subtrees
            var selectors: [Selector] = []
            for (index, raw) in (paths + literalPaths).enumerated() {
                let path = SelectorReference.normalized(raw)
                let isLiteral = literal || index >= paths.count
                if isLiteral {
                    selectors.append(Selector(paths: SelectorReference.forms(path), globs: []))
                    continue
                }
                let isGlob = path.count <= EntrySelection.maximumGlobLength && SelectorReference.hasWildcard(path)
                selectors.append(Selector(
                    paths: SelectorReference.forms(SelectorReference.unescaped(path)),
                    globs: isGlob ? SelectorReference.forms(path).map { Glob($0, isNormalized: true) } : []
                ))
            }
            self.selectors = selectors
        }

        /// The selector `name` (normalized) matches and whether through the whole name: the whole name, then (in subtree
        /// scope) each ancestor, deepest first; at each, the first selector naming it exactly, else the first glob
        /// matching it.
        func match(_ name: [UInt8]) -> (selector: Int, isWholeName: Bool)? {
            var candidates = [name]
            if subtrees {
                for end in stride(from: name.count - 1, through: 1, by: -1) where name[end] == 0x2F {
                    candidates.append(Array(name[..<end]))
                }
            }
            for (level, candidate) in candidates.enumerated() {
                if let index = selectors.firstIndex(where: { $0.paths.contains(candidate) }) { return (index, level == 0) }
                if let index = selectors.firstIndex(where: { $0.globs.contains { $0.matches(candidate) } }) { return (index, level == 0) }
            }
            return nil
        }
    }

    /// `path`, and its NFC and NFD forms where it's UTF-8 and they differ.
    static func forms(_ path: [UInt8]) -> [[UInt8]] {
        var forms = [path]
        guard let text = String(validating: path, as: UTF8.self) else { return forms }
        for form in [text.precomposedStringWithCanonicalMapping, text.decomposedStringWithCanonicalMapping] where !forms.contains(Array(form.utf8)) {
            forms.append(Array(form.utf8))
        }
        return forms
    }

    /// Whether `path` has an unescaped `*`, `?`, or `[`.
    static func hasWildcard(_ path: [UInt8]) -> Bool {
        var index = 0
        while index < path.count {
            switch path[index] {
            case UInt8(ascii: "\\"): index += 2
            case UInt8(ascii: "*"), UInt8(ascii: "?"), UInt8(ascii: "["): return true
            default: index += 1
            }
        }
        return false
    }

    /// `path` with each `\` dropped and the byte after it kept (a trailing `\` kept).
    static func unescaped(_ path: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        var index = 0
        while index < path.count {
            if path[index] == UInt8(ascii: "\\"), index + 1 < path.count {
                result.append(path[index + 1])
                index += 2
            } else {
                result.append(path[index])
                index += 1
            }
        }
        return result
    }
}
