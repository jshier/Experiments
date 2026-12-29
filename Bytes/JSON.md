# Vectorized JSON in Swift: how BytesJSON reads and writes

BytesJSON has two ways through a JSON text. One turns every 64 bytes into a few dozen bit masks, and arithmetic on the masks checks
the whole grammar, for all of the block's tokens at once: no branch asks what a token is. That is the way to check a text, or to find a few
values in it. The other goes from value to value once and converts each as it meets it, which is faster when all of them are wanted: a tree, or a
program's own types. This page explains both with worked examples, how numbers are converted exactly in either direction, what Bytes and the compiler
contribute, and how it compares with the fastest parsers and writers of C++, C, and Rust.

**What BytesJSON is.** A module of Bytes, our Swift package for binary data. It checks a text without keeping anything, reads it
whole or value by value, reads JSON Lines, also from bytes that arrive in pieces, and reads and writes a program's own types. The
programs built on Bytes use it for messages and reports: an iperf3-compatible network tester's control connection and results,
archive listings, and key-server replies.
<!-- src: Bytes/Sources/BytesJSON; users: swerf, NativeArchives, NativeAEA's WKMS (all by JSONValue; none uses @JSONRecord yet); swurl uses only the escaping -->

**How to read it.** §1 has the API and the results in brief. §2 is what both ways start with, the check for UTF-8. §3 is the grammar on masks and §4 what is
read from it; §5 is the one pass, with the types. §6 is numbers, §7 writing, §8 the parts that Bytes supplies, §9 what Swift needed before the
compiler produced the code we wanted, §10 testing, §11 the measurements, and §12 what is missing.
[Swift to Silicon](FOUNDATIONS.md) explains the CPU behind the timings, and [Fast Swift for Binary Data](OPTIMIZATION.md)
the general techniques.

