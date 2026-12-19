# Base64 decoding ladder: results

Ten decoders of standard Base64 (steps 0, 1, 2, 3, 4a, 4b, 4c, 4d, 5, 6) (RFC 4648, `=` padding, no whitespace, strict: a bad character, wrong length,
misplaced padding, or non-zero unused bits gives `nil`), from the code a competent app developer writes to a hand-written
SIMD kernel, and Foundation's `Data(base64Encoded:)` as a reference. Each step changes one thing from the step before
(two, where the text says so). All ten return the same answer as Foundation (made strict by re-encoding, see the tests)
on random inputs of 0 to 10,001 bytes and on invalid characters at the start, middle, and end.

## Machine and method

- Apple M3 Ultra (`sysctl machdep.cpu.brand_string`), 32 cores, 256 GB, macOS 27.3; one thread; P-core clock 4.014 GHz by `Tools/cpu-probe freq`, about 3.88 GHz effective under the benchmarks (`time -l`: cycles elapsed per second)
  (`Tools/cpu-probe freq`).
- Xcode 27.3, Apple Swift 6.4.4 (`swiftlang-6.4.4.3.6`), `-O` (SwiftPM release), strict memory safety, Swift 6 mode.
- Benchmarks: `swift package --disable-sandbox benchmark baseline update ladder --no-progress`, one run, each row at most
  1 to 2 seconds; baseline `ladder` (slimmed) in both benchmark targets (`Base64Benchmarks`, `ExampleBenchmarks`). Table:
  `Tools/bench-table FastSwiftExamples ladder`. Numbers are the p50.
- One decode = text in, a new `[UInt8]` out (allocation included). 1 MB: 1,048,576 decoded bytes from 1,398,104 characters;
  1 KB: 1,024 decoded bytes from 1,368 characters. Steps 0 to 3 take a `String`; steps 4a to 6 take the characters as
  a `Span<UInt8>`; Foundation takes `Data`.
- GB/s is decoded bytes per second of wall clock. "Instr/char" is instructions per input character (user plus kernel, as
  the plugin counts them, allocation included). "Cycles/char" is wall time x 3.88 GHz / characters: an upper bound for
  the loop, since the allocation and zero-fill (about 9 us at 1 MB) are in it.
- Mallocs are counted in single-threaded benchmarks (`mallocCountTotal`).
- **Numbering.** The old step 4 is now **4a, 4b, 4c** (and 4d, the safe alternative to 4c). Steps 5 and 6 keep their numbers,
  so the ladder is 0, 1, 2, 3, 4a, 4b, 4c (4d beside it), 5, 6. Step 5 is built on 4c.
- Run: `swift build --build-tests && swift test --skip-build` (fast set), `swift package --disable-sandbox benchmark`.
  The ladder's second run re-measured every row; the prose below quotes the first run's figures where it says so, and
  they agree with the tables within a few percent.

## Results

Steps 0 to 3 take a `String`; steps 4a to 6 take the characters as a `Span<UInt8>` (an `[UInt8]`); Foundation takes
`Data`. So the 3 to 4a ratio includes the change of input type, which is the point of 4a (it isolates what
`String.utf8` costs); every other ratio changes one thing. "Vs previous" for 4d is against 4b, and for 5 against 4c.
Cycles/char = wall time x 3.88 GHz (the clock `time -l` counters show, see PIPELINE.md) / characters.

### 1 MB of decoded output (1,398,104 characters)

| Step | Time | GB/s | Instr/char | Cycles/char | Mallocs | vs step 0 | vs previous |
|---|---:|---:|---:|---:|---:|---:|---:|
| 0 Characters, `[Character: UInt8]`, `append` | 37,000 us | 0.03 | 502.8 | 102.7 | 17 | 1x | |
| 1 `utf8` bytes, `[UInt8]` table | 3,383 us | 0.31 | 68.7 | 9.39 | 17 | 10.9x | 10.9x |
| 2 allocate the output once | 2,449 us | 0.43 | 53.6 | 6.80 | 1 | 15.1x | 1.38x |
| 3 no lazy global (literal `InlineArray` table) | 2,288 us | 0.46 | 45.8 | 6.35 | 1 | 16.2x | 1.07x |
| 4a span input, same per-character loop | 1,849 us | 0.57 | 20.7 | 5.13 | 1 | 20.0x | 1.24x |
| 4b groups of 4, one validity check per group, checked subscripts | 537 us | 1.95 | 12.9 | 1.49 | 1 | 68.9x | 3.44x |
| 4c one length check, unchecked loop | 292 us | 3.59 | 6.3 | 0.81 | 1 | 126.7x | 1.84x |
| 4d (safe alternative to 4c) sub-spans per group | 375 us | 2.80 | 8.6 | 1.04 | 1 | 98.7x | 1.43x (vs 4b) |
| 5 arithmetic instead of a table, vectorized | 187 us | 5.61 | 2.4 | 0.52 | 1 | 197.9x | 1.56x (vs 4c) |
| 6 Bytes (hand-written SIMD) | 76 us | 13.80 | 0.8 | 0.21 | 1 | 486.8x | 2.46x |
| Foundation `Data(base64Encoded:)` | 316 us | 3.32 | 8.6 | 0.88 | 2 | 117x | |
| (step 6 into a buffer made once) | 80 us | 13.11 | 0.8 | 0.22 | 1 | 463x | |

### 1 KB of decoded output (1,368 characters)

| Step | Time | GB/s | Instr/char | Cycles/char | Mallocs | vs step 0 | vs previous |
|---|---:|---:|---:|---:|---:|---:|---:|
| 0 | 35.0 us | 0.03 | 495.6 | 99.3 | 7 | 1x | |
| 1 | 3.77 us | 0.27 | 75.3 | 10.7 | 7 | 9.3x | 9.3x |
| 2 | 2.50 us | 0.41 | 55.6 | 7.09 | 1 | 14.0x | 1.51x |
| 3 | 2.35 us | 0.44 | 47.5 | 6.67 | 1 | 14.9x | 1.06x |
| 4a | 1.87 us | 0.55 | 22.7 | 5.32 | 1 | 18.7x | 1.25x |
| 4b | 0.623 us | 1.64 | 14.6 | 1.77 | 1 | 56.2x | 3.01x |
| 4c | 0.368 us | 2.78 | 8.0 | 1.04 | 1 | 95.1x | 1.69x |
| 4d | 0.476 us | 2.15 | 10.2 | 1.35 | 1 | 73.5x | 1.31x (vs 4b) |
| 5 | 0.302 us | 3.39 | 4.4 | 0.86 | 1 | 115.9x | 1.22x (vs 4c) |
| 6 | 0.154 us | 6.65 | 2.2 | 0.44 | 1 | 227x | 1.96x |
| Foundation | 0.409 us | 2.50 | 10.2 | 1.16 | 2 | 85.6x | |
| (step 6 into a buffer made once) | 0.085 us | 12.05 | 1.0 | 0.24 | 0 | 412x | |

(Floor, one allocation filled with a byte: 9 us at 1 MB, 0.08 us at 1 KB.)

**Step 6 into a reused buffer is not slower than step 6.** In the final run it is 80 us against 76 us at 1 MB (an
earlier run had 80 against 75, and a third baseline run 82 against 86): the two rows are the same kernel, differ by
less than the 5 to 10 percent run-to-run drift, and the allocation (9 us floor) is not what limits step 6.
At 1 KB the reused buffer is 1.8x faster (0.085 against 0.154 us) because there the allocation, length checks and tail
group are a visible share of a 0.15 us call.

### Each of the steps the old step 4 combined, in order

| Change | Loop instructions | Time at 1 MB | What it shows |
|---|---:|---:|---|
| 3: `String.utf8`, table, accumulator | 46 per character | 2,288 us | |
| 4a: the same loop over a `Span` | 20.7 per character | 1,849 us | `String.utf8` iteration accounts for about 25 instructions a character, but time improves only 1.24x. Hypothesis (not tested): the rest of the loop, the bit accumulator and the data-dependent "byte ready?" branch, forms a dependency chain that was already the limit |
| 4b: groups of 4, one validity check per group | 52 per group of 4 | 537 us | no accumulator, no per-byte branch; 3.4x; 7 bounds checks per group left |
| 4c: one `precondition`, unchecked loop | 25 per group | 292 us | the 7 checks gone: 1.84x |
| 4d: sub-spans per group (safe) | 35 per group | 375 us | 2 range checks per group left; 1.43x over 4b |

