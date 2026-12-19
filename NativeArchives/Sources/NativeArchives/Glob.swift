import Bytes

// Shell globs over archive entry names' bytes (Writeups/Unwrap-Inspect-Plan-2026-12-18.md, "Selection"): `*` matches
// any bytes but `/`; `**` as a whole component matches zero or more components (a trailing `/**`, one or more:
// everything beneath, not the directory itself); `?` one scalar but `/`; `[…]` classes with ranges and `!`/`^`
// negation (a non-ASCII member is a whole scalar); `\` escapes the next byte. On ASCII this is Darwin's `fnmatch(3)`
// with `FNM_PATHNAME` (a `/` in a class ends the members read), except where POSIX's shell patterns say otherwise and
// Darwin matches nothing: an unclosed `[` and a trailing `\` are literal. No `[:alpha:]`, `[.x.]`, `[=x=]` forms.
// Case-sensitive. Patterns are normalized as names are (a leading `./` or `/` and one trailing `/` dropped), on their
// bytes before escapes are read: write separators unescaped (`*\/` is `*\`, a literal backslash; `\/a` keeps an empty
// first component); names arrive normalized.
//
// Patterns are UTF-8 in practice; names needn't be. A pattern with raw invalid UTF-8 can disagree with itself across
// forms (`\xC3?` matches `é`, `*\xC3?` doesn't: segments read backwards take whole scalars), and the decoder is
// lenient (overlong and surrogate sequences are one scalar each). Compiling is quadratic in unclosed `[`s, so
// `EntrySelection` takes a selector longer than `EntrySelection.maximumGlobLength` as a literal path only.
//
// How a match runs, cheapest test first, nothing allocated:
// 1. The pattern's literal prefix and suffix (bytes before its first wildcard and after its last) are compared in
//    place, and its minimum length checked: most names fail here (`**/*.json` is a length check and a 5-byte compare).
// 2. Components between `**`s form chunks of a fixed number of components (nothing else crosses `/`): the first chunk
//    is anchored at the start (its components covered by the prefix skipped), the last at the end (found by counting
//    slashes back from the end), the middle ones placed leftmost at component boundaries, which is optimal because
//    `**` takes any number of components.
// 3. Within a component, segments between `*`s: the first anchored at the start, the last matched backwards from the
//    end, the middle ones placed leftmost (a literal segment by Bytes' substring search). Time is linear in the name
//    times the pattern: no backtracking beyond one segment, so `a*a*a*a*a*b` is linear.
//
// `GlobSet` matches many globs at once: globs whose literal suffix has at least 2 bytes are bucketed by those 2 bytes,
// so a name is tested only against the globs its last 2 bytes allow, plus those without such a suffix.

