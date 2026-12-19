import Benchmark
import Bytes
import BytesTestSupport

// Scanning and comparing bytes 16 at a time (`ByteScan.swift`, `RawSpan`'s match length and pattern search), each
// against the loop a user writes without them. Each iteration repeats the operation 16 times, so a sample is well over
// 100 K instructions (one 64 KB scan is about 20 K): divide by 16 for one.

let scanRepeats = 16

/// 64 KB of bytes from 1 to 255 with one 0 at the end: a C string's NUL, found last.
let terminated = Lazy {
    var bytes = randomBuffer(byteCount: 64 << 10).map { $0 | 1 }
    bytes[bytes.count - 1] = 0
    return bytes
}

/// 1,000 strings of 64 bytes (MQTT topic names): none has a wildcard, so every byte is tested.
let topics = Lazy {
    (0..<1_000).map { index in Array(("sensors/building-\(index % 12)/floor-\(index % 30)/" + String(repeating: "a", count: 64)).utf8.prefix(64)) }
}

/// ASCII text of 64 KB (in L1) and 1 MB (in L2), every byte tested; and 64 KB with a 0xFF (not ASCII, not UTF-8)
/// at 1 KB, for checks that stop early.
let ascii64K = Lazy { randomBuffer(byteCount: 64 << 10).map { $0 & 0x7F } }
let ascii1M = Lazy { randomBuffer(byteCount: 1 << 20).map { $0 & 0x7F } }
/// 4,096 ASCII strings of 16 to 256 bytes (names, header values, paths) laid end to end in one buffer, and where each
/// ends: every path below 16 bytes up to the 128-byte passes, mixed so their branches mispredict as they would.
let asciiStrings = Lazy {
    let lengths = pseudoRandomLengths(in: 16...256, seed: 11)
    let ends = lengths.reduce(into: [Int]()) { $0.append(($0.last ?? 0) + $1) }
    return (bytes: randomBuffer(byteCount: ends.last!).map { $0 & 0x7F }, ends: ends)
}

let asciiEarlyFailure = Lazy {
    var bytes = ascii64K.value
    bytes[1 << 10] = 0xFF
    return bytes
}

/// UTF-8 that isn't all ASCII, 64 KB of each: ASCII with an é (two bytes) every 100 bytes, as most European languages
/// are written; all 漢 (three bytes), as Chinese and Japanese are; ASCII with an é in the last two bytes, where the
/// standard library validates every byte one at a time.
let latin64K = Lazy {
    var bytes = ascii64K.value
    for offset in stride(from: 98, to: bytes.count - 1, by: 100) { bytes[offset] = 0xC3; bytes[offset + 1] = 0xA9 }
    return bytes
}

let cjk64K = Lazy { Array(String(repeating: "漢", count: (64 << 10) / 3).utf8) }
let asciiThenAccent64K = Lazy {
    var bytes = ascii64K.value
    bytes[bytes.count - 2] = 0xC3
    bytes[bytes.count - 1] = 0xA9
    return bytes
}

/// `asciiStrings` with an é in the middle of each.
let accentedStrings = Lazy {
    var strings = asciiStrings.value
    var start = 0
    for end in strings.ends {
        let middle = (start + end) / 2
        strings.bytes[middle] = 0xC3
        strings.bytes[middle + 1] = 0xA9
        start = end
    }
    return strings
}

/// 1,000 pairs of equal 64-byte strings, in separate arrays (copied by `map`: `Array(array)` would share the storage,
/// and `==` returns at once for identical storage): the comparison reads every byte.
let equalPairs = Lazy { topics.value.map { ($0, $0.map(\.self)) } }

/// Match candidates as a compressor's match finder sees them: pairs of offsets in one buffer whose bytes agree for
/// 3 to 258 bytes, then differ (DEFLATE's lengths), each pair in its own 532 bytes.
struct MatchCandidates {
    var window: [UInt8]
    var pairs: [(first: Int, second: Int)] = []
    var lengths: [Int] = []