## The code

Each file is in `Sources/Base64Ladder/`; the comment above each function says what changed. (`StaticValues.swift` is the
256-entry literal table for steps 3 to 4d, generated once from the alphabet.)

### Step 0, what people write

```swift
let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

let characterValues: [Character: UInt8] = {
    var values: [Character: UInt8] = [:]
    for (value, character) in alphabet.enumerated() { values[character] = UInt8(value) }
    return values
}()

// Step 0, what people write: walk the String's Characters, look each up in a dictionary, collect bits, append bytes.
@inline(never)
public func decodeStep0(_ string: String) -> [UInt8]? {
    guard string.count % 4 == 0 else { return nil }
    var output: [UInt8] = []
    var bits: UInt32 = 0
    var bitCount = 0
    var padding = 0
    for character in string {
        if character == "=" {
            padding += 1
            continue
        }
        guard padding == 0, let value = characterValues[character] else { return nil }
        bits = bits << 6 | UInt32(value)
        bitCount += 6
        if bitCount >= 8 {
            bitCount -= 8
            output.append(UInt8(truncatingIfNeeded: bits >> UInt32(bitCount)))
        }
    }
    // Strict, as RFC 4648 section 3.5 allows: at most 2 padding characters, and the leftover bits must be zero.
    return padding <= 2 && bits & ((1 << UInt32(bitCount)) - 1) == 0 ? output : nil
}
```

### Step 1, bytes, not Characters

```swift
let byteValues: [UInt8] = {
    var values = [UInt8](repeating: 0xFF, count: 256)
    for (value, byte) in alphabet.utf8.enumerated() { values[Int(byte)] = UInt8(value) }
    return values
}()

// Step 1, bytes, not Characters: the same loop over `utf8`, with a 256-entry array in place of the dictionary.
// No grapheme breaking and no hashing; `=` is byte 61.
@inline(never)
public func decodeStep1(_ string: String) -> [UInt8]? {
    guard string.utf8.count % 4 == 0 else { return nil }
    var output: [UInt8] = []
    var bits: UInt32 = 0
    var bitCount = 0
    var padding = 0
    for byte in string.utf8 {
        if byte == UInt8(ascii: "=") {
            padding += 1
            continue
        }
        let value = byteValues[Int(byte)]
        guard padding == 0, value != 0xFF else { return nil }
        bits = bits << 6 | UInt32(value)
        bitCount += 6
        if bitCount >= 8 {
            bitCount -= 8
            output.append(UInt8(truncatingIfNeeded: bits >> UInt32(bitCount)))
        }
    }
    // Strict, as RFC 4648 section 3.5 allows: at most 2 padding characters, and the leftover bits must be zero.
    return padding <= 2 && bits & ((1 << UInt32(bitCount)) - 1) == 0 ? output : nil
}
```

### Step 2, allocate once

```swift
struct InvalidBase64: Error {}

// Step 2, allocate once: the output's size is known from the input's (3 bytes per 4 characters, less the padding), so
// the array is allocated once at that size and filled in place through an `OutputSpan`. Padding is counted first,
// so the loop sees only data.
@inline(never)
public func decodeStep2(_ string: String) -> [UInt8]? {
    let count = string.utf8.count
    var padding = 0
    for byte in string.utf8.reversed().prefix(2) where byte == UInt8(ascii: "=") { padding += 1 }
    guard count % 4 == 0 else { return nil }
    let characterCount = count - padding
    return try? [UInt8](capacity: characterCount * 6 / 8) { (output: inout OutputSpan<UInt8>) throws(InvalidBase64) in
        var bits: UInt32 = 0
        var bitCount = 0
        for byte in string.utf8.prefix(characterCount) {
            let value = byteValues[Int(byte)]
            guard value != 0xFF else { throw InvalidBase64() }
            bits = bits << 6 | UInt32(value)
            bitCount += 6
            if bitCount >= 8 {
                bitCount -= 8
                output.append(UInt8(truncatingIfNeeded: bits >> UInt32(bitCount)))
            }
        }
        guard bits & ((1 << UInt32(bitCount)) - 1) == 0 else { throw InvalidBase64() }
    }
}
```

### Step 3, no lazy global

```swift
// Step 3, no lazy global: the table is a literal `InlineArray` (StaticValues.swift), which the compiler puts in
// read-only data, so reading it needs no `swift_once` check. (A table built by a closure is always lazy.)
@inline(never)
public func decodeStep3(_ string: String) -> [UInt8]? {
    let count = string.utf8.count
    var padding = 0
    for byte in string.utf8.reversed().prefix(2) where byte == UInt8(ascii: "=") { padding += 1 }
    guard count % 4 == 0 else { return nil }
    let characterCount = count - padding
    return try? [UInt8](capacity: characterCount * 6 / 8) { (output: inout OutputSpan<UInt8>) throws(InvalidBase64) in
        var bits: UInt32 = 0
        var bitCount = 0
        for byte in string.utf8.prefix(characterCount) {
            let value = staticValues[Int(byte)]
            guard value != 0xFF else { throw InvalidBase64() }
            bits = bits << 6 | UInt32(value)
            bitCount += 6
            if bitCount >= 8 {
                bitCount -= 8
                output.append(UInt8(truncatingIfNeeded: bits >> UInt32(bitCount)))
            }
        }
        guard bits & ((1 << UInt32(bitCount)) - 1) == 0 else { throw InvalidBase64() }
    }
}
```


### Step 4a, span input

```swift
// Step 4a, span input: the same per-character loop and table as step 3, over a `Span<UInt8>` (contiguous bytes)
// instead of a `String`'s `utf8` view. This isolates what String's index machinery costs.
@inline(never)
public func decodeStep4a(_ input: Span<UInt8>) -> [UInt8]? {
    let count = input.count
    guard count % 4 == 0 else { return nil }
    var padding = 0
    if count > 0, input[count - 1] == UInt8(ascii: "=") { padding += 1 }
    if count > 1, input[count - 2] == UInt8(ascii: "=") { padding += 1 }
    let characterCount = count - padding
    return try? [UInt8](capacity: characterCount * 6 / 8) { (output: inout OutputSpan<UInt8>) throws(InvalidBase64) in
        var bits: UInt32 = 0
        var bitCount = 0
        for index in 0..<characterCount {
            let value = staticValues[Int(input[index])]
            guard value != 0xFF else { throw InvalidBase64() }
            bits = bits << 6 | UInt32(value)
            bitCount += 6
            if bitCount >= 8 {
                bitCount -= 8
                output.append(UInt8(truncatingIfNeeded: bits >> UInt32(bitCount)))
            }
        }
        guard bits & ((1 << UInt32(bitCount)) - 1) == 0 else { throw InvalidBase64() }
    }
}
```

### Step 4b, groups of 4 (checked subscripts)

```swift
// Step 4b, groups of 4: four characters to three bytes per iteration, so there is no bit accumulator and no "is a
// byte ready?" branch. The four values are ORed and checked once per group (0xFF marks an invalid character, and any
// value over 63 shows in the top two bits). Subscripts are still checked. The last group, which may hold padding,
// is handled apart.
@inline(never)
public func decodeStep4b(_ input: Span<UInt8>) -> [UInt8]? {
    let count = input.count
    guard count % 4 == 0 else { return nil }
    guard count > 0 else { return [] }
    let padding = (input[count - 1] == UInt8(ascii: "=") ? 1 : 0) + (input[count - 2] == UInt8(ascii: "=") ? 1 : 0)
    var bytes = [UInt8](repeating: 0, count: count / 4 * 3 - padding)
    var output = bytes.mutableSpan
    for group in 0..<count / 4 - 1 {
        let a = staticValues[Int(input[group * 4])], b = staticValues[Int(input[group * 4 + 1])]
        let c = staticValues[Int(input[group * 4 + 2])], d = staticValues[Int(input[group * 4 + 3])]
        guard (a | b | c | d) < 64 else { return nil }
        output[group * 3] = a << 2 | b >> 4
        output[group * 3 + 1] = b << 4 | c >> 2
        output[group * 3 + 2] = c << 6 | d
    }
    return finishLastGroup(input, padding: padding, &output) ? bytes : nil
}

// The last group: 4 characters, or 3 or 2 and the padding. False if invalid.
@inline(__always)
func finishLastGroup(_ input: Span<UInt8>, padding: Int, _ output: inout MutableSpan<UInt8>) -> Bool {
    let count = input.count
    let a = staticValues[Int(input[count - 4])], b = staticValues[Int(input[count - 3])]
    let c = padding == 2 ? 0 : staticValues[Int(input[count - 2])]
    let d = padding >= 1 ? 0 : staticValues[Int(input[count - 1])]
    guard (a | b | c | d) < 64, padding < 2 || b << 4 == 0, padding < 1 || c << 6 == 0 else { return false }
    let last = output.count - (3 - padding)
    output[last] = a << 2 | b >> 4
    if padding < 2 { output[last + 1] = b << 4 | c >> 2 }
    if padding < 1 { output[last + 2] = c << 6 | d }
    return true
}
```