/// A compiled glob over `/`-separated name bytes.
package struct Glob: Sendable {
    enum AtomKind: UInt8, Sendable { case literal, anyScalar, charClass }

    /// One step of a segment: literal bytes (`start`, `count` in `bytes`), any scalar, or a class (`start` in
    /// `classes`).
    struct Atom: Sendable {
        var kind: AtomKind
        var start: Int32
        var count: Int32
    }

    /// Atoms between `*`s.
    struct Segment: Sendable {
        var atomStart: Int32
        var atomEnd: Int32
        /// One literal atom: found by substring search when placed.
        var literalStart: Int32
        var literalCount: Int32 // -1 when not purely literal
    }

    enum ComponentKind: UInt8, Sendable {
        /// Bytes only: `literalStart`, `literalCount`.
        case literal
        /// `*` alone: any component.
        case anyRun
        /// Segments split by `*`.
        case pattern
    }

    struct Component: Sendable {
        var kind: ComponentKind
        var leadingStar: Bool
        var trailingStar: Bool
        var literalStart: Int32
        var literalCount: Int32
        var segmentStart: Int32
        var segmentEnd: Int32
    }

    struct CharClass: Sendable {
        var low: UInt64 // ASCII 0–63
        var high: UInt64 // ASCII 64–127
        var negated: Bool
        var rangeStart: Int32
        var rangeEnd: Int32
    }

    /// Literal bytes of atoms, components, the prefix and the suffix.
    let bytes: [UInt8]
    let atoms: [Atom]
    let segments: [Segment]
    let components: [Component]
    let classes: [CharClass]
    /// Non-ASCII class members, as scalar values.
    let scalarRanges: [ClosedRange<UInt32>]
    /// Components between `**`s: `chunkBounds[i]..<chunkBounds[i + 1]` in `components`.
    let chunkBounds: [Int32]
    /// Per chunk, its components' bytes joined by `/` in `bytes` when every one is literal (a middle chunk is then
    /// found by substring search); `count` -1 otherwise.
    let chunkLiterals: [(start: Int32, count: Int32)]
    let leadingGlobstar: Bool
    let trailingGlobstar: Bool
    /// No wildcards: the prefix is the whole pattern.
    let isLiteral: Bool
    let prefixCount: Int
    let suffixStart: Int
    let suffixCount: Int
    let minimumByteCount: Int
    /// Components of the first chunk the prefix covers, and the bytes they take (slashes included).
    let skippedComponents: Int
    let skippedBytes: Int

    /// The pattern as given, normalized.
    package let pattern: [UInt8]

    // MARK: Compiling

    private enum Token {
        case byte(UInt8), anyScalar, star, slash, charClass(Int)
    }

    /// Compiles `pattern` (normalized first).
    package init(_ pattern: some Collection<UInt8>) {
        let source = Self.normalized(Array(pattern))
        self.pattern = source
        var classes: [CharClass] = []
        var scalarRanges: [ClosedRange<UInt32>] = []

        // Tokens.
        var tokens: [Token] = []
        var index = 0
        while index < source.count {
            let byte = source[index]
            switch byte {
            case 0x5C: // `\`: the next byte, or a `\` at the end
                if index + 1 < source.count {
                    // An escaped `/` still separates components.
                    tokens.append(source[index + 1] == 0x2F ? .slash : .byte(source[index + 1]))
                    index += 2
                } else {
                    tokens.append(.byte(byte))
                    index += 1
                }
            case 0x2A: tokens.append(.star); index += 1
            case 0x3F: tokens.append(.anyScalar); index += 1
            case 0x2F: tokens.append(.slash); index += 1
            case 0x5B:
                switch Self.parseClass(source, from: index + 1, ranges: &scalarRanges) {
                case let (charClass, next)?:
                    classes.append(charClass)
                    tokens.append(.charClass(classes.count - 1))
                    index = next
                case nil:
                    tokens.append(.byte(byte))
                    index += 1
                }
            default: tokens.append(.byte(byte)); index += 1
            }
        }

        // Components.
        var parts: [[Token]] = [[]]
        for token in tokens {
            if case .slash = token { parts.append([]) } else { parts[parts.count - 1].append(token) }
        }
        func isGlobstar(_ part: [Token]) -> Bool {
            part.count >= 2 && part.allSatisfy { if case .star = $0 { true } else { false } }
        }

        var bytes: [UInt8] = []
        var atoms: [Atom] = []
        var segments: [Segment] = []
        var components: [Component] = []
        var chunkBounds: [Int32] = []
        var leadingGlobstar = false
        var trailingGlobstar = false
        var lastWasGlobstar = false
        var componentsInChunk = 0
        for (partIndex, part) in parts.enumerated() {
            if isGlobstar(part) {
                if partIndex == 0 { leadingGlobstar = true }
                if partIndex == parts.count - 1 { trailingGlobstar = true }
                if lastWasGlobstar { continue }
                lastWasGlobstar = true
                if componentsInChunk > 0 { chunkBounds.append(Int32(components.count)) }
                componentsInChunk = 0
                continue
            }
            if chunkBounds.isEmpty { chunkBounds.append(Int32(components.count)) }
            lastWasGlobstar = false
            componentsInChunk += 1
            components.append(Self.compileComponent(part, bytes: &bytes, atoms: &atoms, segments: &segments))
        }
        if componentsInChunk > 0 { chunkBounds.append(Int32(components.count)) }
        if chunkBounds.isEmpty { chunkBounds = [0] }
        // A trailing globstar that collapsed into an earlier one still trails.
        if lastWasGlobstar { trailingGlobstar = true }

        // The literal prefix: bytes and slashes before the first other token (none before a leading globstar).
        var prefix: [UInt8] = []
        var skippedComponents = 0
        var skippedBytes = 0
        var isLiteral = true
        if !leadingGlobstar {
            for token in tokens {
                switch token {
                case let .byte(byte): prefix.append(byte)
                case .slash:
                    prefix.append(0x2F)
                    skippedComponents += 1
                    skippedBytes = prefix.count
                default: isLiteral = false
                }
                if !isLiteral { break }
            }
        } else {
            isLiteral = false
        }
        let firstChunkCount = Int(chunkBounds.count > 1 ? chunkBounds[1] - chunkBounds[0] : 0)
        if leadingGlobstar || isLiteral {
            skippedComponents = 0
            skippedBytes = 0
        } else if skippedComponents > firstChunkCount {
            // The prefix runs into a globstar component (`a/**`): skip only the first chunk.
            skippedComponents = firstChunkCount
            var slashes = 0
            skippedBytes = 0
            for (offset, byte) in prefix.enumerated() where byte == 0x2F {
                slashes += 1
                if slashes == firstChunkCount { skippedBytes = offset + 1; break }
            }
        }
        // The literal suffix, after the last other token (none after a trailing globstar); a slash next to a
        // globstar is dropped (zero components leave it out).
        var suffix: [UInt8] = []
        if !trailingGlobstar && !isLiteral {
            var reversed: [UInt8] = []
            for token in tokens.reversed() {
                if case let .byte(byte) = token { reversed.append(byte) } else if case .slash = token {
                    reversed.append(0x2F)
                } else { break }
            }
            while reversed.last == 0x2F { reversed.removeLast() }
            suffix = reversed.reversed()
        }
        prefixCount = prefix.count
        bytes.insert(contentsOf: prefix, at: 0)
        // Literal offsets move by the prefix's length.
        let shift = Int32(prefix.count)
        for i in atoms.indices where atoms[i].kind == .literal { atoms[i].start += shift }
        for i in segments.indices where segments[i].literalCount >= 0 { segments[i].literalStart += shift }
        for i in components.indices { components[i].literalStart += shift }
        suffixStart = bytes.count
        suffixCount = suffix.count
        bytes.append(contentsOf: suffix)
        minimumByteCount = isLiteral ? prefix.count : prefix.count + suffix.count
        var chunkLiterals: [(start: Int32, count: Int32)] = []
        for chunk in 0..<(chunkBounds.count - 1) {
            let chunkComponents = components[Int(chunkBounds[chunk])..<Int(chunkBounds[chunk + 1])]
            guard chunkComponents.allSatisfy({ $0.kind == .literal }) else {
                chunkLiterals.append((0, -1))
                continue
            }
            let start = bytes.count
            for (offset, component) in chunkComponents.enumerated() {
                if offset > 0 { bytes.append(0x2F) }
                let literal = Int(component.literalStart)..<Int(component.literalStart + component.literalCount)
                bytes.append(contentsOf: bytes[literal])
            }
            chunkLiterals.append((Int32(start), Int32(bytes.count - start)))
        }
        self.chunkLiterals = chunkLiterals

        self.bytes = bytes
        self.atoms = atoms
        self.segments = segments
        self.components = components
        self.classes = classes
        self.scalarRanges = scalarRanges
        self.chunkBounds = chunkBounds
        self.leadingGlobstar = leadingGlobstar
        self.trailingGlobstar = trailingGlobstar
        self.isLiteral = isLiteral
        self.skippedComponents = skippedComponents
        self.skippedBytes = skippedBytes
    }

    /// As `ArchivePath.normalized`: leading `/` and `./` dropped, then one trailing `/`.
    static func normalized(_ name: [UInt8]) -> [UInt8] {
        var start = 0
        while true {
            if start < name.count, name[start] == 0x2F {
                start += 1
            } else if name.count - start >= 2, name[start] == 0x2E, name[start + 1] == 0x2F {
                start += 2
            } else {
                break
            }
        }
        var end = name.count
        if end > start, name[end - 1] == 0x2F { end -= 1 }
        return Array(name[start..<end])
    }

    private static func compileComponent(_ part: [Token], bytes: inout [UInt8], atoms: inout [Atom], segments: inout [Segment]) -> Component {
        let leadingStar = part.first.map { if case .star = $0 { true } else { false } } ?? false
        let trailingStar = part.last.map { if case .star = $0 { true } else { false } } ?? false
        let hasWildcard = part.contains { if case .byte = $0 { false } else { true } }
        if !hasWildcard {
            let start = Int32(bytes.count)
            for case let .byte(byte) in part { bytes.append(byte) }
            return Component(kind: .literal, leadingStar: false, trailingStar: false, literalStart: start,
                             literalCount: Int32(bytes.count) - start, segmentStart: 0, segmentEnd: 0)
        }
        let onlyStars = part.allSatisfy { if case .star = $0 { true } else { false } }
        if onlyStars {
            return Component(kind: .anyRun, leadingStar: true, trailingStar: true, literalStart: 0, literalCount: 0,
                             segmentStart: 0, segmentEnd: 0)
        }
        let segmentStart = Int32(segments.count)
        var current: [Token] = []
        func flush() {
            guard !current.isEmpty else { return }
            let atomStart = Int32(atoms.count)
            var literalOpen = false
            for token in current {
                switch token {
                case let .byte(byte):
                    if !literalOpen {
                        atoms.append(Atom(kind: .literal, start: Int32(bytes.count), count: 0))
                        literalOpen = true
                    }
                    bytes.append(byte)
                    atoms[atoms.count - 1].count += 1
                case .anyScalar:
                    atoms.append(Atom(kind: .anyScalar, start: 0, count: 0))
                    literalOpen = false
                case let .charClass(index):
                    atoms.append(Atom(kind: .charClass, start: Int32(index), count: 0))
                    literalOpen = false
                default: break
                }
            }
            let atomEnd = Int32(atoms.count)
            let literal = atomEnd - atomStart == 1 && atoms[Int(atomStart)].kind == .literal
            segments.append(Segment(atomStart: atomStart, atomEnd: atomEnd,
                                    literalStart: literal ? atoms[Int(atomStart)].start : 0,
                                    literalCount: literal ? atoms[Int(atomStart)].count : -1))
            current.removeAll()
        }
        for token in part {
            if case .star = token { flush() } else { current.append(token) }
        }
        flush()
        return Component(kind: .pattern, leadingStar: leadingStar, trailingStar: trailingStar, literalStart: 0,
                         literalCount: 0, segmentStart: segmentStart, segmentEnd: Int32(segments.count))
    }

    /// A bracket expression from just after `[`, as BSD `fnmatch`'s `rangematch` reads one, and the index after it;
    /// `nil` if it isn't closed (the `[` is then literal).
    private static func parseClass(_ source: [UInt8], from start: Int, ranges: inout [ClosedRange<UInt32>]) -> (CharClass, next: Int)? {
        let firstRange = ranges.count
        guard let parsed = parseClassMembers(source, from: start, ranges: &ranges) else {
            ranges.removeSubrange(firstRange...)
            return nil
        }
        return parsed
    }

    private static func parseClassMembers(_ source: [UInt8], from start: Int, ranges: inout [ClosedRange<UInt32>]) -> (CharClass, next: Int)? {
        var charClass = CharClass(low: 0, high: 0, negated: false, rangeStart: Int32(ranges.count), rangeEnd: 0)
        var index = start
        if index < source.count, source[index] == 0x21 || source[index] == 0x5E {
            charClass.negated = true
            index += 1
        }
        let origin = index
        func add(_ lower: UInt32, _ upper: UInt32) {
            guard lower <= upper else { return }
            if lower < 128 {
                for value in lower...min(upper, 127) {
                    if value < 64 { charClass.low |= 1 << UInt64(value) } else { charClass.high |= 1 << UInt64(value - 64) }
                }
            }
            if upper >= 128 { ranges.append(max(lower, 128)...upper) }
        }
        // Darwin's `fnmatch` stops reading members at an unescaped `/` (a name's byte matched only by those before
        // it; a negated class then matches nothing), and still ends the class at its `]`.
        var reachedSlash = false
        while true {
            if index < source.count, source[index] == 0x5D, index > origin {
                index += 1
                break
            }
            guard index < source.count else { return nil }
            if source[index] == 0x2F, !reachedSlash {
                reachedSlash = true
                if charClass.negated {
                    charClass.negated = false
                    charClass.low = 0
                    charClass.high = 0
                    ranges.removeSubrange(Int(charClass.rangeStart)...)
                }
            }
            if source[index] == 0x5C { index += 1 }
            guard index < source.count else { return nil }
            let (lower, length) = decodeScalar(source, at: index)
            index += length
            if index + 1 < source.count, source[index] == 0x2D, source[index + 1] != 0x5D {
                index += 1
                if source[index] == 0x5C { index += 1 }
                guard index < source.count else { return nil }
                let (upper, upperLength) = decodeScalar(source, at: index)
                index += upperLength
                if !reachedSlash { add(lower, upper) }
            } else if !reachedSlash {
                add(lower, lower)
            }
        }
        charClass.rangeEnd = Int32(ranges.count)
        return (charClass, index)
    }

    /// The scalar at `index` (lenient: a byte that doesn't start a whole scalar is one unit of its own).
    private static func decodeScalar(_ source: [UInt8], at index: Int) -> (UInt32, Int) {
        scalar(source.span.bytes, at: index, end: source.count)
    }

    // MARK: Matching

    /// Whether `name` (normalized) matches.
    package func matches(_ name: RawSpan) -> Bool {
        match(name, SIMDSearch.self)
    }

    /// As ``matches(_:)``, with byte-at-a-time compares and scans: the benchmarks' comparison.
    @inline(never)
    package func matchesScalar(_ name: RawSpan) -> Bool {
        match(name, ScalarSearch.self)
    }

    @inline(__always)
    func match<S: GlobSearch>(_ name: RawSpan, _ search: S.Type) -> Bool {
        let count = name.byteCount
        if count < minimumByteCount { return false }
        let literals = bytes.span.bytes
        if prefixCount > 0, !S.equal(name, at: 0, literals, prefix: 0, count: prefixCount) { return false }
        if suffixCount > 0, !S.equal(name, at: count &- suffixCount, literals, prefix: suffixStart, count: suffixCount) {
            return false
        }
        if isLiteral { return count == prefixCount }
        return matchChunks(name, literals, search)
    }

    @inline(never)
    func matchChunks<S: GlobSearch>(_ name: RawSpan, _ literals: RawSpan, _ search: S.Type) -> Bool {
        let count = name.byteCount
        let bounds = chunkBounds.span
        let chunkCount = bounds.count &- 1
        if chunkCount == 0 { return true } // `**`
        var chunk = 0
        // The slash after the last chunk placed; -1 before any.
        var cursor = -1
        if !leadingGlobstar {
            let first = Int(bounds[0])
            let componentEnd = Int(bounds[1])
            let end: Int
            if first &+ skippedComponents == componentEnd {
                end = skippedBytes &- 1
            } else {
                end = matchChunk(name, literals, from: first &+ skippedComponents, to: componentEnd, at: skippedBytes, search)
                if end < 0 { return false }
            }
            if chunkCount == 1, !trailingGlobstar { return end == count }
            if end >= count { return false }
            cursor = end
            chunk = 1
        }
        let middleEnd = trailingGlobstar ? chunkCount : chunkCount &- 1
        while chunk < middleEnd {
            var start = cursor &+ 1
            let first = Int(bounds[chunk])
            let componentEnd = Int(bounds[chunk &+ 1])
            let literal = chunkLiterals.span[chunk]
            if literal.count > 0 {
                // All literal: the leftmost occurrence that starts and ends at component boundaries.
                let needle = literals.extracting(Int(literal.start)..<(Int(literal.start) &+ Int(literal.count)))
                var from = start
                while true {
                    guard let offset = S.find(needle, in: name, from: from) else { return false }
                    let end = offset &+ Int(literal.count)
                    if offset == start || name.byte(at: offset &- 1) == 0x2F, end == count || name.byte(at: end) == 0x2F {
                        cursor = end
                        break
                    }
                    from = offset &+ 1
                }
                if cursor >= count { return false }
                chunk &+= 1
                continue
            }
            while true {
                let end = matchChunk(name, literals, from: first, to: componentEnd, at: start, search)
                if end >= 0 {
                    cursor = end
                    break
                }
                guard let slash = S.firstSlash(name, from: start) else { return false }
                start = slash &+ 1
            }
            if cursor >= count { return false }
            chunk &+= 1
        }
        if trailingGlobstar { return true }
        // The last chunk, anchored at the end: its first component starts after the slash before its own.
        let first = Int(bounds[chunkCount &- 1])
        let componentEnd = Int(bounds[chunkCount])
        let lowest = cursor &+ 1
        var position = count
        for _ in 0..<(componentEnd &- first &- 1) {
            guard let slash = S.lastSlash(name, before: position, notBefore: lowest) else { return false }
            position = slash
        }
        let start: Int = if let slash = S.lastSlash(name, before: position, notBefore: max(cursor, 0)) {
            slash &+ 1
        } else {
            0
        }
        if start < lowest { return false }
        return matchChunk(name, literals, from: first, to: componentEnd, at: start, search) == count
    }

    /// Components `first..<end` from `start` (a component's start): the end of the last (a slash or the name's end),
    /// or -1.
    @inline(__always)
    func matchChunk<S: GlobSearch>(_ name: RawSpan, _ literals: RawSpan, from first: Int, to end: Int, at start: Int,
                                   _ search: S.Type) -> Int {
        let count = name.byteCount
        var position = start
        var index = first
        while true {
            let componentEnd = S.firstSlash(name, from: position) ?? count
            if !matchComponent(index, name, literals, from: position, to: componentEnd, search) { return -1 }
            index &+= 1
            if index == end { return componentEnd }
            if componentEnd == count { return -1 }
            position = componentEnd &+ 1
        }
    }

    @inline(__always)
    func matchComponent<S: GlobSearch>(_ index: Int, _ name: RawSpan, _ literals: RawSpan, from start: Int, to end: Int,
                                       _ search: S.Type) -> Bool {
        let component = components.span[index]
        switch component.kind {
        case .anyRun:
            return true
        case .literal:
            let length = Int(component.literalCount)
            return end &- start == length && S.equal(name, at: start, literals, prefix: Int(component.literalStart), count: length)
        case .pattern:
            return matchPattern(component, name, literals, from: start, to: end, search)
        }
    }

    @inline(never)
    func matchPattern<S: GlobSearch>(_ component: Component, _ name: RawSpan, _ literals: RawSpan, from start: Int,
                                     to end: Int, _ search: S.Type) -> Bool {
        let segments = segments.span
        var first = Int(component.segmentStart)
        var last = Int(component.segmentEnd)
        var low = start
        var high = end
        if !component.leadingStar {
            low = matchForward(segments[first], name, literals, at: start, end: end, search)
            if low < 0 { return false }
            first &+= 1
            if !component.trailingStar, first == last { return low == end }
        }
        if !component.trailingStar {
            high = matchBackward(segments[last &- 1], name, literals, end: end, lowest: low, search)
            if high < 0 { return false }
            last &-= 1
        }
        while first < last {
            let segment = segments[first]
            if segment.literalCount >= 0 {
                let length = Int(segment.literalCount)
                guard high &- low >= length,
                      let offset = S.find(literals.extracting(Int(segment.literalStart)..<(Int(segment.literalStart) &+ length)),
                                          in: name.extracting(0..<high), from: low)
                else { return false }
                low = offset &+ length
            } else {
                var position = low
                while true {
                    let next = matchForward(segment, name, literals, at: position, end: high, search)
                    if next >= 0 {
                        low = next
                        break
                    }
                    if position >= high { return false }
                    // A scalar at a time: a segment never starts inside one.
                    position &+= Self.scalarLength(name, at: position, end: high)
                }
            }
            first &+= 1
        }
        return true
    }

    /// The end of `segment` matched from `start`, or -1.
    @inline(__always)
    func matchForward<S: GlobSearch>(_ segment: Segment, _ name: RawSpan, _ literals: RawSpan, at start: Int, end: Int,
                                     _ search: S.Type) -> Int {
        let atoms = atoms.span
        var position = start
        for index in Int(segment.atomStart)..<Int(segment.atomEnd) {
            let atom = atoms[index]
            switch atom.kind {
            case .literal:
                let length = Int(atom.count)
                if end &- position < length || !S.equal(name, at: position, literals, prefix: Int(atom.start), count: length) {
                    return -1
                }
                position &+= length
            case .anyScalar:
                if position >= end { return -1 }
                position &+= Self.scalarLength(name, at: position, end: end)
            case .charClass:
                if position >= end { return -1 }
                let (value, length) = Self.scalar(name, at: position, end: end)
                if !contains(classes.span[Int(atom.start)], value) { return -1 }
                position &+= length
            }
        }
        return position
    }

    /// The start of `segment` matched backwards to `end`, no lower than `lowest`, or -1.
    @inline(__always)
    func matchBackward<S: GlobSearch>(_ segment: Segment, _ name: RawSpan, _ literals: RawSpan, end: Int, lowest: Int,
                                      _ search: S.Type) -> Int {
        let atoms = atoms.span
        var position = end
        var index = Int(segment.atomEnd)
        while index > Int(segment.atomStart) {
            index &-= 1
            let atom = atoms[index]
            switch atom.kind {
            case .literal:
                let length = Int(atom.count)
                if position &- lowest < length || !S.equal(name, at: position &- length, literals, prefix: Int(atom.start), count: length) {
                    return -1
                }
                position &-= length
            case .anyScalar:
                if position <= lowest { return -1 }
                position &-= Self.scalarLengthBackward(name, before: position, lowest: lowest)
            case .charClass:
                if position <= lowest { return -1 }
                let length = Self.scalarLengthBackward(name, before: position, lowest: lowest)
                if !contains(classes.span[Int(atom.start)], Self.scalar(name, at: position &- length, end: position).0) { return -1 }
                position &-= length
            }
        }
        return position
    }

    @inline(__always)
    func contains(_ charClass: CharClass, _ value: UInt32) -> Bool {
        var found: Bool
        if value < 64 {
            found = charClass.low & (1 &<< UInt64(value)) != 0
        } else if value < 128 {
            found = charClass.high & (1 &<< UInt64(value &- 64)) != 0
        } else {
            found = false
            let ranges = scalarRanges.span
            for index in Int(charClass.rangeStart)..<Int(charClass.rangeEnd) where ranges[index].contains(value) {
                found = true
                break
            }
        }
        // `/` never matches (components hold none; kept for clarity).
        return found != charClass.negated && value != 0x2F
    }

    /// The byte length of the scalar at `index`, before `end`: a byte that doesn't start a whole scalar is one.
    @inline(__always)
    static func scalarLength(_ name: RawSpan, at index: Int, end: Int) -> Int {
        let lead = name.byte(at: index)
        if lead < 0x80 { return 1 }
        return scalar(name, at: index, end: end).1
    }

    /// The scalar at `index` and its byte length; an invalid sequence is its first byte, valued past every scalar.
    @inline(__always)
    static func scalar(_ name: RawSpan, at index: Int, end: Int) -> (UInt32, Int) {
        let lead = name.byte(at: index)
        if lead < 0x80 { return (UInt32(lead), 1) }
        let invalid = (0x11_0000 &+ UInt32(lead), 1)
        let length = lead >= 0xF0 ? (lead <= 0xF4 ? 4 : 0) : lead >= 0xE0 ? 3 : lead >= 0xC2 ? 2 : 0
        guard length > 0, end &- index >= length else { return invalid }
        var value = UInt32(lead) & (0x7F &>> UInt32(length))
        for offset in 1..<length {
            let byte = name.byte(at: index &+ offset)
            guard byte & 0xC0 == 0x80 else { return invalid }
            value = value &<< 6 | UInt32(byte & 0x3F)
        }
        return (value, length)
    }

    /// The length of the scalar ending at `end`, as forward decoding would find it (one byte where they'd disagree).
    @inline(__always)
    static func scalarLengthBackward(_ name: RawSpan, before end: Int, lowest: Int) -> Int {
        if name.byte(at: end &- 1) < 0x80 { return 1 }
        var start = end &- 1
        while start > lowest, end &- start < 4, name.byte(at: start) & 0xC0 == 0x80 {
            start &-= 1
        }
        return scalar(name, at: start, end: end).1 == end &- start ? end &- start : 1
    }
}