    init() {
        let lengths = pseudoRandomLengths(in: 3...258, seed: 7).prefix(1_000)
        window = randomBuffer(byteCount: lengths.count * 532 + 16)
        for (index, length) in lengths.enumerated() {
            let first = index * 532, second = first + 266
            for offset in 0..<length {
                window[second + offset] = window[first + offset]
            }
            window[second + length] = window[first + length] ^ 1
            pairs.append((first, second))
            self.lengths.append(length)
        }
    }
}

let matchCandidates = Lazy { MatchCandidates() }

/// 64 KB with a 4-byte marker only at its end.
let markerHaystack = Lazy {
    var bytes = randomBuffer(byteCount: 64 << 10).map { $0 & 0x7F }
    bytes.replaceSubrange((bytes.count - 4)..., with: [0xFF, 0xD8, 0xFF, 0xE0])
    return bytes
}

/// The pattern the candidate-dense haystacks hide: its first and last bytes are their filler, so offsets match those
/// and fail on the middle two.
let candidateMarker: Byte4 = [0x41, 0x43, 0x43, 0x41]

/// 64 KB in which every offset is a candidate for ``candidateMarker`` (all its first and last byte), the marker last.
let allCandidates = Lazy {
    var bytes = [UInt8](repeating: 0x41, count: 64 << 10)
    bytes.replaceSubrange((bytes.count - 4)..., with: [0x41, 0x43, 0x43, 0x41])
    return bytes
}

/// 64 KB of random `A`s and `B`s, a quarter of offsets a candidate for ``candidateMarker`` (an `A` with an `A` three
/// bytes on), the marker last.
let quarterCandidates = Lazy {
    var bytes = randomBuffer(byteCount: 64 << 10).map { 0x41 &+ ($0 & 1) }
    bytes.replaceSubrange((bytes.count - 4)..., with: [0x41, 0x43, 0x43, 0x41])
    return bytes
}

/// ``allCandidates`` and ``quarterCandidates`` reversed: the marker first, for the backward search.
let allCandidatesReversed = Lazy { Array(allCandidates.value.reversed()) }
let quarterCandidatesReversed = Lazy { Array(quarterCandidates.value.reversed()) }

// The workloads, `@inline(never)` so each is one function to read with Tools/loops.

@inline(never)
func firstZeroByLanes(_ bytes: RawSpan) -> Int? {
    bytes.firstByteOffset { $0.matching(0) }
}

@inline(never)
func firstZeroByByte(_ bytes: RawSpan) -> Int? {
    for offset in 0..<bytes.byteCount where bytes.load(fromByteOffset: offset, as: UInt8.self) == 0 {
        return offset
    }
    return nil
}

@inline(never)
func countWildcardsByLanes(_ topics: [[UInt8]]) -> Int {
    var count = 0
    for topic in topics where topic.span.bytes.containsByte(where: { $0.matching(UInt8(ascii: "+")) | $0.matching(UInt8(ascii: "#")) }) {
        count &+= 1
    }
    return count
}

@inline(never)
func countWildcardsByByte(_ topics: [[UInt8]]) -> Int {
    var count = 0
    for topic in topics where topic.contains(where: { $0 == UInt8(ascii: "+") || $0 == UInt8(ascii: "#") }) {
        count &+= 1
    }
    return count
}

@inline(never)
func countEqualByLanes(_ pairs: [([UInt8], [UInt8])]) -> Int {
    var count = 0
    for (a, b) in pairs where a.span.bytes.bytesEqual(b.span.bytes) {
        count &+= 1
    }
    return count
}

@inline(never)
func countEqualByArray(_ pairs: [([UInt8], [UInt8])]) -> Int {
    var count = 0
    for (a, b) in pairs where a == b {
        count &+= 1
    }
    return count
}

@inline(never)
func sumMatchLengths(_ candidates: MatchCandidates) -> Int {
    let window = candidates.window.span.bytes
    var sum = 0
    for (first, second) in candidates.pairs {
        sum &+= window.commonPrefixLength(at: first, and: second, maxLength: 258)
    }
    return sum
}

