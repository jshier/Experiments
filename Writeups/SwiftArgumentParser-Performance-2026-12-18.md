# swift-argument-parser: a first look at its performance, 2026-12-18

The fork at `~/Code/swift-argument-parser` (jshier/swift-argument-parser, `main` at 56a2bc5, 2026-11-30). Why look:
`unwrap` spends about 9 M instructions (about 1 ms) in argument-parser on every launch, against about 2 M for listing
a one-file zip (`Unwrap/RESULTS.md`, 2026-12-18). M3 Ultra (24P+8E), macOS 27.3, Xcode 27.3's toolchain, release
builds.

## Benchmarks

There are none: not in the fork, not upstream. Upstream's only performance work is from 2020 and was about long
argument lists: #234 (constant-time lookups while parsing) and #235 (flattened `ArgumentSet` storage). No issue
reports slow parsing. #523 ("init of AsyncParsableCommand is called multiple times") is a symptom of the main finding
below.

The harness for this look is a scratch package, `~/Scratch/sap-bench.noindex` (`swift build -c release`, then
`.build/release/sapbench bench 2000`). It has three commands:
- `Wide`: `unwrap`'s own command, copied with its 30 options, flags, help text and enums, and literal defaults.
- `Tiny`: two options.
- `Root`: 12 subcommands with 10 options each.

It reports the first call and the mean of N warm calls, in instructions (the process's own counters,
`proc_pid_rusage`) and time. Separate launches give the cost per process (`time -l`). Both are printed together
below.

## What it costs

| Case | First call | Warm call | One launch, above an empty one |
|---|---:|---:|---:|
| `Tiny.parse` | 4.9 M | 0.75 M (46 µs) | 4.9 M |
| `Wide.parse` (8 arguments) | 5.5 M | 4.56 M (266 µs) | 9.7 M |
| `Wide.parse` (1 argument) | 4.4 M | 4.42 M (256 µs) | |
| `Root.parseAsRoot`, one subcommand | 6.1 M | 4.77 M (282 µs) | 11.2 M |
| `Wide.helpMessage()` | 7.5 M | 7.0 M (357 µs) | 11.7 M |
| `Wide.usageString()` | 4.1 M | 4.0 M (237 µs) | |
| A parse error (unknown option) | 8.6 M | 8.56 M (500 µs) | |

Two things stand out:
- **The arguments hardly matter.** One argument costs what eight do, so the cost is in describing the command
  (reflection, definitions, names), on every parse.
- **Most of a launch is first-time cost.** About 4–5 M instructions go to the Swift runtime's first conformance
  lookups and generic metadata, malloc's setup, Unicode tables, and dyld. Little of that is the library's own work.

## Where a warm parse goes (`Wide`, `Tools/profile --top-functions`, 3,000 parses)

1. **The argument set is built twice per command (78%).** `CommandParser.parseCurrent` makes a `LenientParser`,
   whose `init` builds `ArgumentSet(command)`. It then reads `includesAllUnrecognizedArgument`, a computed static
   property that builds the same set again to test one condition. Each build calls `type.init()` and reflects the
   new instance with `Mirror`. The same pattern recurs:
   - `includesPassthroughArguments` and `defaultIncludesPassthroughArguments`, for subcommands while matching
     (`ArgumentSet.swift:663`);
   - the help, usage and error paths, which build their own sets.
2. **Each build reflects and allocates.**
   - About 20% of a build is `Mirror` demangling each field's type: `swift_reflectionMirror_subscript` →
     `getFieldAt` → `swift_getTypeByMangledName`, run again on every reflection.
   - 11% is each `@Option`'s closure building its `ArgumentDefinition`.
   - Long names come from `convertedToSnakeCase` (15% before the change below), which walks `Character`s with
     `isUppercase` and `lowercased()`. That means a Unicode property lookup per character (`_swift_stdlib_getBinaryProperties`, 8% on its
     own) for names that are always ASCII.
   - Help-only data is computed eagerly:
     - `allValueStrings` maps every enum case through `String(describing:)` or `rawValue` (8%);
     - default-value descriptions;
     - completion lists.
3. **A completion-script check runs on every parse (10%).** `checkForCompletionScriptRequest` builds two more
   `CommandParser`s (`GenerateCompletions`, `AutodetectedGenerateCompletions`), each with its tree and a reflected
   argument set, and runs them on the arguments, just to find `--generate-completion-script`.