private extension RawSpan {
    @inline(__always)
    func byte(at offset: Int) -> UInt8 { load(fromByteOffset: offset, as: UInt8.self) }
}

// MARK: Compares and scans

/// The compares and scans a match makes, in two forms the benchmarks compare.
package protocol GlobSearch {
    /// Whether `name`'s `count` bytes at `offset` equal `literals`' at `prefix`.
    static func equal(_ name: RawSpan, at offset: Int, _ literals: RawSpan, prefix: Int, count: Int) -> Bool
    /// The first `/` at or after `start`.
    static func firstSlash(_ name: RawSpan, from start: Int) -> Int?
    /// The last `/` in `lowest..<end`.
    static func lastSlash(_ name: RawSpan, before end: Int, notBefore lowest: Int) -> Int?
    /// The first occurrence of `needle` at or after `start`.
    static func find(_ needle: RawSpan, in name: RawSpan, from start: Int) -> Int?
}

/// Bytes' 16-byte compares and scans.
package enum SIMDSearch: GlobSearch {
    @inline(__always)
    package static func equal(_ name: RawSpan, at offset: Int, _ literals: RawSpan, prefix: Int, count: Int) -> Bool {
        name.extracting(offset..<(offset &+ count)).bytesEqual(literals.extracting(prefix..<(prefix &+ count)))
    }

    @inline(__always)
    package static func firstSlash(_ name: RawSpan, from start: Int) -> Int? {
        name.firstByteOffset(where: { $0.matching(0x2F) }, from: start)
    }

    /// Bytes has no backward scan: 16 bytes at a time from the end, the highest matching lane (a candidate for Bytes'
    /// `ByteScan`, beside `firstByteOffset(where:)`).
    @inline(__always)
    package static func lastSlash(_ name: RawSpan, before end: Int, notBefore lowest: Int) -> Int? {
        var end = end
        let slash = SIMD16<UInt8>(repeating: 0x2F)
        while end &- lowest >= 16 {
            let lanes = ByteMatches(name.load(fromByteOffset: end &- 16, as: SIMD16<UInt8>.self) .== slash).nibbleMask
            if lanes != 0 { return end &- 16 &+ ((63 &- lanes.leadingZeroBitCount) &>> 2) }
            end &-= 16
        }
        guard end > lowest else { return nil }
        if end >= 16 {
            // The 16 bytes ending at `end`, lanes below `lowest` cleared (`end - lowest` < 16 lanes kept).
            var lanes = ByteMatches(name.load(fromByteOffset: end &- 16, as: SIMD16<UInt8>.self) .== slash).nibbleMask
            lanes &= ~0 &<< UInt64((16 &- (end &- lowest)) &<< 2)
            return lanes == 0 ? nil : end &- 16 &+ ((63 &- lanes.leadingZeroBitCount) &>> 2)
        }
        while end > lowest {
            end &-= 1
            if name.byte(at: end) == 0x2F { return end }
        }
        return nil
    }

    @inline(__always)
    package static func find(_ needle: RawSpan, in name: RawSpan, from start: Int) -> Int? {
        name.firstByteOffset(of: needle, from: start)
    }
}