@inline(never)
func sumMatchLengthsUnchecked(_ candidates: MatchCandidates) -> Int {
    let window = candidates.window.span.bytes
    var sum = 0
    for (first, second) in candidates.pairs {
        // Unsafe: unchecked loads. Safe: each pair's offsets have 266 bytes after them in the window (at least 258,
        // the longest match), by construction.
        sum &+= unsafe window.unsafeCommonPrefixLength(at: first, and: second, maxLength: 258)
    }
    return sum
}

@inline(never)
func findMarker(_ bytes: RawSpan) -> Int? {
    bytes.firstByteOffset(of: 0xFF_D8_FF_E0 as Byte4)
}

@inline(never)
func findMarkerByLoad(_ bytes: RawSpan) -> Int? {
    for offset in 0...(bytes.byteCount - 4) where bytes.load(fromByteOffset: offset, as: UInt32.self, .bigEndian) == 0xFFD8_FFE0 {
        return offset
    }
    return nil
}

@inline(never)
func findCandidateMarker(_ bytes: RawSpan) -> Int? {
    bytes.firstByteOffset(of: candidateMarker)
}

@inline(never)
func findCandidateMarkerBackwards(_ bytes: RawSpan) -> Int? {
    BytesReader(bytes).lastByteOffset(of: candidateMarker)
}

@inline(never)
func isASCIIByLanes(_ bytes: RawSpan) -> Bool {
    !bytes.containsByte(where: { $0.nonASCII })
}

@inline(never)
func isASCII(_ bytes: RawSpan) -> Bool {
    bytes.isASCII
}

/// How many of the strings `check` accepts, each a sub-span of the one buffer.
@inline(__always)
func countAccepted(_ strings: (bytes: [UInt8], ends: [Int]), _ check: (RawSpan) -> Bool) -> Int {
    let all = strings.bytes.span.bytes
    var start = 0, accepted = 0
    for end in strings.ends {
        if check(all.extracting(start..<end)) { accepted &+= 1 }
        start = end
    }
    return accepted
}

/// The standard library's UTF-8 validation, whose ASCII path is the comparison for ASCII text.
@inline(never)
func isUTF8ByStandardLibrary(_ bytes: RawSpan) -> Bool {
    (try? UTF8Span(validating: Span(viewing: bytes))) != nil
}

/// Bytes' UTF-8 validation: ASCII inline, then Keiser and Lemire's lookup algorithm.
@inline(never)
func isUTF8(_ bytes: RawSpan) -> Bool {
    UTF8Span(validating: bytes) != nil
}

/// Newlines and commas, counted together: `countBytes(_:_:)`.
@inline(never)
func countDelimitersByLanes(_ bytes: RawSpan) -> Pair {
    let (newlines, commas) = bytes.countBytes({ $0.matching(0x0A) }, { $0.matching(0x2C) })
    return Pair(newlines, commas)
}

/// Newlines alone: `countBytes(where:)`.
@inline(never)
func countNewlinesByLanes(_ bytes: RawSpan) -> Pair {
    Pair(bytes.countBytes { $0.matching(0x0A) }, 0)
}

/// Newlines and commas a byte at a time, with wrapping adds (which LLVM vectorizes, one counter each).
@inline(never)
func countDelimitersByByte(_ bytes: RawSpan) -> Pair {
    var (newlines, commas) = (0, 0)
    for offset in 0..<bytes.byteCount {
        let byte = bytes.load(fromByteOffset: offset, as: UInt8.self)
        if byte == 0x0A { newlines &+= 1 }
        if byte == 0x2C { commas &+= 1 }
    }
    return Pair(newlines, commas)
}

/// Two counts as one comparable value for `check:`.
struct Pair: Equatable {
    var first: Int, second: Int
    init(_ first: Int, _ second: Int) { (self.first, self.second) = (first, second) }
}