### Step 4c, one length check, then unchecked access

```swift
// Step 4c, one length check, then unchecked access: a single `precondition` before the loop covers every index in
// it, so the loop reads and writes through `unchecked` subscripts (`unsafe`).
@inline(never)
public func decodeStep4c(_ input: Span<UInt8>) -> [UInt8]? {
    let count = input.count
    guard count % 4 == 0 else { return nil }
    guard count > 0 else { return [] }
    let padding = (input[count - 1] == UInt8(ascii: "=") ? 1 : 0) + (input[count - 2] == UInt8(ascii: "=") ? 1 : 0)
    var bytes = [UInt8](repeating: 0, count: count / 4 * 3 - padding)
    var output = bytes.mutableSpan
    let groups = count / 4 - 1
    precondition(groups * 4 <= input.count && groups * 3 <= output.count) // the one check
    for group in 0..<groups {
        // Safe: the precondition above covers every index below.
        let a = unsafe staticValues[Int(input[unchecked: group * 4])]
        let b = unsafe staticValues[Int(input[unchecked: group * 4 + 1])]
        let c = unsafe staticValues[Int(input[unchecked: group * 4 + 2])]
        let d = unsafe staticValues[Int(input[unchecked: group * 4 + 3])]
        guard (a | b | c | d) < 64 else { return nil }
        unsafe output[unchecked: group * 3] = a << 2 | b >> 4
        unsafe output[unchecked: group * 3 + 1] = b << 4 | c >> 2
        unsafe output[unchecked: group * 3 + 2] = c << 6 | d
    }
    return finishLastGroup(input, padding: padding, &output) ? bytes : nil
}
```

### Step 4d, the safe alternative: sub-spans

```swift
// Step 4d, the safe way to drop the checks: each group is a 4-character sub-span and a 3-byte sub-span. Making a
// sub-span is one range check, and its count is then a constant, so the four constant indices need none.
@inline(never)
public func decodeStep4d(_ input: Span<UInt8>) -> [UInt8]? {
    let count = input.count
    guard count % 4 == 0 else { return nil }
    guard count > 0 else { return [] }
    let padding = (input[count - 1] == UInt8(ascii: "=") ? 1 : 0) + (input[count - 2] == UInt8(ascii: "=") ? 1 : 0)
    var bytes = [UInt8](repeating: 0, count: count / 4 * 3 - padding)
    var output = bytes.mutableSpan
    for group in 0..<count / 4 - 1 {
        let characters = input.extracting(group * 4..<group * 4 + 4)
        let a = staticValues[Int(characters[0])], b = staticValues[Int(characters[1])]
        let c = staticValues[Int(characters[2])], d = staticValues[Int(characters[3])]
        guard (a | b | c | d) < 64 else { return nil }
        var triple = output._mutatingExtracting(group * 3..<group * 3 + 3)
        triple[0] = a << 2 | b >> 4
        triple[1] = b << 4 | c >> 2
        triple[2] = c << 6 | d
    }
    return finishLastGroup(input, padding: padding, &output) ? bytes : nil
}
```

### Step 5, branch-free arithmetic, vectorized

```swift
// Step 5, branch-free arithmetic: each character's value is computed from range masks instead of read from a table,
// so the loop has no gathers. Invalid characters become 0xFF; every group's values are ORed into `invalid`, checked
// once after the loop, so nothing inside it exits early.
@inline(always)
private func inRange(_ c: UInt8, _ low: UInt8, _ high: UInt8) -> UInt8 {
    // 0xFF when low <= c <= high, else 0: a comparison widened to 0 or 1, then negated.
    let inside: UInt8 = c &- low <= high &- low ? 1 : 0
    return 0 &- inside
}

@inline(always)
private func value(of c: UInt8) -> UInt8 {
    let upper = inRange(c, 65, 90), lower = inRange(c, 97, 122), digit = inRange(c, 48, 57)
    let plus = inRange(c, 43, 43), slash = inRange(c, 47, 47)
    let value = upper & (c &- 65) | lower & (c &- 71) | digit & (c &+ 4) | plus & 62 | slash & 63
    return value | ~(upper | lower | digit | plus | slash)
}

@inline(never)
public func decodeStep5(_ input: Span<UInt8>) -> [UInt8]? {
    let count = input.count
    guard count % 4 == 0 else { return nil }
    guard count > 0 else { return [] }
    let padding = (input[count - 1] == UInt8(ascii: "=") ? 1 : 0) + (input[count - 2] == UInt8(ascii: "=") ? 1 : 0)
    var bytes = [UInt8](repeating: 0, count: count / 4 * 3 - padding)
    var output = bytes.mutableSpan
    let groups = count / 4 - 1
    precondition(groups * 4 <= input.count && groups * 3 <= output.count)
    var invalid: UInt8 = 0
    for group in 0..<groups {
        let a = unsafe value(of: input[unchecked: group * 4]), b = unsafe value(of: input[unchecked: group * 4 + 1])
        let c = unsafe value(of: input[unchecked: group * 4 + 2]), d = unsafe value(of: input[unchecked: group * 4 + 3])
        invalid |= a | b | c | d
        unsafe output[unchecked: group * 3] = a << 2 | b >> 4
        unsafe output[unchecked: group * 3 + 1] = b << 4 | c >> 2
        unsafe output[unchecked: group * 3 + 2] = c << 6 | d
    }
    guard invalid < 64 else { return nil }
    let a = value(of: input[count - 4]), b = value(of: input[count - 3])
    let c = padding == 2 ? 0 : value(of: input[count - 2])
    let d = padding >= 1 ? 0 : value(of: input[count - 1])
    guard (a | b | c | d) < 64, padding < 2 || b << 4 == 0, padding < 1 || c << 6 == 0 else { return nil }
    let last = output.count - (3 - padding)
    output[last] = a << 2 | b >> 4
    if padding < 2 { output[last + 1] = b << 4 | c >> 2 }
    if padding < 1 { output[last + 2] = c << 6 | d }
    return bytes
}
```

### Step 6, hand-written SIMD (Bytes)

```swift
import BytesBase64

// Step 6, hand-written SIMD: the library's decoder (table lookups with `tbl`, 64 characters per iteration).
@inline(never)
public func decodeStep6(_ input: Span<UInt8>) -> [UInt8]? {
    try? Base64.decodedBytes(input.bytes)
}
```


## What the compiler made of it

`Tools/loops --target FastSwiftExamples Base64Ladder PATTERN` on the release build; verdicts are the tool's.

