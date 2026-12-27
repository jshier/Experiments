# JSON, second round: one pass, types, writing, and threads (plan, 2026-12-25)

Follows `JSON-Plan-2026-12-25.md`, whose index (`JSONIndexer`) stays. Goal: first in every job of `JSONComparison`, types included, and writing measured and first too. M1 Max,
8P+2E, macOS 27.3.1, Swift 6.4.4. GB/s, geometric mean of 17 texts unless said otherwise.

## What the prototype showed

One loop over the text, no index, its state in registers (`Scan` in the clone, ~250 lines):

| Job | Index (now) | One loop | Best other |
|---|--:|--:|--:|
| walk (all names, strings, numbers read) | 1.28 | **2.25** | On-Demand, yyjson 1.76 |
| find (nodes) | 2.15 | **2.37** | simdjson 2.15 |
| validate | **2.99** | 2.37 | glaze 1.56 |

Three things made the difference, each measured:

1. **Speculating on lengths.** A parser's next position depends on the length of what it's reading, so a chain of dependent loads runs through the whole text. A `switch` over the length
   with a constant in each case (behind `optimizerBarrier`, or LLVM folds it back into an addition) makes it a branch, and what follows starts at once. canada: 0.54 → 1.68. The
   index's masks avoid branches; on this core a predicted branch is cheaper than a dependency.
2. **`@inline(always)`**, not `@inline(__always)`: the SIL inliner had declined `number` and `name` (twitter 2.3 → 3.1).
3. Escapes checked and counted where they are, instead of by a second pass.

So the masks stay for `validate`, and everything that converts what it reads goes through the loop.

## A. The scanner (`JSONScanner`, BytesJSON)

`~Escapable`, over a `RawSpan` that has been checked: UTF-8 as a whole, and the last byte that isn't a blank is a closing bracket. (A text that's a scalar is read by the slow path, as an
array of one element in a buffer of its own.)

Position by value: every primitive takes an offset and returns the next. **The bounds rule:** no value but an array or object contains the last byte, so what goes a byte at a time stops at
it, and `position < count` is only checked after a closing bracket has been consumed. Loads of more than a byte check `position + n <= count` first and go to an out-of-line path that
reads bytes. An unterminated string ends at the last byte, which isn't a quote, so it's refused.

Primitives: `afterBlanks`, `stringEnd`, `escapes`, `number`/`integer`, `word`, `name`, `skip` (a value of any kind, checked). Public only as far as generated code needs them.

Tests: every existing refusal and acceptance test and bulk differential of the index against the scanner; each text cut at every offset, in a buffer that ends at an unmapped page
(`mmap` + `PROT_NONE` after it), so one byte too many crashes.

## B. Types: `@JSONRecord`

A macro of our own (`BytesJSONMacros`, plugin shared with `BytesMacros`; nothing from swift-serialization or direct-json), named as `@BinaryRecord` is:

```swift
@JSONRecord
struct Status: Equatable {
    var id: Int
    @Name("created_at") var createdAt: String
    var inReplyTo: Int?                        // missing or null: nil
    var tags: [String] = []                    // missing: the default
    var user: User
}
@JSONRecord enum Kind: String { case user, page }     // raw values

let status = try Status(json: bytes)
let bytes = status.json()
```

Options: `names: .snakeCase` (converted at expansion), `unknownMembers: .ignored | .refused`. Conformances `JSONReadable` and `JSONWritable`, which can be written by hand, and are there for
`Bool`, integers, `Double`, `Float`, `String`, `Optional`, `Array`, `Dictionary<String, _>`, `JSONValue`, and (`BytesJSONFoundation`) `Date`, `Data`, `URL`, `Decimal`.

```swift
protocol JSONReadable { static func read(_ scanner: borrowing JSONScanner, at position: inout Int) -> Self? }
```