/// A byte at a time.
package enum ScalarSearch: GlobSearch {
    @inline(__always)
    package static func equal(_ name: RawSpan, at offset: Int, _ literals: RawSpan, prefix: Int, count: Int) -> Bool {
        for index in 0..<count where name.byte(at: offset &+ index) != literals.byte(at: prefix &+ index) {
            return false
        }
        return true
    }

    @inline(__always)
    package static func firstSlash(_ name: RawSpan, from start: Int) -> Int? {
        var index = start
        while index < name.byteCount {
            if name.byte(at: index) == 0x2F { return index }
            index &+= 1
        }
        return nil
    }

    @inline(__always)
    package static func lastSlash(_ name: RawSpan, before end: Int, notBefore lowest: Int) -> Int? {
        var index = end
        while index > lowest {
            index &-= 1
            if name.byte(at: index) == 0x2F { return index }
        }
        return nil
    }

    @inline(__always)
    package static func find(_ needle: RawSpan, in name: RawSpan, from start: Int) -> Int? {
        let length = needle.byteCount
        var offset = start
        while offset &+ length <= name.byteCount {
            if equal(name, at: offset, needle, prefix: 0, count: length) { return offset }
            offset &+= 1
        }
        return nil
    }
}

// MARK: Many globs

/// Globs matched together: each name is tested only against the globs its last two bytes allow (those with a literal
/// suffix of at least two bytes, bucketed by them) and the globs without such a suffix.
package struct GlobSet: Sendable {
    package let globs: [Glob]
    /// `bucketStarts[key]..<bucketStarts[key + 1]` in `bucketed`: glob indices, ascending.
    let bucketStarts: [Int32]
    let bucketed: [Int32]
    /// Globs without a 2-byte literal suffix, ascending.
    let unkeyed: [Int32]

    static let bucketBits = 10

    @inline(__always)
    static func key(_ penultimate: UInt8, _ last: UInt8) -> Int {
        // Parenthesized: `&>>` binds tighter than `&*`.
        Int(((UInt32(penultimate) &<< 8 | UInt32(last)) &* 0x9E37_79B1) &>> UInt32(32 &- bucketBits))
    }

    /// Compiles `patterns`, in order: ``firstMatch(_:)`` answers the lowest index.
    package init(_ patterns: [[UInt8]]) {
        globs = patterns.map { Glob($0) }
        var keys: [Int] = []
        var unkeyed: [Int32] = []
        var counts = [Int32](repeating: 0, count: (1 << Self.bucketBits) + 1)
        for (index, glob) in globs.enumerated() {
            if glob.suffixCount >= 2 || (glob.isLiteral && glob.prefixCount >= 2) {
                let end = glob.isLiteral ? glob.prefixCount : glob.suffixStart + glob.suffixCount
                let key = Self.key(glob.bytes[end - 2], glob.bytes[end - 1])
                keys.append(key)
                counts[key + 1] += 1
            } else {
                keys.append(-1)
                unkeyed.append(Int32(index))
            }
        }
        for key in 0..<(1 << Self.bucketBits) { counts[key + 1] += counts[key] }
        var fill = counts
        var bucketed = [Int32](repeating: 0, count: Int(counts[1 << Self.bucketBits]))
        for (index, key) in keys.enumerated() where key >= 0 {
            bucketed[Int(fill[key])] = Int32(index)
            fill[key] += 1
        }
        bucketStarts = counts
        self.bucketed = bucketed
        self.unkeyed = unkeyed
    }

    /// The index of the first glob `name` (normalized) matches, or `nil`.
    package func firstMatch(_ name: RawSpan) -> Int? {
        let globs = globs.span
        var found = Int.max
        let count = name.byteCount
        if count >= 2 {
            let key = Self.key(name.byte(at: count &- 2), name.byte(at: count &- 1))
            let starts = bucketStarts.span
            let bucketed = bucketed.span
            for slot in Int(starts[key])..<Int(starts[key &+ 1]) {
                let index = Int(bucketed[slot])
                if globs[index].matches(name) {
                    found = index
                    break
                }
            }
        }
        let unkeyed = unkeyed.span
        for slot in 0..<unkeyed.count {
            let index = Int(unkeyed[slot])
            if index > found { break }
            if globs[index].matches(name) {
                found = index
                break
            }
        }
        return found == Int.max ? nil : found
    }
}
