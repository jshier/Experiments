# Tools

The full reference for the analysis tools in this directory, the toolchains, the two LLVMs, and the macOS and
Homebrew tools they build on (moved out of AGENTS.md on 2026-11-25; AGENTS.md has the summary and the workflow).
Every tool also prints its usage with `--help`. The last sections, Tests and Benchmarks, are the full rules for running
them, with the numbers behind each.

All tools share conventions (`Tools/lib/common.sh`): `--help` prints usage; results on stdout,
tab-separated where tabular (pipe to `column -t -s $'\t'`); notes on stderr; exit 0 success, 1 a check
failed, 2 bad usage or missing dependency. Xcode tools are found with `xcrun`, so `TOOLCHAINS=<bundle id>`
switches the toolchain for every tool. They're bash and Perl only (plus jq/yq where noted), no gawk/GNU sed
needed.

## Tools

### Static: what the compiler produced

`loops`, `calls`, and `mca` read compiled code from `FILE` (an object or binary) or from `--target
PACKAGE_DIR TARGET` (built release, objects merged into `.build/agent-tools/TARGET.o`; honors `TOOLCHAINS`; the build
waits for another build of the same package, as `swift build` does, its own SwiftPM temporary directories stay in
TMPDIR, as with `swift build`, and a TERM, HUP, or INT stops it with the tool).

**`Tools/loops FILE|--target PKG TARGET PATTERN [--tsv] [--body] [--require OPS] [--forbid OPS] [--forbid-operand REGEX]`** — the natural
loops of each matching function's control-flow graph (`lib/loops.pl`: basic blocks from numeric branch targets,
dominators, a back edge latch→header where the header dominates the latch, the body every block that reaches the
latch without passing the header, loops sharing a header merged), `irreducible` loops (cycles entered at more than
one block that no natural loop explains, such as a vectorizer's remainder or a retry loop; their entries are their
headers), and `natural+side-entry` loops (a cycle that is a natural loop plus side blocks with no cycle of their own,
also entered from before the loop: a refill path laid out before the header, an outer loop whose preheader can be
bypassed; headed by the natural loop's header, which keeps its own row, so an innermost loop never grows). Depth comes
from containment. A loop's blocks need not be contiguous: a cold path LLVM lays out after the return belongs to the
loop that branches to it. A branch with a relocation, or out of the function, is a tail call, not a loop; a branch to
its own address without a relocation is a one-instruction loop. A `switch`'s `br` leads to its cases, read from the
table in `__const`: the count from a bounds check every path passes, else from the index's width (`ldrb`/`ldrh`,
`uxtb`/`uxth`, an `and` mask, `ubfx`, `lsr`, `mov`, traced back to the index's last write; a call writes x0–x18 and
x30), capped by the table's extent: the nearer of the next symbol and the next address in `__const` the code refers
to (an object's PAGEOFF12 relocations and addends, from `otool -r`, by symbol number, so each copy in a merged
object is its own; in a linked binary the `adrp`s decoded from `__text`, with their
`add` or load/store offsets), so another function's table is never read as cases. A table without a bounds check stops
before its first entry outside the function; one that nothing bounds but its section's end stops at its last entry
naming a block only a table reaches. Relocations (names may hold spaces) and merged objects' duplicate symbols
included. A table that can't be read has its cases placed by position, with a warning. The file is read by its own
header (`lib/macho.pl`): a universal file for its arm64 slice (else arm64e, else arm64e.x1 or another arm64e one), copied out
by the fat table's offset and size;
archives, dSYM debug files, truncated files, other architectures, and other files refused (exit 2); a binary stripped of local symbols (over a quarter of its function starts without one) gets a
warning; only text symbols in code sections are functions. The file is disassembled once (the listed symbols while
their names take at most 512 KB, or what ARG_MAX leaves after the environment, `LOOPS_LIST_MAX`; an objdump that fails
(E2BIG) is an error, exit 2, never "no loops"; listing costs in proportion to the code it covers, nunzip's whole
file 1.3 s) and functions are analysed in parallel, one process per performance core (`LOOPS_JOBS=1` for one, at most
999999, capped at four per core). TERM, HUP, or INT to the tool, from its start, stops everything it started (a
`--target` build too, its build directory removed; frozen and
listed again until nothing new appears, then TERM, KILL after 2 s), removes its scratch directory, and exits 143, 129,
or 130: about 0.5 s for a 2 MB object (was about 20 s), 2 s for nunzip. Known
limit: a linked binary's table followed by constants no `adrp` refers to directly reads them as entries. Output doesn't depend on Perl's hash order; a worker that fails
stops the run (exit 2).
Per loop: span, instruction count, depth, mix, a header/pieces line when it isn't one contiguous run, and a
verdict over its own instructions: `vector128`, `vector64` (often a vectorizer epilogue), `scalar`, `+lane-moves`
(single lanes moved with `mov.b v3[2], w12`/`ins`/`umov`: a shuffle built a lane at a time), `+calls`. `--tsv` adds
headers (comma-separated), pieces, and `natural|irreducible` columns; `--body` prints the blocks in address order
with gaps marked. Pairs that Apple's cores run as one operation, and that came apart, count as ops of their own, in the mix and for
`--require`/`--forbid`: `unfused-pmull` (a product XORed into a sum by other than an `eor` right after it into its own register),
`unfused-aese` (an `aesmc` not right after its `aese`), and `chained-aese` (two rounds of one block in a row, where other blocks' could
overlap them). (Until 2026-11-24 it took any backward branch as a loop's end: it invented loops, split loops with two
back edges, and counted tail calls; counts quoted before then may differ, see the re-check in Bytes'
Benchmarks/RESULTS.md.) `--require`/`--forbid` make it an assertion (exit 1):

```sh
Tools/loops --target Bytes BytesBase64 encodeBlocks --require tbl,zip --forbid mov.b,ins
Tools/loops --target Bytes BytesBase64 'encode\(_:into:alphabet:\)' --require ld3.16b,st4.16b
```
PATTERN is a regex on simplified demangled names, which don't include parameter types: anchor it (`…:\)`)
or overloads and similarly named functions match too and must each pass. An op can also be a verdict (`vector128`,
`vector64`, `scalar`): a q-register `ldr` prints as plain `ldr`, so `--require vector128,ldr,str` is how a copy loop is
held to 16-byte moves. Ops are mnemonics only, so they can't see spills: `--forbid-operand REGEX` (a Perl regex on the
operands as objdump prints them, comments and relocations excluded) adds that the passing innermost loop has no
instruction whose operands match, `'\[sp'` for stack spills and reloads (`ldr q0, [sp, #0x40]`). Its text output
lists each loop's matching instructions (the first four), and `--tsv` gets a 13th column, every loop's count of them
(where a spill count is recorded rather than required to be zero):

```sh
Tools/loops --target Bytes BytesCrypto 'AESGCM\.sealBatches\(' --require pmull --forbid-operand '\[sp'
```

**`Tools/codegen-gates PACKAGE_DIR [--filter REGEX] [--object TARGET=FILE]... [--file GATES]`** — a package's
machine-code gates, the `--require`/`--forbid`/`--forbid-operand` checks above kept in `PACKAGE_DIR/codegen-gates.tsv`
so they run together and fail: one row per gate (target, pattern, require, forbid, reason, and an optional sixth field,
the forbid-operand regex; `-` or nothing for none, `#` comments). Each target is
built once (release, as `--target`), one after the other; then the rows are checked side by side, on half the performance
cores, and printed in the file's order when all are done. A row with a require follows `Tools/loops`' rule (every matching function has an
innermost loop with every required op, no forbidden one, and no forbidden operand); a row without a require checks
every loop of every matching function, outer loops included (`blr` in a decoder's symbol loop, which isn't innermost;
a reload from the stack in an outer loop). A pattern that
matches nothing fails, so a renamed function can't pass silently. Output: `ok`/`FAIL`, target, pattern, reason; a
failure's `Tools/loops` lines on stderr; exit 1 when any gate fails. `--object` skips the build (a build already made,
or the Tools' own check). Two kinds check whole functions with `Tools/calls` instead of loops (straight-line code,
calls outside loops): a require of **`none`** makes the forbid a Perl regex on callees (`_checkIndex`,
`swift_allocObject|swift_once`: no bounds check, allocation, or lazy global called), and **`nobranch`** a regex on
conditional branches' mnemonics, anchored (`b\.(lo|hs)`, `cbnz|tbn?z`, `.*` for none at all: constant-time code whose
branches may only test public values). A third, **`shared`**, checks that a generic function wasn't copied for the types its
forbid matches (`.*`: any), by the symbols: cold code that was to be in the program once (NativeAEA's walkers; `Tools/calls` can't see it, as
async calls go through pointers). All fail on a pattern that matches no function; a function without calls or
branches passes. A mnemonic doesn't say which register a branch tests, so for a loop whose length branches look like a
leak's, pair `nobranch` with a loop row the leak would break (BytesCrypto's `constantTimeEquals`: an early exit on a
differing byte is a `b.ne` like the length checks, but it stops the loop vectorizing). BytesCompression's file gates the
RAR and PPMd hot loops; Bytes' the checksums, Base64, and BytesCrypto (with the function kinds; they replaced
CryptoComparison's `codegen.txt` on 2026-12-21):

```sh
Tools/codegen-gates BytesCompression                  # every gate
Tools/codegen-gates BytesCompression --filter 'RAR5'  # rows whose target, pattern, or reason match
Tools/codegen-gates NativeArchives --dependencies     # its gates and those of every local package it uses: 2 minutes
```

**Every release runs them**: Unwrap's `mise run archive` beside the build (a failure isn't exported, and the results go into the release
folder, without which `notarize` refuses the app), and `Tools/release-cli TOOL build`. Both also check the finished program with
**`--program FILE`** (a program with its symbols, or its dSYM's DWARF file; `--programs-only` for nothing else): only the `shared` rows, as
whoever links a generic function can copy it. The other kinds are for a package by itself: in a whole program half of their functions are inlined or not
there, and patterns meet other modules' names.

**`Tools/check [--quick] [--only tests,gates,thresholds,asan,tsan] [--workers N] [--jobs N] [--root DIR] PACKAGE...|--changed|--since REV [--no-clients] [--list]`** — whether packages are right after a
change: name the changed one and its clients, or have `--changed` find them: every package with an uncommitted change (`--since REV`: or a committed one; Markdown alone is none),
every one that uses it, directly or not, by the manifests as SwiftPM reads them (kept in the tools' cache by content; Unwrap's by its Xcode project), the thresholds of those that only
measure with it (`PKG/Benchmarks`), and the changed tools' own checks. `--list` says which and why. It builds each package's tests (a warning of its own fails it, one of a package outside the repository doesn't), runs every test bundle of all of them in one pool,
as `swift test` starts them but side by side, beside their codegen gates, and then, with nothing else running, the thresholds of the rows that have a file.
The pool keeps the performance cores busy and no more, by what each bundle took the last time (five of the largest at once put the load at 130, and failed by time limits only). A bundle that failed by time limits
alone runs again on its own (`NAME-alone`), and the check fails all the same: a lost wakeup shows only on a busy machine. swurl's tests, which need servers, run by its mise task, as Unwrap's do; SocketStream's, and its thresholds, by `Tools/toolchain`. Such a command is stopped, and fails, after ten minutes (`CHECK_TIME_LIMIT`, in seconds). A line for each part as it ends: `ok` or `FAIL`, package, part, seconds, details. A threshold file
that no benchmark ran for fails. Each bundle gets an empty directory for its tests' files (`EXPERIMENTS_TEST_DIRECTORY`), and fails for anything
still in it at the end, which is listed and removed, its disk images detached first. `--root` names another clone, for agents. Exit 0, 1 when anything failed, 2 for bad usage.

```sh
Tools/check HTTPBytes swurl                     # everything
Tools/check --changed --quick                   # what changed and all that uses it, without thresholds
Tools/check --quick --root ~/Scratch/work.noindex/bytes Bytes   # no thresholds, in a clone
Tools/check --only asan,tsan                    # the sanitizers, for all that Tools/sanitizers.tsv has
```

**The parts `asan` and `tsan`** run only when they're named: the tests of the packages in `Tools/sanitizers.tsv` (package, sanitizer, test targets; comments say why others aren't
there) with AddressSanitizer and ThreadSanitizer, in build folders of their own (`.build-asan`, `.build-tsan`). Without a PACKAGE they take all that the list has. The first
builds took six minutes on a busy M3 Ultra, and what they built runs in under two.
Run them after a change to unsafe code, locks, threads, or who owns a socket, and before a release. What they need, that `swift test --sanitize=…` alone doesn't say:
- A report fails its bundle, when all of its tests passed too, and is counted in the line; the first lines of it are shown, the rest is in the log.
- `SANITIZED` is defined; BytesTesting's `isSanitizedBuild` says so to a test whose thousands of turns take a minute this way (it takes fewer), its `.unsanitized` leaves out one that measures
  the process's memory, and `.ownThreads`' limits are four times as long. A test that fails for a second of real time is wrong: compare
  with what else would have woken it (`WebTransportEndTests.serverSpeaksFirst`).
- ThreadSanitizer takes an `inout` of a value without a size (`SystemRandomNumberGenerator`, an empty `~Copyable` struct) for a change of whatever is at that address: it reports races
  that aren't there, and crashes. Such a value gets a stored byte; random numbers come from BytesCrypto's `SystemGenerator`.
- `Tools/lib/thread-sanitizer.txt` has what isn't a race of ours, with the reasons: the empty array that all empty arrays share, and a continuation resumed before its task has
  suspended. Both are Swift's own library's, which isn't built with the sanitizer; nothing else goes in there without having been reproduced without our code.
- AddressSanitizer's tests are built in release. In debug `BytesTests` took five and a half minutes instead of 16 seconds, QUIC's
  weren't done by then, and JSON's ended in the middle without a word (its deep nesting, most likely: in release it passes).
- The library of a sanitizer has to be loaded first (`DYLD_INSERT_LIBRARIES`), which `swiftpm-testing-helper` doesn't by itself, and by the processes of exit tests as well (`strip_env=0`,
  or they abort); `handle_sigtrap=0` leaves a trap one for who expects it; `replace_intrin=0` gets AddressSanitizer past a defect of Swift Testing's (LESSONS.md: look for
  `replace_intrin`); ThreadSanitizer's build needs `-disable-llvm-verify` for BytesCompression.

**`Tools/remarks FILE.swift [-- swiftc args]` / `Tools/remarks --target PKG TARGET`** — optimization remarks
from Swift's own LLVM: loops vectorized (with width) or not and why ("Cannot vectorize early exit loop" =
usually a bounds-check trap; "loop control flow is not understood" = branches in the body). `--passes` picks
others: `sil-inliner`, `sil-generic-specializer`, `inline`, `slp-vectorizer`, `licm`. One line per distinct remark,
its count first: two loops inlined from one library function report the same location and count 2.

**`Tools/swiftc-target [--debug] [--refresh] [--print] PKG TARGET -- ARGS`** — a SwiftPM target's exact
`swiftc` command (captured from `swift build -v`), with outputs stripped, the working directory set to yours, and
your arguments added: `-emit-sil -o /abs/x.sil`, `-emit-ir -o /abs/x.ll`, `-S -o /abs/x.s`. The target is built first
(`swift build --target`), and the command is cached in `.build/agent-tools/` per toolchain (`xcrun --find swiftc`),
captured again when `Package.swift` is newer, the target's Swift files change, or the cached swiftc is gone. The way
to get SIL, IR or remarks for a package target with its real flags and dependencies. (`-Xswiftc -save-optimization-record` in
a normal SwiftPM build produces empty records or multi-threaded-WMO errors.)