/// `body` 16 times, keeping each result.
@inline(__always)
func repeated<R>(_ body: () -> R) -> R {
    var result = body()
    for _ in 1..<scanRepeats {
        result = body()
        blackHole(result)
    }
    return result
}

func registerScanBenchmarks() {
    let end = (64 << 10) - 1
    register("Scan: first NUL in 64 KB (x16), firstByteOffset(where:)", terminated, check: { $1 == end }) { bytes in
        repeated { firstZeroByLanes(bytes.span.bytes) }
    }
    register("Scan: first NUL in 64 KB (x16), byte loop", terminated, check: { $1 == end }) { bytes in
        repeated { firstZeroByByte(bytes.span.bytes) }
    }
    register("Scan: wildcards in 1,000 × 64 B (x16), containsByte(where:)", topics, check: { $1 == 0 }) { topics in
        repeated { countWildcardsByLanes(topics) }
    }
    register("Scan: wildcards in 1,000 × 64 B (x16), byte loop", topics, check: { $1 == 0 }) { topics in
        repeated { countWildcardsByByte(topics) }
    }
    for (size, fixture) in [("64 KB", ascii64K), ("1 MB", ascii1M)] {
        register("Scan: ASCII validation, \(size) (x16), isASCII", fixture, check: { $1 }) { bytes in
            repeated { isASCII(bytes.span.bytes) }
        }
        register("Scan: ASCII validation, \(size) (x16), containsByte(where: nonASCII)", fixture, check: { $1 }) { bytes in
            repeated { isASCIIByLanes(bytes.span.bytes) }
        }
        register("Scan: ASCII validation, \(size) (x16), UTF8Span(validating:)", fixture, check: { $1 }) { bytes in
            repeated { isUTF8ByStandardLibrary(bytes.span.bytes) }
        }
    }
    let delimiters = { (bytes: [UInt8], counts: Pair) in counts == countDelimitersByByte(bytes.span.bytes) }
    register("Scan: newlines and commas in 1 MB (x16), countBytes(_:_:)", ascii1M, check: delimiters) { bytes in
        repeated { countDelimitersByLanes(bytes.span.bytes) }
    }
    register("Scan: newlines in 1 MB (x16), countBytes(where:)", ascii1M,
             check: { bytes, counts in counts.first == countDelimitersByByte(bytes.span.bytes).first }) { bytes in
        repeated { countNewlinesByLanes(bytes.span.bytes) }
    }
    register("Scan: newlines and commas in 1 MB (x16), byte loop", ascii1M, check: delimiters) { bytes in
        repeated { countDelimitersByByte(bytes.span.bytes) }
    }
    let allStrings =
        { (strings: (bytes: [UInt8], ends: [Int]), accepted: Int) in accepted == strings.ends.count }
    register("Scan: ASCII validation, 4,096 strings of 16-256 B (x16), isASCII", asciiStrings, check: allStrings) { strings in
        repeated { countAccepted(strings) { isASCII($0) } }
    }
    register("Scan: ASCII validation, 4,096 strings of 16-256 B (x16), containsByte(where: nonASCII)", asciiStrings,
             check: allStrings) { strings in
        repeated { countAccepted(strings) { isASCIIByLanes($0) } }
    }
    register("Scan: ASCII validation, 4,096 strings of 16-256 B (x16), UTF8Span(validating:)", asciiStrings,
             check: allStrings) { strings in
        repeated { countAccepted(strings) { isUTF8ByStandardLibrary($0) } }
    }
    register("Scan: ASCII validation, 0xFF at 1 KB of 64 KB (x16), isASCII", asciiEarlyFailure, check: { !$1 }) { bytes in
        repeated { isASCII(bytes.span.bytes) }
    }
    register("Scan: ASCII validation, 0xFF at 1 KB of 64 KB (x16), containsByte(where: nonASCII)", asciiEarlyFailure,
             check: { !$1 }) { bytes in
        repeated { isASCIIByLanes(bytes.span.bytes) }
    }
    register("Scan: ASCII validation, 0xFF at 1 KB of 64 KB (x16), UTF8Span(validating:)", asciiEarlyFailure,
             check: { !$1 }) { bytes in
        repeated { isUTF8ByStandardLibrary(bytes.span.bytes) }
    }
    let utf8Fixtures = [("ASCII", ascii64K), ("é every 100 B", latin64K), ("all 漢", cjk64K), ("ASCII, é at the end", asciiThenAccent64K)]
    for (text, fixture) in utf8Fixtures {
        register("Scan: UTF-8 validation, 64 KB \(text) (x16), Bytes", fixture, check: { $1 }) { bytes in
            repeated { isUTF8(bytes.span.bytes) }
        }
        register("Scan: UTF-8 validation, 64 KB \(text) (x16), standard library", fixture, check: { $1 }) { bytes in
            repeated { isUTF8ByStandardLibrary(bytes.span.bytes) }
        }
    }
    register("Scan: UTF-8 validation, 4,096 strings of 16-256 B with é (x16), Bytes", accentedStrings, check: allStrings) { strings in
        repeated { countAccepted(strings) { isUTF8($0) } }
    }
    register("Scan: UTF-8 validation, 4,096 strings of 16-256 B with é (x16), standard library", accentedStrings,
             check: allStrings) { strings in
        repeated { countAccepted(strings) { isUTF8ByStandardLibrary($0) } }
    }
    register("Scan: 1,000 × 64 B equal (x16), bytesEqual", equalPairs, check: { $1 == 1_000 }) { pairs in
        repeated { countEqualByLanes(pairs) }
    }
    register("Scan: 1,000 × 64 B equal (x16), Array ==", equalPairs, check: { $1 == 1_000 }) { pairs in
        repeated { countEqualByArray(pairs) }
    }
    let lengths = { (candidates: MatchCandidates, sum: Int) in sum == candidates.lengths.reduce(0, +) }
    register("Scan: 1,000 match lengths 3-258 B (x16), commonPrefixLength", matchCandidates, check: lengths) { candidates in
        repeated { sumMatchLengths(candidates) }
    }
    register("Scan: 1,000 match lengths 3-258 B (x16), unsafeCommonPrefixLength", matchCandidates, check: lengths) { candidates in
        repeated { sumMatchLengthsUnchecked(candidates) }
    }
    let markerEnd = (64 << 10) - 4
    register("Scan: 4-byte marker in 64 KB (x16), firstByteOffset(of:)", markerHaystack, check: { $1 == markerEnd }) { bytes in
        repeated { findMarker(bytes.span.bytes) }
    }
    register("Scan: 4-byte marker in 64 KB (x16), RawSpan.load per offset", markerHaystack, check: { $1 == markerEnd }) { bytes in
        repeated { findMarkerByLoad(bytes.span.bytes) }
    }
    // Candidate-dense searches: the rows above have no candidates, so they never reach the per-candidate work.
    register("Scan: 4-byte marker, every offset a candidate, 64 KB (x16), firstByteOffset(of:)", allCandidates,
             check: { $1 == markerEnd }) { bytes in
        repeated { findCandidateMarker(bytes.span.bytes) }
    }
    register("Scan: 4-byte marker, a quarter of offsets candidates, 64 KB (x16), firstByteOffset(of:)", quarterCandidates,
             check: { $1 == markerEnd }) { bytes in
        repeated { findCandidateMarker(bytes.span.bytes) }
    }
    register("Scan: 4-byte marker, every offset a candidate, 64 KB (x16), lastByteOffset(of:)", allCandidatesReversed,
             check: { $1 == 0 }) { bytes in
        repeated { findCandidateMarkerBackwards(bytes.span.bytes) }
    }
    register("Scan: 4-byte marker, a quarter of offsets candidates, 64 KB (x16), lastByteOffset(of:)", quarterCandidatesReversed,
             check: { $1 == 0 }) { bytes in
        repeated { findCandidateMarkerBackwards(bytes.span.bytes) }
    }
}