| Step | Hot loop | Verdict | Instructions per input character |
|---|---|---|---:|
| 0 | `decodeStep0` inner loop: 22 instructions on the common path plus the calls below | scalar+calls | 495 measured |
| 1 | `decodeStep1`, 63 instructions of loop with 5 calls (cold: foreign-string and uniqueness paths) | scalar+calls | 68.7 measured |
| 2 | closure of `decodeStep2`, 97 instructions with 6 calls | scalar+calls | 53.6 measured |
| 3 | closure of `decodeStep3`, 85 instructions with 5 calls, no `swift_once` | scalar+calls | 45.8 measured |
| 4a | closure of `decodeStep4a`, 23 instructions per character, no calls | scalar | 20.7 measured |
| 4b | `decodeStep4b`, 52 instructions per group (11 `cmp`, 4 `b.hs` bounds checks, 4 `b.ge`) | scalar | 12.9 measured |
| 4c | `decodeStep4c`, 25 instructions per 4 characters, no calls, no checks | scalar | 6.25 (6.30 measured) |
| 4d | `decodeStep4d`, 35 instructions per group (2 range checks: `cbz`, `b.ls`) | scalar | 8.75 (8.58 measured) |
| 5 | `decodeStep5`, 305 instructions per 128 characters, `ld4.16b`/`st3.16b` | vector128 | 2.38 (2.43 measured) |
| 6 | `Base64.decodeBlocks` (Bytes), 48 instructions per 64 characters | vector128 | 0.75 (0.75 measured) |

### The safe way to drop the checks (4d)

`input.extracting(group * 4 ..< group * 4 + 4)` is one range check and yields a span whose count LLVM knows is 4, so
the four constant indices need no check; the same for the output's 3 bytes (`_mutatingExtracting`: `extracting` on a
`MutableSpan` is deprecated in this toolchain). It works partly: the loop falls from 52 instructions per group (4b) to 35,
with 2 checks left instead of 7, and time from 537 to 375 us (1.43x). The unchecked form (4c) is 25 instructions and 292
us: the two remaining range checks cost 10 instructions and 35% of the time. I looked for a loop over typed spans
(OPTIMIZATION.md section 2, `RawSpan.chunks(of:)` over `InlineArray<4, UInt8>`); it is a Bytes API, and this ladder
uses Bytes only for step 6, so I did not use it here. It is the way to a safe loop with no per-group checks, and it is
not measured. Step 5 stays on the unchecked form because it needs a loop LLVM can vectorize.
### Step 1: the per-character cost is the String, not the table

Most of step 1's 63-instruction loop is not the decode. It is `String.UTF8View` iteration: each step checks whether the
string is native or foreign (bridged), encodes and checks the index, and has slow-path calls to
`_foreignIndex(after:)`, `_foreignSubscript`, and `_slowEnsureMatchingEncoding` laid out beside the loop. The table lookup
itself is the `ldrb` at `ecc` (the character) and one more:

```asm
 e98: cmp   x27, x24, lsr #14      ; end of the string? (index is packed: offset in the high bits)
 ea0: and   x21, x24, #0xc         ; index's encoding flags
 eb4: cmp   x25, x26 ; b.hs ...    ; offset within bounds?
 ebc: tbnz  x19, #0x3c, ...        ; foreign (bridged) string? then call _foreignSubscript
 ec8: tbz   x20, #0x3c, ...        ; native: load the byte
 ecc: ldrb  w25, [x0, x25]
 ef4: tbnz  x19, #0x3c, ...        ; the same checks again to advance the index
 f58: and   w8, w25, #0xff ; cmp w8, #0x3d   ; is it "="?
 f6c: b.vc  e98                    ; padding += 1 overflow check, back to the top
```


### Step 4c: 25 instructions for 4 characters, nothing else

The loop has no bounds checks (4b's had seven per group: `b.hs` on each of 4 input and 3 output indices). Its exact
instruction sequence, one comment per instruction, is in [`PIPELINE.md`](PIPELINE.md), with step 5's loop in full.
### Step 5: LLVM vectorizes it, but only after two rewrites

`Tools/remarks`: "vectorized loop (vectorization width: 16, interleaved count: 2)". The loop reads 2 x 64 characters
with `ld4.16b` (the four characters of every group into four registers), maps all 128 with `cmhi`/`cmeq` masks, `and`s,
`add`s and `orr`s, and writes 96 bytes with `st3.16b`:

```asm
 296c: ld4.16b { v28, v29, v30, v31 }, [x14]       ; 64 characters, de-interleaved by position in the group
 2af0: cmhi.16b v1, v13, v1                        ; in-range masks for characters 0..3 (about 5 ranges each)
 ... orr.16b / and.16b / add.16b                   ; value = masked offsets ORed; invalid = ~(any range)
 2c6c: st3.16b { v17, v18, v19 }, [x14]            ; 48 bytes, interleaved back into place
```

That is 305 instructions per 128 characters, but 78 `orr`, 48 `and`, 40 `add` for the five ranges, and 26 `stp`/`ldp` stack moves
(register pressure, spilled constants). Bytes' kernel does the lookup with `tbl` instead (0.75
instructions per character against 2.4).

It did not vectorize on the first try. What happened, with the loop's instruction counts:

| Version of the per-character mask | Result |
|---|---|
| `value(of:)` marked `@inline(__always)`, range test `c &- low <= high &- low ? 0xFF : 0` | not inlined into the loop: remark `CantVectorizeLibcall` ("call instruction cannot be vectorized") |
| `@inline(always)` (the SIL inliner declined the other spelling), same range test | inlined, but the `? 0xFF : 0` selects became a chain of branches (jump threading); 272 instructions per character group, scalar; remarks `VectorizationNotBeneficial`, `InterleavingNotBeneficial` |
| mask from 16-bit arithmetic, `(UInt16(c &- low) &- size) &>> 8` | vectorized (width 16, interleave 2): 457 instructions per 128 characters (3.6 per character), lots of `ushll`/`addhn` widening |
| mask from the top bit of `(d &- size) & ~d` in bytes | vectorized: 531 per 128 (4.15 per character), spills |
| **comparison widened to 0 or 1, then negated: `0 &- (c &- low <= high &- low ? 1 : 0)`** | vectorized: **305 per 128 (2.38 per character)**; this is the shipped version |

The shipped mask is a comparison, so it is "arithmetic masks" only in the sense that nothing branches: the compare
produces a lane mask (`cmhi`) and the rest is `and`/`or`. The `0xFF : 0` spelling of the same thing is what broke it.

## Evidence for the steps' claims

- **Step 3 removed `swift_once`**: `Tools/calls --target FastSwiftExamples Base64Ladder 'decodeStep[0-6]' --callee swift_once`
  finds one call each in `decodeStep0`, `decodeStep1`, and the closure of `decodeStep2`, and none in `decodeStep3` (or 4
  to 6). In step 2's loop a once-token check (`ldr`, `cmn x, #1`, `b.ne`) also runs each iteration; step 3's loop has none.