**The machine.** All numbers come from one Apple M1 Max (8 performance and 2 efficiency cores), macOS 27.3, Swift 6.4.4, release
builds, one thread unless a line says otherwise.
<!-- src: JSONComparison/RESULTS.md "2026-12-26"; Bytes/Benchmarks/RESULTS.md, the JSON sections of 2026-12-25 and 2026-12-26 -->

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
- [13. Further reading](#13-further-reading)

## 1. At a glance

### 1.1 The API

How to read depends on what the program wants to have afterwards:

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

The input is a `RawSpan`, borrowed bytes from any source, so nothing has to become a `Data` or a `String` first. A type, a tree, or a view is only
handed out once all of its text has been checked, the parts that nobody asked for too. Only a visitor sees values before the end is known to be
right.

`JSONValue` is an enum: `null`, `bool`, `integer` (an `Int64`), `double`, `string`, `array`, `object`. An object keeps its
members in the order they were written, duplicates included, and finds one by going through them: objects in messages
have few members.

The readers take the limits that input from a stranger needs: 128 levels of nesting unless told otherwise, and for `JSONValue` a
maximum number of values and whether text that isn't UTF-8 is refused or repaired. Errors are typed. Those of the one-pass readers (`JSONReadingError`: types, trees, visitors) say what was
wrong, at which byte, and by which names and indices one gets there.
<!-- src: Sources/BytesJSON/JSONReader.swift, JSONView.swift, JSONStream.swift, JSONReadable.swift, JSONReadingError.swift, JSONVisitor.swift, JSONLines.swift, JSONValue.swift, JSONReading.swift; BytesJSONMacros/JSONMacros.swift; BytesJSONAsync/ParallelReading.swift -->

### 1.2 The results in brief

GB of JSON a second, geometric means over 20 texts (types: 5 texts, lines: 3), each parser with its best options for this CPU:

<!-- viz: json-parsers -->
| Job | BytesJSON | Fastest other |
|---|--:|---|
| Validate: UTF-8 and the whole grammar, nothing kept | **2.91** | 1.46, glaze |
| Find: every value found, in memory used again | **2.29** | 1.91, simdjson |
| Visit: every name, string, and number read once | **1.99** | 1.65, yyjson |
| A tree that owns its memory (`JSONValue`) | **0.749** | 0.567, glaze |
| Types read, by `@JSONRecord` | **1.39** | 1.33, glaze; 1.23 when it checks for UTF-8, as BytesJSON always does |
| Types read, by `Decodable` | 0.365 | 0.119, JSONDecoder |
| JSON Lines, in memory | **2.49** | 2.27, simdjson with a second thread |
| A tree written | **2.90** | 2.27, yyjson |
| Types written, by `@JSONRecord` | **4.09** | 2.85, glaze |
<!-- /viz -->
<!-- src: JSONComparison/RESULTS.md "2026-12-26", first table, "Swift types", "Lines and cores" -->

These are means. On single texts others win: simdjson or yyjson find values faster in 9 of the 20 texts, and glaze reads some types and
writes one text of coordinates faster (§11). The row for finding is from a later run than the others, on a busier machine and with simdjson 5.6 instead of 5.5, so compare within a row. All ten cores together read 50 MB of JSON Lines at 18.2 GB/s, 7.0 times as fast as one.

### 1.3 Why a byte at a time is slow

The obvious parser looks at a byte, switches on it, and moves on. Our first one did, and it is still there (§4.5). It has
three costs:

- **Every byte is loaded and tested by itself.** Inside a string, each byte asks the same three questions: a quote, a
  backslash, a control character?
- **The questions' answers are branches.** Strings and numbers in real JSON are short and of varying length, so the
  branch that ends each one is hard to predict, and a wrong guess throws away the work of a dozen or more cycles.
- **Each step waits for the one before.** Where a string starts isn't known until the last one has ended.

It took 196 to 271 instructions a byte on messages and records.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-25: JSON read from an index": 301 B 271, 8 KB 196, posts 219 -->

Geoff Langdale and Daniel Lemire's [simdjson](https://arxiv.org/abs/1902.08318) (2019) removed most of that by splitting the work
in two. A first stage finds where the tokens are, in fixed-size blocks and with no branch on what the bytes say. A second
stage walks the list it made and checks the grammar, with a branch or more for each token.

Our second reader followed that design, and the second stage was most of its time: validating ran at 1.43 GB/s, though finding the
tokens ran at 3.6. So the question was whether the second stage needs tokens at all. If a mask can say where the numbers
are, another can say where they end, and a third what may stand there. The grammar becomes more masks, and the branches go. That
validated the same texts at 3.00 GB/s, and is §3.
<!-- src: Writeups/JSON-Plan-2026-12-25.md, first table (1.43, index 3.59); Bytes/Benchmarks/RESULTS.md: 1.43 → 3.00, over 17 texts -->

It is no answer for a program that wants every value. The masks say where values are, and reading them is then a second pass over the text. §5 goes the
other way: once over the text, with branches, but arranged so that the CPU guesses them and the third cost, the waiting, disappears.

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

At 23 to 90 GB/s this step is close to free. The 23 is a text with accented and other non-ASCII characters.
<!-- src: Benchmarks/RESULTS.md "how fast JSON can be read and written", UTF-8 column -->

If the check fails, the text isn't necessarily refused: with `invalidText: .repaired`, `JSONValue` reads a copy of it repaired as
`String(decoding:as:)` would. Each string comes out as it would by itself, because the quotes and backslashes around the damage are
ASCII, which ends any broken sequence.

## 3. Second step: the grammar, on masks

This step goes over the text once, 64 bytes at a time, and answers two questions together: is it JSON, and where is each value? A
**mask** here is a 64-bit integer with a bit for each byte of the block, bit 0 for the first byte. Nearly everything below is
logic and addition on such words, the same for every block whatever it says.

The formulas are the same for every text. How the work is arranged differs: to validate, one loop does all of it for a block and then takes the next. The index of a text of 256 bytes or more is made
in several short loops, each over 1 KB (§3.10).

A few things do branch: a block without backslashes skips the work on escapes, a block that is all inside one string
skips everything else, a block without exponents skips those, and brackets and the words `true`, `false`, and `null` are gone
through one by one.

### 3.1 Sixty-four bytes as eight words

The usual way to a mask is a comparison: 16 bytes with a quote, four times, and then packing the four results into 64 bits. That is
the right way for two or three masks. This reader needs more than a dozen of every block, and more of some.

So the block is turned on its side first. Its 64 bytes of 8 bits become 8 words of 64 bits: `bit0` holds the lowest bit of every
byte, `bit7` the highest. It is a transposition, done with vector shifts and permutations, and costs about as much as three or four
masks made by comparison. After it, any question about a byte's value is plain logic on 64-bit registers, 64 bytes per
operation:

```swift
// `"` is 0x22: upper half 2, lower half 2.
let twos = bit5 & ~(bit7 | bit6 | bit4)
let low2 = bit1 & ~(bit3 | bit2 | bit0)
let quotes = twos & low2
```

The halves are shared. `,` (0x2C), `-` (0x2D), `.` (0x2E), and the space (0x20) all use `twos`, so each costs one more AND. Digits are
the bytes whose upper half is 3 and whose lower half isn't above 9. About 40 operations answer all that every block is asked, and
what few blocks need, such as hexadecimal digits, is worked out only there.

The idea is Robert Cameron's, whose Parabix parsers call the words parallel bit streams. In Bytes it is
`InterleavedByteBlock.bitPlanes`. The bytes are loaded with `ld4`, which deals them out to four vectors in turn, because that order
is the one the transposition starts from.

**With two table lookups first.** The index of a longer text puts something in front of the transposition. JSON's structure has eight kinds of byte that matter: a quote, a backslash, an opening and a closing bracket, a colon, a comma, a space, and the other blanks. Each
gets a bit. One table says which kinds are possible for a byte's lower half, another for its upper half, and the AND of the two answers is the byte's kind. A table of 16 entries is one instruction (`tbl`) for 16 bytes. The results are transposed instead of the
text, and then the eight words *are* the eight masks:

```swift
let kinds = block.classes(low: lowKinds, high: highKinds)
let backslashes = kinds.bit1, commas = kinds.bit5 & outside
```

This is simdjson's classification, with the transposition in place of a comparison for each kind. A quote is 0x22: entry 2 of the lower table has bit 0 set, and so does entry 2 of the upper one. No other entry of the lower table has that bit, and in the upper one only entry 2 does, so
only a quote gets it. Numbers, words, and escapes ask finer questions, and still get their masks from the planes or a comparison, only in blocks that have any.
<!-- src: Bytes/Sources/Bytes/InterleavedByteBlock.swift (classes(low:high:)); Sources/BytesJSON/JSONIndex.swift, JSONClasses ("about 40 operations"); JSONPasses.swift, lowKinds, highKinds -->

### 3.2 Which quotes are real, and which escapes are right

A quote after a backslash is part of the string, unless that backslash is itself escaped. In a run of backslashes every
other one escapes the next byte, so what matters is whether a run's length is odd. Counting would be a loop. simdjson's
trick is a subtraction, whose borrow runs through a whole run in one step:

```swift
let odd: UInt64 = 0xAAAA_AAAA_AAAA_AAAA
let candidates = backslashes & ~isEscaped
let codes = ((candidates &<< 1 | odd) &- candidates) ^ odd
escaped = codes ^ (backslashes | isEscaped)   // bytes that a backslash before them escapes
isEscaped = (codes & backslashes) &>> 63      // carried to the next block
```

What is left is `quotes & ~escaped`: the quotes that open and close strings.

The escapes themselves are checked by shifts. An escaped byte has to be one of `"\/bfnrtu`. After each `u`, four hexadecimal digits:

```swift
error |= (units &<< 1 | units &<< 2 | units &<< 3 | units &<< 4) & ~hexadecimalDigits
```

A `\u` escape for a character beyond 16 bits is written as two, a high surrogate (`D800` to `DBFF`) and a low one (`DC00` to `DFFF`),
and neither may stand alone. Two more shifts look at the first two digits of every `\u` at once, and the rule becomes a
comparison of two masks: the high ones, moved six bytes on, have to be exactly the low ones.
<!-- src: JSONIndex.swift, "Strings" -->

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

Whatever is outside strings and isn't a bracket, comma, colon, or blank is part of a number or a word. The mask of those bytes gives
their first bytes, `scalars & ~(scalars &<< 1)`, and the places right after them, `(scalars &<< 1) & ~scalars`.

### 3.4 Following a run with one addition

Most rules of the grammar have the form "from here, over any number of these, there has to be one of those": from a number's first
digit, over digits, to its end; from a value's end, over blanks, to a comma. Over any number means a loop, and a loop means
a branch that is hard to predict.

An addition does it instead. Put a mark at the first bit of a run of ones and add: the carry passes through the run and comes out
at the first place after it, however long the run is. All runs of a block move at once.

```text
text      1 2 3 _ , _ 4 ,      (_ is a blank)
digits    1 1 1 . . . 1 .
marks     1 . . . . . 1 .      first digits
sum       . . . 1 . . . 1      digits + marks: the places after each number
blanks    . . . 1 . 1 . .
sum       . . . . 1 . . 1      blanks + marks, without blanks: where both numbers' commas are
```

Bits are written with the lowest first, so carries go to the right. A mark that isn't on a run stays where it is, as the second
number's does in the last line. A run that reaches the block's end continues in the next: the carry is kept, and added there.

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

JSON's rules for a number, as masks. `error` collects whatever is wrong, and the text is refused if any bit of it is set.

- After a minus at the start, a digit. After a dot, a digit. Before a dot, a digit.
- After a zero that starts a number, no digit: `012` isn't JSON.
- One dot: the digits after the dot are followed to their end, and what's there must not be another.
- The same for exponents: a digit before the `e`, a sign or a digit after it, and no dot or `e` where the power's digits end.

```swift
error |= signed & ~digits | fractions & ~digits | dots & ~afterDigit
error |= afterZero.next(wholes & zeros) & digits
error |= overFraction.end(from: fractions, over: digits) & dots
```

A block of one long number and a block of ten short ones run the same instructions here. That is why validating is no slower on texts full of
numbers than on others (§11.1), where parsers that look at each token usually are.

### 3.6 What may follow what

The ends of all values, strings and numbers and closing brackets alike, are carried over the blanks with one addition. Call the places
they reach `followsValue`. Then:

- every comma stands at one of them: `commas & ~followsValue` is empty;
- every closing bracket stands at one of them, or right after an opening bracket and blanks;
- no value starts at one: that would be two values with nothing between them.

Names are the other half. After an object's opening bracket and after each comma that is directly in an object, a name is due. Those
places are carried over blanks, and must be opening quotes, or the bracket that closes the object. From there they are
carried over the name, which is a run in the mask of strings, and over blanks again. Where they arrive, a colon is due. The rule isn't "there
must be a colon here" but stronger, and simpler to compute: the places where one is due and the colons outside strings are the same mask.

```swift
error |= commas & ~followsValue | closings & ~(followsValue | followsOpening) | starts & followsValue
error |= names & ~(openingQuotes | closings)
error |= followsName ^ colons
```

That covers cases that need no rule of their own. In `[1, ]` the closing bracket follows a comma, which is neither a value nor an
opening bracket. In `{"a", "b"}` a colon is due at the first comma.
<!-- src: JSONIndex.swift, "What follows what" -->

### 3.7 Brackets

Whether a comma is directly in an object, and whether brackets match, depends on nesting, which no fixed number of word
operations can follow. So brackets are the one part of the structure with a loop. The stack is a bit for each open bracket, 1 for an
object, in one 64-bit register: opening shifts a bit in, closing compares the lowest and shifts it out. Every 63 levels the
word is put aside and a new one begun, down to 1,000 levels.

While it goes through them the loop notes where the innermost bracket changes between array and object. The running XOR of those
places, the same instruction as for strings, is the mask of what is directly inside an object.
<!-- src: JSONIndex.swift, "Brackets", savedStacks -->

### 3.8 A block, worked through

Here are 64 bytes of an object. It has escaped quotes, a comma and a colon that could be mistaken for structure, a
string that ends in an escaped backslash, blanks before some marks and not before others, and a number that may go on in the next
block. The figure lets you type your own, or break this one.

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

Follow the first name. Its closing quote is byte 3, so the value-or-name ends mask has a bit at byte 4. That is a blank, and the addition
carries it to byte 5. A name was due at byte 1, so a colon is due after it: at byte 5 too, and there it is.

The comma at byte 8 and the colon at byte 53 are in strings, so they are in neither of the masks of marks. The quote at byte 56 closes
its string although a backslash precedes it, because that backslash is escaped. The number at 23 ends at byte 30, a blank, and its
comma is found at 31. And the last byte, a `0`, may go on in the next block, so its end isn't in the masks yet; if the
next block begins with `5`, the zero turns out to have been a leading one, and the text is refused there.

Every bit of "a colon is due" is a bit of "colons", every comma and closing bracket is where a value has ended, and every
place where a name is due has a quote. The block is right, and nothing in it was looked at by itself but three brackets and one word.

### 3.9 Nodes: where each value is

If the text is only validated, that is all. For the readers, each block's masks also become entries of a list. There is one **node** of 8
bytes for each value and each name, in the text's order:

| | `start`, 32 bits | `end`, 32 bits |
|---|---|---|
| A string or name | its opening quote | its closing quote, and a bit that says whether it has escapes |
| A number or a word | its first byte | the byte after it |
| An array or object | its bracket, and a bit that says it is one | the number of the node after everything in it |

Commas, colons, and closing brackets have none, so they cost nothing afterwards. A string's length is a subtraction. And an array's
`end` lets a reader pass over it in one step, whatever is inside.

Offsets come from a mask by finding the lowest set bit, storing its position, and clearing it. ARM counts zeros only from the top (`clz`), so the mask is reversed once, before the loop, and not again for each bit. A loop that
stops after the last bit would end on a hard-to-predict branch once a block, so four starts and four ends are written each time,
whether or not there are four. What is written past the last is overwritten by the next block or never read.

A `JSONReader` keeps the list's memory for the next text, so reading one text after
another allocates nothing.
<!-- src: JSONIndex.swift, JSONNode, write(_:to:…); JSONReader.swift; Thresholds "JSON read in place" 0 -->

### 3.10 One loop, or several short ones

At first one loop did everything in this section for a block, nodes included. On texts of names and short strings, simdjson and yyjson found values faster. The time went into waiting. A block takes some 450 instructions, and most of them form one chain: the
quotes need the escapes, the strings need the quotes, the nodes need the strings. A CPU hides such waiting by starting on the next block meanwhile, as far as it can look ahead. An M1 looks ahead about 630 instructions, so hardly two blocks overlapped.

Now four loops go over 1 KB, 16 blocks, one after the other. Each leaves its masks for the next:

| Loop | Does | Leaves out |
|---|---|---|
| Strings and structure | classes, escapes, quotes, the marks outside strings | |
| Numbers and words | §3.5 | blocks without any |
| Nodes and brackets | §3.7, §3.9 | |
| What follows what | §3.6 | the additions over blanks, if the 1 KB has no blanks |

The first loop also drops blocks that are all inside one string: the later loops never see them.

That helps in three ways. A short loop's blocks overlap, since many of them fit into what the CPU looks ahead. Its state fits into the registers, where the one loop had to keep part of it in memory. And a loop can skip a block that has nothing for it. The masks between the loops are two buffers of 1,024 bytes on the stack.

Cycles for 64 bytes of text on an M1 Max, old and new measured in turn:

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
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-28: JSON's index in passes over 1 KB" (a selection of its rows) -->

The last two got slower. Every block there has strings, numbers, words, and brackets, so nothing can be left out. Validating keeps its one loop for a similar reason: without nodes there's less to hold in registers, and four loops gained up to a third on some texts and lost up to a quarter on others. Below 256 bytes there's too little to overlap, so short texts keep the one loop too.

**Splitting has a price in care.** Nodes are now written before the last loop has said whether the grammar holds. So there has to be room for the nodes of any text, a wrong one too, and the reader may not follow a link that a wrong text has made. An early version did follow one, through brackets after the text's end that had no partner. §10 has that story.
<!-- src: Bytes/Sources/BytesJSON/JSONPasses.swift; LESSONS.md "JSON in passes (2026-12-28)"; JSONComparison/RESULTS.md "2026-12-28: values found in passes over 1 KB" (validate) -->

## 4. From the index: some of a text

Everything in this section starts from the nodes of a text that is known to be JSON. Nothing here checks a bracket, looks for the end of
a string, or skips a blank. What can still go wrong is only what the grammar doesn't say: a number that doesn't fit its type, or a
member that isn't there.

### 4.1 In place: `JSONReader` and `JSONView`

A `JSONView` is a place in the text: the text, the nodes, and the number of one node. The first byte of a node's text says what it is: a quote, a digit or
minus, a bracket, a letter. Asking a view for `double` converts the digits then. Asking for `utf8Span` gives the string's bytes where they are, with no copy, if it has
no escapes. `elements` and `members` step from node to node, and `post["likes"]` compares names, passing over each value in one step.

This is the form for a program that needs some of a large text. The whole text is still checked, at 2 GB/s, but what
isn't asked for is never converted.

A view borrows the text and the reader's memory, and Swift's lifetime rules (`~Escapable`) make that safe without counting references: a view
that outlives its text, or one still in use when the reader reads the next, doesn't compile.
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

The stream finds where a value ends and gives that part to a reader: `next()` returns a view from the index, `next(Post.self)` reads a type in one pass
(§5). For JSON Lines the end is a line feed, which can't be inside a
value: a string may not contain one. For the elements of one array, however long, it is a comma or bracket that is in none of the element's
strings, arrays, and objects, found with the masks of §3.2 and §3.3 and a count of open brackets.

It keeps what hasn't been returned yet, usually the start of one value, and allocates nothing for each. A line that isn't JSON is an error once,
and the next call goes on with the line after it. A limit on a value's length, 64 MB unless told otherwise, bounds what a sender can make it hold.
<!-- src: Sources/BytesJSON/JSONStream.swift; Thresholds JSON_lines 0 -->

### 4.3 Types that are `Decodable`

`JSONTextDecoder` decodes any `Decodable` type, as JSONDecoder does. It is for types that have that conformance already, and doesn't need Foundation; a second module,
`BytesJSONFoundation`, adds dates, `Data`, `URL`, and `Decimal`.

Its containers are places in the index. Three things keep it from repeating work:

- **Members in order are found at once.** A type usually asks for its members in the order they were written. So the search for a name
  starts after the last one found.
- **Going back is bounded.** A type that asks in another order would search from the start each time, which for a large object grows with the
  square of its size. The decoder counts the members it has passed in vain. Once they are as many as the text has values and names, objects get a hash
  table. Usual types never reach that.
- **Arrays of `Double`, `String`, and `Int` are read directly**, not through the generic `init(from:)`, which asks a container for each element.

What remains is mostly the price of the protocol: `Codable` is compiled to calls through witness tables and existential containers, which the
runtime looks up. 0.365 GB/s is 3.1 times JSONDecoder's speed, and a quarter of `@JSONRecord`'s.
<!-- src: Sources/BytesJSON/JSONTextDecoder.swift; BytesJSONFoundation/FoundationTypes.swift; JSONComparison/RESULTS.md typed: 0.365/0.119, 0.365/1.39; LESSONS "The fastest JSON", Swift -->

### 4.4 Another library's macros

[swift-serialization](https://github.com/swiftlang/swift-serialization)
generates code for types too, and has a protocol for the parsers beneath it. An adapter makes a `JSONView` such a parser. The same generated types run 1.9 times as fast from
the index as with that library's own parser, 0.805 GB/s against 0.427.
<!-- src: BytesSerialization/Sources/BytesSerializationJSON/JSONNodeDeserializer.swift; JSONComparison/RESULTS.md, "Swift types" -->

### 4.5 When something is wrong

The masks tell that a text is wrong, not what is wrong first: all rules' errors are ORed into one word, and one mistake often breaks several rules.
So the answer is thrown away, and another reader, a plain one that goes byte by byte, reads the text again and
reports the first thing it meets: what is wrong, the first byte that can't be there, and the names and indices that lead to it. Refused texts cost both readings. Accepted ones never touch it, except for a text that is a number, a string, or a
word by itself. The one pass of §5 leaves the grammar's errors to it as well.

The plain reader keeps the arrays and objects it is in on a list of its own instead of calling itself for each, so a deeply nested text can't use up the thread's stack.
An earlier version did call itself, and 1,000 arrays inside each other took 1.1 MB in a debug build, on threads that have 512 KB. That list is also where the path in the error comes from. The one pass notes a path too,
but only as far as it got before it gave up: in half of 400,000 damaged texts that was short of the error. So what is wrong, where, and the path all come from the plain reader.

It has a second job. It is simple enough to be believed, so the tests compare the fast ones with it on every text
(§10).
<!-- src: JSONReading.swift, init(json:), init(scanning:); JSONScalarReader.swift; JSONVisitor.swift, visit(_:maximumDepth:) -->

## 5. All of a text, in one pass

### 5.1 Why a second reader

Going through the index and reading every name, string, and number ran at 1.22 GB/s, where finding them ran at 2.11 (both before the index had the loops of §3.10). The rest is the second pass: each
value's bytes are loaded again, looked at again for what they are, and a number's digits counted again. yyjson and simdjson convert while they parse, and are faster at
this job for that reason.

`JSONScanner` does the same. It stands at a place in the text. It checks the value there, converts it, and goes past it in one step, with no list in between.
Visiting everything runs at 1.99 GB/s this way.

It isn't better at everything. Nothing needs to be converted to validate a text, and there the masks are far ahead: in the prototype of the scanner 2.99 against 2.37. And
the scanner depends on guessing, as the next section explains, which the masks don't. So both stay, each for its jobs.
<!-- src: JSONComparison/RESULTS.md walk and find; Writeups/JSON-Typed-Plan-2026-12-25.md, first table -->

### 5.2 Lengths as branches

A string is found to be 7 bytes long, so the next thing starts 7 bytes and a quote further. That addition can't be done before the length is known, the next load can't be done before
the addition, and so on to the text's end: one chain through the whole text, each link waiting for a load, a comparison, and a count of zeros. A modern core could do several times the work in
that time, but has nothing to do.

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

It returns what it was given, and looks as if it did nothing. But in each case the result is a constant. The jump is predicted, the constant is there at once, and the load of the next value
starts while this one's length is still being computed, only to confirm the guess. The barrier keeps LLVM from noticing that all of it is `count`.

Whether that pays depends on the guess. Members of records come in the same order with names of the same lengths, and coordinates have about the same number of digits. In the prototype,
visiting `canada`, a text of coordinates, went from 0.54 to 1.68 GB/s with this alone. For the lengths of strings that aren't names it is left out, since those can only be guessed by a CPU that has read the same
text before.

That last point matters for measuring, too. A benchmark reads one text over and over, and the predictor learns it. So the comparison has texts that can't be learned as well: records of varied lengths, and
well-known texts with the members of each object in an order of their own. There the scanner's lead shrinks to 1.06 GB/s against the index's 0.871 on varied records, and with members shuffled it's gone, 0.685 against 0.693
(§11.1).
<!-- src: Sources/BytesJSON/JSONScanner.swift, "Lengths by foresight", plainEnd(_:isName:); plan: canada 0.54 → 1.68; RESULTS.md walk: varied, shuffled -->

### 5.3 Strings

A string's end is looked for 16 bytes at a time: compare with a quote, a backslash, and everything below a space, and find the first lane that matches. Names and most values end in the first 16. After that it
goes 64 at a time.

A string with a backslash in it gets a function of its own, which checks the escapes and counts how much shorter the string will be without them. It once took a branch for each escape, which is guessed badly, as
escapes stand anywhere. Now it uses §3.2's subtraction on 64 bytes at a time, and a text of nothing but escapes is visited 3 times as fast.

Strings of up to 15 bytes are put together in registers. Swift stores them inside the `String` itself, as 15 bytes and one with the
length and a flag, so two loads, two masks, and that last byte make one without a call into the standard library. The layout is frozen,
part of every program compiled against it, and a test compares strings made this way with the library's own.
<!-- src: JSONScanner.swift, plainEnd, longEnd, escapes(from:); JSONReadable.swift, makeString; RESULTS.md "What it comes from" (3 times) -->

### 5.4 Numbers as they come

The scanner doesn't know a number's end before it has read it. It loads eight bytes in one word and asks which aren't digits. If all are, three multiplications make their value, and the next eight are loaded. If not, the count of digits is a branch as in
§5.2, the digits are shifted to the word's end so that zeros are in front of them, and the same multiplications apply.

The rules of the grammar are checked on the way: a digit after the minus, no zero before other digits, digits after the point and in the exponent. What comes out is up to 19 digits as one integer and a power of ten, and from
there §6.2 is the same for both readers.
<!-- src: JSONScanner.swift, number(at:), digits(at:after:), eightDigits -->

### 5.5 Visitors, and `JSONValue`

A `JSONVisitor` is given each part of the text as it's read: a name, a number, the start of an array. It says what it wants to know, and the rest is an empty function that disappears when it's compiled. Nothing is allocated.

`JSONValue` is built by such a visitor.

- **Values wait on a stack** until their array or object ends, and are moved out of it at once. So each array is allocated once, with room for just what's in it, though its size wasn't known before.
- **The stack starts in 1 KB of the thread's own stack.** A small message then allocates only what it returns: 4 allocations for 300 bytes with nested objects, 78 for 8 KB.
- **Longer names** tend to come again: every record of a list has the same ones. A table of 256 places, by a hash of the name's length
  and ends, returns the string made the first time, which costs a comparison and a reference count and no allocation.

A number that `Int64` doesn't hold, or that was written with a fraction or an exponent, is kept as a `Double`. `integer(as:)` gives it as an integer only if it's whole and
below 2⁵³: from there on, it may have been another number in the text. A `JSONView` still has all of the digits (§6.5).
<!-- src: JSONVisitor.swift, JSONValueBuilder.swift, JSONStack.swift; JSONNodeNotes/JSONNodeReader (JSONNameTable); Thresholds JSON_parse_300_B 4, JSON_parse_8_KB 78, JSON_visit 0 -->

### 5.6 A program's own types: `@JSONRecord`

Reading into a type is a visit with a purpose. The macro writes one function for each type, a loop over the members of the object:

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

Every value goes from the text's bytes into its own type: no container, no key, no box, no dictionary in between. What a record allocates is its own strings and arrays, and one that has none allocates nothing.

Three decisions in it are about speed:

- **`nil` instead of `throw`.** A type's `read(from:)` returns `nil` when something is wrong, and the scanner knows why. A `throws` in a protocol is called through a pointer in Swift 6.4, also where the type is known.
- **The scanner is a copy, of four words.** Swift passes up to four in registers. With six, reading numbers took a third longer, since the scanner stayed in memory. What seldom changes, such as the depth that's left, is apart, behind one pointer.
- **Arrays collect their first elements in 1 KB on the stack**, and only then allocate, once, at their exact size. Longer ones grow by doubling.

The rules are the same for every type, whether the macro wrote it or a person did. Of two members with one name the first counts. An integer may be written as `1.0` or `1e3`, but has to fit. Only an optional may be `null`, and an optional member or
one with a default may be missing. Members that the type doesn't have are passed over, or refused if that is asked for.
<!-- src: BytesMacrosPlugin/JSONRecordMacro.swift, structBody; JSONReadable.swift; JSONScanner.swift ("Numbers took a third longer with six"); AGENTS.md (throws(E) requirement isn't devirtualized); Thresholds JSON_read_record 0 -->

### 5.7 Which member is it?

A type with five members meets a name. Comparing it with each in turn costs up to five comparisons. Trying them in the order of their declaration, and starting after the last one found, costs one when the text has the same order, and that's what the usual benchmark
texts have. When members come in any order, every comparison is a branch that can't be guessed.

The macro looks for something better while the program is compiled. It takes each name's first eight bytes as one number, and multiplies it by a constant. The product's upper few bits are the name's place in a `switch`. It tries constants, in a fixed sequence, until each name has a place of its own:
a perfect hash.

<!-- viz: json-slots -->
For the members `id`, `created_at`, `text`, `user`, and `likes`, the fifth constant it tries, `0x1B39896A67DB664F`, is one that separates them by three bits:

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

A name `texts` in the text gets 3 as well. The comparison with `text` and its closing quote says that it isn't that, so it is none of the type's.
<!-- /viz -->
<!-- src: computed by a script that repeats JSONRecordMacro.Slots; its result for the type in JSONRecordTests "structure" is the test's, 0x6C45D188D81FF7F -->

When a text is read, that is one load, one multiplication, one jump, and one comparison with the only name it can be, all constants in the machine code. The jump is the only thing to guess: always right when members keep their order, and one wrong guess a member at most when they don't. After it the
name's length is a constant too, so what follows doesn't wait for it (§5.2).

In the usual order this is as fast as guessing the next member. With members shuffled it is 15% faster.

Names that begin with the same eight bytes have their length mixed in. Two that begin alike and are as long, such as `profile_banner_url` and `profile_text_color`, share a number and are compared one after the other. A name written with escapes, `"\u0069d"` for `id`, is no match for
any of them, so it goes to a slower comparison that replaces the escapes first.
<!-- src: JSONRecordMacro.swift, Slots; JSONReadable.swift, _slot, _slot(countedBy:), _takeName, _otherName; RESULTS.md "Members by a perfect hash" (15%) -->

### 5.8 Going past what nobody wants

A type often has only some of an object's members. In `twitter` most of each record is something else. The scanner has to get past those values, and still check them.

Reading them and throwing the result away would be the obvious way. But here nothing is wanted but the end and whether it's right, which is exactly what the masks are for. So the scanner hands an array or object that it has no use for to the validator of §3, which stops at the
bracket that closes it.

That needed one change to it. The validator looks at blocks of 64 bytes, and the block in which the value ends has more behind it, which can be anything. Errors there aren't this value's, so in that block only the bits up to the closing bracket count.
<!-- src: JSONVisitor.swift, containerEnd, fullContainerEnd; JSONIndex.swift, containerEnd(_:maximumDepth:), isPrefix, counted -->

### 5.9 On all cores

One text can be read by several cores if it can be cut into parts, and the difficulty is that nobody knows what is at the place of a cut. It may be inside a string.

**Lines** are easy: a line feed can't be inside a value, so any line feed is a place to begin. The text is cut into up to four parts for each core, none under 64 KB, and each part starts at the first line that begins in it.

**One array** isn't. Whether a chunk starts inside a string depends on all quotes before it. So each chunk is looked at for both cases at once, on all cores: how many levels deeper is its end than its start, if it starts in a string, and if it doesn't? When all chunks have answered, going through the answers
once tells which case each was. Then each looks for its first comma that is directly in the array, and that's where its part begins.

Each part then has to end exactly where the next one begins, so all parts together have been read as one text would be. Nothing depends on the cuts being right. If anything is wrong, the text is read again from its start on one core, for the same error as always.

Every core reads values into memory of its own, and they are moved, not copied, into one array.
<!-- src: BytesJSONAsync/ParallelReading.swift; BytesJSON/JSONParts.swift -->

## 6. Numbers, always the nearest

A number in JSON is decimal; a `Double` is binary. Reading one correctly means finding the `Double` nearest to what was
written, for any number of digits, and most of the work of a fast parser of numbers is avoiding the slow general case.

### 6.1 The last sixteen digits at once

This is how a number is read from the index; the one pass has its own way to the digits (§5.4), and the rest of this section is the same for both.

The node says where a number starts and ends. That is an advantage: the digits' places are known before looking at them, so they can be
aligned to the end, and no loop has to find out how many there are.

For a number of up to 18 digits, or 19 with a fraction, two loads of 16 bytes are taken: one that ends where the number ends, and
one that ends a byte earlier. Digits after the point come from the first, digits before it from the second, which closes the gap that the
point left. Lanes beyond the number are cleared. Both choices are masks from a comparison of each lane's place with the number's
lengths, so numbers of all lengths run the same instructions.

```text
12.034517
last 16 bytes         . . . . . . . 1 2 . 0 3 4 5 1 7
one byte earlier      . . . . . . . . 1 2 . 0 3 4 5 1
fraction from the first, whole part from the second
                      0 0 0 0 0 0 0 0 1 2 0 3 4 5 1 7      = 12034517, and 6 digits of it are the fraction
```

Multiplications then combine neighbors, several at a time: digits into pairs, pairs into fours, fours into eights, and two halves of eight
into sixteen. If a lane holds something above 9, the number has an exponent and goes another way (§6.3).

An integer that fits in `Int64` is done at this point.
<!-- src: Sources/BytesJSON/JSONNumber.swift, Parts; Sources/Bytes/ASCIIDigitRuns.swift, asciiDigits(before:count:) -->

### 6.2 One product with a table

The number is now `digits` × 10ⁿ. A power of ten is 5ⁿ · 2ⁿ, and the power of two only changes the exponent, so what's needed is a product with a
power of five. Those from 5⁻³⁴² to 5³²⁴, the whole range of `Double`, are in a table with their first 128 bits: 667 entries, 10.7 KB.

The digits, shifted to the top of a 64-bit word, are multiplied by the entry's upper half. The product's upper bits are the
result, unless the bits just below those kept are all ones: then something left out could still carry into them, and the lower
half is multiplied as well. Daniel Lemire showed in [2021](https://arxiv.org/abs/2101.11408) that this gives the nearest `Double` for up to
19 digits, and with Noble Mushtak in [2023](https://arxiv.org/abs/2212.06644) that no fallback is needed for the cases first left open. What remains is rounding, with an
exact tie going to the even neighbor, and numbers so small that they have fewer bits.

The reader before this one computed the powers from two smaller tables and divided 128 bits by 64 for negative ones. That division was 28% of the
time on a text of coordinates.
<!-- src: JSONNumber.swift, scaled(_:exponent:); JSONPowersOfFive.swift (1,334 words = 667 × 2 × 8 = 10,672 bytes); plan: "canada spends 28% in a 128-bit division" -->

### 6.3 Exponents and longer numbers

From the index, a number with an exponent, or within 16 bytes of the text's start, has its digits read by the general loop, eight at a time. Up to 19 of them then go the same way.
If they form an integer up to 2⁵³ and the power of ten is between −22 and 22, both are exact as `Double`s and one
multiplication or division rounds once (William Clinger, 1990).

With more than 19 digits, the first 19 are converted, and so are they plus one: the number lies between the two. If both give the same `Double`,
that is the answer.

### 6.4 Every digit

If they don't, the number lies next to the midpoint between two `Double`s, and only all of its digits can tell on which side.
They are compared with the midpoint as large integers of 2,624 bits, on the stack. No midpoint has more than 768
significant digits, so later ones only matter by being nonzero. This is rare, bounded, and allocates nothing.
<!-- src: JSONNumber.swift, order(of:in:to:exponent:), keptDigitCount 770, Whole -->

### 6.5 Other types

`Decodable` types ask for more than `Double`. Two shortcuts would be wrong:

- **An integer by way of a `Double`** changes past 2⁵³. `123456789012345678.0` is a whole number, and as an `Int64` keeps all of its digits.
- **A `Float` by way of a `Double`** can round twice: the nearest `Double` may be exactly halfway between two `Float`s when the number itself
  isn't. That case is recognized and decided by the digits.
<!-- src: JSONView.swift, integer(as:), otherInteger; JSONNumber.swift, float(in:from:to:) -->

### 6.6 Why not the standard library's

The first version handed the hard numbers to `Double(_:)`, and the tests found inputs that it gets wrong in Swift 6.4.4: a
valid number of 429 digits stops the process, some values next to 2⁻¹⁰²¹ come back halved, a tie followed by zeros past
about 768 digits is misrounded, and very long numbers are refused. macOS' `strtod` stops the process on some numbers next to a tie too.
For a parser of other people's bytes, a crash on valid input is a denial of service. All conversions are BytesJSON's own.
<!-- src: JSONNumber.swift doc comment; Benchmarks/RESULTS.md "JSON's numbers, names, and the dead stack" -->

## 7. Writing

Writing is easier than reading: the program knows what comes next. What's left to win is in the details, and most of it is in strings and `Double`s.

### 7.1 A writer that keeps its place

`JSONTextWriter` owns memory that grows by doubling and is kept from one text to the next, so once it has room for the longest text, writing allocates nothing.

Every store needs room, and asking for it is a comparison. Asking once for each byte would be most of the work. So room is asked for by constants: a number needs at most 48 bytes, a short string 18, a name in a tree 24, and a member's
name, value, and comma ask together. Stores are 8 or 16 bytes wide even if fewer count, since that takes one instruction and no branch on the length. The place only moves by as many as count, and the next store covers the rest.

For a tree, that place is in a register the whole time: each function is given it and returns it. An array's comma after the last element becomes its closing bracket, so no element has to ask whether it's the last.

`@JSONRecord` knows more: a member's name with its comma, quotes, and colon is a constant, `,"created_at":`, whose length is known when the program is compiled. It is a store or two.
<!-- src: JSONTextWriter.swift (reserve, _write(literal:)), JSONWriting.swift (valueRoom 56, nameRoom 24) -->

### 7.2 Strings

Only quotes, backslashes, and control characters have to be escaped, and most strings have none. So the string is copied and checked in the same step, 64 bytes at a time, then 16. The last 16 bytes are loaded so that they end where the string does, over some that were copied already, which
saves a loop for the rest. A string of up to 15 bytes is in its `String` value itself: one comparison, one store, two quotes.

If a block has something to escape, a mask says where. All 64 bytes are copied, the escape is written over the first byte that needs one, and the 64 bytes after that one are copied again behind it. That copies far more than necessary, and is faster, because copying just as many bytes as there are
before the next escape would be a branch on a length that can't be guessed. A text of nothing but escapes is written twice as fast this way.
<!-- src: JSONTextWriter.swift, write(utf8:at:), writeEscapes; RESULTS.md "What it comes from" -->

### 7.3 Integers

Eight digits are made in one 64-bit register: split into two halves of four digits, those into quarters of two, and those into single digits, each split a multiplication for all parts at once. Zeros in front are counted and shifted out. Sixteen digits go the same way in a vector.
<!-- src: JSONNumberWriting.swift, eight, sixteen -->

### 7.4 Doubles: the shortest digits

A `Double` is written with as few digits as read back as the same one: `0.1`, not `0.1000000000000000055`. Any decimal number closer to it than half the distance to its neighbors will do, and the shortest of those is wanted.

- **Scale.** The number is multiplied by a power of ten, from the same table of 128-bit powers of five that reading uses (§6.2), so that the distance to the next `Double` is between 1 and 10. It then is a whole number of 16 or 17 digits with a fraction behind it.
- **Choose.** If a multiple of ten is nearer than half that distance, it is the answer, and has zeros at its end that aren't written. If not, the nearest whole number is. Which case it is can't be guessed, so it is computed and not branched to.
- **Doubt.** The product isn't exact. If it's within a few units of one of the limits, a slower function decides with exact ones. It is Raffaello Giulietti's Schubfach (2020), which also takes the numbers with other rules: powers of two, whose neighbors aren't equally far, and very
  small ones.

The digits come out of §7.3's vector. A table lookup puts them around the point, and the count of zeros at the end says where to stop, all without a branch on how many digits there are.

The idea of the one multiplication is żmij's (2025), a recent reading of Schubfach. Before, BytesJSON called the standard library for the digits, which made a `String` for each number.
<!-- src: JSONNumberWriting.swift, store(_: Double), storeExactly, store(_:_:_:); the earlier version: git, JSONWriting.swift -->

### 7.5 Two styles, and a function apart

Text is compact, or indented as cJSON does it, since the network tester writes its reports as iperf3 does.

A function that only escapes strings, `append(jsonEscapingUTF8:)`, lives in Bytes' core module, not in BytesJSON. A download tool that escapes strings for one report would otherwise
link the whole reader, which cost it 0.3 million instructions at every launch.
<!-- src: Bytes/Sources/Bytes/JSONEscaping.swift, first comment; JSONWriting.swift, Style -->

## 8. What Bytes supplies

BytesJSON has no C and no intrinsics of its own. What it needs from the machine comes from the general parts of Bytes, which the
[HTTP parser](../HTTPBytes/WRITEUP.md), checksums, and archive readers share. The first seven rows were added for JSON, in Bytes and not
in BytesJSON, because other parsers can use them:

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

What needs an instruction Swift has no name for has a portable form in plain Swift, for other machines and for builds that don't want the C module with its
one-line wrappers. The bit planes, for example, are then eight masks by comparison.
<!-- src: git diff of Sources/Bytes; UncheckedLoads.swift, ByteScan.swift (firstLane), InterleavedByteBlock.swift, #else branches -->

[Fast Swift for Binary Data §7](OPTIMIZATION.md#7-scanning-and-shuffles-bytelanes-bytematches-groupshuffle-cbytesneon)
describes the scanning types by themselves.

## 9. Getting the compiler to agree

Much of the work was making Swift and LLVM produce the code that the algorithm describes. What came up, with the general lesson in
each:

- **A clever optimizer undid the transposition.** LLVM moved some steps of the bit planes past the permutations that follow them, where they
  had to be done a few bytes at a time. The vectors now pass through an empty `asm` statement first, which generates no instruction
  and which the optimizer can't move work across. Packing comparisons into a mask had needed the same: LLVM had turned 39 instructions into 173.
- **Branches where none were written, and the other way round.** LLVM turns a selection into a branch if it thinks it understands the condition, which is ruinous for one that can't be guessed. The barrier on the condition stops it. §5.2 needs the opposite, a branch that LLVM would remove,
  and the same barrier on the constants keeps it.
- **Inlining stops when a function is large.** `RawSpan`'s own unchecked loads are small functions, and in the scanner's loop 34 of them stayed calls. `UncheckedRawSpan`'s are transparent: a load is a load in any function.
- **Vector code that isn't.** `replacing(with:where:)` and vectors written as array literals compile to one step per lane in Swift 6.4.4. ANDs with a mask, and `Byte16` literals, do the same in one or two instructions.
- **Arrays through generic code.** `Array(unsafeUninitializedCapacity:)` looks like the way to make an array at its exact size. It
  looks up metadata and asks `malloc` for the real size of the block, every time. For small arrays that costs more than the
  allocation. `Array(exactCount:element:)` allocates the way an array literal does.
- **State in locals.** All that carries from block to block, some thirty words, lives in local variables of one function. As stored
  properties they would go through memory in each block. The four loops of §3.10 are one function for the same reason: with a structure or a function for each step they took 5 to 10% longer, or 250 cycles more for each text. A scanner whose address is given to a function that isn't inlined stays in memory too, so a copy is given away instead.
- **One function, three uses.** Validating, indexing a short text, and going past a value are the same source, inlined each time with constants that say what is wanted.
- **A function that loses a caller changes shape.** Once longer texts had their own loops, the old function's body was no longer inlined where the checks below looked for it, and they were looking at an empty shell. They name the function that has the loops now.
- **A large tuple is expensive to compile.** The macro kept a type's members in one. The compiler asks whether a tuple is `Sendable` at every use, and each time asks all of its elements: 300 members took 248 s. In a structure of their own they take 37 s. Up to 48 members the tuple stays, as it makes better
  code: the structure cost 7% of the reading speed.
- **A benchmark can hide the speed.** Handing types to a test harness as `any P.Type` kept generated code from being specialized, and it ran at a half
  to a third of its speed. Types are named where they are decoded now, as a program would.

None of this shows in the source as a mistake, and all of it can come back with the next compiler or the next edit. So the
compiled code is checked: a list of patterns says that a longer text's index classifies its bytes with vector lookups, and that the index calls nothing but the copy of the
last block and the check of escapes; that a long string is read and written by vector loops that call nothing; that making values involves no metadata lookup, no lazy global, and no generic
code; and that writing never allocates or counts a reference.
<!-- src: Bytes/codegen-gates.tsv, the JSON rows; UncheckedLoads.swift; LESSONS "The fastest JSON" (Speed), "Typed JSON and writing it" (What the compiler does; large tuple 248 s → 37 s, 7%) -->

## 10. How it is tested

A grammar made of masks is hard to believe by reading it, and a scanner without bounds checks shouldn't be believed at all, so most of the tests exist to doubt them.

- **A grammar of the tests' own.** A recursive descent checker, written for the tests, too simple to be wrong and using nothing of BytesJSON, says
  whether a text is JSON. The validator, the index, and `JSONReader` must agree with it.
- **Everything short.** All sequences of three tokens out of ten kinds, as they are and inside an array and an object, across a block's edge; all
  strings of three characters from alphabets made for numbers, escapes, both halves of surrogates, and words. In the long run,
  sequences and strings of six.
- **Random texts**, right and nearly right, each somewhere else in its block: 6.4 million in the long run.
- **Other parsers' test texts.** JSONTestSuite's, JSON_checker's, and simdjson's own, more than a thousand, at each of the 64 places in a block and
  the short ones cut at every byte.
- **Ends made to be read past.** For the scanner, texts such as `["\u]` and `[-`, cut at every byte, every byte changed, strings and numbers of every length at every place.
- **Several readers, one answer.** The byte-by-byte reader must give the same values, doubles by their bits, and the same errors.
- **The place of an error, without asking a reader.** The place is the first byte with which the text can't become right any more. So a test cuts a damaged text there and looks for an ending that makes it
  valid, and then cuts it one byte later, where there must be none. For a character that isn't UTF-8 the place is its first byte, and only the first half applies.
- **Numbers at their worst.** The exact midpoint in every one of the 2,098 powers of two that `Double` has, followed by 0, 200,
  and 900 zeros, and with a digit just above and below; every exponent; random numbers against C's `strtod`.
- **Digits written** against the standard library's, which finds the shortest too: 16 million numbers in the long run, random bits, short decimals, and the neighbors of powers of two.
- **Types against JSONDecoder**: values, errors, and the path in each error.
<!-- src: Bytes/Tests/BytesJSONTests: JSONGrammarTests.swift (bulk: 16 seeds × 400,000), JSONDifferentialTests.swift, JSONTextDecoderTests.swift, JSONReadableTests.swift ("dangerous ends", "cut at every place", "every byte changed", "every length at every place"), JSONWritingTests.swift (8 × 2,000,000) -->

Comparing with JSONDecoder also showed where it is wrong or lenient in macOS 27.3. `JSONTextDecoder` differs on purpose: it refuses `[1,]`, which JSONDecoder
accepts; it reads `0e5` as a `Double`, which JSONDecoder refuses; and it doesn't read `1e-400` as the integer 0.
<!-- src: JSONComparison/RESULTS.md, last paragraph; LESSONS "The fastest JSON" -->

**Mistakes the usual texts never showed.** Each of these was in a version that read or wrote all the benchmark's texts correctly:

- 60 and more zeros after a digit make a number that is 0 in 64 bits. Zero has to be tested by the digits, not by the product.
- Swift's `<<` by a negative count shifts to the right. Late in a block that lost backslashes.
- A `String` made from its raw bits has to be valid UTF-8, also when the reader is repairing a text that isn't.
- **The writer wrote past its memory.** Room for the next comma is made with each value, and a closing bracket takes the comma's place. When 128 arrays closed together, one after the other used the same room, and the last byte was outside. All tests had passed. Now every value leaves room for 8 bytes after it, and the tests
  close brackets together at every capacity.

This one was found by a review that wrote its own checker. After the fixes it found no difference in 1.5 million more texts, with Address Sanitizer watching every access.

**The index in several loops (§3.10) brought two more**, both about what comes after the end of a text that is whole:

- **A link followed out of bounds.** Take a whole array with `,[]]]]` after it, which makes the text wrong. The loop for brackets went on through it, and closing brackets without a partner led it through links that nobody had written. A review found it. Our first test for it passed without the fix too, because the
  memory happened to hold harmless values. Now the reader first reads a text whose leftovers do harm.
- **An error that came too late.** Half of a surrogate pair in the root's last string is only known to be wrong one block later, and errors after the root were dropped.

**Time, too, has a worst case.** Two reviews found seven places where the time or memory grew with the square of the
text's length. No test and no benchmark had shown them. Some, before and after:

| | Before | After | JSONDecoder |
|---|--:|--:|--:|
| `[String: Int]` of 80,000 members, one name twice | 11.3 s | 0.047 s | 0.047 s |
| 80,000 elements that fail as one type and decode as another | 2.85 s | 0.084 s | 0.036 s |
| `count` asked before each of 80,000 elements | 3.5 s | 0.003 s | 0.004 s |
| A stream of 40,000 lines, a byte added after each | 0.74 s | 0.003 s | |
<!-- src: JSONComparison/RESULTS.md, both "What the review found"; the seventh: reserveCapacity in long arrays of types, 2 million records 12 s -->

Most came from a shortcut that is right for usual texts, such as looking for a member from the last one found. The remedy is a budget: count the
work the shortcut wastes, and change to a method without a bad case once that exceeds the size of the text. A parser that reads
strangers' bytes needs that, since a text that takes a square of its length is an attack.

## 11. Measurements

One core of an M1 Max, GB of text a second, the fastest of 15 rounds in which all parsers take turns: simdjson 5.5 (5.6 where §11.1 says so), yyjson 0.13, glaze 9.1, sonic-rs
0.5.12, and serde_json 1.0.157, each with its best options for this CPU. All results are compared between parsers, so none is fast by leaving something out unnoticed.
<!-- src: JSONComparison/RESULTS.md, header -->

The last three texts are made for this comparison. `varied` is records whose numbers and strings differ in length, `shuffled` the same with each record's members in an order of its own, and `twitter-shuffled` is `twitter` treated so. The others are what every comparison of JSON parsers uses, and they flatter
all parsers that guess (§5.2): nearly every one reads the shuffled forms more slowly, by 1.3 to 3.5 times.

### 11.1 Text by text

For validating, visiting, and trees, BytesJSON and the fastest of the others:

| Text | KB | Validate | Fastest other |
|---|--:|--:|---|
| `twitter` | 631.5 | **2.74** | 1.87 glaze |
| `citm_catalog` | 1,727.2 | **2.82** | 2.37 sonic-rs |
| `canada` | 2,251.1 | **2.48** | 1.73 glaze |
| `github_events` | 65.1 | **3.63** | 2.06 glaze |
| `apache_builds` | 127.3 | **3.13** | 1.53 glaze |
| `gsoc-2018` | 3,327.8 | **4.50** | 3.61 sonic-rs |
| `instruments` | 220.3 | **3.16** | 1.63 glaze |
| `marine_ik` | 2,983.5 | **2.87** | 1.31 glaze |
| `mesh` | 723.6 | **3.57** | 1.40 glaze |
| `mesh.pretty` | 1,577.4 | **3.50** | 1.86 glaze |
| `numbers` | 150.1 | **3.59** | 1.65 glaze |
| `random` | 510.5 | **2.48** | 1.13 glaze |
| `twitterescaped` | 562.4 | **2.87** | 1.42 serde_json |
| `update-center` | 533.2 | **2.79** | 1.50 sonic-rs |
| `semanticscholar-corpus` | 8,593.4 | **3.14** | 2.18 sonic-rs |
| `demo` | 0.4 | **2.41** | 1.70 glaze |
| `message` | 0.3 | **2.54** | 1.21 glaze |
| `varied` | 1,086.1 | **2.60** | 0.871 sonic-rs |
| `shuffled` | 951.3 | **2.53** | 0.708 sonic-rs |
| `twitter-shuffled` | 3,732.9 | **1.87** | 1.24 sonic-rs |
| Geometric mean |  | **2.91** | 1.46 glaze |

| Text | KB | Visit | Fastest other | `JSONValue` | Fastest other |
|---|--:|--:|---|--:|---|
| `twitter` | 631.5 | **2.91** | 2.73 yyjson | **0.961** | 0.684 glaze |
| `citm_catalog` | 1,727.2 | **4.17** | 3.20 On-Demand | **1.36** | 0.934 glaze |
| `canada` | 2,251.1 | **1.64** | 1.22 yyjson | **0.589** | 0.426 glaze |
| `github_events` | 65.1 | **3.65** | 3.19 simdjson | 0.805 | **0.810** glaze |
| `apache_builds` | 127.3 | **3.20** | 2.96 simdjson | 0.698 | **0.767** glaze |
| `gsoc-2018` | 3,327.8 | **5.15** | 3.81 simdjson | 1.53 | **1.65** glaze |
| `instruments` | 220.3 | **2.43** | 2.32 On-Demand | **0.988** | 0.587 glaze |
| `marine_ik` | 2,983.5 | **1.34** | 1.05 yyjson | **0.634** | 0.396 glaze |
| `mesh` | 723.6 | **1.17** | 0.955 On-Demand | **0.772** | 0.490 glaze |
| `mesh.pretty` | 1,577.4 | **2.00** | 1.51 On-Demand | **1.37** | 0.826 glaze |
| `numbers` | 150.1 | **1.31** | 1.17 yyjson | **1.16** | 0.761 glaze |
| `random` | 510.5 | **1.84** | 1.60 On-Demand | **0.483** | 0.421 glaze |
| `twitterescaped` | 562.4 | 2.09 | **2.14** yyjson | **0.679** | 0.548 glaze |
| `update-center` | 533.2 | **2.33** | 1.94 simdjson | **0.591** | 0.487 glaze |
| `semanticscholar-corpus` | 8,593.4 | **3.31** | 2.13 simdjson | **0.830** | 0.703 glaze |
| `demo` | 0.4 | 1.96 | **2.20** yyjson | **0.700** | 0.675 glaze |
| `message` | 0.3 | 1.60 | **1.63** yyjson | **0.585** | 0.401 glaze |
| `varied` | 1,086.1 | **1.06** | 0.991 yyjson | **0.447** | 0.317 glaze |
| `shuffled` | 951.3 | **0.685** | 0.627 yyjson | **0.353** | 0.246 glaze |
| `twitter-shuffled` | 3,732.9 | 1.21 | **1.23** yyjson | **0.574** | 0.353 glaze |
| Geometric mean |  | **1.99** | 1.65 yyjson | **0.749** | 0.567 glaze |
<!-- src: JSONComparison/RESULTS.md "2026-12-26", tables validate, walk (column visitor), value; simdjson's first stage alone left out -->

Finding was measured again when the index got its short loops (§3.10). The old and the new program ran in turn, four rounds each, with simdjson 5.6. The machine was busier than for the tables above, so these figures compare with each other only:

| Text | Find, one loop | Now | simdjson 5.6 | yyjson |
|---|--:|--:|--:|--:|
| `twitter` | 2.07 | 2.29 | 2.87 | **3.11** |
| `citm_catalog` | 2.15 | 2.61 | **3.54** | 3.44 |
| `canada` | 1.83 | **1.92** | 1.15 | 1.42 |
| `github_events` | 2.53 | 3.50 | **3.76** | 3.30 |
| `apache_builds` | 2.04 | 3.01 | **3.52** | 2.19 |
| `gsoc-2018` | 3.58 | 3.69 | **3.83** | 3.32 |
| `instruments` | 2.08 | 2.54 | 2.55 | **2.65** |
| `marine_ik` | 1.78 | **1.94** | 1.26 | 1.38 |
| `mesh` | 2.01 | **2.32** | 1.18 | 1.22 |
| `mesh.pretty` | 2.29 | **2.68** | 1.78 | 1.58 |
| `numbers` | 2.11 | **2.49** | 1.43 | 1.37 |
| `random` | 1.70 | **2.13** | 1.92 | 1.54 |
| `twitterescaped` | 2.15 | 2.26 | 2.08 | **2.37** |
| `update-center` | 1.92 | **2.63** | 2.08 | 2.03 |
| `semanticscholar-corpus` | 2.35 | **2.85** | 2.45 | 2.28 |
| `demo` | 1.75 | 1.94 | 2.40 | **2.53** |
| `message` | 1.66 | 1.75 | 1.59 | **1.93** |
| `varied` | **1.67** | 1.53 | 0.975 | 1.06 |
| `shuffled` | **1.61** | 1.50 | 0.753 | 0.746 |
| `twitter-shuffled` | 1.45 | **1.56** | 1.25 | 1.40 |
| Geometric mean | 2.00 | **2.29** | 1.91 | 1.89 |
<!-- src: JSONComparison/RESULTS.md, "2026-12-28: values found in passes over 1 KB" -->

- **Validate** checks UTF-8 and the whole grammar. simdjson has no such job; its first stage alone, which finds tokens and doesn't check
  what they say, runs at 5.15. sonic-rs and serde_json validate by reading a value and ignoring it, which isn't the whole grammar: of 1,430 damaged texts they judge 47 and 18 otherwise than the grammar does.
- **Find** checks everything and keeps where each value is, in memory used again. simdjson and yyjson convert numbers and strings
  while they do it, BytesJSON doesn't. So it leads on texts full of numbers (`canada`, `mesh`) and on varied records. On nine texts, mostly strings and short tokens, one of the two is still ahead, by up to 1.36 times on
  `twitter` and `citm_catalog`. It was twelve with one loop. What's left there is the grammar and the brackets, which the others check while they read the values.
- **Visit** is every name, string, and number, once. "On-Demand" is simdjson's lazy interface, which checks only what it goes past. yyjson is ahead on `twitterescaped`, the two smallest texts, and barely `twitter-shuffled`.
- **`JSONValue`** is compared with the trees of glaze, serde_json (0.392), and Foundation's JSONSerialization (0.136).

With new memory for each text instead of a reader that keeps its own, BytesJSON finds values at 2.23 GB/s, yyjson at 1.80, and simdjson at 1.74 (the same later run).
<!-- src: the same, "document moves with it" -->

**simdjson 5.6** is in the table for finding only, the others were made with 5.5. It reads numbers 5 to 15% faster, and texts of strings and names as fast as before. Both versions were timed in turn on the same M1 Max, in a run of their own, so these figures
compare with each other and not with the tables above. For visiting, these are the texts that moved:

| Text | On-Demand 5.5 | 5.6 | BytesJSON |
|---|--:|--:|--:|
| `numbers` | 1.13 | 1.27 | **1.29** |
| `varied` | 0.750 | 0.862 | **1.05** |
| `marine_ik` | 0.976 | 1.03 | **1.33** |
| `mesh` | 0.938 | 1.00 | **1.15** |
| `shuffled` | 0.607 | 0.636 | **0.669** |

BytesJSON is still ahead of simdjson on all five, but it's closer: on `numbers` its lead over On-Demand went from 14% to 2%. JSON Lines wasn't measured again, since most of simdjson's time there is its first stage, which didn't change.
<!-- src: JSONComparison/RESULTS.md, "2026-12-28: simdjson 5.6 for 5.5", column walk (JSONVisitor) -->

### 11.2 Types

The same types for each library, each by its own means; all results are compared with JSONDecoder's. The two shuffled texts are `twitter` and `citm_catalog` with their members in another order in each object.

| | `twitter` | `citm_catalog` | `canada` | `twitter-shuffled` | `citm_catalog-shuffled` | Geometric mean |
|---|--:|--:|--:|--:|--:|--:|
| BytesJSON, `@JSONRecord` | 2.11 | **3.30** | 0.658 | 1.19 | 0.940 | **1.39** |
| BytesJSON, swift-serialization's macros | 1.51 | 1.20 | 0.423 | 1.04 | 0.425 | 0.805 |
| BytesJSON, `Decodable` | 1.13 | 0.325 | 0.277 | 0.631 | 0.101 | 0.365 |
| glaze (C++) | **2.29** | 2.51 | 0.600 | **1.24** | 0.988 | 1.33 |
| glaze, checking UTF-8 | 1.81 | 2.53 | 0.606 | 0.998 | **1.00** | 1.23 |
| sonic-rs (Rust) | 1.47 | 1.53 | 0.607 | 1.00 | 0.596 | 0.960 |
| direct-json (Swift) | 1.25 | 2.14 | 0.268 | 0.838 | 0.770 | 0.857 |
| serde_json (Rust) | 1.20 | 1.22 | **0.663** | 0.814 | 0.520 | 0.838 |
| swift-serialization, its own parser | 0.763 | 0.661 | 0.236 | 0.532 | 0.223 | 0.427 |
| JSONDecoder | 0.307 | 0.141 | 0.059 | 0.225 | 0.041 | 0.119 |
<!-- src: JSONComparison/RESULTS.md, "Swift types", typed -->

glaze is ahead on `twitter` and on both shuffled texts. By default it accepts text that isn't UTF-8, so the row below it is the same work as the others do. serde_json is level on `canada`.

Among Swift's libraries the nearest is direct-json: `@JSONRecord` is 1.7 times as fast on `twitter`, 1.5 on `citm_catalog`, 2.5 on `canada`, and 1.4 and 1.2 on the shuffled ones.

### 11.3 Writing

| Text | KB | BytesJSON | yyjson | sonic-rs | glaze | serde_json | JSONSerialization |
|---|--:|--:|--:|--:|--:|--:|--:|
| `twitter` | 466.9 | **6.12** | 4.37 | 2.46 | 2.06 | 1.39 | 0.202 |
| `citm_catalog` | 500.3 | 3.02 | **3.04** | 1.31 | 0.754 | 1.03 | 0.114 |
| `canada` | 2,090.2 | **1.54** | 1.22 | 0.910 | 1.27 | 0.909 | 0.047 |
| `github_events` | 53.3 | **7.62** | 6.04 | 2.97 | 2.71 | 1.41 | 0.274 |
| `apache_builds` | 94.7 | **5.55** | 4.54 | 2.26 | 2.03 | 1.18 | 0.233 |
| `gsoc-2018` | 3,070 | **8.88** | 4.27 | 6.27 | 5.31 | 1.91 | 0.374 |
| `instruments` | 108.3 | **3.59** | 3.57 | 1.26 | 0.976 | 0.977 | 0.113 |
| `marine_ik` | 1,828.1 | **1.00** | 0.942 | 0.438 | 0.482 | 0.431 | 0.033 |
| `mesh` | 642.7 | **1.39** | 1.38 | 0.565 | 0.750 | 0.588 | 0.044 |
| `mesh.pretty` | 642.7 | **1.39** | 1.38 | 0.569 | 0.750 | 0.591 | 0.031 |
| `numbers` | 150.1 | **1.49** | 1.19 | 0.703 | 1.30 | 0.706 | 0.041 |
| `random` | 461.5 | **4.69** | 3.27 | 1.66 | 1.15 | 1.01 | 0.137 |
| `twitterescaped` | 466.9 | **6.16** | 3.27 | 2.46 | 2.07 | 1.43 | 0.200 |
| `update-center` | 533 | **5.36** | 3.20 | 2.30 | 1.73 | 1.15 | 0.237 |
| `semanticscholar-corpus` | 8,588.4 | **5.76** | 4.88 | 3.35 | 2.36 | 1.37 | 0.257 |
| `demo` | 0.2 | **1.39** | 1.35 | 0.845 | 0.632 | 0.673 | 0.086 |
| `message` | 0.3 | 1.54 | **1.67** | 0.914 | 0.758 | 0.742 | 0.079 |
| `varied` | 1,084.5 | **2.01** | 1.32 | 0.728 | 0.932 | 0.620 | 0.088 |
| `shuffled` | 949.9 | **1.50** | 0.974 | 0.635 | 0.812 | 0.605 | 0.087 |
| `twitter-shuffled` | 3,732.9 | **2.77** | 1.92 | 1.56 | 1.37 | 1.26 | 0.199 |
| Geometric mean |  | **2.90** | 2.27 | 1.32 | 1.26 | 0.929 | 0.112 |
<!-- src: JSONComparison/RESULTS.md, "Writing" -->

Here every writer gets the same values, and all speeds are by one count, the text's bytes without blanks. The more of a text is strings, the faster it is: `gsoc-2018` is long paragraphs, copied 64 bytes at a time. `marine_ik` is numbers, and nearly all of its time goes into digits.

Types, written by the same libraries as in §11.2:

| | `twitter` | `citm_catalog` | `canada` | `twitter-shuffled` | `citm_catalog-shuffled` | Geometric mean |
|---|--:|--:|--:|--:|--:|--:|
| BytesJSON, `@JSONRecord` | **7.92** | **3.14** | 1.67 | **8.41** | **3.26** | **4.09** |
| glaze | 4.46 | 2.15 | **1.76** | 4.99 | 2.24 | 2.85 |
| sonic-rs | 3.72 | 1.50 | 1.05 | 3.88 | 1.56 | 2.04 |
| direct-json | 2.48 | 1.90 | 0.641 | 2.62 | 2.04 | 1.74 |
| serde_json | 1.64 | 1.38 | 1.06 | 1.74 | 1.41 | 1.43 |
| swift-serialization | 0.866 | 0.617 | 0.249 | 0.916 | 0.618 | 0.596 |
| JSONEncoder | 0.153 | 0.035 | 0.109 | 0.159 | 0.036 | 0.080 |
<!-- src: JSONComparison/RESULTS.md, "Swift types", write -->

glaze writes `canada` faster, which is all coordinates of 15 to 17 digits. No branch goes wrong there. BytesJSON just executes more instructions.

### 11.4 Lines, and all cores

| | In memory | Pieces of 64 KB | simdjson | All ten cores |
|---|--:|--:|--:|--:|
| Messages of 300 bytes, 604 KB | 2.29 | 1.61 | 1.78 | **4.88** |
| Statuses, 1.9 MB | 2.59 | 1.93 | 2.56 | **8.62** |
| 50 MB | 2.59 | 1.96 | 2.56 | **18.19** |
<!-- src: JSONComparison/RESULTS.md, "Lines and cores" -->

These were measured with the index in one loop. An early form of the short loops (§3.10) took lines from pieces from 1.66 to 1.93 GB/s on one core, in a run of its own.

simdjson uses a second thread in all three. On all cores the first two texts gain less, probably because they are too short to give every core enough to do. As `@JSONRecord` types, 50 MB of statuses are read at 1.74 GB/s from lines and 1.99 from one array, and by all cores at 8.15 and 7.62. That is 4.7 and 3.8 times as fast, less than for lines that are only checked. We haven't looked into why; every record then allocates its strings and arrays, which is the likely reason.
<!-- src: the same, "typed, 50 MB". The reason given for the smaller gain is an inference -->

## 12. Limits and open ends

- **One pass lives by guessing.** On records whose lengths and order can't be guessed its lead over the index is gone (§5.2), though the other parsers lose as much or more.
- **Short tokens.** Finding values in texts like `citm_catalog` is slower than simdjson's and yyjson's way, by up to 1.36 times.
- **The short loops (§3.10) need table lookups** in one instruction. The portable builds keep the one loop.
- **Large types take long to compile.** A `@JSONRecord` of 80 members takes 8 s, one of 300 takes 37.
- **Texts below 2 GiB**, for the index: offsets are 31 bits. `validate` takes any size, and a stream any length of values below that.
- **The index reserves room for the worst text**, a value every other byte: 4 bytes for each byte of text. What isn't written is never touched, but
  it is address space, and a `JSONReader` keeps it until it is told to let go.
- **A large document as `JSONValue` takes many times its size in memory**, since each value is a value of its own. It is
  meant for messages and reports.
- **`Decodable` pays for its protocol**: 0.365 GB/s against 1.39 for `@JSONRecord`. An array whose elements fail as one type and are tried as another costs a coding path each time, and takes 2.3
  times as long as with JSONDecoder.
- **Nothing writes `Encodable` types**, and a `Float` with a fraction still goes through a `String` when written.
- **One machine.** No M3 Ultra run of this reader yet, nor one on x86.
<!-- src: JSONIndex.swift, capacity(…), maximumByteCount; JSONComparison/RESULTS.md: 0.084 s against 0.036 s, "What the review found"; JSONNumberWriting.swift, Float -->

## 13. Further reading

- Geoff Langdale and Daniel Lemire, [Parsing Gigabytes of JSON per Second](https://arxiv.org/abs/1902.08318), 2019: masks for quotes, escapes, and
  strings, and the two stages.
- Robert D. Cameron and others, on Parabix and parallel bit streams: bytes as bit planes, and runs followed by an addition.
- John Keiser and Daniel Lemire, [Validating UTF-8 In Less Than One Instruction Per
  Byte](https://arxiv.org/abs/2010.03090), 2021.
- Daniel Lemire, [Number Parsing at a Gigabyte per Second](https://arxiv.org/abs/2101.11408), 2021, and Noble Mushtak and Daniel Lemire,
  [Fast Number Parsing Without Fallback](https://arxiv.org/abs/2212.06644), 2023: one 128-bit product.
- William D. Clinger, How to Read Floating Point Numbers Accurately, 1990.
- Raffaello Giulietti, The Schubfach way to render doubles, 2020: the shortest digits.
- [RFC 8259](https://www.rfc-editor.org/rfc/rfc8259): JSON.
- [HTTPBytes](../HTTPBytes/WRITEUP.md): masks applied to HTTP/1 heads.
- [Networking](NETWORKING.md): where the messages come from.