**`Tools/calls FILE|--target PKG TARGET PATTERN [--callee REGEX] [--sum] [--branches | --loads]`** — static call sites per caller
and callee (demangled): from relocations in objects (`objdump -dr`); in linked binaries, from objdump with targets named from the stubs
(`otool -Iv`) or the symbol at the address. Kinds: `call` (`bl`; `blr` as `(indirect)`), `tail` (`b`
to a symbol), `jump` (`br`: `(jump table)` when its register was last written by an `add` of a table entry, else
`(indirect)`). `--branches` lists conditional branches instead (`b.cond`, `cbz`/`cbnz`, `tbz`/`tbnz`), kind `branch`,
"callee" the mnemonic and `back` (a target at or before it: a loop's) or `forward`: constant-time code's review list,
where each must test a public value (a loop counter, a bounds trap, the stack guard), or it's a leak (2026-11-28, the
P-256/P-384 ladder, inversion, and signing step, each forward branch traced to its compare). `--loads` lists loads
whose address could depend on data instead, kind `load`, "callee" the class: `table indexed` (a register index into
a constant table, or into a pointer loaded from one: a lookup table such as an S-box, whose cache lines leak the index
to timing, which neither instruction counts nor `--branches` can see), `table` (a constant table at a fixed offset: a
literal or mask), and `indexed` (a register index into a pointer that isn't a table's: a buffer walk; public when the
index is). The address's origin is followed through `adrp`/`adr`, `add`/`sub`/`orr`/`eor`/`mov`, and 64-bit loads, in
disassembly order within a function; `ldr` at a fixed offset from a non-table pointer isn't listed. The gate:
`--loads --callee 'table indexed'`, exit 1 meaning none (2026-12-10: it flags Native7z's table decryptor, 16 such
loads in `decryptPortably` and 8 in its key schedule, and passes BytesCrypto's hardware and bitsliced AES in every
build). `--branches` and `--loads` together are refused (exit 2). One disassembly and one bulk demangle for all matches (about 0.5 s for a 2 MB object). Exit 1 when
nothing matches
(`--callee swift_retain` finding none is that answer). Aliases are counted like the function they name. A name defined in several merged
objects (or several objects of a linked binary) gets a note; its counts cover every copy. Callee names are read whole
(Objective-C methods hold spaces); a call to an address with several names is named by the lowest. The file is read by its
own header, as for loops (universal files' arm64 slice; archives and other architectures refused; a stripped binary
warned about: a static function's calls count toward the function before it), disassembled for the listed matches up
to 512 KB of names, and stopped with everything it started by TERM, HUP, or INT from its start (a `--target` build
included). objdump's failure (E2BIG) exits 2, never "no calls"; the
listing's size adapts to the environment (`CALLS_LIST_MAX`).

**`Tools/binary-size FILE [--dsym DSYM] [--by VIEW] [--copies PATTERN] [--top N]`** — what a program's bytes are, for Swift programs,
which `size`, `nm`, and bloaty can't explain: most of one is inlined code, specializations, and the parts of async functions. Views:
`sections` (the file by what its parts are for, adding up to its size), `kinds` (functions, specialized ones, async parts, closures, thunks,
accessors), `modules` (a generic function's own module, wherever it was specialized), `functions` (source functions with all their
specializations and async parts together, how many and the largest; the heading says what all but the largest of each add up to),
`inlined` (what's inlined of each source function, in how many functions; rows overlap, since a function's callees are in it), and on
request `files`. Without `--by`, all but `files`. `--copies '^static CpioWalker.walk'` lists one function's copies by what they're
specialized for, the unspecialized one too. Machine code is read from the dSYM (beside FILE, or `--dsym`, or made from the objects while
they're there), whose UUID has to be FILE's; FILE itself may be stripped. Every instruction's inline stack comes from Homebrew's
`llvm-symbolizer`, 64 pieces at once: 10 MB of code in 3.5 s on an M3 Ultra. `exports, unreadable` is an export table that `strip`
emptied in name only: it writes a new start and leaves the names, 721 KB of them in Unwrap 1.7.0 (link programs with
`-no_exported_symbols`). Exit 1 when `--copies` matches nothing, 2 for an object, a stripped file without its dSYM, or another build's.

**`Tools/sil-trace FILE.swift FUNCTION MATCH` / `--target PKG TARGET FUNCTION MATCH`** — prints the SIL
instructions matching MATCH after every pass that changed them (`-Xllvm -sil-print-function=…
-sil-print-all`, which release compilers accept). Finds the pass that introduces or fails to remove a
`release_value`, `destroy_addr`, `alloc_box`, `apply`.

**`Tools/mca FILE PATTERN [--loop N] [--cpu apple-m3] [--bottleneck] [--full]`** — llvm-mca on the loop `Tools/loops`
finds (all its blocks in layout order, branches included, pc-relative targets rewritten to `.` so loops anywhere in
large objects and linked binaries work; a name defined in several merged objects says which copy it used; it shares
`Tools/loops`' disassembly, and an irreducible loop is shown with its entries): block
reciprocal throughput, IPC, busiest units;
`--bottleneck` adds llvm-mca's bottleneck analysis. llvm-mca runs 500 iterations of loops up to 100 instructions, 50
from 1,000 (50,000 instructions in all between): an 11,610-instruction loop in 1.3 s instead of 5.2, the same
throughput and IPC. With several matches it uses the first (its loops or "no loops in" it) and names ten others. Tools/loops' own
failure (exit 2 or more: objdump's E2BIG, a bad file) is passed on with its message and status, never read as "no
loops". TERM, HUP, or INT stops it and everything it started, from its start (a `--target` build included).
llvm-mca's warnings reach stderr; calls in the loop (`bl`/`blr`,
modelled as 100 cycles) and several matching functions (the first is used) are warned about. Homebrew LLVM. Treat it as a lower bound only: LLVM's Apple models derive
from Cyclone (every `tbl` one micro-op whatever its table count); it predicted 7.7 cycles/48 bytes for two
Base64 kernels measured at 9.1 and 8.4.

**`Tools/bn …`** — Binary Ninja's MCP server from the shell (see below): `status`, `tools`, `call TOOL
JSON`, and `loop-il FILE PATTERN [--level llil|mlil|lifted|hlil]`, which prints the loops `Tools/loops` finds in the
first match (the same set and matching; Objective-C names included), each loop's instructions as IL, with NEON as
intrinsics. Binary Ninja's function is found exactly: in a linked binary at objdump's address (failing if the name resolves
only elsewhere), else every function the name names (its symbol, exact search rows), one or the tool fails; never a
similar name. Exit 2 also when the server stops answering, even during the lookup (each
request `BN_LIMIT`, 60 s; the analysis `BN_ANALYSIS_LIMIT`, 1,800 s: a large linked binary takes minutes, said before
it starts). Exit 2 when no server
answers. Every request runs in the background, so TERM, HUP, and INT, sent to bn or to its whole process group
(gtimeout, a closing terminal), act at once: they stop everything it started (requests, Tools/loops, a universal file's
slice copy) and close the item it opened (the cleanup runs once, from the signal handler or the exit, whichever comes
first; what it stopped is waited for, at most 3 s); an open in flight is left to finish (it ignores TERM and HUP; curl's time
limit bounds it) and its reply names the item to close. An open that doesn't answer within BN_LIMIT ends the tool
(exit 2, said) and leaves its item open in the app: the handle is only in the reply. Tools/loops' own failure is passed on with its status, as in
mca.

### Dynamic: what the program did

**`Tools/shape [--period MS] [--summary] [--keep-output] -- PROGRAM [ARGS...]`** — how busy the cores are over a run: a line
a period (100 ms) with the cores in user code and in the kernel, the memory footprint, and the MiB written, then a summary
(mean cores, and the shares of the time with one core or less, under a quarter, and over three quarters of them busy). It
reads `proc_pid_rusage`, so nothing attaches and nothing is slowed; only the program's own process counts. It's how Xcode's
extraction was seen to use a quarter of an M3 Ultra for two thirds of its time and the file system not at all for the rest
(2027-01-01): CPU time, instructions, and profiles were those of a program that overlaps the two.

**`Tools/compare-runs [--rounds N] [--keep-output] [--fresh DIR [--settle S]] NAME=COMMAND...`** — whole programs against each other, interleaved
(the order rotated each round), from `/usr/bin/time -l` and, for wall time, a clock around it (`time` has 10 ms steps): wall time (min and max), CPU time, instructions retired,
cycles, and peak memory footprint per process, no attaching. For a driver against reference tools that
package-benchmark can't run (RAR5: `rar5drive` against `7zz t -mmt1` and `unrar t -mt1`). Each COMMAND runs under
`/bin/bash -c` (one argument; globs work), its output discarded; a non-zero exit stops the tool (exit 1). Counts
include the kernel's work for the process and the shell's start (10–25 M instructions): compare programs that do
seconds of work. Minimums are the figures to compare; times drift between runs, instruction counts don't. A
compound COMMAND (`cd D && tool`, a pipeline) is measured as bash: its times are the whole tree's, but its
instructions, cycles, and memory are bash's own (~21 M, 1.9 MiB); end it with `exec tool …` (2026-12-11).

**`Tools/counters [--mode MODE] [--keep F.trace] [--time-limit T] [--timeout S] -- PROGRAM ARGS`** (or `--trace F`,
`--list-modes`) — CPU Counters (xctrace; no sudo). `bottlenecks` (default): share of cycles useful /
discarded / delivery (front end) / processing (back end); `delivery` breaks the front end down.
`simd_fp_unit_instructions` counts SIMD arithmetic, loads, stores: **the run-time proof of vectorization**
(Base64's driver: 18.5 G SIMD ops; its scalar variant: 0). Cycles and counts are exact integers, per cycle 4
significant digits. Per cycle and per unit of work is the useful form. Bottleneck modes' tables hold every interval at
two precisions (1 ms and 10 ms): only the 1 ms rows are counted (before 2026-11-24 their cycles read double). Not every
mode records on every CPU (on the M1 Max, `processing`, `sme_streaming`, `sme_engine_instructions` record nothing: exit 2
saying so), and the `*_sampling` modes' shares print as `-` (read them in Instruments). xctrace stops PROGRAM at
`--time-limit` (then reports) or `--timeout` (default 300 s; then fails).

**`Tools/profile [--top N] [--high-frequency] [--keep F.trace] [--time-limit T] [--timeout S] [--top-functions] [--calltree PCT] [--source REGEX [--source-mode M]] [--hangs [--hang-threshold MS]] -- PROGRAM ARGS`** — Time
Profiler, symbolicated from a dSYM made with `dsymutil`, so leaf frames include **inlined** functions (Base64:
`bytes_interleave4` 39% inside `encodeBlocks`). (Since xctrace 27.3 a recording already names functions, inlined ones
included, from the object files' debug info while they're still in `.build`; the dSYM covers a binary whose objects
are gone, for about 1.5 s.) A recording with no samples exits 2 ("no samples"); one the dSYM names nothing in (every
sample outside PROGRAM's code, or a `--dsym` that isn't the recorded program's) is shown, and kept with `--keep`,
unsymbolicated, with a note saying which program and that the dSYM may not match.

Views from `xctrace show` (Xcode 27.3 or later; `Tools/doctor`'s `xctrace-show` row), each a section after the default
table, which then has the header `== self samples`; they work on a recording too (`--trace F --dsym BINARY`):

- **`--top-functions`** — per thread, the `--top N` functions by total time (self plus callees, wherever they are in
  the stack): `== top functions` with thread, total ms, share of the thread, self ms, function. The inclusive view the
  default table (self samples only) lacks; `start` and `main` lead it, so give `--top` room.
- **`--calltree PCT`** — the call tree with branches under PCT percent of the whole pruned (xctrace's
  `minimum-threshold`): `== calltree` with total ms, share, self ms, and the function indented two spaces per level
  under process and thread. Which callers the time comes through: `--calltree 5` on a function called from two places
  shows both paths with their split (66.5% and 33.4%).
- **`--source REGEX`** — cost-annotated source of each function whose name matches (jq's regex) and has self time,
  heaviest first, at most `--top N`: `== source NAME`, then xctrace's annotation (`Line  Weight  %  Source`), the
  function's lines only. **`--source-mode disassembly`** annotates instructions instead (`Offset  Weight  %
  Instruction`, in address order: the hot loop's cost per instruction, `madd` 83.5% and `cmp` 16.4% in `spin_a`);
  `interleave` puts each line's instructions under it. The functions are the real ones (inlined frames hidden):
  inlined code's samples land on its call's line in source mode and on its own instructions in disassembly, so for an
  `@inline(__always)` helper ask for its caller, in disassembly. (An `[inlined]` node's annotation is wrong: xctrace
  puts every sample on the function's first instruction.) Source needs debug info the dSYM or the objects still have:
  a one-step `clang -g` build deletes its object and has no lines ("Can't find source code": the tool suggests
  disassembly and exits 1). A REGEX matching nothing exits 1.
- **`--hangs`** — the main thread's hangs: `== hangs` with start ms, duration ms, type (Hang, Microhang, Brief
  Unresponsiveness), thread; then `== triage`, `xctrace triage`'s report of the `--top N` longest: the main thread's CPU
  use and call tree during each (system libraries flattened), with the `xctrace show` commands that print them in full
  (they name the recording: keep it with `--keep`). Hangs watches an app's main run loop, so only AppKit/UIKit
  programs have any (a command-line program, even one running `CFRunLoopRun`, never does: an empty table and a note).
  **`--hang-threshold MS`** reports unresponsiveness from MS (default 250; 100 lists "Brief Unresponsiveness").
  Example: `Tools/profile --hangs --hang-threshold 100 -- path/to/App.app/Contents/MacOS/App` (it shows its window).

```sh
Tools/profile --top 3 --top-functions --calltree 2 -- .build/release/driver ARGS
Tools/profile --top 1 --source 'encodeBlocks' --source-mode disassembly --keep /abs/run.trace -- .build/release/driver ARGS
```

**`Tools/frames [--seconds N] [--warmup S] [--source appkit|signpost [--subsystem S]] [--target-ms MS] [--max-hitches N] [--list] [--keep F.trace] -- PROGRAM ARGS`**
(or `--trace F.trace --process NAME`) — an app's frame timing and hitches, from os_signposts recorded with xctrace's
`os_signpost` instrument for `--seconds` (default 5; no kperf lock, so it runs beside other recordings; no symbols).
Prints, one name and value per line: source, frames, seconds, target_ms, fps, p50_ms, p95_ms, p99_ms, max_ms,
`over_1.5x` (hitches), `over_2x`; frames in the first `--warmup` seconds (default 1) are left out; `--list` adds `==
hitches` (ms from the first frame, interval ms, target intervals spanned); `--max-hitches N` exits 1 when more than N
frames are over 1.5× the target. Sources:

- **`appkit`** (default): AppKit's own signpost per update cycle (`com.apple.AppKit`, category `UpdateCycle`, event
  `UpdateTiming`, message `start=S, deadline=D`), in every AppKit or SwiftUI app with no code added. The target is the
  median of `deadline − start`, the cycle's budget, about 3% under the refresh interval (16.2 ms at 60 Hz). It times
  the app's update cycles (main thread and commit), not what the display showed: a frame the GPU or the window server
  drops after the commit isn't seen.
- **`signpost`**: the app's own events, name `Frame`, category `FrameTiming` (any subsystem, or `--subsystem`), one per
  `CADisplayLink` callback, message containing `target_us=M` (`targetTimestamp − timestamp`; Instruments prints it as
  `8,333`). A display link doesn't fire at all while the display sleeps or the screen is locked (0 callbacks in 2 s,
  2026-12-19): no frames, exit 2. An event costs about 0.4 µs, recorded or not (200,000 in 78 ms, none dropped).

Measure while the app animates continuously: an idle window draws nothing and its next frame's interval is the whole
idle time. Example on a SwiftUI `TimelineView(.animation)` window, screen locked (so 60 Hz): 331 frames in 5.5 s, p50
16.69 ms, max 18.20, no hitches; with a 50 ms main-thread stall each second, 6 hitches of 52–64 ms (3.2× the target).
**Animation Hitches doesn't help here (2026-12-19, xctrace 27.3, screen locked and display asleep):** launched, its
`hitches`, `hitches-frame-lifetimes`, `display-vsyncs-interval`, `display-surface-swap`, and
`displayed-surfaces-interval` tables stay empty even with the stalls (Metal command buffers and run-loop events record);
recheck with the display awake and unlocked before relying on them.

**`Tools/sample-top [--seconds N] [--delay N] -- PROGRAM`** (or `--pid`, `--file`) — macOS `sample`, self
samples per thread with kernel waits folded into "(waiting)". No Instruments; attaches to a running process. A
launched PROGRAM is stopped once sampling ends; a `--pid` process is left running.

**`Tools/ct-check [--repeats R] [--per N] [--tolerance T] [--floor F] [--compare NAME]... --variant V... -- PROGRAM ARGS`** —
constant time by counts: PROGRAM runs once per variant (a secret's name, substituted for each `{}` in ARGS) and repeat,
printing `count<TAB>NAME<TAB>VALUE` lines for its measured loop (Bytes/Benchmarks/CryptoTiming prints `proc_pid_rusage`'s
instructions and cycles, after an unmeasured warm-up pass). Each variant's count is its minimum over the repeats (the
kernel's interrupts and page faults only add); the noise is the largest gap between a variant's two smallest runs (the
widest spread, used first, let one interrupted run hide a real difference: the review's probe, 2026-11-28). Prints each
variant's counts per operation, then per compared count (`instructions` by default) the spread between variants, the
noise, and `same` (within max(T, 3 × noise, F / N)) or `differs`, with the limit and the term that set it on stderr;
exit 1 when any differs, 2 for bad usage, a run that fails or prints no counts, or a `--compare` name no run printed.
The floor F (default 300) is a whole run's difference always accepted: kernel work billed to the process leaves tens
to hundreds of instructions a run that no number of repeats removes (the Portable tag compare: noise 0, one variant 25
lower in 96 M instructions, 2026-12-21), while a dependence inside the operation repeats with it, at least 1 an
operation, N a run. The runs go round the variants (every variant's first run, then every second): billing drifts
over a check's minutes (P-384's minimums moved 32 instructions an operation between whole reruns, the same secrets),
and run variant by variant, the drift landed on whichever variants ran late. Noise at microsecond operations: about 50–300 instructions
per operation; the positive control (ECDSA verification, variable-time by design, `p256-verify-control`) differs by
3,459 against 63. The exact check is static
(`Tools/calls --branches`); this one catches a secret-dependent loop or path of different length. Each run's
environment gets `CT_CHECK_PAD`, spaces that bring every variant's arguments to one length: the arguments sit at the top
of the stack, and a longer secret name moved its buffers, which changed what libSystem's `memset_s`/`bzero` retired
(TLS-384's key schedule read 25–55 instructions apart by the name's length, not the secret, 2026-12-21). A driver's
setup counted with its loop can also differ by data: `memset` of zeros uses `dc zva` (CryptoTiming's fill bytes are
never zero for that reason).

**`Tools/ct-check --gates FILE [--filter REGEX] [--repeats R] [--floor F] [--compare NAME]... -- PROGRAM ARGS`** — every operation
of a list, each the check above: rows of operation, comma-separated variants, operations a run (`--per`), and an
optional tolerance (`-` or none for 0), tab-separated with `#` comments. `{op}` and `{per}` in ARGS become the row's
operation and count, `{}` each variant; quote them in zsh (`{per} > FILE` there is a redirection naming a file
descriptor, and the argument vanishes). One line a row: `ok`/`FAIL`, operation, the compared count's smallest minimum
per operation, spread, noise, verdict (`error` when the runs failed); a failing row's own output on stderr. Exit 1 when
any row differs, 2 for a malformed list or a row that couldn't run (the rest still run). `Bytes/ct-gates.tsv` lists
every BytesCrypto operation with a secret, run on each build's `CryptoTiming` (about five minutes for the default
build, longer for Portable):

```sh
Tools/ct-check --gates Bytes/ct-gates.tsv -- Bytes/.build/release/CryptoTiming '{op}' --secret '{}' --iterations '{per}'
```

**`swift run -c release SecretScan [--strict] [--addresses] [OPERATION…]`** (in `Bytes`; `Benchmarks/SecretScan`): what's left of a secret in memory once what used it is over. Each
operation runs in a process of its own, on a thread of its own; the secret, and for a connection the server's recorded side, come from another process, masked, so that whatever is
found is the operation's doing. Then all writable resident memory is searched for the secret's 8-byte words, and those of what's derived from it (round keys, traffic secrets, HMAC
states). Rows of operation, phase (`connected`, where a connection's own keys are `held`, and `over`), secret, place (`stack`, `heap`, `other`), and words. Exit 1 for anything left on
the heap; `--strict` counts the stack too; `--addresses` says how far from the stack's end each word is, which is how deep `erasingDeadStack(depth:)` has to go. macOS only, and in
release: a debug build copies more. It can't see registers, or fewer than eight bytes in a row. The search is a library, `BytesSecretScan`, for the programs of other packages' own
operations: a `ScannedOperation` prepares the secrets in one process and runs with them in another. swurl's is `mise run scan` (credentials in requests, in `Benchmarks/Sources/CredentialScan`).

**`Tools/runtime-count [--break SYM[@MODULE]]... [--who SYM=REG]... [--timeout S] -- PROGRAM ARGS`** — LLDB breakpoints
that count and continue: `swift_task_switch@libswift_Concurrency.dylib` (executor hops), `swift_allocObject`,
`malloc`, `swift_retain`. `--who swift_task_switch=x0` tallies which async function switched (several `--who` on one
symbol are tallied apart, as `who SYM=REG count value`; a value that isn't an address in an image is shown in hex).
Counts from threads hitting breakpoints at the same moment are lower bounds (LLDB can miss a few: 2,397–2,399 of
2,400); what's tallied is attributed to the right thread. Exits 1, counts still printed, when PROGRAM crashes or exits
non-zero, or a breakpoint never resolves (`hits NAME 0 (unresolved)`); `--timeout` (default 300 s) stops LLDB and
PROGRAM. Each hit costs tens of µs and perturbs timing: run two workload sizes to separate per-iteration from fixed
counts. (DTrace can't trace system libraries with SIP on.)

**`Tools/allocations [--top N] [--timeout S] [--keep F] [--live-only] -- PROGRAM ARGS`** — Instruments' Allocations: allocations made,
still live, and bytes by size class (`== categories`, Instruments' "All …" rows apart under `== totals`), then live
allocations by responsible caller. Use when a malloc threshold fails. Needs the attach prompt approved (above); xctrace
stops PROGRAM at `--timeout` (default 120 s). Its callers cover only allocations still live at the end: **`--history`**
finds the ones freed again (a box per item, a temporary array) by running PROGRAM under LLDB with malloc stack logging
in full mode, dumping `malloc_history PID -allEvents` at `exit` (by PID, so another process of the same name doesn't
interfere; its errors are passed on), and grouping every allocation by the innermost frame of PROGRAM's own code
(standard-library specializations skipped). Full mode allocates an autorelease pool page per Swift Concurrency job that
a normal run doesn't; they're left out and counted. About 9 s for a 6 s, 30,000-file extraction.
**`--live-only`** records only allocations still live at the end (Allocations' `discardEventsForFreedMemory`, through
xctrace 27.3's `--recording-options`): every count is then a live count (allocations = live; a program freeing 1 M
48-byte blocks shows none of them), and the recording is far smaller (1 M transient mallocs: 14 MB, not 124 MB; saved
about 1 s sooner): for growth and leaks in long runs, where the full recording is mostly freed events; the callers
table is the same. Two failures it now names: a program that ends within a few milliseconds is gone before Instruments
attaches (it injects a library after the launch: "ended before Instruments could attach", exit 1, not the prompt
hint), and xctrace now and then saves a recording unsymbolicated (3 of 13 runs of a 100,000-allocation program; every
caller an address, the system's too, and `xctrace symbolicate` can't repair it): a note says to run it again. Run from
a directory holding an entry named `allocations` (Tools/ itself), xctrace read `--template Allocations` as that file
("Incompatible Template Error"); the tool then names the template by its file.

**`Tools/tasks [--top N] [--forest] [--keep F.trace] [--time-limit T] [--timeout S] -- PROGRAM ARGS`** (or `--trace F`) —
Instruments' Swift Concurrency template: per task, its runs, the threads it ran on, thread and actor switches (real
hops), continuation waits, and the wait from runnable to running; per-thread running time (threads named with their
id, `NAME (0x…)`); totals. It records moves, not executor checks (`swift_task_switch` fast paths change no state): pair
it with `Tools/runtime-count` for those. (Before 2026-11-24 it merged every pool thread into one, so its thread and
switch counts read 1 and 0: recheck conclusions drawn from them, such as SocketStream's "zero hops".)
**`--forest`** adds `== forest`, Swift Tasks' Task Forest (`xctrace show --object-graph 'Task Forest' --seed all
--depth none --format json`, Xcode 27.3): task (two spaces per level under its parent), children, created by (the first
creation-backtrace frame outside the concurrency runtime, with its binary). It holds structured tasks only, a task
group's and `async let`'s children and their parents, never `Task {}` or `Task.detached` (checked): the hops test's
`main (1)` with its four group children, of the 85 tasks the recording has (`Task.sleep`'s own among them). A parent is
labelled by the function it was in when sampled (a `main` that awaits `Task.sleep` first shows as `_sleep`'s closure).
For the Mermaid drawing, `xctrace show F.trace --track 'Swift Tasks' --object-graph 'Task Forest' --seed ID --format
markdown` on a kept recording.

**`Tools/syscalls [--summary] [--threads] [--callers N] [--call REGEX] [--all-processes] [--keep DIR] [--time-limit T] [--timeout S] -- PROGRAM ARGS`**
(or `--attach PID|NAME [--duration T]`, or `--input F.trace`) — which system calls a program made, and who made them:
Instruments' System Trace, no sudo, no `get-task-allow` (a kernel trace attaches to nothing, so PROGRAM runs as built).
package-benchmark's `.syscalls` counts them; this names them. One row per syscall, most frequent first: count, total µs,
wait µs (blocked, off core), cpu µs, errors (non-zero errno), then a `total` row. `--threads` adds a table per thread
(threads named with their id), `--callers N` the N most frequent callers per syscall: the first backtrace frame outside
libsystem_kernel, libsystem_pthread, and libdispatch, demangled, with its binary (an unsymbolicated frame is its
address); `--call` keeps the names matching a regex (exit 1 when none do). It reports the recorded process only (the
table is recorded per target); `--all-processes` records the whole system and keeps every process (xctrace refuses it
with `--launch`, so it takes `--duration` and PROGRAM runs separately). Interned values are resolved by id in Perl.
**No events are dropped** (measured 2026-12-05, `write`s to `/dev/null`, about 1 µs each untraced): 100,000 writes were
recorded as 100,000, 1,000,000 on one thread as 1,000,000, and 4 threads × 250,000 as 1,000,000 (the other rows are the
program's ~270 startup calls). Recording costs about 28 µs of wall clock per call (1 M writes: 36 s against 8 s for an
empty program, the save included; a 1 M-call trace is 214 MB), so a program making millions of calls runs tens of
times longer: judge counts, not its total time (the per-call durations shown are the kernel's, about 1 µs for such a
write). Reading a recording back is slow: 1 M calls took 53 s to export and 43 s to read, so keep recordings short.
`cpu µs` can exceed `total µs`: it is Instruments' on-core accounting, not part of the duration.
**`--summary`** reads xctrace's own "By System Call" summary (`xctrace show --summary`, Xcode 27.3) instead of exporting
every call: columns count, total µs, min µs, avg µs, max µs (no wait, cpu, or errors), the same `total` row, `--threads`,
`--call`, and process filtering; not `--callers` (exit 2), which needs every call's backtrace. Counts match the export
exactly (the test's 6,000 writes and 7 rmdirs); on 200,000 writes the tool took 5 s rather than 16 s (the summary itself
1.8 s, the rest the table of contents), and the gap grows with the recording.

The recording tools (`allocations`, `counters`, `profile`, `tasks`) share these rules: xctrace's own `--time-limit`
ends PROGRAM; if xctrace hangs 60 s past it (an attach prompt), it's interrupted and only the processes it started are
stopped; Ctrl-C or TERM to the tool does the same. A recording whose table is empty or missing (a failed recording, a
program with no Swift tasks for `tasks`, a mode that records nothing on this CPU) or, for `counters`, made in another
mode exits 2 with the reason (the recording's `end-reason`, or the metrics it holds), never 0 with nothing printed.
`--time-limit` takes a whole number from 1 with ms/s/m/h, at most 10,000,000 s. `--keep` takes a new path ending in
`.trace` or an earlier recording (replaced); anything else is refused with exit 2 and left alone (`--history`'s and
sample-top's `--keep` take a new file). **Sampling recordings can't overlap**: Time Profiler, CPU Counters, and the
templates that include Time Profiler (System Trace, Swift Concurrency) each lock kperf, and a second one started
meanwhile, by any agent, records nothing ("could not lock kperf. Likely another session just started"; xctrace still
saves the empty recording). `profile`, `counters`, `tasks`, and `syscalls` say so and exit 2: retry when the other ends.
(Allocations' template has no Time Profiler.)

**`Tools/bench-spread [--rounds N] [--background] PKG TARGET FILTER`** — how far each metric of the matching rows moves when nothing changed: every round is a process of its own, and the
largest median is compared with the smallest. A difference between two versions that's smaller says nothing. Values are exact (influx export); `--background` runs on the efficiency cores.

**`Tools/bench-rivals [--rounds N] [--ours REGEX] [--raw FILE] [--list] PKG TARGET [FILTER] [-- BUILD-OPTIONS]`** — a suite's rows named `WHAT: WHO` against somebody else's of the same WHAT, in
turns: three rounds by default, each row in a process of its own, another WHO first each round. Prints medians of cycles, time, and instructions, how far the rounds are apart, and for ours "won",
"lost", or "tie" (closer than the rounds are apart) against the best other, by cycles and by time. It builds once and then runs package-benchmark's tool directly: 0.2 to 0.8 seconds a row
instead of the plugin's several. A verdict is only as fair as its row: `Bytes encodedString` allocates and simdutf doesn't.

**`Tools/bench-table PKG [--metric R] [--filter R] [--percentile p50] BASELINE...`** — baselines side by side
with change, units normalized (counts unscaled from K–P, times in µs from ns–Ms). A benchmark name used in two
benchmark targets is shown as `TARGET: NAME`. It reads the saved `results.json` files itself, so nothing is built, with
package-benchmark's percentiles, units, and rounding: values are the markdown's 3–4 significant digits (compared on
2026-12-26 with `baseline read`'s for all 1,090 saved baselines, at every percentile). A target no longer in the package
is shown too.

**`Tools/slim-baselines [--check] [--min-size SIZE] PATH...`** — shrinks saved baselines (`results.json`) about 9x
(the repository's 421: 4.4 GB → 477 MB; the largest, 405 MB → 5.7 MB) without changing anything they report: each metric's HDR histogram is rebased to start at its smallest recorded
value and end at its largest, with every bin keeping its bounds (one with zeros beside other values keeps its start). Run it
after every `baseline update`. Which files need it is checked in batches, four at once (all 1,132 in 10–20 s); one that jq
can't read is named and skipped.

**`Tools/build-cli PACKAGE_DIR PRODUCT [--jobs N] [--without LIBRARY]... [-- SWIFT_BUILD_ARGS...]`** — a command-line tool as it's released, at `PACKAGE_DIR/.build/release/PRODUCT`:
what `mise run build` runs in swurl, swing, and swerf. A plain `swift build -c release` gives the same program, 7 to 10 M instructions (0.6 to 1 ms) slower to launch, because dyld looks up every
symbol a program imports and a plain build imports those of everything that's linked. It turns on link-time optimization with Swift's conditional
records, and leaves out the libraries nothing uses;
`--without` names another one (linking fails and says so if something did use it). The options and why: its `--help`. It uses SwiftPM's older build system, as the default one marks everything as used (Swift
6.4.4); `Tools/tests/run build-cli` shows when a toolchain changes that.

**`Tools/release-cli swurl|swing|swerf version [--bump PART | --set X.Y.Z] [--build N] | build [--jobs N] | notarize [--identity NAME] [--profile NAME] | cask | publish [--notes FILE]`**
(the last four with `--output DIR`, `--tap DIR`; all but `version` and `build` with `--dry-run`, which sends nothing and asks nobody) — a
command-line tool's release, as `mise run release COMMAND` in its package. `build` runs the package's `build` task and
keeps, in `~/Scratch/cli-release.noindex/TOOL-VERSION`, the stripped program, its dSYM, swurl's completions, and an unsigned
zip; it fails on a path of this machine in the program, a library that isn't macOS's, or another minimum macOS than the
cask's. Everything is checked on the program as it's signed later, with the Hardened Runtime and the entitlements of `Tools/lib/hardened-process.entitlements`: a heap that keeps types apart and stops at a
double free, and dyld's own state read-only (macOS's Enhanced Security; no change to the program, none to its launch). The version and build number are literals in each package's `Version.swift`, the only place; `version` (`mise run version`) prints or
raises them as Unwrap's task does, and `build` fails if `TOOL --version` says anything else. The rest takes the newest version in that folder, so it can be copied to the Mac that
signs. `notarize` signs with a Developer ID Application certificate from the keychain
(Unwrap's cloud-managed one never gets there), and a bare program can't be
stapled, so Gatekeeper asks Apple. After Apple accepts it, it waits up to 7 minutes for the ticket, then makes the zip; run again, it signs and sends
nothing that was accepted before. Its notarytool profile is Unwrap's (`unwrap`, else `nunarchiver`). `publish` makes the release `vVERSION`, downloads it back, and commits and pushes the
one cask. Where releases go is `release_repo` at its top; the casks' `url` and `homepage` are written from it.

**`Tools/debuggable PROGRAM`** — prints `PROGRAM-debuggable`, signed with `get-task-allow`.

**`Tools/job start NAME -- COMMAND…` / `run NAME -- COMMAND…` / `wait NAME [--timeout S]` / `stop NAME [--timeout S]` / `status NAME` / `log NAME`** —
a long command that can be waited for reliably. `start` launches the runner detached and returns as soon as COMMAND
runs (it fails if the runner ends first), with the old status cleared and NAME.pid written, so a `wait` (or a signal)
right after it never meets the previous run's result; `run` runs it in the foreground (or with the Bash tool's
background mode, whose own notification is then the wait: a `wait` racing a backgrounded `run` can read the previous
run's status). Both hold an flock on `NAME.lock` from their idle check through writing NAME.pid, so of any number at
once exactly one runs the name and the others exit 2 (one waiting for the lock refuses as soon as NAME.pid names a live
runner, so refusing starts don't queue behind each other's checks); the kernel drops the lock when its holder dies, a lock file
deleted while held is noticed (by inode) and taken again, `status` reads `running` while it's held, and an old
`NAME.lock` directory is removed. A runner `start` launched waits for that lock with no time limit and runs COMMAND
only if NAME.pid names it. The runner holds `NAME.run` for its life, so `wait` blocks on it and wakes the moment it
ends (a 0.2 s job's wait returns in about 0.2 s, not 1), using next to no CPU, with `--timeout` kept to about 0.1 s; a
`wait` killed outright leaves no waiter behind. Start times are compared in the C locale and UTC. The runner starts
COMMAND in a process group of its own, with exactly the caller's descriptors (the job's own three are picked at run
time below the soft limit, so a limit of 64 works and a caller's 197–199 pass through; below 16 the tool refuses,
exit 2), standard input /dev/null when the caller's is closed, passes TERM, INT, and HUP
on to it (one arriving before COMMAND exists is recorded as 128 + N), and records COMMAND's own exit status in
`NAME.status` (from an EXIT trap); the runner's own errors go to `NAME.log` with COMMAND's output. `status` prints
`running`, `exit N`, `orphaned PID` (runner killed outright, COMMAND still running), `died`, or `none` (`died` also
when NAME.status can't be read or holds no exit status (0 to 255, written plainly), which this tool never writes: a note names the file, `wait` exits 125, and a
`start` replaces it; a job whose NAME.pid changes during five looks in a row reads `running`); `died`,
`orphaned`, and `none` only when NAME.pid and NAME.status didn't change during the look (a restart meanwhile reads as
`running`), and a status removed as it's read is read again. `wait` prints
the same line and exits with COMMAND's status, 124 when still running at the timeout (default 540 s, under the Bash
tool's limit; the job keeps running), 125 when died or orphaned (the printed line tells a COMMAND's own 124 or 125
apart), 2 for no such job. Files in `~/Scratch/jobs.noindex` (`EXPERIMENTS_JOBS_DIR`): NAME.pid, .log, .status, .lock,
.run. A closed stdin, stdout, or stderr, or a reader that has gone (`| head -1`: SIGPIPE), changes no exit status and
adds nothing to stderr. `stop` ends a running or orphaned job: TERM to COMMAND, its group, and every process it
started in any group (`stop_tree`, by PID and start time: SwiftPM's compilers and benchmark plugins run in groups of
their own and survive a signal to COMMAND's group), KILL to what's left after 2 s, then up to `--timeout` (default
10 s) for the runner to record the status (143, or 137), after which the runner is stopped too. It prints the state and
exits 0 once the job has ended (or had already), 1 if something still runs, 2 for no such job. See "Parallel agents"
for when to wait.

**`Tools/machine [--line | --json]`** — what this Mac is and the state it's in, read from the system on every run (2 s):
tab-separated area, item, value (`machine`, `cores` with each level's L2 clusters and caches, `features` the CPU has and
lacks, `memory`, `storage`, `software`, `security`, `state`: load, power, Low Power Mode, thermal warnings, the kernel's UDP
records against its open sockets, with a warning when there are far more (`LESSONS.md`, 2026-12-28), processes over 20% of a
core). `--line` prints a results section's heading: `Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift
6.4.4, load 4.32`. A level's letter is its name's first (an M5's `S`uper cores). A fact the system doesn't give is
"unknown". It prints no serial number, host name, or account. What a core can do is `cpu-probe`'s to measure; what's
installed for performance work, `doctor`'s.

**`Tools/disk-space [--check GB] [PATH]`** — a volume's space three ways: free now (`statfs`, what `df` shows),
available (free plus purgeable space the system frees on demand: Finder's figure), and opportunistic (what background
work may take without purging), and `read-only yes|no`: six tab-separated fields. PATH defaults to the Data volume
(`/System/Volumes/Data`); `/` itself in any spelling (`/.`, `/System/..`, `/Volumes/Macintosh HD`) is measured as the
Data volume, and any other path on the sealed system volume, new top-level ones included (`/Scratch/x`, a typo for
`~/Scratch`), reads as read-only (so `--check` fails). A PATH that doesn't exist yet is measured at its nearest
existing ancestor (a dangling link at its target's), except under a volume in /Volumes that isn't mounted (in any
spelling, `/System/Volumes/Data/Volumes` too), which is refused (exit 2); a note says which. Only APFS has purgeable space: on exFAT, FAT, and HFS+ volumes both "available"
figures are the free space. `--check GB` exits 1 when less than GB is available or the volume is read-only (only a
note when just "free now" is short); run it before extracting or generating anything large, instead of `df`.

**`Tools/swift-syntax-prebuilt build [--version V] [--arch A]…|status|flags [--xcode]|install|uninstall`** — swift-syntax built once in
release mode as the prebuilt library SwiftPM and Xcode link macros against. swift.org publishes them per compiler, and has one for Swift
6.4.0's but none for 6.4.1's to 6.4.4's, so every `.build` and DerivedData compiled swift-syntax again. `build` clones the version,
builds one static library of its targets (about 3 minutes for both architectures), zips it as SwiftPM's own `swift-build-prebuilts`
does, and signs the manifest with a key made here (`~/Scratch/swift-syntax-prebuilts.noindex/signing`; SwiftPM refuses it unless told to
trust its certificate). `swift build $(Tools/swift-syntax-prebuilt flags) …` uses it; without one for the compiler in use `flags` prints
nothing on stdout, and swift-syntax is compiled as ever. Unwrap's `mise run build`/`test` and `Tools/bulk-tests` pass the options themselves.
`install` sets Xcode's defaults instead (every project on this Mac; set on the M1 Max on 2026-12-27), `uninstall` deletes them. Xcode doesn't look at swift.org
meanwhile, so `status` does, and `Tools/doctor` says when there's an official one for the compiler in use: then `uninstall`. `build` again after each Xcode or swift-syntax update. Measured
on the M1 Max (`LESSONS.md`, 2026-12-27): NativeCab's clean release build with tests 233 → 118 s, debug 47 → 39 s; Unwrap's clean Debug
build 66 → 56 s, the app alone 15.9 → 13.8 s. Not used in Bytes itself: its macro tests also use the library, and SwiftPM doesn't mix the two.

**`Tools/untracked [--timeout S] [--keep DIR] -- COMMAND ARGS`** — runs COMMAND as a launchd job (`launchctl submit`,
a unique label, removed after), outside this provenance-tracked process tree: in a tracked process (anything started
from a downloaded terminal) the kernel owns `com.apple.provenance` on what it creates, so a restored value never reads
back. Same directory, environment (applied to COMMAND only, never to the job's own shell), umask, and soft descriptor
limit; launchd's lower scheduling priority stays (`ps -o pri` 20 against 31). stdout and stderr stream back through
files; the command's exit status is the tool's. The job's own files are written with umask 077 whatever the caller's
(COMMAND still gets the caller's), and a job launchd can't start fails the run after 5 s with launchd's exit status.
The job watches the tool's PID: if the tool is killed outright, it stops COMMAND's process group, deletes the job's
directory (a copy of the caller's environment; not `--keep`'s), and removes itself (a job launchd never starts fails the run after 5 s instead); if the job's wrapper is killed
outright, launchd's restart of it stops the first one's command (its PID and start, written by its launcher before it
execs; `ps` must put the start at most 10 s before that and not after, so a reused PID is left alone) and removes the
job. A reused `--keep DIR` runs the command again (the last
run's status is cleared first). `Tools/untracked -- swift test --package-path NativeZipArchive --filter
restoresALinksAttributes` checks the read-back that `SystemAttributes.isProvenanceTracked` skips (the test prints which
branch ran).

**`Tools/socket-ceiling [--pairs N] [--bytes SIZE] [--write SIZE] [--buffer SIZE] [--unix] [--runs N]`** — the
kernel's local-socket throughput with blocking C sockets on plain threads (loopback TCP or a Unix socketpair):
the ceiling to compare networking benchmarks against (SocketStream's transfers reach most of it). TSV: `pairs`,
`bytes` (received in total, exact; SIZE suffixes are powers of 1024), `ms`, `GB_per_s` (10^9 bytes a second). It
raises the soft descriptor limit for its pairs (2 a pair, plus a listener over TCP), counting descriptors already
open; macOS allows a process only 25 descriptors when its soft limit is 26 to 50, so it steps over that range, and
with a hard limit there runs only what fits in 25 (10 TCP pairs, 11 with `--unix`, with only stdio open) and refuses
more with the reason. A failed socket call exits 2.

**`Tools/cpu-probe freq | insn [NAME...] | latency [SIZE...] | bandwidth read|store [--bytes SIZE] [THREADS...]`** — what
one core of this Mac can do, in C and inline assembly: the P-core clock (a dependent scalar `add` chain), instruction
latency and throughput in cycles (one dependent chain; 16 independent ones; NAME selects the row it names exactly,
ignoring case, `insn pmull`, else every row whose name or id contains it, `insn ld4`, `insn tbl`; one that selects
nothing exits 1, an empty one 2), load-to-use latency by working set (random pointer chase over 128-byte lines), and
read/store bandwidth by thread count. SIZE: digits, an optional fraction, an optional K/M/G (no sign, space, hex, or
exponent), from 128 bytes, with what it allocates (latency: the size and a 1/16 order array; bandwidth: every thread's
buffer) at most half of `hw.memsize` (`CPU_PROBE_MEMORY_BYTES` stands in for it, for the checks). The cost model behind
"a 4-register `tbl` is 3 vector slots" or "two cores saturate memory"; run it on a new machine before reasoning about
its micro-op costs. The M1 Max's numbers: `Bytes/Benchmarks/RESULTS.md`, "What the cores can do".

**`Tools/probe machine|insn|core|mem|sys|bytes|all|summary|compare|steps`** — what a Mac's cores, memory, and kernel can do, measured the same
way on any Apple silicon Mac (M1–M5) so machines compare row by row: `insn` (latency from one dependent chain,
throughput from 8/16/24 chains, cycles from a dependent-`add` calibration next to each instruction, medians of 3 runs;
instructions the chip lacks skipped by `FEAT_*` sysctl), `core` (instructions started per cycle by kind and in mixes,
the mispredict penalty, and how many instructions, rename registers, loads, and stores stay in flight while two DRAM
misses overlap, with pointers scrambled so the data prefetcher can't chase them), `mem` (pointer-chase latency per 128-byte line, one-thread
bandwidth, read bandwidth by thread count), `sys` (ns for some 45 system calls: files, memory, sockets, kqueue, threads, processes;
trips and GB/s over loopback: compares versions of macOS too), `bytes` (BytesProbe: CRC-32/Adler-32 by size, parallel DEFLATE by lane
count, decoder segments at every lane count; needs `Tools/corpus fetch`). `Tools/probe all` writes one TSV per table to
`~/Scratch/probes/CHIP-DATE/` (about 2 minutes), with `summary.tsv`, the headline figures; `Tools/probe summary A B`
prints those figures for several sets side by side, `Tools/probe compare A B` every row with ratios.
Reference sets in `Tools/probes/results/` (`M3-Ultra-2026-11-20`; `M3-Ultra-2026-11-29` is the newer one, with `extra/`'s
`tbl`/`tbx` reruns and `cpu-probe` tables); method and pitfalls in `Tools/probes/README.md`. Run on an idle Mac on AC
power (`machine.tsv` records load and power).

**`Tools/toolchain …`** — non-Xcode toolchains: `list`, `install`, `register`, and running commands,
programs (`--runtime`), and tests (`test`) with one. See Toolchains below.

**`Tools/test-data [fetch [SET...]|path [SET]|list]`** — test and benchmark files that aren't checked in, in
`TestData/SET/` at the repository root (ignored by git). Run `Tools/test-data fetch` on a fresh clone (exit 1 if any
set failed); `fetch SET` also fetches the sets SET's generator reads. Tests that need a missing set fail saying which
`fetch` to run. Two kinds of set:
- **Downloaded**, pinned to a revision and checked by SHA-256: `swift-binary-parsing` (its PNG, QOI, ELF, PCAPNG,
  and binary plist samples, read by BinaryParsingComparison after its own `Data/`), `wycheproof` (C2SP's AEAD,
  AES-CBC, HMAC, HKDF, ECDSA, and ECDH vectors, for BytesCrypto), `rfc8448` (TLS 1.3's example handshake traces, for the key
  schedule and record tests), `rfc9180` (HPKE's test vectors), `c-references` (the lzfse and libzbitmap sources
  BytesCompression's LZFSE, LZVN, and LZBITMAP coders were compared against; not built now:
  BytesCompression/Benchmarks/RESULTS-lz4-lzfse.md and RESULTS-lzbitmap.md say how to add them back as targets; and
  brotli v1.2.1, whose quality 1 BytesCompression's `BrotliFragmentEncoder` ports).
  Repository snapshots (`*.unpack.tar.gz`) are unpacked into a staging directory and swapped in; their `.unpacked`
  marker records every file's SHA-256, and a set that no longer matches it (a file deleted or edited, or left over
  from an older pin) is unpacked again. A download's file name is a path inside its set (`sub/dir/name`, spaces
  allowed as the line's last field; `.`, `..`, empty parts, tabs, and a leading `/` fail the set), and a set of many
  files keeps its lines in a file named in `DOWNLOAD_LISTS` (`rar-samples-downloads`: 1,068 lines in
  `Tools/test-data-generators/rar-samples/downloads.txt`). Every set's files are checked in one Perl process, so a
  fetch with nothing to do takes about a second (a set of several GB longer: it hashes them, `rar-corpora` 10 s).
  Also downloaded: `rar-reference-sources` (the unrar and 7-Zip sources `rar-references` builds),
  `rar-samples-downloads` (what `rar-samples` is made of), and `rar-corpora` (3.4 GB of real RAR archives for
  benchmarks: Zenodo's RAR 5 solid and 7-volume sets and RAR 2.9 archives, DEF CON 33's soundtracks, at
  `zenodo-rar5-solid/…`, `defcon33/…`). Sets in `ON_REQUEST` (`rar-corpora`) are left out of a `fetch` that names no
  set, with a note; named, they're fetched like any other.
- **Seeds**: `TESTDATA_SEEDS=DIR[:DIR…]` names directories holding copies of downloads (the collection a set was
  gathered in), so a fetch copies instead of downloading: a file is looked for at `SEED/SET/FILE`, `SEED/FILE`, and
  `SEED/BASENAME`, then by SHA-256 among every file under the seeds (hashed once per set, only when the paths missed),
  copied with `cp -c` (a clone on the same APFS volume) into the download staging and checked like a download. Seeds
  are only read. Example: `TESTDATA_SEEDS=~/Scratch/collection.noindex Tools/test-data fetch rar-samples rar-corpora`
  copies whatever the collection holds and downloads the rest.
- **Generated** by a checked-in script, run with an empty staging directory as its argument that then replaces the
  set. `GENERATED`'s third column names the sets a generator reads, its fourth the tools whose resolved paths and
  versions are part of its hash (lz4; xz and zstd, each with Homebrew's library that it and Python's lzma and zstd
  modules load (liblzma, libzstd); python3; openssl; clang; macos, by product and build version; `TESTDATA_HOMEBREW_DIR`
  replaces Homebrew's prefix, for tests). Generators run with a fixed PATH (Homebrew's bin, then `/usr/bin:/bin:/usr/sbin:/sbin`;
  `TESTDATA_GENERATOR_PATH` replaces it), so a fetch from launchd or `env -i` runs the same tools and computes the same
  hashes. A set is made again when any file in the script's directory, its input sets (their pins and markers, or
  stamps), those tools, or `Tools/lib/testdata.sh` change: `swift-help-lz4` (`BinaryParsingComparison/TestDataGenerators`:
  swift-binary-parsing's `ELF/swift-help` through `lz4 -9`; lz4 1.11.1 made the benchmarked file byte for
  byte; 1.12 writes other blocks unless told `-B7 -BI`, and the script warns when a version's differs), `nativezip-formats` and `nativezip-lzma`
  (`NativeZipArchive/Tests/NativeZipTests/Fixtures/{formats,lzma}`, read through the tests' `testDataFile`). `nativeaea-synthetic`
  (`NativeAEA/Benchmarks/Fixtures`: an Xcode-like Apple Archive stream in a signed `aea` container, about 1 GB;
  the signature differs each time, the archived files don't). `archive-coverage` (`Disk/Fixtures/archive-coverage`,
  about 100 MB, 20 s): one deterministic tree with every case an extraction meets (2,000 small files, large ones, 24
  levels, 255-byte and NFC/NFD names, every kind of symbolic link, hard links, extended attributes and resource forks,
  ACLs, special modes, flags, APFS-compressed files), archived by `aa` (plain and six codecs), `aea` (profiles 0–5,
  test keys beside them), `ditto -c -k --sequesterRsrc`, and `zip -y`, plus case-colliding names (from a small
  case-sensitive disk image it attaches and detaches); with manifests (`source.json`, `aa.json`, `ditto.json`, …) of
  what `aa extract` and `ditto -x -k` made of each at generation time, read by DiskTestSupport's `TreeManifest`, so
  tests compare NativeAEA's and NativeZip's extractions item by item without running Apple's tools. When
  a generated file is what benchmarks measure, the generator checks its SHA-256 against the measured one.
  `rar-references` (`Tools/test-data-generators/rar-references`, about a minute): unrar 7.30 beta 2 and 7-Zip 26.06
  with its RAR codecs (Homebrew's 7zz has none), built from their pinned tarballs with Xcode's clang, as
  `TestData/rar-references/unrar` and `7zz`: reference decoders for verdicts and timing, never linked into a package.
  `rar-samples` (`Tools/test-data-generators/rar-samples`, about 50 s): 1,208 small RAR samples (47 MB; anything over
  50 MB is in `rar-corpora`) from 13 projects' test suites (libarchive, junrar, rarfile, 7-Zip-JBinding,
  SharpCompress, unrar.rs, …) and DEF CON 31, at `SET/FILE` as its `MANIFEST.tsv` lists them: cloned from
  `rar-samples-downloads` or derived (uudecoded, uncompressed, byte arrays from libarchive's C sources, ClamAV's XOR
  undone), each checked by SHA-256, nothing else in the tree. With `passwords.tsv` (archive, password; every volume
  listed, one row per password where entries differ) and the reference unrar's manifests, made at generation time:
  `reference/unrar-t.tsv` (each sample without a password and with each of its passwords: unrar t's exit status and
  name, the listing's Details line, its messages) and `reference/unrar-files.tsv` (every entry `unrar lt` lists: size,
  packed size, UTC mtime, attributes, CRC32 or BLAKE2, host, compression, flags, link target, and the entry's `unrar t`
  result); formats in `make-samples.sh`.

Don't check in archives, images, or other test binaries: add a download line or a generator to the script.
Scripts that write test data source `Tools/lib/testdata.sh` and call `in_testdata PATH` before every write or
delete. It resolves `..` and symbolic links, and refuses anything outside `TestData/`, a symbolic link as the last
component, a dangling link anywhere in the path, and a `TestData` that is itself a link unless `TESTDATA_ALLOW_LINK=1`.
Python generators have the same check (`in_testdata` in each). Temporary work goes inside the output directory too
(`OUTPUT/.work`). Downloads, unpacking, and generation happen in staging beside the sets
(`.SET.download|unpack|generate.XXXXXX`; `.SET.old.XXXXXX` holds a set being replaced), each with an `.owner` file
naming the fetch that made it (PID and start time, read in C and UTC by `process_start`, so fetches in different time
zones or locales recognise each other; written under a temporary name and renamed in): a fetch interrupted with INT,
TERM, HUP, or QUIT (signals during its cleanup are ignored) puts back an old set whose place is empty (a directory with nothing in it, or nothing at all;
a link or file there keeps the old copy, with an error) and removes its staging; one killed outright leaves them, `list` shows them as `(staging)` rows, and the next `fetch`
reclaims them, restoring an orphaned old set first. Two fetches racing on one set both succeed, and the last one's
set wins. A fetch removing staging first renames it `.….trash.PID.START` (so of several sweeping one leftover, one
removes it and says so); `list` reports one being removed, and a trash whose fetch is gone is removed by the next.
Staging a plain `rm -rf` can't remove gets what stops it cleared, never following a link and never touching a file
that may be someone else's: flags (uchg, uappnd), ACLs, and modes of directories and of files whose every link is
inside, only on its own volume (`rm -x`, `find -x`, and every change only to an entry on the staging directory's
device, or, for one an ACL hides from `lstat`, on its file system by `statfs`: a mount point is never changed, whatever
path reaches it); directories hidden by their ACL (`deny readsecurity`) are unhidden, hidden files and links only
unlinked (which works where deleting them is allowed). A staging or trash name that isn't a directory (a file or a link,
hidden or not) is left alone and not listed. On HFS+, where `link(2)` works on a directory without privilege and even a
plain `rm` would follow one out of TestData, a leftover is refused before any `rm` unless every directory in it has one
link and can be checked. Volumes mounted at or inside a leftover (disk images and network shares alike, matched by
device and file id, not by path spelling) are unmounted (`umount -f`), and their images detached (`hdiutil`, never `diskutil`) unless another volume of the
image is mounted elsewhere; neither is claimed unless it worked, and a leftover that is itself a mount point it can't
unmount is refused. What stays, the fetch reports, and goes on.
(`Tools/corpus` is the compression corpus, in `~/Scratch/corpus.noindex` (`EXPERIMENTS_CORPUS`), every Silesia file
pinned by SHA-256; `web/SOURCE` records the macOS its web files came from and must list every web file this Mac would
copy (a missing line counts as damage and brings a fresh copy), and web files found without one are recorded as they
are, not replaced; an interrupted fetch (INT, TERM, HUP, QUIT) removes its temporary directory and web/'s partial
copies, and a killed fetch's `.silesia.*` directory is removed by the next fetch, and `list` shows it as
`(temporary)`.)

## Toolchains

Xcode's toolchain is the default. Others (swift.org snapshots, unmerged-PR builds) are installed in
`~/Library/Developer/Toolchains`, selected with `TOOLCHAINS=<bundle id>` (xcrun, `swift build`, and every
Tool honor it), and never on PATH (the shell profile doesn't add them).

- **Registry:** `Tools/toolchains.json` lists the toolchains the experiments need: how to install each
  (`{"swiftly": SPEC}` for releases and snapshots; `{"url": TARBALL}` for what swiftly can't install, like PR
  builds from `download.swift.org/tmp/pull-request/<PR>/<build>/xcode/swift-PR-<PR>-<build>-osx.tar.gz`, which
  extract into `~/Library/Developer/Toolchains` and **expire**) and, once installed, its directory and
  bundle id. A package needing one names it in `PACKAGE/.swift-toolchain` (SocketStream: `pr-91981`).
- **swiftly is installed without shell integration** (no PATH proxies, no `swiftly use` in effect): use it only to
  install and remove specific open-source toolchains (`swiftly install 6.3`, `swiftly install main-snapshot-2026-11-20`;
  through a registry entry, `{"swiftly": SPEC}` and `Tools/toolchain install NAME`, which never passes `--use`), then
  call them manually: `TOOLCHAINS=<bundle id>` or `Tools/toolchain NAME -- …`. Never `swiftly use` or `swiftly run`,
  which would change what the shell's `swift` is.
- **Clean up toolchains no longer used**, as part of finishing the work that installed them: `Tools/toolchain list`
  shows what each package uses (`used by`, from the `.swift-toolchain` files); remove an unused one with `swiftly
  uninstall SPEC` (swiftly's) or by deleting its directory (a downloaded PR build), and drop its registry entry. Ask the
  user before removing a toolchain this work didn't install.
- **`Tools/toolchain list`** shows each entry (installed or missing, used by which packages), plus
  unregistered installed toolchains and broken links (a `swift-latest` symlink to a deleted snapshot is
  typical). No field is empty: `-` stands for none. `Tools/doctor` reports the same problems, and which packages lack the
  SwiftPM mirror that their branch of swift-argument-parser needs (`packages` rows; `NativeArchives/ARCHITECTURE.md`).
- **Installing:** `Tools/toolchain install NAME` (swiftly, or download, check, and extract; PR builds are
  ~3 GB: ask the user first). A tarball is checked against the entry's optional `"sha256"` (`register NAME --url URL
  --sha256 SUM`) and refused before extraction if any path is outside `Library/Developer/Toolchains` or has a `..`
  component. It records the installed directory and bundle id; `register` checks `--path` before writing the registry,
  and a `toolchains.json` that isn't valid JSON of the registry's shape (entries and installs as objects, their fields
  as strings) stops every command (exit 2). `EXPERIMENTS_SYSTEM_TOOLCHAINS` replaces `/Library/Developer/Toolchains`
  (for tests). When you install one by
  hand, remember it: `Tools/toolchain register NAME --url URL --path ~/Library/Developer/Toolchains/X.xctoolchain`.
  If a PR build's URL has expired, probe newer build numbers of the same PR (`curl -sI …/<PR>/<n>/…`),
  then register the new one.
- **Using one:** NAME is a registry name, a package directory (its `.swift-toolchain`), or an installed
  toolchain's name, bundle id, or alias. Exact matches win over substrings, and a link such as `swift-latest` counts
  as the toolchain it points to; a registered toolchain that isn't installed exits 2. `Tools/toolchain NAME test`
  builds release (`--debug` for debug); tests import modules plainly, so no `-enable-testing`.
  ```sh
  eval "$(Tools/toolchain SocketStream env)"     # TOOLCHAINS, TOOLCHAIN, TOOLCHAIN_RUNTIME
  Tools/toolchain SocketStream -- swift run --package-path SocketStream -c release socket-stream
  Tools/toolchain SocketStream -- swift package --package-path SocketStream --disable-sandbox benchmark
  Tools/toolchain SocketStream test             # tests against the toolchain's runtime
  Tools/toolchain pr-91981 -- Tools/loops --target Bytes BytesBase64 encodeBlocks   # codegen with another compiler
  ```
- **The toolchain's runtime:** code using APIs newer than the OS's Concurrency/stdlib must load the
  toolchain's runtime. `swift test` and the benchmark plugin replace `DYLD_LIBRARY_PATH` for the processes
  they start, so executables embed it (`-Xlinker -dyld_env -Xlinker DYLD_LIBRARY_PATH=…`), computed in
  Package.swift from `TOOLCHAIN_RUNTIME` or `TOOLCHAINS` (see SocketStream/Package.swift: no path is
  hardcoded); tests run through `Tools/toolchain NAME test`, which drives `swiftpm-testing-helper` itself.

## Linux: `Tools/linux` and Apple's `container`

Swift on Linux arm64, in lightweight VMs from Apple's `container` (`brew install container`; `container system start
--enable-kernel-install` once per boot: `Tools/doctor` says whether it's running). The images are swift.org's
official ones, always `linux/arm64`, on the newest Ubuntu that has one: `swift:X.Y.Z-resolute` (Ubuntu 26.04, the
whole toolchain) to build, test, and run in Linux; `swift:X.Y.Z-resolute-slim` (only the runtime) to run what was
built. `--distro noble` and the like pick another.

```sh
Tools/linux image [--slim]                       # the image for Xcode's compiler (pulls nothing)
Tools/linux image --tools                        # the tools image `swift` and `shell` use (built on demand)
Tools/linux swift Bytes build --target BytesBase64   # swift build/test/run/package in the tools image
Tools/linux shell Bytes                          # bash in the tools image, in the package
Tools/linux sdk                                  # install the matching static Linux SDK (once)
bin="$(Tools/linux cross PACKAGE -c release)"    # build on the Mac for aarch64-swift-linux-musl: prints the bin path
Tools/linux exec "$bin/PROGRAM" ARGS             # run a Linux program in the slim image
Tools/linux list                                 # what Linux work left, current or stale, with sizes
Tools/linux prune [--dry-run] [--all]            # remove the stale items (--all: everything)
```

- **The compiler decides the image.** `--toolchain NAME` (a `Tools/toolchains.json` name), else the package's
  `.swift-toolchain`, else Xcode's. A release uses the image of its version; swift.org has none for Xcode's compiler
  when Apple's is a patch ahead (Xcode's 6.4.4 against swift.org's 6.4.3), so the newest image of the same X.Y at or
  below it, with a note.
- **The newest base**: of that patch's images, the newest Ubuntu's, in the order of Ubuntu's own release list
  (`changelogs.ubuntu.com/meta-release`, remembered a day in `~/Scratch/tools-cache.noindex/ubuntu-releases.txt`, a
  built-in list when unreachable), so a new Ubuntu is used once swift.org publishes images for it, and one without
  images (26.10, `stonking`, in 2026-12) or Debian's (`trixie`) is never picked. The compiler's patch comes before a
  newer base. The choice is remembered a day (`linux-images.tsv` beside it); with Docker Hub unreachable, the best
  image already pulled, with a note. Snapshot toolchains (`main`, `release-6.5`) use the latest nightly the same way,
  `swiftlang/swift:nightly-main-ubuntu-resolute`/`nightly-6.5.x-ubuntu-resolute` (the newer bases' naming; older
  ones are `nightly-main-noble`), not the snapshot's own date.
- **The tools image** (`swift`, `shell`): the full image plus what tests and benchmarks need that it lacks, from
  `Tools/lib/linux-tools.Containerfile`: the reference libraries' headers (`libbz2-dev`, `libdeflate-dev`,
  `libxxhash-dev`: Ubuntu's libzstd doesn't export `ZSTD_XXH64`) and the command-line tools tests compare with or make
  fixtures with (`zip`, `unzip`, `bsdtar`, `cpio`, `xz`, `bzip2`, `zstd`, `brotli`, `openssl`). It's named
  `experiments-swift:<full tag>-tools-<hash of the Containerfile>`, so editing the file makes a new one, and built
  locally on first use (`container build`, about 45 s; the builder is started with the same DNS as the VMs and stopped
  after, unless it was already running). `--image` uses the image given and builds nothing.
- **Building in the image** (`swift`): the Experiments directory and the package are mounted at their own paths
  (so diagnostics' paths are the Mac's, and `../Bytes` dependencies resolve), the build goes to
  `PACKAGE/.build-linux/IMAGE_TAG` (ignored by `.build*/`, kept between runs), and SwiftPM's repository cache to the
  `swift-linux-cache` volume. A volume attaches to one VM at a time, so each run locks one for as long as it lasts
  (`tools-cache.noindex/linux-volumes/NAME.lock`) and takes `swift-linux-cache-2`, `-3`, … when others have the
  first: runs can start together. `--scratch-path` and the target-CPU flags go right after the subcommand.
- **Cross-compiling** (`cross`): the static Linux SDK needs the open-source toolchain of exactly its version, never
  Xcode's, so Xcode's X.Y picks the newest registered `swift-X.Y.N` release (`swift-6.4.3`); `Tools/linux sdk`
  installs that version's SDK from swift.org with its published checksum. The products are static (musl):
  they run in the slim image, or any Linux arm64. Builds go to `PACKAGE/.build-linux/static-VERSION`.
- **Target CPU** (`--cpu`): `apple-m1` by default, as arm64 macOS builds assume, so Linux and macOS code compare like
  for like; `native` for this Mac's (`apple-m3`); `generic` for Linux's armv8-a baseline. Bytes' default traits
  need it: the baseline has no CRC, AES, or DotProd, so `CBytesCRC`'s header leaves out what `HardwareCRC` code calls.
- **Resources** (measured below): builds and shells get every CPU up to 16, and 8 GB (at most a quarter of the Mac's memory);
  `exec` gets every CPU and 8 GB. `--cpus`/`--memory` change them. Two packages are tested faster side by side than in turn.
- **DNS:** the container network's resolver forwards to the Mac's, and a loopback proxy such as Cloudflare WARP's
  (127.0.2.2, this Mac's) doesn't answer it: every lookup in the VM fails ("Could not resolve host"). When all the
  Mac's resolvers are loopback, the tool passes `--dns $EXPERIMENTS_LINUX_DNS` (default 1.1.1.1); `--dns` overrides.
- **Cleaning up** (`list`, `prune`): Linux work leaves swift.org's images (1.3 GB of layers each, about 4 GB unpacked,
  freed with the image), the tools images built on them (stale once the Containerfile or the base changes), the
  image builder (`container builder`, stopped after a build: listed as stale to delete, or "in use?" while running,
  which `prune` leaves alone), each package's `.build-linux/<tag>` and `static-<version>` (1–1.5 GB for Bytes), static
  Linux SDKs (1 GB per version), the `swift-linux-cache` volume, the lookups in `tools-cache.noindex`, and any
  container a killed run left. `Tools/linux list` shows each with its size and status: *current* (what the tool would
  use now, for Xcode's compiler or an installed registered toolchain), *stale* (an older image, base, or version),
  *custom* (a build directory named by `--scratch-path`), *running* or *stopped*. Build directories come from the
  Experiments directory, `~/Scratch`'s packages (three levels down), and `linux-builds.txt` (every directory `swift`
  and `cross` used). `Tools/linux prune` removes the stale items and stopped containers; `--dry-run` says what it
  would; `--all` also removes the current ones, custom builds in a `.build-linux`, the volume, and the caches (a full
  reset). It never stops a running container or deletes a directory outside a `.build-linux`; other images (say
  `ubuntu:24.04`) and SDKs (wasm) aren't its own and aren't listed. `Tools/doctor` notes stale items and running
  containers.

The repository's packages are macOS-first: what fails on Linux is code, not the tool. As of 2026-12-27 these build and pass their
tests on Linux: Bytes (its three builds were checked on 2026-12-13, the default one since), BytesCompression, HTTPBytes with
WebSocket and WebTransport, Disk, MQTT, NativeArchives, and every archive package. Tests comparing with Apple-only references are skipped
there by name (`.appleReference(…)`). `unwrap` and `nunzip` build and run (`Tools/linux swift NativeArchives build --product
unwrap`; Disk's Linux layer: `Disk/ARCHITECTURE.md` §10), extracting the same trees as on macOS. macOS only: swurl, swerf, swing,
BytesSockets, `SecretScan`, and Bytes' benchmarks. `swift test` builds every target first, so one that
doesn't compile on Linux stops the package's tests (the benchmarks, packages of their own since 2026-12-27, don't). For a module's whole error list at once, add `--disable-index-store
-Xswiftc -wmo` to the `build` (after one normal build of the dependencies); it writes `.o` files into the repository
root, to delete after. The full `resolute` image has OpenSSL 3.5.5 and Mozilla's CA bundle, and no `python3`:
tests that need more say so and are skipped.

Building swift-syntax from source in release (`swift build -c release --target BytesMacros
--disable-experimental-prebuilts` in Bytes, clean, in the full image), 2026-12-13, M3 Ultra (32 cores, 256 GB):

| CPUs | Memory | Build | Peak memory |
|---:|---:|---:|---:|
| 16 | 16 GB | 193.5 s | 6.1 GB |
| 32 | 32 GB | 195.0 s | 6.4 GB |
| 16 | 8 GB | 194.8 s | 6.1 GB |
| 32 | 12 GB | 189.5 s | 6.4 GB |
| 8 | 8 GB | 195.3 s | 5.5 GB |
| the Mac (Xcode's 6.4.4) | | 137.4 s | |

The release build is a chain of whole-module compiles, so neither CPUs past 8 nor memory past its peak changed it.
The debug build of the same (`-c debug`), which compiles files in parallel: 15.8 s with 8 CPUs, 13.5 s with 16,
12.8 s with 32, peaking under 5 GB. More memory than the peak buys nothing, whatever the Mac has. Linux in the VM was ~40% slower than the Mac on the release build (a different compiler
build and C library as well as the VM). The build directory on the Mac's disk through the mount costs nothing: a
debug BytesCrypto build took 11.14 s there and 11.15 s on the container's own disk; a no-op rebuild takes 3 s.

The same on the M1 Max (8 + 2 cores, 64 GB), 2026-12-27, `container` 1.8.0, Swift 6.4.4:

| Work, clean | 10 CPUs | 8 CPUs | 6 CPUs | 4 CPUs | Peak memory |
|---|---:|---:|---:|---:|---:|
| BytesQUIC, debug | 17.1 s | 17.0 s | 17.5 s | 19.5 s | |
| BytesQUIC, release | 100.7 s | 98.5 s | 100.3 s | | 4.1 GB |
| HTTPBytes, `--build-tests` (the Mac itself: 38.5 s) | 48.4 s | 45.0 s | 46.9 s | | 3.8 GB |
| Bytes' tests, built already | 79.5 s | 93.1 s | | | 0.9 GB |

- **Builds don't tell 6, 8, and 10 CPUs apart; tests want them all.** Hence every CPU.
- **Memory:** the debug build took 17.0, 17.2, and 17.8 s with 16, 8, and 4 GB; with 8 CPUs, Bytes' tests 85.6 and 91.5 s with 8 GB against
  93.1 s with 16. The largest peak seen on either Mac is 6.4 GB. Hence 8 GB, which leaves room for two containers.
- **Two packages side by side** took 63 s for both (65 s with half of the CPUs each), 47 s each in turn: start two.
- **The mount** costs a build nothing (17.0 s against 18.3 s on the container's own disk) but dependencies' first checkout does: 12.8 s
  against 1.8 s, once a build folder. A container starts in 0.9 s, and a build with nothing to do takes 2.5–3.4 s.

Checked end to end with a scratch package using BytesBase64 (`~/Scratch/linux-swift.noindex/base64-probe`: 306
round trips against Foundation's Base64, then 64 MiB each way): `Tools/linux swift … run -c release` in the full
image; its dynamically linked program in the slim image (plain `ubuntu:24.04` lacks `libswiftCore.so`); and `cross`
(15 s, a 50 MB static ELF) in the slim image and plain Ubuntu alike. Its throughput on Linux was a fraction of the
Mac's (encode ~1.3 GiB/s against 7.0, decode ~3.9 against 8.2) in every build; not yet explained.

## Swift's LLVM vs Homebrew's

There are two different LLVMs on this machine; don't mix up what they tell you.

- **Swift's own LLVM** is linked into `swiftc`: Apple's fork in Xcode (`xcrun clang --version` → "Apple
  clang 21 / clang-2100.x" for Swift 6.4), swiftlang/llvm-project in swift.org and PR toolchains. What it
  did is what you ship. Ask it with `-save-optimization-record*` (Tools/remarks), `-emit-ir`, `-S`, and
  `-Xllvm` options it recognizes (`-sil-print-*`, `-debug-only` doesn't work in release builds). Neither
  Xcode nor swift.org toolchains ship `opt` or `llvm-mca`.
- **Homebrew's `llvm`** (`brew install llvm`; keg-only at `$(brew --prefix llvm)/bin`, not on PATH; found by
  `llvm_bin` in `Tools/lib/common.sh`) is upstream and newer: `llvm-mca`, `opt`, `llc`, `llvm-mc`,
  `llvm-exegesis`, `llvm-remarkutil`. Use it for what Swift lacks: `llvm-mca` on Swift's assembly is fine
  (it's just ARM64). Running brew `opt` on Swift IR (`-emit-ir -Xfrontend -disable-llvm-optzns`, then `opt
  -passes='default<O3>' -pass-remarks-output=r.yaml`) is an **approximation**: a different LLVM, without
  Swift's pass pipeline and LLVM-level Swift passes. Good for experiments ("would this IR vectorize if…");
  confirm with Swift's remarks.
- Other Swift toolchains embed their own swiftlang/llvm-project LLVM (`Tools/toolchain list` shows each
  one's version): compare codegen across them with `Tools/toolchain NAME -- Tools/loops …`.

## Compiler flags worth knowing

| Flag | Use |
|---|---|
| `-emit-sil`, `-emit-ir`, `-S` | optimized SIL / IR / assembly (via `Tools/swiftc-target` for packages) |
| `-Xfrontend -disable-llvm-optzns` | IR before LLVM optimization (for `opt` experiments) |
| `-save-optimization-record=yaml -save-optimization-record-path P -save-optimization-record-passes R` | LLVM remarks from Swift's LLVM |
| `-Xllvm -sil-print-function=MANGLED -Xllvm -sil-print-all` | SIL after every pass, one function |
| `-Xllvm -sil-disable-pass=NAME` | bisect which SIL pass causes a change |
| `-Xfrontend -disable-type-layout`, `-Xfrontend -disable-aggressive-reg2mem` | IRGen experiments (type-layout lowering vs value witnesses; `swiftc -frontend -help-hidden` lists more) |
| `-module-name X` | needed when compiling a file alone repeatedly: otherwise the module is named after the output file and mangled names change |
## macOS tools: what's useful for this

| Tool | Verdict |
|---|---|
| `objdump` (`xcrun objdump`, LLVM's) | The workhorse: `-d --no-show-raw-insn --symbolize-operands` (branch targets as `<L0>` labels, so loops are visible), `--disassemble-symbols=MANGLED`, `-r` for relocations (call targets in `.o`). Lines start with spaces then a tab. |
| `otool -tV` | Resolves stub calls in linked binaries ("symbol stub for: _swift_retain"); `otool -h` for the file type (1 = object). |
| `nm` | `--defined-only` (double dash with Xcode's nm), `T`/`t` text symbols. Demangle with `xcrun swift-demangle --simplified`. |
| `lldb --batch` | Breakpoint counting (Tools/runtime-count), `disassemble -n`, register reads. Breakpoints perturb timing. |
| `sample` | Quick per-thread stacks of a live process (Tools/sample-top). |
| `xctrace` / Instruments | See below. Useful: CPU Counters, Time Profiler, Allocations, Swift Tasks/Actors/Executors, System Call Trace. Since 27.3, `xctrace show` prints call trees, summaries, lists, annotated source, and object graphs (text, Markdown, JSON), and `xctrace triage` reports hangs. Processor Trace: unsupported on M3 Ultra ("does not have a CPU that supports Processor Trace"). |
| `dsymutil` | Makes the dSYM `xctrace symbolicate` reads (27.3 already names functions from the objects' debug info while they exist). |
| DTrace, `fs_usage`, `powermetrics` | Need sudo; DTrace can't see system libraries with SIP on. Avoid. |

### xctrace

- `xctrace list templates`; `xctrace record --template T --show-recording-options` prints a template's
  options as JSON; change them with jq and pass `--recording-options FILE`.
- Every recording leaves its raw data in the user's temporary directory (`instruments??????.ktrace`, up to gigabytes; `TMPDIR` doesn't move it). The Tools record through
  `record_trace` (`lib/common.sh`), which keeps it in their scratch directory; by hand, remove it afterwards.
- CPU Counters modes are defined in `$(xcode-select -p)/../SharedFrameworks/RecountDT.framework/Versions/A/
  Resources/Analysis/{bottleneck,characteristics,metrics}.json`; select one with
  `.["CPU Counters"].selectedCountingMode = {analysisMode, countingMode}`. Bottleneck modes put weights in
  table `MetricAggregationForThread`; count modes put counts in `MetricTableForThread`.
- Export: `xctrace export --input T --toc` lists tables; `--xpath '/trace-toc/run[@number="1"]/data/
  table[@schema="NAME"]'` exports one as XML. Repeated values are written once with `id` and later as
  `ref`: convert with `yq -p xml -o json` and resolve `"+@ref"` against `"+@id"` in jq (the `resolve`
  snippet in `Tools/counters`). Allocations data is under `tracks/track[@name="Allocations"]/details/
  detail[@name="Statistics"|"Allocations List"]` instead, as XML attributes. The table of contents' `<device>` now
  carries the CPU layout (`<cpu core-count="32"><core-type name="Performance" count="24"/>…`; Apple's notes call it
  `cpu-cores`).

#### xctrace 27.3 (Xcode 27.3, 27C47)

Every command's options, from `xctrace help COMMAND` (the release notes are a summary):

| Command | What | Options |
|---|---|---|
| `record` | record a template | `--output`, `--append-run`, `--run-name`, `--template`, `--device`, `--instrument`, `--time-limit`, `--window` (keep only the last DURATION), `--package`, `--all-processes`/`--attach PID\|NAME`/`--launch -- CMD`, `--target-stdin NAME`, `--target-stdout NAME` (`-`: the terminal), `--env VAR=value`, `--notify-tracing-started NAME`, `--no-prompt`, `--recording-options FILE`, `--show-recording-options` (now Allocations, Leaks, VM Tracker too) |
| `import` | a file (`.ktrace`, `.logarchive`, …) into a `.trace` | `--input`, `--output`, `--template`, `--instrument`, `--run-name`, `--package`, `--append-run` |
| `export` | XML (or HAR) | `[TRACE]`/`--input`, `--output`, `--toc` or `--xpath EXPR`, `--har`, and for a non-`.trace` input (imported in memory) `--template`, `--instrument`, `--package` |
| `symbolicate` | rewrite a recording's addresses | `--input`, `--output` (default: in place), `--dsym PATH` (a directory is searched; none: a best effort) |
| `toc` | **new**: static tracks (one per instrument) as a tree with their details (`[calltree]`, `[summary]`, `[list]`, `[object-graph]`, each with its schema and focus destinations), then "Details for dynamic tracks" by shape (`Process`, `Process/Thread`, `CPU`, `Swift Tasks/Swift Task`) | `[TRACE]`/`--input`, `--run`, `--format text\|markdown` |
| `show` | **new**: one detail as text, Markdown, or JSON | `[TRACE]`/`--input`, `--track PATH` (titles joined by `/`: `'Time Profiler'`, `'busy (55691)/Main Thread (0x52769c0)'`), one of `--calltree`/`--summary`/`--list`/`--object-graph NAME`; `--run`, `--time-start`/`--time-end`/`--duration` (ns, us, ms, s), `--format text\|markdown\|json`, `--sort COLUMN` with `--ascending`/`--descending`, `--arrange-columns 'A\|B\|...'`, `--hide-ids`, `--include-backtraces` (lists), `--focus ID` (repeatable: follow a row's focus destination, e.g. `--focus 20840:5 --calltree Subtree`), `--include-source-info` (file:line and `[disassembly]` tags in a call tree), `--hide-heaviest-stack`, `--source ID` with `--source-mode source\|disassembly\|interleave` and `--full-source`, `--function EXPR` (repeatable), `--resolve ID` (a node's symbol descriptor for `prune`/`charge`), `--overview` (columns, weights, functions, filterable columns, focus destinations), `--top-functions`, `--seed ID,...\|all` and `--depth N\|none` (object graphs) |
| `triage` | **new**: a hang report (needs Hangs and Time Profiler: the Time Profiler template has both) | `[TRACE]`/`--input`, `--process PID\|NAME`, `--run`, `--style hangs` (required), `--limit N\|none` (default 10), `--format text\|markdown` |
| `list` | devices, templates, instruments, runs, tracks | `templates --verbose`/`instruments --verbose` (descriptions), **new** `runs --input T [--verbose]` (template, target, duration, end reason; verbose: instruments and their settings, arguments, environment, core layout), **new** `tracks --input T --type SHAPE` (the paths of every track of a dynamic shape, for `--track`) |

`show --function` on a Time Profiler call tree (`--overview` lists them per detail): `separate-by-thread`/`no-…`,
`separate-by-category`, `callees-of`/`callers-of` (`symbol=` a descriptor from `--resolve`, or `library=UUID`),
`hide-system-libraries`, `hide-inlined`, `prune`, `charge`, `flatten-library`, `charge-library`,
`flatten-unknown-library`, `charge-unknown-library`, `flatten-system-libraries`, `charge-system-libraries`,
`flatten-recursion`, `invert-calltree`, `minimum-sample:N`, `minimum-threshold:Weight=25ms` (or `=5%`),
`string-matching:COLUMN=TEXT` (case-insensitive substring; columns `thread`, `process`, `core`, `thread-state`,
`stack`, …) with `match-all`/`match-any`. Summaries take `minimum-value:Count=40`/`maximum-value:Duration=10ms`.

What it does, tried on small recordings (the details are in `LESSONS.md`, 2026-12-11):

- **`show` reads what `export` can't, fast**: a call tree or summary in about 1 s, where the export path's XML through
  yq and jq takes seconds to minutes. JSON nodes are flat, in depth-first order, each with `id`, `name`, `parentIndex`,
  and `columns.COLUMN.{value, formatted}` (weights in ns; a summary's `Count`, durations). Node IDs are stable across
  runs of `show` with the same track, detail, filters, and range: pass `--source`/`--focus` IDs with the same options.
- **Supported details**: Time Profiler's `Profile` call tree (and its per-process and per-thread tracks), System Call
  Trace's summaries and call tree, Swift Tasks' summaries, `Task Creation Calltree` and `Task Forest`, Hangs' list,
  Thread Activity, Filesystem Activity. **Not**: Allocations ("not supported by xctrace show": keep exporting
  `Statistics`/`Allocations List`), and CPU Counters' `Summary: Metrics` prints its averages as
  `-922,337,203,685.4776%` (an overflow): `Tools/counters` keeps its export.
- **Annotated source**: `--source ID` annotates the selected node's samples only: a node of the ordinary call tree
  holds one call path (300 of 896 ms for a function called from two places); a root of `--function
  no-separate-by-thread --function hide-inlined --function invert-calltree` holds all of the function's self time. An
  `[inlined]` node's annotation puts every sample on the first instruction: annotate the function it was inlined into.
- **`--target-stdin`** feeds the file to the program but never closes the pipe: a program reading to end-of-file
  blocks until `--time-limit`, and so does `-` (xctrace's own input). Without the option the launched program's
  standard input is also a pipe that never ends. Not adopted by the Tools: a program that reads its input from
  standard input can't be recorded with `--launch` (give it a file argument).
- `--template NAME` is tried as a path first, case-insensitively: from a directory with an `allocations` file, `--template
  Allocations` fails ("Incompatible Template Error"); give the template's file.
- `record` exit statuses: 0 normally, 54 when `--time-limit` ended the recording, 2 for a failed attach, 55 for a
  `symbolicate` that found no dSYM; `triage` and `show` exit 1 on a missing track or detail (the message on stderr).

## Binary Ninja MCP

Binary Ninja 6 Personal has an MCP server inside the GUI app (HTTP, `http://127.0.0.1:24642/mcp`; start it
in Settings → MCP). The headless stdio server needs Commercial/Ultimate. The user has added it to Claude Code as an
MCP server (2026-11-24): when Binary Ninja is open with its server started at session start, its tools load directly
(`claude mcp list` shows it; agents can call them like any MCP tool), so use them for control-flow graphs, IL, and
cross-references of unfamiliar functions alongside `Tools/loops`/`calls`. If it isn't running when a session starts,
its MCP tools fail to load (ECONNREFUSED); `Tools/bn` talks to it with curl once it is (`Tools/bn status` exits 2 when
no server answers).

75 tools; the useful ones here: `bn_open_item_open`/`close`, `bn_analysis_update_and_wait`,
`bn_function_search`, `bn_function_disassembly`, `bn_function_basic_blocks` (marks back edges),
`bn_function_il` (lifted/llil/mlil/hlil), `bn_memory_read`, cross-references.

Assessment: **complementary, not a replacement for the scripts.** It adds CFGs with back-edge flags,
demangled names everywhere, cross-references and interactive navigation, and its LLIL shows NEON as
intrinsics (`vqtbl3q_s8`, `vzip1q_s8`), which reads well. But some NEON lifts poorly (`usra` unimplemented,
`st2` expanded to scalar stores, lane operations as one statement per lane), HLIL is noisy for vector code,
constant pools in `.o` files read as empty (open linked binaries), it needs the app running, and it can't
assert. Use `Tools/loops` for checks and iteration; open Binary Ninja to understand an unfamiliar function's
control flow. Close what you open: `Tools/bn loop-il` reads all of the IL (pages of 1,000), opens the file as an item of its
own (Binary Ninja opens a file
again even when it's already open) and closes that item at the end, discarding changes and restoring the view that was active. Binary Ninja makes no function at offset 0 of an
object and doesn't resolve jump tables in objects, so `loop-il` can lack a function or a case's IL that `Tools/loops`
lists.

## Homebrew tools and portable scripts

macOS ships BSD userland and old versions; Homebrew adds newer or GNU ones. Detect, don't assume:

| Need | macOS has | Homebrew | Detect |
|---|---|---|---|
| awk | `/usr/bin/awk` and brew's `awk` formula are one-true-awk: no `strtonum`, `gensub`, `\s`, `--version` behaves differently | `gawk` | `command -v gawk` |
| sed | BSD: `sed -i ''`, no `\b`, `\+` | `gnu-sed` → `gsed` | `command -v gsed` |
| date/timeout/numfmt | `date` without `%N`, no `timeout` | `coreutils` → `gdate`, `gtimeout`, `gnumfmt` (g-prefixed) | `command -v gtimeout` |
| JSON | — | `jq` | |
| XML/YAML/TOML/plist→JSON | `plutil`, `xmllint` | `yq` (mikefarah v4: `yq -p xml -o json`, `-p toml`) | `yq --version` mentions mikefarah |
| LLVM tools | not in Xcode | `llvm` (keg-only) | `$(brew --prefix llvm)/bin/llvm-mca` |
| benchmarking commands | — | `hyperfine` | |
| search | `grep` | `ripgrep` → `rg` | `command -v rg` (Claude Code's own `rg` may be a shell function, not a binary) |

The repository's `Brewfile` lists what the Tools and the test-data generators use (llvm, jq, yq, hyperfine, coreutils,
lz4, xz, python, gh, shellcheck). `Tools/doctor` reports `brew bundle check` against it and installs nothing; `brew
bundle --file Brewfile` installs, and that's the user's call. Lint Tools scripts with `shellcheck` (`Tools/.shellcheckrc`
turns off the two false positives every tool would show: computed `source` paths and jq/Perl programs in single quotes).

Prefer Perl (always present) over awk/sed for anything non-trivial; it's what the Tools use. If a script
needs gawk, use `need_gawk` from `Tools/lib/common.sh` and call `$GAWK`.

Script gotchas met on this machine:
- The Bash tool runs zsh: `echo ======` is an expansion error (quote it); globs that don't match are errors;
  unquoted `$flags` isn't word-split (`${=flags}`, or an array).
  Write scripts with a `#!/bin/bash` (3.2!) or `#!/bin/zsh` shebang and stick to it.
- Bash parses `$var–` (a non-ASCII character after a name) as part of the name: write `${var}`.
- Perl: `\Q…\E` around an interpolated `$ENV{…}` works, around a variable holding regex text from elsewhere
  use `quotemeta`.
- `cat -A` doesn't exist: `cat -vet`. `plutil` key paths split on `.`: escape them
  (`'com\.apple\.security\.get-task-allow'`); `plutil -replace` won't create a missing key: `-insert`.
- Functions called in `$(…)` don't inherit `set -e` in bash: check each step.
- `swift package describe --type json | jq` for target paths; `swift build --show-bin-path` for products.

## Tests

- **Two sets.** `swift test` (debug) runs the fast set; `BULK_TESTS=1 swift test -c release` adds the bulk sweeps (`--filter BulkTests` for only those). Default runs (2026-11-23, M1 Max, idle, `--skip-build`,
  wall): Bytes 81 s (its 302 compression tests 64 s), NativeAEA 33 s, Disk 18 s, HTTPBytes 16 s, NativeZipArchive 11 s,
  MQTT 4 s. Alone, the slowest compression suites take 4–9 s each in debug (ParallelInflate, ParallelInflateSegment,
  OneShotReuse, ParallelDeflate, the LZ parity suites).
- **Small groups first, the whole suite last.** While changing an area, build once (`swift build --build-tests`, which
  also shows warnings) and run only its suites, `swift test --skip-build --filter 'SuiteName/'` (several `--filter`s
  work; the bare `Suite/` form, not a regex with `\.`), and a client package's suites that use it; run the full set
  once at the end. Time one suite alone with the same filter (parallel runs report every test's time from the run's
  start). In a zsh loop over names, split the list with `${=names}`.
- **Whole archives: `Tools/bulk-tests`** (2026-12-22). NativeArchives' `ArchiveBulkTests` expands and verifies every archive listed in a
  `TestData/*/tree.tsv`, side by side, and compares names, kinds, sizes, SHA-256s, and link targets with the reference tool's tree. The manifest
  declares the target only when `BULK_TESTS` is set (SwiftPM otherwise builds and runs every test target), and the tool builds it in release in
  `NativeArchives/.build-bulk`: 5 minutes the first time beside other work, 1.5 after a change, then about a minute for 175 archives and 25 GB with 8 workers. `--filter`, `--workers`, `--no-build`, `--all`
  (`--help`). A generator adds its archives by appending `Tools/tree-manifest --label ARCHIVE DIR` to its set's `tree.tsv`; the older sets' large archives
  are in the set `bulk-trees`. It refuses a debug build, exits 2 when no set has trees, and a new format needs no test code.
- **Hostile input: `Tools/fuzz`** (2026-12-30). The package `Fuzzing` changes inputs at random and keeps those that reach new code (the compiler marks
  the edges between all code that's built with it), a few hundred to a hundred thousand runs a second and process. A target is one decoder or parser and what
  must hold: whole and in steps, on one lane and on several, by us and by the reference codec, listed and extracted, written and read again are the same;
  and nothing traps, reads past the input (`address`), races (`thread`), hangs, or uses more time and memory than the input and output explain. Archives are
  extracted into a folder of the run, beside which nothing may appear. Half of the runs repair the checksums after changing something, so that what's behind them is reached.
  `--list` names the targets, `--time 600 --all` is a good night's start, `--sanitize thread --all --parallel` looks for races (those of Swift's own runtime are passed over, with a note), `--replay FILE` runs a
  finding again and prints its stack. Findings stay in `~/Scratch/fuzz.noindex/TARGET`; a fixed one's input becomes a test that makes it, never a file of the fuzzer's.
  A seed repeats a run exactly with one worker and a target on one thread. A new format gets a target: `Fuzzing/Sources/FuzzTargets`, with seeds under 48 KB from `TestData` or made there.
  What needs a package's own types is a library of that package, which doesn't import the fuzzer: functions from an input to what's wrong, or `nil`, with seeds beside them
  (Bytes' `BytesFuzzing`: a TLS and a QUIC server that the input writes, its signatures and seals made right afterwards; swurl's `SwurlFuzzing`: cookies, HSTS, `Alt-Svc`, DNS,
  `.netrc`, `-K`).
  Workers run under `sandbox-exec`: no network, and writes only in the run's folder. A new clone needs `Fuzzing/.swiftpm/configuration/mirrors.json`, as NativeArchives has it.
- **Where a new expensive test goes:** large inputs, corpora, every capacity/size/vector, thousands of mutations go in a
  `@Suite(.bulk) struct XxxBulkTests` (the trait is Bytes' `BytesTesting` product, which every package uses) sharing
  a static helper with the fast test.
- **Shared helpers are Bytes' support products**, not copies: `BytesTestSupport` (no Swift Testing, so benchmarks and
  sources can use it: `SplitMix64(seed:)`, `SampleBytes`, `Lazy`, `TestData.file(set:name:)`, `Corpus.root`,
  `TemporaryDirectory`, `ExternalTool.run`, `hex`), `BytesTesting` (`.bulk`, `runsBulkTests`), and the BytesCompression
  package's `BytesReferenceCodecs` (zlib's and Compression's buffer APIs as references: `Zlib`, `AppleCompression`); for extracted
  trees, Disk's `DiskTestSupport` (`readTree` with `readdir`, so `._` files show; `TreeParts` to choose what's read;
  extended attributes, ACL text, `decmpfs` helpers; `SystemAttributes.ignoredByDefault`, `com.apple.provenance`, left
  out of comparisons unless asked for). The fast form keeps every edge case: boundary sizes, block remainders, one vector of each Wycheproof
  (result, flags) class. Fast plus bulk must check everything.
- **Every suite that touches Disk carries `.diskLifetimes`** (defined in each package's test support from Bytes'
  `LifetimeChecks` and DiskTestSupport's `DiskLifetimes`): close what a test opens, at the end of its use.
- **No `.serialized`, no `@MainActor` or other global actor in tests**: per-test temporary directories, port 0,
  immutable `static let` fixtures. Never set process-wide state (umask, working directory, environment), not even to
  read it: NativeAEA's `umask(0); umask(old)` raced between parallel extractions (now `getumask()`, macOS 27).
- **In debug builds, test helpers can cost more than the code tested**: decode into uninitialized room
  (`UnsafeMutableRawBufferPointer.allocate`), not `[UInt8](repeating: 0, count: huge)` (a DEFLATE helper zero-filled
  about 1 GB per call, half a test's time); build samples, archives, keys, and decoded vector files once in `static
  let`s. Debug codec and crypto code runs 30–250x slower than release: that's why bulk runs in release.

## Benchmarks (ordo-one/package-benchmark)

- Benchmarks are a package of their own, `PKG/Benchmarks`, with their `.benchmarkBaselines/` and `Thresholds/` (`Tools/bench-table PKG`, `slim-baselines PKG`, and `check
  PKG` find them there). In it, run: `swift package --disable-sandbox benchmark [--filter REGEX]`; save: `… baseline update NAME`;
  compare: `… baseline compare A B` or `Tools/bench-table PKG A B`. Thresholds: `… thresholds update`.
- **Allocation limits and the machine's width.** An expansion's allocations grow with its tasks, and its tasks with the cores: a buffer or two and a frame for each, up to 12 a core by row, whatever the archive's size. So each counted
  expansion is three rows, by the machine that `MeasuredCores` (`BytesBenchmarking`, product `BytesBenchmarkCores`) describes to it:

  | Row | Describes | What its limit says |
  |---|---|---|
  | `NAME-serial` | one core | One task's cost, the same on every Mac. Over it, the code allocates more: a regression |
  | `NAME-8P2E` | 8 performance and 2 efficiency cores, on every Mac | Several tasks' cost, to compare between Macs. (As many tasks everywhere; how many of them run at once, and with that a few allocations, is the Mac's: the limit is an M3 Ultra's where an M1 Max's count is within 8 of it, else the latter's) |
  | `NAME` | the Mac it runs on | **Relative to its width**: recorded on 10 cores (`MeasuredCores.limitCores`), and each core more allows as many more as were measured for that row (`cores.tolerance(8, perCore: 18)`) |

  Several tasks' counts also move by how many of them start before the work is gone, more so on a busy Mac, so both parallel rows have 10 more room than `-serial` does: small regressions show in that one.

  A wider Mac than that needs more on the rows without a suffix and passes; a narrower one has room to spare. When only those fail, look at the `-serial` row first; if it passes, the allowance per core is what's wrong (describe 4, 16, 24 and 32 cores to the row and
  take the slope), or `limitCores`. **Record limits of the rows without a suffix on a Mac of `limitCores` cores only**, or change that number and all of them together. Until 2026-12-29 these rows had one limit each, of an M3 Ultra or of code that decoded with one task, which failed on other Macs.
- Rows that time something also have `Cycles` (package-benchmark's `.cycles`, since 1.47): the CPU's cycles for the work, whatever the clock's speed was. They tell what instructions
  don't, and on one core they're as good as steady (measured 2026-12-28, M1 Max, four processes a row): medians within 0.1–1.5% of each other, and the same within 0.3% with eight busy
  processes beside them, where times moved up to 3.4%. So work on one core that stays in the caches can be compared by cycles from separate runs on a machine in use. Not steady: work that goes
  to memory (scrypt 1–3%, a copy of 4 MB 30%, ten cores reading 512 MB 50%), tasks that hand work to each other (1–230%, as their times), and rows on efficiency cores (1.1 to 2.6 times
  the cycles). Look with `Tools/bench-spread` how far a row moves by itself first. Thresholds stay on instructions and allocations. `bench-table` prints them; baselines saved before 2026-12-27 have none.
- **Slim every baseline before committing it: `Tools/slim-baselines PKG`.** package-benchmark saves each metric as an
  HDR histogram of about 21,500 slots, almost all zero, so a full suite's baseline was 60–400 MB (GitHub refuses
  files over 100 MB). Slimmed, `baseline read`, `compare`, and `bench-table` print the same numbers (checked: every
  percentile, mean, and standard deviation in `--format histogram`). `Tools/slim-baselines --check .` lists any
  left unslimmed.
- Bytes has three builds, chosen by package traits, each benchmarked with `Bytes/bench BUILD [benchmark
  args]`, which gives each its own build directory: `optimized` (default, the C modules' NEON and CRC
  instructions), `portable` (`--traits Portable`: the C modules' fallbacks for other CPUs, on Apple
  silicon), `portable-no-c` (`--disable-default-traits`: Swift only). Clients inlining Bytes' code compile
  its C headers themselves, so a Swift target needs `-Xcc -DBYTES_PORTABLE` too for a portable build.
  BytesCompression mirrors the traits (passing each on to Bytes) and has the same script, `BytesCompression/bench`,
  with its own `Benchmarks/portable-subset.txt`.
- `baseline read --filter` is ignored (bench-table filters itself). JMH export requires the built-in
  throughput metric. Markdown units vary (K/M, μs/ms): bench-table normalizes.
- **A benchmark costs a few seconds at most, and one run is enough.** No 30-minute suites, no repeated runs unless
  asked for, and no waiting for a quiet machine to run them (2026-11-19):
  - package-benchmark starts the benchmark executable once to list the benchmarks and again for **each** benchmark,
    and every start runs the whole `benchmarks` closure (`--filter` and `list` too). That closure only registers:
    fixtures are made lazily in a benchmark's `setup:` (which runs only in that benchmark's process, unmeasured), and
    so are result checks (run the operation once there and check it: that's the warmup too). Base64's eager
    fixtures cost 3 s per start: 340 s a suite, 53 s lazy; CompressionBenchmarks 20 s per start (RSA key
    generation, every codec's checks), 830 starts: 5.6 hours, 6.6 minutes lazy. No data-derived counts in names
    (they need the data in every process). Check registration stays in milliseconds: `time
    .build/release/TARGET --filter NOTHING`. The `Lazy` box and `register` helper in
    `BytesCompression/Benchmarks/CompressionBenchmarks/Fixtures.swift` are the pattern; slow or random fixtures (RSA keys,
    compressed corpora) are cached in the corpus cache.
  - Code in the benchmark closure before `startMeasurement()` runs for every sample and counts toward
    `maxDuration`: a 32 MB random buffer made per sample left NativeZip's CRC benchmarks with 2 samples.
  - Size iterations by the work: about 100 iterations or 0.5–1 s for work up to a millisecond, 20 for 5–50 ms, 1–3
    for whole archives and socket transfers. Instruction p50s match a 1,000-iteration run (within 0.3% for
    single-threaded work). Don't change `scalingFactor` on an existing benchmark: its printed numbers change.
  - Whole-archive benchmarks need no warmup iteration: read the input once in `setup:` to fill the page cache.
    Deleting an extracted tree costs about as much as extracting it (APFS: about 70 µs an entry; parallel `rm`
    saves 10–15%): for a large tree, extract each sample into its own directory and remove them once in
    `teardown`, with no `chmod -R` unless removal fails. (For 2,000 small files, deleting after each sample,
    unmeasured, was faster than deferring.)
  - **`BenchmarkLimit.enforce()`** (the `BytesBenchmarking` package), last in a suite's `benchmarks` closure, holds every benchmark to 5 seconds from its
    setup to its teardown: `maxDuration` bounds only the measured loop. It's an `alarm`, so counts don't move; one that rings ends the process, naming the
    benchmark on the error stream kept from before `--no-progress` silences it, and the run fails. A `maxDuration` over 3 s stops at registration. `BENCHMARK_NO_LIMIT=1` turns it off
    for profiling; `enforce(inherentlyLong:)` gives a benchmark whose work can't be shorter a limit of its own, by name. `Tools/tests/run benchmark-limit` proves it on a benchmark that never leaves its setup.
  - What one run can't tell: file-system benchmarks vary 20–40% between samples (their instruction counts include
    the kernel's), all-core and transfer times ±20% or more on a loaded machine, and instruction counts under about
    100 K per iteration ±10% between processes. Judge by the larger single-threaded counts.
  - Every plugin invocation costs about 25 s of build before anything runs (it relinks its tool each time): batch
    filters into one invocation (several `--filter` flags work). It builds the source on disk when it starts: don't
    edit a package while a run of it is queued.
- **No lazy globals inside a measured loop.** A global or `static let` read in the loop checks its `swift_once`
  token every iteration, and for tens of milliseconds after first use libdispatch hasn't marked it done (it stores a
  generation until the quiescent counter moves), so each check calls `swift_once` → `dispatch_once_f` (~36
  instructions). Bytes' "Runs: … 3-byte" rows were bimodal for this (78 K and 104 K instructions; the p50 floated
  with load, and looked like a regression). Capture fixtures as locals or parameters. A row whose p0 and p50 differ
  by a constant per element is the sign.
- **Only the work goes inside `for _ in benchmark.scaledIterations`**: no clocks, no `benchmark.measurement`
  calls, no fixture lookups (dictionaries, removing and reinserting buffers), no result checks. Prepare
  fixtures before registering (Base64's `Fixture`: inputs and raw output buffers made once), check results
  once before registering, and capture what the loop needs. For bytes or packets per second, use the
  framework's `.throughput` (iterations per second, measured outside the loop) times the work per
  iteration, stated in the benchmark's name or a comment; don't time inside the loop with a custom metric.
  The one exception is SocketStream's socket transfers, which report the transfer's own timing (first
  listener to last end of stream, so starting executor threads isn't counted).
- A custom metric named `.throughput` collides with the built-in: name it otherwise.
- The malloc interposer costs ~10% on large transfers: keep allocation and timing benchmarks separate.
- Closure type ambiguity in `Benchmark(...) { benchmark in }`: annotate `(benchmark: Benchmark) in`.
- `--filter` must match the whole benchmark name (`'.*Bytes.*'`, not `'Bytes'`); a filter that matches
  nothing still prints "Updated baseline" and saves nothing.
- The benchmark plugin rebuilds swift-syntax (2.5–3 minutes) after any change; run `benchmark list` first so
  a timed or locked run doesn't include the build.
- **Compare times only within one interleaved run.** Even with nothing else benchmarking, this machine's
  single-core times drift 5–10% between runs minutes apart, and up to 10% between days (unchanged
  controls like Foundation's encoder move too); transfers vary ±20%. To verify a timing change, extract
  the old code (`git archive <commit> Pkg Bytes … | tar -x -C "$SCRATCH/old"`), build both, and alternate
  old and new runs (`baseline update ab-old-1`, `ab-new-1`, `ab-old-2`, …), then compare round by round.
  Instruction counts don't drift.
- Benchmark sizes that are all multiples of a kernel's block size hide its remainder path: include odd
  sizes (Base64's 16-byte-remainder sizes hid a 42% short-input improvement).

### Parallel agents

Several agents can update packages at once (builds and static analysis run in parallel fine), but timings
can't be trusted then, even serialized: other agents' builds load the machine (unchanged code measured
5–15% slower). So:

- Judge changes by instruction counts, allocation counts, and codegen (`Tools/loops`, `Tools/calls`); re-run
  timed benchmarks one package at a time afterwards on an idle machine.
- Don't queue benchmark runs behind a shared lock or wait for a quiet machine (four agents sharing one lock spent
  most of an hour waiting, 2026-11-19): run them, compare instruction counts, and label wall times as taken under
  load. A lock only for a final timing the user asked for.
- Give each agent its own packages to edit; a shared dependency (Bytes) stays read-only while others
  compile against it, and new API for it is proposed (prototyped in the consumer), not added mid-run.
- Give each agent its own scratch subdirectory; agents overwrote each other's helper scripts in a shared one.
- Don't wait for another job with `until ! pgrep -f 'PATTERN'; do sleep 5; done`: the waiting shell's own
  command line contains PATTERN, so `pgrep -f` always finds it and the loop never ends (ten such loops
  outlived their agents). Wait on the job's PID (`while kill -0 $pid …`), on its output file, or let the
  harness notify you when a background job exits.
- Nor with `grep -c PATTERN LOG` in the loop's test when the log can hold NUL bytes (an xcodebuild log does):
  grep prints "Binary file LOG matches" instead of a count, the comparison never succeeds, and the loop never
  ends. `grep -a -c`, or wait on the PID.
- Nor on a benchmark log showing results: `baseline update` prints "Updated baseline 'NAME'" and no results table, so
  two `until grep -q Instructions LOG` loops ran ~15 hours after their run finished (2026-11-24). When an agent
  finishes, check `ps -eo pid,ppid,etime,command` for shells it left (their parent is the session's `claude`) and stop
  them.
- Nor with a hand-written `while kill -0 PID; do sleep 15; done`: it has no deadline (a hung job hangs the waiter), a
  reused PID keeps it waiting on an unrelated process, it learns nothing about how the job ended, and it polls a job
  the harness already tracks (an agent's foreground loop also blocks it from anything else, 2026-11-24).
- **How to wait, in order of preference.** (1) Don't: start the job with the Bash tool's background mode and carry on;
  the harness notifies when it exits, with its status. (2) When a step can't continue without the result, run it as
  `Tools/job start NAME -- …` (not `Tools/job run … &`: a `wait` right after that can still read the previous run's
  status) and block with `Tools/job wait NAME --timeout S`, which always ends, and the moment the job does: the job's exit
  status, 124 at the deadline (the job keeps running), or 125 if it died or was orphaned, with the outcome printed
  (`exit N`, `running`, `died`, `orphaned PID`); `Tools/job status NAME` looks without waiting. (3) For other agents' work, wait for their task notification, never poll; to see whether one is stuck, look
  at its processes (`ps`, their CPU) rather than its log.
