# Vectorized JSON in Swift: how BytesJSON reads and writes

BytesJSON reads JSON 64 bytes at a time: comparisons and table lookups turn each block into bit masks, arithmetic on the
masks finds where every token starts, and only then does ordinary code look at the tokens, one by one. This page explains
each step with a worked example, what makes it fast in Swift, how numbers are converted exactly, and what it measures.

**What BytesJSON is.** A module of Bytes, our Swift package for binary data. It reads a whole JSON text into a value,
checks a text without keeping anything, and writes values. The programs built on Bytes use it for messages and reports:
an iperf3-compatible network tester's control connection and results, archive listings, and key-server replies.
<!-- src: Bytes/Sources/BytesJSON; users: swerf, NativeArchives, NativeAEA's WKMS; swurl uses only the escaping -->

**How to read it.** §1 has the API and the results in brief. §2 to §5 follow a text through the reader: UTF-8, the index of
tokens, the values, the numbers. §6 is writing, §7 the parts that Bytes supplies, §8 what Swift needed before the compiler
produced the code we wanted, §9 testing, §10 the measurements, and §11 what is missing.
[Swift to Silicon](FOUNDATIONS.md) explains the CPU behind the timings, and [Fast Swift for Binary Data](OPTIMIZATION.md)
the general techniques.

**The machine.** Unless a line says otherwise, numbers come from an Apple M1 Max (8 performance and 2 efficiency cores),
macOS 27.3, Swift 6.4.4, release builds. Some runs shared the machine with other work: for those we give instruction
counts, which load doesn't change, and say so.
<!-- src: Bytes/Benchmarks/RESULTS.md, the three JSON sections of 2026-12-25 -->

## Contents

