# Vectorized JSON in Swift: how BytesJSON reads and writes

A JSON parser has to look at every byte of a text, and the obvious way, one byte at a time with a branch for each,
leaves most of a processor idle. BytesJSON has two faster ways. One turns every 64 bytes into a few dozen bit masks, and
arithmetic on the masks checks the whole grammar, without asking what any token is. The other goes from value to value
and converts each as it meets it. This page explains both, how numbers are converted exactly, and how they compare with
the fastest parsers of other languages.

**What BytesJSON is.** A module of Bytes, our Swift package for binary data. It checks a text without keeping anything,
reads it whole or value by value, reads JSON Lines, also from bytes that arrive in pieces, and reads and writes a
program's own types. The programs built on Bytes use it for messages and reports: an iperf3-compatible network tester's
control connection and results, archive listings, and key-server replies. The masks are the way to check a text, or to
find a few values in it. The one pass from value to value is faster when all of them are wanted: a tree, or a program's
own types.
<!-- src: Bytes/Sources/BytesJSON; users: swerf, NativeArchives, NativeAEA's WKMS (all by JSONValue; none uses @JSONRecord yet); swurl uses only the escaping -->

**How to read it.** §1 has the API and the results in brief. §2 is what both ways start with, the check for UTF-8. §3 is
the grammar on masks and §4 what is read from it; §5 is the one pass, with the types. §6 is numbers, §7 writing, §8 the
parts that Bytes supplies, §9 what Swift needed before the compiler produced the code we wanted, §10 testing, §11 the
measurements, and §12 what is missing. Terms are in **bold** where they are explained, and the [Glossary](#glossary)
collects them. [Swift to Silicon](FOUNDATIONS.md) explains the CPU behind the timings, and [Fast Swift for Binary
Data](OPTIMIZATION.md) the general techniques.

**The machines.** Speeds come from an Apple M3 Ultra (24 performance and 8 efficiency cores, 256 GB) with macOS 27.3.1
and Swift 6.4.4: release builds, one thread unless a line says otherwise. What single steps cost, and what a change to
one of them brought, was measured on an Apple M1 Max (8 performance and 2 efficiency cores), and the text says so each
time. Compare numbers of one machine with each other only.
<!-- src: JSONComparison/RESULTS.md "2026-12-31: everything on the M3 Ultra"; M1 Max: Bytes/Benchmarks/RESULTS.md, the JSON sections of 2026-12-25 to 2026-12-29 -->

## Contents

- [1. At a glance](#1-at-a-glance)
- [2. First step: is it UTF-8?](#2-first-step-is-it-utf-8)
- [3. Second step: the grammar, on masks](#3-second-step-the-grammar-on-masks)
- [4. From the index: some of a text](#4-from-the-index-some-of-a-text)
- [5. All of a text, in one pass](#5-all-of-a-text-in-one-pass)
- [6. Numbers, always the nearest](#6-numbers-always-the-nearest)
- [7. Writing](#7-writing)
- [8. What Bytes supplies](#8-what-bytes-supplies)
- [9. Getting the compiler to agree](#9-getting-the-compiler-to-agree)
- [10. How it is tested](#10-how-it-is-tested)
- [11. Measurements](#11-measurements)
- [12. Limits and open ends](#12-limits-and-open-ends)
- [Glossary](#glossary)
- [Further reading](#further-reading)

## 1. At a glance

### 1.1 The API

How to read depends on what the program wants to have afterwards. "Masks" and "one pass" are the two ways:

| Wanted | Call | Way | Makes |
|---|---|---|---|
| Is it JSON? | `JSONReader.validate(text)` | masks | nothing |
| A few values of a text | `JSONReader`, `JSONView` | masks | an index, used again for the next text |
| The program's own types | `@JSONRecord`, `Post(json: text)` | one pass | the types |
| Each value once | `JSONVisitor` | one pass | nothing |
| A tree to keep and change | `JSONValue(json: text)` | one pass | arrays, strings, and numbers of its own |
| Values that arrive over time | `JSONStream(.lines)`, `JSONStream(.elements)` | either | views or types, one after another |
| Lines or an array in memory | `JSONLines`, `readConcurrently` | one pass | the types, on one core or all |
| Types that are `Decodable` already | `JSONTextDecoder` | masks | the types |
| The same types, written | `JSONTextEncoder` | | bytes |

```swift
import BytesJSON
import BytesJSONMacros

@JSONRecord(names: .snakeCase)
struct Post {
    var id: Int
    var createdAt: String              // "created_at" in the text
    var text: String
    var user: User                     // another record
    var likes: Int?                    // may be missing or null
}

let post = try Post(json: body.span.bytes)

var reader = JSONReader()
let view = try reader.read(body.span.bytes)
if let likes = view["likes"]?.integer { … }           // converted now, and only this one

var message = try JSONValue(json: body.span.bytes)    // a tree that owns its memory

var writer = JSONTextWriter()                         // keeps its memory from one text to the next
writer.write(post)
connection.send(writer.bytes)
```

The input is a `RawSpan`, borrowed bytes from any source, so nothing has to become a `Data` or a `String` first. A type,
a tree, or a view is only handed out once all of its text has been checked, the parts that nobody asked for too. Only a
visitor sees values before the end is known to be right.

`JSONValue` is an enum: `null`, `bool`, `integer` (an `Int64`), `double`, `string`, `array`, `object`. An object keeps
its members in the order they were written, duplicates included, and finds one by going through them: objects in
messages have few members.

The readers take the limits that input from a stranger needs: 128 levels of nesting unless told otherwise, and for
`JSONValue` a maximum number of values and whether text that isn't UTF-8 is refused or repaired. Errors are typed. Those
of the one-pass readers (`JSONReadingError`: types, trees, visitors) say what was wrong, at which byte, and by which
names and indices one gets there.
<!-- src: Sources/BytesJSON/JSONReader.swift, JSONView.swift, JSONStream.swift, JSONReadable.swift, JSONReadingError.swift, JSONVisitor.swift, JSONLines.swift, JSONValue.swift, JSONReading.swift; BytesJSONMacros/JSONMacros.swift; BytesJSONAsync/ParallelReading.swift -->

### 1.2 The results in brief

GB of JSON a second, geometric means over 20 texts (types: 5 texts, enums: 5, lines: 3), each parser with its best
options for this CPU. The jobs differ in what has to be done, so compare within a row:

<!-- viz: json-parsers -->
| Job, on an M3 Ultra | BytesJSON | Others |
|---|--:|---|
| Validate: UTF-8 and the whole grammar, nothing kept | **4.13** | 1.95 glaze, 1.77 serde_json, 1.73 sonic-rs |
| Find: every value found, in memory used again. The others convert numbers and strings too | **3.30** | 2.79 simdjson, 2.62 yyjson |
| Visit: every name, string, and number read once | **2.52**; 1.81 from the index | 2.30 simdjson's On-Demand, which checks only what it goes past, 2.16 yyjson, 2.09 simdjson |
| A tree that owns its memory (`JSONValue`) | **0.939** | 0.709 glaze, 0.539 serde_json, 0.183 JSONSerialization |
| Types read, by `@JSONRecord` | **1.78**; 1.16 by swift-serialization's macros, 0.540 by `Decodable` | 1.77 glaze, 1.63 when it checks for UTF-8 as BytesJSON always does, 1.61 On-Demand, 1.36 sonic-rs, 1.13 direct-json, 1.09 serde_json, 0.568 swift-serialization, 0.153 JSONDecoder |
| Enums with values, by `@JSONRecord` | **0.976** | 0.596 sonic-rs, 0.478 serde_json |
| JSON Lines, in memory | 3.46; 2.80 from pieces of 64 KB | 3.02 simdjson, **3.91** with a second thread |
| A tree written | **3.86** | 3.00 yyjson, 1.73 glaze, 1.57 sonic-rs, 1.14 serde_json, 0.139 JSONSerialization |
| Types written, by `@JSONRecord` | **5.44** | 4.16 glaze, 2.87 sonic-rs, 2.27 direct-json, 1.82 serde_json, 0.788 swift-serialization, 0.103 JSONEncoder |
<!-- /viz -->
<!-- src: JSONComparison/RESULTS.md "2026-12-31: everything on the M3 Ultra", geometric means of walk, validate, find, value, write, lines; typed, write, enums -->

BytesJSON is first on one thread in each row, by 1% for types against glaze without its check for UTF-8, and by 2.1
times for validating. These are means. On single texts others win: simdjson or yyjson find values faster in 7 of the 20
texts, and glaze reads some types and writes one text of coordinates faster (§11). The 24 performance cores together
check 50 MB of JSON Lines at 52.8 GB/s, 14 times as fast as one.
<!-- src: JSONComparison/RESULTS.md, 2026-12-31: 1.78 / 1.77; 4.13 / 1.95 = 2.12; "Where it's behind"; lines, 50 MB: 52.75 / 3.65 = 14.5 -->

### 1.3 Why a byte at a time is slow

Take the text `{"likes":12}`. Its **tokens**, the smallest parts that mean something, are a bracket, a name, a colon, a
number, and a bracket. The obvious parser looks at a byte, switches on it, and moves on: twelve bytes, twelve branches.
We have such a parser too, for a job of its own (§4.5). It has three costs:

- **Every byte is loaded and tested by itself.** Inside a string, each byte asks the same three questions: a quote, a
  backslash, a control character?
- **The questions' answers are branches.** A CPU guesses which way a branch goes and works on ahead. Strings and numbers
  in real JSON are short and of varying length, so the branch that ends each one is hard to predict, and a wrong guess
  costs an M3 Ultra about 18 cycles.
- **Each step waits for the one before.** Where a string starts isn't known until the last one has ended.

Read that way, messages and records take 196 to 271 instructions a byte.
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/summary.tsv, branch mispredict 17.7; Bytes/Benchmarks/RESULTS.md "2026-12-25: JSON read from an index": 301 B 271, 8 KB 196, posts 219 (instructions, so of any machine) -->

Geoff Langdale and Daniel Lemire's [simdjson](https://arxiv.org/abs/1902.08318) (2019) removed most of that by splitting
the work in two. A first stage finds where the tokens are, in fixed-size blocks and with no branch on what the bytes
say. A second stage walks the list it made and checks the grammar, with a branch or more for each token.

With that design the second stage is most of the time. On an M1 Max, our version of it validated at 1.43 GB/s, though
finding the tokens ran at 3.6. So the question is whether the second stage needs tokens at all. If a mask can say where
the numbers are, another can say where they end, and a third what may stand there. The grammar becomes more masks, and
the branches go. That validated the same texts on the same machine at 3.00 GB/s, and is §3.
<!-- src: M1 Max only: measurements before it was built (1.43, index 3.59); Bytes/Benchmarks/RESULTS.md: 1.43 → 3.00, over 17 texts -->

It is no answer for a program that wants every value. The masks say where values are, and reading them is then a second
pass over the text. §5 goes the other way: once over the text, with branches, but arranged so that the CPU guesses them
and the third cost, the waiting, disappears.

## 2. First step: is it UTF-8?

JSON text must be **UTF-8**, in which a character takes one to four bytes. Bytes below 0x80 are **ASCII**, a character
each. A longer character begins with a **lead byte**, which says how many follow, and those are **continuation bytes**,
80 to BF: `é` is C3 A9, and `€` is E2 82 AC. Much can be wrong with such bytes: a lead byte with nothing after it, a
continuation byte that nothing announced, a character written in more bytes than it needs.
<!-- src: https://www.rfc-editor.org/rfc/rfc3629, section 3 -->

A Swift `String` is always valid UTF-8. A string made from unchecked bytes would be checked by the standard library, one
string at a time. It is cheaper to check the whole text once, before anything else, and then copy strings out of it
without asking again.

`UTF8Span(validating:)` in Bytes does it, with two speeds:

- **ASCII, 128 bytes a step.** A byte is ASCII if its top bit is clear, so eight vectors are ORed together and one test
  answers for all of them.
- **Anything else, 16 bytes at a time**, by the method of John Keiser and Daniel Lemire
  ([2021](https://arxiv.org/abs/2010.03090)). Every UTF-8 error but one shows in two neighboring bytes. Three table
  lookups, on the previous byte's two halves and on this byte's high half, each give a set of the errors that are
  possible, a bit each. The AND of the three is the errors that are there. The remaining rule, that long sequences
  continue long enough, is one more comparison. Errors are ORed together and looked at rarely, and 64-byte stretches of
  ASCII are skipped.

Here is the second one at work on a few bytes. Each of the eight error bits has a meaning: 01 is "a lead byte without a
continuation", 80 is "two continuation bytes in a row", and so on. The first table says which errors are possible after
a byte with this upper half, the second and third narrow that down, and only a bit that is in all three answers is an
error. Follow the lane with 20, a space, in the lower example:

<!-- viz: json-utf8 -->
```text
 "fé €1", which is right
 text                         66   C3   A9   20   E2   82   AC   31
 the byte before              00   66   C3   A9   20   E2   82   AC
 by its upper half            02   02   21   80   02   15   80   80
 by its lower half            E7   CB   83   CB   E7   83   83   CB
 by this byte's upper half    01   01   BA   01   01   E6   BA   01
 AND                          00   00   00   00   00   00   80   00
 third or fourth byte due     00   00   00   00   00   00   80   00
 XOR: errors                  00   00   00   00   00   00   00   00

 66 C3 20 31, a character cut in the middle, which is wrong
 text                         66   C3   20   31
 the byte before              00   66   C3   20
 by its upper half            02   02   21   02
 by its lower half            E7   CB   83   E7
 by this byte's upper half    01   01   01   01
 AND                          00   00   01   00
 third or fourth byte due     00   00   00   00
 XOR: errors                  00   00   01   00      a lead byte without a continuation
```
<!-- /viz -->
<!-- src: computed with the tables of Bytes/Sources/Bytes/UTF8Validation.swift, _utf8Errors(_:previous1:previous2:previous3:) -->

Sixteen bytes take three lookups and a few logical operations, whatever the text says, and no branch depends on a
character. The AND reports two continuation bytes in a row for `€` too, which is right there, so where the bytes before
say that a third or fourth byte is due, the last step takes that bit away. Where it is due and missing, the same step
sets it.

The check's by-product is also useful: a text known to be all ASCII makes strings that Swift can be told are ASCII.
<!-- src: Bytes/Sources/Bytes/UTF8Validation.swift, UTF8Span(validating:) -->

At 23 to 90 GB/s on an M1 Max this step is close to free. The 23 is a text with accented and other non-ASCII characters.
<!-- src: M1 Max only: Benchmarks/RESULTS.md "how fast JSON can be read and written", UTF-8 column -->

If the check fails, the text isn't necessarily refused: with `invalidText: .repaired`, `JSONValue` reads a copy of it
repaired as `String(decoding:as:)` would. Each string comes out as it would by itself, because the quotes and
backslashes around the damage are ASCII, which ends any broken sequence.

## 3. Second step: the grammar, on masks

This step goes over the text once, 64 bytes at a time, and answers two questions together: is it JSON, and where is each
value? A **mask** here is a 64-bit integer with a bit for each byte of the block, bit 0 for the first byte. Nearly
everything below is logic and addition on such words, the same for every block whatever it says.

The formulas are the same for every text. How the work is arranged differs: to validate, one loop does all of it for a
block and then takes the next. The index of a text of 256 bytes or more is made in several short loops, each over 1 KB
(§3.10).

A few things do branch: a block without backslashes skips the work on escapes, a block that is all inside one string
skips everything else, a block without exponents skips those, and brackets and the words `true`, `false`, and `null` are
gone through one by one.

### 3.1 Sixty-four bytes as eight words

The usual way to a mask is a comparison: 16 bytes with a quote, four times, and then packing the four results into 64
bits. That is the right way for two or three masks. This reader needs more than a dozen of every block, and more of
some.

So the block is turned on its side first. Its 64 bytes of 8 bits become 8 words of 64 bits: `bit0` holds the lowest bit
of every byte, `bit7` the highest. It is a transposition, done with vector shifts and permutations, and costs about as
much as three or four masks made by comparison. After it, any question about a byte's value is plain logic on 64-bit
registers, 64 bytes per operation:

```swift
// `"` is 0x22: upper half 2, lower half 2.
let twos = bit5 & ~(bit7 | bit6 | bit4)
let low2 = bit1 & ~(bit3 | bit2 | bit0)
let quotes = twos & low2
```

The halves are shared. `,` (0x2C), `-` (0x2D), `.` (0x2E), and the space (0x20) all use `twos`, so each costs one more
AND. Digits are the bytes whose upper half is 3 and whose lower half isn't above 9. About 40 operations answer all that
every block is asked, and what few blocks need, such as hexadecimal digits, is worked out only there.

The idea is Robert Cameron's, whose Parabix parsers call the words parallel bit streams. In Bytes it is
`InterleavedByteBlock.bitPlanes`. The bytes are loaded with `ld4`, which deals them out to four vectors in turn, because
that order is the one the transposition starts from.

**With two table lookups first.** The index of a longer text puts something in front of the transposition. JSON's
structure has eight kinds of byte that matter: a quote, a backslash, an opening and a closing bracket, a colon, a comma,
a space, and the other blanks. Each gets a bit. One table says which kinds are possible for a byte's lower half, another
for its upper half, and the AND of the two answers is the byte's kind. A table of 16 entries is one instruction (`tbl`)
for 16 bytes. The results are transposed instead of the text, and then the eight words *are* the eight masks:

```swift
let kinds = block.classes(low: lowKinds, high: highKinds)
let backslashes = kinds.bit1, commas = kinds.bit5 & outside
```

This is simdjson's classification, with the transposition in place of a comparison for each kind. A quote is 0x22: entry
2 of the lower table has bit 0 set, and so does entry 2 of the upper one. No other entry of the lower table has that
bit, and in the upper one only entry 2 does, so only a quote gets it. Numbers, words, and escapes ask finer questions,
and still get their masks from the planes or a comparison, only in blocks that have any.
<!-- src: Bytes/Sources/Bytes/InterleavedByteBlock.swift (classes(low:high:)); Sources/BytesJSON/JSONIndex.swift, JSONClasses ("about 40 operations"); JSONPasses.swift, lowKinds, highKinds -->

### 3.2 Which quotes are real, and which escapes are right

In a JSON string a backslash begins an **escape**: `\"` is a quote inside the string, `\n` the end of a line, `\u00e9`
the character `é`. So a quote after a backslash is part of the string, unless that backslash is itself escaped. In a run
of backslashes every other one escapes the next byte, so what matters is whether a run's length is odd. Counting would
be a loop. simdjson's trick is a subtraction, whose borrow runs through a whole run in one step:

```swift
let odd: UInt64 = 0xAAAA_AAAA_AAAA_AAAA
let candidates = backslashes & ~isEscaped
let codes = ((candidates &<< 1 | odd) &- candidates) ^ odd
escaped = codes ^ (backslashes | isEscaped)   // bytes that a backslash before them escapes
isEscaped = (codes & backslashes) &>> 63      // carried to the next block
```

What is left is `quotes & ~escaped`: the quotes that open and close strings.

The escapes themselves are checked by shifts. An escaped byte has to be one of `"\/bfnrtu`. After each `u`, four
hexadecimal digits:

```swift
error |= (units &<< 1 | units &<< 2 | units &<< 3 | units &<< 4) & ~hexadecimalDigits
```

A `\u` escape for a character beyond 16 bits is written as two, a high surrogate (`D800` to `DBFF`) and a low one
(`DC00` to `DFFF`), and neither may stand alone. Two more shifts look at the first two digits of every `\u` at once, and
the rule becomes a comparison of two masks: the high ones, moved six bytes on, have to be exactly the low ones.
<!-- src: JSONIndex.swift, "Strings" -->

### 3.3 What is inside a string

Between an opening and a closing quote the number of quotes so far is odd; outside it is even. So "inside a string" is
the running XOR of the quote mask: each bit is the XOR of all quote bits up to it.

```swift
let strings = quotes.prefixXOR ^ isInString
```

A running XOR of 64 bits is six shifts and XORs, or one instruction. Carry-less multiplication (`pmull`, meant for
cryptography and checksums) multiplies polynomials whose additions are XORs; multiplying by all ones XORs together the
mask shifted by 0, 1, 2 … 63, which is exactly the running XOR. `UInt64.prefixXOR` in Bytes is that instruction.

`isInString` is all ones if the last block ended inside a string, which flips the whole answer.
<!-- src: Sources/Bytes/BitMasks.swift -->

Whatever is outside strings and isn't a bracket, comma, colon, or blank is part of a number or a word. The mask of those
bytes gives their first bytes, `scalars & ~(scalars &<< 1)`, and the places right after them, `(scalars &<< 1) &
~scalars`.

### 3.4 Following a run with one addition

Most rules of the grammar have the form "from here, over any number of these, there has to be one of those": from a
number's first digit, over digits, to its end; from a value's end, over blanks, to a comma. Over any number means a
loop, and a loop means a branch that is hard to predict.

An addition does it instead. Put a mark at the first bit of a run of ones and add: the carry passes through the run and
comes out at the first place after it, however long the run is. All runs of a block move at once.

```text
text      1 2 3 _ , _ 4 ,      (_ is a blank)
digits    1 1 1 . . . 1 .
marks     1 . . . . . 1 .      first digits
sum       . . . 1 . . . 1      digits + marks: the places after each number
blanks    . . . 1 . 1 . .
sum       . . . . 1 . . 1      blanks + marks, without blanks: where both numbers' commas are
```

Bits are written with the lowest first, so carries go to the right. A mark that isn't on a run stays where it is, as the
second number's does in the last line. A run that reaches the block's end continues in the next: the carry is kept, and
added there.

`RunScan` in Bytes is this addition with its carry, and `MarkShift` the simpler move to the next byte:

```swift
public mutating func end(from marks: UInt64, over runs: UInt64) -> UInt64 {
    let sum = marks &+ runs &+ carry &>> 63
    carry = runs & ~sum
    return sum & ~runs
}
```

This too is from the Parabix work, where it is called a scan through.
<!-- src: Sources/Bytes/BitRuns.swift -->

### 3.5 Numbers

JSON's rules for a number, as masks. `error` collects whatever is wrong, and the text is refused if any bit of it is
set.

- After a minus at the start, a digit. After a dot, a digit. Before a dot, a digit.
- After a zero that starts a number, no digit: `012` isn't JSON.
- One dot: the digits after the dot are followed to their end, and what's there must not be another.
- The same for exponents: a digit before the `e`, a sign or a digit after it, and no dot or `e` where the power's digits
  end.

```swift
error |= signed & ~digits | fractions & ~digits | dots & ~afterDigit
error |= afterZero.next(wholes & zeros) & digits
error |= overFraction.end(from: fractions, over: digits) & dots
```

A block of one long number and a block of ten short ones run the same instructions here. That is why validating is no
slower on texts full of numbers than on others (§11.1), where parsers that look at each token usually are.
<!-- src: JSONComparison/RESULTS.md, 2026-12-31, validate: canada 3.48, mesh 4.98, numbers 5.37, mean 4.13 -->

### 3.6 What may follow what

The ends of all values, strings and numbers and closing brackets alike, are carried over the blanks with one addition.
Call the places they reach `followsValue`. Then:

- every comma stands at one of them: `commas & ~followsValue` is empty;
- every closing bracket stands at one of them, or right after an opening bracket and blanks;
- no value starts at one: that would be two values with nothing between them.

Names are the other half. After an object's opening bracket and after each comma that is directly in an object, a name
is due. Those places are carried over blanks, and must be opening quotes, or the bracket that closes the object. From
there they are carried over the name, which is a run in the mask of strings, and over blanks again. Where they arrive, a
colon is due. The rule isn't "there must be a colon here" but stronger, and simpler to compute: the places where one is
due and the colons outside strings are the same mask.

```swift
error |= commas & ~followsValue | closings & ~(followsValue | followsOpening) | starts & followsValue
error |= names & ~(openingQuotes | closings)
error |= followsName ^ colons
```

That covers cases that need no rule of their own. In `[1, ]` the closing bracket follows a comma, which is neither a
value nor an opening bracket. In `{"a", "b"}` a colon is due at the first comma.
<!-- src: JSONIndex.swift, "What follows what" -->

### 3.7 Brackets

Whether a comma is directly in an object, and whether brackets match, depends on nesting, which no fixed number of word
operations can follow. So brackets are the one part of the structure with a loop. The stack is a bit for each open
bracket, 1 for an object, in one 64-bit register: opening shifts a bit in, closing compares the lowest and shifts it
out. Every 63 levels the word is put aside and a new one begun, down to 1,000 levels.

While it goes through them the loop notes where the innermost bracket changes between array and object. The running XOR
of those places, the same instruction as for strings, is the mask of what is directly inside an object.
<!-- src: JSONIndex.swift, "Brackets", savedStacks -->

### 3.8 A block, worked through

Here are 64 bytes of an object. It has escaped quotes, a comma and a colon that could be mistaken for structure, a
string that ends in an escaped backslash, blanks before some marks and not before others, and a number that may go on in
the next block. The figure lets you type your own, or break this one.

<!-- viz: json-masks -->
```text
{"a" :"x, \"y\"", "b":[-12.5e3 , true, 7], "path" :"C:\\", "n":0
.1.1..1....1..11..1.1......................1....1..1....1..1.1..  quotes, all
..........1..1........................................11........  backslashes
...........1..1........................................1........  escaped
.1.1..1........1..1.1......................1....1..1....1..1.1..  quotes that count
.11...111111111...11.......................11111...11111...11...  strings
.......................1111111...1111..1.......................1  numbers and words
....1...........1....1........1......1..11.......1.......1....1.  after a value or name
.....1..........1....1.........1.....1..11........1......1....1.  … carried over blanks
................1..............1.....1..11...............1......  commas and closing brackets
.1................1........................1...............1....  a name is due
.....1...............1............................1...........1.  a colon is due
.....1...............1............................1...........1.  colons
11....1...........1...11.........1.....1...1.......1.......1...1  nodes: starts
```

12 nodes, starting at 0 1 6 18 22 23 33 39 43 51 59 63.
<!-- /viz -->
<!-- src: computed by a script from JSONIndex.swift's formulas -->

Follow the first name. Its closing quote is byte 3, so the value-or-name ends mask has a bit at byte 4. That is a blank,
and the addition carries it to byte 5. A name was due at byte 1, so a colon is due after it: at byte 5 too, and there it
is.

The comma at byte 8 and the colon at byte 53 are in strings, so they are in neither of the masks of marks. The quote at
byte 56 closes its string although a backslash precedes it, because that backslash is escaped. The number at 23 ends at
byte 30, a blank, and its comma is found at 31. And the last byte, a `0`, may go on in the next block, so its end isn't
in the masks yet; if the next block begins with `5`, the zero turns out to have been a leading one, and the text is
refused there.

Every bit of "a colon is due" is a bit of "colons", every comma and closing bracket is where a value has ended, and
every place where a name is due has a quote. The block is right, and nothing in it was looked at by itself but three
brackets and one word.

### 3.9 Nodes: where each value is

If the text is only validated, that is all. For the readers, each block's masks also become entries of a list. There is
one **node** of 8 bytes for each value and each name, in the text's order:

| | `start`, 32 bits | `end`, 32 bits |
|---|---|---|
| A string or name | its opening quote | its closing quote, and a bit that says whether it has escapes |
| A number or a word | its first byte | the byte after it |
| An array or object | its bracket, and a bit that says it is one | the number of the node after everything in it |

Commas, colons, and closing brackets have none, so they cost nothing afterwards. A string's length is a subtraction. And
an array's `end` lets a reader pass over it in one step, whatever is inside.

Offsets come from a mask by finding the lowest set bit, storing its position, and clearing it. ARM counts zeros only
from the top (`clz`), so the mask is reversed once, before the loop, and not again for each bit. A loop that stops after
the last bit would end on a hard-to-predict branch once a block, so four starts and four ends are written each time,
whether or not there are four. What is written past the last is overwritten by the next block or never read.

A `JSONReader` keeps the list's memory for the next text, so reading one text after another allocates nothing.
<!-- src: JSONIndex.swift, JSONNode, write(_:to:…); JSONReader.swift; Thresholds "JSON read in place" 0 -->

### 3.10 One loop, or several short ones

The natural program is one loop that does everything in this section for a block, nodes included, and then takes the
next. Most of its time is waiting. A block takes some 450 instructions, and most of them form one chain: the quotes need
the escapes, the strings need the quotes, the nodes need the strings. A CPU hides such waiting by starting on the next
block meanwhile, as far as it can look ahead. An M1 Max looks ahead about 630 instructions and an M3 Ultra about 670, so
hardly two blocks overlap.
<!-- src: Tools/probes/results: M1-Max-2026-12-28 627, M3-Ultra-2026-12-30 668, "instructions in flight (window)" -->

So there are four loops instead. They go over 1 KB, 16 blocks, one after the other, and each leaves its masks for the
next:

| Loop | Does | Leaves out |
|---|---|---|
| Strings and structure | classes, escapes, quotes, the marks outside strings | |
| Numbers and words | §3.5 | blocks without any |
| Nodes and brackets | §3.7, §3.9 | |
| What follows what | §3.6 | the additions over blanks, if the 1 KB has no blanks |

The first loop also drops blocks that are all inside one string: the later loops never see them.

That helps in three ways. A short loop's blocks overlap, since many of them fit into what the CPU looks ahead. Its state
fits into the registers, where the one loop had to keep part of it in memory. And a loop can skip a block that has
nothing for it. The masks between the loops are two buffers of 1,024 bytes on the stack.

Cycles for 64 bytes of text on an M1 Max, both versions measured in turn:

| Text | One loop | Four | Change |
|---|--:|--:|--:|
| `twitter` | 91 | 78 | −14% |
| `citm_catalog` | 93 | 74 | −20% |
| `github_events` | 76 | 56 | −26% |
| `apache_builds` | 94 | 64 | −32% |
| `gsoc-2018` | 52 | 51 | −2% |
| `canada` | 109 | 103 | −6% |
| `varied` | 118 | 124 | +5% |
| `shuffled` | 122 | 127 | +4% |
<!-- src: M1 Max only: Bytes/Benchmarks/RESULTS.md "2026-12-28: JSON's index in passes over 1 KB" (a selection of its rows) -->

The last two are slower with four. Every block there has strings, numbers, words, and brackets, so nothing can be left
out. Validating keeps its one loop for a similar reason: without nodes there's less to hold in registers, and four loops
gained up to a third on some texts and lost up to a quarter on others. Below 256 bytes there's too little to overlap, so
short texts keep the one loop too.

**Splitting has a price in care.** Nodes are now written before the last loop has said whether the grammar holds. So
there has to be room for the nodes of any text, a wrong one too, and the reader may not follow a link that a wrong text
has made. §10 has the story of one that did.
<!-- src: Bytes/Sources/BytesJSON/JSONPasses.swift; LESSONS.md "JSON in passes (2026-12-28)"; JSONComparison/RESULTS.md "2026-12-28: values found in passes over 1 KB" (validate) -->

## 4. From the index: some of a text

Everything in this section starts from the nodes of a text that is known to be JSON. Nothing here checks a bracket,
looks for the end of a string, or skips a blank. What can still go wrong is only what the grammar doesn't say: a number
that doesn't fit its type, or a member that isn't there.

### 4.1 In place: `JSONReader` and `JSONView`

A `JSONView` is a place in the text: the text, the nodes, and the number of one node. The first byte of a node's text
says what it is: a quote, a digit or minus, a bracket, a letter. Asking a view for `double` converts the digits then.
Asking for `utf8Span` gives the string's bytes where they are, with no copy, if it has no escapes. `elements` and
`members` step from node to node, and `post["likes"]` compares names, passing over each value in one step.

This is the form for a program that needs some of a large text. The whole text is still checked, at 3.3 GB/s on an M3
Ultra, but what isn't asked for is never converted.
<!-- src: JSONComparison/RESULTS.md, 2026-12-31, find, geometric mean 3.30 -->

A view borrows the text and the reader's memory, and Swift's lifetime rules (`~Escapable`) make that safe without
counting references: a view that outlives its text, or one still in use when the reader reads the next, doesn't compile.
<!-- src: Sources/BytesJSON/JSONView.swift, JSONReader.swift -->

### 4.2 From pieces: `JSONStream`

Bytes from a network come in pieces that end anywhere, also inside a character.

```swift
var stream = JSONStream(.lines)
for try await piece in download {
    stream.append(piece.span.bytes)
    while let post = try stream.next(Post.self) { … }
}
stream.finish()
while let post = try stream.next(Post.self) { … }
```

The stream finds where a value ends and gives that part to a reader: `next()` returns a view from the index,
`next(Post.self)` reads a type in one pass (§5). For JSON Lines the end is a line feed, which can't be inside a value: a
string may not contain one. For the elements of one array, however long, it is a comma or bracket that is in none of the
element's strings, arrays, and objects, found with the masks of §3.2 and §3.3 and a count of open brackets.

It keeps what hasn't been returned yet, usually the start of one value, and allocates nothing for each. A line that
isn't JSON is an error once, and the next call goes on with the line after it. A limit on a value's length, 64 MB unless
told otherwise, bounds what a sender can make it hold.
<!-- src: Sources/BytesJSON/JSONStream.swift; Thresholds JSON_lines 0 -->

### 4.3 Types that are `Decodable`

`JSONTextDecoder` decodes any `Decodable` type, as JSONDecoder does. It is for types that have that conformance already,
and doesn't need Foundation; a second module, `BytesJSONFoundation`, adds dates, `Data`, `URL`, and `Decimal`.

Its containers are places in the index. Three things keep it from repeating work:

- **Members in order are found at once.** A type usually asks for its members in the order they were written. So the
  search for a name starts after the last one found.
- **Going back is bounded.** A type that asks in another order would search from the start each time, which for a large
  object grows with the square of its size. The decoder counts the members it has passed in vain. Once they are as many
  as the text has values and names, objects get a hash table. Usual types never reach that.
- **Arrays of `Double`, `String`, and `Int` are read directly**, not through the generic `init(from:)`, which asks a
  container for each element.

What remains is mostly the price of the protocol: `Codable` is compiled to calls through witness tables and existential
containers, which the runtime looks up. 0.540 GB/s is 3.5 times JSONDecoder's speed, and under a third of
`@JSONRecord`'s (M3 Ultra).
<!-- src: Sources/BytesJSON/JSONTextDecoder.swift; BytesJSONFoundation/FoundationTypes.swift; JSONComparison/RESULTS.md, 2026-12-31, typed: 0.540 / 0.153 = 3.5, 0.540 / 1.78 = 0.30; LESSONS "The fastest JSON", Swift -->

### 4.4 Another library's macros

[swift-serialization](https://github.com/swiftlang/swift-serialization) generates code for types too, and has a protocol
for the parsers beneath it. An adapter makes a `JSONView` such a parser. The same generated types run twice as fast from
the index as with that library's own parser, 1.16 GB/s against 0.568 on an M3 Ultra.
<!-- src: BytesSerialization/Sources/BytesSerializationJSON/JSONNodeDeserializer.swift; JSONComparison/RESULTS.md, "Swift types" -->

### 4.5 When something is wrong

The masks tell that a text is wrong, not what is wrong first: all rules' errors are ORed into one word, and one mistake
often breaks several rules. So the answer is thrown away, and another reader, a plain one that goes byte by byte, reads
the text again and reports the first thing it meets: what is wrong, the first byte that can't be there, and the names
and indices that lead to it. Refused texts cost both readings. Accepted ones never touch it, except for a text that is a
number, a string, or a word by itself. The one pass of §5 leaves the grammar's errors to it as well.

The plain reader keeps the arrays and objects it is in on a list of its own instead of calling itself for each, so a
deeply nested text can't use up the thread's stack. With a function that calls itself, 1,000 arrays inside each other
take 1.1 MB in a debug build, on threads that have 512 KB. That list is also where the path in the error comes from. The
one pass notes a path too, but only as far as it got before it gave up: in half of 400,000 damaged texts that was short
of the error. So what is wrong, where, and the path all come from the plain reader.

It has a second job. It is simple enough to be believed, so the tests compare the fast ones with it on every text
(§10).
<!-- src: JSONReading.swift, init(json:), init(scanning:); JSONScalarReader.swift; JSONVisitor.swift, visit(_:maximumDepth:) -->

## 5. All of a text, in one pass

### 5.1 Why a second reader

Going through the index and reading every name, string, and number runs at 1.81 GB/s, where finding them runs at 3.30
(M3 Ultra). The rest is the second pass: each value's bytes are loaded again, looked at again for what they are, and a
number's digits counted again. yyjson and simdjson convert while they parse, and are faster at this job for that reason.

`JSONScanner` does the same. It stands at a place in the text. It checks the value there, converts it, and goes past it
in one step, with no list in between. Visiting everything runs at 2.52 GB/s this way.

It isn't better at everything. Nothing needs to be converted to validate a text, and there the masks are far ahead: 2.99
GB/s against 2.37 for a prototype of the scanner, on an M1 Max. And the scanner depends on guessing, as the next section
explains, which the masks don't. So both stay, each for its jobs.
<!-- src: JSONComparison/RESULTS.md, 2026-12-31, walk (BytesJSON 1.81, visitor 2.52) and find; M1 Max only: the prototypes before it was built -->

### 5.2 Lengths as branches

A string is found to be 7 bytes long, so the next thing starts 7 bytes and a quote further. That addition can't be done
before the length is known, the next load can't be done before the addition, and so on to the text's end: one chain
through the whole text, each link waiting for a load, a comparison, and a count of zeros. A modern core could do several
times the work in that time, but has nothing to do.

It waits because the length is data. If it were a branch, the CPU would guess it and go on. So the scanner makes it one:

```swift
/// `count`, by a branch for each of its values: what's computed from it doesn't wait for it, as long as the branch is guessed right.
func foreseen(_ count: Int) -> Int {
    switch count {
    case 0: optimizerBarrier(0)
    case 1: optimizerBarrier(1)
    case 2: optimizerBarrier(2)
    …
```

It returns what it was given, and looks as if it did nothing. But in each case the result is a constant. The jump is
predicted, the constant is there at once, and the load of the next value starts while this one's length is still being
computed, only to confirm the guess. The barrier keeps LLVM, the compiler's back end, from noticing that all of it is
`count`.

Whether that pays depends on the guess. Members of records come in the same order with names of the same lengths, and
coordinates have about the same number of digits. In the prototype, visiting `canada`, a text of coordinates, went from
0.54 to 1.68 GB/s with this alone, on an M1 Max. For the lengths of strings that aren't names it is left out, since
those can only be guessed by a CPU that has read the same text before.

That last point matters for measuring, too. A benchmark reads one text over and over, and the predictor learns it. So
the comparison has texts that can't be learned as well: records of varied lengths, and well-known texts with the members
of each object in an order of their own. There the scanner's lead shrinks to 1.33 GB/s against the index's 1.08 on
varied records, and with members shuffled it's gone, 0.873 against 0.874 (on an M3 Ultra, §11.1).
<!-- src: Sources/BytesJSON/JSONScanner.swift, "Lengths by foresight", plainEnd(_:isName:); M1 Max only: plan: canada 0.54 → 1.68; JSONComparison/RESULTS.md, 2026-12-31, walk: varied, shuffled -->

### 5.3 Strings

A string's end is looked for 16 bytes at a time: compare with a quote, a backslash, and everything below a space, and
find the first lane that matches. Names and most values end in the first 16. After that it goes 64 at a time.

A string with a backslash in it gets a function of its own, which checks the escapes and counts how much shorter the
string will be without them. A branch for each escape would be guessed badly, as escapes stand anywhere. So it uses
§3.2's subtraction on 64 bytes at a time, and visits a text of nothing but escapes 3 times as fast as with those
branches (M1 Max).

Strings of up to 15 bytes are put together in registers. Swift stores them inside the `String` itself, as 15 bytes and
one with the length and a flag, so two loads, two masks, and that last byte make one without a call into the standard
library. The layout is frozen, part of every program compiled against it, and a test compares strings made this way with
the library's own.
<!-- src: JSONScanner.swift, plainEnd, longEnd, escapes(from:); JSONReadable.swift, makeString; RESULTS.md "What it comes from" (3 times) -->

### 5.4 Numbers as they come

The scanner doesn't know a number's end before it has read it. It loads eight bytes in one word and asks which aren't
digits. If all are, three multiplications make their value, and the next eight are loaded. If not, the count of digits
is a branch as in §5.2, the digits are shifted to the word's end so that zeros are in front of them, and the same
multiplications apply.

The rules of the grammar are checked on the way: a digit after the minus, no zero before other digits, digits after the
point and in the exponent. What comes out is up to 19 digits as one integer and a power of ten, and from there §6.2 is
the same for both readers.
<!-- src: JSONScanner.swift, number(at:), digits(at:after:), eightDigits -->

### 5.5 Visitors, and `JSONValue`

A `JSONVisitor` is given each part of the text as it's read: a name, a number, the start of an array. It says what it
wants to know, and the rest is an empty function that disappears when it's compiled. Nothing is allocated.

`JSONValue` is built by such a visitor.

- **Values wait on a stack** until their array or object ends, and are moved out of it at once. So each array is
  allocated once, with room for just what's in it, though its size wasn't known before.
- **The stack starts in 1 KB of the thread's own stack.** A small message then allocates only what it returns: 4
  allocations for 300 bytes with nested objects, 78 for 8 KB.
- **Longer names** tend to come again: every record of a list has the same ones. A table of 256 places, by a hash of the
  name's length and ends, returns the string made the first time, which costs a comparison and a reference count and no
  allocation.

A number that `Int64` doesn't hold, or that was written with a fraction or an exponent, is kept as a `Double`.
`integer(as:)` gives it as an integer only if it's whole and below 2⁵³: from there on, it may have been another number
in the text. A `JSONView` still has all of the digits (§6.5).
<!-- src: JSONVisitor.swift, JSONValueBuilder.swift, JSONStack.swift; JSONNodeNotes/JSONNodeReader (JSONNameTable); Thresholds JSON_parse_300_B 4, JSON_parse_8_KB 78, JSON_visit 0 -->

### 5.6 A program's own types: `@JSONRecord`

Reading into a type is a visit with a purpose. The macro writes one function for each type, a loop over the members of
the object:

```swift
var _member0: Int? = nil                                 // one local for each property
…
repeat {
    let index = switch scanner._slot(0x1B39896A67DB664F, bits: 3) {     // which member is this? (§5.7)
    case 2 where scanner._takeName("likes\""): 4
    case 3 where scanner._takeName("text\""): 2
    …
    default: scanner._otherName(…)
    }
    switch index {
    case 0 where _member0 == nil:
        guard let value = scanner.read(Int.self) else { … }
        _member0 = value
    …
    default: guard scanner.skipValue() else { … }        // not one of the type's
    }
} while scanner.nextMember()
```

Every value goes from the text's bytes into its own type: no container, no key, no box, no dictionary in between. What a
record allocates is its own strings and arrays, and one that has none allocates nothing.

Three decisions in it are about speed:

- **`nil` instead of `throw`.** A type's `read(from:)` returns `nil` when something is wrong, and the scanner knows why.
  A `throws` in a protocol is called through a pointer in Swift 6.4, also where the type is known.
- **The scanner is a copy, of four words.** Swift passes up to four in registers. With six, reading numbers took a third
  longer on an M1 Max, since the scanner stayed in memory. What seldom changes, such as the depth that's left, is apart,
  behind one pointer.
- **Arrays collect their first elements in 1 KB on the stack**, and only then allocate, once, at their exact size.
  Longer ones grow by doubling.

The rules are the same for every type, whether the macro wrote it or a person did. Of two members with one name the
first counts. An integer may be written as `1.0` or `1e3`, but has to fit. Only an optional may be `null`, and an
optional member or one with a default may be missing. Members that the type doesn't have are passed over, or refused if
that is asked for.
<!-- src: BytesMacrosPlugin/JSONRecordMacro.swift, structBody; JSONReadable.swift; JSONScanner.swift ("Numbers took a third longer with six"); AGENTS.md (throws(E) requirement isn't devirtualized); Thresholds JSON_read_record 0 -->

### 5.7 Which member is it?

A type with five members meets a name. Comparing it with each in turn costs up to five comparisons. Trying them in the
order of their declaration, and starting after the last one found, costs one when the text has the same order, and
that's what the usual benchmark texts have. When members come in any order, every comparison is a branch that can't be
guessed.

The macro looks for something better while the program is compiled. It takes each name's first eight bytes as one
number, and multiplies it by a constant. The product's upper few bits are the name's place in a `switch`. It tries
constants, in a fixed sequence, until each name has a place of its own: a perfect hash.

<!-- viz: json-slots -->
For the members `id`, `created_at`, `text`, `user`, and `likes`, the fifth constant it tries, `0x1B39896A67DB664F`, is
one that separates them by three bits:

| Number | Member |
|--:|---|
| 0 | |
| 1 | |
| 2 | `likes` |
| 3 | `text` |
| 4 | `created_at` |
| 5 | `user` |
| 6 | |
| 7 | `id` |

A name `texts` in the text gets 3 as well. The comparison with `text` and its closing quote says that it isn't that, so
it is none of the type's.
<!-- /viz -->
<!-- src: computed by a script that repeats JSONRecordMacro.Slots; its result for the type in JSONRecordTests "structure" is the test's, 0x6C45D188D81FF7F -->

When a text is read, that is one load, one multiplication, one jump, and one comparison with the only name it can be,
all constants in the machine code. The jump is the only thing to guess: always right when members keep their order, and
one wrong guess a member at most when they don't. After it the name's length is a constant too, so what follows doesn't
wait for it (§5.2).

In the usual order this is as fast as guessing the next member. With members shuffled it is 15% faster (M1 Max).

Names that begin with the same eight bytes have their length mixed in. Two that begin alike and are as long, such as
`profile_banner_url` and `profile_text_color`, share a number and are compared one after the other. A name written with
escapes, `"\u0069d"` for `id`, is no match for any of them, so it goes to a slower comparison that replaces the escapes
first.
<!-- src: JSONRecordMacro.swift, Slots; JSONReadable.swift, _slot, _slot(countedBy:), _takeName, _otherName; RESULTS.md "Members by a perfect hash" (15%) -->

### 5.8 Going past what nobody wants

A type often has only some of an object's members. In `twitter` most of each record is something else. The scanner has
to get past those values, and still check them.

Reading them and throwing the result away would be the obvious way. But here nothing is wanted but the end and whether
it's right, which is exactly what the masks are for. So the scanner hands an array or object that it has no use for to
the validator of §3, which stops at the bracket that closes it.

That needed one change to it. The validator looks at blocks of 64 bytes, and the block in which the value ends has more
behind it, which can be anything. Errors there aren't this value's, so in that block only the bits up to the closing
bracket count.
<!-- src: JSONVisitor.swift, containerEnd, fullContainerEnd; JSONIndex.swift, containerEnd(_:maximumDepth:), isPrefix, counted -->

### 5.9 On all cores

One text can be read by several cores if it can be cut into parts, and the difficulty is that nobody knows what is at
the place of a cut. It may be inside a string.

**Lines** are easy: a line feed can't be inside a value, so any line feed is a place to begin. The text is cut into up
to four parts for each core, none under 64 KB, and each part starts at the first line that begins in it.

**One array** isn't. Whether a chunk starts inside a string depends on all quotes before it. So each chunk is looked at
for both cases at once, on all cores: how many levels deeper is its end than its start, if it starts in a string, and if
it doesn't? When all chunks have answered, going through the answers once tells which case each was. Then each looks for
its first comma that is directly in the array, and that's where its part begins.

Each part then has to end exactly where the next one begins, so all parts together have been read as one text would be.
Nothing depends on the cuts being right. If anything is wrong, the text is read again from its start on one core, for
the same error as always.

Every core reads values into memory of its own, and they are moved, not copied, into one array.
<!-- src: BytesJSONAsync/ParallelReading.swift; BytesJSON/JSONParts.swift -->

More cores aren't always faster. Here are the milliseconds for records of about 300 bytes on an M3 Ultra; the last two
rows are the ones to compare:

| Cores | 4 MB of lines | 50 MB of lines | 50 MB, one array | 400 MB of lines |
|--:|--:|--:|--:|--:|
| 1 | 4.54 | 54.6 | 35.2 | 429 |
| 8 | 0.77 | 8.18 | 7.35 | 65.2 |
| 16 | 0.52 | 5.67 | **5.46** | 38.2 |
| 24 | **0.45** | **5.42** | 5.98 | **32.7** |
| 32 | 0.46 | 7.06 | 7.74 | 38.3 |
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-30: how many cores read JSON" -->

With the eight efficiency cores added nothing gets faster, and 50 MB take 30% longer, for 1.5 to 1.7 times the CPU time.
The likely reason is memory: every value needs some, and the kernel hands out its pages to one core after another. So on
a machine with more than 16 cores the readers use the performance cores only.
<!-- src: the same (7.06 / 5.42 = 1.30; the reason is an inference there too: "most likely", not traced); ParallelReading.swift, workers(_:) -->

### 5.10 Enums whose cases have values

A stream of messages often has several kinds of them, and a member that says which one each is: a **tag**. In Swift that
is an enum whose cases have values, and `@JSONRecord` reads it:

```swift
@JSONRecord(tag: "type")
enum Event {
    case push(Push)                      // {"type":"push","branch":"main"}, if Push is a record with a branch
    case moved(x: Int, y: Int)           // {"type":"moved","x":1,"y":2}
    case ping                            // {"type":"ping"}
}
```
<!-- src: Bytes/Sources/BytesJSONMacros/JSONMacros.swift, JSONRecord's comment -->

The difficulty is that the tag decides how to read the other members, and nothing promises that it comes first. Rust's
serde solves that with a tree: all members are kept in one until the tag is known, and then the value is made from it.
The scanner doesn't need one, since the text itself is still there. It looks for the tag. If that is the first member,
as nearly always, it goes on behind it. If not, it goes past the members before it, and then returns to the object's
start and reads it as the type that the tag named. Nothing is allocated either way, and a tag at the end costs twice the
cycles of reading the members once (on an M1 Max), not more.
<!-- src: Bytes/Sources/BytesJSON/JSONEnums.swift, _beginTagged, findTag, _beginMembers; serde: JSONComparison/RESULTS.md "2026-12-29: enums whose cases have values"; M1 Max only: Bytes/Benchmarks/RESULTS.md, same date: 2.04 times the cycles -->

The value can also be in a member of its own (`@JSONRecord(tag: "type", content: "data")`), or the case's name can be
the only member, which is what Swift's own `Codable` writes. An array of 5,000 events in each form, in GB a second on an
M3 Ultra:

| | BytesJSON | sonic-rs | serde_json | JSONDecoder |
|---|--:|--:|--:|--:|
| `{"type":"push","branch":"main"}` | **1.38** | 0.513 | 0.410 | |
| the same, the tag last | **0.720** | 0.508 | 0.412 | |
| `{"type":"push","data":{…}}` | **1.08** | 0.729 | 0.573 | |
| the same, the tag last | **0.840** | 0.510 | 0.405 | |
| `{"push":{…}}` | **0.979** | 0.778 | 0.635 | 0.045 |
| Geometric mean | **0.976** | 0.596 | 0.478 | |
<!-- src: JSONComparison/RESULTS.md, 2026-12-31, enums: tag, tag-last, tag-content, content-tag, untagged; the events: "2026-12-29: enums whose cases have values" -->

The lead over sonic-rs is largest, 2.7 times, where serde builds its tree although the tag comes first.
<!-- src: 1.38 / 0.513 = 2.69 -->

## 6. Numbers, always the nearest

A number in JSON is decimal; a `Double` is binary. Reading one correctly means finding the `Double` nearest to what was
written, for any number of digits, and most of the work of a fast parser of numbers is avoiding the slow general case.

### 6.1 The last sixteen digits at once

This is how a number is read from the index; the one pass has its own way to the digits (§5.4), and the rest of this
section is the same for both.

The node says where a number starts and ends. That is an advantage: the digits' places are known before looking at them,
so they can be aligned to the end, and no loop has to find out how many there are.

For a number of up to 18 digits, or 19 with a fraction, two loads of 16 bytes are taken: one that ends where the number
ends, and one that ends a byte earlier. Digits after the point come from the first, digits before it from the second,
which closes the gap that the point left. Lanes beyond the number are cleared. Both choices are masks from a comparison
of each lane's place with the number's lengths, so numbers of all lengths run the same instructions.

```text
12.034517
last 16 bytes         . . . . . . . 1 2 . 0 3 4 5 1 7
one byte earlier      . . . . . . . . 1 2 . 0 3 4 5 1
fraction from the first, whole part from the second
                      0 0 0 0 0 0 0 0 1 2 0 3 4 5 1 7      = 12034517, and 6 digits of it are the fraction
```

Multiplications then combine neighbors, several at a time: digits into pairs, pairs into fours, fours into eights, and
two halves of eight into sixteen. Here is why one multiplication can do that. Take the digits 1 and 2 in two neighboring
bytes, the first one in the lower. As one number of 16 bits they are 1 + 2 × 256. Multiplied by 10 × 256 + 1, its upper
byte is 10 × 1 + 2 = 12. The same factor in all lanes makes all pairs at once. Eight digits take three such steps:

<!-- viz: json-digits -->
```text
 bytes          1    2    0    3    4    5    1    7       the text, 31 32 30 33 34 35 31 37
 digits         1    2    0    3    4    5    1    7       minus 30
 pairs            12        03        45        17         10 × the first + the second
 fours                1203                4517             100 × the first + the second
 eight                      12034517                       10,000 × the first + the second
```
<!-- /viz -->
<!-- src: BytesJSON/JSONScanner.swift, eightDigits (the factors 10 << 8 + 1, 100 << 16 + 1, 10000 << 32 + 1); JSONNumber.swift, number(_: SIMD16<UInt8>) -->

A loop over the digits would take eight multiplications and eight additions, each waiting for the one before. This takes
three steps, whatever the digits are. If a lane holds something above 9, the number has an exponent and goes another way
(§6.3).

An integer that fits in `Int64` is done at this point.
<!-- src: Sources/BytesJSON/JSONNumber.swift, Parts; Sources/Bytes/ASCIIDigitRuns.swift, asciiDigits(before:count:) -->

### 6.2 One product with a table

The number is now `digits` × 10ⁿ. A power of ten is 5ⁿ · 2ⁿ, and the power of two only changes the exponent, so what's
needed is a product with a power of five. Those from 5⁻³⁴² to 5³²⁴, the whole range of `Double`, are in a table with
their first 128 bits: 667 entries, 10.7 KB.

The digits, shifted to the top of a 64-bit word, are multiplied by the entry's upper half. The product's upper bits are
the result, unless the bits just below those kept are all ones: then something left out could still carry into them, and
the lower half is multiplied as well. Daniel Lemire showed in [2021](https://arxiv.org/abs/2101.11408) that this gives
the nearest `Double` for up to 19 digits, and with Noble Mushtak in [2023](https://arxiv.org/abs/2212.06644) that no
fallback is needed for the cases first left open. What remains is rounding, with an exact tie going to the even
neighbor, and numbers so small that they have fewer bits.

Smaller tables would do, if negative powers were divided by, 128 bits by 64. That division was 28% of the time on a text
of coordinates when we did it (on an M1 Max).
<!-- src: JSONNumber.swift, scaled(_:exponent:); JSONPowersOfFive.swift (1,334 words = 667 × 2 × 8 = 10,672 bytes); plan: "canada spends 28% in a 128-bit division" -->

### 6.3 Exponents and longer numbers

From the index, a number with an exponent, or within 16 bytes of the text's start, has its digits read by the general
loop, eight at a time. Up to 19 of them then go the same way. If they form an integer up to 2⁵³ and the power of ten is
between −22 and 22, both are exact as `Double`s and one multiplication or division rounds once (William Clinger, 1990).

With more than 19 digits, the first 19 are converted, and so are they plus one: the number lies between the two. If both
give the same `Double`, that is the answer.

### 6.4 Every digit

If they don't, the number lies next to the midpoint between two `Double`s, and only all of its digits can tell on which
side. They are compared with the midpoint as large integers of 2,624 bits, on the stack. No midpoint has more than 768
significant digits, so later ones only matter by being nonzero. This is rare, bounded, and allocates nothing.
<!-- src: JSONNumber.swift, order(of:in:to:exponent:), keptDigitCount 770, Whole -->

### 6.5 Other types

`Decodable` types ask for more than `Double`. Two shortcuts would be wrong:

- **An integer by way of a `Double`** changes past 2⁵³. `123456789012345678.0` is a whole number, and as an `Int64`
  keeps all of its digits.
- **A `Float` by way of a `Double`** can round twice: the nearest `Double` may be exactly halfway between two `Float`s
  when the number itself isn't. That case is recognized and decided by the digits.
<!-- src: JSONView.swift, integer(as:), otherInteger; JSONNumber.swift, float(in:from:to:) -->

### 6.6 Why not the standard library's

The hard numbers could be left to `Double(_:)`, but our tests found inputs that it gets wrong in Swift 6.4.4: a valid
number of 429 digits stops the process, some values next to 2⁻¹⁰²¹ come back halved, a tie followed by zeros past about
768 digits is misrounded, and very long numbers are refused. macOS' `strtod` stops the process on some numbers next to a
tie too. For a parser of other people's bytes, a crash on valid input is a denial of service. All conversions are
BytesJSON's own.
<!-- src: JSONNumber.swift doc comment; Benchmarks/RESULTS.md "JSON's numbers, names, and the dead stack" -->

## 7. Writing

Writing is easier than reading: the program knows what comes next. What's left to win is in the details, and most of it
is in strings and `Double`s.

### 7.1 A writer that keeps its place

`JSONTextWriter` owns memory that grows by doubling and is kept from one text to the next, so once it has room for the
longest text, writing allocates nothing.

Every store needs room, and asking for it is a comparison. Asking once for each byte would be most of the work. So room
is asked for by constants: a number needs at most 48 bytes, a short string 18, a name in a tree 24, and a member's name,
value, and comma ask together. Stores are 8 or 16 bytes wide even if fewer count, since that takes one instruction and
no branch on the length. The place only moves by as many as count, and the next store covers the rest.

For a tree, that place is in a register the whole time: each function is given it and returns it. An array's comma after
the last element becomes its closing bracket, so no element has to ask whether it's the last.

`@JSONRecord` knows more: a member's name with its comma, quotes, and colon is a constant, `,"created_at":`, whose
length is known when the program is compiled. It is a store or two.
<!-- src: JSONTextWriter.swift (reserve, _write(literal:)), JSONWriting.swift (valueRoom 56, nameRoom 24) -->

### 7.2 Strings

Only quotes, backslashes, and control characters have to be escaped, and most strings have none. So the string is copied
and checked in the same step, 64 bytes at a time, then 16. The last 16 bytes are loaded so that they end where the
string does, over some that were copied already, which saves a loop for the rest. A string of up to 15 bytes is in its
`String` value itself: one comparison, one store, two quotes.

If a block has something to escape, a mask says where. All 64 bytes are copied, the escape is written over the first
byte that needs one, and the 64 bytes after that one are copied again behind it. That copies far more than necessary,
and is faster, because copying just as many bytes as there are before the next escape would be a branch on a length that
can't be guessed. A text of nothing but escapes is written twice as fast this way (M1 Max).
<!-- src: JSONTextWriter.swift, write(utf8:at:), writeEscapes; RESULTS.md "What it comes from" -->

### 7.3 Integers

Eight digits are made in one 64-bit register: split into two halves of four digits, those into quarters of two, and
those into single digits, each split a multiplication for all parts at once. Zeros in front are counted and shifted out.
Sixteen digits go the same way in a vector.
<!-- src: JSONNumberWriting.swift, eight, sixteen -->

### 7.4 Doubles: the shortest digits

A `Double` is written with as few digits as read back as the same one: `0.1`, not `0.1000000000000000055`. Any decimal
number closer to it than half the distance to its neighbors will do, and the shortest of those is wanted.

- **Scale.** The number is multiplied by a power of ten, from the same table of 128-bit powers of five that reading uses
  (§6.2), so that the distance to the next `Double` is between 1 and 10. It then is a whole number of 16 or 17 digits
  with a fraction behind it.
- **Choose.** If a multiple of ten is nearer than half that distance, it is the answer, and has zeros at its end that
  aren't written. If not, the nearest whole number is. Which case it is can't be guessed, so it is computed and not
  branched to.
- **Doubt.** The product isn't exact. If it's within a few units of one of the limits, a slower function decides with
  exact ones. It is Raffaello Giulietti's Schubfach (2020), which also takes the numbers with other rules: powers of
  two, whose neighbors aren't equally far, and very small ones.

The digits come out of §7.3's vector. A table lookup puts them around the point, and the count of zeros at the end says
where to stop, all without a branch on how many digits there are.

The idea of the one multiplication is żmij's (2025), a recent reading of Schubfach. The standard library finds the same
digits, but makes a `String` for each number.
<!-- src: JSONNumberWriting.swift, store(_: Double), storeExactly, store(_:_:_:); the earlier version: git, JSONWriting.swift -->

### 7.5 Two styles, and a function apart

Text is compact, or indented as cJSON does it, since the network tester writes its reports as iperf3 does.

A function that only escapes strings, `append(jsonEscapingUTF8:)`, lives in Bytes' core module, not in BytesJSON. A
download tool that escapes strings for one report would otherwise link the whole reader, which cost it 0.3 million
instructions at every launch.
<!-- src: Bytes/Sources/Bytes/JSONEscaping.swift, first comment; JSONWriting.swift, Style -->

### 7.6 Types that are `Encodable`

`JSONTextEncoder` is the counterpart of §4.3's decoder: it writes any `Encodable` type as JSONEncoder does, without
Foundation, or with it for dates, `Data`, `URL`, and `Decimal`.

An `Encodable` type isn't asked for its members. It is given an encoder, asks that for a container, and puts its values
in, and it may open a container inside another and go on with the outer one. Foundation's encoder therefore builds the
whole value as a tree first. `JSONTextEncoder` writes into the text at once, since types nearly always encode in order.
A container that is used again after something was written behind it gets a text of its own, which is put in its place
at the end.
<!-- src: Bytes/Sources/BytesJSON/JSONTextEncoder.swift, comments of JSONTextEncoder and JSONEncodingState -->

For a post of 303 bytes that takes 3,985 cycles and 2 allocations, where JSONEncoder takes 17,754 and 18.4 (on an M1
Max). Most of what is left is the protocol's: a container is a box on the heap, and each member a call through a table
of functions. A `@JSONRecord` has neither, and stays the fast way.
<!-- src: M1 Max only: Bytes/Benchmarks/RESULTS.md "2026-12-29: Encodable types written" -->

## 8. What Bytes supplies

BytesJSON has no C and no intrinsics of its own. What it needs from the machine comes from the general parts of Bytes,
which the [HTTP parser](../HTTPBytes/WRITEUP.md), checksums, and archive readers share. The first seven rows were added
for JSON, in Bytes and not in BytesJSON, because other parsers can use them:

| From Bytes | What it does here |
|---|---|
| `InterleavedByteBlock.bitPlanes` | 64 bytes as 8 words, from which every class of byte is plain logic (§3.1) |
| `InterleavedByteBlock.classes(low:high:)` | eight kinds of byte as eight masks, by two table lookups (§3.1) |
| `RunScan`, `MarkShift` | marks moved over a run, or to the next byte, across blocks (§3.4) |
| `UncheckedRawSpan` | loads that are one instruction in a function of any size, each marked `unsafe` and checked by its caller (§9) |
| `firstLane` of a comparison | the first of 16 bytes that matches, in three instructions (§5.3) |
| `Array(exactCount:element:)` | an array made in place, in one allocation of its exact size (§5.5) |
| `asciiDigits(before:count:)` | up to 16 digits whose end is known, in one or two words (§6.1) |
| `RawSpan` readers | bounds-checked access to borrowed bytes; no copy into the parser |
| `UTF8Span(validating:)` | the whole text checked once (§2) |
| `UInt64.prefixXOR` | a mask of quotes to a mask of strings, by `pmull` (§3.3) |
| `ByteBlock` and `mask` | the few masks that escapes and streams need, by comparison |
| `ByteLanes.lookup` | sixteen table lookups at once: blanks, and digits put around a point (§7.4) |
| `asciiDigitRun(at:)` | digits whose end isn't known, eight in one word (§6.3) |
| `firstByteOffset(where:from:)` | the next line feed, 16 bytes at a time |
| `optimizerBarrier` | a value that LLVM can't see through (§5.2, §9) |
| `forEachClaimed`, `SystemResources` (BytesAsync) | parts of a text claimed by as many workers as the machine has cores (§5.9) |
| `BytesError` | typed errors, no allocation to throw one |

What needs an instruction Swift has no name for has a portable form in plain Swift, for other machines and for builds
that don't want the C module with its one-line wrappers. The bit planes, for example, are then eight masks by
comparison.
<!-- src: git diff of Sources/Bytes; UncheckedLoads.swift, ByteScan.swift (firstLane), InterleavedByteBlock.swift, #else branches -->

[Fast Swift for Binary Data §7](OPTIMIZATION.md#7-scanning-and-shuffles-bytelanes-bytematches-groupshuffle-cbytesneon)
describes the scanning types by themselves.

## 9. Getting the compiler to agree

Much of the work was making Swift and LLVM produce the code that the algorithm describes. What came up, with the general
lesson in each:

- **A clever optimizer undid the transposition.** LLVM moved some steps of the bit planes past the permutations that
  follow them, where they had to be done a few bytes at a time. So the vectors pass through an empty `asm` statement
  first, which generates no instruction and which the optimizer can't move work across. Packing comparisons into a mask
  had needed the same: LLVM had turned 39 instructions into 173.
- **Branches where none were written, and the other way round.** LLVM turns a selection into a branch if it thinks it
  understands the condition, which is ruinous for one that can't be guessed. The barrier on the condition stops it. §5.2
  needs the opposite, a branch that LLVM would remove, and the same barrier on the constants keeps it.
- **Inlining stops when a function is large.** `RawSpan`'s own unchecked loads are small functions, and in the scanner's
  loop 34 of them stayed calls. `UncheckedRawSpan`'s are transparent: a load is a load in any function.
- **Vector code that isn't.** `replacing(with:where:)` and vectors written as array literals compile to one step per
  lane in Swift 6.4.4. ANDs with a mask, and `Byte16` literals, do the same in one or two instructions.
- **Arrays through generic code.** `Array(unsafeUninitializedCapacity:)` looks like the way to make an array at its
  exact size. It looks up metadata and asks `malloc` for the real size of the block, every time. For small arrays that
  costs more than the allocation. `Array(exactCount:element:)` allocates the way an array literal does.
- **State in locals.** All that carries from block to block, some thirty words, lives in local variables of one
  function. As stored properties they would go through memory in each block. The four loops of §3.10 are one function
  for the same reason: with a structure or a function for each step they took 5 to 10% longer, or 250 cycles more for
  each text, on an M1 Max. A scanner whose address is given to a function that isn't inlined stays in memory too, so a
  copy is given away instead.
- **One function, three uses.** Validating, indexing a short text, and going past a value are the same source, inlined
  each time with constants that say what is wanted.
- **A function that loses a caller changes shape.** Once longer texts had their own loops, the old function's body was
  no longer inlined where the checks below looked for it, and they were looking at an empty shell. So they name the
  function that has the loops.
- **A large tuple is expensive to compile.** The macro kept a type's members in one. The compiler asks whether a tuple
  is `Sendable` at every use, and each time asks all of its elements: 300 members took 248 s to compile on an M1 Max. In
  a structure of their own they take 37 s. Up to 48 members the tuple stays, as it makes better code: the structure cost
  7% of the reading speed.
- **A benchmark can hide the speed.** Handing types to a test harness as `any P.Type` kept generated code from being
  specialized, and it ran at a half to a third of its speed. So types are named where they are decoded, as a program
  would.

None of this shows in the source as a mistake, and all of it can come back with the next compiler or the next edit. So
the compiled code is checked: a list of patterns says that a longer text's index classifies its bytes with vector
lookups, and that the index calls nothing but the copy of the last block and the check of escapes; that a long string is
read and written by vector loops that call nothing; that making values involves no metadata lookup, no lazy global, and
no generic code; and that writing never allocates or counts a reference.
<!-- src: Bytes/codegen-gates.tsv, the JSON rows; UncheckedLoads.swift; LESSONS "The fastest JSON" (Speed), "Typed JSON and writing it" (What the compiler does; large tuple 248 s → 37 s, 7%) -->

## 10. How it is tested

A grammar made of masks is hard to believe by reading it, and a scanner without bounds checks shouldn't be believed at
all, so most of the tests exist to doubt them.

- **A grammar of the tests' own.** A recursive descent checker, written for the tests, too simple to be wrong and using
  nothing of BytesJSON, says whether a text is JSON. The validator, the index, and `JSONReader` must agree with it.
- **Everything short.** All sequences of three tokens out of ten kinds, as they are and inside an array and an object,
  across a block's edge; all strings of three characters from alphabets made for numbers, escapes, both halves of
  surrogates, and words. In the long run, sequences and strings of six.
- **Random texts**, right and nearly right, each somewhere else in its block: 6.4 million in the long run.
- **Other parsers' test texts.** JSONTestSuite's, JSON_checker's, and simdjson's own, more than a thousand, at each of
  the 64 places in a block and the short ones cut at every byte.
- **Ends made to be read past.** For the scanner, texts such as `["\u]` and `[-`, cut at every byte, every byte changed,
  strings and numbers of every length at every place.
- **Several readers, one answer.** The byte-by-byte reader must give the same values, doubles by their bits, and the
  same errors.
- **The place of an error, without asking a reader.** The place is the first byte with which the text can't become right
  any more. So a test cuts a damaged text there and looks for an ending that makes it valid, and then cuts it one byte
  later, where there must be none. For a character that isn't UTF-8 the place is its first byte, and only the first half
  applies.
- **Numbers at their worst.** The exact midpoint in every one of the 2,098 powers of two that `Double` has, followed by
  0, 200, and 900 zeros, and with a digit just above and below; every exponent; random numbers against C's `strtod`.
- **Digits written** against the standard library's, which finds the shortest too: 16 million numbers in the long run,
  random bits, short decimals, and the neighbors of powers of two.
- **Types against JSONDecoder**: values, errors, and the path in each error.
<!-- src: Bytes/Tests/BytesJSONTests: JSONGrammarTests.swift (bulk: 16 seeds × 400,000), JSONDifferentialTests.swift, JSONTextDecoderTests.swift, JSONReadableTests.swift ("dangerous ends", "cut at every place", "every byte changed", "every length at every place"), JSONWritingTests.swift (8 × 2,000,000) -->

Comparing with JSONDecoder also showed where it is wrong or lenient in macOS 27.3. `JSONTextDecoder` differs on purpose:
it refuses `[1,]`, which JSONDecoder accepts; it reads `0e5` as a `Double`, which JSONDecoder refuses; and it doesn't
read `1e-400` as the integer 0.
<!-- src: JSONComparison/RESULTS.md, last paragraph; LESSONS "The fastest JSON" -->

**Mistakes the usual texts never showed.** Each of these was in a version that read or wrote all the benchmark's texts
correctly:

- 60 and more zeros after a digit make a number that is 0 in 64 bits. Zero has to be tested by the digits, not by the
  product.
- Swift's `<<` by a negative count shifts to the right. Late in a block that lost backslashes.
- A `String` made from its raw bits has to be valid UTF-8, also when the reader is repairing a text that isn't.
- **The writer wrote past its memory.** Room for the next comma is made with each value, and a closing bracket takes the
  comma's place. When 128 arrays closed together, one after the other used the same room, and the last byte was outside.
  All tests had passed. Now every value leaves room for 8 bytes after it, and the tests close brackets together at every
  capacity.

This one was found by a review that wrote its own checker. After the fixes it found no difference in 1.5 million more
texts, with Address Sanitizer watching every access.

**The index in several loops (§3.10) brought two more**, both about what comes after the end of a text that is whole:

- **A link followed out of bounds.** Take a whole array with `,[]]]]` after it, which makes the text wrong. The loop for
  brackets went on through it, and closing brackets without a partner led it through links that nobody had written. A
  review found it. Our first test for it passed without the fix too, because the memory happened to hold harmless
  values. Now the reader first reads a text whose leftovers do harm.
- **An error that came too late.** Half of a surrogate pair in the root's last string is only known to be wrong one
  block later, and errors after the root were dropped.

**Time, too, has a worst case.** Two reviews found seven places where the time or memory grew with the square of the
text's length. No test and no benchmark had shown them. Some, before and after, in seconds on an M1 Max:

| | Before | After | JSONDecoder |
|---|--:|--:|--:|
| `[String: Int]` of 80,000 members, one name twice | 11.3 s | 0.047 s | 0.047 s |
| 80,000 elements that fail as one type and decode as another | 2.85 s | 0.084 s | 0.036 s |
| `count` asked before each of 80,000 elements | 3.5 s | 0.003 s | 0.004 s |
| A stream of 40,000 lines, a byte added after each | 0.74 s | 0.003 s | |
<!-- src: M1 Max only: JSONComparison/RESULTS.md, both "What the review found"; the seventh: reserveCapacity in long arrays of types, 2 million records 12 s -->

Most came from a shortcut that is right for usual texts, such as looking for a member from the last one found. The
remedy is a budget: count the work the shortcut wastes, and change to a method without a bad case once that exceeds the
size of the text. A parser that reads strangers' bytes needs that, since a text that takes a square of its length is an
attack.

## 11. Measurements

One core of an M3 Ultra, GB of text a second, the fastest of many rounds in which all parsers take turns: simdjson 5.6,
yyjson 0.13, glaze 9.1, sonic-rs 0.5.12, and serde_json 1.0.157, each with its best options for this CPU. All results
are compared between parsers, so none is fast by leaving something out unnoticed.
<!-- src: JSONComparison/RESULTS.md "2026-12-31: everything on the M3 Ultra"; versions: Tools/test-data, json-parsers; JSONComparison/Rust/Cargo.lock -->

The last three texts are made for this comparison. `varied` is records whose numbers and strings differ in length,
`shuffled` the same with each record's members in an order of its own, and `twitter-shuffled` is `twitter` treated so.
The others are what every comparison of JSON parsers uses, and they flatter all parsers that guess (§5.2): whether they
validate, find, visit, or make a tree, every one of them takes longer for a byte of `twitter-shuffled` than for one of
`twitter`, by 1.4 to 2.7 times.
<!-- src: JSONComparison/RESULTS.md, 2026-12-31: from sonic-rs validate 2.18 / 1.60 = 1.36 to simdjson find 4.56 / 1.72 = 2.65 -->

### 11.1 Text by text

For validating, visiting, and trees, here are BytesJSON and the fastest of the others; the faster of the two is bold.
First, validating:

| Text | KB | Validate | Fastest other |
|---|--:|--:|---|
| `twitter` | 631.5 | **3.94** | 2.37 glaze |
| `citm_catalog` | 1,727.2 | **4.09** | 3.04 sonic-rs |
| `canada` | 2,251.1 | **3.48** | 2.10 glaze |
| `github_events` | 65.1 | **5.28** | 2.66 glaze |
| `apache_builds` | 127.3 | **4.42** | 2.07 glaze |
| `gsoc-2018` | 3,327.8 | **6.36** | 4.73 sonic-rs |
| `instruments` | 220.3 | **4.54** | 2.23 glaze |
| `marine_ik` | 2,983.5 | **4.04** | 1.84 glaze |
| `mesh` | 723.6 | **4.98** | 1.96 glaze |
| `mesh.pretty` | 1,577.4 | **5.12** | 2.46 glaze |
| `numbers` | 150.1 | **5.37** | 2.15 glaze |
| `random` | 510.5 | **3.63** | 1.74 glaze |
| `twitterescaped` | 562.4 | **4.11** | 1.84 serde_json |
| `update-center` | 533.2 | **3.90** | 1.96 sonic-rs |
| `semanticscholar-corpus` | 8,593.4 | **4.35** | 2.84 sonic-rs |
| `demo` | 0.4 | **3.34** | 2.10 glaze |
| `message` | 0.3 | **3.52** | 1.64 glaze |
| `varied` | 1,086.1 | **3.67** | 1.12 sonic-rs |
| `shuffled` | 951.3 | **3.59** | 0.933 sonic-rs |
| `twitter-shuffled` | 3,732.9 | **2.51** | 1.60 sonic-rs |
| Geometric mean |  | **4.13** | 1.95 glaze |

It is first on every text, by 1.3 times at least, and on the two whose lengths can't be guessed, `varied` and
`shuffled`, by more than 3. The masks do nearly the same work for any text, so these two cost little more than the
others.
<!-- src: gsoc-2018 6.36 / 4.73 = 1.34; varied 3.67 / 1.12 = 3.3; shuffled 3.59 / 0.933 = 3.8 -->

Then reading everything, in one pass and as a tree:

| Text | KB | Visit | Fastest other | `JSONValue` | Fastest other |
|---|--:|--:|---|--:|---|
| `twitter` | 631.5 | **3.57** | 3.50 On-Demand | **1.22** | 0.838 glaze |
| `citm_catalog` | 1,727.2 | **5.05** | 4.21 On-Demand | **1.62** | 1.11 glaze |
| `canada` | 2,251.1 | **1.93** | 1.59 yyjson | **0.728** | 0.577 serde_json |
| `github_events` | 65.1 | **4.39** | 4.21 On-Demand | 1.06 | **1.08** glaze |
| `apache_builds` | 127.3 | **4.12** | 3.96 simdjson | 0.881 | **0.951** glaze |
| `gsoc-2018` | 3,327.8 | **6.51** | 4.97 On-Demand | 1.94 | **2.13** glaze |
| `instruments` | 220.3 | 3.03 | **3.11** On-Demand | **1.22** | 0.725 glaze |
| `marine_ik` | 2,983.5 | **1.67** | 1.46 yyjson | **0.798** | 0.516 serde_json |
| `mesh` | 723.6 | **1.56** | 1.43 On-Demand | **0.968** | 0.662 serde_json |
| `mesh.pretty` | 1,577.4 | **2.61** | 2.43 On-Demand | **1.78** | 1.17 serde_json |
| `numbers` | 150.1 | **2.13** | 1.89 On-Demand | **1.52** | 1.02 glaze |
| `random` | 510.5 | 2.28 | **2.30** On-Demand | **0.606** | 0.506 glaze |
| `twitterescaped` | 562.4 | 2.68 | **2.76** yyjson | **0.848** | 0.686 glaze |
| `update-center` | 533.2 | **3.02** | 2.83 On-Demand | **0.732** | 0.589 glaze |
| `semanticscholar-corpus` | 8,593.4 | **4.29** | 2.77 On-Demand | **1.04** | 0.875 glaze |
| `demo` | 0.4 | 2.32 | **2.87** On-Demand | **0.867** | 0.796 glaze |
| `message` | 0.3 | 1.89 | **2.04** yyjson | **0.709** | 0.474 glaze |
| `varied` | 1,086.1 | **1.33** | 1.25 yyjson | **0.561** | 0.390 glaze |
| `shuffled` | 951.3 | 0.873 | **0.901** On-Demand | **0.444** | 0.325 glaze |
| `twitter-shuffled` | 3,732.9 | 1.54 | **1.57** yyjson | **0.717** | 0.453 glaze |
| Geometric mean |  | **2.52** | 2.30 On-Demand | **0.939** | 0.709 glaze |
<!-- src: JSONComparison/RESULTS.md, 2026-12-31, tables validate, walk (column visitor), value; simdjson's first stage alone left out -->

And finding each value, where nobody does quite the same work: simdjson and yyjson convert numbers and strings while
they parse, BytesJSON leaves them as they are until somebody asks:

| Text | KB | BytesJSON | simdjson | yyjson |
|---|--:|--:|--:|--:|
| `twitter` | 631.5 | 3.70 | **4.56** | 4.27 |
| `citm_catalog` | 1,727.2 | 3.94 | **5.28** | 4.80 |
| `canada` | 2,251.1 | **2.67** | 1.70 | 1.98 |
| `github_events` | 65.1 | 4.92 | **5.29** | 4.38 |
| `apache_builds` | 127.3 | 4.47 | **5.16** | 3.28 |
| `gsoc-2018` | 3,327.8 | 5.15 | **5.50** | 4.64 |
| `instruments` | 220.3 | **3.92** | 3.69 | 3.61 |
| `marine_ik` | 2,983.5 | **2.73** | 1.76 | 1.94 |
| `mesh` | 723.6 | **3.32** | 1.67 | 1.76 |
| `mesh.pretty` | 1,577.4 | **3.87** | 2.73 | 2.12 |
| `numbers` | 150.1 | **3.55** | 2.16 | 2.06 |
| `random` | 510.5 | **3.21** | 2.86 | 2.08 |
| `twitterescaped` | 562.4 | **3.67** | 3.19 | 3.36 |
| `update-center` | 533.2 | **4.10** | 3.97 | 3.12 |
| `semanticscholar-corpus` | 8,593.4 | **3.89** | 3.37 | 3.20 |
| `demo` | 0.4 | 2.74 | 3.18 | **3.24** |
| `message` | 0.3 | 2.31 | 2.11 | **2.60** |
| `varied` | 1,086.1 | **2.15** | 1.40 | 1.43 |
| `shuffled` | 951.3 | **2.04** | 1.02 | 1.01 |
| `twitter-shuffled` | 3,732.9 | **2.13** | 1.72 | 1.90 |
| Geometric mean |  | **3.30** | 2.79 | 2.62 |
<!-- src: JSONComparison/RESULTS.md, 2026-12-31, find -->

- **Validate** checks UTF-8 and the whole grammar. simdjson has no such job; its first stage alone, which finds tokens
  and doesn't check what they say, runs at 7.44. sonic-rs and serde_json validate by reading a value and ignoring it,
  which isn't the whole grammar: of 1,430 damaged texts they judge 47 and 18 otherwise than the grammar does.
- **Visit** is every name, string, and number, once. "On-Demand" is simdjson's lazy interface, which checks only what it
  goes past. BytesJSON is first on 13 of the 20 texts. On six others it is within 8% of the fastest, and on `demo`, a
  text of 0.4 KB, On-Demand is 1.24 times as fast.
- **`JSONValue`** is compared with the trees of glaze, serde_json (0.539), and Foundation's JSONSerialization (0.183).
  glaze makes three of the trees faster, by up to 1.10 times.
- **Find** checks everything and keeps where each value is, in memory used again. BytesJSON leads on texts full of
  numbers (`canada`, `mesh`) and on varied records. On seven texts, mostly strings and short tokens, simdjson or yyjson
  is ahead, by up to 1.34 times on `citm_catalog`. What's left there is the grammar and the brackets, which the others
  check while they read the values.

With new memory for each text instead of a reader that keeps its own, BytesJSON finds values at 3.28 GB/s, simdjson at
2.59, and yyjson at 2.57.
<!-- src: JSONComparison/RESULTS.md, 2026-12-31, "Where it's behind"; validate, "simdjson's tokens" 7.44; document 3.28, 2.59, 2.57 -->

### 11.2 Types

The same types for each library, each by its own means; all results are compared with JSONDecoder's. The two shuffled
texts are `twitter` and `citm_catalog` with their members in another order in each object. The fastest of each column is
bold:

| | `twitter` | `citm_catalog` | `canada` | `twitter-shuffled` | `citm_catalog-shuffled` | Geometric mean |
|---|--:|--:|--:|--:|--:|--:|
| BytesJSON, `@JSONRecord` | 2.93 | **4.09** | 0.831 | 1.53 | 1.17 | **1.78** |
| BytesJSON, swift-serialization's macros | 2.54 | 1.80 | 0.538 | 1.41 | 0.596 | 1.16 |
| BytesJSON, `Decodable` | 1.86 | 0.490 | 0.376 | 0.899 | 0.149 | 0.540 |
| glaze (C++) | 3.18 | 3.15 | 0.763 | **1.62** | **1.39** | 1.77 |
| glaze, checking UTF-8 | 2.52 | 3.22 | 0.775 | 1.32 | 1.36 | 1.63 |
| simdjson On-Demand (C++) | **4.56** | 4.04 | 0.764 | 1.03 | 0.743 | 1.61 |
| sonic-rs (Rust) | 2.03 | 2.48 | 0.785 | 1.34 | 0.865 | 1.36 |
| direct-json (Swift) | 1.69 | 2.77 | 0.346 | 1.06 | 1.06 | 1.13 |
| serde_json (Rust) | 1.70 | 1.52 | **0.840** | 1.06 | 0.673 | 1.09 |
| swift-serialization, its own parser | 1.05 | 0.886 | 0.294 | 0.729 | 0.298 | 0.568 |
| JSONDecoder | 0.412 | 0.181 | 0.071 | 0.293 | 0.053 | 0.153 |
<!-- src: JSONComparison/RESULTS.md, 2026-12-31, typed -->

No library is first everywhere. On-Demand reads `twitter` 1.56 times as fast: most of each record there is something
that the types don't have, and it goes past that mostly unchecked. By default glaze does so too, and accepts text that
isn't UTF-8, so the row below it is nearer to the work of the others. It is ahead on the shuffled `citm_catalog` either
way, by 1.16 times when it checks. serde_json is level on `canada`. On average `@JSONRecord` is 1.09 times as fast as
the next that checks all of the text, and 1.01 times as fast as the next that doesn't.
<!-- src: the same: 4.56 / 2.93 = 1.56; 1.36 / 1.17 = 1.16; 0.840 / 0.831 = 1.01; 1.78 / 1.63 = 1.09; 1.78 / 1.77 = 1.01; "simdjson On-Demand and glaze leave what the type doesn't have mostly unchecked" -->

Among Swift's libraries the nearest is direct-json: `@JSONRecord` is 1.7 times as fast on `twitter`, 1.5 on
`citm_catalog`, 2.4 on `canada`, and 1.4 and 1.1 on the shuffled ones.
<!-- src: 2.93 / 1.69 = 1.73, 4.09 / 2.77 = 1.48, 0.831 / 0.346 = 2.40, 1.53 / 1.06 = 1.44, 1.17 / 1.06 = 1.10 -->

### 11.3 Writing

Here every writer gets the same values, and all speeds are by one count, the text's bytes without blanks:

| Text | KB | BytesJSON | yyjson | glaze | sonic-rs | serde_json | JSONSerialization |
|---|--:|--:|--:|--:|--:|--:|--:|
| `twitter` | 466.9 | **7.78** | 5.43 | 2.59 | 3.03 | 1.74 | 0.245 |
| `citm_catalog` | 500.3 | **3.88** | 3.62 | 1.24 | 1.57 | 1.30 | 0.135 |
| `canada` | 2,090.2 | 1.88 | 1.62 | **1.92** | 1.22 | 1.29 | 0.061 |
| `github_events` | 53.3 | **9.98** | 7.04 | 3.27 | 3.68 | 1.84 | 0.342 |
| `apache_builds` | 94.7 | **7.50** | 6.03 | 2.32 | 2.69 | 1.47 | 0.294 |
| `gsoc-2018` | 3,070 | **12.83** | 5.59 | 7.20 | 8.09 | 2.37 | 0.462 |
| `instruments` | 108.3 | **4.81** | 4.23 | 1.35 | 1.48 | 1.14 | 0.137 |
| `marine_ik` | 1,828.1 | **1.30** | **1.30** | 0.751 | 0.491 | 0.505 | 0.041 |
| `mesh` | 642.7 | 1.86 | **1.91** | 1.17 | 0.589 | 0.634 | 0.056 |
| `mesh.pretty` | 642.7 | **1.87** | 1.86 | 1.16 | 0.590 | 0.640 | 0.039 |
| `numbers` | 150.1 | **1.94** | 1.67 | 1.92 | 0.515 | 0.520 | 0.053 |
| `random` | 461.5 | **6.32** | 4.47 | 1.55 | 1.99 | 1.27 | 0.169 |
| `twitterescaped` | 466.9 | **7.96** | 4.22 | 2.60 | 3.09 | 1.79 | 0.249 |
| `update-center` | 533 | **8.12** | 5.62 | 2.23 | 2.86 | 1.52 | 0.296 |
| `semanticscholar-corpus` | 8,588.4 | **7.66** | 6.02 | 3.25 | 4.05 | 1.75 | 0.319 |
| `demo` | 0.2 | **1.76** | 1.67 | 0.929 | 1.06 | 0.940 | 0.109 |
| `message` | 0.3 | 2.16 | **2.23** | 1.11 | 1.20 | 1.02 | 0.097 |
| `varied` | 1,084.5 | **2.67** | 1.80 | 1.26 | 0.948 | 0.796 | 0.109 |
| `shuffled` | 949.9 | **2.04** | 1.30 | 1.05 | 0.830 | 0.764 | 0.110 |
| `twitter-shuffled` | 3,732.9 | **3.63** | 2.52 | 1.70 | 1.97 | 1.61 | 0.248 |
| Geometric mean |  | **3.86** | 3.00 | 1.73 | 1.57 | 1.14 | 0.139 |
<!-- src: JSONComparison/RESULTS.md, 2026-12-31, write -->

The more of a text is strings, the faster it is: `gsoc-2018` is long paragraphs, copied 64 bytes at a time. `marine_ik`
is numbers, and nearly all of its time goes into digits. Three writers are ahead on one text each or level, by 3% at
most: glaze on `canada`, yyjson on `mesh` and `message`.
<!-- src: 1.92 / 1.88 = 1.02, 1.91 / 1.86 = 1.03, 2.23 / 2.16 = 1.03 -->

Types, written by the same libraries as in §11.2:

| | `twitter` | `citm_catalog` | `canada` | `twitter-shuffled` | `citm_catalog-shuffled` | Geometric mean |
|---|--:|--:|--:|--:|--:|--:|
| BytesJSON, `@JSONRecord` | **11.47** | **4.17** | 2.11 | **11.35** | **4.16** | **5.44** |
| glaze | 6.49 | 3.11 | **2.67** | 6.66 | 3.48 | 4.16 |
| sonic-rs | 5.35 | 1.93 | 1.48 | 5.42 | 2.34 | 2.87 |
| direct-json | 3.12 | 2.50 | 0.983 | 3.16 | 2.48 | 2.27 |
| serde_json | 2.11 | 1.74 | 1.48 | 2.11 | 1.76 | 1.82 |
| swift-serialization | 1.23 | 0.766 | 0.338 | 1.26 | 0.760 | 0.788 |
| JSONEncoder | 0.193 | 0.046 | 0.145 | 0.192 | 0.047 | 0.103 |
<!-- src: JSONComparison/RESULTS.md, 2026-12-31, the second write table -->

glaze writes `canada` 1.27 times as fast, which is all coordinates of 15 to 17 digits. No branch goes wrong there:
BytesJSON executes more instructions.
<!-- src: 2.67 / 2.11 = 1.27 -->

### 11.4 Lines, and all cores

JSON Lines, each line checked. The first four columns are one parser on one thread, or on two where it says so:

| | In memory | Pieces of 64 KB | simdjson | simdjson, 2 threads | All cores |
|---|--:|--:|--:|--:|--:|
| Messages of 300 bytes, 604 KB | 3.11 | 2.16 | 2.17 | 2.19 | **6.59** |
| Statuses, 1.9 MB | 3.67 | 3.19 | 3.63 | 4.37 | **13.34** |
| 50 MB | 3.65 | 3.16 | 3.48 | 6.24 | **52.75** |
<!-- src: JSONComparison/RESULTS.md, 2026-12-31, lines -->

simdjson converts numbers and strings while it checks a line, BytesJSON doesn't. On one thread BytesJSON is ahead in
each row, by 1% for the statuses. simdjson can hand its first stage to a second thread, which pays for long texts: with
two threads it reads 50 MB 1.7 times as fast as BytesJSON with one. On all 24 performance cores (§5.9) BytesJSON is 14
times as fast as on one, for a text that is long enough. The two shorter texts are half a millisecond of work at most,
too little to give every core something to do.

As `@JSONRecord` types, 50 MB of statuses are read at 2.30 GB/s from lines and 2.65 from one array, and by all cores at
14.7 and 13.5. That is 6.4 and 5.1 times as fast, less than for lines that are only checked. The likely reason is that
every record then allocates its strings and arrays (§5.9), which we haven't traced.
<!-- src: the same: 3.67 / 3.63; 6.24 / 3.65 = 1.71; 52.75 / 3.65 = 14.5; 604 KB at 3.11 and 1.9 MB at 3.67 GB/s = 0.2 and 0.5 ms; typed lines 2.30, 14.73, array 2.65, 13.49. The reason is an inference -->

## 12. Limits and open ends

- **One pass lives by guessing.** On records whose lengths and order can't be guessed its lead over the index is gone
  (§5.2), though the other parsers lose as much or more.
- **Short tokens.** Finding values in texts like `citm_catalog` is slower than simdjson's and yyjson's way, by up to
  1.34 times.
- **The short loops (§3.10) need table lookups** in one instruction. The portable builds keep the one loop.
- **Large types take long to compile.** A `@JSONRecord` of 80 members takes 8 s, one of 300 takes 37, on an M1 Max.
- **Texts below 2 GiB**, for the index: offsets are 31 bits. `validate` takes any size, and a stream any length of
  values below that.
- **The index reserves room for the worst text**, a value every other byte: 4 bytes for each byte of text. What isn't
  written is never touched, but it is address space, and a `JSONReader` keeps it until it is told to let go.
- **A large document as `JSONValue` takes many times its size in memory**, since each value is a value of its own. It is
  meant for messages and reports.
- **`Decodable` and `Encodable` pay for their protocols**: 0.540 GB/s to read, against 1.78 for `@JSONRecord`. An array
  whose elements fail as one type and are tried as another costs a coding path each time, and takes 2.3 times as long as
  with JSONDecoder (on an M1 Max).
- **A `Float` with a fraction** still goes through a `String` when written.
- **Apple's processors only.** The portable code runs elsewhere, but we have no numbers for it.
<!-- src: JSONIndex.swift, capacity(…), maximumByteCount; JSONComparison/RESULTS.md, 2026-12-31, typed; M1 Max only: compile times; 0.084 s against 0.036 s, "What the review found"; JSONNumberWriting.swift, Float -->

## Glossary

- **ASCII**: the characters below 0x80, each one byte in UTF-8.
- **bit plane**: a word with one bit of each byte of a block: eight of them hold 64 bytes.
- **block**: 64 bytes of text, whose masks fit into 64-bit registers.
- **chain**: instructions that each need the result of the one before, so that they can't overlap.
- **continuation byte**: a byte from 80 to BF, the second or a later one of a character in UTF-8.
- **escape**: a backslash and what follows it in a JSON string, standing for another character.
- **GB/s**: billions of bytes of JSON text a second.
- **index**: the list of nodes that the masks make of a text.
- **JSON Lines**: a text with one JSON value a line.
- **lead byte**: the first byte of a character of two or more bytes in UTF-8; it says how many follow.
- **mask**: a 64-bit integer with a bit for each byte of a block.
- **midpoint**: the number halfway between two neighboring `Double`s, where rounding changes from one to the other.
- **misprediction**: a branch that goes another way than the CPU guessed, which throws away the work done ahead.
- **node**: 8 bytes that say where a value begins and ends.
- **perfect hash**: a hash that gives each of a fixed set of names a number of its own.
- **running XOR**: a mask in which each bit is the XOR of all bits up to it; of quotes, it is what's inside strings.
- **scanner**: the one-pass reader's place in the text, which checks and converts the value there.
- **surrogates**: two `\u` escapes that stand for one character beyond 16 bits.
- **table lookup (`tbl`)**: an instruction that picks 16 bytes from a table in registers by 16 indexes.
- **tag**: a member that says which of several types an object is.
- **token**: the smallest part of a text that means something: a bracket, a comma, a string, a number.
- **UTF-8**: the encoding of text that JSON requires, with one to four bytes a character.
- **visitor**: a type that is told of each value as it is read, and keeps what it wants.

## Further reading

- Geoff Langdale and Daniel Lemire, [Parsing Gigabytes of JSON per Second](https://arxiv.org/abs/1902.08318), 2019:
  masks for quotes, escapes, and strings, and the two stages.
- Robert D. Cameron and others, on Parabix and parallel bit streams: bytes as bit planes, and runs followed by an
  addition.
- John Keiser and Daniel Lemire, [Validating UTF-8 In Less Than One Instruction Per
  Byte](https://arxiv.org/abs/2010.03090), 2021.
- Daniel Lemire, [Number Parsing at a Gigabyte per Second](https://arxiv.org/abs/2101.11408), 2021, and Noble Mushtak
  and Daniel Lemire, [Fast Number Parsing Without Fallback](https://arxiv.org/abs/2212.06644), 2023: one 128-bit
  product.
- William D. Clinger, How to Read Floating Point Numbers Accurately, 1990.
- Raffaello Giulietti, The Schubfach way to render doubles, 2020: the shortest digits.
- [RFC 8259](https://www.rfc-editor.org/rfc/rfc8259): JSON.
- [HTTPBytes](../HTTPBytes/WRITEUP.md): masks applied to HTTP/1 heads.
- [Networking](NETWORKING.md): where the messages come from.