The requirement returns `nil` instead of throwing (a `throws(E)` requirement isn't devirtualized: AGENTS.md). Failure is rare and cold: the scanner is asked for the reason afterwards. The
text is checked by `JSONScalarReader`, which has the grammar's errors and offsets; if it's right, what's wrong is a type, and the path is found from the offset where reading stopped.

Generated code: a local for each member, a mask of those found, one loop over the names. A name is told by a `switch` over its length and comparisons of its first and last 8 bytes as
words, made at expansion. The branches are foreseen as long as objects of a type have the same order, which they nearly always do. Unknown members are skipped *with* checking: what's
accepted is JSON, whatever the type. (glaze and sonic-rs don't check what they skip; measured both ways to know the cost, reported as checked.)

The first of two members with one name counts, as in `JSONTextDecoder`.

Arrays: trivial elements into a buffer on the stack and copied into an array of the exact size once; others by `append` after a capacity that's the last such array's count.

## C. `JSONValue`, streams, `find`

- `JSONValue(parsing:)`: one pass onto a stack of values, each array and object moved out in its exact size. Kept only if faster than the index's 0.70.
- `JSONReader.read` (`find`): nodes from the one loop. The nodes' form doesn't change, so `JSONView`, notes, and Codable stay as they are.
- `JSONStream`: a line of `JSONLines` read by the loop.

## D. Writing

`JSONWriter`: `~Copyable`, owns one growing buffer that it keeps between texts: a second text of the same size allocates nothing. `JSONWritable.write(to: inout JSONWriter)`.

- Room is asked for once for all of an object's fixed parts (names and punctuation, the most digits of each number), then stores without checks, 8 and 16 bytes at a time, past the end by up
  to 15 bytes that the room includes.
- Names: `,"name":` are literals made at expansion, stored as words.
- Strings: 16 bytes loaded, compared, stored; what has to be escaped is found by the first lane, from a table. Lengths speculated on, as in reading.
- Integers: 8 digits by multiplication in one word, or 16 in one vector.
- Doubles: shortest digits that read back the same (Schubfach, Giulietti 2020, with the powers of five that reading has already), and digits as for integers. Formatted as now
  (`Double.description`'s layout, whole numbers without `.0`), so output doesn't change. Test: 1e9 random bit patterns in bulk against `description`, all powers of 2 and 10, and their neighbours.

`JSONValue.text()` and `[UInt8].append(_:)` go through it.

Comparison: jobs `write-value` and `write-typed` against yyjson, glaze, simdjson's builder, sonic-rs, serde_json, JSONEncoder, JSONSerialization, swift-serialization, direct-json. The
output of each is read back and compared.

## E. Threads

Reported apart from the single-core rows, with the number of threads.

- **JSON Lines** (`JSONLines.forEach…(workers:)`): blocks cut at line feeds, which a JSON text can't contain inside a string, so any line feed is a boundary. Results in order through BytesAsync's
  machinery if its dependency suits; else a plain `concurrentPerform`-like claim loop.
- **One large array of a type**: its elements' boundaries found by a mask pass over quotes and brackets alone (simdjson's tokens: 5 GB/s, ours probably 6 and more on one core), then
  elements read in parallel into their places. Worth it above ~1 MB. The boundary pass's own answer isn't trusted: each part has to end exactly where the next begins, or the text is read again on one thread, for its error.

Workers from `SystemResources`-like facts (performance cores, size of text), not a constant.

## F. Benchmarks and gates

`JSONBenchmarks`: walk, typed read, typed write, value write, lines: throughput, and mallocs as gates: 0 for walk, find, all writing into a kept writer; the exact number of strings and
arrays for typed. `codegen-gates.tsv`: no calls to outlined primitives or `swift_retain` in the generated reader's loop; writer's string loop `vector128`.

## Order

A → B by hand for the three texts, measured → macro → D → C → E → F, docs. Merge into the tree after B and after each later part.

## After the review

Reviewed the same evening; every finding below was confirmed or derived there, and changes the parts above.

- **`find` stays with the index.** The corpus's texts repeat, and the harness repeats them more: branches are learned. On 3,000 records of varied lengths the loop finds at 1.18 GB/s and
  the index at 1.88 (walk: loop 1.18, yyjson 1.07, index 0.96). A varied text from a fixed seed joins every job, and each primitive's speculation is kept only if it isn't worse there by more
  than it's better elsewhere.
- **The position belongs to the scanner.** A position as a plain `Int` in a public protocol lets safe code read anywhere. The requirement is
  `static func read(from scanner: inout JSONScanner) -> Self?`: the scanner has the position and the depth that's left, all of its public methods check, and generated code works on a local
  copy of it, in registers. Whoever loads next checks that something's left; nothing relies on what the value before ended with.
- **Bounds, per primitive:** a string's end is looked for before the last byte only, and reaching it is a refusal; every load of several bytes has a check of its own at its own place.
- **Depth:** counted in the scanner by every array and object; past `maximumDepth`, `.limitExceeded`. `skip` has more words for its levels, as the index.
- **Errors:** the first reason is kept in the scanner where it's found (kind, offset, expected type), and each level adds its name or index on the way out, so nothing is read twice. For
  what isn't JSON, `JSONScalarReader` says which error it is, once, at the root.
- **Names** are compared as bytes (RFC 8259 8.3), all of them; one with escapes is unescaped first, out of line. Two members with one name are an error at expansion.
- **Missing** is a requirement with a default (`none`; `.some(nil)` for `Optional`), so a type alias of an optional works. `null` is only right for an `Optional`. When writing, `nil` is left out,
  or written as `null` if the member has a default that isn't `nil`.
- **Numbers** are `JSONTextDecoder`'s: integers from `1.0` and `1e3` but not `1.5`, no infinity from `1e999`, `Float` rounded once. The second of two members is skipped, not converted.
- **A scalar root:** one value, then the added bracket at the added place.
- **Writing:** short strings loaded without passing their end; six bytes of room for each of a string's; room asked for again after every member of unknown size; `releaseMemory()`; numbers that
  aren't finite are `null`, as now, and said so in the documentation. The powers of five are raised by one at run time where they were cut (Schubfach's proof wants them rounded up); the test's
  numbers are short decimals, whole numbers around 2^53 to 2^64, and `-0.0` as well as random bits, against the present writer.
- **Threads:** counts are checked while storing, `Element: Sendable`, no empty part, results before the first bad line are given and none after.
- **Fairness:** the parsers' sums are compared; `walk` says that escapes are counted, not replaced; types held back while tuning; all writers' speeds by one byte count; where it loses is listed.