- [1. At a glance](#1-at-a-glance)
- [2. First step: is it UTF-8?](#2-first-step-is-it-utf-8)
- [3. Second step: an index of the tokens](#3-second-step-an-index-of-the-tokens)
- [4. Third step: values from tokens](#4-third-step-values-from-tokens)
- [5. Numbers, always the nearest](#5-numbers-always-the-nearest)
- [6. Writing](#6-writing)
- [7. What Bytes supplies](#7-what-bytes-supplies)
- [8. Getting the compiler to agree](#8-getting-the-compiler-to-agree)
- [9. How it is tested](#9-how-it-is-tested)
- [10. Measurements](#10-measurements)
- [11. Limits and open ends](#11-limits-and-open-ends)
- [12. Further reading](#12-further-reading)

## 1. At a glance

### 1.1 The API

```swift
import BytesJSON

let message = try JSONValue(parsing: body.span.bytes)
let streams = message["parallel"]?.integer ?? 1

var reply: JSONObject = ["id": 1, "bytes": .integer(count)]
reply["retransmits"] = 0
output.append(JSONValue.object(reply), style: .compact)
```

`JSONValue` is an enum: `null`, `bool`, `integer` (an `Int64`), `double`, `string`, `array`, `object`. An object keeps its
members in the order they were written, duplicates included, and finds one by going through them: objects in messages
have few members. The input is a `RawSpan`, borrowed bytes from any source, so nothing has to become a `Data` or a `String`
first.

`JSONValue(parsing:maximumDepth:maximumValueCount:invalidText:)` takes the limits that input from a stranger needs: 128
levels of nesting unless told otherwise, a maximum number of values, and whether text that isn't UTF-8 is refused or
repaired. `JSONValue.check` does all of the checking and keeps nothing. Errors are typed (`BytesError`).
<!-- src: Sources/BytesJSON/JSONValue.swift -->

### 1.2 The results in brief

Throughput on an M1 Max, in GB of JSON a second. JSONSerialization is Foundation's parser, which builds its own objects,
so it is comparable with the `JSONValue` column only.

| Text | UTF-8 checked | Tokens indexed | All checked, nothing kept | `JSONValue` | JSONSerialization |
|---|--:|--:|--:|--:|--:|
| Records, 1.1 MB | 55 | 3.5 | 1.5 | **0.36** | 0.12 |
| Numbers, 1.2 MB | 80 | 4.2 | 0.46 | **0.21** | 0.08 |
| Strings, 1.4 MB | 23 | 4.1 | 2.4 | **1.07** | 0.14 |
| 8 KB | 90 | 3.9 | 1.4 | **0.55** | 0.15 |
| 300 bytes | 42 | 3.0 | 1.0 | **0.36** | 0.07 |
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-25: how fast JSON can be read and written" -->

Two things stand out. Finding every token takes a small part of the time, 3 to 4 GB/s whatever the text holds. And what
remains is work that vectors don't help much with: converting numbers, and making arrays and strings to put the values in.
On records, three quarters of `JSONValue`'s time is making the values.

<!-- viz: json-stages -->
| Records, 1.1 MB | GB/s |
|---|--:|
| UTF-8 checked | 55 |
| Tokens indexed | 3.5 |
| All checked, nothing kept | 1.5 |
| `JSONValue` | 0.36 |
| JSONSerialization | 0.12 |
<!-- /viz -->

### 1.3 Why a byte at a time is slow

The obvious parser looks at a byte, switches on it, and moves on. Our first one did, and it is still there (§4.4). It has
three costs:

- **Every byte is loaded and tested by itself.** Inside a string, each byte asks the same three questions: a quote, a
  backslash, a control character?
- **The questions' answers are branches.** Strings and numbers in real JSON are short and of varying length, so the
  branch that ends each one is hard to predict, and a wrong guess throws away the work of a dozen or more cycles.
- **Each step waits for the one before.** Where a string starts isn't known until the last one has ended.

It took 196 to 271 instructions a byte on messages and records. The reader described here takes 33 to 50, for the same
values from the same texts.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-25: JSON read from an index": 301 B 271 → 50, 8 KB 196 → 33, posts 219 → 44 -->

The idea that removes all three is from Geoff Langdale and Daniel Lemire's
[simdjson](https://arxiv.org/abs/1902.08318) (2019): split the work in two. A first stage finds where the tokens are, in
fixed-size blocks and with no branch on what the bytes say. A second stage walks the list it made. BytesJSON follows that
design, with a few differences that suit small texts and Swift.

## 2. First step: is it UTF-8?

JSON text must be UTF-8, and a Swift `String` always is. A string made from unchecked bytes would be checked by the standard
library, one string at a time. It is cheaper to check the whole text once, before anything else, and then copy strings
out of it without asking again.

`UTF8Span(validating:)` in Bytes does it, with two speeds:

- **ASCII, 128 bytes a step.** A byte is ASCII if its top bit is clear, so eight vectors are ORed together and one test
  answers for all of them.
- **Anything else, 16 bytes at a time**, by the method of John Keiser and Daniel Lemire
  ([2021](https://arxiv.org/abs/2010.03090)). Every UTF-8 error but one shows in two neighboring bytes. Three table lookups, on the
  previous byte's two halves and on this byte's high half, each give a set of the errors that are possible, a bit each. The
  AND of the three is the errors that are there. The remaining rule, that long sequences continue long enough, is one
  more comparison. Errors are ORed together and looked at rarely, and 64-byte stretches of ASCII are skipped.

The check's by-product is also useful: a text known to be all ASCII makes strings that Swift can be told are ASCII.
<!-- src: Bytes/Sources/Bytes/UTF8Validation.swift, UTF8Span(validating:) -->

At 23 to 90 GB/s this step is close to free. The 23 is the text with accented and other non-ASCII characters.

If the check fails, the text isn't necessarily refused: with `invalidText: .repaired`, strings are repaired one by one, as
`String(decoding:as:)` would.

## 3. Second step: an index of the tokens

The index is a list of offsets, one for each place the reader has to look:

- `{`, `}`, `[`, `]`, `,`, and `:` outside strings;
- both quotes of a string, and the backslash of each escape between them;
- the first byte of anything else outside strings: a number, `true`, or something that isn't JSON at all.

A string without escapes is therefore two tokens next to each other, and its length is a subtraction: nothing has to look
inside it again.

Each 64-byte block goes through the same steps, with only two branches that depend on the text: a block without
backslashes, which is most of them, skips the work for escapes, and a block with many tokens takes longer to write out
(§3.6).

### 3.1 Sixty-four answers in one word

A **mask** here is a 64-bit integer with a bit for each byte of the block: bit 0 for the first byte. Comparing 16 bytes with
a quote gives 16 bytes of all ones or zeros; four such vectors are packed into 64 bits. NEON has no single instruction for
the packing, so `ByteBlock.mask` in Bytes ANDs the four vectors with the weights 1, 2, 4 … 128 and adds neighboring bytes
three times (`addp`).

Five masks describe the block. Three are plain comparisons:

```swift
quotes      = block.mask { $0.matching(UInt8(ascii: "\"")) }
backslashes = block.mask { $0.matching(UInt8(ascii: "\\")) }
controls    = block.mask { ByteMatches($0.vector .< SIMD16(repeating: 0x20)) }
```

The other two, structure (the six punctuation marks) and blanks (space, tab, line feed, carriage return), would take ten
comparisons. Two table lookups do it instead. `tbl` looks up 16 bytes at once in a table of 16 entries, so each byte is
split into its low and high half, each half is looked up in its own table, and the two results are ANDed:

```swift
let low:  Byte16 = 0x10_00_00_00_00_00_00_00_00_08_0C_01_02_09_00_00
let high: Byte16 = 0x08_00_12_04_00_01_00_01_00_00_00_00_00_00_00_00
return ByteLanes(lanes.vector & SIMD16(repeating: 0x0F)).lookup(in: low.vector)
    & ByteLanes(lanes.vector &>> SIMD16(repeating: 4)).lookup(in: high.vector)
```

The tables are chosen so that a bit survives the AND only for the right bytes: 1 for brackets, 2 for the comma, 4 for the
colon, 8 for tab, line feed, and carriage return, 16 for the space. Take the comma, `0x2C`: entry C of the low table is 2,
entry 2 of the high table is 0x12 (comma or space), and 2 AND 0x12 is 2. A `<` is `0x3C`: entry 3 of the high table is 4
(colon), and 2 AND 4 is nothing. One pair of lookups answers for all ten characters.
<!-- src: Sources/BytesJSON/JSONIndexer.swift, Classes -->

### 3.2 Which quotes are real

A quote after a backslash is part of the string, unless that backslash is itself escaped. In a run of backslashes every
other one escapes the next byte, so what matters is whether a run's length is odd. Counting would be a loop. simdjson's
trick is a subtraction, whose borrow runs through a whole run in one step:

```swift
let odd: UInt64 = 0xAAAA_AAAA_AAAA_AAAA
let candidates = block.backslashes & ~isEscaped
let codes = ((candidates &<< 1 | odd) &- candidates) ^ odd
escaped = codes ^ (block.backslashes | isEscaped)   // bytes that a backslash before them escapes
escapes = codes & block.backslashes                 // backslashes that escape something
isEscaped = escapes &>> 63                          // carried to the next block
```

What is left is `quotes = block.quotes & ~escaped`: the quotes that open and close strings.

### 3.3 What is inside a string

Between an opening and a closing quote the number of quotes so far is odd; outside it is even. So "inside a string" is
the running XOR of the quote mask: each bit is the XOR of all quote bits up to it.

```swift
let strings = quotes.prefixXOR ^ isInString
```

A running XOR of 64 bits is six shifts and XORs, or one instruction. Carry-less multiplication (`pmull`, meant for
cryptography and checksums) multiplies polynomials whose additions are XORs; multiplying by all ones XORs together the mask
shifted by 0, 1, 2 … 63, which is exactly the running XOR. `UInt64.prefixXOR` in Bytes is that instruction.

`isInString` is all ones if the last block ended inside a string, which flips the whole answer.
<!-- src: Sources/Bytes/BitMasks.swift -->

### 3.4 Putting the tokens together

```swift
invalid |= block.controls & strings | block.backslashes & ~strings
let scalars = ~(block.structure | block.blanks | strings | quotes)
let scalarStarts = scalars & ~(scalars &<< 1 | isInScalar)
var tokens = block.structure & ~strings | quotes | escapes | scalarStarts
```

Whatever isn't punctuation, blank, or string is part of a number or a word, and its first byte is one whose neighbor to
the left isn't. Two rules of the grammar are checked on the way for the whole text: no bare control character in a string,
no backslash outside one. Anything else that's wrong, such as `nul` or `1.2.3`, is a token like any other, and the next
stage refuses it.

Three bits of state carry from block to block: the next byte is escaped, the block starts in a string, the block starts
inside a number or word. That is all the first stage remembers.

### 3.5 A block, worked through

Here are 64 bytes of an object. It has an escaped quote, a comma and a colon that could be mistaken for structure, a
string that ends in an escaped backslash, and a number that may go on in the next block. The figure lets you type
your own.

<!-- viz: json-masks -->
```text
{"a":"x, \"y\"", "b":[-12.5e3, true, null], "path":"C:\\", "n":0
.1.1.1....1..11..1.1........................1....1.1....1..1.1..  quotes, all
.........1..1.........................................11........  backslashes
1...1..1.......1....11.......1.....1.....11.......1..1...1....1.  structure, all
........1.......1.............1.....1......1..............1.....  blanks, all
..........1..1.........................................1........  escaped
.1.1.1........1..1.1........................1....1.1....1..1.1..  quotes that count
.11..111111111...11.........................11111..11111...11...  strings
......................1111111..1111..1111......................1  numbers and words
......................1........1.....1.........................1  … their first bytes
11.111...1..1.11.1.1111......1.1...1.1...11.1....111..1.11.1.111  tokens
```

31 tokens: 0 1 3 4 5 9 12 14 15 17 19 20 21 22 29 31 35 37 41 42 44 49 50 51 54 56 57 59 61 62 63.
<!-- /viz -->
<!-- src: computed by a script from JSONIndexer.swift's formulas -->

The comma at byte 7 and the colon at byte 53 are in the structure mask and not among the tokens: they are inside
strings. The quote at byte 56 closes its string although a backslash precedes it, because that backslash is escaped.
And the last byte, a `0`, is part of a number, so the next block starts with `isInScalar` set: if it begins with `.5`, no new
token starts there.

### 3.6 From a mask to a list

The mask becomes offsets by finding the lowest set bit (`rbit` and `clz`), storing its position, and clearing it. A loop that
stops after the last bit would end on a hard-to-predict branch once a block, so eight are written each time, whether or not there
are eight. What is written past the last is overwritten by the next block or never read. A block has 8 or fewer tokens, or
9 to 16, or more, and only that choice is a branch.

The offsets are 16-bit and relative to the start of a **chunk** of seven blocks, 448 bytes. The reader asks for the next
chunk when it has used up this one. simdjson indexes the whole document first; ours needs 1 KB of stack for any size of text
and no allocation, and the list stays in the L1 cache. That suits a 300-byte message as well as a megabyte.

The text's last, partial block is copied beside blanks, which add no tokens.
<!-- src: JSONIndexer.swift: blockCount 7, capacity 512 (7 × 64 + room for 7 written past the last) -->

## 4. Third step: values from tokens

### 4.1 Walking the list

The second stage is a recursive descent parser, the kind anyone would write by hand, except that "the next token" is a load
from the list. It never skips blanks, looks for the end of a string, or asks how long a number is before it starts. The
byte at the token's offset says what comes: a quote, a digit, a bracket, a letter.

```swift
switch byte(atToken: offset) {
case UInt8(ascii: "\""): return try .string(string(at: offset))
case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return try number(at: offset)
case UInt8(ascii: "{"): return try .object(object(depth: depth))
case UInt8(ascii: "["): return try .array(array(depth: depth))
…
```

The grammar is checked as it goes: after a value there must be a comma or the closing bracket, after a name a colon. A
number or a word has to be followed by a blank, a mark, or the text's end, since the index only knows where it started.

### 4.2 Strings

If the token after an opening quote is a closing quote, the string is the bytes between them. They were validated with the whole
text (§2), so they are copied into a `String` unchecked, and marked as ASCII when the text is.

If it is a backslash, the string is put together in a buffer that is kept for the next one with escapes: copy the bytes up to
the escape, decode it, continue at the next token. A `\u` escape for a character beyond 16 bits needs a second one right
after it, which is the next token too.

### 4.3 Arrays without guessing their size

An array's length isn't known until its closing bracket. Growing each array as elements come costs several
allocations, and copies. So all arrays being read share one stack: elements are pushed as they are read, and at the
closing bracket the ones since the opening bracket move into an array made at exactly that size. Objects' members have a stack
of their own. Each array and object is one allocation, and a 300-byte message with nested objects takes 6 in all, an 8 KB one
80.
<!-- src: Sources/BytesJSON/JSONIndexReader.swift, JSONStack; allocations: the thresholds, 6 for 301 bytes, 80 for 8 KB -->

### 4.4 When something is wrong

The fast reader knows that a text is wrong, not always what is wrong first: a control character in the last string stops the
index before the reader has seen a missing comma before it. So the reader's error is thrown away, and a second reader, a plain
one that goes byte by byte, reads the text again and reports the first thing it meets. Refused texts cost both readings.
Accepted ones, nearly all, never touch it. A limit that was exceeded is reported directly.

The plain reader has a second job. It is simple enough to be believed, so the tests compare the fast one with it on every text
(§9).

### 4.5 Checking without keeping

`JSONValue.check` runs the same walk and keeps nothing: strings are found, escapes decoded and dropped, numbers converted and
dropped. It is the ceiling for a reader that puts values straight into a program's own types: 1.0 to 1.5 GB/s for messages
and records, against 0.36 to 0.55 for `JSONValue`. We have no such reader yet (§11).

## 5. Numbers, always the nearest

A number in JSON is decimal; a `Double` is binary. Reading one correctly means finding the `Double` nearest to what was
written, for any number of digits, and most of the work of a fast parser of numbers is avoiding the slow general case.
BytesJSON tries four ways, each taking what the one before can't.

### 5.1 The digits

Eight ASCII digits fit in a 64-bit register. `asciiDigitRun(at:)` in Bytes loads eight bytes, XORs them with `0x3030…30` so that
digits become 0 to 9, finds the first byte above 9 with an addition whose carries stay in their bytes, and combines eight
digits with three multiplications: into pairs, fours, and eight. There is no loop over the digits.
<!-- src: Sources/Bytes/ASCIIDigitRuns.swift -->

An integer that fits in `Int64` is done at this point.

### 5.2 One operation

If the digits form an integer up to 2⁵³ and the power of ten is between −22 and 22, both are exact as `Double`s. One
multiplication or division then rounds once, which is the correct result (William Clinger, 1990). `12.034517` is
12034517 ÷ 10⁶. Most numbers in real JSON end here.

### 5.3 128 bits, exactly

With up to 19 digits and powers up to ±27, the digits fit in 64 bits, and so does the power of five (10ⁿ is 5ⁿ · 2ⁿ, and the
power of two only changes the exponent). The 128-bit product, or the quotient of 128 by 64 bits with its remainder, is exact.
Its top 64 bits, with the lowest set if anything is left below them, round to the nearest `Double` in one conversion.

### 5.4 128 bits, with a bound on the error

For any other exponent, the power of five is a product of two table entries: one of 28 small powers, exact in 64 bits, and one of
25 large ones, cut to 128 bits. That's 50 words of table for the whole range of `Double`. Digits past the nineteenth are
dropped too, so the true value lies in a small interval. If both ends of the interval round to the same `Double`, that's the
answer.

### 5.5 Every digit

If they don't, the number lies next to the midpoint between two `Double`s, and only all of its digits can tell on which side.
They are compared with the midpoint as large integers of 2,624 bits, on the stack. No midpoint has more than about 770
significant digits, so later ones only matter by being nonzero. This is rare, and it is bounded: a number of 767 digits that is
exactly a tie, followed by 200 zeros, takes 16 thousand instructions, and nothing is allocated.

### 5.6 Why not the standard library's

The first version handed the hard numbers to `Double(_:)`, and the tests found inputs that it gets wrong in Swift 6.4.4: a
valid number of 429 digits stops the process, some values next to 2⁻¹⁰²¹ come back halved, a tie followed by zeros past
about 768 digits is misrounded, and very long numbers are refused. macOS' `strtod` stops the process on some numbers next to a tie too.
For a parser of other people's bytes, a crash on valid input is a denial of service. All conversions are BytesJSON's own now.
<!-- src: JSONNumber.swift doc comment; Benchmarks/RESULTS.md "JSON's numbers, names, and the dead stack" -->

The new code is also cheaper on what used to be the slow path. Instructions to read one number, before and after:

| Number | Before | After | Way |
|---|--:|--:|---|
| `12.034517` | 858 | 864 | one operation |
| `0.12345678901234567` | 985 | 991 | 128 bits, exactly |
| `0.0012345678901234567` | 2,659 | 1,060 | 128 bits, exactly |
| `1.2345678901234567e-45` | 2,721 | 1,109 | bounded |
| `1e300` | 1,975 | 1,012 | bounded |
| `2.2250738585072014e-308` | 5,910 | 1,132 | bounded |
| `3.141592653589793238462` | 2,960 | 1,677 | bounded |
| 54 digits, next to a tie | 5,153 | 3,744 | every digit |
| 767 digits and 200 zeros, a tie | 106,094 | 15,959 | every digit |

These are for a whole call on a text that holds one number, so several hundred instructions of each are the call itself.
<!-- src: Benchmarks/RESULTS.md "2026-12-25: JSON's numbers, names, and the dead stack", first table; the last column follows from JSONNumber.swift's conditions -->

## 6. Writing

Writing is easier than reading: the program knows what comes next. Three things take the time.

- **Escaping.** Only quotes, backslashes, and control characters have to be escaped. `append(jsonEscapingUTF8:)` looks for the
  next one 16 bytes at a time and copies everything up to it at once. Text without any, the usual case, is one scan and one
  copy: 6.4 instructions a byte on paragraphs where a byte at a time took 24.
- **Doubles.** The standard library already finds the shortest digits that read back as the same value. What it cost was
  making a `String` and then taking its bytes; the bytes are used directly now, which halves the instructions for `0.1`
  (1,709 to 821).
- **Integers** are written with Bytes' decimal conversion, without a `String`.

A program that knows its output's structure can write names and punctuation as constants and call these pieces itself. For
records that's 1.4 GB/s against 0.5 for building a `JSONValue` and writing it. Two styles exist: compact, and an indented one
that matches cJSON's, since the network tester writes its reports as iperf3 does.
<!-- src: Bytes/Sources/Bytes/JSONEscaping.swift; JSONWriting.swift; RESULTS.md tables -->

The escaping lives in Bytes' core module, not in BytesJSON. A download tool that only escapes strings for one report would otherwise
link the whole reader, which cost it 0.3 million instructions at every launch.
<!-- src: JSONEscaping.swift, first comment -->

## 7. What Bytes supplies

BytesJSON has no C and no intrinsics of its own. What it needs from the machine comes from the general parts of Bytes, which the
[HTTP parser](../HTTPBytes/WRITEUP.md), checksums, and archive readers share:

| From Bytes | What it does here |
|---|---|
| `RawSpan` readers | bounds-checked access to borrowed bytes; no copy into the parser |
| `UTF8Span(validating:)` | the whole text checked once |
| `ByteBlock` and `mask` | 64 bytes tested into one 64-bit mask |
| `ByteLanes.lookup`, `matching`, `ByteMatches` | 16-byte table lookups and comparisons with names |
| `UInt64.prefixXOR` | a mask of quotes to a mask of strings, by `pmull` |
| `asciiDigitRun(at:)` | eight digits in one word |
| `firstByteOffset(where:from:)` | the next byte to escape, 16 at a time |
| `append(copying:)`, `append(asciiDecimal:)` | output without temporary strings |
| `Byte16` literals | lookup tables that are constants in the instructions, not globals behind a lazy initializer |
| `BytesError` | typed errors, no allocation to throw one |

Each has a portable form in plain Swift for machines without the instructions, or for builds that don't want the C module with its
one-line wrappers. The portable build of the reader takes 53, 36, 54, 74, and 20 instructions a byte on the five texts of §10
where the default one takes 50, 33, 44, 71, and 10.
<!-- src: Benchmarks/RESULTS.md "JSON read from an index", the portable build's line -->

[Fast Swift for Binary Data §7](OPTIMIZATION.md#7-scanning-and-shuffles-bytelanes-bytematches-groupshuffle-cbytesneon)
describes the scanning types by themselves.

## 8. Getting the compiler to agree

The algorithm is well known. Most of the work was making Swift and LLVM produce the code it describes. What came up, with the
general lesson in each:

- **A clever optimizer undid the mask.** Packing 64 comparisons into a word is an AND with constant weights and three pairwise
  additions. LLVM understood the weights and "simplified" 39 instructions into 173. The weights now pass
  through an empty `asm` statement, which generates no instruction and hides that they are constant.
- **A nested function wasn't inlined.** The lookup was called eight times a block. As a static function with
  `@inline(__always)` it disappears into the loop.
- **State in locals.** The three carries are copied into local variables before the loop and stored back after it. As
  stored properties they went through memory in each block.
- **Arrays through generic code.** `Array(unsafeUninitializedCapacity:)` looked like the way to make an array at its exact
  size. It went through unspecialized code with a metadata lookup for each array. `reserveCapacity` and `append` didn't.
- **Lazy globals.** A `static let` that needs code to initialize is checked at each access. Tables are `InlineArray` literals,
  which are data.
- **Rare paths apart.** Escapes, long numbers, and refills are functions of their own that are never inlined, so the common
  path stays small enough to keep in registers.

None of this shows in the source as a mistake, and all of it can come back with the next compiler or the next edit. So the
compiled code is checked on every build that matters: a list of patterns says that the index has no scalar load and no lane
moved by itself, that its bit loop calls nothing, that the reader contains no allocation through generic code, no
retain, and no lazy global, and that the escaping scan is vectorized.
<!-- src: Bytes/codegen-gates.tsv, the JSON rows -->

## 9. How it is tested

- **Two readers, one answer.** Every test text goes through the fast reader, the byte-by-byte reader, the public call, and
  `check`. All must agree on accepting it, and the values must be equal, doubles by their bits.
- **Random documents**, whole and with a byte changed: in the long run, 16 seeds of 4,000 documents with 12 changes each.
- **Every cut, every byte.** Samples are cut at every position, and every byte is replaced by each of the 255 others.
- **The block edges.** Runs of backslashes of every length across bytes 64 and 448, strings and numbers that cross them,
  texts that end on them.
- **Numbers at their worst.** The exact midpoint in every one of the 2,098 powers of two that `Double` has, followed by 0, 200,
  and 900 zeros, and with a digit just above and below; and 1.6 million random numbers in the long run.
- **JSONSerialization** as an outside opinion.

The tests found one wrong number in the first form of the new reader: `0e27`. The exact conversion shifts leading zeros out of the
digits, and a zero has nothing else.
<!-- src: Bytes/Tests/BytesJSONTests; RESULTS.md -->

## 10. Measurements

All on an M1 Max, Swift 6.4.4. The three tables are from separate runs, so compare within a table, not across them.

**Reading into `JSONValue`.** Instructions for each byte of text, then MB/s. Other work shared the machine: trust the
instruction counts more than the times.

| Text | Byte by byte | Index | JSONSerialization | Byte by byte, MB/s | Index | JSONSerialization |
|---|--:|--:|--:|--:|--:|--:|
| A result message, 301 B | 271 | **50** | 218 | 58 | **341** | 65 |
| Its intervals, indented, 8 KB | 196 | **33** | 104 | 82 | **526** | 144 |
| Posts, 1.10 MB | 219 | **44** | 124 | 69 | **351** | 110 |
| Coordinates, 1.20 MB, half with 15 to 17 digits | 236 | **71** | 204 | 66 | **203** | 80 |
| Paragraphs with escapes, 1.38 MB | 38 | **10** | 94 | 388 | **1,003** | 138 |
<!-- src: Benchmarks/RESULTS.md "2026-12-25: JSON read from an index", Parse table -->

**Writing.** "Before" escaped a byte at a time.

| Text | Before | After | JSONSerialization | Before, MB/s | After | JSONSerialization |
|---|--:|--:|--:|--:|--:|--:|
| 301 B | 80 | **73** | 210 | 191 | **217** | 72 |
| 8 KB | not measured | **46** | 150 | not measured | **320** | 96 |
| Posts | 36 | **25** | 209 | 369 | **511** | 65 |
| Coordinates | 148 | 148 | 494 | 100 | 100 | 25 |
| Paragraphs | 24 | **6.4** | 148 | 539 | **1,320** | 92 |
<!-- src: the same, Write table -->

**The ceiling for writing**, in GB/s:

| Text | Pieces of known structure | `JSONValue` | JSONSerialization |
|---|--:|--:|--:|
| Records | **1.4** | 0.5 | 0.07 |
| Numbers | **0.2** | 0.18 | 0.03 |
| Strings | 1.3 | **1.35** | 0.09 |
<!-- src: "how fast JSON can be read and written", Write table -->

Coordinates gain least both ways, because converting numbers is nearly all there is to them.

In a program: listing an archive as JSON, `unwrap list -j`, takes 27% fewer instructions.
<!-- src: RESULTS.md, unwrap list -j −27% -->

We haven't compared with simdjson itself or with other Swift packages. JSONSerialization is what these programs would have used
otherwise. The numbers above say nothing about how close this comes to the best C++.

## 11. Limits and open ends

- **No `Codable` and no reader into a program's own types.** `check` shows what one could reach. It would need the walk of §4
  with the destination supplied by the caller, probably by a macro.
- **Whole texts only.** The index carries its state across chunks, so reading from pieces is possible, but nothing here
  does it.
- **A large document as `JSONValue` takes many times its size in memory**, since each value is a value of its own. It is
  meant for messages and reports.
- **Numbers dominate** what remains: 0.46 GB/s of coordinates even when nothing is kept. For reading, several digits' runs
  could be converted together; for writing, a shortest-digits algorithm that writes straight to bytes.
- **Refused texts cost two readings.** The first can't always tell what comes first.
- **No M3 Ultra run** of the whole reader yet, nor one on x86.

## 12. Further reading

- Geoff Langdale and Daniel Lemire, [Parsing Gigabytes of JSON per Second](https://arxiv.org/abs/1902.08318), 2019: the two
  stages.
- John Keiser and Daniel Lemire, [Validating UTF-8 In Less Than One Instruction Per
  Byte](https://arxiv.org/abs/2010.03090), 2021.
- William D. Clinger, How to Read Floating Point Numbers Accurately, 1990.
- Daniel Lemire, [Number Parsing at a Gigabyte per Second](https://arxiv.org/abs/2101.11408), 2021: the bounded way with one
  128-bit product.
- [RFC 8259](https://www.rfc-editor.org/rfc/rfc8259): JSON.
- [HTTPBytes](../HTTPBytes/WRITEUP.md): the same masks applied to HTTP/1 heads.
- [Networking](NETWORKING.md): where the messages come from.