- **Step 0's cost** (`Tools/calls --target … 'decodeStep0' --sum`): one call each to `String.Iterator.next()` (reads a
  grapheme cluster: breaking, per `Character`), `__RawDictionaryStorage.find` (hashing a `Character`, which hashes its
  normalized form, and comparing it), `_stringCompareWithSmolCheck` (`character == "="`), `String.count.getter` (a
  second full grapheme walk of the string, for the length check), `_swift_isUniquelyReferenced_nonNull_native` and
  `_consumeAndCreateNew` (every `append`'s uniqueness check and growth), and `_swift_once` (the global dictionary).
  I did not use `Tools/profile` (it attaches to a process and needs the user's authentication prompt); the call
  list plus the instruction counts give the picture: 490 instructions per character becomes 69 when the Characters
  and the dictionary go, so about 420 of step 0's 490 are grapheme breaking, hashing, and comparing.
- **Allocations**: 17 mallocs at 1 MB for steps 0 and 1 (an empty array grown by doubling: about 17 reallocations from
  the first byte to 1 MB; 7 at 1 KB), 1 for step 2 onward (Foundation: 2).


## Why each step got faster

**Step 0 to 1 (10.9x at 1 MB, 9.3x at 1 KB): bytes, not Characters.** A Swift `Character` is a grapheme cluster, so
walking a `String` by `Character` runs the Unicode segmentation algorithm for every character, and looking one up in a
`[Character: UInt8]` hashes it by its canonical form and compares by canonical equivalence. For Base64 text, which is
ASCII, all of that decides nothing. Canonical equivalence has a visible cost besides the time: U+212A KELVIN SIGN is equivalent to "K", so step 0 accepts "AAA\u{212A}" as the Base64 text "AAAK" while Foundation and every byte-based step reject it (a test pins this; step 0 is left as people write it).
Walking `utf8` and indexing a 256-entry array removes it: 490.7 to 68.7 instructions
per character, 32 ms to 3.3 ms. The mallocs do not change (17): the array still grows by doubling.

**Step 1 to 2 (1.33x, 1.41x): allocate once.** The output size is known from the input's, 3 bytes per 4 characters less the
padding, so the array is made at that size once and filled through an `OutputSpan`. Mallocs go from 17 to 1, and the
`isUniquelyReferenced` check and growth path of every `append` disappear: 68.7 to 53.6 instructions per character
(-22%), 3.3 to 2.5 ms. Two things changed with it: padding is stripped first (so the loop needs no `=` test and no
padding counter), and the output is written through an `OutputSpan`, which still checks its capacity on every
`append`. The gain is smaller than the instruction drop suggests because most of the cost is already in the loop
the String's `utf8` view drives.

**Step 2 to 3 (1.15x, 1.09x): no lazy global.** `byteValues` is built by a closure, so it is a lazily initialized
global: every read checks a once token, loads the array's buffer and count, and bounds-checks the index. A literal
`InlineArray<256, UInt8>` is statically initialized read-only data: one address, no token, no count, and the index (a
`UInt8`) is provably in range. `swift_once` is gone from the function and the loop (above), and the loop is 53.6 to 45.8
instructions per character (-15%, 2.5 to 2.2 ms). I chose the literal `InlineArray` over passing a table in
(technique 6): it keeps the signature unchanged, costs nothing at run time, and the 256-entry literal sits in its own
file, generated once. (A table built by `(0..<256).map` or a closure would be lazy again.) The effect is modest because
the loop is still dominated by the `String` view's own checks; it would matter more in a tighter loop.

**Step 3 to 4a (1.24x, 1.21x): span input.** Only the input changes: a `Span<UInt8>` of contiguous bytes replaces the
`String`'s `utf8` view, and the loop, the table, the accumulator and the `OutputSpan` stay. Instructions per character
go from 45.8 to 20.7, so about 25 instructions per character were `String.UTF8View` iteration (native-versus-foreign
checks, packed-index decoding, the `_foreign...` slow-path branches), but time improves only 1.24x. Hypothesis, not tested: that work ran beside
the loop's dependent chain (the accumulator and the data-dependent branch on `bitCount >= 8`), which is what limits it
at 5.1 cycles per character.

**Step 4a to 4b (3.4x at 1 MB, 3.1x at 1 KB): groups of 4.** The loop now takes four
characters and writes three bytes: no accumulator, no "byte ready?" branch, one validity check per group (the four
values ORed, `< 64`). Instructions per character 20.7 to 12.9, cycles per character 5.25 to 1.53. Subscripts are still
checked: seven bounds checks per group (4 reads, 3 writes), 52 instructions.

**Step 4b to 4c (1.84x): one length check, then unchecked access.** A single `precondition` before the loop covers
every index in it; the loop uses `unchecked` subscripts (`unsafe`, with a comment). The seven checks and their
branches go: 52 to 25 instructions per group, 1.49 to 0.81 cycles per character. The zero-filled output (a `MutableSpan`
needs initialized memory) costs about 9 us of the 292 at 1 MB. LLVM could not remove the checks itself, even with the
loop bounded by `min(count / 4 - 1, output.count / 3)`: that variant was 52 instructions with 5 checks left.
An earlier `OutputSpan` version of this loop (three capacity checks per group, the count stored to memory each time)
was 47 instructions per group.

**Step 4b to 4d (1.43x): the safe sub-spans.** See above: 35 instructions per group, 2 range checks.

**Step 4c to 5 (1.47x, 1.30x): arithmetic, so LLVM can vectorize.** The table lookup is a gather, which LLVM does not
vectorize. Computing each value from range masks has no memory access, so LLVM turned the group loop into 16 groups per
step with `ld4`/`st3` (vector128, 2.4 instructions per character against 6.3 for 4c). It took the three rewrites in the table
above to get there, and the result is not at the SIMD limit: five range masks per character cost 2.4 instructions per
character where Bytes' two table lookups cost 0.75. It is also bounded by the unchanged scalar parts (the zero-fill
and the tail group, 9 us of 188 us at 1 MB), and at 1 KB the loop runs only 10 times, so fixed cost dominates (1.32x).

**Step 5 to 6 (2.5x, 2.0x): hand-written SIMD.** Bytes' decoder does not compute the values: it looks them up with
`tbl` in an 80-character window of the ASCII table (one 64-byte and one 16-byte lookup), 16 characters per instruction,
de-interleaves with `uzp`, ORs invalid characters into one accumulator tested after the loop, and re-interleaves the
three output vectors with `tbl`. 48 instructions per 64 characters (0.75 each), 14 GB/s at 1 MB, 4.4x faster than
Foundation. Into a buffer made once it runs at the same 13 to 14 GB/s, so the allocation is not what limits it. That
is the "use the instruction the CPU has" step: a table lookup that is a gather for LLVM is one instruction in NEON.

## Notes and caveats

- **Foundation is lenient.** `Data(base64Encoded:)` accepts a misplaced or extra `=` ("AA=A", "AAAA==") and non-zero
  unused bits ("Qi=="). The ladder and Bytes are strict (RFC 4648 section 3.5), so the tests accept a Foundation result
  only if it encodes back to the same text. Where Foundation says `nil`, every step does too.
- **Steps 4b and later zero-fill the output**; steps 2 and 3 do not. The floor row (allocate and fill) is 9 us at 1 MB and
  0.08 us at 1 KB.
- **The benchmarks measure an allocating decode**, which is what a caller gets. Instructions are user plus kernel as
  the benchmark plugin counts them. One run of each; the 1 MB rows' times drift 5 to 10 percent between runs, the
  instruction counts do not.
- No allocation thresholds are saved (the mallocs are in the table); `Thresholds/` is not set up.


## Notes on the review fixes (what changed, old to new)

- Step 0 now rejects nothing the others accept, with one deliberate exception: U+212A KELVIN SIGN (see above).
- Benchmark fixtures are built in each benchmark's `setup:` (the `Lazy` pattern), not at registration. Spot check: step 4c
  at 1 MB 274 us (before) / 279 / 292 us (two later runs), step 5 187 / 192 / 187 us, step 6 75 / 86 / 76 us: within the
  run-to-run drift (up to 10 to 15 percent for step 6), no systematic change.
- Unsafe subscripts and loads carry a "why safe" comment (steps 4c and 5, the SIMD16 count, and the old `ByteLanes` loop); 4d
  uses the underscored `_mutatingExtracting` (the public `extracting` on `MutableSpan` is deprecated in this toolchain).

# Common advice, measured

`Sources/Examples/Advice.swift`, benchmarks in `ExampleBenchmarks` (rows named `Advice, ...`, `Dates, ...`). Each row's
iteration is the batch named in the row; per-operation values divide by it. Ratios are slower over faster.

| Comparison | Time per op | Instructions per op | Mallocs per batch | Ratio (time / instructions) |
|---|---:|---:|---:|---|
| `Array.contains`, 100 elements (per lookup, 1,000 lookups, half hits) | 25 ns | 388 | 0 | |
| `Set.contains`, 100 elements | 5.9 ns | 115 | 0 | Array is 4.3x / 3.4x slower |
| `Array.contains`, 10,000 elements | 1,940 ns | 38,000 | 0 | |
| `Set.contains`, 10,000 elements | 6.9 ns | 126 | 0 | Array is 282x / 302x slower |
| `append` x 100,000, no `reserveCapacity` (per append) | 0.62 to 1.4 ns | 14.3 | 17 | see below |
| `append` x 100,000, `reserveCapacity(100_000)` first | 0.35 to 1.2 ns | 11.0 | 1 | see below |
| Sum one `Int` field over 100,000 `struct`s, in an array (per element) | 0.24 ns | 1.76 | 0 | |
| ... 100,000 `final class` instances with `let` fields | 0.56 ns | 3.3 | 0 | 2.3x / 1.9x the struct |
| ... 100,000 `final class` instances with `var` fields | 3.03 ns | 54 | 0 | 12.6x / 31x the struct |
| ... the same `var` objects visited in shuffled order | 3.05 ns | 54 | 0 | same as unshuffled |
| 100,000 dependent calls to an overridden `open` method (per call) | 0.75 ns | 7.0 | 0 | |
| The same calls to a `final` class's method | 0.75 ns | 4.0 | 0 | time 1.0x; dynamic has 1.75x the instructions |

- **Array vs Set.** The set's cost is flat (about 115 to 125 instructions per lookup: hashing the `Int`, probing) while
  the array's grows with the count: 3.9 instructions per element. At 100 elements the set is 4.3x faster; at 10,000,
  282x. (Building the set is not in the timings.)
- **`reserveCapacity`: trust the instructions and mallocs, not the times.** 17 mallocs (the doubling growth from empty,
  each copying the elements so far) against 1, and 23% fewer instructions (1.43 M against 1.10 M). The times are
  **bimodal** on this machine: across runs the no-reserve row measured 70, 77 and 134 us and the reserve row 49, 36 and
  115 us, with the same binary. An 800 KB array is a fresh allocation that is either backed by memory the process already
  touched (fast) or by pages the kernel must zero on first touch (slow); which one a run gets depends on the allocator's
  state. The honest range is 1.4x to 3x in reserve's favor when memory is warm, and no reliable difference when it is
  not. I did not control the heap state.
- **Struct vs class: what the 12.6x is made of.** It is not "classes are slow". Three effects, measured separately:
  1. **Exclusivity checking.** A `var` property of a class is read through `swift_beginAccess` (dynamic enforcement); the
     `var`-fields loop calls it once per element (`Tools/calls`), 54 instructions an element. Fields declared `let`
     need no check: the `let`-fields class loop has no `swift_beginAccess` and costs 3.3 instructions and 0.56 ns an
     element, **5.4x faster than the `var` class**. No retain/release appears in either class loop.
  2. **Vectorization.** The struct loop is vectorized (`ld3.2d` x 4, `add.2d` x 4, 14 instructions for 8 elements,
     `vector128`); the `let` class loop is scalar (unrolled: a load through each object pointer, then an `add`). That is
     the remaining 2.3x between struct and `let` class.
  3. **Memory layout.** The shuffled-order row visits the same objects in random heap order and measured the same
     (3.05 against 3.03 ns): at 100,000 objects (about 4.8 MB, inside the M3 Ultra's caches) the access-check cost
     hides any cache effect. A bigger working set would show one; I did not measure it.
  `-enforce-exclusivity=unchecked` would remove effect 1 for `var` fields, but it is a compiler flag for a whole target
  (it needs `unsafeFlags` and its own target for just this loop), so I skipped it; the `let` variant shows the same
  thing without a flag.
- **Dynamic vs final.** The dynamic loop is `blr x21; subs; b.ne` (`Tools/calls`: one `(indirect)` call) plus the
  callee's 4 instructions; the final loop is 4 instructions with the call inlined (`eor`, `add`, `subs`, `b.ne`). The
  time is equal (75 us per 100,000, 3 cycles a call) because each result feeds the next call, so the loop is bound by
  the dependency chain's latency, not by the call: the indirect branch is predicted perfectly, and the extra
  instructions run beside the chain. What a final method buys here is instruction count (1.75x) and the chance to
  inline, vectorize, and hoist, which a latency-bound chain cannot show. A loop of independent calls would show a
  difference; I did not measure one.

## One date-parsing row: 1,000 UTC timestamps

| Parser | Time per timestamp | Instructions per timestamp | Mallocs per timestamp | Ratio vs byte parser |
|---|---:|---:|---:|---:|
| `ISO8601DateFormatter.date(from:)` | 56,000 ns | 1,006,000 | 478 | 3,100x time, 2,400x instr |
| `Date(_:strategy: .iso8601)` (`Date.ISO8601FormatStyle`) | 483 ns | 10,000 | 2 | 27x, 24x |
| `NativeISO8601` (a byte parser, read-only dependency) | 18 ns | 421 | 0 | 1x |

The three agree on the dates (checked in each benchmark's setup). One `ISO8601DateFormatter` is reused for all 1,000
timestamps. **The formatter's 56 us and 478 mallocs per parse are what this macOS build does; unexplained at the code
level.** A 4-second Time Profiler sample of a loop of `date(from:)` (`Tools/profile`, the reviewer's probe in
`~/Scratch/fast-swift-review.noindex/iso`) shows the time spread flat across ICU: `ustr_hashUCharsN` 5.7%,
`_platform_memmove` 5.4%, `icu::UnicodeString::copyFrom` 3.7%, `~UnicodeString` 3.6%, `uhash_close` 2.2%,
`u_charsToUChars` 2.1%, malloc/free about 7% together. So each parse builds and destroys ICU hash tables and strings
(a new `uhash` per call) instead of running a fixed parser; that is consistent with the malloc count, but I did not
dig into which Foundation function creates them.

# Finding bytes: counting delimiters in 1,000,013 bytes of text

`Sources/Examples/FindingBytes.swift`. **The task is delimiter counting, not CSV parsing**: how many `\n` bytes (19,540)
and how many `,` bytes (107,229). No variant knows about quoted commas (a comma inside quotes counts) or quoted
newlines, and none treats `\r\n` specially. A CSV's lines are the newlines (+ 1 for a last line without one) and its
fields commas + lines. All variants return the same counts (tests: empty text, blank lines, empty fields, no trailing
newline, a quoted comma, delimiters at the ends, every length around the 16-byte block and the 255-block flush).
**Character-based code has a caveat the others do not:** Swift treats `\r\n` as one `Character` that is not `\n`, so
step 0 (`split(separator: "\n")`) counts no newlines in CRLF text (a test pins this); the byte-based steps count the
`\n` bytes.

Step 0 is `text.split(separator: "\n", omittingEmptySubsequences: false)` and, per line, `split(separator: ",",
omittingEmptySubsequences: false)`, with the delimiter counts taken as pieces - 1 (the earlier version dropped empty
lines and counted lines, a different question). Its measurements did not change with that fix.

| Step | Time | GB/s | Instr/byte | Mallocs | `Tools/loops` verdict |
|---|---:|---:|---:|---:|---|
Re-measured 2026-12-17 (M3 Ultra, Swift 6.4.4, one run, a quiet machine), with step 4 replaced by Bytes' new
`RawSpan.countBytes(_:_:)`:

| Step | Time | GB/s | Instr/byte | Mallocs | `Tools/loops` verdict |
|---|---:|---:|---:|---:|---|
| 0 `split(separator:)` twice, keeping empty pieces | 25,000 µs | 0.04 | 684 | 78,000 | scalar+calls (176- and 87-instruction loops, 17 and 10 calls) |
| 1 `utf8`, `firstIndex(of:)` per delimiter | 3,127 µs | 0.32 | 70 | 0 | scalar+calls (35-instruction loop, 4 calls) |
| 2 `Span<UInt8>` scalar loop, checked `+= 1` | 495 µs | 2.02 | 7.0 | 0 | scalar (11 instructions a byte: `adds`/`b.vs` overflow checks) |
| 2w the same loop with wrapping `&+=` | 242 µs | 4.13 | 4.1 | 0 | **vector128** (width 16, interleave 1): 65 instructions per 16 bytes |
| 3 `SIMD16<UInt8>`, generic Swift, two `cmeq`, one counter per delimiter | 29 µs | 34.5 | 0.64 | 0 | vector128 (10 instructions per 16 bytes) |
| 4 Bytes' `countBytes(_:_:)`, four counters per delimiter | 17 µs | 58.8 | 0.32 | 0 | vector128 (8 `cmeq`, 8 `sub` per 64 bytes, no calls) |

The step 4 it replaced, Bytes' `ByteLanes.matching` + `bitmask` + popcount per block, measured 93 µs, 10.8 GB/s, 3.0
instructions a byte (48 per 16 bytes): finding tools used for counting.

- **Step 2 with `&+=` vectorizes**, as I guessed, and runs 2x faster (242 against 495 µs). The overflow traps of `+= 1`
  were the blocker. It is still 8x slower than the hand-written SIMD16 step, because LLVM widens each byte lane to 64-bit
  counters (`ushll` chains, 65 instructions per 16 bytes) where step 3 accumulates in bytes and widens every 255 blocks.
- **Step 3** compares two vectors (a splat of the byte, not a scalar against the vector: the scalar overloads compile lane
  by lane on 6.4), selects 1 where it matched, accumulates in byte lanes, and widens to a total every 255 blocks, so the
  block loop is 10 instructions. Its limit is a chain: each block's `&+=` needs the counter from the block before, and a
  vector add takes 2 cycles (`Tools/probe insn`), so it does a 16-byte block every 2 cycles, 32 GB/s at 4.05 GHz
  (measured 34.5). Half the four vector pipes are idle. The text is 1 MB, L2-resident (114 GB/s for one core).
- **Step 4 removes that chain.** `RawSpan.countBytes(_:_:)` (Bytes, added for this comparison) keeps step 3's idea, a
  comparison subtracted from byte counters, with four counters per test, one per block of a 64-byte pass, and both tests
  on one load of each block. 16 vector instructions per 64 bytes on four pipes: 16 bytes a cycle, 65 GB/s on paper,
  58.8 measured; 0.32 instructions a byte, half of step 3's. One count alone (`countBytes(where:)`) runs at 107 GB/s,
  near the L2's 114 (`Bytes/Benchmarks/RESULTS.md`, "`RawSpan.countBytes`").

# HTTP headers: a request head of 14 headers (747 bytes) into something lookups can use

`Sources/Examples/Headers.swift`; each version returns the total value length of Host, Content-Type and User-Agent,
for the same sample head. Per request head, 1,000 parses per measurement.

| Version | Time per request | Instructions per request | Mallocs per request | Ratio vs the fastest (time / instructions) |
|---|---:|---:|---:|---|
| 0 `String(decoding:)`, `components(separatedBy:)`, split at ":", trim, lowercase, `[String: String]` | 27 us | 592,000 | 73 | 218x / 198x |
| 1 the same with `Substring`s, `split`, `[String: Substring]` | 13 us | 324,000 | 11 | 105x / 108x |
| 2 ranges into the bytes (one array of ranges), ASCII-lowercase byte compare | 0.539 us | 12,000 | 1 | 4.3x / 4.0x |
| 3 HTTPBytes' `HTTP1RequestParser` (read-only dependency) | 0.124 us | 2,988 | 0 | 1x |

- **Semantics now agree in steps 0 to 2**: header names match ignoring ASCII case only, and a repeated header keeps the
  **last** value (as `dictionary[key] = value` does; step 2 scans its ranges from the end). Step 2's compare was
  `byte | 0x20`, which also maps a control byte such as CR (0x0D) to `-` (0x2D), so "Content\rtype" matched
  "content-type"; it is now `byte &+ (byte &- 65 < 26 ? 32 : 0)` (only `A`...`Z` gain 32), which a slide can teach.
  Tests: duplicates, the CR case, and all-uppercase names. The re-measurement: step 2 was 0.514 us / 12,000
  instructions, now 0.539 us / 12,000 (within drift); steps 0 and 1 were unchanged in code.
- **Step 3 is not the same question.** It validates the head (a malformed head returns -1, which the other steps
  would accept or ignore), **sums every match** (a repeated header counts each time; steps 0 to 2 keep only the last),
  and matches the three names as the fields go by without building any table: `knownName` is a hash and table load
  (about 40 instructions a field). It answers "what does it cost to find the three headers I wanted, with validation",
  not "build something I can query later". Reading all fields into `HTTPFieldStore` would cost more than shown.
- Versions 0 and 1 spend their time in `String` machinery: `Tools/calls` finds `_stringCompareWithSmolCheck`,
  `__RawDictionaryStorage.find`, `_consumeAndCreateNew` (array growth), `trimmingCharacters`, `Substring.index(after:)`,
  `String._fromUTF8Repairing`, and 38 `swift_bridgeObjectRelease` call sites between them. Version 2 allocates once and
  makes one scalar pass over the bytes (12 instructions per byte for the line scan).
- The head is 747 bytes, a request line and 14 headers (counted by compiling the literal; earlier versions of this file
  said 763 bytes and 15 headers, which was wrong).

## Where versions 0 and 1 allocate

`Benchmarks/ExampleBenchmarks/HeaderStages.swift` stops each version after each stage ("Headers stages" rows); a stage's
mallocs are its row minus the row before. Every count follows from the head, because Swift keeps a string of up to 15
UTF-8 bytes inside the `String` value and allocates only for a longer one: all 15 lines are over 15 bytes, 9 values are
(10 with the space after the colon), and no name is (`Accept-Language` and `Accept-Encoding` are exactly 15).

| Stage | Version 0 | Version 1 | From the head |
|---|---:|---:|---|
| Decode the bytes into a `String` | 1 | 1 | one 747-byte `String` |
| Split into lines | 20 | 5 | version 0: 15 lines over 15 bytes as `String`s + 5 for the array growing; version 1: `Substring`s, only the 5 |
| Split each header at the colon | 28 | 0 | `split(separator:maxSplits:)`: 2 per header line; version 1 uses `firstIndex` |
| Trim the value | 19 | 0 | 10 values over 15 bytes with their leading space copied, then 9 still over 15 bytes trimmed; version 1's `drop(while:)` is a view |
| Trim and lowercase the name | 0 | 0 | every name fits in 15 bytes |
| Fill the dictionary of 14 | 5 | 5 | the storage growing |
| **Total** | **73** | **11** | |

The two growth counts (5 for the array of 17 lines, 5 for the dictionary of 14) are measured, not derived; the rest
follows from the byte counts above. Version 2 allocates once (`reserveCapacity(32)` for the ranges), version 3 never.

# Tests

`swift test --skip-build` runs 10 tests: the Base64 ladder against Foundation (valid sizes 0 to 10,001 bytes; invalid
characters at the start, middle and end; wrong lengths and padding; the Kelvin sign), and the examples (delimiter
counts: edge cases, CRLF, and every length near the 16-byte and 255-block boundaries; the four header parsers on the
sample head, plus duplicate and control-byte cases; every advice pair agreeing).

## Side experiment: the lookup as a `switch` or an `if` chain (2026-12-17)

Where a decoder that computes each character's value with control flow lands on the ladder. `Sources/Base64Ladder/Switches.swift`:
three lookups, each put into four of the ladder's loops (step 0's Characters and `append`, step 1's `utf8` and `append`,
step 4a's span one character at a time, step 4c's groups of 4 unchecked), so each row differs from its step only in
the lookup. The lookups: a `switch` over ranges (`case "A"..."Z": c - 65`, what most people write), the same tests as
an `if`/`else if` chain, and the big switch (all 64 characters as literal cases). Not rungs: kept for comparison,
benchmarked as "side, …" rows in `Base64Benchmarks`, tested with the ladder. Apple M3 Ultra, 1 MB (1,398,104
characters), one run (baseline `switches`); cycles and discarded work from `Tools/counters` on a driver looping one
decoder over the benchmark's fixture (`~/Scratch/base64-switch.noindex`).

| Loop | Lookup | Time | GB/s | Instr/char | Cycles/char | Discarded | vs the step's table |
|---|---|---:|---:|---:|---:|---:|---:|
| step 0 (Characters) | dictionary (step 0) | 32,000 µs | 0.03 | 489 | | | |
| | `switch` | 36,000 µs | 0.03 | 568 | | | 1.13x slower |
| | `if` chain | 34,000 µs | 0.03 | 511 | | | 1.06x slower |
| | big switch | 85,000 µs | 0.01 | 1,285 | | | 2.66x slower |
| step 1 (`utf8`, `append`) | table (step 1) | 3,160 µs | 0.33 | 68.7 | 9.5 | 0.1% | |
| | `switch` = `if` chain | 7,590 µs | 0.14 | 63.7 | 23.4 | 35.9% | 2.40x slower |
| | big switch | 15,000 µs | 0.07 | 61.5 | 46.4 | 47.2% | 4.75x slower |
| step 4a (span) | table (step 4a) | 1,841 µs | 0.57 | 20.7 | 5.5 | 0.1% | |
| | `switch` = `if` chain | 5,767 µs | 0.18 | 27.2 | 17.4 | 48.7% | 3.13x slower |
| | big switch | 11,000 µs | 0.10 | 29.3 | 33.4 | 44.9% | 5.98x slower |
| step 4c (groups of 4) | table (step 4c) | 292 µs | 3.59 | 6.3 | 0.82 | 0.1% | |
| | `switch` = `if` chain | 1,849 µs | 0.57 | 18.6 | 5.5 | 46.5% | 6.33x slower |
| | big switch | 524 µs | 2.00 | 11.4 | 1.57 | 0.1% | 1.79x slower |
| step 5 | arithmetic, branch-free | 188 µs | 5.58 | 2.4 | 0.56 | 0.1% | |

- **Control flow loses to the table in every loop**, and by more the faster the loop: 2.4x in step 1's loop, 6.3x in
  step 4c's. On every byte-based row the lookup runs fewer or barely more instructions than the table, and from 2.4
  to 6 times the cycles: 36–49% of the cycles are discarded work, branches mispredicted. Base64 text is random by
  design (a character is an upper-case letter 26 times in 64), so which case a character takes can't be predicted.
- **The `if` chain is the `switch`**: LLVM compiles them to identical code and merges the functions (each `If`
  function is a tail call to its `Switch` twin), so the rows differ only by noise.
- **The big switch becomes a table, or a jump table.** Inside step 4c's loop LLVM makes it a range check and an
  80-entry lookup table (`ldrb`, no mispredicts): 1.8x slower than step 4c only for the range checks. In the
  one-character loops it becomes a jump table (an indirect branch per character, `br`), the slowest byte-based form.
  The SIL inliner declined its `@inline(__always)` (a call per character, the table outlined); it is
  `@inline(always)` so the rows compare lookups, not calls.
- **Over Characters the big switch is 64 Character comparisons**, 1,285 instructions a character, 2.7x slower than
  step 0's dictionary. Character ranges also admit more than ASCII: `"A"..."Z"` holds U+212A KELVIN SIGN (canonically
  "K") and letters with combining marks, so the value has to come from `asciiValue` (nil for those; a `!` traps). The
  64-case Character switch accepts the Kelvin sign as "K", as step 0 does (tests pin both).
- **On predictable input the same code is 2–3 times faster.** On a first driver whose bytes came from a Weyl
  sequence's high bits (patterned), discarded work fell to 2–13%: step 1's switch took 12.4 cycles a character (23.4
  random), step 4a's 6.1 (17.4), step 4c's 2.7 (5.5). Branchy decoders measured on non-random text overstate
  themselves; the table rows and step 5 didn't move.
- **Where it fits on the ladder**: written into the early steps' loops, a switch keeps the code at step 1's speed or
  below (0.07–0.18 GB/s); in step 4c's loop it lands with step 4a (0.57 GB/s). Only the big switch in the group loop,
  where LLVM turns it back into a table, reaches step 4b (2.0 GB/s). The table, and then step 5's branch-free
  arithmetic, are what the ladder's later steps need.

# Ten principles, each on a small version of real code

The deck's Part 3 (2026-12-17): each principle illustrated by a reduced version of code from this repository's
parsers, decoders and checksums, before and after, exactly as the slides show it. Sources:
`Sources/Examples/PrinciplesA.swift` (1–5) and `PrinciplesB.swift` (6–10), tests in `Tests/ExamplesTests/Principles*`,
benchmarks in `Benchmarks/ExampleBenchmarks/Principles*.swift` (rows named `Principle N, …`). Baseline `principles`:
M3 Ultra, idle (load average about 3), one run, package-benchmark p50 per iteration (the batch the row names).
Principle 7's half-non-ASCII branch row was run again (baseline `p7check`): 117 µs, the only row that moved more than
4% (a branch-heavy loop's time varies with the predictor's state).

| Row | Instructions | Mallocs | Time | Ratio (time / instructions) |
|---|---:|---:|---:|---|
| 1, Content-Length: String, lowercased | 279 K | 6 | 10 µs | |
| 1, Content-Length: bytes, case folded | 3,353 | 0 | 0.169 µs | 59x / 83x |
| 2, 1,000 ZIP entries: names and fields copied out | 2,638 K | 2,001 | 107 µs | |
| 2, 1,000 ZIP entries: ranges into the directory | 132 K | 1 | 6.04 µs | 18x / 20x |
| 3, 100 Huffman blocks: tables made per block | 1,092 K | 300 | 52 µs | |
| 3, 100 Huffman blocks: tables made once | 573 K | 3 | 34 µs | 1.5x / 1.9x |
| 4, 10,000 records: generic reader, not inlined | 14 M | 0 | 537 µs | |
| 4, 10,000 records: inlinable reader, specialized | 281 K | 0 | 22 µs | 24x / 50x |
| 5, 160,000 bit fields: refill borrows the reader | 3,535 K | 0 | 230 µs | |
| 5, 160,000 bit fields: refill takes values | 2,869 K | 0 | 142 µs | 1.6x / 1.2x |
| 6, 2,000 ZIP headers: a check per field | 103 K | 0 | 4.34 µs | |
| 6, 2,000 ZIP headers: one check per record | 65 K | 0 | 2.83 µs | 1.5x / 1.6x |
| 7, 64 KiB of Latin-1, half non-ASCII: branches | 659 K | 1 | 105 µs | |
| 7, 64 KiB of Latin-1, half non-ASCII: arithmetic | 987 K | 1 | 52 µs | 2.0x faster with 1.5x the instructions |
| 7, 64 KiB of Latin-1, all ASCII: branches | 528 K | 1 | 18 µs | the branch wins on predictable input |
| 7, 64 KiB of Latin-1, all ASCII: arithmetic | 987 K | 1 | 50 µs | |
| 8, 64 KiB ASCII check: early exit | 460 K | 0 | 18 µs | |
| 8, 64 KiB ASCII check: accumulate | 9,023 | 0 | 1.17 µs | 15x / 51x |
| 9, CRC-32 of 1 MiB: table | 7,348 K | 0 | 2,222 µs | |
| 9, CRC-32 of 1 MiB: `crc32x` | 1,181 K | 0 | 98 µs | 23x / 6.2x |
| 10, OR of 64 KiB: one accumulator | 42 K | 0 | 2.67 µs | |
| 10, OR of 64 KiB: four blocks, one accumulator | 15 K | 0 | 1.17 µs | LLVM interleaves it itself |
| 10, OR of 64 KiB: four accumulators | 15 K | 0 | 1.17 µs | 2.3x / 2.8x |

CPU Counters bottleneck shares (useful / instruction delivery / discarded / instruction processing, each metric over
their sum; `Tools/counters` on a driver looping each function for 3 seconds, recorded while other jobs ran:
`~/Scratch/deck-principles-b.noindex/counters-1.txt`, `RESULTS-draft.md`): check per field 80.6 / 0.2 / 0.1 / 19.1,
one check 86.9 / 0.3 / 0.3 / 12.4; Latin-1 branches 19.3 / 43.8 / 36.6 / 0.2, arithmetic 54.5 / 0.1 / 0.1 / 45.4;
ASCII early exit 88.7 / 3.7 / 0.1 / 7.5, accumulate 51.1 / 0.6 / 0.5 / 47.9; CRC table 9.2 / 0.1 / 0.1 / 90.7,
`crc32x` 33.4 / 0.1 / 0 / 66.5; one OR accumulator 50.4 / 0.2 / 0.1 / 49.3, four 84.4 / 0.7 / 0.6 / 14.4.

What the machine code shows (`xcrun objdump -d` of the release benchmark binary): principle 4's unspecialized reader
calls through witness tables (`blr`) and reads field offsets from metadata, about 1,400 instructions a record against
28 inlined; principle 5's borrowing refill loads and stores the reader's state (`ldr`, `stp` of the same address) every
byte, the value version keeps it in registers; principle 6's per-field reader runs 51 instructions with 12 compares a
header, the record reader 32 with one; principle 8's accumulator loop is `ldp q` ×2 and `orr.16b` ×4, 64 bytes in 8
instructions; principle 9 reaches `crc32x` through `import _Builtin_intrinsics.arm.acle` (no C shim). A probe of
store-to-load forwarding (`~/Scratch/deck-review.noindex/sf/`): `ldr; add; stp` of one address runs 7.15 cycles an
iteration on this M3, the same loop with one `str` 1.11.