4. **Values reach the command through Codable (8% before, 17.5% of what's left after).** `ArgumentDecoder` hands
   out `KeyedDecodingContainer`s: an existential box, a generic `decode` per property, and a key turned into an
   `InputKey` per lookup.
5. **Temporaries**: releasing arrays, strings and closures is 9–13% throughout (`_swift_release_dealloc`,
   `swift_arrayDestroy`).

## A prototype of the three cheapest fixes

`~/Scratch/sap-proto.noindex/prototype.patch` (34 lines, in a copy; the fork is untouched):
- **One set per command**: `parseCurrent` builds the `ArgumentSet` once, gives it to `LenientParser`, and tests
  the all-unrecognized condition on it.
- **ASCII snake case**: `convertedToSnakeCase` walks bytes when the name is ASCII, with the same rules, and falls
  back to the `Character` walk otherwise.
- **The completion check only when it can match**: it runs when an argument starts with
  `--generate-completion-script`.

The fork's suite passes (268 tests).

| Case | Before | Prototype | Change |
|---|---:|---:|---:|
| `Wide.parse`, warm | 4.56 M, 271 µs | 2.19 M, 128 µs | −52% |
| `Wide.parse`, one argument | 4.42 M | 2.07 M | −53% |
| `Tiny.parse`, warm | 0.75 M | 0.26 M | −66% |
| `Root.parseAsRoot`, warm | 4.77 M | 3.52 M | −26% |
| A parse error | 8.56 M | 5.71 M | −33% |
| `Wide.helpMessage()` | 7.0 M | 6.5 M | −7% |
| One launch with a `Wide` parse | +9.7 M | +7.1 M | −2.7 M (−27%) |

For `unwrap` that's about 0.25 ms of its 5.5 ms launch.

## What else could follow, roughly by payoff

1. **Reflect once per parse, everywhere.** Pass the argument set down instead of rebuilding it:
   - the passthrough checks while matching subcommands, which are most of what `Root` still costs;
   - help, usage, and error messages, which build several.

   A cache keyed by the command's type would also help repeated parses (tests, REPLs). The catch: defaults come
   from `type.init()`, and a default that changes between calls (a date, an environment value) would be captured
   once. So a per-parse cache is the safe one.
2. **Compute help data only for help.** Store `allValueStrings`, default-value descriptions, and completion kinds
   as closures or compute them when help is generated, not in every `ArgumentDefinition`. About 8–10% of a
   parse.
3. **A cheaper decoder.** A concrete container type instead of `KeyedDecodingContainer`'s box, and `InputKey`
   lookups that don't rebuild strings. Up to about 17% of what's left. Replacing Codable entirely (property
   wrappers reading `ParsedValues` directly) is a larger API change.
4. **Less reflection.** About 20% of a build is the runtime demangling field types for `Mirror`. Only fewer
   reflections help with that (item 1), or none: a macro generating each command's definitions at compile time
   would remove `Mirror`, `type.init()`, and most of the first-time cost. It's also the largest change and a
   source-compatibility question.
5. **First-time cost.** Every distinct `as?` cast and generic property-wrapper type costs a conformance lookup or a
   metadata instantiation the first time, which is most of `Tiny`'s 4.9 M at launch. Fewer dynamic casts in
   `ArgumentSet.init` (`child.value as? ArgumentSetProvider` per property) and in the decoder would trim it;
   measure each change at launch, not warm.
6. **`configuration` as a computed property.** Many tools write `static var configuration: CommandConfiguration
   { … }`, which rebuilds its strings on every read, and the parser reads it several times per command (`Tree`,
   aliases, subcommands). That isn't measured here (`unwrap` uses `static let`, at 42 instructions a read). Caching
   the tree's configuration per type would make the two forms equal.

Housekeeping: the library builds with two deprecation warnings of its own (`ParsableArguments.swift:76`
`_errorLabel`, `DumpHelpGenerator.swift:208` `customDeprecated`), plus two in `ArgumentParserTestHelpers`.

## To measure the next steps

Package-benchmark benchmarks in the fork would track this: the three commands above, parse warm and cold, help, and
an error, with instruction counts and malloc thresholds. A launch-level check (`time -l` around a tool that parses
once) belongs beside them, since first-time cost dominates real use.
