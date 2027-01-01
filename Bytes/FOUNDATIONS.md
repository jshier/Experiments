# From Swift to silicon: how your code runs on an Apple CPU

Fast code is code the hardware can run without waiting. This document explains what that means on an Apple silicon
core: how instructions are scheduled, why a value in memory costs more than one in a register, how one SIMD instruction
works on sixteen bytes, how to read ARM64 assembly, how Swift becomes that assembly, and how to measure the result
without fooling yourself.

**What Bytes is.** Bytes is our Swift package for reading and writing binary data, with SIMD scanning, checksums, and
cryptography. The examples here come from it and from the projects built on it: compression, archive extraction, and
HTTP.
<!-- src: Bytes/OPTIMIZATION.md (2026-11-27) intro and Part I "Foundations"; split into this document 2026-11-27 -->

**How to read it.** Sections build on each other, and each defines its terms in **bold**; the [Glossary](#glossary)
collects them. The companion document, [OPTIMIZATION.md](OPTIMIZATION.md), covers the Bytes APIs, the techniques that
came out of measuring each change, the codecs, concurrency, and the Swift features this code needs.

**The machines.** Numbers come from an Apple M3 Ultra (24 performance and 8 efficiency cores, a clock of up to 4.05 GHz,
256 GB) unless the text names an Apple M1 Max (8 performance and 2 efficiency cores, 3.23 GHz, 64 GB). Software: macOS
27.3.1, Xcode 27.3 with Swift 6.4.4, release builds. What the other chips of the family are like is the
[first part](#the-processors-apple-silicon-by-generation) below.
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/machine.tsv and Tools/probes/results/M1-Max-2026-12-28/machine.tsv (macos 27.3.1 (26C91); xcode 27.3 (27C47); swift 6.4.4) -->
<!-- src: Tools/probes/results/M3-Ultra-2026-12-16/machine.tsv (macos 27.3 (26C62); xcode 27.3 (27C47); swift 6.4.4; clang 21.0.0; FEAT_SME 0) and insn-clock.tsv (median 4.055 GHz); Tools/machine 2026-12-22 (Apple M3 Ultra, 24P+8E, 256 GB); Bytes/OPTIMIZATION.md (2026-11-27) "The machine and the measurements"; Writeups/M1-Max-vs-M3-Ultra.md; Tools/probes/results/M3-Ultra-2026-11-29/machine.tsv (macos 27.2.1) -->
<!-- src: listings: xcrun objdump -d --no-show-raw-insn --symbolize-operands over Bytes objects and over probes compiled with swiftc -O / clang -O2 (~/Scratch/docs-split.noindex/probes) -->

## Contents

- [The processors: Apple silicon by generation](#the-processors-apple-silicon-by-generation)
  - [What is on the chip](#what-is-on-the-chip)
  - [From the base chip to the Ultra](#from-the-base-chip-to-the-ultra)
  - [The generations, one by one](#the-generations-one-by-one)
  - [How fast each one is](#how-fast-each-one-is)
  - [What this means for Swift code](#what-this-means-for-swift-code)
- [1. How a modern CPU runs your code](#1-how-a-modern-cpu-runs-your-code)
  - [1.1 Instructions, pipelines, and issue width](#11-instructions-pipelines-and-issue-width)
  - [1.2 Latency, throughput, and dependency chains](#12-latency-throughput-and-dependency-chains)
  - [1.3 Registers and the register file](#13-registers-and-the-register-file)
  - [1.4 The memory hierarchy, cache lines, and prefetching](#14-the-memory-hierarchy-cache-lines-and-prefetching)
  - [1.5 Branches, prediction, and mispredicts](#15-branches-prediction-and-mispredicts)
  - [1.6 Stores, forwarding, and why memory-resident values are
    slow](#16-stores-forwarding-and-why-memory-resident-values-are-slow)
  - [1.7 Performance cores, efficiency cores, and clocks](#17-performance-cores-efficiency-cores-and-clocks)
  - [1.8 Putting it together: what limits a loop](#18-putting-it-together-what-limits-a-loop)
- [2. SIMD and NEON](#2-simd-and-neon)
  - [2.1 What SIMD is](#21-what-simd-is)
  - [2.2 What "vectorized" means concretely](#22-what-vectorized-means-concretely)
  - [2.3 Structure loads and stores: `ld1`, `ld3`, `ld4`, `st3`,
    `st4`](#23-structure-loads-and-stores-ld1-ld3-ld4-st3-st4)
  - [2.4 Table lookup: `tbl` and `tbx`](#24-table-lookup-tbl-and-tbx)
  - [2.5 Rearranging lanes: `zip`, `uzp`, `ext`](#25-rearranging-lanes-zip-uzp-ext)
  - [2.6 Comparing and reducing: `cmeq`, `cmhs`, `umaxv`](#26-comparing-and-reducing-cmeq-cmhs-umaxv)
  - [2.7 Narrowing and widening: `shrn`, `xtn`](#27-narrowing-and-widening-shrn-xtn)
  - [2.8 Dot products: `udot`](#28-dot-products-udot)
  - [2.9 Carry-less multiply, CRC, AES, and SHA instructions](#29-carry-less-multiply-crc-aes-and-sha-instructions)
  - [2.10 Reaching these from Swift](#210-reaching-these-from-swift)
  - [2.11 The families side by side](#211-the-families-side-by-side)
- [3. Reading ARM64 assembly](#3-reading-arm64-assembly)
  - [What assembly is](#what-assembly-is)
  - [3.1 Registers and names](#31-registers-and-names)
  - [3.2 Loads, stores, and addressing modes](#32-loads-stores-and-addressing-modes)
  - [3.3 Arithmetic, bit manipulation, and byte swaps](#33-arithmetic-bit-manipulation-and-byte-swaps)
  - [3.4 Compare, branch, and select](#34-compare-branch-and-select)
  - [3.5 Calls and what they cost](#35-calls-and-what-they-cost)
  - [3.6 How to find the loop](#36-how-to-find-the-loop)
  - [3.7 A worked example: a cursor read](#37-a-worked-example-a-cursor-read)
  - [3.8 A worked example: the Base64 encoding kernel](#38-a-worked-example-the-base64-encoding-kernel)
- [4. How Swift becomes machine code](#4-how-swift-becomes-machine-code)
  - [4.1 The pipeline: SIL, then LLVM](#41-the-pipeline-sil-then-llvm)
  - [4.2 Inlining and its cost model](#42-inlining-and-its-cost-model)
  - [4.3 Generics, specialization, and metadata](#43-generics-specialization-and-metadata)
  - [4.4 Reference counting (ARC)](#44-reference-counting-arc)
  - [4.5 Lazy globals: `swift_once`](#45-lazy-globals-swift_once)
  - [4.6 Bounds checks and overflow checks](#46-bounds-checks-and-overflow-checks)
  - [4.7 `unsafe` and strict memory safety](#47-unsafe-and-strict-memory-safety)
  - [4.8 Typed throws and error boxing](#48-typed-throws-and-error-boxing)
  - [4.9 Function merging, and benchmarks that lie](#49-function-merging-and-benchmarks-that-lie)
  - [4.10 The two vectorizers and their remarks](#410-the-two-vectorizers-and-their-remarks)
  - [4.11 Value types and memory layout](#411-value-types-and-memory-layout)
  - [4.12 Reading a symptom back to its stage](#412-reading-a-symptom-back-to-its-stage)
  - [4.13 Sources for this section](#413-sources-for-this-section)
- [5. Measuring](#5-measuring)
  - [5.1 Instructions, cycles, and time](#51-instructions-cycles-and-time)
  - [5.2 package-benchmark and its process model](#52-package-benchmark-and-its-process-model)
  - [5.3 Allocation gates](#53-allocation-gates)
  - [5.4 Interleaved A/B runs](#54-interleaved-ab-runs)
  - [5.5 The tools behind the measurements, one example each](#55-the-tools-behind-the-measurements-one-example-each)
  - [5.6 The workflow in one pass](#56-the-workflow-in-one-pass)
  - [5.7 Two habits that paid for themselves](#57-two-habits-that-paid-for-themselves)
- [Glossary](#glossary)
- [Further reading](#further-reading)

## The processors: Apple silicon by generation

Everything in this document runs on one family of processors, so we start with the family: what is on such a chip, how
the variants and the generations differ, how fast each one is, and what a Swift program should do about it. Two of these
chips are ours to measure, an M1 Max and an M3 Ultra. Everything about the others comes from Apple or from a named
publication, and we say so where it matters.

### What is on the chip

A **system on a chip** (SoC) puts onto one piece of silicon what used to be several chips on a circuit board: the
processor cores, the graphics processor, the Neural Engine, the memory controllers, and media encoders. A single such
piece is a **die**. Apple calls its chips for the Mac Apple silicon, and has named them M1 to M6 so far. Six parts of
such a chip matter to a program that runs on the processor cores.

- **Cores of several kinds.** A **core** is a complete processor: it fetches instructions, executes them, and has its
  own registers and its own small caches. **Performance cores** are built for speed. **Efficiency cores** are smaller,
  run at a lower clock, and use less power. Since the M5 generation there are three kinds: the fastest are called
  **super cores**, and on the M5 Pro and the larger chips "performance core" is the name of a new one in the middle,
  made for work that many cores share.
- **Clusters.** Cores of a kind sit together in groups of 2 to 6, called **clusters**. The cores of a cluster share a
  cache and their clock.
- **Caches.** A **cache** is a small, fast memory that keeps copies of what was used recently. Each core has a
  first-level cache (**L1**) for data and another for instructions. Each cluster has a second-level cache (**L2**), many
  times larger and several times slower. The **system-level cache** (SLC) comes after that, and the whole chip shares
  it, the graphics processor too.
- **Unified memory.** The memory chips sit beside the die in the same package, and processor cores, graphics, and Neural
  Engine all use the same memory. An array filled by a processor core needs no copy before the graphics processor reads
  it.
- **Bandwidth.** How many bytes a second the memory can deliver, in GB/s. It's shared by everything on the chip.

The figure draws seven of these chips as a program sees them. Read it from top to bottom: what is further down is
larger, slower, and shared by more cores. A piece of data that isn't in one row is looked for in the next. <!-- web -->Choose
a chip, and look at how many cores share each block of L2.<!-- /web -->

<!-- viz: found-proc-chip -->
One column is one core. Each level of memory is a block as wide as the cores that share it.

| Chip | Cores, in clusters | L2 of each cluster | System-level cache | Memory |
|---|---|---|---|---|
| M1 | 4 performance; 4 efficiency | 12 MB; 4 MB | 8 MB | to 16 GB, 68 GB/s |
| M1 Max | 2 × 4 performance; 2 efficiency | 12 MB each; 4 MB | 48 MB | to 64 GB, 400 GB/s |
| M3 Ultra (two dies) | 4 × 6 performance; 2 × 4 efficiency | 16 MB each; 4 MB each | not published | to 512 GB, 819 GB/s |
| M4 Max | 2 × 6 performance; 4 efficiency | 16 MB each; 4 MB | 48 MB | to 128 GB, 546 GB/s |
| M5 | 4 super; 6 efficiency | 16 MB; 6 MB | not published | to 32 GB, 153 GB/s |
| M5 Max (two dies) | 6 super; 2 × 6 performance | 16 MB; 8 MB each | 48 MB | to 128 GB, 614 GB/s |
| M6 | 2 super and 4 performance together; 6 efficiency | 20 MB; 8 MB | 16 MB | to 32 GB, 170 GB/s |
<!-- /viz -->
<!-- src: M1 Max and M3 Ultra clusters and L2: Tools/probes/results/M1-Max-2026-12-28/machine.tsv and M3-Ultra-2026-12-30/machine.tsv (hw.perflevel0/1 physicalcpu, cpusperl2, l2cachesize); M4 Max, M5, M5 Max: sysctl output posted at https://gist.github.com/chockenberry/1d08129bdf41bfb70e98c3a75ce74578 (comments 6121425, 6121454, 6121452; the M5's 6 MB and the M5 Max's 8 MB are hw.perflevel1.l2cachesize), cited in NativeArchives/RESULTS.md "The sweeps behind the rules"; M1 caches: https://en.wikipedia.org/wiki/Apple_M1 (12 MB and 4 MB L2, 8 MB SLC, 68.25 GB/s); SLC: https://www.notebookcheck.net/Apple-M1-Max-Processor-Benchmarks-and-Specs.579971.0.html (48 MiB), https://www.notebookcheck.net/Apple-M4-Max-16-cores-Processor-Benchmarks-and-Specs.920458.0.html (48), https://www.notebookcheck.net/Apple-M5-Max-Processor-Benchmarks-and-Specs.1244918.0.html (48; L2 32 MiB in all = 16 + 2 x 8), https://www.notebookcheck.net/Apple-M6-Processor-Benchmarks-and-Specs.1400249.0.html (M6: L2 28 MiB in all, SLC 16); M6: https://macworld.com/article/3252009/m6-deep-dive-a-brilliant-2nm-design-held-back-by-bandwidth.html (super and performance cores share 20 MB, so 8 MB are left for the efficiency cores); "clusters of 2-6", one frequency a cluster: https://eclecticlight.co/2026/04/13/cpu-core-frequencies-updated-for-all-current-apple-silicon-macs/; super and performance cores: https://www.apple.com/newsroom/2026/03/apple-debuts-m5-pro-and-m5-max-to-supercharge-the-most-demanding-pro-workflows/; memory and bandwidth as in the next table -->

### From the base chip to the Ultra

Each generation comes in up to four sizes. The **base** chip (M1, M6) goes into small Macs and iPads. The **Pro** has
more cores and 1.5 to 3 times the memory bandwidth. The **Max** has as many processor cores as the Pro or a few more,
and doubles the bandwidth once more, mostly for twice as many graphics cores. The **Ultra** is two Max chips in one
package: on the M3 Ultra, a strip of silicon under both dies carries more than 10,000 signals and 2.5 TB/s between them.
A program doesn't see the seam. There is one memory, one list of cores, and one macOS, and an M3 Ultra is to software a
chip with 32 cores.
<!-- src: https://www.apple.com/newsroom/2025/03/apple-reveals-m3-ultra-taking-apple-silicon-to-a-new-extreme/ ("an embedded silicon interposer that connects two M3 Max dies across more than 10,000 signals, providing over 2.5TB/s"); https://www.apple.com/newsroom/2022/03/apple-unveils-m1-ultra-the-worlds-most-powerful-chip-for-a-personal-computer/ (2.5TB/s); bandwidth of the variants: the table below -->

Two things follow from that, and both come back at the end of this part. One core of an Ultra is hardly faster than one
core of the base chip of its generation (it has the same design, and nearly the same clock), so a program that uses one
core gains very little from the bigger chip. And the number of cores, which decides what a parallel program gains,
ranges from 8 to 36.

This is every chip so far, with its largest configuration. "S", "P", and "E" count super, performance, and efficiency
cores.

| Chip | Introduced | Cores | Memory, up to | Memory bandwidth |
|---|---|---|---|---|
| M1 | November 2020 | 4 P + 4 E | 16 GB | 68 GB/s |
| M1 Pro | October 2021 | 8 P + 2 E | 32 GB | 200 GB/s |
| M1 Max | October 2021 | 8 P + 2 E | 64 GB | 400 GB/s |
| M1 Ultra | March 2022 | 16 P + 4 E | 128 GB | 800 GB/s |
| M2 | June 2022 | 4 P + 4 E | 24 GB | 100 GB/s |
| M2 Pro | January 2023 | 8 P + 4 E | 32 GB | 200 GB/s |
| M2 Max | January 2023 | 8 P + 4 E | 96 GB | 400 GB/s |
| M2 Ultra | June 2023 | 16 P + 8 E | 192 GB | 800 GB/s |
| M3 | October 2023 | 4 P + 4 E | 24 GB | 100 GB/s |
| M3 Pro | October 2023 | 6 P + 6 E | 36 GB | 150 GB/s |
| M3 Max | October 2023 | 12 P + 4 E | 128 GB | 400 GB/s |
| M3 Ultra | March 2025 | 24 P + 8 E | 512 GB | 819 GB/s |
| M4 | May 2024 | 4 P + 6 E | 32 GB | 120 GB/s |
| M4 Pro | October 2024 | 10 P + 4 E | 64 GB | 273 GB/s |
| M4 Max | October 2024 | 12 P + 4 E | 128 GB | 546 GB/s |
| M5 | October 2025 | 4 S + 6 E | 32 GB | 153 GB/s |
| M5 Pro | March 2026 | 6 S + 12 P | 64 GB | 307 GB/s |
| M5 Max | March 2026 | 6 S + 12 P | 128 GB | 614 GB/s |
| M5 Ultra | August 2026 | 12 S + 24 P | 512 GB | 1,200 GB/s |
| M6 | August 2026 | 2 S + 4 P + 6 E | 32 GB | 170 GB/s |

There was no M4 Ultra: the Mac Studio of 2025 came with an M4 Max or an M3 Ultra. Most chips are also sold with fewer
cores, and a few with less bandwidth (an M5 Max with the smaller graphics processor has 460 GB/s), so a name alone
doesn't say what a machine has.
<!-- src: Apple's announcements: M1 https://www.apple.com/newsroom/2020/11/apple-unleashes-m1/ (cores), https://support.apple.com/en-us/111883 (16 GB), https://en.wikipedia.org/wiki/Apple_M1 (68.25 GB/s; Apple gives none there; the M6 announcement says 170 is 2.5x M1's); M1 Pro and Max https://www.apple.com/newsroom/2021/10/introducing-m1-pro-and-m1-max-the-most-powerful-chips-apple-has-ever-built/; M1 Ultra https://www.apple.com/newsroom/2022/03/apple-unveils-m1-ultra-the-worlds-most-powerful-chip-for-a-personal-computer/; M2 https://www.apple.com/newsroom/2022/06/apple-unveils-m2-with-breakthrough-performance-and-capabilities/ and https://support.apple.com/en-us/111867 (4 + 4); M2 Pro and Max https://www.apple.com/newsroom/2023/01/apple-unveils-m2-pro-and-m2-max-next-generation-chips-for-next-level-workflows/; M2 Ultra https://www.apple.com/newsroom/2023/06/apple-introduces-m2-ultra/; M3, Pro, Max https://www.apple.com/newsroom/2023/10/apple-unveils-m3-m3-pro-and-m3-max-the-most-advanced-chips-for-a-personal-computer/, https://support.apple.com/en-us/117735 (M3: 100 GB/s), https://support.apple.com/en-us/117736 (150, 300 and 400 GB/s); M3 Ultra https://www.apple.com/newsroom/2025/03/apple-reveals-m3-ultra-taking-apple-silicon-to-a-new-extreme/ (512 GB) and https://support.apple.com/en-us/122211 (819 GB/s; the same page: M4 Max or M3 Ultra); M4 https://www.apple.com/newsroom/2024/05/apple-introduces-m4-chip/; M4 Pro and Max, and M4's 32 GB and 120 GB/s https://www.apple.com/newsroom/2024/10/apple-introduces-m4-pro-and-m4-max/; M5 https://www.apple.com/newsroom/2025/10/apple-unleashes-m5-the-next-big-leap-in-ai-performance-for-apple-silicon/; M5 Pro and Max https://www.apple.com/newsroom/2026/03/apple-debuts-m5-pro-and-m5-max-to-supercharge-the-most-demanding-pro-workflows/, https://support.apple.com/en-us/148301 (460 and 614 GB/s); M5 Ultra and M6 https://www.apple.com/newsroom/2026/08/apple-introduces-m6-and-m5-ultra-for-a-big-leap-in-performance-and-ai-compute/, https://support.apple.com/128107 (1.2 TB/s), https://support.apple.com/en-us/128108 (M6: 153 or 170 GB/s by memory). No M6 Pro, Max, or M7 in these pages -->

### The generations, one by one

A new generation can be faster in two ways. Its **clock** can tick more often, or its cores can do more in each tick.
The second is called **instructions per cycle** (IPC), and it grows with the **width** of the core (how many
instructions it can start in one tick), with its caches, and with how well it guesses which way the program will go.
[Section 1](#1-how-a-modern-cpu-runs-your-code) explains each of these. The table has what is known about the fastest
core of each generation.

| Generation | Manufactured at | Highest clock | Instructions started per cycle | L2 of its cluster | New instructions |
|---|---|---|---|---|---|
| M1 | 5 nm | 3.2 GHz | 8 | 12 MB | (the baseline) |
| M2 | 5 nm, second generation | 3.5–3.7 GHz | not published | 16 MB | I8MM, BF16 |
| M3 | 3 nm | 4.06 GHz | 9 (measured) | 16 MB (M3 Ultra) | none |
| M4 | 3 nm, second generation | 4.5 GHz | more than before, says Apple | 16 MB (M4 Max) | SME, SME2 |
| M5 | 3 nm, third generation | 4.6 GHz | 10 | 16 MB | SME2.1, CSSC, MTE |
| M6 | 2 nm | 4.8 GHz | not published | 20 MB | FP8, LUT, FAMINMAX |
<!-- src: process: Apple's announcements as listed under the previous table; clocks: M1 3228 MHz, M3 4056, M4 4512, M5 super 4608 https://eclecticlight.co/2026/04/13/cpu-core-frequencies-updated-for-all-current-apple-silicon-macs/; M2 3480 (base) https://www.notebookcheck.net/Apple-M2-Processor-Benchmarks-and-Specs.632312.0.html and 3696 (Max) https://www.notebookcheck.net/Apple-M2-Max-Processor-Benchmarks-and-Specs.682771.0.html; M6 4787 https://www.notebookcheck.net/Apple-M6-Processor-Benchmarks-and-Specs.1400249.0.html; width: M1 8 https://dougallj.github.io/applecpu/firestorm.html and Tools/probes/results/M1-Max-2026-12-28/core-units.tsv (nop 8.13); M3 Tools/probes/results/M3-Ultra-2026-12-30/core-units.tsv (mov 9.00, nop 8.98, mixes to 9.45); M4 "wider decode and execution engines" https://www.apple.com/newsroom/2024/05/apple-introduces-m4-chip/; M5 super core "10-Wide", performance core "7-Wide" https://www.notebookcheck.net/Apple-M5-Max-Processor-Benchmarks-and-Specs.1244918.0.html; L2: M1, M3 Ultra, M4 Max, M5 as in the figure, M2 "16 MB for the big cores" on Notebookcheck's M2 page, M6 Macworld; instructions: LLVM's processor definitions, https://raw.githubusercontent.com/llvm/llvm-project/main/llvm/lib/Target/AArch64/AArch64Processors.td (AppleA14 = apple-m1, AppleA15 = apple-m2, AppleA16 = apple-m3, AppleM4, AppleM5, AppleM6), and for the M1 Max and M3 Ultra machine.tsv (FEAT_I8MM and FEAT_BF16 0 and 1, FEAT_SME 0 on both) -->

**M1** set the pattern: a wide core at a moderate clock. Eight instructions per cycle at 3.2 GHz, four of them vector
instructions, and a 12 MB second-level cache. Its instruction set is still what the Swift compiler assumes for every
Mac.

**M2** has the M1's design with a higher clock and a larger second-level cache; Apple's figure is an 18% faster
processor. It added two groups of vector instructions, both for machine learning: **I8MM** multiplies small matrices of
bytes, and **BF16** works with a 16-bit floating-point format.
<!-- src: https://www.apple.com/newsroom/2022/06/apple-unveils-m2-with-breakthrough-performance-and-capabilities/ ("an 18 percent faster CPU", "faster performance cores paired with a larger cache"); the compiler's default: `swiftc -emit-ir -target arm64-apple-macos15` (Swift 6.4.4) writes "target-cpu"="apple-m1"; I8MM and BF16: LLVM's AArch64Features.td ("Enable Matrix Multiply Int8 Extension", "Enable BFloat16 Extension") -->

**M3** went to the next manufacturing process, 3 nm, and its clock to 4.06 GHz. The core is wider for ordinary integer
code (8 additions per cycle where the M1 has 6), and no wider for vectors: 4 per cycle, as before. LLVM, the compiler
behind Swift, lists the same instructions for it as for the M2.
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/core-units.tsv (add x 7.96, add.16b 4.00) and M1-Max-2026-12-28/core-units.tsv (5.98, 4.03); AArch64Processors.td AppleA15 and AppleA16 (the same features) -->

**M4** has "improved branch prediction, with wider decode and execution engines", in Apple's words, two more efficiency
cores, and a clock of 4.5 GHz. It's the first with **SME**, the Scalable Matrix Extension: instructions that multiply
whole matrices, in registers of their own.
<!-- src: https://www.apple.com/newsroom/2024/05/apple-introduces-m4-chip/ ("The next-generation cores feature improved branch prediction, with wider decode and execution engines for the performance cores"; six efficiency cores); AArch64Processors.td AppleM4 (FeatureSME, FeatureSME2) -->

**M5** renamed the kinds of cores. What had been performance cores are super cores now, on the base M5 too, and Apple
explains their speed by "increased front-end bandwidth, a new cache hierarchy, and enhanced branch prediction". The M5
Pro and M5 Max have no efficiency cores: beside 6 super cores they have 12 of the new performance cores, which are
narrower (7 instructions per cycle for 10) and run at nearly the same clock (4.4 GHz for 4.6). Pro and Max are also made
of two dies each, and so the M5 Ultra, two M5 Max chips, is made of four. Two of its groups of new instructions are for
ordinary code: **CSSC** has short forms of common steps such as counting zero bits, and **MTE** tags memory, so that the
processor notices when a pointer is used for memory that isn't its own.
<!-- src: https://www.apple.com/newsroom/2026/03/apple-debuts-m5-pro-and-m5-max-to-supercharge-the-most-demanding-pro-workflows/ (the quotation; "was first introduced as performance cores in M5, which also adopts the super core name"; two dies); https://www.notebookcheck.net/Apple-M5-Max-Processor-Benchmarks-and-Specs.1244918.0.html (10-Wide and 7-Wide, 4.6 and 4.4 GHz); https://www.apple.com/newsroom/2026/08/apple-introduces-m6-and-m5-ultra-for-a-big-leap-in-performance-and-ai-compute/ ("connect two dual-die M5 Max chips to form the quad-die architecture") -->

**M6** is the first at 2 nm, and the first base chip with all three kinds: 2 super, 4 performance, and 6 efficiency
cores. The super cores reach 4.8 GHz. As of December 2026 it's the newest, and there is no Pro, Max, or Ultra of it. Its
new vector instructions are for 8-bit floating-point numbers (**FP8**), lookup tables (**LUT**), and the larger or
smaller of two magnitudes (**FAMINMAX**).
<!-- src: https://www.apple.com/newsroom/2026/08/apple-introduces-m6-and-m5-ultra-for-a-big-leap-in-performance-and-ai-compute/ (2 nm, the core counts; no larger M6 on it); https://www.notebookcheck.net/Apple-M6-Processor-Benchmarks-and-Specs.1400249.0.html (<= 4787 MHz); FP8, LUT, FAMINMAX, CSSC, MTE: LLVM's AArch64Features.td, https://raw.githubusercontent.com/llvm/llvm-project/main/llvm/lib/Target/AArch64/AArch64Features.td ("Enable FP8 instructions", "Enable Lookup Table instructions", "Enable FAMIN and FAMAX instructions", "Common Short Sequence Compression", "Memory Tagging Extension"); what MTE is for is general background -->

One thing has not changed. On every one of these chips an ordinary vector register has 128 bits. Other Arm processors
have **SVE**, the Scalable Vector Extension, whose vectors can be longer. None of Apple's do, M6 included, and so the
vector code of [section 2](#2-simd-and-neon) is the right shape for all of them.
<!-- src: AArch64Processors.td: no FeatureSVE in AppleA14 to AppleM6, and its comment on AppleM4 ("v9.0a as requiring SVE, but it's optional according to the Arm ARM, and not supported by the core"); 128-bit NEON registers: section 1.3 -->

### How fast each one is

To compare chips that we don't have, we use **Geekbench 6**, a collection of small programs (compression, a compiler,
image processing, and others) whose results are summed up in two numbers: one for a single core, and one for all cores
working together. Higher is faster. The figures are those that Notebookcheck, a review site, publishes: averages for
some chips, a single machine for others. Two things are worth looking for: how little the variant of a chip changes the
first number, and how much it changes the second.

<!-- viz: found-proc-generations -->
Geekbench 6 as published, and the memory bandwidth from Apple's specifications. The last column is the bandwidth divided
by the number of cores. The two chips in bold are those that we measure ourselves in the rest of this document.

| Chip | Cores | One core | All cores | Memory bandwidth | Per core |
|---|---|---|---|---|---|
| M1 | 8 | 2,363 | 8,622 | 68 GB/s | 8.5 GB/s |
| **M1 Max** | 10 | 2,442 | 12,994 | 400 GB/s | 40.0 GB/s |
| M2 | 8 | 2,609 | 10,083 | 100 GB/s | 12.5 GB/s |
| M2 Max | 12 | 2,692 | 14,863 | 400 GB/s | 33.3 GB/s |
| M2 Ultra | 24 | 2,741 | 22,660 | 800 GB/s | 33.3 GB/s |
| M3 | 8 | 3,057 | 11,921 | 100 GB/s | 12.5 GB/s |
| M3 Max | 16 | 3,127 | 21,254 | 400 GB/s | 25.0 GB/s |
| **M3 Ultra** | 32 | 3,262 | 28,333 | 819 GB/s | 25.6 GB/s |
| M4 | 10 | 3,747 | 14,978 | 120 GB/s | 12.0 GB/s |
| M4 Max | 16 | 3,880 | 25,760 | 546 GB/s | 34.1 GB/s |
| M5 | 10 | 4,326 | 18,054 | 153 GB/s | 15.3 GB/s |
| M5 Pro | 18 | 4,298 | 28,898 | 307 GB/s | 17.1 GB/s |
| M5 Max | 18 | 4,292 | 29,392 | 614 GB/s | 34.1 GB/s |
| M5 Ultra | 36 | 4,336 | 38,556 | 1,200 GB/s | 33.3 GB/s |
| M6 | 12 | 4,638 | 20,865 | 170 GB/s | 14.2 GB/s |
<!-- /viz -->
<!-- src: Geekbench 6.7/6.7.1 averages on Notebookcheck's processor pages: M1 https://www.notebookcheck.net/Apple-M1-Processor-Benchmarks-and-Specs.503613.0.html, M1 Max …/Apple-M1-Max-Processor-Benchmarks-and-Specs.579971.0.html, M2 …/Apple-M2-Processor-Benchmarks-and-Specs.632312.0.html, M2 Max …/Apple-M2-Max-Processor-Benchmarks-and-Specs.682771.0.html, M2 Ultra (one Mac Studio) …/Apple-M2-Ultra-Processor-Benchmarks-and-Specs.1429008.0.html, M3 …/Apple-M3-Processor-Benchmarks-and-Specs.764609.0.html, M3 Max 16 cores …/Apple-M3-Max-16-Core-Processor-Benchmarks-and-Specs.781712.0.html, M4 10 cores …/Apple-M4-10-cores-Processor-Benchmarks-and-Specs.835975.0.html, M4 Max 16 cores …/Apple-M4-Max-16-cores-Processor-Benchmarks-and-Specs.920458.0.html, M5 (one MacBook Pro 14) …/Apple-M6-SoC-Analysis-Apple-s-2-nm-chip-crushes-AMD-Intel-Qualcomm.1404057.0.html, M5 Pro 18 cores, M5 Max, M5 Ultra …/Apple-M5-Ultra-Processor-Benchmarks-and-Specs.1445843.0.html, M5 Max single …/Apple-M5-Max-Processor-Benchmarks-and-Specs.1244918.0.html, M6 the average on the M2 Ultra page (4638 / 20865). M3 Ultra: one early result, Geekbench 6.4, https://www.notebookcheck.net/Apple-M3-Ultra-makes-Geekbench-debut-alongside-new-Mac-Studio.975176.0.html (3,262 and 28,333; MacRumors' average of four all-core results is 28,160, https://www.macrumors.com/2025/03/06/m3-ultra-chip-first-benchmark-result/). Not found: M1 Pro, M1 Ultra, M2 Pro, M3 Pro, and a single-core M4 Pro. Bandwidth: the table of chips. The last column is arithmetic. browser.geekbench.com refuses automated reads, so Primate Labs' own chart wasn't used -->

**One core** of an M6 has twice the score of an M1's (4,638 for 2,363). Where it came from changed on the way. From the
M1 to the M3 it was nearly all clock: 1.29x the score at 1.26x the clock. From the M3 to the M5 the clock grew by 1.14x
and the score by 1.42x, so the wider cores of the M4 and M5 do about 1.25x as much per tick in these programs. Within a
generation the numbers differ by a few percent: an M5 Ultra's core is as fast as an M5's.
<!-- src: arithmetic on the tables: 4638 / 2363 = 1.96; M1 to M3 3057 / 2363 = 1.29 and 4056 / 3228 MHz = 1.26; M3 to M5 4326 / 3057 = 1.42 and 4608 / 4056 MHz = 1.14; 1.42 / 1.14 = 1.25 -->

**All cores** follow the number of cores, but less than you would expect. The M3 Ultra has twice the cores of the M3 Max
and 1.33x its score, most likely because a part of Geekbench's programs can't divide their work among so many cores. So
this number is about what an average program gains, not what the chip can do. Our DEFLATE decoder (DEFLATE is the
compression inside ZIP files and PNG images) cuts a file into pieces that don't depend on each other: with 32 threads on
the M3 Ultra it's 21 times as fast as with one.
<!-- src: arithmetic: 28333 / 21254 = 1.33; Tools/probes/results/M3-Ultra-2026-12-30/lanes.tsv (mozilla level 6 decode: 1 lane 48.3 ms, 32 lanes 2.3 ms = 21.0). The reason for the score's scaling is general background: Geekbench 6's all-core tests share one task between cores -->

#### What we measured on two of them

We ran the same set of small test programs on an M1 Max and on an M3 Ultra, two generations apart. The first rows
describe one core; the last ones describe the whole chip. Look for the rows where nothing changed: a vector addition, a
wrong guess, and the way to memory cost the same number of cycles or nanoseconds on both.

| One performance core | M1 Max | M3 Ultra |
|---|---|---|
| Clock while measuring | 3.17–3.23 GHz | 3.84–4.05 GHz |
| Instructions started per cycle | 8.1 | 9.0 |
| Integer additions per cycle | 6.0 | 8.0 |
| Vector operations per cycle | 4.0 | 4.0 |
| Loads per cycle | 3.1 | 2.9 |
| Instructions in flight | 627 | 668 |
| A wrongly predicted branch | 17.1 cycles | 17.7 cycles |
| A load from L1 | 3.0 cycles, 0.94 ns | 4.0 cycles, 1.00 ns |
| A load from memory | 123–128 ns | 122–129 ns |
| Reading memory | 60 GB/s | 78 GB/s |
| Compressing a file (DEFLATE, level 6) | 530 ms | 425 ms |
| Decompressing it | 61 ms | 48 ms |

| The whole chip | M1 Max | M3 Ultra |
|---|---|---|
| Cores | 8 P + 2 E | 24 P + 8 E |
| Reading memory | 124 GB/s | 253 GB/s |
| Compressing the file on all cores | 64 ms | 17.8 ms |
| Decompressing it on all cores | 7.8 ms | 2.3 ms |
<!-- src: Tools/probes/results/M1-Max-2026-12-28 and M3-Ultra-2026-12-30: core-units.tsv (nop 8.13 / 8.98; a mix of four kinds reaches 9.45 on the M3 Ultra), summary.tsv (adds 6.0 / 8.0, vector 4.0 / 4.0, loads 3.1 / 2.9, window 627 / 668, mispredict 17.1 / 17.7, L1 3.0 / 4.0 cycles, memory load ns, one core and all cores reading memory 60.4 / 78.2 and 124 / 253), insn-clock.tsv (3.170-3.228; 3.844-4.046), lanes.tsv (mozilla level 6 encode 1 lane 529.8 / 425.2, 10 lanes 64.4, 32 lanes 17.8; decode 61.0 / 48.3, 7.8 and 2.3) -->

Across 773 benchmarks of our own library, whose code executes the same number of instructions on both machines, the M1
Max's core takes 1.31x as long. The clocks differ by 1.25x. So nearly all of the difference is the clock, and the newer
core does about 4% more per tick for this code. (Geekbench's one-core numbers for the two chips are 1.34x apart, which
agrees.) With all cores, the gap is 3.4x to 3.6x, because the M3 Ultra has three times as many of them.
<!-- src: Writeups/M1-Max-vs-M3-Ultra.md "The short version" items 1 and 2 (1.31; 4.05 against 3.23 GHz = 1.25; about 4% more per clock); 3262 / 2442 = 1.34; lanes.tsv as above: 64.4 / 17.8 = 3.6, 7.8 / 2.3 = 3.4 -->

We haven't run our programs on any M2, M4, M5, or M6. What the rest of this document says about cycles holds for the M1
Max and the M3 Ultra, and is a good first guess for the others, no more.

### What this means for Swift code

**Write for the M1, and ask before using more.** The Swift compiler builds every Mac program for the M1's instructions
unless told otherwise, and such a program runs on all of these chips. It also means that newer instructions stay unused.
An M5 counts the zero bits at the end of a number with one instruction, `ctz`. For the M1 the compiler writes two,
`rbit` and `clz`, and the same program runs those two on an M5.

Code that wants a newer instruction has to ask whether the chip has it: executing an instruction that a processor
doesn't know ends the program. macOS answers through `sysctlbyname`, with a name for each feature:
`hw.optional.arm.FEAT_I8MM` is 1 on our M3 Ultra and 0 on the M1 Max, and `hw.optional.arm.FEAT_SME` is 0 on both. Ask
for the feature, never for the name of the chip, because the next chip has a name that your list doesn't. This is how
our cryptography asks for DIT, a mode in which the time of an instruction doesn't depend on the secret numbers it works
with:
<!-- src: compiled with Xcode 27.3: `swiftc -O` for arm64-apple-macos15 (rbit, clz for trailingZeroBitCount) and with -target-cpu apple-m5 (ctz; FEAT_CSSC); clang -mcpu=apple-m1, apple-m4 (rbit, clz) and apple-m5 (ctz); Tools/probes/results/*/machine.tsv (FEAT_I8MM 1 and 0, FEAT_SME 0 and 0) -->

```swift
/// Whether the CPU has FEAT_DIT (`hw.optional.arm.FEAT_DIT`): read once.
package static let isAvailable: Bool = {
    var value: Int32 = 0
    var size = MemoryLayout<Int32>.size
    // Unsafe: `sysctlbyname` writes at most `size` bytes, an `Int32`, into `value`.
    let rc = unsafe sysctlbyname("hw.optional.arm.FEAT_DIT", &value, &size, nil, 0)
    return rc == 0 && value == 1
}()
```

The call fails on a system that has never heard of the feature, and that counts as "no".
<!-- src: Bytes/Sources/BytesCrypto/DataIndependentTiming.swift `DataIndependentTiming.isAvailable` (the doc comment's last sentence left out) -->

**Count cores by kind.** `ProcessInfo.processInfo.activeProcessorCount` says 18 on an M5 Max, and not that six of them
are faster than the other twelve. macOS lists the kinds as levels, the fastest first. These are the answers of an M5
Max:

| Name | Level 0 | Level 1 |
|---|---|---|
| `hw.perflevelN.name` | Super | Performance |
| `hw.perflevelN.physicalcpu` | 6 | 12 |
| `hw.perflevelN.cpusperl2` | 6 | 6 |
| `hw.perflevelN.l2cachesize` | 16 MB | 8 MB |

Before the M5, level 0 was "the performance cores", and a program that starts a thread for each core of level 0 used
most of the chip. On an M5 Max it uses a third of it. So add up the levels, and weigh them. On our M3 Ultra the 8
efficiency cores together do the work of 3.1 to 3.5 performance cores when they decompress, about 0.4 each, and we size
our workers with that number. How fast the M5's performance cores are beside its super cores we haven't measured.
<!-- src: sysctl output of an M5 Max, https://gist.github.com/chockenberry/1d08129bdf41bfb70e98c3a75ce74578 (comment 6121452); NativeArchives/RESULTS.md "The sweeps behind the rules", "Other Macs"; LESSONS.md "A count read from `hw.perflevel0` isn't the performance cores"; Bytes/Sources/BytesAsync/SystemResources.swift `efficiencySpeed` (0.4; "on an M3 Ultra its 8 add what 3.1 (LZMA) to 3.5 (RAR5) performance cores do") and `secondPerformanceSpeed` ("Assumed, not measured") -->

**Let the cores take work, don't hand it out.** With cores of different speeds, equal shares finish at different times,
and everybody waits for the slowest. The remedy is to cut the work into many more pieces than there are cores, and to
let each worker take the next piece when it's ready. Apple's advice for `DispatchQueue.concurrentPerform`, which works
like that, is at least three times as many pieces as cores. [Section
1.7](#17-performance-cores-efficiency-cores-and-clocks) has our measurements of both ways, and [Every core, no
waiting](CONCURRENCY.md) is about nothing else.
<!-- src: https://developer.apple.com/documentation/apple-silicon/tuning-your-code-s-performance-for-apple-silicon ("make the number of iterations at least three times the total number of cores on the system"; "If you use a static distribution, threads running on higher efficiency cores will finish much sooner") -->

**Know who owns the bandwidth.** The number on the specification sheet is for the whole chip. On both of our machines
all processor cores together read 31% of it (124 of 400 GB/s, and 253 of 819), and one core alone reads 60 to 78 GB/s.
So on the M1 Max two busy cores already take 70% of what ten can get, and on the M3 Ultra each of 24 has about 10 GB/s
when all of them read at once. A loop that processes 50 GB/s from cache gains little from more cores once its data comes
from memory. What helps then is to touch fewer bytes, or to do all the work on a piece while it is in the cache. A base
chip has less to share: an M1 has 68 GB/s for all its cores and its graphics.
<!-- src: Tools/probes/results/M1-Max-2026-12-28/summary.tsv (all cores 124 GB/s, one core 60.4) and mem-threads.tsv (2 threads 86.9, 9 threads 123.7, 10 threads 123.2; 86.9 / 123.7 = 0.70), M3-Ultra-2026-12-30/summary.tsv (253, 78.2) and mem-threads.tsv (24 threads 252.8 = 10.5 each); 124 / 400 = 0.31, 253 / 819 = 0.31 -->

**Expect the clock, and measure the rest.** If a loop needs 100 µs on an M1, the ratio of the clocks says about 80 µs on
an M3, and our benchmarks agree. For an M5 it says 70 µs, and Geekbench's programs, which gain from the wider core too,
would take 55. Where your loop lies between the two, only a run on the machine says. Code that waits for memory gains
less (a load from memory takes as many nanoseconds on our M3 Ultra as on the M1 Max), and code with many independent
integer instructions can gain more. The rest of this document explains why.
<!-- src: arithmetic on the clock table: 100 × 3.23 / 4.06 = 80; 100 × 3.23 / 4.61 = 70; 100 × 2363 / 4326 = 55; memory latency 123-128 and 122-129 ns as above -->

## 1. How a modern CPU runs your code

A handful of hardware facts explain nearly every result in this document. This section covers them in the order a
program meets them: instructions, registers, memory, and branches. It builds the core up from one instruction at a time,
adding each mechanism where the previous one runs out of speed, so that every later word (**rename**, **window**,
**retire**, **mispredict**) has a picture behind it.

A modern core is a pipeline of stages with a predictor at the front and an in-order commit at the back:

```mermaid
flowchart LR
    BP["Branch predictor"] --> F["Fetch: instructions from the instruction cache"]
    F --> D["Decode: split into micro-ops"]
    D --> R["Rename: new physical registers, a slot in the window"]
    R --> S["Scheduler: wait until inputs are ready"]
    S --> E["Execution units: integer, load and store, vector"]
    E --> T["Retire: commit results in program order"]
    E -. "wrong guess: flush and restart" .-> BP
```

The front half (fetch to rename) works in program order, the middle (scheduler and execution units) in whatever order
the data allows, and the end (retire) in program order again. Sections 1.1 to 1.3 explain each stage; 1.4 to 1.6 explain
what feeds it (memory) and what misdirects it (branches).
<!-- src: general background, Hennessy and Patterson, "Computer Architecture: A Quantitative Approach" (pipelining, instruction-level parallelism, memory hierarchy chapters); the stage names follow Dougall Johnson's description of the M1's P core (https://dougallj.github.io/applecpu/firestorm.html: instructions "are decoded to one or more uops", "dispatched from the queue to a scheduler", retired through a retire queue). Apple does not publish its pipeline's stages; the diagram is the textbook model -->

### 1.1 Instructions, pipelines, and issue width

A CPU executes **instructions**: small steps such as "add these two registers" or "load 8 bytes from this address". It
does not run them one at a time. A **pipeline** breaks each instruction into stages (fetch, decode, execute, write
back), so a new instruction can enter the first stage while earlier ones are in later stages. A **superscalar** core
goes further: it can start several instructions in the same **cycle** (one tick of the core's clock). A performance core
of an M3 starts 9 instructions per cycle, provided they do not wait on each other, and a cycle at about 4 GHz is
about 0.25 ns.
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/core-units.tsv (mov x 9.00, nop 8.98 per cycle) -->
<!-- src: Bytes/OPTIMIZATION.md (old) §1 "Instructions are cheap; waiting is expensive" (about 8 per cycle; cycle ~0.25 ns at ~4 GHz) -->

#### From one instruction at a time to a pipeline

The simplest core does everything for one instruction before it starts the next: fetch the instruction from memory,
decode what it asks for, execute it, write the result to a register. If each of those four steps takes a cycle, four
instructions take sixteen cycles. But each step uses different hardware, and while one instruction is being decoded the
fetch hardware sits idle. A pipeline puts the idle hardware to work: the second instruction is fetched while the first
is decoded.

| Instruction | cycle 1 | 2 | 3 | 4 | 5 | 6 | 7 |
|---|---|---|---|---|---|---|---|
| `I1` | fetch | decode | execute | write back | | | |
| `I2` | | fetch | decode | execute | write back | | |
| `I3` | | | fetch | decode | execute | write back | |
| `I4` | | | | fetch | decode | execute | write back |

Four instructions finish in seven cycles, and once the pipeline is full one instruction finishes every cycle. Shorter
stages also let the clock run faster, because the clock period must cover the slowest stage. Real cores split the work
into many more stages than four. Apple does not publish the depth, but the cost of a wrong branch guess (section 1.5,
about 17 cycles) is roughly the length of the path from fetch to the stage where a branch is resolved. A deep pipeline
pays for its clock speed there.
<!-- src: general background (the textbook four-stage illustration; the cycle counts are arithmetic on the table). The mispredict cost is from section 1.5's sources -->

A pipeline has two limits. Instruction **I2** may need **I1**'s result before it can execute, and a stall in any stage
holds up everything behind it. The next two subsections remove the first limit by running several instructions at once,
and the second by letting them overtake each other.

#### Superscalar issue and micro-ops

Inside the core, an instruction is split into smaller **micro-ops**, and some limits are counted in micro-ops rather
than instructions. A table-lookup instruction that reads four table registers costs more micro-ops than one that reads a
single register. The instruction `tbl` ([section 2.4](#24-table-lookup-tbl-and-tbx)) shows it: with a table of one or
two registers the M3 Ultra's core starts 4 of them per cycle, with three registers 1.9, and with four 1.3. Its variant
`tbx` with four registers runs 0.9 times per cycle.
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/insn.tsv (tbl 1 reg 4.00, 2 regs 4.00, 3 regs 1.94, 4 regs 1.34; tbx 4 regs 0.93) -->
<!-- src: Bytes/Benchmarks/RESULTS.md "What the cores can do: instruction and memory measurements (one P core)" table, re-measured 2026-11-21 (tbl 1-2 regs: 4/cycle; 3: 2.0; 4: 1.33; tbx 4: 0.92-0.97) -->

The core's width is a count of micro-ops per cycle at every stage, and each kind of micro-op has its own **execution
units** (the circuits that do the arithmetic) with a limited number of each. Dougall Johnson's measurements of the M1's
performance core, which the M1 Max also has, give the shape:

| One performance core of an M1 | Count |
|---|---|
| Micro-ops per cycle through the pipeline | 8 |
| Taken branches fetched per cycle | 1 |
| Integer units (all add; some multiply, divide, branch) | 6 |
| Load and store units | 4 (two take loads or stores, two take loads only) |
| Vector and floating-point units | 4 |
| Retire queue entries (coalesced) | about 330 |
| Renames in flight | about 623 |
| Branches, loads, stores in flight | about 144, 130, 60 |

Our own measurements of both machines agree with that, and show what two generations changed. Look at the second and the
last row: the newer core has more integer units and room for more stores, and about the same of everything else.

| One performance core | M1 Max | M3 Ultra |
|---|---|---|
| Instructions started per cycle (`nop`, which needs no unit) | 8.1 | 9.0 |
| Integer adds per cycle | 6.0 | 8.0 |
| Vector adds per cycle | 4.0 | 4.0 |
| Scalar multiplies per cycle | 2.0 | 2.0 |
| Loads per cycle; stores per cycle; both together | 3.1; 2.0; 3.8 | 2.9; 2.0; 3.6 |
| Instructions in flight, if they need no unit | 627 | 668 |
| Integer adds in flight; vector adds in flight | 343; 401 | 344; 390 |
| Loads in flight | 135 | 135 |
| Stores in flight | 103 | 120 |

The last four rows are the limits that decide how much independent work can go on while one load waits for memory.
<!-- src: Tools/probes/results/M1-Max-2026-12-28/core-units.tsv (nop 8.13, add x 5.97, add.16b 4.03, ldr x 3.10, str x 2.00, ldr + str 3.82), core-window.tsv (mov x 627, add x 343, add.16b 401, ldr x 135, str x 103) and insn.tsv (mul x 2.00); Tools/probes/results/M3-Ultra-2026-12-30/core-units.tsv (nop 8.98, add x 7.96, add.16b 4.00, ldr x 2.87, str x 2.00, ldr + str 3.61), core-window.tsv (668, 344, 390, 135, 120), insn.tsv (mul x 2.05). The filler rows are what one cache miss's window allows for each kind of instruction, so they are lower bounds on a structure's size. Dougall Johnson's page has about 60 stores in flight for the M1; our probe reads 103 -->
<!-- src: Dougall Johnson, "Apple Silicon M1: Firestorm" https://dougallj.github.io/applecpu/firestorm.html ("pipeline width of eight instructions per cycle", "Uops per cycle: 8", "Taken branches per cycle: 1"; six integer units, four load/store units (units 7 and 8 stores or load/store, 9 and 10 loads only), four SIMD units; "coalesced retire queue" ~330, "rename retire queue" ~623; in flight branches ~144, loads ~130, stores ~60; fetched 2026-11-27; the page's own figures are measurements of an M1 and some carry its question marks). Bytes/Benchmarks/RESULTS.md "What the cores can do" (vector add 4 per cycle, scalar mul 2 per cycle); Tools/probes/results/M3-Ultra-2026-11-29/insn.tsv (add.16b 4.00, zip1 4.00, ext 4.00, mul x (scalar) 2.00 per cycle; the same in M3-Ultra-2026-11-20) and extra/cpu-probe-insn.tsv (eor, eor3, bcax, shl, uzp1, rev32, addp, cmhs, sri: 3.9–4.0 per cycle; umaxv 3 cycles at 4 per cycle; scalar mul 3 cycles at 2). The M3 Ultra's core is a newer design than the M1's; its own widths other than those probe rows are not measured here -->

#### Out of order, and the window

The core also runs instructions **out of order**: while an earlier instruction waits for its inputs, later ones that do
not depend on it can run, within a window of a few hundred instructions. This is what lets two independent chains of
work overlap.
<!-- src: Bytes/OPTIMIZATION.md (old) §13 glossary "Out-of-order execution" -->

The mechanism has four parts, and each answers a problem of the one before.

1. **Fetch and decode** read instructions in program order, several per cycle, guided by the branch predictor
   (section 1.5), and split them into micro-ops.
2. **Rename** (section 1.3) gives every result a fresh physical register, so only true data dependencies remain, and
   places each micro-op in the **window**: a table, the **reorder buffer**, that keeps all in-flight micro-ops in
   program order. Johnson measures the M1's retire structures at about 330 coalesced entries (up to seven micro-ops
   each) and about 623 renames, and an out-of-order window of "just over 1000 (contrived) instructions" that issue.
3. The **scheduler** holds each micro-op until its inputs exist, then **issues** it to a free execution unit of the
   right kind. Whichever micro-op is ready goes first, regardless of program order. A load waiting on memory holds up
   only the instructions that use its result.
4. **Retire** removes micro-ops from the oldest end of the window, in program order, once they have finished. Only at
   retirement does a result become final. That is what lets the core throw away work on a wrong path or after a fault
   and still present the program with the results of a one-at-a-time machine.

The window is also why a long wait is survivable. A load that goes to memory takes hundreds of cycles (section 1.4); the
core keeps fetching, renaming, and executing independent instructions behind it until the window, or one of its limits
(135 loads, or 120 stores, on the M3 Ultra), fills up. If nothing independent is left, the core stalls. If the work
behind the load depends on it, the window cannot help. In the figure, the first load takes either 3 cycles (L1) or 18
(L2), as on the M1 Max, and the same eight instructions retire at different times depending on whether the core may
reorder.

<!-- viz: found-cpu-pipeline -->
Eight instructions: three loads, each followed by a dependent `add`, and two independent `add`s. The core fetches and
renames four a cycle (schematic), executes with the measured latencies, and retires in order. <!-- web -->In the animated figure each
instruction is a token that moves through fetch, rename, the scheduler, execute, done, and retire (a dashed arrow joins
each load to the `add` that waits for it, and lights while the load executes); the toggles switch in-order issue and
the first load's cache level.<!-- /web --> The cycle in which each instruction issues and retires:

| Setting | Issue cycle of #0 to #7 | Retire cycle of #0 to #7 | All retired by |
|---|---|---|---|
| Out of order, first load hits L1 (3 cycles) | 2, 5, 2, 5, 3, 6, 3, 3 | 5, 6, 6, 6, 6, 7, 7, 7 | cycle 7 |
| In order, first load hits L1 | 2, 5, 5, 8, 8, 11, 11, 11 | 5, 6, 8, 9, 11, 12, 12, 12 | cycle 12 |
| Out of order, first load goes to L2 (18 cycles) | 2, 20, 2, 5, 3, 6, 3, 3 | 20, 21, 21, 21, 21, 21, 21, 21 | cycle 21 |
| In order, first load goes to L2 | 2, 20, 20, 23, 23, 26, 26, 26 | 20, 21, 23, 24, 26, 27, 27, 27 | cycle 27 |

Out of order, the other two loads and the independent adds all run during the first load's wait, and nothing retires
early: retirement stays in program order, <!-- web -->so the figure shows the instructions that finished sitting in the window
until the oldest one is done.<!-- /web --><!-- book: so the instructions that finished sit in the window until the oldest one is done. -->
<!-- /viz -->
<!-- src: schematic simulation (probes: ~/Scratch/docs-split.noindex/probes/found-cpu/sim2.mjs); latencies: Bytes/Benchmarks/RESULTS.md "What the cores can do" (scalar add 1 cycle from the clock calibration, L1 load 3.0 cycles, L2 17.6 cycles). The width of 4 and the stage timing are illustrative -->

The M1's out-of-order resources also matter for a reason the figure does not show. The window must hold every
instruction from the oldest unfinished one to the newest fetched one. A loop whose iterations are independent keeps the
window full of useful work; a loop in which each iteration needs the previous one's result keeps most of the window
idle, which is the subject of the next subsection.

### 1.2 Latency, throughput, and dependency chains

Two numbers describe an instruction. Its **latency** is how many cycles pass before its result can be used. Its
**throughput** is how many of that instruction the core can start per cycle. On both of our machines, a vector `add` (an
add on several values at once, [section 2](#2-simd-and-neon)) has 2 cycles of latency and a throughput of 4 per cycle:
there are four 128-bit vector pipes (the units that execute vector instructions). `udot`, `pmull`, and `aese` have 3
cycles of latency and also run 4 per cycle, and `aesmc` has 2 cycles at 4 per cycle; an `aese` followed by an `aesmc` on
its result fuses into one operation, 3 cycles for the pair (2.7 on the M3 Ultra, where a chain of `aese` is that fast
too). Sections [2.8](#28-dot-products-udot) and [2.9](#29-carry-less-multiply-crc-aes-and-sha-instructions) describe
these instructions.
<!-- src: Bytes/Benchmarks/RESULTS.md "What the cores can do" table, re-measured 2026-11-21 with Tools/cpu-probe (clock 3.21 GHz from a scalar add chain; vector add 2.00 cycles, 4.0/cycle; udot, pmull, aese: 3 / 4; aesmc 2 / 4; aese+aesmc pair 3 / 3.9); Tools/probes/results/M3-Ultra-2026-12-30/insn.tsv (add.16b 2.01 / 4.00; udot.4s 3.01 / 4.02; pmull.1q 3.04 / 4.00; aese 2.68 / 4.00; aesmc 2.01 / 4.01; the pair 2.69 / 3.90) and Tools/probes/results/M1-Max-2026-12-28/insn.tsv (2.01 / 4.00; 3.02 / 4.01; 2.98 / 4.05; 3.01 / 4.01; 2.00 / 4.01; 3.01 / 3.92) -->

Latency and throughput answer different questions. Throughput says how many of an instruction the units can accept;
latency says how soon its result exists for the next instruction that reads it. An instruction with 3 cycles of latency
and a throughput of 4 per cycle can have 12 copies in flight at once, each at a different point in its 3 cycles: that is
how a core finishes 4 a cycle of something that takes 3 cycles to produce. But only if the 12 are independent.

Measuring throughput takes enough independent chains to cover the latency: at 4 per cycle and 3 cycles of latency, 12
instructions must be in flight. A test with only 8 chains reads every 3-cycle instruction as 8 ÷ 3 = 2.7 per cycle,
and `fmla` (4 cycles) as 2; with 16 chains, both run 4 per cycle, on the M1 Max and the M3 Ultra alike.
<!-- src: Bytes/Benchmarks/RESULTS.md "What the cores can do" (re-measurement note: 8 chains → 2.7; 16 chains → 4); "2026-11-20, M3 Ultra" (8 and 16 chains); Tools/probes/results/M3-Ultra-2026-12-30/insn.tsv (udot.4s 2.68 at 8 chains, 4.00 at 16; fmla.4s 2.05 and 4.00) and Tools/probes/results/M1-Max-2026-12-28/insn.tsv (2.62, 4.01; 1.99, 4.00) -->

Counting matches in a vector loop shows the same rule. Subtracting each block's compare result (all ones in a matching
lane) from one counter vector makes every `sub.16b` wait 2 cycles for the last: a 16-byte block every 2 cycles, 32 GB/s
at 4.05 GHz however few instructions the loop has. With four counters per test, one per block of a 64-byte pass, the
four vector pipes bound it instead: 61 GB/s for two tests, 107 GB/s for one (the L2's read rate there is 114 GB/s).
<!-- src: Bytes/Benchmarks/RESULTS.md "`RawSpan.countBytes`: counting matches without leaving the vector registers (2026-12-17, M3 Ultra, Swift 6.4.4; no baseline saved, one run)" (the table: 61 and 107 GB/s; "Four counters per test are the point": one counter, each `sub` waits 2 cycles, 32 GB/s at 4.05 GHz); LESSONS.md "Counting in vector lanes, and probing a core that prefetches pointers (2026-12-17)" -->

A **dependency chain** is a sequence of instructions where each needs the previous one's result. A chain runs at the
speed of its links' latencies, however wide the core is. A loop's longest chain is its **critical path**. So two loops
with the same instruction count can differ 2x in time. A field-parsing benchmark that folds every field into
`checksum = checksum * 31 + value` has 13 dependent multiplies per record, each waiting about 3 cycles for the last.
That chain takes longer than the parsing itself, so four different parsers all measure 19 µs; with a plain sum the real
differences show, 10 to 17 µs.
<!-- src: Bytes/OPTIMIZATION.md (old) §1 and §2 ("measure the code, not the benchmark": 13 dependent multiplies, 19 µs, then 10 to 17 µs) -->

The figure puts numbers on the idea: 24 `udot` instructions (3 cycles of latency; four vector pipes) divided into 1 to
12 chains. One chain finishes in 72 cycles, a third of an instruction per cycle, though the pipes could start 4. Four
chains cover 4/3 per cycle, and twelve chains reach the pipes' limit in steady state (the 24-instruction run includes
the ramp up and down, so it shows 3.0, not 4.0). The eight-chain row, 2.4 here and 2.67 in steady state, is the cap that
makes an eight-chain test misread `udot`.

<!-- viz: found-cpu-chains -->
24 `udot` instructions on a core with four vector pipes and 3-cycle latency, split into independent chains (greedy
schedule, lowest chain first):

| Chains | Cycles for 24 | Per cycle (24 instructions) | Per cycle, steady state |
|---|---|---|---|
| 1 | 72 | 0.33 | 0.33 |
| 2 | 36 | 0.67 | 0.67 |
| 3 | 24 | 1.00 | 1.00 |
| 4 | 18 | 1.33 | 1.33 |
| 6 | 13 | 1.85 | 2.00 |
| 8 | 10 | 2.40 | 2.67 |
| 12 | 8 | 3.00 | 4.00 |

A chain's rate is one instruction per 3 cycles, so `c` chains give `c ÷ 3` per cycle until the four pipes are full.
<!-- /viz -->
<!-- src: schematic schedule (probes: ~/Scratch/docs-split.noindex/probes/found-cpu/sim.mjs) of udot with latency 3 and 4 per cycle, both measured: Bytes/Benchmarks/RESULTS.md "What the cores can do" (udot 3 cycles, 4 per cycle); the steady-state column is chains ÷ latency capped at the 4 pipes, the formula in Tools/probes/README.md "insn" ("C chains can show at most C / latency per cycle") -->

**A chain in Swift, and what the compiler does with it.** The same shape in a small function, compiled with Xcode
27.3's Swift 6.4.4 (`xcrun swiftc -O`, then `xcrun objdump` on the object file). This is the first assembly listing in
the document, so its comments also explain the notation; [section 3](#3-reading-arm64-assembly) is the full primer.

```swift
@inline(never)
public func oneChain(_ values: UnsafePointer<UInt64>, _ count: Int) -> UInt64 {
    var h: UInt64 = 0
    var i = 0
    while i < count {
        h = h &* 31 &+ values[i]
        i += 1
    }
    return h
}
```

```asm
; oneChain's loop: x0 = pointer to values[i], x1 = elements left to do, x8 = h, x9 = scratch
; Notation: [x0], #0x8 is post-increment (use the address in x0, then add 8 to x0); "lsl #5" shifts the operand
; before the add; L0 is a label (the loop's first instruction, left out of the listing); b.ne reads the flags subs set.
ldr   x9, [x0], #0x8                    ; load values[i] (8 bytes) into x9, then x0 += 8 to point at the next element
sub   x9, x9, x8                        ; x9 = values[i] - h
add   x8, x9, x8, lsl #5                ; h = x9 + (h << 5), i.e. values[i] + 31 * h
subs  x1, x1, #0x1                      ; one element fewer to do; the "s" also sets the condition flags
b.ne  L0                                ; if that result was not zero, jump back to L0 for the next element
```

LLVM replaced `h * 31` with `(h << 5) - h`, folded the load in, and left a chain of two dependent instructions per
element (`sub` reads `h`, then `add` reads the `sub`'s result and `h`): at least two cycles an element however wide the
core is, since each takes a cycle or more. A version with four accumulators, each over every fourth element, compiles to
four such chains in one loop body of 19 instructions for 4 elements (against 5 for 1). Its chains still take two
dependent instructions per element, but each chain now advances once per four elements, so the chain allows 2 cycles per
4 elements and the pipeline's width (19 instructions at up to 9 a cycle is at least 2.1 cycles) sets the pace. These are
instruction counts, not timings, and the two functions compute different hashes: the comparison shows the shape of the
dependency, not a drop-in change.
<!-- src: probe, Xcode 27.3 Swift 6.4.4: ~/Scratch/docs-split.noindex/probes/found-cpu/chains.swift, `xcrun swiftc -O -parse-as-library -c`, `xcrun objdump -d --no-show-raw-insn --symbolize-operands` (oneChain's loop: ldr, sub, add lsl #5, subs, b.ne; fourChains: 4 sub/add pairs, 2 ldr and 1 ldp, 19 instructions in the loop body counting the index update and both exits); the scalar add chain at 1 cycle per instruction is the clock calibration in Bytes/Benchmarks/RESULTS.md "What the cores can do" -->

The remedy is **independent chains**: give the core several unrelated pieces of work at once. The ChaCha20 cipher with
four blocks in flight is four dependent chains of quarter-rounds (the cipher's basic step), with the vector pipes half
idle; with eight blocks in flight, sealing 1 MB goes from 1.00 to 1.34 GB/s.
<!-- src: Bytes/Benchmarks/RESULTS.md "ChaCha20-Poly1305 against CryptoKit" ("ChaCha20 eight blocks at a time ... 1.00 → 1.34"); Bytes/IMPROVEMENTS.md (same); AGENTS.md "Vector code needs independent chains" and old OPTIMIZATION.md §10 say +36%, which the recorded 1.00 → 1.34 GB/s doesn't match, so the GB/s are given -->

A loop is **compute-bound** when the core's arithmetic units limit it, and **memory-bound** when memory delivery does.
A loop that runs as fast from cache as from main memory is compute-bound.
<!-- src: Bytes/OPTIMIZATION.md (old) §13 glossary "Compute-bound, memory-bound" -->

A loop that is neither of those is **latency-bound**: its chains are too few or too long for the units to fill. The
three bounds each have a different fix (fewer instructions, fewer bytes moved, more independent chains), which is why
the first question about a slow loop is which one it has (sections 1.8 and [5](#5-measuring)).

### 1.3 Registers and the register file

A **register** is a storage slot inside the core, and the only place instructions operate on directly. ARM64 has 31
general-purpose 64-bit registers and 32 vector registers of 128 bits. A value in a register costs nothing to access; a
value in memory must be loaded and stored around each use. A value must be in memory whenever its address is needed:
passing it `inout` or calling a non-inlined `mutating` method hands out a pointer, so it lives in memory for the whole
function, even on paths that never make the call. Moving a register's value to the stack is a **spill**. [Section
4](#4-how-swift-becomes-machine-code) and [Part II, section 1](OPTIMIZATION.md#1-keep-hot-state-in-registers) of the
optimization guide return to this constantly.
<!-- src: Bytes/OPTIMIZATION.md (old) §1 "Registers are free; memory costs" (31 general-purpose, 32 128-bit vector registers; spill) -->

#### Register renaming

The 31 and 32 are **architectural registers**: the names the instruction set gives the program. The core has far more
**physical registers**, the circuits that actually store values, and **renaming** maps each name to a physical register
anew every time an instruction writes it. Johnson estimates the M1 P core's physical files at roughly 380 to 394 integer
and 432 vector registers (he marks both with question marks).

Renaming exists because a program reuses names for unrelated values. Take `ldr x1, [x0]` (slow, it may miss the cache),
`add x2, x1, #1` (needs the load), then a second, unrelated `add x1, x5, #5` and `add x6, x1, #1`. The third instruction
only writes `x1`, but a core without renaming must not write `x1` before the second instruction has read the load's
value (a **write-after-read** hazard) or before the load itself has written it (**write-after-write**), so it waits for
the load. The fourth waits behind it. With renaming, the load writes one physical register and the third instruction
writes another; nothing links them, and the last two run during the load's wait. Only the **true** dependencies remain:
an instruction waits for a value that another instruction will produce, never for a name.

<!-- viz: found-cpu-rename -->
Renaming the four instructions in turn (the physical register numbers are illustrative):

| Step | Architectural | Renamed | The instruction waits for |
|---|---|---|---|
| `ldr x1, [x0]` | `x1` | writes `p32` | the cache |
| `add x2, x1, #1` | reads `x1` | reads `p32`, writes `p33` | the load |
| `add x1, x5, #5` | writes `x1` again | writes `p34` (the old `p32` is untouched) | nothing |
| `add x6, x1, #1` | reads `x1` | reads `p34`, writes `p35` | nothing |

Without renaming, the third waits for the load and the second add (name reuse), and the fourth waits for the third.
<!-- /viz -->
<!-- src: general background (renaming, hazards: Hennessy and Patterson); register-file sizes: https://dougallj.github.io/applecpu/firestorm.html (integer "~380-394?", FP/SIMD "~432?", fetched 2026-11-27); the example is constructed for this document -->

Rename does a second job. When a `mov` only copies a register, the core can make the new name point at the same physical
register and execute nothing. Johnson lists the moves the M1 eliminates this way (`mov x0, x1` between 64-bit registers,
`mov v0.16b, v1.16b`, `movi v0.16b, #0`, `mov x0, #0`, and `nop`), and it shows in our measurements: a `bfi` (bit-field
insert) that the compiler preceded with a `mov` added an instruction to LZBITMAP's loop and no cycles, because the move
is eliminated at rename. That is why an instruction count can rise while a loop's time stays put (section 5).
<!-- src: https://dougallj.github.io/applecpu/firestorm.html (eliminated: mov x0,#0; mov x0,x1 "usually, 64-bit only"; movi v0.16b,#0; mov v0.16b,v1.16b "usually"; nop; not mov w0,w1); LESSONS.md "`bfi` is destructive" (+1 instruction, no cycles: the move is eliminated at rename) -->

#### Scarce registers

Registers are scarce, so more work in a loop is not always free. ChaCha20's eight-block loop already uses all 32 vector
registers. Replacing the rotate-by-8 with a one-instruction `tbl` byte shuffle needs a register for the shuffle's
table, and the double round grows from 264 to 323 instructions in spills, so we keep the longer rotate.
<!-- src: AGENTS.md "Register pressure beats instruction choice" (264 to 323; reverted) -->

The architectural count is the limit that matters to the compiler, because the program can only name 31 and 32
registers. The large physical file lets many iterations of a loop be in flight at once; it does not give one iteration
more names to use. A loop that needs more live values than names spills, and each spill is a store and a load, which
section 1.6 prices.

### 1.4 The memory hierarchy, cache lines, and prefetching

Main memory is far away (more than 100 ns, in which a core could start 4,000 instructions), so the CPU keeps recently
used data in small fast **caches**. Memory moves in fixed-size blocks called **cache lines**: 128 bytes on Apple silicon
(64 on most x86 chips). The first level (L1) is 4 cycles away on the M3 Ultra; the second (L2) is shared by a cluster of
cores. We measure how far away each level is with a **pointer chase**: a loop of loads in which each load's address is
what the previous load read, so that no two can overlap. The **working set** is how much memory the loop walks through,
in random order. Look for the steps: each time the working set outgrows a cache, a load costs several times more.

| Working set, M3 Ultra | Time of one load |
|---|---|
| 16–128 KB (L1) | 1.0 ns (4 cycles) |
| 256 KB–2 MB (L2) | 4.5–6.1 ns (18–25 cycles) |
| 4–12 MB (the far end of L2) | 7.5–9.5 ns (30–37 cycles) |
| 16 / 32 / 64 MB | 25 / 41 / 75 ns (system-level cache, and page walks) |
| 128 MB–1 GB (DRAM) | 122–129 ns (about 520 cycles) |

<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/mem-latency.tsv (16–128 KB 1.00–1.01 ns, 4.0 cycles; 256 KB 4.53, 2 MB 6.07; 4 MB 7.53, 8 MB 8.49, 12 MB 9.45; 16 MB 25.28, 32 MB 40.99, 64 MB 75.15; 128 MB 121.82 to 1 GB 129.42) -->

#### What a cache does

A cache is a small memory that holds copies of recently used lines. A load first looks in L1: the address's low bits
pick a **set** (a handful of places a line with that address may live), and the rest of the address is compared against
what is stored there. A match is a **hit** and the data arrives in about 4 cycles. A **miss** goes to L2, and a miss
there goes on to the shared **system-level cache** and then to DRAM; the line is brought into the caches on its way
back, and an older line is evicted to make room. Each level is larger and slower than the last. On the M3 Ultra, each P
core has a 128 KB L1 data cache and a 192 KB L1 instruction cache, and six P cores share a 16 MB L2.

Two consequences matter for code. First, a line is the unit of transfer: touching one byte brings in all 128, which is
eight 16-byte NEON registers' worth. Reading bytes in order uses every byte of every line it fetches; reading one byte
from each of many lines uses 1/128 of the traffic. Second, a program's speed depends on its **working set**, the data it
touches repeatedly, relative to those capacities. The table shows the cost of crossing each boundary.
<!-- src: Tools/probes/results/M3-Ultra-2026-11-29/machine.tsv (hw.perflevel0.l1dcachesize 131072, l1icachesize 196608, l2cachesize 16777216, cpusperl2 6; hw.cachelinesize 128; the same in M3-Ultra-2026-11-20); the set-and-tag lookup is general background (Hennessy and Patterson) -->

#### The latency ladder

The same measurement on both machines, with a bar for each step under the animation (the linear scale shows how small
L1's share is next to DRAM's, the log scale shows each step):

<!-- viz: found-cpu-latency -->
Pointer-chase load-to-use latency, one pointer per 128-byte line in random order. <!-- web -->In the animated figure a load leaves
the core, asks L1,<!-- /web --><!-- book: A load asks L1, --> then (on each miss) L2, the system-level cache, and DRAM, <!-- web -->and the data travels back through the same levels; the working set you pick
decides which level answers<!-- /web --><!-- book: and the data travels back through the same levels; the size of the working set decides which level answers --> (64 KB: L1; 1 MB: L2; 8 to 64 MB: the far end of L2 and the system-level cache; 256 MB:
DRAM). Because each load's address is the previous load's result, the next load starts only when the data is back,
<!-- web -->so the figure's badge is the cost of every pointer followed:<!-- /web --><!-- book: so this is the cost of every pointer followed: -->

| Working set | M3 Ultra | M1 Max |
|---|---|---|
| 64 KB (L1) | 1.00 ns (4.0 cycles) | 0.94 ns (3.0 cycles) |
| 1 MB (L2) | 5.94 ns (21.5 cycles) | 5.46 ns (17.6 cycles) |
| 8 MB | 8.49 ns (34.4 cycles) | 8.44 ns (27.1 cycles) |
| 16 MB | 25.3 ns (98.2 cycles) | 40.3 ns (129 cycles) |
| 32 MB | 41.0 ns (166 cycles) | 79.2 ns (254 cycles) |
| 64 MB | 75.2 ns (305 cycles) | 116 ns (374 cycles) |
| 256 MB (DRAM) | 128 ns (520 cycles) | 125 ns (403 cycles) |
<!-- /viz -->
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/mem-latency.tsv and Tools/probes/results/M1-Max-2026-12-28/mem-latency.tsv, the rows of these sizes; 32 MB read 32.8, 40.8, and 41.0 ns and 64 MB 66.5, 64.1, and 75.2 in the M3 Ultra's sets of 11-29, 11-20, and 12-30 -->

Two things stand out. In nanoseconds the two machines are nearly equal at both ends, L1 and DRAM: two generations
brought more cycles per second, and a load takes more of them. In between, the M3 Ultra's larger caches answer what the
M1 Max has to fetch from memory. (The 16–64 MB rows are the system-level cache and page walks together, and move by up
to 25% from run to run.)

A DRAM load on the M3 Ultra costs about 520 cycles, and the core can start up to 9 instructions in each of them: more
than 4,600 instruction slots, which is what the window and the prefetcher exist to fill. The pointer chase is the worst
case by construction, since each load needs the previous one's result, so no two overlap. Independent loads do overlap:
the core keeps many misses in flight at once (**memory-level parallelism**). One M3 Ultra core reads 78 GB/s from DRAM
at a latency of about 128 ns, and 78 GB/s times 128 ns is about 10 KB, roughly 78 lines in flight at every moment. A
dependent walk (a linked list, a tree, a Huffman decode that reads the table entry before knowing the next index) pays
the ladder on every step; an independent scan pays it once and then streams.
<!-- src: arithmetic on Tools/probes/results/M3-Ultra-2026-12-30/summary.tsv (one core reads, memory 78.2 GB/s) and mem-latency.tsv (256 MB: 128.24 ns, 520.2 cycles): 78.2e9 × 128.2e-9 = 10.0 KB, ÷ 128 B = 78 lines (Little's law); 9 instructions per cycle from core-units.tsv; 520 × 9 = 4,680 slots -->

A pointer chase whose stored values look like pointers is not a fair latency test on the M3: its data memory-dependent
prefetcher scans loaded lines for values that look like addresses and fetches their targets, so a chase over plain
pointers overlapped its misses at any filler size until the test stored the pointers XORed with a key. Latency over
a random cycle of lines (the ladder above) is not helped by it, because the prefetcher cannot run far enough ahead of
a random chain to matter.
<!-- src: LESSONS.md "Counting in vector lanes, and probing a core that prefetches pointers (2026-12-17)" (the M3's data memory-dependent prefetcher chases pointers it finds in memory; latency probes over random chains are unaffected); Tools/probes/README.md "`core`" (the pointer prefetcher item: misses overlapped at any filler count up to 4,096 until the pointers were stored XORed; mem's single latency chase isn't helped by it) -->

A vector load is also a little slower than a scalar one. One third-party instruction-timing suite reads the M1's scalar
load-to-use latency as three cycles and the vector one as five. Our pointer-chase numbers are for scalar loads.
<!-- src: https://github.com/ocxtal/insn_bench_aarch64/blob/master/optimization_notes_apple_m1.md ("The latency of load operations appears to be three cycles in the scalar and five in the SIMD/fp domain", fetched 2026-11-27) -->

#### Pages and the TLB

Programs address virtual memory, and the core translates each address to a physical one through a table walked in
memory. A small cache of recent translations, the **TLB**, makes this free in the common case; Apple's pages are 16 KB.
A working set larger than the TLB's reach adds a **page walk** to every miss. We attribute the 16 and 32 MB rows above
to both the system-level cache and page walks, since its random order visits pages in no useful pattern.
<!-- src: Tools/probes/results/M3-Ultra-2026-11-29/machine.tsv (hw.pagesize 16384; the same in M3-Ultra-2026-11-20); Bytes/Benchmarks/RESULTS.md "What the cores can do" (chase "random across 16 KB pages, so working sets beyond the TLBs' reach include page walks") -->

#### Bandwidth and prefetching

The M3 Ultra's performance-core clusters have 16 MB of L2 shared by 6 cores; the M1 Max's have 12 MB shared by 4.
<!-- src: Writeups/M1-Max-vs-M3-Ultra.md "The machines" table, "P-cluster L2" row -->

Sequential reads are fast because the hardware **prefetches**: it detects the pattern and loads lines before the program
asks. On the M3 Ultra one core reads about 78 GB/s from memory (132 GB/s from L1), and all cores together about 253
GB/s, nearly reached at 16 threads and flat to 32. The 819 GB/s on the specification sheet are shared with the graphics
processor and the Neural Engine, and the processor cores get at most about 31% of them. One core writes about 122 GB/s
to a large buffer, more than it reads from memory.
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/summary.tsv (one core reads: L1 131.7, memory 78.2 GB/s; all cores 253 at 24 threads), mem-threads.tsv (16 threads 246.1, 24 252.8, 32 250.5; 253 / 819 = 31%), mem-bandwidth.tsv (write 122.5 GB/s at 256 MB) -->

A second test shows what the caches add: with each thread reading its own 32 KB buffer, one core reads 168 GB/s and 24
threads together 3.6 TB/s (148 GB/s each, one L1 per core); with 1 MB each, 115 GB/s for one and 2.3 TB/s for 24 (95
each, from the L2s). Stores to a 256 MB buffer run 124 GB/s from one core and 241 GB/s from 32.
<!-- src: Tools/probes/results/M3-Ultra-2026-11-29/extra/cpu-probe-bandwidth.tsv (read, 32768 B per thread: 1 thread 167.9 GB/s, 24 threads 3557.6, 148.2 each; read, 1048576 B: 114.7, 2276.8, 94.9 each; store, 268435456 B: 1 thread 124.4, 32 threads 241.2); a different loop from the probe's mem-bandwidth read, which is why one core reads 130 GB/s from L1 there -->

On the M1 Max one core reads 56 to 60 GB/s and all ten 124 GB/s, so beyond the first few, more cores
add little for a pure read. One core writes 63 GB/s there, half of what the M3 Ultra's does.
<!-- src: Tools/probes/results/M1-Max-2026-12-28/summary.tsv (one core reads, memory 60.4; all cores 124 at 9 threads), mem-threads.tsv (1 thread 55.9), mem-bandwidth.tsv (write 63.2 GB/s at 256 MB) -->

<!-- viz: found-cpu-bandwidth -->
Read bandwidth, each thread reading its own 256 MB buffer:

| Threads | M3 Ultra (GB/s) | M1 Max (GB/s) |
|---|---|---|
| 1 | 78.3 | 55.9 |
| 2 | 117.3 | 86.9 |
| 4 | 188.3 | 100.4 |
| 8 | 223.6 | 119.4 |
| 10 | 239.1 | 123.2 |
| 16 | 246.1 | |
| 24 | 252.8 | |
| 32 | 250.5 | |

One M1 Max core already reads nearly half of what all ten can. The M3 Ultra's curve rises to about 16 threads and then
flattens: the last 16 cores add 2%. The 2 to 4 thread rows depend on where the scheduler puts the threads and move
between runs, so read the curve's shape, not those rows.
<!-- /viz -->
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/mem-threads.tsv and Tools/probes/results/M1-Max-2026-12-28/mem-threads.tsv, 256 MB a thread; 250.5 / 246.1 = 1.02 -->

Prefetching also explains a negative result. A software prefetch added to CRC-32 on the M1 Max did not help, because the
fold already ran at the memory rate; a prefetch distance of 8 KB hurt.
<!-- src: Writeups/M1-Max-vs-M3-Ultra.md; Bytes/OPTIMIZATION.md (old) §15 "What did not help" (software prefetch on CRC-32; a distance of 8 KB hurt) -->

### 1.5 Branches, prediction, and mispredicts

A **branch** is an instruction that may change which instruction runs next (`if`, a loop's end, a bounds check). The
core cannot wait to find out which way it goes, so it predicts and runs ahead (**branch prediction**). A wrong guess (a
**mispredict**) throws away the work done on the wrong path: 17 to 18 cycles on both of our machines. Predictable
branches, such as a bounds check that always passes, are nearly free; unpredictable ones are not.
<!-- src: Bytes/OPTIMIZATION.md (old) §1 "Branches are guesses" (~15 cycles); Tools/probes/results/M3-Ultra-2026-12-30/core-mispredict.tsv (a `cbz` on random bytes, half zero: 10.83 cycles per branch against 2.00 for all zero, 17.7 cycles per mispredict) and Tools/probes/results/M1-Max-2026-12-28/core-mispredict.tsv (10.52 against 1.99, 17.1) -->

#### Why the core must guess

The front end fetches up to 9 instructions a cycle, but a branch's condition may depend on a load still in flight, so it
is not known for tens of cycles. Waiting would empty the pipeline at every branch, and in ordinary code branches are
frequent. So the core picks a direction, fetches along it, and executes those instructions
**speculatively**: their results are held in the window and become final only when the branch retires and was guessed
right. Johnson's measurements show the M1 holds about 144 branches in flight, so it can be many guesses deep.

The price is the time that a corrected fetch needs to travel the pipeline to the execute stage. A core that can start 9
instructions a cycle and waits for 17 cycles forgoes up to 9 × 17 = 153 of them for each mispredict, and the discarded
work on the wrong path comes on top.
<!-- src: https://github.com/ocxtal/insn_bench_aarch64/blob/master/optimization_notes_apple_m1.md ("The branch misprediction penalty is probably 13 or 14 cycles", fetched 2026-11-27, which our probes don't confirm: 17.1 on the M1 Max); https://dougallj.github.io/applecpu/firestorm.html (branches in flight ~144); 17.7 and 17.1 as above; 9 × 17 is arithmetic -->

<!-- viz: found-cpu-mispredict -->
A mispredicted branch, in seven steps. <!-- web -->In the animated figure each instruction is a token: the front end<!-- /web --><!-- book: The front end --> (fetch, decode,
rename) feeds the window, the window feeds the execute stage, and retirement is in program order.

1. The window holds four older instructions. The front end reaches a branch whose condition is still being computed, and
   the predictor guesses.
2. The core runs ahead along the guess: guessed instructions stream through fetch, decode, and rename into the window.
3. The condition arrives at the execute stage and the guess was wrong: every younger instruction is on the wrong path.
4. Flush: the wrong-path work is discarded, including results already computed; the older instructions and the branch
   itself were right, so they retire.
5. A redirect travels back to fetch with the correct target; nothing useful is in flight.
6. Fetch, decode, and rename refill the pipeline; no correct instruction has reached the execute stage.
7. About 17 cycles after the branch resolved, correct instructions start to execute.

A correct guess costs nothing: the work already in the window counts.
<!-- /viz -->

#### How the predictor guesses

Hardware predictors keep a history of recent outcomes and look up what happened the last time the history looked like
this. The simplest is a small counter per branch (taken often means predict taken). Better ones index tables with the
branch's address combined with a record of the last several branches' outcomes, so a pattern such as "taken, taken, not
taken, repeat" is learned exactly. Apple does not publish its predictor, but one measurement shows how much it
remembers. Compressing the same 4–64 KB input over and over lets the M1 learn the input's match outcomes, and a
benchmark built that way shows our encoder 7–16% behind libzstd at equal instruction counts. With a different body each
call, both sides cost 30% more cycles and the gap becomes −2.3 to +0.7%. A benchmark that repeats one small input
measures the predictor's memory as much as the code.
<!-- src: general background (counters, history-indexed tables: Hennessy and Patterson); LESSONS.md "Compressing one input over and over lets the branch predictor learn it" (M1's predictor memorizes a 4–64 KB input's match outcomes; 7–16% behind libzstd at level 3 with instructions at parity; a different body each call cost both sides 30% more cycles) -->

A loop's own branch is the easy case: taken 999 times and not taken once, it is right 999 times in 1,000 even if the
predictor only ever says "taken". A branch on the data (is this bit set, does this candidate match) is the hard case,
because the data is the entropy the compressor is removing.

The measured example is the LZMA range decoder, the arithmetic decoder that turns LZMA's compressed bits back into
symbols. LLVM (the optimizer and code generator inside the Swift compiler, [section
4.1](#41-the-pipeline-sil-then-llvm)) turned `one ? 1 : 0` (the next decoded bit) into a branch that mispredicts about
half the literal bits. Taking the bit from the arithmetic borrow instead, `(UInt64(code) &- UInt64(bound)) >> 63`,
removes the branch and cuts cycles by 20%. The other branch in that loop, the normalization test, predicts well: every
branchless form of it was 2–10% slower. Whether arithmetic beats a branch depends on how well the branch predicts.
<!-- src: AGENTS.md "LZMA decoding (the decoder agent)" (one ? 1 : 0; borrow bit cut cycles 20%; normalization branchless forms 2–10% slower) -->

The counters show it in cycles. An LZMA decoder built like the C reference discards 52% of its cycles to mispredictions
(Apple's Compression framework: 34%) and loses 32% of its cycles in the front end (against 8%), with 67% more branches
per byte; with the borrow bit and deferred normalization, about 27% are discarded on one stream. In the Zstandard
encoder's `dfast` strategy (level 3 on the `dickens` test file, on the M1 Max), about 40% of cycles are discarded when
the match tests branch, and 70% of the mispredictions are in those tests; the fix makes each test one compare with
nothing to branch on before it. "Discarded" is the share of cycles spent on work that is thrown away, and the CPU
Counters instrument in Instruments reports it (section 5).
<!-- src: Bytes/Benchmarks/RESULTS.md (LZMA decoder table and paragraph: "52% of its cycles discarded (mispredictions) and 32% lost in the front end, against Compression's 34% and 8%, with 67% more branches per byte (13.5 against 8.1)"; "After step 7, seg0 was 27% discarded"); LESSONS.md "Branch mispredictions bound dfast" (dickens level 3: about 40% of cycles discarded, 70% of the mispredictions the match tests themselves); Tools/README.md "counters" (bottlenecks: useful / discarded / delivery / processing) -->

A lookup written as control flow is the same trap. Base64's character lookup as a `switch` over ranges, or as an `if`
chain (LLVM compiles the two identically), runs 2.4–6.3x slower than a table on random input, with 36–49% of its cycles
discarded, at the same or fewer instructions. Patterned input makes the same code 2–3x faster, so a branchy
version has to be measured on input as random as the real data.
<!-- src: LESSONS.md "Counting in vector lanes, and probing a core that prefetches pointers (2026-12-17)" ("A lookup written as control flow mispredicts on random data": 2.4–6.3x slower than a table, 36–49% of cycles discarded; patterned fixture 2–3x faster); FastSwiftExamples/RESULTS.md "Side experiment: the lookup as a `switch` or an `if` chain (2026-12-17)" -->

A branch that is not worth removing, a rare error path, should stay a branch and cost nothing when it falls through. A
branch the data decides, which is a coin flip, is worth turning into arithmetic or a SIMD mask ([section
2.6](#26-comparing-and-reducing-cmeq-cmhs-umaxv)) when the arithmetic is short. The M1 also handles only one taken
branch per cycle, so code that jumps every few instructions cannot be fetched at the full 8 a cycle even when every jump
is predicted. (We haven't measured this on the M3.)
<!-- src: https://dougallj.github.io/applecpu/firestorm.html ("Taken branches per cycle: 1") -->

### 1.6 Stores, forwarding, and why memory-resident values are slow

A **store** writes a register to memory; a later **load** of the same address must get that value. A core can often pass
the stored value straight to the waiting load (**store-to-load forwarding**) without waiting for the cache, but a value
that is stored and immediately reloaded still adds latency to the chain that carries it. This is the cost behind
"keep the cursor in registers": a cursor (Bytes' reader or writer, which tracks a position in the data) kept in memory
does a store and a load around every field.
<!-- src: general background (definition); the cost claim is the register-vs-memory argument in Bytes/OPTIMIZATION.md (old) §1 and §5. No repository measurement isolates forwarding itself. -->

#### The store buffer

A store cannot write the cache the moment it executes: it might be on a wrong path, and an older instruction might still
fault. So an executed store waits in a **store buffer**, in program order, and writes the cache only after it retires. A
load that comes later in program order must see those buffered stores. The core therefore compares the load's address
against every older store in the buffer. If one matches, it hands over that store's data (forwarding); if none does, the
load reads the cache. The M1 has room for about 60 stores in flight.

Forwarding is not free. A third-party measurement of the M1 gives a store followed by a load of the same address a
turnaround of "five or six cycles", against 3 for a load that hits L1 there. A chain carried through memory (store,
reload, compute, store again) pays that on every link, on top of the arithmetic. Two cases show it. A bit writer that
reloads the partly written byte from memory on every bit write makes consecutive writes wait on forwarding, so
`BytesWriter` keeps that byte in a register. And in our decoder for LZRAVEN (one of Apple's compression formats),
computing the next literal's context from the whole stored byte makes each literal's two symbols serial with the next
literal's, with a forwarding on top. Taking the context from the high nibble moves the `mozilla` test file from 18.0 to
12.7 cycles per byte.
<!-- src: https://github.com/ocxtal/insn_bench_aarch64/blob/master/optimization_notes_apple_m1.md ("Turnaround latency for a load operation from the same address after a store ... looks like five or six cycles", fetched 2026-11-27, a third-party measurement of the M1); Dougall Johnson page (stores ~60 in flight); Bytes/Sources/Bytes/BytesWriter.swift `_partial` comment ("that reload made consecutive bit writes wait on store-to-load forwarding"); Bytes/Benchmarks/RESULTS.md "Fixes found while measuring (all in `BytesWriter`)" (bit writes reloaded the partly written byte); Bytes/Benchmarks/RESULTS-lzraven.md via Bytes/OPTIMIZATION.md (old) "Find what the load is waiting on" (18.0 to 12.7 cycles per byte, "with a store-to-load forwarding on top") -->

Stores are also where the two machines differ most. On the M1 Max, copies of short-distance back-references (a
decompressor copying bytes it wrote 1–7 positions earlier) are 1.6–1.85x slower than on the M3 at identical instruction
counts, and plain stores to a large buffer are half as fast (63 against 122 GB/s). We don't know the cause of that gap.
The shape of the copy matters more than the gap: a distance-2–7 copy through an out-of-line variable-width fill takes 3x
the instructions of a distance-8 copy, while one 16-byte load, two `tbl`s, and stores from registers (so no load waits
on a store) cut those rows from 27.4–34.0 µs to 12.5–12.8 µs on the M1 Max. The ratio of up to 1.85x between the
machines is for the slower path.
<!-- src: Bytes/OPTIMIZATION.md (old) §15 "What did not help" (1.6–1.85x for the back-references); Bytes/Benchmarks/RESULTS.md "Not done" ("Raw SIMD stores run 62 GB/s on the M1 Max"; M1 Max side) and "2026-11-20, M3 Ultra" (baseline m3-final): BytesBenchmarks row "Write: Raw SIMD store (reference), in cache (4 MB)" 36,639 ns (114 GB/s; was 113 on the M3 in that note), 114/62 = 1.85; forwarding "consistent with ... but no probe was run"); Writeups/M1-Max-vs-M3-Ultra.md "Short copies" ("A guess ... not probed"); correction: Bytes/Benchmarks/RESULTS.md "2026-11-27, later: short back-references from registers" (distances 2–7, 3–32 B: 27.4–34.0 µs → 12.5–12.8 µs, `copyShortMatch`), LESSONS.md "A short back-reference is a pattern, not a copy" ("The note blamed store forwarding; the instruction counts (3x a distance-8 copy) said the path") -->

### 1.7 Performance cores, efficiency cores, and clocks

Both of our machines have two kinds of cores. **Performance cores (P cores)** are fast and wide; **efficiency cores (E
cores)** are slower. (From the M5 on there are up to three kinds: [the processors](#what-is-on-the-chip).) The M3 Ultra
has 24 P and 8 E cores; the M1 Max has 8 P and 2 E. Over 773 Bytes benchmarks whose instruction counts are identical on
both machines, one M1 Max core takes 1.31x as long as one M3 Ultra core; the clock ratio is 1.25 (4.05 against 3.23
GHz), so the M3 does about 4% more per clock. Work spread over all cores follows the core count instead: our parallel
DEFLATE encoder and decoder are 3.4x to 3.6x apart.
<!-- src: Writeups/M1-Max-vs-M3-Ultra.md "The short version" items 1-2 (1.31; clock 1.25; 4%); lanes.tsv of Tools/probes/results/M3-Ultra-2026-12-30 and Tools/probes/results/M1-Max-2026-12-28 (mozilla level 6, all cores: encode 64.4 / 17.8 = 3.6, decode 7.8 / 2.3 = 3.4) -->

E cores change how work should be split. Our parallel DEFLATE encoder and decoder cut a file into pieces, and each
worker takes the next piece from a queue when it has finished one. With the 8 E cores added to the 24 P cores of the M3
Ultra, compressing the `mozilla` file of the Silesia test corpus takes 17.8 ms instead of 20.7, and decompressing it 2.3
ms instead of 2.8. An earlier decoder gave each worker an equal share instead: on the M1 Max it became 20–35% *slower*
when the E cores joined, because all the others waited for them.
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/lanes.tsv (mozilla level 6: encode 24 lanes 20.7, 32 lanes 17.8; decode 2.8, 2.3); Writeups/M1-Max-vs-M3-Ultra.md "M1 Max-specific optimizations explored" ("one segment per lane split evenly, had 9–10 lanes 20–35% slower") -->
Part II (["Static splits and efficiency cores"](OPTIMIZATION.md#static-splits-and-efficiency-cores)) has the
measurements.
<!-- src: Tools/probes/results/M3-Ultra-2026-12-16/lanes.tsv (mozilla level 6 decode: 24 lanes 2.9 ms, 32 lanes 2.5; dickens level 6: 0.7 and 0.6); Tools/probes/results/M3-Ultra-2026-11-29/lanes.tsv (mozilla level 6 decode: 24 lanes 3.0 ms, 32 lanes 2.5; dickens level 6: 0.7 and 0.6) against M3-Ultra-2026-11-20/lanes.tsv (3.0, 2.8; 0.7, 0.7), segments.tsv identical in segment counts; Bytes/Benchmarks/RESULTS.md "Parallel lanes: the efficiency cores help both codecs now" (re-run 2026-11-21); "2026-11-20, parallel DEFLATE: no fallback at any lane count; joins overlap decoding" (32 lanes up to 23% less time than 24); AGENTS.md "Efficiency cores" lesson and "Speculation must fail locally" -->

#### What differs between the two kinds

Each core type is a different design with its own caches, and the cores share an L2 in clusters. The M3 Ultra's `sysctl`
values:

| | P cores | E cores |
|---|---|---|
| Count | 24 | 8 |
| L1 data cache | 128 KB | 64 KB |
| L1 instruction cache | 192 KB | 128 KB |
| L2 | 16 MB, shared by 6 cores | 4 MB, shared by 4 cores |

The M1 Max has two clusters of 4 P cores with 12 MB of L2 each, and 2 E cores with 4 MB. A job that is not split evenly,
or a latency-bound thread, runs at the speed of the core it lands on. The slowest segment of a statically divided job
sets its finish time, which is why a queue-fed decoder gains from the E cores where an evenly split one loses: a worker
on an E core takes fewer chunks.
<!-- src: Tools/probes/results/M3-Ultra-2026-11-29/machine.tsv (hw.perflevel0/1 physicalcpu, l1dcachesize, l1icachesize, l2cachesize, cpusperl2; the same in M3-Ultra-2026-11-20); Writeups/M1-Max-vs-M3-Ultra.md "The machines" table (M1 Max L2 12 MB) -->

#### Where a thread runs, and the clock

macOS chooses the core type from the thread's **quality of service**. To measure a P core, our test programs ask for
`QOS_CLASS_USER_INTERACTIVE`. The opposite failure is easy to hit in an app. Unwrap, our archive utility, runs at
background priority on E cores only when it has no frontmost window, unless the work is started at `.userInitiated`:
without that, expanding Xcode's `.xip` takes over 83 s against 11 s for the command-line tool.

The clock is not constant either. A P cluster's frequency depends on how many of its cores are busy: on the M3 Ultra
under load it reads between 3.58 and 4.06 GHz from one instruction's measurement to the next, and beside a little other
work 3.84 to 4.05. That is why our tests calibrate cycles next to every measurement, and why timings taken while other
work runs are unreliable (section 5). On an idle machine the clock is steady: a dependent add chain reads 4.04–4.05 GHz,
and a separate frequency test 3.99–4.03.
<!-- src: Tools/probes/README.md "insn" (QOS_CLASS_USER_INTERACTIVE; "on the M3 Ultra under load it read 3.58 to 4.06 GHz between instructions"); Tools/probes/results/M3-Ultra-2026-11-29/insn-clock.tsv (before and after each run: 4.043/4.052, 4.050/4.041, 4.052/4.050, median 4.050) and extra/cpu-probe-freq.tsv (3.987) and cpu-probe-insn.tsv (# clock 4.028 GHz); LESSONS.md "A GUI app working with no frontmost window runs at background QoS" (83 s against 11 s, efficiency cores only, `.userInitiated`) -->

### 1.8 Putting it together: what limits a loop

Every mechanism above is a way a loop can be limited, and each leaves a different mark. A loop is limited by the first
of these it reaches, and the fix for one does nothing for another:

| Limit | Mechanism | A measured case | What helps |
|---|---|---|---|
| Execution units | Too many micro-ops for the pipes (sections 1.1, 1.2) | CRC-32's fold in cache: 24 `pmull` and 12 `eor3` per 192 bytes are 9 cycles at 4 a cycle, 84 GB/s at 3.92 GHz; it reaches 80 | Fewer micro-ops per byte |
| Dependency chain | Latency, too few independent chains (1.2) | AES rounds: with 8 independent blocks a core starts 2.7 rounds a cycle, with 16 it starts 3.7; ChaCha20 at 4 against 8 blocks in flight, 1.00 to 1.34 GB/s | More independent chains |
| Registers | Names run out, values spill (1.3) | ChaCha20 with a `tbl` rotate: 264 to 323 instructions in spills; reverted | Fewer live values |
| Memory bandwidth | Data not in cache, lines streaming (1.4) | CRC-32's fold over 128 MB: 73 GB/s, where a core reads memory at 78 | Fewer bytes moved |
| Memory latency | A dependent load per step (1.4) | `bzip2`'s inverse BWT walk (a dependent load per byte), split into 24 interleaved walks for blocks of 32 KB or more | Independent walks in flight |
| Mispredicts | A coin-flip branch (1.5) | LZMA's `one ? 1 : 0`: 52% of cycles discarded, cycles −20% from the borrow bit | Arithmetic or a mask instead of a branch |
| Forwarding | A value stored, then reloaded on the chain (1.6) | The bit writer's partly written byte; LZRAVEN's literal context, 18.0 to 12.7 cycles per byte | Keep it in a register; compute from the part that is ready first |

[Section 5](#5-measuring) shows how to tell which row a loop is on. The CPU Counters instrument splits cycles into
useful, discarded (row 6), delivery (the front end), and processing (the back end); disassembly shows the instructions,
and `llvm-mca` estimates a lower bound on their time.
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/checksums.tsv (CRC32 1 MB 80.5, 128 MB 72.8 GB/s), insn-clock.tsv (median 3.922 GHz; 192 B / 9 cycles × 3.92 = 84), summary.tsv (one core reads memory 78.2), insn.tsv (aese+aesmc pair 2.68 at 8 chains, 3.74 at 16); AGENTS.md "Register pressure beats instruction choice" (264 to 323); Bytes/Benchmarks/RESULTS.md "2026-11-19, bzip2 decoding" (inverse-BWT walk split into 24 interleaved walks; a dependent load per byte); LZMA row as in section 1.5; Tools/README.md "counters" -->

## 2. SIMD and NEON

Section 1 showed that a core is limited by how many instructions it can start each cycle and by the chains of dependent
results between them. **SIMD** attacks the first limit: each instruction does the work of 16 byte-sized instructions.
This section builds up from a single register to the instruction families Bytes uses, with a picture of the lanes for
each. [Section 2.1](#21-what-simd-is) explains what a vector register is and why one instruction on 16 bytes costs
little; [2.2](#22-what-vectorized-means-concretely) shows what a vectorized loop looks like and how it handles the end
of its input; 2.3 to 2.9 take the instruction families one at a time; [2.10](#210-reaching-these-from-swift) shows how
Swift reaches them; [2.11](#211-the-families-side-by-side) puts them in one table.

The figures of this section are all grids of the same kind: a row is a register, and a block in it is one value. The
first one, in [section 2.1](#21-what-simd-is), says how to read them. Every value in them is what the real instruction
gives on Apple silicon. Arm's reference for each instruction is linked where the instruction first appears; the index is
[the A64 SIMD and floating-point instruction
list](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions).

### 2.1 What SIMD is

**SIMD** (Single Instruction, Multiple Data) means one instruction operating on several values at once. A 128-bit
vector register holds 16 bytes, or 8 16-bit, 4 32-bit, or 2 64-bit values; each slot is a **lane**. One `add` of
two vectors of bytes adds 16 pairs. Arm's SIMD instruction set is **NEON**, with registers `v0`–`v31`. Swift's
`SIMD16<UInt8>` is one such register.
<!-- src: Bytes/OPTIMIZATION.md (old) §1 "SIMD does 16 things at once" -->

#### Why one instruction on 16 bytes costs little

Section 1 described the work a core does around every instruction: fetch it, decode it, rename its registers, find a
free execution unit, and retire it in order. That work is the same whether the instruction adds two bytes or sixteen, so
a scalar loop that handles one byte per instruction spends nearly all of it on bookkeeping. A vector add pays the
bookkeeping once. The execution unit that does the arithmetic is a 128-bit adder whose carry chain is cut at every lane
boundary, so it behaves as 16 independent 8-bit adders (or 8 16-bit, 4 32-bit, or 2 64-bit adders, depending on the
instruction's **arrangement**, below). Both of our machines start 4 vector `add`s per cycle, each with 2 cycles of
latency (section [1.2](#12-latency-throughput-and-dependency-chains)), so a core can add 4 × 16 = 64 bytes per cycle
where a scalar loop adds one byte per six instructions (the loops in [section
2.2](#22-what-vectorized-means-concretely)).
<!-- src: Bytes/Benchmarks/RESULTS.md "What the cores can do" table (add, eor, zip1…: latency 2, 4 per cycle); the 4 x 16 product is arithmetic on that row; six instructions per byte from the scalar loop in section 2.2's listing -->

#### Registers and lane shapes

NEON has 32 vector registers, `v0` to `v31`, each 128 bits ([section 1.3](#13-registers-and-the-register-file)). The
registers have no fixed lane size. Each instruction names how to cut the register, and the assembler writes that as a
suffix:

| Arrangement | Lanes | Lane width | Written (Apple's objdump) | Written (Arm's manual) |
|---|---|---|---|---|
| `16b` | 16 | 8 bits | `add.16b v0, v1, v2` | `ADD V0.16B, V1.16B, V2.16B` |
| `8h` | 8 | 16 bits (halfword) | `add.8h v0, v1, v2` | `ADD V0.8H, V1.8H, V2.8H` |
| `4s` | 4 | 32 bits (single) | `add.4s v0, v1, v2` | `ADD V0.4S, V1.4S, V2.4S` |
| `2d` | 2 | 64 bits (double) | `add.2d v0, v1, v2` | `ADD V0.2D, V1.2D, V2.2D` |

The listings in this document come from Apple's tools, which put the arrangement after the mnemonic. The half-width
arrangements (`8b`, `4h`, `2s`) use only the low 64 bits and clear the upper half of the destination. `q0` names the
whole 128-bit register for a load or store (`ldr q0, [x0]`, or `ldp q0, q1, [x0]` for two registers), and `d0`, `s0`,
`h0`, `b0` name its lowest 64, 32, 16, or 8 bits as a scalar. Lane 0 is the lowest address when a vector is loaded
from memory; on this little-endian CPU a wide lane's value is its bytes read last-to-first, so bytes `F0 7F` in lanes
0 and 1 of the byte view are the single 16-bit lane `7FF0`.

Arm's reference: [ADD
(vector)](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/ADD--vector---Add--vector--).
<!-- src: ARM A64 instruction set architecture, ADD (vector) page; the assembler syntax difference is visible in every listing here (Apple's objdump: add.16b v0, v1, v2) -->

The figure is the first of many grids like it, so here is how to read one. Each row is one register, drawn from lane 0
on the left, and each block is one lane, as wide as the bytes it's made of. The rows are in the order in which the
values come to be: the inputs on top, and under them what an instruction makes of them, with its name at the end of the
row. Since a lane of the result stands right below the lanes that it was computed from, you can read a whole computation
by going straight down. Colors say where a value comes from: blue is the first input, orange the second, and green is
the finished result.

It adds the same two registers at all four widths. <!-- web -->Switch between them and watch where the carries go:<!-- /web --><!-- book: Look at where the carries go: -->
a sum that overflows its lane wraps, and the carry is dropped. The bytes `F0` and `20` wrap to `10` as byte lanes,
but as the low bytes of the 16-bit lanes `7FF0` and `0120` they give `8110`.

<!-- viz: found-simd-lanes -->
| Lanes | First input | Second input | The sums (`add`) |
|---|---|---|---|
| 16 × 8 bits | F0 7F 01 FF 80 00 FF FF 12 34 56 78 9A BC DE F0 | 20 01 FF 01 80 01 01 00 11 11 11 11 22 22 22 22 | 10 80 00 00 00 01 00 FF 23 45 67 89 BC DE 00 12 |
| 8 × 16 bits | 7FF0 FF01 0080 FFFF 3412 7856 BC9A F0DE | 0120 01FF 0180 0001 1111 1111 2222 2222 | 8110 0100 0200 0000 4523 8967 DEBC 1300 |
| 4 × 32 bits | FF017FF0 FFFF0080 78563412 F0DEBC9A | 01FF0120 00010180 11111111 22222222 | 01008110 00000200 89674523 1300DEBC |
| 2 × 64 bits | FFFF0080FF017FF0 F0DEBC9A78563412 | 0001018001FF0120 2222222211111111 | 0000020101008110 1300DEBC89674523 |

Each value is one lane, shown as hexadecimal with lane 0 first; the first row is the byte view of the same 16 bytes.
Sums that don't fit lose their carry: at 8 bits lanes 0, 2, 3, 4, 6, 14, and 15, at 16 bits lanes 1, 3, and 7, at 32
bits lanes 0, 1, and 3, and at 64 bits both.
<!-- /viz -->
<!-- src: scratchpad probe probes/found-simd/lanes.c (add result checked against vaddq_u8) and the figure's own data; lane widths per the Arm Architecture Reference Manual's vector register arrangements -->

#### Why lanes must be independent

A vector instruction does the same thing in every lane, in lockstep. So anything that could differ per lane has no
single vector instruction: which way a branch goes, whether to leave the loop, which address to load from, what an
opaque function call does. This one rule explains every limit of the compiler's auto-vectorizer ([section
2.2](#22-what-vectorized-means-concretely)) in [Part II](OPTIMIZATION.md#part-ii-techniques-by-problem).
<!-- src: Bytes/OPTIMIZATION.md (old) §1 "A vector instruction does the same thing in every lane, in lockstep" -->

The rule has a consequence for the code you write: lane `i` of the result may depend only on lane `i` of the inputs,
for the common instructions, and any movement between lanes is a separate instruction that you ask for by name.

| Kind | Instructions | Lane `i` of the result depends on |
|---|---|---|
| Lane-wise | `add`, `sub`, `mul`, `and`, `orr`, `eor`, shifts by a constant, `cmeq`/`cmhi` (compares) | lane `i` of each input |
| Within a lane group | `udot` (four bytes into a 32-bit lane), `pmull` (a 64-bit half), `aesmc` (a column) | a fixed group of input lanes |
| Between lanes, fixed pattern | `zip`, `uzp`, `ext`, `rev`, the structure loads | lanes chosen by the instruction |
| Between lanes, chosen by data | `tbl`, `tbx` | the lane its index names |
| All lanes to one value | `umaxv`, `addv` | every lane |

A loop is vectorizable when its iterations are independent in the same way: iteration `i` reads inputs and writes an
output that no other iteration touches. A loop that fails the test has a **loop-carried dependency**, one iteration
reading what an earlier one wrote. The running sum `a[i] = a[i-1] + b[i]` has one, and so does a search that stops at
the first matching byte, because the vector version would have to load bytes beyond the point where the scalar loop
stops. The first kind stays scalar. The second is rewritten by hand: test 16 bytes at once and decide once per block
([sections 2.2](#a-vector-loops-layout-main-loop-remainder-overlapping-last-load) and
[2.6](#26-comparing-and-reducing-cmeq-cmhs-umaxv)). [Part II, "What stops the
vectorizer"](OPTIMIZATION.md#what-stops-the-vectorizer) lists what else the compiler gives up on.
<!-- src: derived from the rule above and from the loop shapes in Bytes/Sources/Bytes/ByteScan.swift (containsByte(where:) tests 16 bytes per block); Bytes/OPTIMIZATION.md (old) §1 for the vectorizer's limits -->

### 2.2 What "vectorized" means concretely

The compiler's **auto-vectorization** rewrites a loop to process several elements per iteration with SIMD instructions.
When it cannot, the loop runs one element at a time (**scalar** code), typically 3–10x slower, and nothing in the
program tells you. "Vectorized" has a precise, checkable meaning here: the hot loop's machine code uses 128-bit vector
registers (`q`/`v`), and the **vector instructions** show up when counted at run time.
<!-- src: Bytes/OPTIMIZATION.md (old) §1 "The compiler vectorizes for you, sometimes" (3–10x); AGENTS.md "Ground rules" ('vectorized' means Tools/loops says vector128 and counters show SIMD work) -->

Here is a small loop that adds one byte buffer into another, `a[i] = a[i] &+ b[i]`, compiled with `swiftc -O`.
Two forms of the same loop are shown (a third is described below); the compiler wrote all of them and picks one at run
time. In the vector loop, look for the four `add.16b` instructions that do the work and the `ldp` and `stp` pairs
around them.

```asm
; example: addInPlace(_ a: UnsafeMutablePointer<UInt8>, _ b: UnsafePointer<UInt8>, _ n: Int)   x0 = a, x1 = b, x2 = n
; In the vector loop x9 points 32 bytes into a, x10 points 32 bytes into b, and x11 counts the bytes still to do.
; Notation: add.16b means "sixteen 1-byte lanes at once". [x9, #-0x20] is the address x9 - 32 (a negative offset;
; x9 is not changed). [x10], #0x40 is post-increment: use x10, then add 64 to it. <L6> is a label (a name for an
; address); b.ne reads the flags that the subs above it set.
<L6>:                                   ; the vector loop: 64 bytes per iteration
  ldp   q0, q1, [x9, #-0x20]            ; load 32 bytes of a (the 32 bytes before x9) into v0, v1: ldp loads a pair
  ldp   q2, q3, [x9]                    ; load the next 32 bytes of a into v2, v3
  ldp   q4, q5, [x10, #-0x20]           ; load 32 bytes of b into v4, v5
  ldp   q6, q7, [x10], #0x40            ; load the next 32 bytes of b into v6, v7; then x10 += 64
  add.16b v0, v4, v0                    ; 16 byte-lane adds at once: v0 = v4 + v0
  add.16b v1, v5, v1                    ; the same for the next 16 bytes
  add.16b v2, v6, v2                    ; and the next 16
  add.16b v3, v7, v3                    ; and the last 16
  stp   q0, q1, [x9, #-0x20]            ; store the sums in v0, v1 back to a
  stp   q2, q3, [x9], #0x40             ; store the sums in v2, v3 back to a; then x9 += 64
  subs  x11, x11, #0x40                 ; bytes left -= 64, and set the condition flags
  b.ne  <L6>                            ; if bytes left is not zero, go around again
...                                     ; (code omitted: checks and the 8-byte loop)
; The scalar loop: x8 = pointer into a, x10 = pointer into b, x9 = bytes left. w11 and w12 are the low 32 bits of
; x11 and x12; a byte load (ldrb) fills a w register.
<L2>:                                   ; the scalar loop: one byte per iteration
  ldrb  w11, [x8]                       ; load 1 byte of a into w11
  ldrb  w12, [x10], #1                  ; load 1 byte of b; then x10 += 1
  add   w11, w12, w11                   ; add the two bytes (the store below keeps only the low 8 bits)
  strb  w11, [x8], #1                   ; store the low byte of w11 into a; then x8 += 1
  subs  x9, x9, #1                      ; bytes left -= 1, and set the flags
  b.ne  <L2>                            ; loop until the count reaches 0
```

<!-- src: scratchpad probe, `swiftc -O -c a.swift` (addInPlace), disassembled with xcrun objdump; shape of "vector128 verdict" per AGENTS.md Tools/loops -->

The vector loop does 64 byte-adds with 4 `add`s; the scalar loop does one byte per 6 instructions. The compiler also
emitted a check before the loop that the two buffers do not overlap (`cmp x0, x8 … b.hs`): a vector loop would give
wrong answers if `a` and `b` overlapped, so the compiler tests and falls back to the scalar copy when they might. The
listing omits an 8-byte loop (`add.8b`, the half-width form) that handles leftovers. None of this is in the source: the
compiler made all of it.
<!-- src: scratchpad probe addInPlace (alias checks cmp x0, x8 / cmp x1, x8; 8-byte epilogue add.8b) -->

The compiler unrolled the vector loop to four vectors per iteration, which pays for two things. The four loads, adds,
and stores are independent, so the core overlaps them instead of waiting on a chain ([section
1.2](#12-latency-throughput-and-dependency-chains)).
And the loop's own bookkeeping, `subs` and `b.ne`, is paid once per 64 bytes instead of once per 16. <!-- web -->Step through one
iteration to see what each line adds to the registers:<!-- /web --><!-- book: One iteration, and what each line adds to the registers: -->

<!-- viz: found-simd-addloop -->
One iteration of the vector loop moves 64 bytes through eight registers:

| Lines | Instruction | Effect |
|---|---|---|
| 1–2 | `ldp q0, q1, …` and `ldp q2, q3, …` | `v0`–`v3` hold `a[0..63]` |
| 3–4 | `ldp q4, q5, …` and `ldp q6, q7, …` | `v4`–`v7` hold `b[0..63]` |
| 5–8 | `add.16b v0, v4, v0` … `add.16b v3, v7, v3` | each of `v0`–`v3` becomes `a + b` in 16 lanes |
| 9–10 | `stp q0, q1, …` and `stp q2, q3, …` | the 64 sums go back to `a` |
| 11–12 | `subs`, `b.ne` | count down by 64; loop while bytes remain |
<!-- /viz -->

**Lane-by-lane code is the failure mode.** When single lanes are moved into a vector one at a time (`mov.b v3[2], w12`,
`ins`, `umov`), a shuffle is being built a lane at a time. [Part II](OPTIMIZATION.md#part-ii-techniques-by-problem)
covers how to avoid it.
<!-- src: AGENTS.md "Tools/loops" description (verdicts vector128, vector64, scalar, +lane-moves, +calls) -->

#### A vector loop's layout: main loop, remainder, overlapping last load

Every vector loop has to decide what to do when the input is not a multiple of the vector size. There are three
answers, and Bytes uses two.

1. **A scalar or narrower epilogue.** The auto-vectorized loop above runs whole 64-byte blocks, then an 8-byte loop,
   then single bytes. It works for any operation, but the tail runs at scalar speed and adds branches.
2. **An overlapping last load.** After the whole-block loop, load the *final* 16 bytes of the input, from offset
   `n - 16`, even though some of them were already processed. No lane is ever beyond the end, and no scalar code runs.
   Bytes' scans work this way (`RawSpan.containsByte(where:)`, `firstByteOffset(where:)`, `bytesEqual(_:)`: "the last
   16 bytes (overlapping the block before them)").
3. **Over-reading** past the end. NEON has no masked load, and a 16-byte load that crosses into an unmapped page faults,
   so this is safe only for buffers that are padded on purpose. Bytes' span scans (the three above) do not do it.

The overlap is correct only when processing a byte twice gives the same result as processing it once. A search ("is any
byte a comma?"), an OR of match masks, or an equality test (XOR of the blocks, OR of the differences) qualifies. The
in-place add above does not: the overlapped bytes would be added twice. ByteScan's doc comments state the rule: the
test "may see some bytes more than once".

This function has the same shape as `containsByte(where:)` with a fixed test (compiled with Swift 6.4.4's
`swiftc -O`):

```swift
@inline(never)
public func containsComma(_ p: UnsafePointer<UInt8>, _ n: Int) -> Bool {
    precondition(n >= 16)
    let comma = SIMD16<UInt8>(repeating: 0x2C)
    var found = SIMD16<UInt8>()
    var offset = 0
    let last = n &- 16
    while offset < last {
        let block = UnsafeRawPointer(p + offset).loadUnaligned(as: SIMD16<UInt8>.self)
        found |= unsafeBitCast(block .== comma, to: SIMD16<UInt8>.self)
        offset &+= 16
    }
    // The last 16 bytes: they overlap the block before them unless n is a multiple of 16.
    let tail = UnsafeRawPointer(p + last).loadUnaligned(as: SIMD16<UInt8>.self)
    found |= unsafeBitCast(tail .== comma, to: SIMD16<UInt8>.self)
    let words = unsafeBitCast(found, to: SIMD2<UInt64>.self)
    return words[0] | words[1] != 0
}
```

```asm
; xcrun swiftc -O (6.4.4): x0 = p, x1 = n; x8 = last, x9 = offset, v0 = found, v1 = the comma in every lane
; Notation: ".16b" after a vector mnemonic is sixteen 1-byte lanes, ".2d" two 64-bit lanes; v0[1] is lane 1 of v0.
; b.lt, b.eq and b.ne read the flags set by the nearest earlier subs or cmp; movi and mov do not touch the flags.
; <L0> is a label (a name for an address); [x0, x9] is the address x0 + x9; w0 is the low half of x0.
  subs  x8, x1, #0x10                   ; last = n - 16, and set the flags from the result (for the precondition)
  b.lt  <L2>                            ; n < 16 (result negative): jump to the precondition's trap
  movi.2d v0, #0000000000000000         ; found = 0 in both 64-bit lanes (all 128 bits)
  b.eq  <L1>                            ; n == 16 (the same flags): no whole blocks, go to the final load
  mov   x9, #0x0                        ; offset = 0
  movi.16b v1, #0x2c                    ; splat ',' (0x2c) into all 16 lanes
<L0>:                                   ; the main loop: 6 instructions per 16 bytes
  ldr   q2, [x0, x9]                    ; load 16 bytes at p + offset into v2 (q2 is v2 as one 128-bit value)
  cmeq.16b v2, v2, v1                   ; compare each lane with ',': equal lanes become 0xFF, others 0x00
  orr.16b v0, v2, v0                    ; found |= matches
  add   x9, x9, #0x10                   ; offset += 16
  cmp   x9, x8                          ; compare offset with last, setting the flags
  b.lt  <L0>                            ; offset < last: next block
<L1>:                                   ; the final load: bytes n-16 … n-1
  ldr   q1, [x0, x8]                    ; load the last 16 bytes (at p + last)
  movi.16b v2, #0x2c                    ; splat ',' again (the compiler reused v2 for it)
  cmeq.16b v1, v1, v2                   ; matching lanes become 0xFF
  orr.16b v0, v1, v0                    ; found |= matches
  dup.2d v1, v0[1]                      ; copy the upper 64-bit half of found into both halves of v1 ...
  orr.16b v0, v1, v0                    ; ... so the low half of v0 now has the two halves ORed together
  fmov  x8, d0                          ; move that low 64-bit half (d0) to a general-purpose register
  cmp   x8, #0x0                        ; is it zero?
  cset  w0, ne                          ; Bool result: w0 = 1 if it was not zero (some byte matched), else 0
  ret                                   ; return to the caller; the result is in w0
```

<!-- src: probes/found-simd/layout.swift containsComma, `xcrun swiftc -O -parse-as-library -c`, Xcode 27.3 Swift 6.4.4, disassembled with xcrun objdump; shape per Bytes/Sources/Bytes/ByteScan.swift RawSpan.containsByte(where:) -->

The loop test is `offset < last`, strict: when `n` is a multiple of 16 the final load takes the last whole block, and
there is no overlap. Spans shorter than 16 bytes cannot use a 16-byte load at all. `containsByte` fills one vector from
overlapping smaller loads (the first and last 8 bytes for 8–15 bytes, the first and last 4 for 4–7, and bytes 0,
`count / 2`, and `count - 1` for 1–3), which repeats some bytes and leaves none out, so one test still covers the
whole span.
<!-- src: Bytes/Sources/Bytes/ByteScan.swift containsByte(where:) doc comment ("Shorter spans fill one block with overlapping loads (the first and last 8 bytes, or 4, or bytes 0, count / 2, and count - 1)") -->

The figure has the loads for five input sizes, one row for each, drawn under the bytes that it reads. Where two rows
stand over the same byte, it's read twice.

<!-- viz: found-simd-loop-layout -->
| `n` | Loads (byte ranges, in order) | Bytes read twice |
|---|---|---|
| 16 | 0–15 (final) | none |
| 17 | 0–15, 1–16 (final) | 1–15 (15 bytes) |
| 32 | 0–15, 16–31 (final) | none |
| 40 | 0–15, 16–31, 24–39 (final) | 24–31 (8 bytes) |
| 48 | 0–15, 16–31, 32–47 (final) | none |

The loop runs while `offset < n - 16`; the final load is always at `n - 16`.
<!-- /viz -->

### 2.3 Structure loads and stores: `ld1`, `ld3`, `ld4`, `st3`, `st4`

`ld1` loads vectors from consecutive memory. The **structure** loads deinterleave as they load: `ld3` reads 48 bytes and
puts bytes 0, 3, 6, … in the first register, bytes 1, 4, 7, … in the second, and bytes 2, 5, 8, … in the third. `st4`
does the reverse for four registers, writing 64 bytes interleaved. These are ideal for formats with fixed-size groups:
Base64 reads 3-byte groups and writes 4-byte groups. The interleaving happens inside the load and store units, and Swift
code shaped as "groups in, groups out" gets these instructions from the vectorizer at no extra cost.
<!-- src: Bytes/OPTIMIZATION.md (old) §13 glossary "Structure loads and stores (ld3, st4)"; Bytes/Benchmarks/RESULTS-base64.md "The ceiling: a C kernel with ld3 and st4" -->

The family is `ld1`, `ld2`, `ld3`, `ld4` and the matching `st1` to `st4`: the digit is the number of registers and also
the group size. `ld1` with several registers (`ld1 { v0.16b, v1.16b, v2.16b, v3.16b }, [x0]`) loads that many
consecutive vectors with no deinterleaving, as `ldp q0, q1, [x0]` does for two. Arm's reference: [LD3 (multiple
structures)](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/LD3--multiple-structures---Load-multiple-3-element-structures-to-three-registers-),
[ST4 (multiple
structures)](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/ST4--multiple-structures---Store-multiple-4-element-structures-from-four-registers-).
<!-- src: ARM A64 instruction set architecture, LD3 and ST4 (multiple structures) pages; the ld1 multi-register form per the same reference -->

```asm
; example (clang -O2): vld3q_u8 then vst4q_u8; x0 = the input pointer, x1 = the output pointer
; Notation: ".16b" means sixteen 1-byte lanes; { v0, v1, v2 } is a list of registers one instruction fills or reads.
; load 48 bytes from [x0]: v0 = bytes 0,3,6.. v1 = bytes 1,4,7.. v2 = bytes 2,5,8..
ld3.16b { v0, v1, v2 }, [x0]            ; deinterleaving load of 48 bytes into three registers
mov.16b v3, v0                          ; (this example's fourth register: a copy of v0)
st4.16b { v0, v1, v2, v3 }, [x1]        ; store 64 bytes to [x1]: v0[0] v1[0] v2[0] v3[0] v0[1] v1[1] ...
```

<!-- src: scratchpad probe c.c `ldst`, `clang -O2 -march=armv8.4-a+crypto+sha3`, disassembled with xcrun objdump -->

The figure has the full path of Base64's encoder. Follow one color from top to bottom: `ld3` splits sixteen 3-byte
groups into three registers, arithmetic turns them into four registers of 6-bit values (and then characters), and `st4`
writes the four registers back interleaved.

<!-- viz: found-simd-ld3 -->
```
memory:   b0 b1 b2 | b3 b4 b5 | b6 b7 b8 | …           16 groups, 48 bytes
ld3:      v19 = b0 b3 b6 …   v20 = b1 b4 b7 …   v21 = b2 b5 b8 …        (lane j holds group j)
compute:  v22 = b0 >> 2
          v23 = (b0 & 3) << 4 | b1 >> 4
          v24 = (b1 & 15) << 2 | b2 >> 6
          v25 = b2 & 63                           (then each value becomes its character)
st4:      memory = v22[0] v23[0] v24[0] v25[0] | v22[1] v23[1] v24[1] v25[1] | …     64 bytes
```
<!-- /viz -->

The same instructions appear in real code. The portable Base64 encoder in `BytesBase64` (Bytes' Base64 module) is
written as plain Swift loops over typed spans of 3-byte and 4-byte groups (a span is a view of contiguous memory, in
effect a pointer and a count; Part I, ["Borrowed memory: spans and
`InlineArray`"](OPTIMIZATION.md#1-borrowed-memory-spans-and-inlinearray)), and LLVM turned it into this. The middle (the
arithmetic that maps each 6-bit value to a character) is elided with `…`.

```asm
; x12 = input pointer, x13 = output pointer, x14 = groups left; v18 = 0x3f in every lane (set before the loop)
; Notation: [x12], #48 is post-increment (load from x12, then add 48 to it); ".16b" is sixteen 1-byte lanes; <L8> is a
; label, and b.ne reads the flags that subs set.
<L8>:                                   ; loop: 16 groups (48 bytes in, 64 bytes out) per iteration
  ld3.16b { v19, v20, v21 }, [x12], #48 ; load 48 bytes, deinterleaved: v19 = first byte of each group, v20 = second,
                                        ; v21 = third; then x12 += 48
  movi.16b v22, #0x66                   ; 0x66 = 128 - 26 in every lane...
  usra.16b v22, v19, #0x2               ; ...plus (v19 >> 2), "unsigned shift right and accumulate": the top bit is
                                        ; now set where the 6-bit value is >= 26
  ...                                   ; the same test for 52, 62, 63; compares (cmlt) and masks (and/add) pick each
                                        ; lane's offset: no branches, no table
  and.16b v19, v21, v18                 ; the fourth 6-bit value is (third byte & 0x3f)
  ...                                   ; its character, computed the same way
  st4.16b { v22, v23, v24, v25 }, [x13], #64 ; store the four character vectors interleaved: 64 bytes; then x13 += 64
  subs  x14, x14, #0x10                 ; 16 fewer groups to go, and set the flags
  b.ne  <L8>                            ; if groups remain (result not zero), loop
```

<!-- src: objdump of Bytes/.build/agent-tools/BytesBase64.o (release, Swift 6.4.4), the loop at offsets d80–eb8 (the portable encode(_:into:alphabet:) kernel); constants 0x66/0x4c/0x42/0x41 = 128 − 26/52/62/63 per RESULTS-base64.md "How it got here" ("Arithmetic masks, (v + 128 - k) >> 7 ... add + cmlt per test") -->

No source line says `ld3` or `st4`, and no table lookup is in the loop. The loop is 79 instructions per 48 bytes in the
object shown here, and they are mostly the arithmetic character mapping: an `add` and a `cmlt` per range test where a
single `cmhi` would do.
<!-- src: count of the listing's loop (0xdb0–0xee8, 79 instructions); current Bytes/.build release BytesBase64.o (2026-12-22): the same 79; RESULTS-base64.md "How it got here" (add + cmlt per test where a single cmhi would do) -->

The structure loads are not always the fastest way to deinterleave. On the M3, `ld4` and `st3` did not beat shuffles
built from `uzp` and `tbl`, and in the HTTP scanner the `ld4` load (it keeps the load units busy for 2 cycles for 64
bytes, where four plain loads take 1.33 to 1.39, and its result comes later) costs 4–14% more cycles than packing the
mask with ANDs and adds despite 5% fewer instructions ([section 2.5](#25-rearranging-lanes-zip-uzp-ext) and
[2.6](#26-comparing-and-reducing-cmeq-cmhs-umaxv)).
<!-- src: Tools/probes/results/M3-Ultra-2026-11-29/extra/cpu-probe-insn.tsv (ld4 (64 B, no chain) 0.50 per cycle; ld1 x4 (64 B, no chain) 0.72 per cycle); AGENTS.md "On M3, NEON ld4/st3 didn't beat uzp and tbl shuffles"; Bytes/Sources/CBytesNEON/include/CBytesNEON.h bytes_movemask64 comment (HTTPBytes/RESULTS.md 2026-11-23: ld4 2 cycles of load throughput for 64 bytes against 1.33 for four plain loads; 4–14% more cycles despite 5% fewer instructions) -->

### 2.4 Table lookup: `tbl` and `tbx`

`tbl` is a table lookup in registers. Each of 16 index lanes picks one byte out of a table of 1 to 4 vector registers
(up to 64 bytes); an out-of-range index gives 0. `tbx` is the same, but an out-of-range index leaves the destination
lane unchanged. It is a **gather** (loading each lane from a different, computed place) done inside registers; NEON has
no gather from memory. Bytes uses it to move the bytes of 3-, 5-, 6-, and 7-byte values into whole lanes, and
Base64 uses it to map 6-bit values to characters.
<!-- src: Bytes/OPTIMIZATION.md (old) §9 "tbl: table lookup"; §13 glossary "Gather" -->

Arm's reference:
[TBL](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/TBL--Table-vector-Lookup-),
[TBX](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/TBX--Table-vector-lookup-extension-).
<!-- src: ARM A64 instruction set architecture, TBL and TBX pages; the semantics are the ones CBytesNEON.h documents for vqtbl*/vqtbx* and the probe's output confirms -->

The index is also data in a register, which is what makes `tbl` powerful: which byte goes where can be computed. With a
constant index it is a fixed shuffle (picking every third byte of 48 deinterleaves them, as `ld3` does). With a
computed index it is a lookup table with 16 lookups per instruction, as in Base64 (6-bit value in, character out) or a
classifier of nibbles (a **nibble** is half a byte: 4 bits in, a class out). The figure uses the 64-byte Base64 alphabet as the table: index 3 gives `D`, the character after `A`, `B`, and `C`. <!-- web -->Choose how
many registers the table has, and whether lanes with an index past its end give 0 (`tbl`) or keep what they held (`tbx`):<!-- /web --><!-- book: Lane by lane: -->

<!-- viz: found-simd-tbl -->
Table: the Base64 alphabet `A–Z a–z 0–9 + /` (byte `i` of the table is the `i`th character). Index vector, lane 0 first:
`3 0 15 7 16 1 40 9 12 50 4 70 8 33 63 64`. Results of the real instructions (`.` is the `tbx` fallback, `00` a zero
lane):

| Lane | Index | `tbl` 1 reg (16 B) | `tbl` 2 (32 B) | `tbl` 3 (48 B) | `tbl` 4 (64 B) | `tbx` 4 (64 B) |
|---|---|---|---|---|---|---|
| 0 | 3 | D | D | D | D | D |
| 1 | 0 | A | A | A | A | A |
| 2 | 15 | P | P | P | P | P |
| 3 | 7 | H | H | H | H | H |
| 4 | 16 | 00 | Q | Q | Q | Q |
| 5 | 1 | B | B | B | B | B |
| 6 | 40 | 00 | 00 | o | o | o |
| 7 | 9 | J | J | J | J | J |
| 8 | 12 | M | M | M | M | M |
| 9 | 50 | 00 | 00 | 00 | y | y |
| 10 | 4 | E | E | E | E | E |
| 11 | 70 | 00 | 00 | 00 | 00 | . |
| 12 | 8 | I | I | I | I | I |
| 13 | 33 | 00 | 00 | h | h | h |
| 14 | 63 | 00 | 00 | 00 | / | / |
| 15 | 64 | 00 | 00 | 00 | 00 | . |
<!-- /viz -->
<!-- src: probes/found-simd/lanes.c, "fig tbl1…4" and "fig tbx4" lines (vqtbl1q_u8, vqtbl2q_u8, vqtbl3q_u8, vqtbl4q_u8, vqtbx4q_u8 run on Apple silicon) -->

```asm
; example (clang -O2): vqtbl4q_u8(table, idx), a lookup in a 64-byte table held in v0..v3; v4 holds the 16 indices
; Notation: ".16b" is sixteen 1-byte lanes; { v0, v1, v2, v3 } is the four registers read together as one 64-byte table.
tbl.16b v0, { v0, v1, v2, v3 }, v4      ; v0[i] = table[v4[i]] for each of the 16 lanes (0 if v4[i] >= 64)
```

<!-- src: scratchpad probe c.c `lookup` -->

In Bytes the lookup is `ByteLanes.lookup(in:)`, which takes the table as one to four `SIMD16<UInt8>` and is one `tbl` on
ARM64 with the default `NEONShuffle` trait:

```swift
// Base64: a 6-bit value per lane to its character.
let characters = ByteLanes(values).lookup(in: alphabet)   // alphabet: four SIMD16<UInt8>, 64 bytes
```

Swift cannot express `tbl` itself (its dynamic subscript compiles a lane at a time, [section
2.10](#210-reaching-these-from-swift)), so `lookup(in:)` calls a `static inline` function in the `CBytesNEON` C target,
which wraps `vqtbl4q_u8` and inlines into the caller. `lookup(in:keepingOutOfRange:)` is `tbx`: passing the result of a
64-byte lookup as the fallback of a one-register `tbx` (with the indices less 64) extends the table by 16 bytes, an
80-byte table in five registers.
<!-- src: Bytes/Sources/Bytes/ByteLookup.swift ByteLanes.lookup(in:) doc comments (the Base64 example; "a 64-byte lookup, then this with the indices less 64, is an 80-byte table in five table registers"); Bytes/Sources/CBytesNEON/include/CBytesNEON.h bytes_table4 (vqtbl4q_u8) -->

A larger table costs more: a lookup with 4 table registers keeps the vector units as busy as 3 ordinary instructions
(`tbl`) or 4 (`tbx`). So Base64's decoder uses an 80-byte window (64 + 16 bytes) rather than a 128-byte table (a 64-byte
`tbl` plus a 64-byte `tbx`): 61 micro-ops a block against 69, and 11% faster.
<!-- src: AGENTS.md "On M3, NEON ld4/st3 didn't beat uzp and tbl shuffles" (each tbl/tbx costs one per table register; 128-byte table, tbl + tbx on 64 each, to an 80-byte window, 69 to 61 micro-ops, +11%); Bytes/Benchmarks/RESULTS.md "What the cores can do" (4-register tbl three slots, tbx four) -->

The table has the measured costs. A **vector slot** is one start of one of the four vector units, so an instruction that
runs 1.3 times per cycle takes three of them. Look at how the last column follows the size of the table:

| Instruction, M3 Ultra | Latency (cycles) | Throughput (per cycle) | Vector slots |
|---|---|---|---|
| `tbl`, 1 or 2 table registers; `tbx`, 1 | 2 | 4 | 1 |
| `tbl`, 3 registers | 4 | 1.9 | 2 |
| `tbl`, 4 registers | 4.9 | 1.3 | 3 |
| `tbx`, 2 registers | 4 | 2.0 | 2 |
| `tbx`, 3 registers | 4 | 1.2 | 3 |
| `tbx`, 4 registers | 6 | 0.9 | 4 |

<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/insn.tsv (tbl 1 reg 2.02 / 4.00, 2 regs 2.01 / 4.00, 3 regs 4.04 / 1.94, 4 regs 4.91 / 1.34; tbx 1 reg 1.98 / 4.06, 2 regs 4.05 / 1.99, 4 regs 0.93, via index 6.08); tbx 3 regs 4 / 1.22: Tools/probes/results/M3-Ultra-2026-11-29/extra/cpu-probe-insn.tsv; slots: 4 ÷ throughput, rounded, and Bytes/Benchmarks/RESULTS.md "What the cores can do" ("one vector slot per table register after the first ... and a tbx one per register") -->

The `tbl` with 4 registers is less regular than the table says: some runs give 1.1 per cycle, others 1.3 to 1.4. The M1
Max has the same throughputs, and longer latencies for the large `tbx`, 8 cycles with four registers.
<!-- src: Tools/probes/results/M3-Ultra-2026-11-29/insn.tsv (tbl 4 regs 1.29 per cycle at 16 chains, 5.06 latency; tbl 3 regs 1.99 at 8 chains; tbx 4 regs 1.00 at 8 chains), extra/insn-tbl-rerun1.tsv (tbl 4 regs 1.30, tbl 3 regs 2.00), insn-tbl-rerun2.tsv (1.33, 1.98), Tools/probes/results/M1-Max-2026-12-28/insn.tsv (tbl 3 regs 4.01 / 2.00, 4 regs 4.02 / 1.35; tbx 4 regs 7.96 / 0.99), insn-tbx-rerun1.tsv (tbx 2 regs 2.00, tbx 4 regs 1.00), cpu-probe-insn.tsv (tbl 4 regs 1.01 per cycle at 4.23 latency; tbx 3 regs 1.22; tbx 4 regs 0.96); M3-Ultra-2026-11-20/insn.tsv (tbl 4 regs 1.08, tbl 3 regs 1.59 at 8 chains and 2.05 at 16: a loaded run), Tools/probes/README.md "Result sets" (bimodal 1.08–1.39) -->

The Base64 decoder also uses the rule that an out-of-range `tbl` lane is 0: it stores its window complemented (0 for
the characters that are not in the alphabet). The first lookup is then a 4-register `tbl` and one `mvn` restores the
values, where a 4-register `tbx` also needs a vector of `0xFF` built for it: 4 vector slots against 5 per 16
characters. On the M1 Max that takes 11.6% less time at 1 KB of text, 5.6% less at 16 KB, and 8.5% less at 1 MB.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-27, later: …" ("Base64's decoder keeps its window of values complemented…", table: 1 KB / 16 KB −11.6% / −5.6%, 1 MB / 64 MB −8.5% / −8.0%); LESSONS.md "Out-of-range lanes of tbl are 0, so store a table complemented" -->

### 2.5 Rearranging lanes: `zip`, `uzp`, `ext`

`zip1`/`zip2` interleave two vectors lane by lane (`a0 b0 a1 b1 …`), taking the low or high halves of the inputs.
`uzp1`/`uzp2` do the reverse (take the even or odd lanes of two vectors). `ext` extracts a 16-byte window from the
concatenation of two vectors at a given byte offset, which is a shift across registers.
<!-- src: Bytes/OPTIMIZATION.md (old) §9 "zip: interleave"; AGENTS.md "Portable byte shuffles" (ext) -->

Arm's reference:
[ZIP1](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/ZIP1--Zip-vectors--primary--),
[UZP1](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/UZP1--Unzip-vectors--primary--),
[EXT](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/EXT--Extract-vector-from-pair-of-vectors-).
<!-- src: ARM A64 instruction set architecture, ZIP1/ZIP2, UZP1/UZP2, EXT pages -->

```asm
; examples (clang -O2): three separate one-line functions, each with a in v0 and b in v1, the result written to v0
; Notation: ".16b" is sixteen 1-byte lanes; "a3" below means lane 3 of a. The destination is the first operand.
zip1.16b v0, v0, v1                     ; v0 = a0 b0 a1 b1 ... a7 b7   (low halves of a and b interleaved)
ext.16b  v0, v0, v1, #0x4               ; v0 = bytes 4..15 of a, then bytes 0..3 of b   (a window starting at byte 4)
uzp1.16b v0, v0, v1                     ; v0 = even bytes of a, then even bytes of b
```

<!-- src: scratchpad probes c.c `z1`, `ext4`, `uz` -->

Where each lane of the result comes from:

<!-- viz: found-simd-shuffle -->
Each result lane is the input lane named (`a3` is lane 3 of the first operand, `b0` lane 0 of the second):

| Instruction | Result, lane 0 first |
|---|---|
| `zip1.16b` | a0 b0 a1 b1 a2 b2 a3 b3 a4 b4 a5 b5 a6 b6 a7 b7 |
| `zip2.16b` | a8 b8 a9 b9 a10 b10 a11 b11 a12 b12 a13 b13 a14 b14 a15 b15 |
| `uzp1.16b` | a0 a2 a4 a6 a8 a10 a12 a14 b0 b2 b4 b6 b8 b10 b12 b14 |
| `uzp2.16b` | a1 a3 a5 a7 a9 a11 a13 a15 b1 b3 b5 b7 b9 b11 b13 b15 |
| `ext.16b … #4` | a4 a5 a6 a7 a8 a9 a10 a11 a12 a13 a14 a15 b0 b1 b2 b3 |
<!-- /viz -->
<!-- src: probes/found-simd/lanes.c zip1, zip2, uzp1, uzp2, ext4 lines (the lane model in viz/found-simd.js reproduces all five exactly: probes/found-simd/check-model.mjs) -->

These are cheap: `zip1`, `uzp1`, `ext`, and one- or two-register `tbl` all run 4 per cycle with 2 cycles of latency, on
both of our machines. Interleaving with eight `zip`s instead of four 4-register `tbl`s makes Base64 encoding 15% faster
in the Swift encoder at 1 MB (21.7 against 18.9 GB/s) and 12% faster in C kernels of the same design (21.8 against 19.5
GB/s). Cutting the instruction count 2.3x had not helped, because the loop is bound by `tbl` throughput.
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/insn.tsv and Tools/probes/results/M1-Max-2026-12-28/insn.tsv (zip1, uzp1, ext: 2 / 4); Bytes/Benchmarks/RESULTS-base64.md "How it got here" table (tbl-spans 18.9 → zip 21.7 GB/s at 1 MB) and "The ceiling" table (19.5 → 21.8, "gained 12%") -->

Two rounds of zips make `st4`, and two rounds of `uzp`s make `ld4`. Bytes has both as `ByteLanes.interleave(_:_:_:_:)`
and `ByteLanes.deinterleave(_:_:_:_:)`, Swift over `CBytesNEON`'s one-instruction wrappers (`bytes_zip1`, `bytes_zip2`,
`bytes_zip1_pairs`, `bytes_zip2_pairs`, `bytes_uzp1`, `bytes_uzp2`). For four vectors `a`, `b`, `c`, `d`, the first
round zips bytes of `(a, b)` and `(c, d)`, and the second zips the 16-bit pairs of those results. The code takes care
that LLVM does not merge each pair of zips into one shuffle of four vectors, which ARM64 can build only a lane at a time
(measured: 1 `zip` and 14 inserts instead of 3 `zip`s per vector), by an empty `asm` statement between the rounds
(`bytes_opaque4`).

<!-- viz: found-simd-interleave4 -->
```
inputs        a0 … a15   b0 … b15   c0 … c15   d0 … d15
round 1       ab0 = zip1.16b(a, b) = a0 b0 a1 b1 … a7 b7      ab1 = zip2.16b(a, b) = a8 b8 … a15 b15
              cd0 = zip1.16b(c, d) = c0 d0 c1 d1 … c7 d7      cd1 = zip2.16b(c, d) = c8 d8 … c15 d15
round 2       v0 = zip1.8h(ab0, cd0) = a0 b0 c0 d0 a1 b1 c1 d1 a2 b2 c2 d2 a3 b3 c3 d3
              v1 = zip2.8h(ab0, cd0) = a4 b4 c4 d4 … a7 b7 c7 d7
              v2 = zip1.8h(ab1, cd1) = a8 b8 c8 d8 … a11 b11 c11 d11
              v3 = zip2.8h(ab1, cd1) = a12 b12 c12 d12 … a15 b15 c15 d15
```
<!-- /viz -->
<!-- src: Bytes/Sources/Bytes/ByteLookup.swift ByteLanes.interleave and deinterleave (four vectors) doc comments and comments (two rounds of zips / eight uzps; `bytes_opaque4` between rounds; "measured: 1 `zip` and 14 inserts instead of 3 `zip`s per vector"), over CBytesNEON.h bytes_zip1, bytes_zip2, bytes_zip1_pairs, bytes_zip2_pairs, bytes_uzp1, bytes_uzp2, bytes_opaque4 (the C functions bytes_interleave4 and bytes_deinterleave4 these replaced); the order of the result is checked in probes/found-simd/check-model.mjs -->

### 2.6 Comparing and reducing: `cmeq`, `cmhs`, `umaxv`

`cmeq` compares lanes for equality and writes `0xFF` (all bits set) in lanes that match and `0` elsewhere, a **mask**.
`cmhs` is the same for "unsigned higher or same". To ask "did any lane match?", a **reduction** combines all lanes into
one value: `umaxv` takes the largest lane, so the result is non-zero exactly when some lane matched.
<!-- src: Bytes/OPTIMIZATION.md (old) §8 and §13 glossary ("Mask", "Reduction"); AGENTS.md "SIMD16<UInt8> on 6.4" (cmeq, cmhs, umaxv) -->

Arm's reference: [CMEQ
(register)](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/CMEQ--register---Compare-bitwise-Equal--vector--),
[UMAXV](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/UMAXV--Unsigned-maximum-across-Vector-).
<!-- src: ARM A64 instruction set architecture, CMEQ (register) and UMAXV pages -->

A mask is the vector version of a branch condition. A scalar loop writes `if byte == comma { … }` and the CPU predicts
the branch; a vector loop writes the comparison as data, where every lane carries its own yes or no, and combines masks
with the bitwise instructions (`and` for "both", `orr` for "either", `bsl` to select between two vectors by a mask). The
branch is left for later, one decision per 16 bytes instead of one per byte. Where `cmeq` has no exact form, the other
compares are `cmhi` (unsigned higher), `cmgt`, `cmlt`, and `cmtst`; Swift's `.<` on `SIMD16<UInt8>` compiled to `cmhi`
with the operands swapped in the functions behind the table in [section 2.10](#210-reaching-these-from-swift).

```asm
; example (clang -O2): vmaxvq_u8(v); the argument v arrives in v0
; Notation: b0 is the low byte of v0 and s0 its low 32 bits; the same register under different widths. w0 is the low
; half of x0.
umaxv.16b b0, v0                        ; b0 = the largest of the 16 byte lanes of v0
fmov    w0, s0                          ; copy it from the vector register to a general-purpose one (w0, the result)
```

<!-- src: scratchpad probe c.c `maxv` -->

The Swift standard library's `any(_:)`, applied to the mask a `SIMD16<UInt8>` comparison returns, should be this, and
sometimes is: on Swift 6.4, `any()`/`all()` are inlined as `umaxv` in some loops and are out-of-line calls elsewhere. A
small function shows the call:

```asm
; example: func anyZero(_ v: SIMD16<UInt8>) -> Bool { any(v .== SIMD16(repeating: 0)) }   (Swift 6.4.4)
; v arrives in v0. Notation: [sp, #-0x10]! is pre-index: sp is lowered by 16 first, then used as the address (the "!").
; [sp], #0x10 is post-index: use sp, then raise it by 16. x29 is the frame pointer, x30 the return address.
  stp   x29, x30, [sp, #-0x10]!         ; save x29 and x30 on the stack (the call below overwrites x30)
  mov   x29, sp                         ; set the frame pointer
  cmeq.16b v0, v0, #0                   ; one instruction: lanes equal to zero become 0xFF
  bl    <relocation: specialized SIMD.min()>   ; call a separate function (sminv, fmov, ret): the smallest signed lane
  ubfx  w0, w0, #7, #1                  ; take 1 bit starting at bit 7 of that minimum: set if some lane was 0xFF (-1)
  ldp   x29, x30, [sp], #0x10           ; restore x29 and x30, then sp += 16: the frame is closed
  ret                                   ; return to the address in x30, with the Bool in w0
```

<!-- src: probes/found-simd/layout.swift `anyZero` (re-run 2026-11-27 with Swift 6.4.4: the call to specialized SIMD<>.min(), defined in the same object as sminv.16b b0, v0 / fmov w0, s0 / ret); AGENTS.md "SIMD16<UInt8> on 6.4" (any()/all() out-of-line calls elsewhere; fixed in 6.5-dev) -->

This is why Bytes' `ByteLanes` builds its tests from wrapping arithmetic and bitwise operations (Part I, ["Scanning and
shuffles: `ByteLanes`, `ByteMatches`, `GroupShuffle`,
`CBytesNEON`"](OPTIMIZATION.md#7-scanning-and-shuffles-bytelanes-bytematches-groupshuffle-cbytesneon)).
`ByteMatches.any` ORs the two 64-bit halves of the mask as integers instead of reducing across lanes; the listing above
ends with exactly that: `dup.2d`, `orr`, `fmov`, `cmp`, `cset`.
<!-- src: Bytes/OPTIMIZATION.md (old) §8 "Which SIMD16 operations are safe on Swift 6.4"; Bytes/Sources/Bytes/ByteScan.swift ByteMatches.any ("the two halves ORed as 64-bit words, rather than a reduction across lanes"); the dup.2d/orr/fmov tail is in the containsComma listing in section 2.2 -->

#### From a mask to a position: no movemask on NEON

Knowing that some lane matched is half the job: a scanner wants to know *which* lane. x86 has an instruction
(`pmovmskb`) that gathers one bit per lane into a general-purpose register, where a bit scan finds the lane. NEON has no
such instruction, so Bytes builds it from smaller ones. `ByteMatches.nibbleMask` packs the mask to four bits per lane
with four instructions: a compare against zero to spread each lane's high bit through the whole lane (`sshr` by 7, which
LLVM writes `cmlt #0`), `shrn` to shift each pair of lanes right by 4 and narrow to bytes, `fmov` to a general-purpose
register, and an `and` that keeps one bit per nibble. Lane `i` lands in bit `4i + 3`. `firstIndex` is then a
trailing-zero count divided by 4.

```swift
// ByteMatches.nibbleMask (little-endian path)
let full = bitCast(bitCast(highBits, to: SIMD16<Int8>.self) &>> 7, to: SIMD16<UInt8>.self)
let pairs = bitCast(full, to: SIMD8<UInt16>.self)
let narrowed = (pairs &>> 4)._lowBytes
return bitCast(narrowed, to: UInt64.self) & 0x8888_8888_8888_8888

// firstIndex: lanes == 0 ? nil : lanes.trailingZeroBitCount &>> 2
```

```asm
; example (clang -O2): the same four instructions, then the bit scan (ARM64 has no count-trailing-zeros: rbit, then clz)
; v0 holds the match mask on entry. Notation: ".16b" is sixteen byte lanes and ".8b" the eight lanes of the low half;
; d0 is the low 64 bits of v0; x8 and w8 are the same register, 64 and low 32 bits.
cmlt.16b v0, v0, #0                     ; each lane becomes all ones if its high bit was set (it is negative), else 0
shrn.8b  v0, v0, #0x4                   ; each 16-bit pair >> 4, low byte kept: lane i's bits land in nibble i
fmov     x8, d0                         ; the 8 bytes (64 bits) to a general-purpose register
and      x0, x8, #0x8888888888888888    ; keep bit 3 of each nibble: lane i is bit 4i + 3
...                                     ; (code omitted between the two steps)
rbit     x8, x0                         ; reverse the bits ...
clz      x8, x8                         ; ... and count leading zeros: trailing zeros of x0
lsr      w8, w8, #2                     ; divide by 4: the lane number
```

<!-- src: probes/found-simd/lanes.c `t_nibble` (cmlt, shrn, fmov, and: the C form of ByteMatches.nibbleMask) and main's ctz/4 (rbit, clz, lsr); Bytes/Sources/Bytes/ByteScan.swift ByteMatches.nibbleMask and firstIndex -->

When a whole 64-byte block's mask is needed, `ByteBlock.gather` (what `ByteBlock.mask` calls) ANDs each lane with its
bit position within a byte (`1, 2, 4, …, 128`) and sums them with three rounds of pairwise adds (`bytes_addp`, `addp`):
9 vector instructions for 64 lanes, against four `ByteMatches.bitmask`s' dozen scalar ones each.
<!-- src: Bytes/Sources/Bytes/ByteBlock.swift `gather` and its comments (9 vector instructions for 64 lanes, against four ByteMatches.bitmask's dozen scalar ones each; `bytes_addp` over CBytesNEON.h; the C function `bytes_movemask64` this replaced) -->

The figure follows these steps on a line of 16 bytes that has commas in lanes 3 and 9. Every row stands under the lanes
that it was made from, down to the answer.

<!-- viz: found-simd-mask -->
```
bytes      k  e  y  ,  v  a  l  u  e  ,  x  =  y  ␣  z  !        lane 0 … 15
cmeq ','   00 00 00 FF 00 00 00 00 00 FF 00 00 00 00 00 00
umaxv      FF  (non-zero: some lane matched)
shrn #4    nibble i is F where lane i matched: nibbles 3 and 9 set → 0x0000_00F0_0000_F000
and 0x88…  one bit per lane → 0x0000_0080_0000_8000     (lane 3 is bit 15, lane 9 is bit 39)
rbit, clz  15 trailing zeros;  15 >> 2 = 3  → the first comma is lane 3
```
<!-- /viz -->
<!-- src: probes/found-simd/lanes.c (cmeq(line,',') = 00 00 00 ff 00 00 00 00 00 ff …; umaxv ff; nibble 0000008000008000, ctz/4 = 3); the shrn intermediate 0x000000F00000F000 follows from the model, checked in check-model.mjs -->

### 2.7 Narrowing and widening: `shrn`, `xtn`

`xtn` ("extract narrow") keeps the low half of each lane: eight 16-bit lanes become eight bytes. `shrn` shifts right and
narrows in one instruction. A common use is to compress a comparison mask: shifting 16-bit lanes right by 4 and
narrowing gives four bits per byte lane, all 16 lanes packed into 64 bits, which is how `ByteMatches.nibbleMask` works
(after first spreading each lane's match bit through the lane).
<!-- src: AGENTS.md "Lane-mask tricks need varied test data" (ByteMatches.nibbleMask: one shrn; spread the high bit first); "Generic standard-library SIMD conversions..." (xtn, or shrn after a shift); Bytes/Sources/Bytes/ByteScan.swift nibbleMask (sshr, shrn, fmov, and; lane i in bit 4i + 3) -->

Arm's reference: [XTN,
XTN2](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/XTN--XTN2--Extract-Narrow-), [SHRN,
SHRN2](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/SHRN--SHRN2--Shift-Right-Narrow--immediate--).
<!-- src: ARM A64 instruction set architecture, XTN/XTN2 and SHRN/SHRN2 pages -->

```asm
; examples (clang -O2): two separate one-line functions, each taking eight 16-bit lanes in v0 and returning in v0
; Notation: the input has eight 16-bit lanes, and ".8b" is the eight byte lanes of the narrowed result (the low half).
xtn.8b  v0, v0                          ; 8 x 16-bit lanes -> 8 bytes (the low byte of each lane)
shrn.8b v0, v0, #0x4                    ; shift each 16-bit lane right by 4, then keep the low byte
```

<!-- src: scratchpad probes c.c `xt`, `shr` -->

<!-- viz: found-simd-narrow -->
Input: eight 16-bit lanes `1234 5678 9ABC DEF0 1111 2222 3333 4455`.

| Instruction | Result bytes (the upper 8 bytes of the register are zero) |
|---|---|
| `xtn.8b v0, v0` | 34 78 BC F0 11 22 33 55 |
| `shrn.8b v0, v0, #4` | 23 67 AB EF 11 22 33 45 |
<!-- /viz -->
<!-- src: probes/found-simd/lanes.c xtn and shrn4 lines (run on Apple silicon) -->

The opposite direction, **widening**, turns bytes into wider lanes so that sums do not overflow: `uxtl` and `uxtl2`
zero-extend the low or high half of a vector (eight bytes to eight 16-bit lanes), `umull` multiplies and widens in one
step, and `uaddw` adds a narrow vector into a wide one. Adler-32's portable loop does its widening with a mask and a
shift: it loads 16 bytes as eight 16-bit lanes and splits them into even bytes (`& 0xFF`) and odd bytes (`>> 8`),
because Swift 6.4 calls `SIMD16<UInt16>(truncatingIfNeeded:)` out of line.
<!-- src: Bytes/Sources/Bytes/Adler32.swift Adler32.checksum(_:continuing:) comments ("widening without SIMD16<UInt16>(truncatingIfNeeded:), which Swift 6.4 calls out of line"); uxtl/uxtl2/umull/uaddw per the Arm A64 reference (widening forms of the same family) -->

### 2.8 Dot products: `udot`

`udot` (the `FEAT_DotProd` feature, present on every Apple silicon Mac from the M1 on) multiplies groups of four bytes
from two vectors and adds each group's sum into a 32-bit lane: `acc[i] += a[4i]*b[4i] + a[4i+1]*b[4i+1] + …`. Adler-32
needs exactly two sums, the sum of the bytes and the position-weighted sum, and they are a dot product against all-ones
and a dot product against weights that count down (`128, 127, …, 1` for the 128-byte steps of the current loop, `64, …,
1` for a last odd 64-byte block). With `udot`, 1 MB of data takes Adler-32 half the instructions, 271 K instead of 555
K. The sums are also arranged so that no `udot` waits on the previous step's, and the M3 Ultra runs Adler-32 at 99 GB/s
at 1 MB (94–100 GB/s from 16 KB to 32 MB).
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/checksums.tsv (Adler32 16 KB 100.3, 256 KB 95.7, 1 MB 99.2, 4 MB 96.6, 8 MB 94.8, 32 MB 93.5 GB/s), which replaces the sets below; Tools/probes/results/M3-Ultra-2026-12-16/checksums.tsv (Adler32 1 MB 107.0 GB/s; 16 KB 106.0; 256 KB 102.7; 4 MB 104.0; 32 MB 102.2), which replaces the 2026-11-29 set's 106.3 and 102.0–105.6 below; Tools/probes/results/M3-Ultra-2026-11-29/checksums.tsv (Adler32 1 MB 106.3 GB/s; 16 KB 105.6; 256 KB 102.0; 4 MB 102.1; 32 MB 102.5); Bytes/Sources/CBytesCRC/include/CBytesCRC.h bytes_crc_udot comment; Bytes/Sources/Bytes/Adler32.swift `_updateDotProduct` weights `w0`…`w7` (128, 127, …, 1; the last four, `w4` through `w7`, are 64, …, 1, the weights of a single 64-byte block; the header's `bytes_adler_weights` table was replaced by these `Byte16` literals); Bytes/Benchmarks/RESULTS.md "Adler-32 with UDOT: 2x faster" (29 → 55 GB/s in the table; probe re-run 2026-11-21: 29.6 → 56.9 GB/s at 1 MB, libdeflate 62.2); Bytes/Benchmarks/RESULTS.md "Cleanup and improvements (2026-11-19)" (baselines speed-after → p3-spot, M3 Ultra); "2026-11-20, Adler-32: past `udot`'s latency"; Tools/probes/results/M3-Ultra-2026-11-20/checksums.tsv (Adler32 1 MB 101.2 GB/s) -->

Arm's reference: [UDOT
(vector)](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/UDOT--vector---Dot-Product-unsigned-arithmetic--vector--).
<!-- src: ARM A64 instruction set architecture, UDOT (vector) page -->

```asm
; example (clang -O2): vdotq_u32(acc, a, b); v0 = acc (four 32-bit lanes), v1 = a and v2 = b (sixteen bytes each)
; Notation: ".4s" means four 32-bit lanes: the accumulator's lanes. The byte inputs are read four at a time.
; for each of 4 lanes: v0[i] += v1[4i..4i+3] . v2[4i..4i+3]  (four byte-products summed)
udot.4s v0, v1, v2                      ; dot product of byte groups, added into the 32-bit lanes of v0
```

<!-- src: scratchpad probe c.c `dot` -->

The figure shows one `udot` on small numbers. The accumulator starts at `100 200 300 400`, `v1` is the
bytes 1 to 16, and `v2` is `1 2 3 4` repeated; the result is what the instruction gives on real hardware.

<!-- viz: found-simd-udot -->
| Lane | Bytes of `v1` | Bytes of `v2` | Dot product | `v0` before | `v0` after |
|---|---|---|---|---|---|
| 0 | 1 2 3 4 | 1 2 3 4 | 30 | 100 | 130 |
| 1 | 5 6 7 8 | 1 2 3 4 | 70 | 200 | 270 |
| 2 | 9 10 11 12 | 1 2 3 4 | 110 | 300 | 410 |
| 3 | 13 14 15 16 | 1 2 3 4 | 150 | 400 | 550 |
<!-- /viz -->
<!-- src: probes/found-simd/lanes.c udot line (130 270 410 550 from acc 100 200 300 400, a = 1..16, b = 1 2 3 4 repeated) -->

You do not always need to write `udot` yourself. This loop sums an array of bytes into a `UInt32`, and the compiler
chose `udot` against a vector of ones.

```asm
; example: for b in s { total &+= UInt32(b) }     x0 = pointer, count in x1
; In the loop x8 points 32 bytes into the data, x10 counts the bytes left, v1 = all-ones bytes, and v0, v2, v3, v4 are
; the accumulators (four 32-bit lanes each, ".4s"). Notation: [x8, #-0x20] is x8 - 32 (x8 unchanged); [x8], #0x40 is
; post-increment; <L3> is a label; b.ne reads the flags that subs set.
<L3>:                                   ; main loop: 64 bytes per iteration
  ldp   q5, q6, [x8, #-0x20]            ; load the 32 bytes before x8 into v5, v6
  ldp   q7, q16, [x8], #0x40            ; load the next 32 bytes into v7, v16; then x8 += 64
  udot.4s v0, v5, v1                    ; v1 holds all-ones bytes: each lane gets the sum of four bytes added to v0
  udot.4s v2, v6, v1                    ; four independent accumulators (v0, v2, v3, v4): four chains, not one
  udot.4s v3, v7, v1                    ; same for v7, adding into v3
  udot.4s v4, v16, v1                   ; same for v16, adding into v4
  subs  x10, x10, #0x40                 ; 64 fewer bytes to go, and set the flags
  b.ne  <L3>                            ; if bytes remain (result not zero), loop
  add.4s v0, v2, v0 ...                 ; after the loop: add the accumulators (the rest of the adds is omitted), then
  addv.4s s0, v0                        ; "add across vector": horizontal sum of the four lanes into s0
```

<!-- src: probes/found-simd/layout.swift `sumBytes`, `xcrun swiftc -O` 6.4.4 (re-run 2026-11-27; the loop is the one the earlier scratchpad probe a.swift showed); the 8-byte udot.2s loop after it and the scalar tail are omitted -->

Note the four accumulators: the compiler broke one dependency chain into four independent ones ([section
1.2](#12-latency-throughput-and-dependency-chains)). Adler-32's weighted sum is different, and Swift's SIMD types have
no widening dot product, so Bytes' `Adler32` calls a `static inline` C wrapper around the instruction and keeps the loop
in Swift. Part I (["Adler-32: `udot`"](OPTIMIZATION.md#adler-32-udot)) describes the loop, and Part II (["Reaching
instructions Swift cannot name"](OPTIMIZATION.md#reaching-instructions-swift-cannot-name)) walks through its machine
code.
<!-- src: Bytes/Benchmarks/RESULTS.md "Adler-32 with UDOT: 2x faster" -->

### 2.9 Carry-less multiply, CRC, AES, and SHA instructions

ARM64 has instructions for whole algorithms, which Swift cannot express and which Bytes reaches through small C targets
(Part I, ["Builds and traits: optimized, `Portable`, and
no-C"](OPTIMIZATION.md#15-builds-and-traits-optimized-portable-and-no-c)).

**`pmull`: carry-less multiply.** A carry-less multiply multiplies two bit strings with XOR in place of addition. A CRC
is polynomial division over GF(2) (arithmetic on single bits, where addition is XOR), so it is built from carry-less
multiplies. `pmull` does a 64x64 multiply to a 128-bit result in one instruction, and `pmull2` does it on the upper
halves.
<!-- src: Bytes/OPTIMIZATION.md (old) §13 glossary "Carry-less multiplication" -->

Arm's reference: [PMULL,
PMULL2](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/PMULL--PMULL2--Polynomial-Multiply-Long-).
<!-- src: ARM A64 instruction set architecture, PMULL/PMULL2 page; pmull.1q is the 64 x 64 -> 128 form (FEAT_PMULL), as in the listings below -->

Long multiplication writes one shifted copy of the first number for every 1 bit of the second and adds the copies. In
the carry-less version the copies are combined with XOR, so two 1s in a column give 0 and nothing carries into the next
column. The figure multiplies `1011` by `0110`: the ordinary product is 66, the carry-less product `0x3A`, as the
instruction returns.

<!-- viz: found-simd-pmull -->
```
          1 0 1 1        a
        × 0 1 1 0        b
        ---------
        1 0 1 1 0        a << 1   (b has a 1 in bit 1)
      1 0 1 1 0 0        a << 2   (b has a 1 in bit 2)
      ---------------
XOR:    1 1 1 0 1 0      = 0x3A   (carry-less: pmull)
ADD:  1 0 0 0 0 1 0      = 66     (ordinary multiply: carries move left)
```
<!-- /viz -->
<!-- src: probes/found-simd/lanes.c "pmull 1011 x 0110 = 3a (integer multiply would give 66)" -->

Why that helps a CRC. The CRC-32 of a message is the remainder of the message, read as a polynomial with 0/1
coefficients, divided by a fixed polynomial `P`. Over GF(2), multiplication and remainder are linear: the CRC of two
messages XORed is the XOR of their CRCs, and the contribution of a block of data that sits `n` bytes before the end is
the block multiplied by `x^(8n)` and reduced modulo `P`. **Folding** applies that: to move a 16-byte accumulator forward
by `n` bytes without processing the bytes in between, multiply it by the constant `x^(8n) mod P` (precomputed; the low
and high 64-bit halves of the accumulator need slightly different constants, because they are 64 bits apart) with
`pmull` and `pmull2`, XOR the two 128-bit products, and XOR in the next 16 bytes of data. Bytes keeps the constants in
`CRC32.fold1536` (192 bytes) and `CRC32.fold128` (16 bytes) and does one fold with `CarrylessFold.fold`, Swift on three
one-instruction wrappers from the `CBytesCRC` C target:

```swift
// CarrylessFold (abridged: the real function tests a build-time constant and writes low ^ high ^ data,
// two eors, where eor3 is not available)
/// x.low × constants.low ⊕ x.high × constants.high ⊕ data, carry-less.
public static func fold(_ x: SIMD16<UInt8>, _ data: SIMD16<UInt8>, _ constants: SIMD16<UInt8>) -> SIMD16<UInt8> {
    let low = bytes_crc_pmull_low(x, constants)       // pmull
    let high = bytes_crc_pmull_high(x, constants)     // pmull2
    return bytes_crc_eor3(low, high, data)            // eor3
}
```

<!-- src: Bytes/Sources/Bytes/CarrylessFold.swift `fold`; Bytes/Sources/CBytesCRC/include/CBytesCRC.h bytes_crc_pmull_low, bytes_crc_pmull_high, bytes_crc_eor3 (the veor3q_u8 branch under __ARM_FEATURE_SHA3); Bytes/Sources/Bytes/CRC32.swift fold constants comment ("x^(n + 32) and x^(n − 32) mod P, bit-reflected and shifted left one, for folding 16 bytes forward by n bits (the low half has 64 bits further to go)"); the linearity argument is the standard one behind folding CRCs with carry-less multiplies -->

Each accumulator is an independent chain: folding one never reads another, so the core can overlap as many as the code
gives it. CRC-32 on Apple silicon keeps **twelve** 16-byte accumulators and folds 192 bytes per step. Twelve, because
each fold is three vector operations (two `pmull` and one `eor3`) for 16 bytes, so a step is 36 operations on 4 vector
pipes: 9 cycles for 192 bytes, about 21 bytes a cycle. More accumulators cover the latency better: with eight, the fold
reaches 90% of that bound in cache, with twelve about 98% (measured on the M1 Max, where 1 MB went from 18.2 to 16.0
µs). On the M3 Ultra the fold runs at 78–81 GB/s from 256 KB to 32 MB. At 128 MB it reads from memory and runs at 73
GB/s, close to what one core can load (78 GB/s).
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/checksums.tsv (CRC32 256 KB 79.3, 1 MB 80.5, 4 MB 81.0, 8 MB 79.7, 32 MB 78.1, 128 MB 72.8 GB/s) and summary.tsv (78.2), which replace the M3 Ultra sets below; Tools/probes/results/M3-Ultra-2026-12-16/checksums.tsv (CRC32 256 KB 85.2, 1 MB 85.9, 4 MB 85.4, 8 MB 85.4, 32 MB 84.7, 128 MB 77.2 GB/s; 85.2/73.1 = 1.17, 84.7/77.0 = 1.10); the 2026-11-29 set: Tools/probes/results/M3-Ultra-2026-11-29/checksums.tsv (CRC32 256 KB 85.0, 1 MB 85.6, 4 MB 84.4, 8 MB 85.2, 32 MB 84.3, 128 MB 75.7 GB/s) against M3-Ultra-2026-11-20/checksums.tsv (73.1, 73.4, 75.1, 75.2, 77.0); Tools/probes/README.md "Result sets" (CRC commits since); Bytes/Sources/Bytes/CRC32.swift CRC32._fold ("Twelve accumulators, folded 192 bytes a step. (Eight, 128 bytes a step, ran at 90% of the vector pipes' bound in cache, 61 GB/s, where libdeflate's 12 ran at 98%.)"); Bytes/Benchmarks/RESULTS.md "2026-11-27, later" ("CRC-32's fold has 12 accumulators…: 1 MB 18.17 → 16.04 and 16.33 µs (−11%, level with libdeflate's 16.0–16.3)"; 1,048,576 B / 16.04 µs = 65 GB/s is arithmetic on that row); "CRC-32's pmull fold, looked at and not changed" (24 vector operations, 6 cycles on 4 pipes; the 2026-11-27 note: twelve took the fold from 90% to about 98% of the bound) and "**Not done:**" paragraph ("from memory the fold is at the load rate") -->

<!-- viz: found-simd-crcfold -->
```
start    x0 … x11 = blocks b0 … b11   (the register's old value is XORed into the first 4 bytes of x0)
step k   x_j = pmull(x_j.low, K) ^ pmull2(x_j.high, K) ^ b(12k + j)      for j = 0 … 11, each independent
         3 vector operations per accumulator, 36 per 192 bytes
end      x = fold128(x0, x1);  x = fold128(x, x2);  …  x = fold128(x, x11)     (K for 16 bytes)
         then the CRC32 instruction twice on the 16 bytes: the checksum
```
<!-- /viz -->

Here is the loop's machine code, from a C version of the same fold with the same twelve accumulators
(`clang -O2 -march=armv8.4-a+crypto+sha3`). Each accumulator costs `pmull`, `pmull2`, and `eor3`; the loads come two at
a time with `ldp`:

```asm
; x1 = input pointer, x2 = 192-byte steps left, v0 = the fold constants, v20 and v6 = two of the twelve accumulators
; (v21 is a scratch register for the first product). Notation: ".1q" means one 128-bit lane (a product that wide);
; ".16b" is sixteen byte lanes; <L0> is a label; b.ne reads the flags that subs set.
<L0>:                                   ; one iteration consumes 192 bytes (12 vectors): 45 instructions
  pmull.1q  v21, v20, v0                ; v21 = (low 64 bits of accumulator v20) x (low 64 bits of v0), carry-less
  pmull2.1q v20, v20, v0                ; v20 = (high 64 bits of v20) x (high 64 bits of v0)
  ldp   q22, q23, [x1]                  ; load the next 32 bytes of input into v22, v23
  eor3.16b v20, v21, v20, v22           ; v20 = v21 ^ v20 ^ v22: three-way XOR in ONE instruction: the new accumulator
  pmull.1q  v21, v6, v0                 ; the same for the next accumulator, v6 ...
  pmull2.1q v6, v6, v0                  ; ... its high-half product
  eor3.16b  v6, v21, v6, v23            ; ... and its 16 input bytes (v23)
  ...                                   ; ten more accumulators, five more ldp
  add   x1, x1, #0xc0                   ; input pointer += 192
  subs  x2, x2, #0x1                    ; one fewer step, and set the flags
  b.ne  <L0>                            ; if steps remain (result not zero), loop
```

<!-- src: probes/found-simd/crcfold.c, `xcrun clang -O2 -march=armv8.4-a+crypto+sha3 -I Bytes/Sources/CBytesCRC/include -c`, disassembled with xcrun objdump; the loop is 45 instructions (24 pmull/pmull2, 12 eor3, 6 ldp, add, subs, b.ne) -->

Read it as the shape of the algorithm: each accumulator's low and high halves are multiplied by two constants (`pmull`,
`pmull2`) that advance it, and the products are XOR-ed with new data (`eor3`). Independent accumulators give the core
independent chains. The Swift loop reads each 192-byte step as a fixed-size sub-cursor, so its twelve loads need no
bounds checks of their own.
<!-- src: Bytes/OPTIMIZATION.md (old) §10 "CRC-32: 1.7–2.3x zlib" (accumulators, pmull/pmull2 constants); Bytes/Sources/Bytes/CRC32.swift _fold doc comment ("Each 192-byte step is read as a fixed-size sub-cursor, so its twelve loads need no bounds checks of their own") -->

**`crc32x`, `crc32b`: the CRC32 instructions.** These compute the CRC-32 (the IEEE polynomial) of 8 bytes, or 1 byte, in
one instruction. Bytes uses them for inputs under 64 bytes, to reduce the folded accumulators, and for the end of the
buffer. It doesn't use the Castagnoli variant, `crc32c*`. One `crc32x` has 3 cycles of latency and a throughput of 1 a
cycle, and each depends on the previous one's result, so a run of them is a chain: 8 bytes per 3 cycles.
Folding beats that chain from surprisingly short inputs. From 64 to 255 bytes Bytes folds with four accumulators, 64
bytes a step, which takes 26% less time than the chain at 64 bytes and 72% less at 255.
<!-- src: Bytes/Sources/Bytes/CRC32.swift shortFoldThreshold (64), foldThreshold (256), _foldShort; Bytes/Benchmarks/RESULTS.md "2026-12-20: small CRC-32..." (64 B 2,290 → 1,694 µs −26%; 255 B 9,273 → 2,595 µs −72%) -->
<!-- src: Bytes/Sources/CBytesCRC/include/CBytesCRC.h bytes_crc32_u64 (__crc32d), bytes_crc32_u8 (__crc32b); Bytes/Sources/Bytes/CRC32.swift foldThreshold (256; "shorter ones take the CRC32 instructions 8 bytes at a time (one per 3 cycles, a dependency chain)") and _hardwareUpdate; grep of Bytes/Sources finds no crc32c; Bytes/Benchmarks/RESULTS.md "What the cores can do" (scalar crc32x: latency 3, throughput 1) -->

```asm
; w0 = the running CRC (a 32-bit value, so a w register: the low half of x0). First loop: x10 = pointer into the
; data, x11 = 8-byte groups left. Second loop: x10 = start of the leftover bytes, x9 = index, x8 = count.
; Notation: [x10], #0x8 is post-increment (use x10, then add 8); <L3> and <L5> are labels; b.ne and b.lt read the flags
; set by the subs or cmp just above them.
<L3>:                                   ; CRC32._hardwareUpdate: whole 8-byte groups of the tail
  ldr   x12, [x10], #0x8                ; load 8 bytes into x12; then pointer += 8
  crc32x w0, w0, x12                    ; w0 = CRC-32 of (w0, those 8 bytes): one instruction
  subs  x11, x11, #0x1                  ; one fewer group, and set the flags
  b.ne  <L3>                            ; loop while groups remain (result not zero)
<L5>:                                   ; the last 0-7 bytes, one at a time
  ldrb  w11, [x10, x9]                  ; load one byte at x10 + x9 (zero-extended into w11)
  crc32b w0, w0, w11                    ; fold it in: w0 = CRC-32 of (w0, that byte)
  add   x9, x9, #0x1                    ; index += 1
  cmp   x9, x8                          ; compare the index with the count, setting the flags
  b.lt  <L5>                            ; index < count (signed): next byte
```

<!-- src: objdump of Bytes/.build/agent-tools/Bytes.o, CRC32._hardwareUpdate at 0x49254–0x4928c -->

**`aese`, `aesmc`: one AES round.** `aese` does the AddRoundKey, SubBytes, and ShiftRows steps; `aesmc` does MixColumns.
A round is the pair. AES-128 is ten `aese` with nine `aesmc` between them (the last round has no MixColumns), then an
XOR with the last round key. Arm's reference:
[AESE](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/AESE--AES-single-round-encryption-),
[AESMC](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/AESMC--AES-mix-columns-).
<!-- src: Bytes/OPTIMIZATION.md (old) §10 (AES rounds); Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h bytes_aese / bytes_aesmc doc comments ("aese: AddRoundKey with key, then SubBytes and ShiftRows"); Bytes/Sources/BytesCrypto/AES.swift `aesRound` doc comment ("aese then aesmc: one full middle round but its key addition (which the next aese does). Apple's cores fuse the pair"; the header's `bytes_aes_round` was replaced by it); ARM A64 instruction set architecture, AESE and AESMC pages -->

```asm
; example (clang -O2 -march=armv8.4-a+crypto): vaesmcq_u8(vaeseq_u8(state, roundKey)); v0 = state, v1 = round key
; Notation: ".16b" is sixteen 1-byte lanes: the 16 bytes of the AES state. The result stays in v0.
aese.16b  v0, v1                        ; v0 = SubBytes(ShiftRows(v0 ^ round key v1))
aesmc.16b v0, v0                        ; v0 = MixColumns(v0): together, one AES round for 16 bytes
```

<!-- src: scratchpad probe c.c `aes_round`; probes/found-simd/lanes.c t_aes (the same two instructions; on a zero state and zero key the result is 63 in every byte, SubBytes(0) = 0x63, which MixColumns leaves unchanged) -->

The register holds the AES state as a 4×4 matrix of bytes, one column after another. `aese` XORs the key, rotates row
`r` left by `r` columns (so bytes move between columns, and therefore between groups of four lanes), and looks every
byte up in the S-box. `aesmc` then replaces each column by a mix of its own four bytes. One block's rounds depend on
each other, but different blocks do not, so the cipher's modes decide how much parallelism there is. In counter mode
(CTR, which encrypts a counter and XORs the result into the data) every block is independent:

<!-- viz: found-simd-aese -->
```
lane i of the state is row (i mod 4), column (i div 4)
aese:    x = state ^ key                    lane i
         ShiftRows: row r rotated left by r columns:  new lane i = x[(i + 4·(i mod 4)) mod 16]
                    lane  0  1  2  3 |  4  5  6  7 |  8  9 10 11 | 12 13 14 15
                    from  0  5 10 15 |  4  9 14  3 |  8 13  2  7 | 12  1  6 11
         SubBytes: every byte through the S-box (a fixed 256-entry table)
aesmc:   MixColumns: each column's four bytes mixed into four new bytes
```
<!-- /viz -->
<!-- src: the AES state layout and ShiftRows per FIPS 197 (the lane formula is the standard column-major permutation), as the Arm AESE page describes the operation; lane mapping computed in viz/found-simd.js model.shiftRows -->

Apple's cores fuse the pair, that is, run it as one operation: about 3 cycles of latency for a round, and 3.9 rounds
started per cycle. So the limit is the chain, not the units. One block's rounds advance one pair per 3 cycles, and the
core can start almost 4 pairs per cycle, so it takes 12 independent blocks in flight to keep every unit busy. The first
chart is that rule, and the second what we measured: with eight chains the M3 Ultra's core starts 2.68 rounds a cycle,
and 8 ÷ 3 is 2.67.

<!-- viz: found-simd-chains -->
| Blocks in flight | Pairs issued per cycle (n ÷ 3, at most 4) |
|---|---|
| 4 | 1.33 |
| 6 | 2.00 |
| 8 | 2.67 |
| 12 | 4.00 |
| 16 | 4.00 |

Measured on an M3 Ultra: 2.68 pairs per cycle with 8 chains, 3.74 with 16, 3.90 with 24.
<!-- /viz -->
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/insn.tsv (aese+aesmc pair: latency 2.69; 2.68 at 8 chains, 3.74 at 16, 3.90 at 24); Bytes/Benchmarks/RESULTS.md "What the cores can do" (aese+aesmc pair: 3 cycles latency, 3.7–3.95 pairs per cycle; "Eight chains cap a 3-cycle instruction at 8/3 = 2.7 a cycle" in the M1-vs-M3 section's note); n ÷ 3 is arithmetic on that latency -->

With eight blocks in flight, each round of the eight waits 3 cycles for the last, so a group of 128 bytes takes about 32
cycles: about 4 bytes a cycle, or 16 GB/s at 4 GHz. Bytes' counter mode (`counterModeBatches12`) keeps twelve blocks
(192 bytes) in flight instead, with one straight-line loop per key size and counter layout so that the round keys and
the twelve states stay in registers. On the M3 Ultra, AES-128-CTR encrypts 1 MB in 51.7 µs, which is 20 GB/s and 5.1
bytes a cycle (CommonCrypto, Apple's own library, takes 56.4 µs), and AES-256-CTR, with 14 rounds instead of 10, in 71.0
µs (71.9). That's less than the 1.5x over eight blocks that the round count alone suggests: besides the rounds, about
12.5 vector operations a block (the counter, the last round, the final XOR) take issue slots once the chains stop
binding. An 8-block loop handles remainders of 128 to 191 bytes and the little-endian counter's carry.
<!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening: every row on the final code" (AES-128-CTR, AES-256-CTR against the best other), its raw rows crypto.out: "AES-128-CTR 1 MB" Bytes 206,591 cycles and 51,679 ns, CommonCrypto 56,351 ns; "AES-256-CTR 1 MB" 71,039 and 71,871 ns; 1,048,576 B / 51.679 µs = 20.3 GB/s, / 206,591 cycles = 5.08; before that, on the M1 Max: Bytes/Benchmarks/RESULTS.md "2026-11-27: AES-CTR with 12 blocks in flight…" (table: AES-128-CTR 85 / 84 µs → 70 / 69 µs (−18%, 15.1 GB/s), CommonCrypto 78 µs; AES-256-CTR 120 → 90 µs (−25%); "about 12.5 vector µops a block besides the AES rounds"; "the 8-block kernel kept for 128–191-byte remainders and the little-endian counter's carry"); "What the cores can do" paragraph (8 blocks, 32 cycles, 4 bytes a cycle, 12.8 GB/s at 3.21 GHz, measured 12 GB/s; the 1.5x estimate); LESSONS.md "Twelve AES chains, a GCM loop that's busy not waiting…" (aese+aesmc fuse into one slot); Bytes/Sources/BytesCrypto/AES.swift counterModeBatches12 -->

ChaCha20 is also built from independent blocks, and needs eight of them to fill the pipes.
<!-- src: Bytes/OPTIMIZATION.md (old) §10 "AES-GCM and TLS 1.3 in Swift" ("as ChaCha20 needs eight blocks to fill the pipes") -->

**`sha256h`, `sha256h2`, `sha256su0`, `sha256su1`: SHA-256.** Two instructions (`sha256h`, `sha256h2`) perform four
rounds of the compression function, and two (`sha256su0`, `sha256su1`) compute four new words of the message schedule.
Arm's reference:
[SHA256H](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/SHA256H--SHA256-hash-update--part-1--).
Here is a real excerpt from Bytes' SHA-256 code, loading a 64-byte block and doing its first rounds:

```asm
; x9 = a pointer 32 bytes into the current 64-byte block, x8 = blocks left; the SHA-256 state is A-D in v1 and E-H
; in v0; v2 holds the first four round constants K. Notation: ".4s" is four 32-bit lanes (four words), ".16b"
; sixteen bytes; [x9, #-0x20] is the address x9 - 32 (x9 unchanged), and [x9], #0x40 is post-increment (use x9, then
; add 64 to it). <L0> and <L2> are labels.
<L0>:                                   ; the block loop: 100 instructions per 64-byte block
  cbz   x8, <L2>                        ; no block where one is expected: trap (a bounds check)
  ldp   q26, q27, [x9, #-0x20]          ; load bytes 0..31 of the block
  ldp   q28, q31, [x9], #0x40           ; load bytes 32..63; then x9 += 64 (the next block)
  rev32.16b v30, v26                    ; reverse the bytes in each 32-bit word: SHA-256 words are big-endian
  rev32.16b v29, v27                    ; the same for the other three vectors: the block's 16 words are now
  rev32.16b v28, v28                    ; in v30, v29, v28 and v27
  rev32.16b v27, v31
  add.4s v31, v30, v2                   ; add the round constants K[0..3] to the message words W[0..3]
  mov.16b v8, v1                        ; copy state words A-D; sha256h overwrites its first operand, and
                                        ; sha256h2 still needs the old A-D
  sha256h.4s  q8, q0, v31               ; 4 rounds: the new A-D, from A-D in q8, E-H in q0 and the words in v31
  mov.16b v26, v0                       ; copy state words E-H
  sha256h2.4s q26, q1, v31              ; the same 4 rounds: the new E-H (from the old A-D in q1)
  sha256su0.4s v30, v29                 ; message schedule, step 1
  sha256su1.4s v30, v28, v27            ; message schedule, step 2: produces W[16..19], used in rounds 16-19
  ...                                   ; (the other 60 rounds, the old state added back, and the loop branch)
```

<!-- src: objdump of the release BytesCrypto.o (Swift 6.4.4), specialized static SHA256.compressWithInstructions(_:blocks:): the start of its block loop, 100 instructions from <L0> to the closing b.ne; ARM A64 instruction set architecture, SHA256H page -->

SHA-512 and SHA-384 use the matching `sha512h`/`sha512h2` (two rounds) and `sha512su0`/`sha512su1` (two schedule words):
a block loop of 462 instructions for each 128-byte block, which took SHA-512 of 1 MB from 38 M instructions to about 4 M
(CryptoKit: 4.34 M). `sha256h` and `sha512h` start at half an instruction per cycle on both machines, among the slowest
in the core's table.
<!-- src: Bytes/Benchmarks/RESULTS.md "Crypto cleanup (2026-11-19)" (sha512h/sha512h2 two rounds, su0/su1 two schedule words; block loop now 462 instructions (release BytesCrypto.o); 38 M → 4.01 M, 0.64 ms against CryptoKit's 0.64 ms); "What the cores can do" table (sha256h, sha512h: 0.5 per cycle) -->

### 2.10 Reaching these from Swift

Swift has no intrinsics (functions that map to one instruction) for `tbl` with run-time indices, `pmull`, `crc32`,
`udot`, or the AES and SHA instructions. Bytes reaches them through three small C targets (`CBytesNEON`, `CBytesCRC`,
`CBytesCrypto`) of `static inline` functions over C vector types that Swift imports as SIMD types (`SIMD16<UInt8>`,
`SIMD4<UInt32>`); Swift inlines them, so each call becomes the single instruction. `ld3`/`st4` on explicit vectors are
out of reach both ways (a C wrapper would need pointers): Bytes gets them only from the vectorizer. Part II (["Write
SIMD by hand, and reach instructions Swift cannot
name"](OPTIMIZATION.md#4-write-simd-by-hand-and-reach-instructions-swift-cannot-name)) covers how, and what goes wrong.
<!-- src: Bytes/OPTIMIZATION.md (old) §9; Bytes/Sources/CBytesNEON, CBytesCRC, CBytesCrypto (target names; ext_vector_type(16) u8 and ext_vector_type(4) u32 typedefs); Bytes/Benchmarks/RESULTS-base64.md "The ceiling" ("Swift has no way to emit them for explicit vectors: Swift has no intrinsics, and a C wrapper would need pointers"); Bytes/Benchmarks/RESULTS.md line 578 -->

#### What Swift's SIMD types compile to

The first half of the story is what Swift's own `SIMD16<UInt8>` and friends give you. A `SIMD16<UInt8>` is a
standard-library struct over one LLVM vector, and many of its operators compile to exactly one instruction. The table is
from a test that wraps each operator in an `@inline(never)` function (Swift 6.4.4, `-O`):

| Swift on `SIMD16<UInt8>` | Compiles to | Cost |
|---|---|---|
| `a &+ b`, `a &- b` | `add.16b`, `sub.16b` | one instruction |
| `a & b`, `a \| b`, `a ^ b` | `and.16b`, `orr.16b`, `eor.16b` | one instruction |
| `a &>> 4`, `a &<< 4` (constant shift) | `ushr.16b`, `shl.16b` | one instruction |
| `a .== b`, `a .< b` (two vectors) | `cmeq.16b`, `cmhi.16b` (operands swapped for `.<`) | one instruction |
| `SIMD8<UInt16>` `a &* b` | `mul.8h` | one instruction |
| `pointwiseMin(a, b)` | `umin.16b`, in a separate out-of-line function | a call |
| `a .== 0x2C` (a scalar operand) | a loop over the lanes through the stack | about 30 instructions, a lane at a time |
| `a.replacing(with: b, where: mask)` | `dup`, `cmgt`, `bsl`, and `mov.b` for each lane | 80 instructions where one `bsl` would do |
| a dynamic subscript, as in a swizzle `a[Int(i[lane])]` | a loop of byte loads and stores through the stack | a lane at a time |

<!-- src: probes/found-simd/ops.swift, `xcrun swiftc -O -parse-as-library -c`, Xcode 27.3 Swift 6.4.4, disassembled with xcrun objdump (opAdd… opSwizzle; the replacing(with:where:) function is 80 instructions from 0x48 to 0x184; opEqScalar is a 16-iteration loop of about 30 instructions); AGENTS.md "SIMD on Swift 6.4" (scalar-operand comparisons, pointwiseMin/Max, array-literal vectors compile badly); Bytes/Sources/Bytes/ByteScan.swift ByteLanes doc comment (two vectors compared are one instruction on 6.4, those against a scalar compile a lane at a time; SIMDMask.any() inlined in some loops) -->

The rule that comes out of the table is the one Bytes follows: use the operations that map one to one (add, subtract,
bitwise, constant shifts, comparisons of two vectors) and splat a scalar into a vector (`SIMD16(repeating: byte)` is the
`movi.16b v1, #0x2c` in the listing in section 2.2) before comparing. Everything that moves data between lanes by a
computed rule, which is what `tbl` is for, has no Swift operator that compiles well, and that gap is the reason for the
C targets. A cast between vector shapes with `bitCast` (`SIMD16<UInt8>` to `SIMD2<UInt64>`, say) is free: it
reinterprets the same register.

#### Calling an instruction through a C wrapper

The second half is how a C wrapper becomes one instruction. A header declares the vector type with Clang's
`ext_vector_type` attribute, which Swift's importer maps to a `SIMD` type, and a `static inline` function around the ARM
C intrinsic that has the instruction's name:

```c
// CBytesNEON.h
typedef uint8_t bytes_u8x16 __attribute__((ext_vector_type(16)));   // imported into Swift as SIMD16<UInt8>

#define BYTES_INLINE static inline __attribute__((always_inline))

/// A lookup in a 16-byte table: `vqtbl1q_u8`.
BYTES_INLINE bytes_u8x16 bytes_table1(bytes_u8x16 a, bytes_u8x16 index) {
    return (bytes_u8x16)vqtbl1q_u8((uint8x16_t)a, (uint8x16_t)index);   // (with a portable fallback elsewhere)
}
```

Swift sees `bytes_table1(_: SIMD16<UInt8>, _: SIMD16<UInt8>) -> SIMD16<UInt8>`. The function is `static inline` and
`always_inline`, so the Swift compiler imports its body, inlines it into the caller, and LLVM selects `tbl.16b` for the
intrinsic. Arm's intrinsics are documented in [the Neon intrinsics
reference](https://developer.arm.com/architectures/instruction-sets/intrinsics/) (the `vqtbl1q_u8` entry gives the
instruction it compiles to). The same pattern covers the carry-less multiply and CRC (`CBytesCRC`:
`bytes_crc_pmull_low`, `bytes_crc_pmull_high`, `bytes_crc_eor3`, `bytes_crc_udot`, `bytes_crc32_u64`, composed in Swift
by `CarrylessFold.fold`) and the AES, SHA, and `pmull` wrappers (`CBytesCrypto`).
<!-- src: Bytes/Sources/CBytesNEON/include/CBytesNEON.h (bytes_u8x16 typedef, BYTES_INLINE, bytes_table1 and its doc comment; "the `static inline` function is inlined into Swift code as a single `tbl` instruction"); Bytes/Sources/CBytesCRC/include/CBytesCRC.h; Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h ("Each wrapper is `static inline`, so Swift inlines it as the instruction itself"); Arm Neon intrinsics reference -->

### 2.11 The families side by side

| Family | Instructions | Per lane | Used in Bytes for |
|---|---|---|---|
| Lane arithmetic | `add`, `sub`, `mul`, `usra`, shifts | lane `i` from lane `i` | Base64 character arithmetic, Adler-32's portable loop, masks |
| Structure loads | `ld1`–`ld4`, `st1`–`st4` | deinterleave on load, interleave on store | Base64's portable encoder (auto-vectorized `ld3`/`st4`) |
| Table lookup | `tbl`, `tbx` | lane `i` from the lane its index names | `ByteLanes.lookup(in:)`, Base64, `Byte3`/`Byte5`–`Byte7` unpacking |
| Rearranging | `zip1`/`zip2`, `uzp1`/`uzp2`, `ext` | fixed lane permutations | interleaving and deinterleaving four vectors |
| Compare and reduce | `cmeq`, `cmhi`, `umaxv`, `addv`, `addp` | masks, then one value | `ByteLanes`, `ByteMatches`, `ByteBlock.gather` |
| Narrow and widen | `xtn`, `shrn`, `uxtl`, `umull` | wider lane to narrower, and back | `nibbleMask`, Adler-32 |
| Dot product | `udot` | four bytes to one 32-bit lane | Adler-32 |
| Carry-less multiply | `pmull`, `pmull2`, `eor3` | 64 × 64 → 128 | CRC-32 folding, GHASH |
| Algorithm steps | `aese`/`aesmc`, `sha256h`…, `sha512h`…, `crc32x` | whole rounds | AES, SHA-2, CRC-32 tails |

<!-- src: AGENTS.md Repository table (Bytes: bit and byte cursors, SIMD scanning, checksums; BytesCrypto: AEADs on ARM's AES/PMULL, hashes); Bytes/Sources/Bytes/ByteLookup.swift, ByteScan.swift, CRC32.swift, Adler32.swift, Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h (pmull for GHASH, aese, sha256h); Bytes/Benchmarks/RESULTS.md (Byte3, Byte5–Byte7 unpacking by tbl) -->

The cost of each, measured on one performance core of the M3 Ultra, is what decides which family a kernel is built from.
Throughput says how many a core can start per cycle, latency how long a dependent chain takes per instruction; both are
bars on their own scale.

<!-- viz: found-simd-throughput -->
| Instruction | Latency (cycles) | Throughput (per cycle) |
|---|---|---|
| `add`, `eor`, `eor3`, `bcax`, `shl`, `zip1`, `uzp1`, `ext`, `rev32` (16 B) | 2 | 4 |
| `umaxv.16b` | 3 | 4 |
| `tbl` with 1 or 2 table registers, `tbx` with 1 | 2 | 4 |
| `tbl` with 3 / 4 table registers | 4 / 4.9 | 1.9 / 1.3 |
| `tbx` with 2 / 3 / 4 table registers | 4 / 4 / 6.1 | 2.0 / 1.2 / 0.9 |
| `usra`, `mul.4s`, `umull`, `udot` | 3 | 4 |
| `pmull`, `pmull2` (64×64 → 128) | 3 | 4 |
| `fmla.4s` (floating-point multiply and add) | 3.7 | 4 |
| `aese` / `aesmc` | 2.7 / 2 | 4 / 4 |
| `aese`+`aesmc` pair (fused) | 2.7 per pair | 3.9 pairs |
| `sha256h`, `sha512h`, `sha1c` | 4, 2, 4 | 0.5, 0.5, 0.25 |
| `ummla` (I8MM), `bfdot` (BF16): not on an M1 | 6.1, 2.7 | 2.0, 1.0 |
| scalar `mul`, `crc32x` | 3, 3 | 2, 1 |
<!-- /viz -->
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/insn.tsv (each row's latency_cycles and per_cycle: latency from one dependent chain, throughput the best of 8, 16, and 24 chains); umaxv, tbx 3 regs, and sha1c: Tools/probes/results/M3-Ultra-2026-11-29/extra/cpu-probe-insn.tsv -->

The M1 Max's core has the same throughput in every row of the table that it can run, and nearly the same latencies: 8
cycles for the 4-register `tbx`, 6 for the one with 3, 4 for the 4-register `tbl` and for `fmla`, and 3 for `aese`.
Loads are slower than arithmetic: a 64-byte `ld4` (four registers, deinterleaved) starts 0.5 times per cycle on the M3
Ultra and an `ld1` of four registers 0.72 times, against 4 per cycle for the vector arithmetic.
<!-- src: Tools/probes/results/M3-Ultra-2026-11-29/extra/cpu-probe-insn.tsv (umaxv.16b 3.00 / 4.00; sri.16b 3.93; shrn.8b 4.00; addp.16b 4.02; cmhs.16b 4.03; sha256h 0.50; sha512h 0.50; sha1c 0.25; ld4 (64 B, no chain) 0.50 per cycle; ld1 x4 (64 B, no chain) 0.72) and insn.tsv (sha256h, sha512h 0.50); Tools/probes/results/M1-Max-2026-12-28/insn.tsv (tbl 4 regs 4.02 / 1.35, tbx 4 regs 7.96 / 0.99, aese 3.01 / 4.01, fmla 4.02 / 4.00, the rest as the M3 Ultra's); one run of each, so the load rows are indicative -->

Two lessons repeat in this table. A multi-register `tbl` or `tbx` costs a slot per register, so the table's size is part
of the kernel's cost. And an instruction with 3 cycles of latency and a throughput of 4 needs 12 independent chains to
reach that throughput: the same arithmetic that sizes CRC-32's twelve accumulators and AES's twelve blocks (and the
reason one chain, however short, is slow).

For further reading, Arm publishes the full instruction semantics in the [Arm Architecture Reference Manual for
A-profile](https://developer.arm.com/documentation/ddi0487/latest) and the [A64 instruction set
architecture](https://developer.arm.com/documentation/ddi0602/latest) (the per-instruction pages linked above), and the
intrinsics' names in the [Neon intrinsics
reference](https://developer.arm.com/architectures/instruction-sets/intrinsics/).
<!-- src: Arm Architecture Reference Manual for A-profile (ddi0487), Arm A64 Instruction Set Architecture (ddi0602), and the Arm Neon intrinsics reference: public documentation cited by URL -->

## 3. Reading ARM64 assembly

You do not need to write assembly to use it as a tool. Reading a loop's disassembly answers questions no benchmark can:
whether it vectorized, whether anything is called that should not be, whether bounds checks remain, whether the cursor
is in memory.

This section teaches the reading from the machine up. Every listing is real compiler output: the Base64 listings come
from release builds of Bytes, and the small ones from short functions compiled with `xcrun swiftc -O` (Xcode 27.3,
Swift 6.4.4). All are disassembled with `xcrun objdump -d --no-show-raw-insn --symbolize-operands`.
<!-- src: probes/found-asm/probe.swift, probe2.swift, probe3.swift (swiftc -O, Swift 6.4.4); AGENTS.md "macOS and Homebrew tools" (objdump flags) -->

### What assembly is

A processor executes **machine code**: a sequence of instruction words stored in memory. On ARM64 every instruction is
exactly 4 bytes, so the addresses in a listing step by 4 (`0x0`, `0x4`, `0x8`), and the **program counter** (`pc`), the
register that holds the address of the next instruction, normally advances by 4 after each one. **Assembly** is the text
form of the same instructions: one line per instruction, a short name (the **mnemonic**) followed by its operands. A
**disassembler** such as `objdump` turns machine code back into that text, which is how you read what the compiler
produced.
<!-- src: Arm Architecture Reference Manual for A-profile (A64 instruction set: fixed-width 32-bit instructions), https://developer.arm.com/documentation/ddi0602/latest/ ; address steps of 4 are visible in every listing in this section -->

The machine that these instructions act on is small:

- **Registers**: 31 general-purpose 64-bit registers (`x0`–`x30`) and 32 vector registers of 128 bits (`v0`–`v31`).
  Arithmetic happens only between registers.
- **Memory**: a large array of bytes, each with an address. Memory is touched only by **load** instructions (memory to
  register) and **store** instructions (register to memory). An ARM64 instruction never adds a number in memory
  directly, which is why this design is called a **load/store architecture**: to add two array elements, the code loads
  both, adds the registers, and stores the result.
- **Flags**: four bits (negative, zero, carry, overflow) that compare instructions set and conditional branches read.
- **The stack pointer** (`sp`) and the program counter, covered below.

```mermaid
flowchart LR
  M["memory: bytes with addresses"] -->|"ldr, ldrb, ldp: load"| R["registers: x0-x30, v0-v31"]
  R -->|"str, strb, stp: store"| M
  R -->|"operands"| U["arithmetic and vector units: add, sub, tbl, ..."]
  U -->|"result"| R
  U -->|"sets"| F["flags N, Z, C, V"]
  F -->|"read by b.eq, b.lt, ..."| P["pc: address of the next instruction"]
```

Every listing in this document carries comments after a `;`. The lines at the top name what the code is and what the
important registers hold, and each instruction has a comment saying what it does in that code. Where a listing uses
notation you have not met yet (a suffix like `.16b`, a `!`, a `lsl #5`, a label such as `<L0>`), a comment near the top
of that listing explains it once. <!-- web -->Hovering over an instruction (or tapping it on a touch screen) shows what it does in
general, with a link to Arm's reference page for it, so you can look up any mnemonic without leaving the page.<!-- /web -->

Operand order is **destination first, then sources**: `add x0, x1, x2` means `x0 = x1 + x2`. Stores are the exception,
because there the destination is memory: `str x0, [x1]` writes `x0` to the address in `x1`. An operand in square
brackets is an **address**, not a value: `[x0, #16]` means "the memory at `x0 + 16`" and the instruction decides
whether to read or write it. A number written `#0x10` is an **immediate**: a constant encoded in the instruction.

Three more bits of notation recur in the listings:

- A **label** is a name for an address, written `L0:` or, in `objdump`'s output, `<L0>:`. A branch such as `b.ne <L0>`
  jumps to it. A label is not an instruction: it only marks a place, and it is how a loop's backward branch finds the
  loop's first instruction.
- A **shifted operand** such as `add x8, x9, x8, lsl #5` shifts the last source (`x8` here, left by 5 bits, a multiply
  by 32) before the instruction uses it. The shift is part of the same instruction, so it costs nothing extra.
- A **negative offset** such as `[x9, #-0x20]` is the address `x9 - 32`. The instruction reads or writes there and
  leaves `x9` alone, unlike the post-increment and pre-index forms in [section
  3.2](#32-loads-stores-and-addressing-modes).

| Part of the line | Example `ldrb w9, [x0, x8]` | Meaning |
|---|---|---|
| mnemonic | `ldrb` | load one byte, zero-extended |
| destination | `w9` | the low 32 bits of register `x9` |
| address | `[x0, x8]` | the memory at `x0 + x8` |

The sections below name each family of instruction and give a worked example that you can follow by hand. The two
step-through figures (section 3.4 and section 3.5) execute real listings one instruction at a time, with the registers,
flags, memory, and stack drawn after each step.

```mermaid
flowchart LR
  A["3.1 registers and names"] --> B["3.2 loads and stores"]
  B --> C["3.3 arithmetic and bits"]
  C --> D["3.4 compare, branch, select"]
  D --> E["3.5 calls"]
  E --> F["3.6 finding the loop"]
  F --> G["3.7, 3.8 worked examples"]
```

### 3.1 Registers and names

- `x0`–`x30` are 64-bit integer registers; `w0` is the low 32 bits of `x0`. Writing a `w` register sets the upper 32
  bits of the `x` register to zero. `sp` is the stack pointer, `x29` the frame pointer, `x30` the link register (the
  return address). `xzr`/`wzr` read as zero and ignore writes, which gives the instruction set a free zero: `csel x8,
  xzr, x8, eq` uses it.
- `v0`–`v31` are 128-bit vector registers, with other names for their parts: `q0` is all 128 bits, `d0` the low 64, `s0`
  the low 32, `b0` the low 8.
- Calling convention: arguments arrive in `x0`–`x7` (and `v0`–`v7` for vectors), results leave in `x0` (or `v0`; Swift
  can return a value in up to four registers). Swift additionally puts `self` for methods, and the context for
  closures, in `x20`, and a thrown error in `x21`. [Section 3.5](#35-calls-and-what-they-cost) gives the whole
  convention.
- A suffix after the mnemonic gives the lane arrangement in `objdump`'s output: `add.16b` adds 16 byte lanes, `add.8h`
  8 halfwords, `add.4s` 4 32-bit words, `add.2d` 2 doublewords; `.8b`, `.4h`, `.2s` are the 64-bit half-width forms.
  (This is Apple's syntax; Arm's manuals write `add v0.16b, v1.16b, v2.16b`.) `rev32.16b` reverses the bytes within
  each 32-bit lane, a byte swap of four words at once. [Section 2](#2-simd-and-neon) explains lanes.
<!-- src: Bytes/OPTIMIZATION.md (old) §2 "Enough Arm64 assembly for this document" box (x/w/v/q, suffixes, rev32.16b); the x20 self/context convention is visible in the probe listings of Box.v.getter (x20 used as self); x21 is set on the throw paths of the check/checkAny probes (d.swift); the rest is the AArch64 procedure-call standard and Swift's calling convention (general background) -->

### 3.2 Loads, stores, and addressing modes

The address in a load or store is worked out inside the instruction, from registers and constants, so a separate `add`
is rarely needed to reach an array element or a field. Each form below is an **addressing mode**. Choose one in the
figure to see which bytes it touches and what it does to the base register.

<!-- viz: found-asm-addressing -->
| Form | `x0` = 0x1000, `x2` = 2: bytes loaded, offsets from 0x1000 | `x0` afterwards |
|---|---|---|
| `ldr x8, [x0]` | 0–7 | unchanged |
| `ldr x8, [x0, #16]` | 16–23 | unchanged |
| `ldr x8, [x0, x2]` | 2–9 (unaligned: fine) | unchanged |
| `ldr x8, [x0, x2, lsl #3]` | 16–23 (element 2 of 8-byte elements) | unchanged |
| `ldr x8, [x0], #8` | 0–7 | 0x1008 |
| `ldr x8, [x0, #8]!` | 8–15 | 0x1008 |
| `ldrb w8, [x0, x2]` | 2 (one byte) | unchanged |
| `ldp x6, x7, [x0, #8]` | 8–15 into `x6`, 16–23 into `x7` | unchanged |
<!-- /viz -->

| Form | Meaning |
|---|---|
| `ldr x8, [x0]` | load 8 bytes from the address in `x0` |
| `ldr x8, [x0, #16]` | load from `x0 + 16` (immediate offset) |
| `ldr x8, [x0, x2]` | load from `x0 + x2` (register offset) |
| `ldr x8, [x0, x2, lsl #3]` | load from `x0 + x2 * 8` (scaled index: array of 8-byte elements) |
| `ldr x8, [x0], #8` | load from `x0`, then `x0 += 8` (post-increment) |
| `stp x29, x30, [sp, #-16]!` | `sp -= 16` first, then store there (pre-increment, the `!`) |
| `ldur q0, [x0, #-0x70]` | load at an unscaled (here negative) immediate offset |
| `ldp x6, x7, [x0, #16]` | load a pair: two registers from consecutive addresses at once |
| `ldrb w0, [x1]`, `ldrh`, `ldr w0` | load 1, 2, 4 bytes (zero-extended) |
| `str`, `stp`, `strb` | the stores |
| `ldr q0, [x0]`, `ldp q0, q1, [x0]` | load one or two 16-byte vector registers |

<!-- src: addressing modes seen in the listings in this part (Base64 encode kernel, CRC fold, probes); Bytes/OPTIMIZATION.md (old) §2 ("[x17, #16] is the address x17 + 16"; `ldp w6, w7, [x16, #16]` loads two adjacent 4-byte fields) -->

The function `sumInts` (a sum over a pointer to `Int`) shows two of these at work in its scalar remainder loop:
`add x9, x0, x9, lsl #3` forms the start address with a scaled index, and `ldr x11, [x9], #0x8` loads an element and
moves the pointer on in one instruction. Its vectorized loop loads 64 bytes per pass with two pair loads of 16-byte
registers (`ldp q4, q5, [x8, #-0x20]` and `ldp q6, q7, [x8], #0x40`).
<!-- src: probes/found-asm/probe.swift `sumInts`, swiftc -O 6.4.4 (loop labels L2 and L4 in the disassembly) -->

Pair loads matter in Bytes: when a record's adjacent 4-byte fields are loaded, the compiler merges them into one
`ldp w6, w7, [x16, #16]` (two fields from address `x16 + 16`).
<!-- src: Bytes/OPTIMIZATION.md (old) §6 "Give the record a known size" -->

Constants too large for an instruction are reached through the **constant pool**: `adrp x10, <page>` puts the address of
a 4 KB page in `x10`, and a following `ldr q5, [x10, #offset]` (or an `add`) reaches the constant in that page. In an
object file these two instructions carry the relocations `ARM64_RELOC_PAGE21` and `ARM64_RELOC_PAGEOFF12`; you can read
them as "the address of this constant". The function `sumBytes` loads four 16-byte index vectors this way before its
vector loop.
<!-- src: probes/found-asm/probe.swift `sumBytes` (adrp + ldr q5, [x10] with PAGE21/PAGEOFF12 relocations, objdump -dr) -->

### 3.3 Arithmetic, bit manipulation, and byte swaps

- `add`, `sub`, `mul`, `lsl`/`lsr`/`asr` (shifts), `and`/`orr`/`eor` (bitwise) do what they say. `adds`/`subs` also set
  the condition flags (carry, overflow, zero, negative).
- `mov x8, #0x0` puts a constant in a register. (The assembler picks the encoding; a large constant such as
  `mov x0, #0x100000000` takes one instruction when its bits form a pattern the instruction can encode.)
- `ubfx w0, w0, #7, #1`: **unsigned bit-field extract**, which takes 1 bit starting at bit 7 of `w0`. Shift-and-mask in
  one instruction (`(x >> 7) & 1` compiles to exactly this).
- `bfi w0, w1, #12, #20`: **bit-field insert**, which puts the low 20 bits of `w1` into `w0` starting at bit 12. This is
  how `(x & 0xFFF) | (y << 12)` compiles, to one instruction.
- `rev w0, w8`: reverse the bytes of a 32-bit value (big-endian ↔ little-endian), one instruction.
- `usra`, `ushr`, `shl`: vector shifts (`usra` shifts right and accumulates).
<!-- src: scratchpad probes lowBits (bfi w0, w1, #12, #20), readBE32 (rev w0, w8), anyZero (ubfx w0, w0, #7, #1); bit-field semantics are the ISA's; re-run 2026-11-27 as probes/found-asm/probe.swift (lowBits: `bfi w0, w1, #12, #20`; anyZero: `ubfx w0, w0, #7, #1`) -->

Because the CPU is little-endian, reading a big-endian field is "load, then `rev`". Converting byte order therefore
costs one instruction.
<!-- src: Bytes/OPTIMIZATION.md (old) §13 glossary "Byte order (endianness)" ("Converting is a byte swap (rev on Arm), one instruction") -->

### 3.4 Compare, branch, and select

A conditional branch has two parts: an instruction that sets the **flags**, then a branch that reads them. The four
flags are **N** (the result was negative), **Z** (it was zero), **C** (carry: for a subtraction, no borrow, so the first
operand was at least the second as unsigned numbers), and **V** (signed overflow). `cmp a, b` computes `a - b`, throws
the difference away, and keeps the flags. The branch's condition code then asks a question about them:

| Condition | Flags tested | After `cmp a, b` it is taken when |
|---|---|---|
| `eq` / `ne` | Z = 1 / Z = 0 | a = b / a ≠ b |
| `lt` / `ge` | N ≠ V / N = V | a < b / a ≥ b, as signed numbers |
| `gt` / `le` | Z = 0 and N = V / Z = 1 or N ≠ V | a > b / a ≤ b, signed |
| `lo` / `hs` | C = 0 / C = 1 | a < b / a ≥ b, as unsigned numbers (`lo` is "lower", `hs` "higher or same") |
| `vs` / `vc` | V = 1 / V = 0 | the last `adds`/`subs` overflowed (signed) / did not |
| `mi` / `pl` | N = 1 / N = 0 | the last result was negative / not |

<!-- src: AArch64 condition codes (Arm Architecture Reference Manual for A-profile, "Condition code" table), https://developer.arm.com/documentation/ddi0602/latest/ ; b.vs, b.lt, b.ne, b.hs, b.lo used in the listings of this section -->

- `cmp x8, #4` compares (it is `subs` with the result thrown away, setting flags). `tst` is the bitwise version.
- `b.ne L`, `b.lt`, `b.hs` (unsigned higher-or-same), `b.lo` (unsigned lower), `b.vs` (overflow set), `b.eq`:
  conditional branches on the flags. `b L` is unconditional. `bl L` is a call (branch with link, writing the return
  address to `x30`).
- `cbz x0, L`/`cbnz`: branch if a register is zero or non-zero, with no separate compare. `tbnz x0, #63, L`: branch if
  bit 63 is set (a sign test).
- `csel x0, x0, x1, ne`: **conditional select**, `x0 = flags say ne ? x0 : x1`, with no branch. `cset w0, eq` sets a
  register to 1 or 0 from the flags. `ccmp` is a conditional compare that chains tests without a branch.
- `brk #0x1`: a trap. Swift's checks that fail (an array index out of range, an arithmetic overflow, a `precondition`)
  land on a `brk`. **A `brk` at the end of a function, reached by a conditional branch above it, is a bounds or
  overflow check.**
<!-- src: scratchpad probes (spanAt, overflow, wrap, sel, readBE32); the brk-as-trap reading is evident in the listings of Base64.encodeBlocks (L2: brk) and overflow(_:_:) -->

A conditional select replaces a branch when both outcomes are cheap to compute. The expression `a > b ? a : b` compiles
to two instructions and no branch (the processor never has to predict anything; [section
1.5](#15-branches-prediction-and-mispredicts) explains what a misprediction costs):

```asm
; example: func pick(_ a: Int, _ b: Int) -> Int { a > b ? a : b }     x0 = a, x1 = b, result in x0
; Notation: csel's last operand ("gt") is a condition code: it reads the flags that the cmp just above it set.
  cmp   x1, x0                          ; compare b with a: set the flags from b - a
  csel  x0, x1, x0, gt                  ; x0 = (b > a) ? b : a, the larger of the two (greater than, signed)
  ret                                   ; return to the caller: the result is in x0
```

<!-- src: probes/found-asm/probe.swift `pick` (swiftc -O 6.4.4): `cmp x1, x0; csel x0, x1, x0, gt; ret` -->

Two small functions show the difference between checking and not checking:

```asm
; example: func overflow(_ a: Int, _ b: Int) -> Int { a + b }        ; plain +: traps on overflow
; x0 = a, x1 = b, result in x0. <L0> is a label (a name for an address); b.vs reads the flags that adds set.
  adds  x0, x0, x1                      ; x0 = a + b, and the "s" sets the flags (including overflow)
  b.vs  <L0>                            ; branch if the overflow flag is set...
  ret                                   ; no overflow: return the sum
<L0>:
  brk   #0x1                            ; ...to a trap: the program stops here

; example: func wrap(_ a: Int, _ b: Int) -> Int { a &+ b }           ; &+: wraps, never traps
  add   x0, x1, x0                      ; x0 = a + b: one instruction, no flags, no check
  ret                                   ; return the sum in x0
```

<!-- src: scratchpad probe d.swift `overflow` and `wrap`; re-compiled 2026-11-27 as probes/found-asm/probe.swift (identical output) -->

#### A first loop, one instruction at a time

A **loop** is a branch back to an earlier instruction while a condition holds. Here is a small function that counts the
bytes before the first zero (a bounded `strlen`), and the machine code Swift 6.4.4 produced for it:

```swift
func lengthBeforeZero(_ p: UnsafePointer<UInt8>, _ n: Int) -> Int {
    var i = 0
    while i < n {
        if p[i] == 0 { return i }
        i &+= 1
    }
    return n
}
```

```asm
; x0 = p, x1 = n          result: x0          x8 = i, w9 = the byte just loaded (the low half of x9)
; <L0>, <L1>, <L2> are labels: names for addresses that branches jump to. b.lt and b.ne read the flags set by the
; cmp just above them; cbz tests a register directly and needs no flags.
  cmp   x1, #0x1                        ; compare n with 1 (n - 1): set the flags
  b.lt  <L1>                            ; n < 1: nothing to look at, return n
  mov   x8, #0x0                        ; i = 0
<L0>:                                   ; ---- the loop: 5 instructions a byte ----
  ldrb  w9, [x0, x8]                    ; w9 = p[i]: one byte, loaded from the address x0 + x8
  cbz   w9, <L2>                        ; if that byte is zero, leave the loop (branch if compare to zero)
  add   x8, x8, #0x1                    ; i += 1
  cmp   x1, x8                          ; compare n with i (n - i): set the flags
  b.ne  <L0>                            ; i != n: another pass
<L1>:
  mov   x0, x1                          ; no zero found: the result is n
  ret                                   ; return to the caller, with the result in x0
<L2>:
  mov   x0, x8                          ; the result is i
  ret                                   ; return to the caller
```

<!-- src: probes/found-asm/probe2.swift `lengthBeforeZero`, swiftc -O 6.4.4, objdump -d --symbolize-operands; Tools/loops on probe2.o: "loop 1 0xc–0x1c 5 instructions scalar" -->

Three things in the listing are worth noticing. The check `i < n` before the loop is the `cmp`/`b.lt` pair at the top;
the loop itself tests `i != n` at the bottom, so each pass ends in one branch back. The load is a **register-offset**
`ldrb`, which adds `x0` and `x8` inside the load. And LLVM did not vectorize this loop: its vectorizer's remark reads
"Cannot vectorize potentially faulting early exit loop", because reading 16 bytes ahead could touch memory past the end
of the buffer before the zero was found. Code that wants a vector scan here has to prove for itself that the wider loads
stay in bounds, which is what [`ByteLanes` and
`ByteMatches`](OPTIMIZATION.md#7-scanning-and-shuffles-bytelanes-bytematches-groupshuffle-cbytesneon) are built for.
<!-- src: Tools/remarks probes/found-asm/probe2.swift --function lengthBeforeZero: "1 Analysis loop-vectorize lengthBeforeZero(_:_:) probe2.swift:9 PotentiallyFaultingEarlyExitLoop loop not vectorized: Cannot vectorize potentially faulting early exit loop" -->

The figure runs it by hand on the bytes `H`, `i`, `0` with `n = 8`: 17 instructions, and the loop body runs twice and a
half.

<!-- viz: found-asm-step-loop -->
Each row is one executed instruction, and the columns are the state after it (the pointer `x0` stays 0x1000, `x1` stays
8).

| Step | Instruction | What it did | `x8` (i) | `w9` | Flags N Z C V |
|---|---|---|---|---|---|
| 0 | the call | `x0` = p, `x1` = 8 | not set | not set | not set |
| 1 | `cmp x1, #0x1` | 8 − 1 = 7, flags only | not set | not set | 0 0 1 0 |
| 2 | `b.lt <L1>` | N = V, not taken | not set | not set | 0 0 1 0 |
| 3 | `mov x8, #0x0` | i = 0 | 0 | not set | 0 0 1 0 |
| 4 | `ldrb w9, [x0, x8]` | loads the byte at 0x1000, `H` | 0 | 0x48 | 0 0 1 0 |
| 5 | `cbz w9, <L2>` | 0x48 is not zero, not taken | 0 | 0x48 | 0 0 1 0 |
| 6 | `add x8, x8, #0x1` | i = 1 | 1 | 0x48 | 0 0 1 0 |
| 7 | `cmp x1, x8` | 8 − 1 = 7 | 1 | 0x48 | 0 0 1 0 |
| 8 | `b.ne <L0>` | Z = 0, taken | 1 | 0x48 | 0 0 1 0 |
| 9 | `ldrb w9, [x0, x8]` | loads the byte at 0x1001, `i` | 1 | 0x69 | 0 0 1 0 |
| 10 | `cbz w9, <L2>` | not taken | 1 | 0x69 | 0 0 1 0 |
| 11 | `add x8, x8, #0x1` | i = 2 | 2 | 0x69 | 0 0 1 0 |
| 12 | `cmp x1, x8` | 8 − 2 = 6 | 2 | 0x69 | 0 0 1 0 |
| 13 | `b.ne <L0>` | Z = 0, taken | 2 | 0x69 | 0 0 1 0 |
| 14 | `ldrb w9, [x0, x8]` | loads the byte at 0x1002, zero | 2 | 0x00 | 0 0 1 0 |
| 15 | `cbz w9, <L2>` | zero: taken | 2 | 0x00 | 0 0 1 0 |
| 16 | `mov x0, x8` | the result is 2 | 2 | 0x00 | 0 0 1 0 |
| 17 | `ret` | return to the caller; `x0` = 2 | 2 | 0x00 | 0 0 1 0 |
<!-- /viz -->

#### Why the flags matter to the processor

Flags make one instruction depend on another through a register nobody names. In the loop above, `b.ne` depends on the
`cmp` before it, and that `cmp` depends on the `add` before it, so each pass is a short dependency chain. The processor
does not wait for the branch's flags before fetching on: it predicts the branch and runs ahead ([section
1.5](#15-branches-prediction-and-mispredicts)), and checks the prediction when the flags arrive. That is why a loop
branch that goes the same way every time costs almost nothing, and why a branch that depends on data costs a flush when
the prediction is wrong.

### 3.5 Calls and what they cost

`bl` calls a function. In an object file (before linking), `objdump` shows `bl` with a placeholder target. **`objdump
-dr` prints the relocation, which names the callee** (`ARM64_RELOC_BRANCH26 _swift_retain`); a relocation is the object
file's note telling the linker what to fill in at that place. In a linked binary, calls to other libraries go through
stubs (small jump functions), and `otool -tV` resolves them. A call has costs beyond its body: the caller must save any
values it keeps in registers the callee may overwrite (the caller-saved ones), and the optimizer cannot see through the
call.
<!-- src: AGENTS.md "Tools/calls" description (relocations from objdump -dr in objects; otool -tV in linked binaries, which names stubs; plain objdump mislabels stub calls); AGENTS.md "macOS tools" table -->

#### The mechanism: the link register and the stack

A call needs a way back. `bl target` does two things: it writes the address of the next instruction into `x30`, the
**link register**, and it jumps to `target`. `ret` jumps to the address in `x30`. A function that calls nothing (a
**leaf**) never touches `x30`, needs no memory, and is just its body followed by `ret`: `readBE32` in section 3.7 is
one.

A function that makes calls must keep its own return address somewhere, because each `bl` overwrites `x30`. It keeps it
on the **stack**: a region of memory that grows toward lower addresses, addressed through `sp`. The function's
**prologue** makes room by subtracting from `sp` (the stack pointer stays 16-byte aligned) and saves what it must
preserve; the **epilogue** restores them, adds the space back, and executes `ret`. The saved return address and the
caller's frame pointer sit side by side (`stp x29, x30, [sp, #0x30]`), forming a chain of frames that debuggers walk.

Registers are split into two groups by a convention that every function on the platform obeys (the AArch64 procedure
call standard, with Apple's additions):

| Registers | Role | Survives a call? |
|---|---|---|
| `x0`–`x7` | arguments and results | no (**caller-saved**) |
| `x8`–`x15` | temporaries (`x8` also holds an address for large results) | no |
| `x16`, `x17` | scratch for the linker's stubs | no |
| `x18` | reserved by Apple platforms; compilers never use it | n/a |
| `x19`–`x28` | values the function keeps | yes (**callee-saved**: a function that uses one saves and restores it) |
| `x29` | frame pointer | yes |
| `x30` | link register, written by `bl` | no (the callee saves it if it calls) |
| `v0`–`v7`, `v16`–`v31` | vector arguments and temporaries | no |
| `v8`–`v15` | the low 64 bits (`d8`–`d15`) are kept | yes, the low halves only |
| `x20`, `x21`, `x22` (Swift) | `self` or closure context, thrown error, async context | callee-saved: saved by functions that use them |

<!-- src: AArch64 procedure call standard, https://github.com/ARM-software/abi-aa/blob/main/aapcs64/aapcs64.rst ; Apple's deviations (x18 reserved, x29 frame pointer), https://developer.apple.com/documentation/xcode/writing-arm64-code-for-apple-platforms ; Swift's x20 (self/context), x21 (error), x22 (async context) registers are visible in probes/found-asm probe2.swift and probe3.swift listings (x20 as self in Counter.count.getter; x21 in firstByte/useFirstByte) -->

The consequence: a value the caller needs after a call must live in a callee-saved register or on the stack, and the
caller has to copy it there first. An example shows all of it. `bumpTwice(c)` calls `bump(c)` twice, then reads
`c.count` (`bump` is marked `@inline(never)` so the calls stay visible):

```asm
; x0 = c (the Counter)             function: bumpTwice
; Notation: [sp, #0x20] is the stack address sp + 32 (an offset; sp itself does not change). <bump> and
; <swift_beginAccess> are call targets named by the disassembler; bl writes the return address into x30.
  sub   sp, sp, #0x40                   ; prologue: make a 64-byte frame (the stack grows toward lower addresses)
  stp   x20, x19, [sp, #0x20]           ; save the caller's x20 and x19 (callee-saved registers this function uses)
  stp   x29, x30, [sp, #0x30]           ; save the caller's frame pointer and the return address
  add   x29, sp, #0x30                  ; frame pointer -> the saved pair
  mov   x19, x0                         ; keep c in x19: x0 will not survive a call
  bl    <bump>                          ; call 1 (x30 = the next instruction's address)
  mov   x0, x19                         ; the argument again
  bl    <bump>                          ; call 2
  add   x0, x19, #0x10                  ; address of c.count (16 bytes into the object): the first argument
  add   x1, sp, #0x8                    ; a scratch slot on the stack for the access record: the second argument
  mov   x2, #0x0                        ; third argument: 0
  mov   x3, #0x0                        ; fourth argument: 0
  bl    <swift_beginAccess>             ; the dynamic exclusivity check for a class property
  ldr   x0, [x19, #0x10]                ; the result: c.count, loaded from the address x19 + 16
  ldp   x29, x30, [sp, #0x30]           ; epilogue: restore the frame pointer and the return address
  ldp   x20, x19, [sp, #0x20]           ; restore the callee-saved registers
  add   sp, sp, #0x40                   ; pop the frame
  ret                                   ; jump to x30: back in the caller
```

<!-- src: probes/found-asm/probe2.swift `bumpTwice` and `bump`, swiftc -O 6.4.4 (callees named by objdump -dr relocations: _$s6probe24bumpyyAA7CounterCF twice, _swift_beginAccess) -->

The call to `swift_beginAccess` is a Swift-specific cost: reading or writing a property of a class instance is checked
for overlapping access at run time (**dynamic exclusivity enforcement**), and the check is a call unless the optimizer can prove it unnecessary. <!-- web -->Step through the listing to see the frame, the link register, and the saved registers change.<!-- /web --><!-- book: The figure lists how the frame, the link register, and the saved registers change. -->

<!-- viz: found-asm-call-frame -->
The frame after the prologue, with `S` the caller's stack pointer and `R` the return address into the caller:

| Stack slot | Holds after the prologue |
|---|---|
| `S−0x08` (`sp+0x38`) | `R`, the return address (saved from `x30`) |
| `S−0x10` (`sp+0x30`) | `F`, the caller's frame pointer (`x29` now points here) |
| `S−0x18` (`sp+0x28`) | the caller's `x19` |
| `S−0x20` (`sp+0x20`) | the caller's `x20` |
| `S−0x40` to `S−0x28` | free (the access record's scratch slot is at `sp+0x8`) |

Registers: `x19` = c from the `mov` on; `x30` is overwritten by every `bl` and restored from the frame by the second
`ldp`; `sp` returns to `S` before `ret`.
<!-- /viz -->

The same convention carries Swift's errors. In `useFirstByte`, which calls a function that can throw, the caller
clears `x21` before the call and tests it after; the callee puts the error object in `x21` on the throw path:

```asm
; caller: do { return try firstByte(p, n) } catch { return 0 }
; (x21 is Swift's error register; <firstByte> and <swift_allocError> are call targets; <L2> is a label)
  mov   x21, #0x0                       ; no error yet
  bl    <firstByte>                     ; call firstByte (its arguments were set up before the listing)
  cbz   x21, <L2>                       ; x21 still zero: it returned normally, so jump to the code that uses the result
  ...                                   ; (code omitted: the catch path)
; callee, throw path:
  bl    <swift_allocError>              ; box the error (a heap allocation)
  ...                                   ; (code omitted: fill in the error, call swift_willThrow)
  mov   x21, x20                        ; the error object leaves in x21 (x20 held it)
  ret                                   ; return to the caller, which will see x21 non-zero
```

<!-- src: probes/found-asm/probe3.swift `firstByte` and `useFirstByte`, swiftc -O 6.4.4: caller `mov x21, #0x0; bl firstByte; cbz x21, …`; callee `bl swift_allocError … bl swift_willThrow; mov x21, x20; … ret` -->

For Swift performance work, the callees worth spotting are the runtime's: `swift_retain`/`swift_release` (reference
counting), `swift_allocObject` (a heap allocation), `swift_beginAccess` (dynamic exclusivity checking), `swift_once`
(lazy global initialization), `swift_allocError` (boxing an error), and `swift_task_switch` (an executor check: whether
an async function is already running where it must run; [Part III](OPTIMIZATION.md#part-iii-concurrency), ["Executor
checks and real hops: `swift_task_switch`"](OPTIMIZATION.md#12-executor-checks-and-real-hops-swift_task_switch)).
[Section 4](#4-how-swift-becomes-machine-code) shows examples that call several of them.
<!-- src: AGENTS.md "Workflow" step 4 and "Lessons" (retain/release, outlined destroy, swift_task_switch); scratchpad probe d.swift relocations -->

### 3.6 How to find the loop

A loop is a set of blocks with a back edge to a header that dominates it. A backward branch alone isn't one: an error
path joined from several places, a cold block laid out after the return, and a tail call all branch backward. With
`--symbolize-operands`, `objdump` turns branch targets into `<L0>`, `<L1>` labels, which makes the shape readable by
eye: find a branch whose target label appears earlier, then check that the only way into the blocks between them is
through that label.
<!-- src: AGENTS.md "Tools/loops FILE|--target PKG TARGET PATTERN" description ("a branch back to an earlier <Ln> label in objdump --symbolize-operands output") -->

Some terms help. A **basic block** is a run of instructions with one way in (at the top) and one way out
(at the bottom, a branch or a return). The **control-flow graph** (CFG) draws blocks as nodes and branches as edges.
A **back edge** is a branch to a block that has already run; the block it returns to is the loop's **header**, and the
header **dominates** the loop when every path from the function's entry to the loop passes through it. In `objdump`
output, a back edge is a branch whose target label is earlier in the listing: `b.ne <L0>` above.

A compiler often turns one source loop into several machine loops. `sumBytes` adds `n` bytes with a plain Swift loop:

```swift
func sumBytes(_ p: UnsafePointer<UInt8>, _ n: Int) -> Int {
    var total = 0
    var i = 0
    while i < n {
        total &+= Int(p[i])
        i &+= 1
    }
    return total
}
```

LLVM's loop vectorizer reports `vectorized loop (vectorization width: 16, interleaved count: 2)` (the one-liners below
show how to ask), and the disassembly has three loops:

| Loop | Addresses | Instructions | Contents |
|---|---|---|---|
| 1 | `0xac`–`0x118` | 28, vector | 8 `tbl.16b`, 8 `uaddw.2d`, 8 `uaddw2.2d`, `add`, `ldp`, `subs`, `b.ne` |
| 2 | `0x19c`–`0x1bc` | 9, vector | 2 `tbl.16b`, 2 `uaddw.2d`, 2 `uaddw2.2d`, `ldr`, `adds`, `b.ne` |
| 3 | `0x1e4`–`0x1f0` | 4, scalar | `ldrb`, `add`, `subs`, `b.ne` |

<!-- src: probes/found-asm/probe.swift `sumBytes`; Tools/remarks probe.swift --function sumBytes ("Vectorized: vectorized loop (vectorization width: 16, interleaved count: 2)") and Tools/loops probe.o sumBytes (the three loops above), run 2026-11-27, Swift 6.4.4 -->

The first loop handles 32 bytes a pass (width 16, two copies interleaved); the second handles 8 bytes for what is left
after the 32-byte passes; the third is the original scalar loop for the last bytes. The vector loops widen each byte to
a 64-bit lane with `tbl` (the index vectors in the constant pool are `04 ff ff ff 05 ff ff ff …`: pick byte 4, then
three out-of-range indices, which `tbl` turns into zero bytes, so each byte lands zero-extended in a 32-bit slot) and
add with `uaddw`/`uaddw2` (add widened low and high halves); [section 2.4](#24-table-lookup-tbl-and-tbx) explains `tbl`.
The cost of that layout shows in the figure: for a large `n` the 28-instruction loop costs under one instruction a byte,
and for an `n` of 3 the function spends most of its instructions in setup and in the 4-instruction scalar loop.
<!-- src: probes/found-asm/probe.swift `sumBytes`, literal pool dump (objdump -s --section=__literal16: 04ffffff 05ffffff 06ffffff 07ffffff, …) and loop sizes from Tools/loops -->

<!-- viz: found-asm-cfg -->
The control-flow graph of `sumBytes`, with block sizes counted from the listing:

```mermaid
flowchart TD
  A["n < 1 ? (2)"] -->|"yes"| Z["return 0"]
  A -->|"no"| B["save d8-d11; n < 8 ? (4)"]
  B -->|"n < 8"| S["scalar setup (2)"]
  B -->|"n >= 8"| C["n < 32 ? (4)"]
  C -->|"n < 32"| P["8-byte setup (11)"]
  C -->|"n >= 32"| V["32-byte setup (25)"]
  V --> LV(("loop: 32 bytes a pass, 28 instructions"))
  LV --> R1["add up the lanes; done? (19)"]
  R1 -->|"done"| E["restore d8-d11; return (4)"]
  R1 -->|"8 or more left"| P
  R1 -->|"fewer than 8 left"| S
  P --> LP(("loop: 8 bytes a pass, 9 instructions"))
  LP --> R2["add up the lanes; done? (7)"]
  R2 -->|"done"| E
  R2 -->|"bytes left"| S
  S --> LS(("loop: 1 byte a pass, 4 instructions"))
  LS --> E
```

| n | Path | Instructions executed |
|---|---|---|
| 0 | return 0 | 4 |
| 3 | scalar setup, 3 passes of the 1-byte loop | 27 |
| 20 | 8-byte loop 2 passes, then 4 scalar passes | 71 |
| 100 | 32-byte loop 3 passes, then 4 scalar passes | 162 |
| 1000 | 32-byte loop 31 passes, 8-byte loop 1 pass | 955 |
<!-- /viz -->

The counts in the table follow the branches through the blocks, whose sizes come from the instruction addresses. They
are counts of instructions executed, not measurements of time.
<!-- src: probes/found-asm/probe.swift `sumBytes` listing, block sizes from instruction addresses (A 2, B 4, small-n path 3, C 4, 32-byte setup 25, loop 28, lane sums 19+2, 8-byte setup 11, loop 9, lane sums 7, scalar setup 2, loop 4, epilogue 4); path model in viz/found-asm.js (found-asm-cfg) -->

The one-liners:

```sh
objdump -d --no-show-raw-insn --symbolize-operands --disassemble-symbols=MANGLED FILE.o   # one function, loop labels
objdump -dr FILE.o                                                                          # with relocations: callee names
nm --defined-only FILE.o | xcrun swift-demangle --simplified                                # find a mangled symbol
xcrun swiftc -O -S FILE.swift -o - | xcrun swift-demangle                                   # assembly, straight from source
xcrun swiftc -O -c FILE.swift -save-optimization-record -save-optimization-record-passes loop-vectorize   # why or why not
```

<!-- src: AGENTS.md "macOS tools" table (objdump flags, nm --defined-only, swift-demangle --simplified) -->

### 3.7 A worked example: a cursor read

Bytes' `BytesReader` checks that enough bytes remain, loads, and byte-swaps. The cursor's check is
`span.byteCount &- offset >= n`, with wrapping arithmetic because the cursor knows it cannot overflow.
<!-- src: Bytes/OPTIMIZATION.md (old) §6 "Tell the optimizer the invariant" -->
A function with the same shape (check, then an unaligned big-endian 32-bit load, returning `nil` when short):

```swift
func readBE32(_ p: UnsafeRawBufferPointer, _ offset: Int) -> UInt32? {
    guard offset >= 0, p.count - offset >= 4 else { return nil }
    return UInt32(bigEndian: p.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
}
```

```asm
; x0 = base pointer, x1 = end pointer, x2 = offset     result: x0 = value, or 0x1_0000_0000 for nil
; Notation: <L0> and <L1> are labels (names for addresses; <L1> is a trap the compiler adds after this listing).
; b.lt reads the flags set by the cmp just above it; csel's last operand ("eq") is a condition on the same flags.
; w8 is the low 32 bits of x8: loading into w8 gives a 4-byte value, and xzr always reads as zero.
  tbnz  x2, #0x3f, <L0>                 ; test bit 63 of the offset: if it is set, offset < 0 -> return nil
  sub   x8, x1, x0                      ; x8 = count = end - base
  cmp   x0, #0x0                        ; is the base pointer null (an empty buffer)?
  csel  x8, xzr, x8, eq                 ; if so (flags say equal), count = 0, else keep it: no branch
  sub   x8, x8, x2                      ; x8 = count - offset
  cmp   x8, #0x4                        ; at least 4 bytes left?
  b.lt  <L0>                            ; fewer than 4 (signed less than): return nil
  cbz   x0, <L1>                        ; (a null base here would be a trap: unreachable in practice)
  ldr   w8, [x0, x2]                    ; the load: 4 bytes from base + offset (unaligned is fine on ARM64)
  rev   w0, w8                          ; byte-swap: big-endian to native, into w0 (the result)
  ret                                   ; return the value
<L0>:
  mov   x0, #0x100000000                ; the Optional's "nil": a 32-bit payload plus a "no value" flag in bit 32
  ret                                   ; return nil
```

<!-- src: scratchpad probe a.swift `readBE32`, swiftc -O 6.4.4; re-compiled 2026-11-27 as probes/found-asm/probe.swift: identical instructions (the probe adds a trailing `<L1>: brk #0x1` for the null-base trap) -->

Read it as: seven instructions of check (`tbnz`, `sub`, `cmp`, `csel`, `sub`, `cmp`, `b.lt`) and a null test (`cbz`),
one load, one byte swap. Everything in [Part I](OPTIMIZATION.md#part-i-the-bytes-toolkit-bottom-up) and [Part
II](OPTIMIZATION.md#part-ii-techniques-by-problem) about cursors is about making sure this is all that is left. When
many reads share a check (a fixed-size record), the checks fold into one, which is why a record read as its own cursor
beats field-by-field reading: 143 K against 263 K instructions for 2,000 zip directory entries.
<!-- src: BinaryParsingComparison/COMPARISON.md "Same work, only the library differs" (bpc-1206-final, M3 Ultra) -->

This function is a leaf: no `bl`, no stack frame, no `sp` at all, which is why the whole read is eleven instructions and
the function's only memory access is the load itself.

### 3.8 A worked example: the Base64 encoding kernel

Here is the Base64 encoder's 48-byte block loop, on ARM64, in full, from the release build of `BytesBase64`. It reads 48
input bytes (16 three-byte groups) and writes 64 characters. Registers `v0`–`v3` hold the 64-character alphabet,
`v4`–`v6` hold three constant index vectors, and `v7` holds `0x3f`.

```asm
; Base64.encodeBlocks(_ input: Span<InlineArray<48, UInt8>>, into: inout MutableSpan<InlineArray<64, UInt8>>, table: ...)
; x0 = input pointer, x1 = block count, x2 = pointer to the output span (its pointer, then its count)
; Notation: ".16b" is sixteen 1-byte lanes, ".8h" eight 16-bit lanes, ".4h" four; { v16, v17, v18 } is a list of
; registers one instruction reads or writes together. [x8, #-0x20] is the address x8 - 32 (x8 unchanged), while
; [x8], #0x30 is post-increment (use x8, then add 48 to it). <L0>, <L1>, <L2> are labels. b.ne reads the flags set
; by the cmp or subs above it. q16 is v16 as one 128-bit value.
  ldr   x8, [x2, #0x8]                  ; x8 = output block count (the second word of the span, at x2 + 8)
  cmp   x8, x1                          ; equals the input's block count?
  b.ne  <L2>                            ; no: trap (brk). THE bounds check: once, before the loop
  cbz   x1, <L1>                        ; zero blocks: nothing to do
  ldr   x9, [x2]                        ; x9 = output pointer
  ...                                   ; (pointer setup and loading the index constants v4–v6 and the 0x3f mask v7)
<L0>:                                   ; ---- the loop: 32 instructions per 48 bytes ----
  ldp   q16, q17, [x8, #-0x20]          ; load input bytes 0..31 (x8 runs 32 bytes ahead of the block start)
  ldr   q18, [x8], #0x30                ; load input bytes 32..47; then x8 += 48 (next block)
  tbl.16b v19, { v16, v17, v18 }, v4    ; v19 = the FIRST byte of each of 16 groups (a 48-byte, 3-register lookup)
  tbl.16b v20, { v16, v17, v18 }, v5    ; v20 = the SECOND byte of each group
  tbl.16b v16, { v16, v17, v18 }, v6    ; v16 = the THIRD byte of each group
  ushr.16b v17, v19, #0x2               ; 6-bit value 0 = first >> 2
  tbl.16b v17, { v0, v1, v2, v3 }, v17  ; map it to its character: a lookup in the 64-byte alphabet
  shl.16b v18, v19, #0x4                ; value 1 = (first << 4) ...
  usra.16b v18, v20, #0x4               ; ... + (second >> 4), shift-right-and-accumulate in one instruction
  and.16b v18, v18, v7                  ; keep 6 bits (& 0x3f)
  tbl.16b v18, { v0, v1, v2, v3 }, v18  ; character 1
  shl.16b v19, v20, #0x2                ; value 2 = (second << 2) ...
  usra.16b v19, v16, #0x6               ; ... + (third >> 6)
  and.16b v19, v19, v7                  ; keep 6 bits
  tbl.16b v19, { v0, v1, v2, v3 }, v19  ; character 2
  and.16b v16, v16, v7                  ; value 3 = third & 0x3f
  tbl.16b v16, { v0, v1, v2, v3 }, v16  ; character 3
  zip1.16b v20, v17, v18                ; interleave char0 and char1: c0[0] c1[0] c0[1] c1[1] ...  (low halves)
  zip2.16b v17, v17, v18                ; the same for the high halves
  zip1.16b v21, v19, v16                ; interleave char2 and char3 (low halves)
  zip2.16b v18, v19, v16                ; (high halves)
  sub   x10, x9, #0x20                  ; x10 = output start of this block (x9 runs 32 ahead)
  st2.4h { v20, v21 }, [x10]            ; store 16-bit pairs (c0c1, c2c3) interleaved: groups 0-3 as 16 bytes
  zip2.8h v16, v20, v21                 ; the same interleave for groups 4-7 ...
  stur  q16, [x9, #-0x10]               ; ... stored as one 16-byte vector at x9 - 16 (stur: an unscaled offset)
  add   x10, x9, #0x40                  ; next block's output pointer (+64)
  st2.4h { v17, v18 }, [x9], #16        ; groups 8-11 interleaved, stored at x9; then x9 += 16
  zip2.8h v16, v17, v18                 ; groups 12-15
  str   q16, [x9]                       ; stored at x9
  mov   x9, x10                         ; advance the output
  subs  x1, x1, #0x1                    ; one fewer block, and set the flags
  b.ne  <L0>                            ; if blocks remain (result not zero), loop
<L1>:
  ret                                   ; done: return to the caller
<L2>:
  brk   #0x1                            ; the trap for the count mismatch
```

<!-- src: objdump of BytesBase64.o, checked identical against the 2026-12-22 release build, symbol Base64.encodeBlocks(_:into:table:) at 0x984–0xa40, re-run by the fact-checker: identical; loop is 32 instructions per 48-byte block per Bytes/Benchmarks/RESULTS-base64.md line 411 ("ARM64 blocks (tbl, zip): 32 instructions per 48 bytes") -->

How to read a kernel like this one: first find the loop (`<L0>` to the `b.ne <L0>` at the bottom), then sort its
instructions by what they touch. Here the loads are at the top (three 16-byte registers, 48 bytes), the stores are at
the bottom, and between them every instruction is a vector instruction on `.16b` lanes, so each does the same operation
on 16 bytes at once. There are no scalar instructions in the loop except the pointer bumps and the counter. That is what
"vectorized" looks like; [section 2](#2-simd-and-neon) explains each instruction family (`tbl` in 2.4, `zip` in 2.5).

What to take from it:

- **There is one bounds check, before the loop** (`cmp x8, x1; b.ne … brk`). The loop body has none, because each span
  element is a whole 48- or 64-byte block and the loop count equals both spans' counts. [Section
  4](#4-how-swift-becomes-machine-code) and [Part
  II](OPTIMIZATION.md#2-remove-the-checks-the-compiler-cannot-prove-away) (["Remove the checks the compiler cannot prove
  away"](OPTIMIZATION.md#2-remove-the-checks-the-compiler-cannot-prove-away)) explain how the compiler knows.
- **The seven `tbl`s are the bound** (three 3-register ones that split bytes, four 4-register ones that map to
  characters), and the interleave is eight cheap `zip`s, two of which LLVM folded into the two `st2` stores. Counting a
  `tbl` or `tbx` as one micro-op per table register, the kernel is 7 `tbl` instructions and 25 micro-ops, with 10 other
  instructions for the fields.
  <!-- src: Bytes/Benchmarks/RESULTS-base64.md line 186 ("Deinterleave, compute, interleave (kept) | 32 | 7 tbl (25 micro-ops), 10 for the fields, interleave folded into 2 st2") -->
- **It runs 32 instructions in about 9 cycles**, 3.5 instructions per cycle, at 21.2 GB/s at 1 MB.
  <!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-31, evening: Base64 against simdutf and Foundation", its raw rows base64.raw: "Encode 1 MB" Bytes (BytesReader → BytesWriter) 798,719 cycles, 197,887 ns, and 2,799,615 instructions for 4 MiB: 9.1 cycles and 32.0 instructions per 48-byte block, 21.2 GB/s; before: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final): row "Encode 1 MB: Bytes (BytesReader → BytesWriter)" 205,695 ns and 2,799,615 instructions for 4 MiB (32.0 per 48-byte block; 48 B / 20.39 GB/s × 4.02 GHz = 9.5 cycles); Bytes/OPTIMIZATION.md (old) §10 "Base64: 0.86 → 21.4 GB/s" (23.1 GB/s; 93%); Bytes/Benchmarks/RESULTS-base64.md "Encoding" table (M3 Ultra, d2-final: 21.5 GB/s at 1 MB) -->
- **Instruction count is not the limit.** Removing bounds checks from a kernel like this cuts its instruction count 2.3x
  without changing its speed, because the checks run in spare slots beside the `tbl`s, which are the bottleneck.
  [Section 5.1](#51-instructions-cycles-and-time) shows how to tell.
  <!-- src: Bytes/OPTIMIZATION.md (old) §6 "Loop over typed spans" ("Instructions fell 2.3x; throughput didn't move") -->


## 4. How Swift becomes machine code

Swift's optimizer is a pipeline of passes, and understanding which pass does what explains why the same-looking code
sometimes compiles to a single instruction and sometimes to a call into the runtime. This section follows one small
function through every stage, with the compiler's own output at each step, then takes the topics that decide the
result (inlining, generics, reference counting, checks, vectorizing) one at a time.

### 4.1 The pipeline: SIL, then LLVM

The compiler lowers Swift in stages. It first produces **SIL** (Swift Intermediate Language), a representation that
still knows about Swift's types, reference counting, and generics. SIL passes do Swift-specific work: **inlining**
(replacing a call with the callee's body), **generic specialization** (making a copy of a generic function for the
concrete types it is called with), reference-count removal, and moving boxed locals to the stack. The result is lowered
to **LLVM IR** (LLVM's lower-level, language-neutral intermediate representation), which LLVM optimizes with its general
passes (the loop vectorizer and the SLP vectorizer of [section 4.10](#410-the-two-vectorizers-and-their-remarks),
instruction combining, jump threading, function merging) and then turns into ARM64.
<!-- src: AGENTS.md "Swift's LLVM vs Homebrew's" (Swift's own LLVM is linked into swiftc; SIL printing via -Xllvm -sil-print-*); AGENTS.md "Tools/sil-trace" ("prints the SIL instructions ... after every pass that changed them"); stage descriptions are general background -->

The Swift project describes the same pipeline in its own documentation: the parser builds an AST, the type checker
annotates it, SILGen produces **raw SIL**, "mandatory optimization passes" turn it into **canonical SIL** and emit the
language's diagnostics, the optimizer improves canonical SIL according to the optimization level, IRGen lowers it to
LLVM IR, and LLVM generates code ([SIL.md](https://github.com/swiftlang/swift/blob/main/docs/SIL/SIL.md), "SIL in the
Swift Compiler"; [OptimizerDesign.md](https://github.com/swiftlang/swift/blob/main/docs/OptimizerDesign.md)).
<!-- src: https://github.com/swiftlang/swift/blob/main/docs/SIL/SIL.md "SIL in the Swift Compiler" (read 2026-11-27); https://github.com/swiftlang/swift/blob/main/docs/OptimizerDesign.md "Optimization pipeline overview" -->

```mermaid
flowchart LR
    A["Swift source"] -->|"parse"| B["AST"]
    B -->|"type check"| C["typed AST"]
    C -->|"SILGen"| D["raw SIL"]
    D -->|"mandatory passes"| E["canonical SIL"]
    E -->|"SIL optimizer"| F["optimized SIL"]
    F -->|"IRGen"| G["LLVM IR"]
    G -->|"LLVM optimizer"| H["optimized LLVM IR"]
    H -->|"backend"| I["ARM64 assembly"]
    I -->|"assemble, link"| J["Mach-O"]
```

| Stage | Takes → gives | What changes | Ask the compiler for it |
|---|---|---|---|
| Parse | source → AST | Text becomes a tree; names are unresolved, nothing has a type | `-dump-parse` |
| Type check | AST → typed AST | Overloads and generic arguments chosen, literals typed, `for` desugared into iterator calls | `-dump-ast` |
| SILGen | typed AST → raw SIL | One SIL function per Swift function; every operation a call; every `var` a heap box | `-emit-silgen` |
| Mandatory passes | raw SIL → canonical SIL | Definite initialization, exclusivity, ownership and lifetime checks, constant-folding diagnostics, `@_transparent` and `@inline(always)` inlining, boxes to stack slots | `-emit-sil -Onone` |
| SIL optimizer | canonical → optimized SIL | Specialization, inlining, ARC removal, loop and bounds-check passes, ownership lowered to plain SSA | `-emit-sil -O`; `-Xllvm -sil-print-all` |
| IRGen | SIL → LLVM IR | Types laid out, calling conventions applied, runtime calls inserted | `-emit-ir -Xfrontend -disable-llvm-optzns` |
| LLVM optimizer | IR → IR | SROA, InstCombine, GVN, LICM, vectorizers, function merging | `-emit-ir`; `-save-optimization-record` |
| Backend | IR → assembly | Instruction selection, scheduling, register allocation | `-S`; `xcrun objdump -d` |
<!-- src: flags from Tools/README.md "Compiler flags worth knowing" (-emit-sil, -emit-ir, -S, -Xfrontend -disable-llvm-optzns, -save-optimization-record, -Xllvm -sil-print-function / -sil-print-all); -dump-parse, -dump-ast, -emit-silgen, -emit-sil -Onone run in the probe ~/Scratch/docs-split.noindex/probes/found-swift/ with Xcode 27.3's Swift 6.4.4; stage contents from SIL.md "SIL in the Swift Compiler" and the pass lists printed by -Xllvm -sil-print-pass-name -->

#### The worked example

Every listing below comes from one small program, compiled with `xcrun swiftc` from Xcode 27.3 (Swift 6.4.4, arm64
macOS, so LLVM's `apple-m1` target features). Its module is called `Probe`, which shows up in the **mangled names** (the
names that the linker sees, with the module and the types encoded in them, such as `$s5Probe3sumys…`). It sums the bytes
of a `Span<UInt8>`, which is the shape of most loops in Bytes, our library for reading and writing binary data:

```swift
public func sum(_ s: Span<UInt8>) -> UInt32 {
    var total: UInt32 = 0
    for i in 0..<s.count {
        total &+= UInt32(s[i])
    }
    return total
}
```
<!-- src: probe ~/Scratch/docs-split.noindex/probes/found-swift/sum.swift (Xcode 27.3, Swift 6.4.4) -->

`&+=` is the wrapping add (it never traps), so the loop has one source of checks: `s[i]` must be in range. The listings
are trimmed (debug markers, unrelated lines) and annotated. In SIL a call is written `apply`, so counting the `apply`s
says how
many calls are left. <!-- web -->Step through the stages here, then read each one below.<!-- /web --><!-- book: The figure gives the stages in short; each is explained below. -->

<!-- viz: found-swift-pipeline -->
| Stage | The example at that point |
|---|---|
| Source | A `for` loop over `0..<s.count` that adds `UInt32(s[i])` to a `var total` |
| Type-checked AST | `0..<s.count` is the `..<` operator of a `Comparable` extension, on `Int`; `&+=` is `FixedWidthInteger.&+=` for `UInt32`; `UInt32(_:)` is the generic `UnsignedInteger.init(_:)` with `T = UInt8`; `s[i]` is `Span.subscript(_:)` |
| Raw SIL | 9 `apply` instructions, a heap `alloc_box` for `total`, a `switch_enum` on the iterator's `next()` |
| Canonical SIL | The box is a stack slot, the integer operations are `builtin`s, 6 `apply`s remain (5 on the hot path, one `_assertionFailure` on a cold path), including `Span._checkIndex` (the bounds check) |
| Optimized SIL | 0 `apply`s; the loop is `builtin`s and one `load`; the bounds check is proved and gone |
| LLVM IR as emitted | A scalar loop with `llvm.assume`, `sadd.with.overflow`, `llvm.expect`, and a trap block |
| LLVM IR optimized | A vector loop: four `<16 x i8>` loads per iteration, widened and summed with `partial.reduce.add`; an 8-byte vector epilogue; a scalar tail |
| ARM64 | Main loop of 8 instructions per 64 bytes: two `ldp`, four `udot`, `subs`, `b.ne` |
<!-- /viz -->

#### Stage 1: parsing and type checking

The **parser** turns text into an **AST** (abstract syntax tree) and resolves nothing: `-dump-parse` shows `total &+=
UInt32(s[i])` as an unfolded `sequence_expr` of unresolved names with `type="<null>"`. The **type checker** then
resolves every name and gives every expression a type. Swift's checker is **constraint-based**: it generates a set of
type constraints for a statement and solves them, with information flowing both from leaves to the root and from the
context down to the leaves; its scope is one expression or statement
([TypeChecker.md](https://github.com/swiftlang/swift/blob/main/docs/TypeChecker.md)). The result for the example
(`-dump-ast`, trimmed):

```text
(binary_expr type="()"                                       ; total &+= UInt32(s[i])
  (declref_expr decl="Swift.(file).FixedWidthInteger extension.&+= [with Self -> UInt32]")
  (inout_expr (declref_expr type="@lvalue UInt32" decl="…total"))
  (call_expr type="UInt32"
    (constructor_ref_call_expr type="(UInt8) -> UInt32"
      (declref_expr decl="Swift.(file).UnsignedInteger extension.init(_:) [with Self -> UInt32  T -> UInt8]"))
    (subscript_expr type="UInt8" decl="Swift.(file).Span extension.subscript(_:) [with Element -> UInt8]")))
```
<!-- src: probe sum.swift, `xcrun swiftc -module-name Probe -parse-as-library -dump-ast` and `-dump-parse` (Swift 6.4.4); decl strings shortened -->

Two facts here matter later. `UInt32(s[i])` is not a concrete conversion: it is a generic initializer on
`UnsignedInteger` instantiated with `T = UInt8`, and `&+=` is a generic extension method instantiated with `Self =
UInt32`. Nothing in the source says "generic", yet the program starts out calling generic code, and the optimizer must
specialize it away ([section 4.3](#43-generics-specialization-and-metadata)). And the `for` loop is already
gone: the checker rewrote it as `makeIterator()` and repeated `next()` calls on an `IndexingIterator<Range<Int>>`,
which is why the SIL below has no loop construct yet.

#### Stage 2: SILGen, raw SIL

**SILGen** translates the typed AST into SIL. It does no optimization on purpose: each Swift operation becomes the
simplest SIL that has its meaning. The output is **raw SIL**, which can still contain dataflow errors and cannot be
compiled to machine code ([SIL.md](https://github.com/swiftlang/swift/blob/main/docs/SIL/SIL.md), "SIL Stages"). SIL is
in **SSA form** (static single assignment: every value is defined once, and values joining from different paths are
block arguments), and it is **typed**: values carry Swift types, and calls carry their generic arguments. The raw SIL of
`sum` (`-emit-silgen`):

```sil
sil [ossa] @$s5Probe3sumys6UInt32Vs4SpanVys5UInt8VGF : $@convention(thin) (@guaranteed Span<UInt8>) -> UInt32 {
bb0(%0 : @guaranteed $Span<UInt8>):                       // %0 = s, borrowed: the caller keeps it alive
  %2 = alloc_box ${ var UInt32 }, var, name "total"       // a mutable local is a heap box
  %23 = apply %22<UInt8>(%0)                              // Span<UInt8>.count.getter
  %27 = apply %26<Int>(%13, %20, %24, %15)                // 0 ..< count
  %34 = apply %33<Range<Int>>(%12, %31)                   // makeIterator()
  br bb1
bb1:                                                      // loop header
  %41 = apply %40<Range<Int>>(%38, %39)                   // IndexingIterator.next()
  switch_enum %43, case #Optional.some!enumelt: bb2, case #Optional.none!enumelt: bb3
bb2(%45 : $Int):                                          // i
  %58 = apply %57<UInt8>(%56, %49, %0)                    // Span<UInt8>.subscript.getter
  %63 = apply %62<UInt32, UInt8>(%53, %60, %55)           // UInt32.init<UInt8>(_:)  (generic)
  %71 = apply %70<UInt32>(%69, %67, %52)                  // FixedWidthInteger.&+=   (generic)
  br bb1
bb3: ...                                                  // destroy the box, return the value
```
<!-- src: probe sum.swift, `xcrun swiftc -module-name Probe -Onone -emit-silgen -parse-as-library` (Swift 6.4.4); trimmed, comments added; 9 apply instructions counted with grep -c on the whole raw function -->

Everything is a call (9 `apply`s), the generic ones carry their type arguments (`<UInt32, UInt8>`), and `total` is an
`alloc_box`. `[ossa]` marks **ownership SSA**: SIL values carry ownership annotations (`@guaranteed` is a borrow,
`@owned` a value the receiver must consume), which lets the compiler verify that nothing is used after being freed and
nothing leaks, and which is what the ARC passes of [section 4.4](#44-reference-counting-arc) reason with
([Ownership.md](https://github.com/swiftlang/swift/blob/main/docs/SIL/Ownership.md)). Raw SIL is simple and
complete; the speed comes from the passes that follow.

#### Stage 3: mandatory passes

The next passes run at every optimization level, `-Onone` included, because the language requires them: they emit the
diagnostics Swift promises, and they enable the optimizations that the diagnostics depend on. The list below is what
Swift 6.4.4 runs on `sum` (from `-Xllvm -sil-print-pass-name`), grouped by purpose:

| Purpose | Passes that run on `sum` | What they do |
|---|---|---|
| Initialization and flow | `DefiniteInitialization`, `NoReturnFolding`, `DiagnoseUnreachable`, `DiagnoseInfiniteRecursion`, `EmitDFDiagnostics` | Reject a read of an uninitialized variable, a missing return, unreachable code, a function that only calls itself |
| Memory access | `AccessEnforcementSelection`, `DiagnoseStaticExclusivity` | Choose static or dynamic enforcement for each access (the `[unknown]` markers in raw SIL became `[static]`), and report overlapping accesses the compiler can see |
| Ownership and lifetimes | `MoveOnlyChecker` (`~Copyable`), `LifetimeDependenceDiagnostics` (`~Escapable`, the check behind `Span`), `ClosureLifetimeFixup`, `DiagnoseLifetimeIssues` | Check that a borrowed value does not outlive its owner and a consumed value is not used again |
| Required inlining | `MandatoryInlining` (`@_transparent`), `InlineAlwaysInlining` (`@inline(always)`), `MandatoryPerformanceOptimizations` | Inline what the program says must be inlined, so later passes and diagnostics see through it |
| Enabling clean-ups | `CapturePromotion`, `MandatoryAllocBoxToStack`, `MandatoryRedundantLoadElimination`, `DiagnosticConstantPropagation`, `PredictableDeadAllocationElimination`, `OnoneSimplification` | Turn boxes into stack slots, fold constants (so that overflow of a constant is a compile error), drop dead stores |
<!-- src: pass names and order from the probe: xcrun swiftc -module-name Probe -O -emit-sil -parse-as-library -Xllvm -sil-print-pass-name sum.swift (Swift 6.4.4), stage "Mandatory Diagnostic Passes + Enabling Optimization Passes"; purposes from SIL.md "SIL in the Swift Compiler", OptimizerDesign.md "Optimization pipeline overview", and https://github.com/swiftlang/swift/blob/main/docs/TransparentAttr.md -->

`@_transparent` functions, which the standard library uses for operators and literal initializers, are inlined here even
at `-Onone`, because the compiler must see through them to diagnose dataflow errors
([TransparentAttr.md](https://github.com/swiftlang/swift/blob/main/docs/TransparentAttr.md)). The example shows it:
`Int.init(_builtinIntegerLiteral:)` and `&+=` are `[transparent]` in the raw SIL, and gone as calls afterwards.
`@inline(always)` ([section 4.2](#42-inlining-and-its-cost-model)) has its own mandatory pass, `InlineAlwaysInlining`,
which is why it is a guarantee where `@inline(__always)` is a hint.
<!-- src: probe sum.silgen.txt (the `sil [transparent] [serialized]` declarations of Int.init(_builtinIntegerLiteral:) and FixedWidthInteger.&+=) and the pass-name list (pass 49: InlineAlwaysInlining, in the mandatory stage); AGENTS.md "@inline(__always) is a hint; @inline(always) is a guarantee" -->

The result is **canonical SIL**. The canonical `sum` (`-emit-sil -Onone`), trimmed:

```sil
  %2 = alloc_stack [var_decl] $UInt32, var, name "total"      // the box became a stack slot
  %10 = apply %9<UInt8>(%0)                                   // Span<UInt8>.count.getter
  cond_br %24, bb2, bb1                                       // 0 <= count? bb1 calls _assertionFailure("Range requires …")
  %40 = apply %39<Range<Int>>(%6, %37)                        // makeIterator()
bb3(%43 : $UInt32):                                           // loop header; %43 = running total
  %45 = begin_access [modify] [static] %6                     // exclusivity proved statically: no run-time check
  %47 = apply %46<Range<Int>>(%44, %45)                       // IndexingIterator.next()
bb4(%51 : $Int):                                              // i
  %57 = apply %56<UInt8>(%51, %0)                             // Span._checkIndex(_:)  <- the bounds check
  %59 = apply %58<UInt8>(%55, %51, %0)                        // Span.subscript(unchecked:)
  %69 = builtin "uadd_with_overflow_Int32"(%67, %64, %68)     // &+= inlined: the overflow flag (%68 = 0) is unused
```
<!-- src: probe sum.swift, `-Onone -emit-sil` (sil_stage canonical); 6 apply instructions in the function counted with grep -->

The integer operations are now `builtin`s (`uadd_with_overflow_Int32` with the trap flag off is a wrapping add), the
bounds check is a separate call, `_checkIndex`, followed by an `unchecked` read, and 5 calls remain on the hot path.
The calls to the iterator are the work of the next stage.

#### Stage 4: the SIL optimizer

The SIL optimizer exists for optimizations that need Swift's high-level information, which is lost once SIL becomes LLVM
IR: it "removes redundant reference counting operations, devirtualizes function calls, and specializes generics and
closures", and a SIL virtual call or generic code, lowered to LLVM, "looks like a bunch of loads, stores and opaque
calls" that LLVM can do nothing about
([OptimizerDesign.md](https://github.com/swiftlang/swift/blob/main/docs/OptimizerDesign.md)). Passes are **function
passes** (see other functions, change one) or **module passes** (create functions or need a global view, like the
generic specializer), run in a statically defined order grouped into stages. The stages that run on `sum`, in order:
`PrepareOptimizationPasses`, `EarlyModulePasses`, `HighLevel` (function passes with early loop optimizations, then
module passes and stack promotion), `MidLevel`, `ClosureSpecialize`, `LowLevel`, `LateLoopOpt`. The passes in them, by
purpose:

| Purpose | Passes (names as the compiler prints them) |
|---|---|
| Specialization and devirtualization | `GenericSpecializer`, `EagerSpecializer`, `ExistentialSpecializer`, `PackSpecialization`, `Devirtualizer`, and closure specialization (the `ClosureSpecialize` stage) |
| Inlining | `EarlyPerfInliner`, `PerfInliner` |
| Memory to registers | `AllocBoxToStack`, `EarlySROA`, `SROA`, `Mem2Reg` |
| Reference counting | `ARCSequenceOpts`, `ReleaseHoisting`, `RetainSinking`, `CopyPropagation`, `SemanticARCOpts`, `DestroyHoisting` |
| Simplification | `SILCombine`, `SimplifyCFG`, `PerformanceConstantPropagation`, `CSE`, `DCE`, `CondFailOptimization`, `JumpThreadSimplifyCFG` |
| Loops and checks | `LoopRotate`, `LoopInvariantCodeMotion`, `LoopUnroll`, `BoundsCheckOpts`, `ArrayCountPropagation`, `COWArrayOpts` |
| Exclusivity | `AccessEnforcementOpts`, `AccessMarkerElimination`, `DeadAccessScopeElimination` |
| Lowering | `OwnershipModelEliminator` (OSSA to plain SSA, in the `ClosureSpecialize` stage) |
<!-- src: pass names from the probe: -Xllvm -sil-print-pass-name sum.swift (stages HighLevel,Function+EarlyLoopOpt; MidLevel,Function; ClosureSpecialize; LateLoopOpt); function vs module passes and "removes redundant reference counting operations…" from https://github.com/swiftlang/swift/blob/main/docs/OptimizerDesign.md -->

With `-Xllvm -sil-print-all`, the trace prints a snapshot of `sum` after each pass that modifies it. They include, in
order: `GenericSpecializer`, `EarlyPerfInliner`, `EarlySROA`, `Mem2Reg`, `PerformanceConstantPropagation`,
`SimplifyCFG`, `SILCombine`, `CSE`, `EarlyCodeMotion`, `LoopRotate`, `LoopInvariantCodeMotion`, `BoundsCheckOpts`,
`DCE`, `PerfInliner`, and `OwnershipModelEliminator`. Four of them do the visible work for this function.

**Generic specialization** (`GenericSpecializer`) replaced each generic call with a call to a copy made for the concrete
types. The names show it: `Span<>.count.getter` became `$ss4SpanVsRi_zrlE5countSivgs5UInt8V_Tg5`, and `next()` on
`IndexingIterator<Range<Int>>` became `…SnySiG_Tg5` (the suffix `Tg5` marks a generic specialization). The specialized
copies have no metadata or witness tables in them.

**Inlining** (`EarlyPerfInliner`) pulled the small specialized callees into the loop. After it, `next()` is a compare
against the end and an add, and the checks inside it are `cond_fail`s (SIL's trap-if instruction) in the loop body:

```sil
bb3:                                                    // after EarlyPerfInliner: next() inlined
  %41 = builtin "cmp_slt_Int64"(%30, %38)
  cond_fail %41, "Index out of bounds"                  // Range subscript checks, inlined from next()
  cond_fail %43, "Index out of bounds"
  %47 = builtin "sadd_with_overflow_Int64"(%30, %45, %46)
  cond_fail %49, "arithmetic overflow"                  // i + 1 inside Range's iterator
bb5(%59 : $Int):
  %65 = apply %64(%59, %0)                              // specialized Span._checkIndex(_:): still a call
```

**Bounds-check optimization** (`BoundsCheckOpts`, `bcopts`) proved the checks. The loop's index runs from 0 up to
`count`, which is also the span's count, so `_checkIndex(i)` cannot fail, and the trace shows the call disappearing at
this pass. The standard library marks the function `@_semantics("fixed_storage.check_index")`, and the optimizer keeps
the semantic tags on `Span.count` and `_checkIndex` un-inlined until the high-level passes have run: "we prevent the
inlining of functions with the @_semantics attribute until after all of the data-structure specific optimizations are
done" ([OptimizerDesign.md](https://github.com/swiftlang/swift/blob/main/docs/OptimizerDesign.md), "Semantic Tags";
[HighLevelSILOptimizations.rst](https://github.com/swiftlang/swift/blob/main/docs/HighLevelSILOptimizations.rst)). Right
after `bcopts` the remaining `cond_fail`s test a constant `0`, and the passes after it remove them:

```sil
bb3(%29 : $Builtin.Int32, %30 : $Builtin.Int64):        // after BoundsCheckOpts
  cond_fail %26, "Index out of bounds"                  // %26 = integer_literal $Builtin.Int1, 0: cannot fire
  cond_fail %26, "Index out of bounds"
                                                        // the apply of Span._checkIndex is gone
```
<!-- src: probe sum.swift, `-Xllvm -sil-print-function=… -Xllvm -sil-print-all` (headers "after #…, stage HighLevel,Function+EarlyLoopOpt, pass 17: GenericSpecializer", "pass 26: EarlyPerfInliner", "pass 88: BoundsCheckOpts"); `@_semantics("fixed_storage.check_index")` read from Xcode 27.3's Swift.swiftinterface (Span._checkIndex) -->

**Late inlining** (`PerfInliner` in the `MidLevel` stage) inlines `Span.count` last. That is the semantic-tag rule at
work: the `count` getter carries `_semantics "fixed_storage.get_count"` and stays a call until after
`bcopts`. After the last stage the function has no calls at all (`-emit-sil -O`):

```sil
bb0(%0 : $Span<UInt8>):
  %5 = struct_extract %0, #Span._count
  %6 = struct_extract %5, #Int._value
  %7 = builtin "assumeNonNegative_Int64"(%6)              // Span.count, inlined
  %11 = builtin "cmp_eq_Int64"(%7, %4)                    // empty? (%4 = 0)
  cond_br %11, bb2, bb1
bb3(%24 : $Builtin.Int32, %25 : $Builtin.Int64):          // loop: %24 = total, %25 = i
  %26 = builtin "sadd_with_overflow_Int64"(%25, %13, %14) // i + 1
  %30 = index_addr %18, %29                               // &s[i]   (no check)
  %32 = load %31                                          // the byte
  %33 = builtin "zextOrBitCast_Int8_Int32"(%32)
  %34 = builtin "uadd_with_overflow_Int32"(%24, %33, %19) // total &+ byte
  %37 = builtin "cmp_eq_Int64"(%27, %7)                   // i + 1 == count?
  cond_br %37, bb5, bb4
```
<!-- src: probe sum.swift, `-O -emit-sil` (0 apply instructions counted with grep; header "after #11063, stage MidLevel,Function, pass 32: PerfInliner" for the count inlining); `_semantics "fixed_storage.get_count"` seen on the count getter in the -emit-silgen output -->

The `var total` box of raw SIL is now an SSA value, passed around the loop as a block argument (`%24`): all the state is
in values, and nothing is in memory, which is the property that [section
1.6](#16-stores-forwarding-and-why-memory-resident-values-are-slow) says a hot loop needs. Two checks survive in the SIL
and fold later: `cond_fail "loop induction variable overflowed"` before the loop, which LLVM proves cannot fire because
the loop is entered only when the count is not 0, and the `assumeNonNegative` on the count, which becomes an
`llvm.assume`.

This function has no reference counting, because a `Span` is a borrowed pair of integers. [Section
4.4](#44-reference-counting-arc) shows the same pipeline on code that has some.

#### Stage 5: IRGen

**IRGen** lowers SIL to LLVM IR. It decides the memory layout of every type, applies Swift's calling convention
(`swiftcc`), expands each SIL builtin into LLVM instructions, and inserts the calls into the Swift runtime that SIL left
abstract (`swift_retain`, `swift_beginAccess`, metadata accessors). The `Span<UInt8>` argument is two integers, so the
function is `i32 @sum(i64 %0, i64 %1)` with the pointer and the count. `-emit-ir -Xfrontend -disable-llvm-optzns` prints
what IRGen produced before LLVM touched it:

```llvm
define swiftcc i32 @"$s5Probe3sumys6UInt32Vs4SpanVys5UInt8VGF"(i64 %0, i64 %1) #0 {
entry:
  %2 = icmp sge i64 %1, 0
  call void @llvm.assume(i1 %2)                         ; from assumeNonNegative: count >= 0
  ...
10:                                                     ; the loop
  %11 = phi i32 [ 0, %8 ], [ %19, %21 ]                 ; total
  %12 = phi i64 [ 0, %8 ], [ %14, %21 ]                 ; i
  %13 = call { i64, i1 } @llvm.sadd.with.overflow.i64(i64 %12, i64 1)   ; i + 1 (flag unused)
  %15 = getelementptr inbounds %Ts5UInt8V, ptr %5, i64 %12
  %16 = load i8, ptr %._value, align 1
  %17 = zext i8 %16 to i32
  %18 = call { i32, i1 } @llvm.uadd.with.overflow.i32(i32 %11, i32 %17) ; total + byte (flag unused)
  %20 = icmp eq i64 %14, %1
  br i1 %20, label %22, label %21
```
<!-- src: probe sum.swift, `xcrun swiftc -module-name Probe -O -emit-ir -Xfrontend -disable-llvm-optzns -parse-as-library` (Swift 6.4.4); trimmed -->

This is plain scalar code with two traits worth noting: the checks and hints Swift produces are LLVM intrinsics
(`llvm.assume`, `llvm.expect`, `llvm.trap`), which is how the `assume`, `likely`, and `unlikely` of [section
4.6](#46-bounds-checks-and-overflow-checks) reach LLVM, and `with.overflow` forms with an unused flag, which LLVM
reduces to a plain add. There is no Swift left: LLVM sees pointers, integers, and branches.

#### Stage 6: LLVM's passes

LLVM runs its general optimization pipeline on the IR, plus three passes Swift adds (`SwiftARCOptPass`,
`SwiftARCContractPass`, `SwiftMergeFunctionsPass`) for reference counting that survived to IR and for merging functions.
The pipeline for `sum` is 118 pass runs (`-Xllvm -opt-bisect-limit=-1` lists them). The ones that matter here, in the
order they run:

| Pass (run numbers) | What it does |
|---|---|
| `LowerExpectIntrinsicPass` (5) | Turns `llvm.expect` into branch weights, so the trap blocks are marked cold |
| `SROAPass` (7, 19, 48, 96) | **SROA** (scalar replacement of aggregates): splits aggregates into scalars and promotes stack slots to SSA values |
| `InstCombinePass` (8 runs, first at 14) | **InstCombine**: algebraic rewrites of single instructions and small patterns |
| `InlinerPass` (17) | LLVM's inliner, a second cost model after SIL's |
| `JumpThreadingPass` (22, 56) | Routes a branch whose outcome is known on one incoming path straight to its target |
| `CorrelatedValuePropagationPass` (23, 57), `ConstraintEliminationPass` (30, 55) | Use facts from earlier branches to prove later conditions |
| `LICMPass` (35, 37, 64, and once per vector loop) | **LICM** (loop-invariant code motion): hoists computation that does not change across iterations out of the loop |
| `LoopRotatePass` (36), `IndVarSimplifyPass` (44) | Put the loop test at the bottom and rewrite the induction variable, the shape the vectorizer needs |
| `GVNPass` (51) | **GVN** (global value numbering): replaces a repeated computation or load with the earlier result |
| `LoopVectorizePass` (86) | Rewrites the loop to process 16 bytes per step, four steps per iteration |
| `SLPVectorizerPass` (91) | Combines neighboring scalar operations into vector ones ([section 4.10](#410-the-two-vectorizers-and-their-remarks)) |
| `SwiftARCOptPass` (65), `SwiftARCContractPass` (110) | Swift's own reference-count passes on IR |
| `SwiftMergeFunctionsPass` (112), `MergeFunctionsPass` (115) | Merge functions with the same body ([section 4.9](#49-function-merging-and-benchmarks-that-lie)) |
<!-- src: probe sum.swift, `xcrun swiftc -module-name Probe -O -emit-ir -parse-as-library -Xllvm -opt-bisect-limit=-1` (118 "BISECT: running pass" lines for this module); pass roles from https://llvm.org/docs/Passes.html -->

Comparing the IR before and after shows the net effect on `sum`: the `llvm.expect` calls are consumed, the unused
overflow flags and the `with.overflow` intrinsics are gone (plain `add`s), the one leftover check (`0 >= count`, in a
block reached only when `count` is not 0) is folded away, and the loop is vectorized. We didn't isolate which pass does
which of these.

LLVM's vectorizer chooses a width of 16 bytes and an interleave of 4, which the remark file confirms
(`vectorized loop (vectorization width: 16, interleaved count: 4)`). The vector loop of the optimized IR
(`-emit-ir`), trimmed:

```llvm
vector.body:
  %vec.phi  = phi <4 x i32> [ zeroinitializer, %vector.ph ], [ %partial.reduce,  %vector.body ]   ; four accumulators
  %wide.load  = load <16 x i8>, ptr %5, align 1                ; bytes 0..15 of this iteration
  %wide.load5 = load <16 x i8>, ptr %6, align 1                ; bytes 16..31   (%6 = %5 + 16; likewise 32, 48)
  %9  = zext <16 x i8> %wide.load to <16 x i32>                ; widen each byte to 32 bits
  %partial.reduce = tail call <4 x i32> @llvm.experimental.vector.partial.reduce.add.v4i32.v16i32(<4 x i32> %vec.phi, <16 x i32> %9)
  ...                                                          ; the same for the other three loads
  %index.next = add nuw i64 %index, 64                         ; 64 bytes per iteration
```
<!-- src: probe sum.swift, `-O -emit-ir` (sum.O.ll) and `-save-optimization-record=yaml … -save-optimization-record-passes loop-vectorize` (remarks.swift `sumAll`: VectorizationFactor 16, InterleaveCount 4) -->

The IR also shows the loop's whole layout: a **main loop** of 64 bytes per iteration (`n.vec = count & ~63`), an
**epilogue** vector loop of 8 bytes per iteration for what remains in whole 8-byte groups, and a scalar loop for the
last 0 to 7 bytes. [Section 4.10](#410-the-two-vectorizers-and-their-remarks) has the figure for it.

#### Stage 7: instruction selection, register allocation, and emission

The backend turns IR into ARM64 in three steps ([CodeGenerator.md](https://llvm.org/docs/CodeGenerator.html)):
**instruction selection** picks machine instructions for each IR operation, **scheduling and register allocation** order
them and assign the 32 vector and 31 general registers, and the **emitter** writes assembly or an object file. Selection
is where the IR's `zext <16 x i8>` to `<16 x i32>` followed by `partial.reduce.add` becomes one `udot` per 16 bytes,
because the target has the dot-product extension (`+dotprod` in the function's feature list for `apple-m1`; [section
2.8](#28-dot-products-udot) explains `udot`). The accumulator trick is a vector of ones: `udot v0.4s, v5.16b, v1.16b`
multiplies each byte by 1 and adds four of them into each 32-bit lane. The main loop in `-S`:

```asm
; sum(_:)    x0 = pointer, x1 = count; in the loop x8 = pointer, x10 = bytes left, v1 = sixteen 1s,
; and v0, v2, v3, v4 are the accumulators (this is `-S` output, so immediates are written #8, not #0x8).
; Notation: ".4s" is four 32-bit lanes, ".16b" sixteen byte lanes, ".2d" two 64-bit lanes. Text in <angle brackets>
; is a label (a name for an address). [x8, #-32] is the address x8 - 32 (x8 unchanged); [x8], #64 is
; post-increment (use x8, then add 64). b.hs and b.ne read the flags set by the cmp or subs before them.
  cbz   x1, <exit>                   ; count == 0: return 0 (cbz: branch if the register is zero)
  cmp   x1, #8                       ; compare the count with 8, setting the flags
  b.hs  <vector>                     ; 8 or more bytes (unsigned higher or same): a vector path; fewer: the scalar loop
...                                  ; (code omitted: the scalar loop)
; The next line holds two instructions: the label <vector>, then cmp and b.hs.
<vector>: cmp x1, #64 ; b.hs <main>  ; 64 or more: the main loop; else the 8-byte epilogue loop
<main>:
  and   x9, x1, #0x7fffffffffffffc0  ; x9 = count rounded down to a multiple of 64 (the mask clears the low 6 bits)
  add   x8, x0, #32                  ; the pointer, biased for the ldp offsets below
  movi.2d v0, #0                     ; (and v2, v3, v4)  four accumulators, all zero
  movi.16b v1, #1                    ; v1 = sixteen 1s
<loop>:
  ldp   q5, q6, [x8, #-32]           ; bytes 0..31   (two 16-byte loads in one instruction)
  ldp   q7, q16, [x8], #64           ; bytes 32..63, then advance by 64
  udot.4s v0, v5, v1                 ; each 32-bit lane += 4 bytes
  udot.4s v2, v6, v1                 ; the same for the next 16 bytes, into v2
  udot.4s v3, v7, v1                 ; ... into v3
  udot.4s v4, v16, v1                ; ... into v4
  subs  x10, x10, #64                ; 64 fewer bytes to go, and set the flags
  b.ne  <loop>                       ; if bytes remain (result not zero), loop
  add.4s v0, v2, v0 ...              ; add the four accumulators
  addv.4s s0, v0                     ; add the four lanes
  fmov  w8, s0                       ; to a general register
```
<!-- src: probe sum.swift, `xcrun swiftc -module-name Probe -O -S -parse-as-library` (Swift 6.4.4); the full function is 77 lines of assembly; +dotprod from the target-features attribute in sum.O.ll -->

Eight instructions retire 64 bytes: 0.125 instructions per byte, against 4 per byte for the scalar loop (`ldrb`, `add`,
`subs`, `b.ne`) the epilogue and tail use. All four `udot`s depend only on their own accumulator, so they issue
together ([section 1.2](#12-latency-throughput-and-dependency-chains)). Every stage contributed: type checking chose
the generic initializer, specialization made it concrete, `bcopts` removed the check that would have been an early exit,
and LLVM turned an independent-iterations loop into vector code. The rest of this section takes the pieces one at a
time.

#### Looking at each stage

You can ask `swiftc` for any stage of your own code. Use the same flags as your build (`swift build -v` prints the
command), or the output describes a different program:

```sh
swiftc -O -wmo -emit-silgen File.swift                 # raw SIL
swiftc -O -wmo -emit-sil File.swift                    # optimized SIL
swiftc -O -wmo -emit-ir -Xfrontend -disable-llvm-optzns File.swift   # LLVM IR before LLVM's passes
swiftc -O -wmo -emit-ir File.swift                     # LLVM IR after them
swiftc -O -wmo -S File.swift                           # assembly
```

To find the pass that introduces or fails to remove something (a `release_value`, an `alloc_box`, an `apply`), print the
function after every pass that changes it and search the output, then confirm your suspect by turning it off with
`-Xllvm -sil-disable-pass=NAME`.
<!-- src: AGENTS.md "Tools/swiftc-target", "Tools/sil-trace", "Compiler flags worth knowing" table -->

The pass-by-pass listings in this section came from `-Xllvm -sil-print-function=MANGLED -Xllvm -sil-print-all` (SIL
after every pass that changes the function), `-Xllvm -sil-print-pass-name` (every SIL pass that runs), and `-Xllvm
-opt-bisect-limit=-1` (every LLVM pass that runs). Optimization remarks for LLVM's passes come from
`-save-optimization-record=yaml`.
<!-- src: Tools/README.md "Compiler flags worth knowing" (-Xllvm -sil-print-function=MANGLED -sil-print-all; -save-optimization-record); -sil-print-pass-name and -opt-bisect-limit=-1 run in the probe -->

Swift's LLVM and Homebrew's `llvm` are different: Swift's is Apple's (or swiftlang's) fork linked into `swiftc`, and
what it does is what ships. Homebrew's is newer upstream and has tools Swift lacks (`llvm-mca`, `opt`). Use the first to
ask what the compiler did, the second for experiments.
<!-- src: AGENTS.md "Swift's LLVM vs Homebrew's" -->

### 4.2 Inlining and its cost model

Inlining ([section 4.1](#41-the-pipeline-sil-then-llvm)) removes the call's overhead, but its larger benefit is that the
optimizer then sees one function: it can keep values in registers across what was a call boundary, fold constants, and
merge checks. **Outlining** is the reverse: moving code into a separate function. [Inside Swift's
inliners](../Writeups/INLINERS.md) follows one call through both of Swift's inliners, with their cost models and every
annotation; this section is the short version.
<!-- src: Bytes/OPTIMIZATION.md (old) §13 glossary "Inlining" -->

The worked example showed it twice. Until `Span.count` and `IndexingIterator.next()` were inlined, the loop was a chain
of calls the optimizer could not see through, and the bounds check was a call to `_checkIndex`; once they were inlined,
`BoundsCheckOpts` could compare the loop's range against the check. Inlining is what lets the other passes work.

Both Swift's SIL inliner and LLVM's inliner use a **cost model**: they inline when the estimated benefit exceeds the
callee's estimated size. Both can decline. In our Brotli encoder, the SIL inliner declines an `@inline(__always)` match
search once the parse loop around it grows large ("Not profitable to inline … cost = 785", which
`-Rpass-missed=sil-inliner` prints), and LLVM then finds it "too costly".
<!-- src: AGENTS.md "@inline(__always) is a hint; @inline(always) is a guarantee" -->

The SIL inliner runs three times. `EarlyPerfInliner`, in the high-level stage, leaves functions that carry a
`@_semantics` tag alone, because inlining one hides it from the passes that understand it
([OptimizerDesign.md](https://github.com/swiftlang/swift/blob/main/docs/OptimizerDesign.md), "Semantic Tags").
`PerfInliner` runs twice more, in the mid-level and low-level stages, after those passes have had their turn. Then
LLVM's own inliner runs on the IR.
<!-- src: probe pass lists (EarlyPerfInliner pass 26 in HighLevel; PerfInliner pass 32 in MidLevel; InlinerPass run 17 in LLVM); OptimizerDesign.md "Semantic Tags" -->

Swift has three levels of request:

- `@inlinable` makes the function's body visible to other modules so they *can* inline and specialize it. It does not
  mean "inline". (For generic code and stored properties Bytes uses `@export(implementation)` instead; see [section
  4.3](#43-generics-specialization-and-metadata).) A `BytesWriter` initializer marked only `@inlinable` stays an
  out-of-line call from the decode function of NativeZip, our ZIP extractor: 891 instructions per entry instead of 789,
  with the writer returned through memory.
  <!-- src: AGENTS.md "`@inlinable` doesn't mean inlined" (789 → 891) -->
- `@inline(__always)` is the older, underscored attribute: a strong hint without a guarantee. Anything a hot function
  calls once per entry, initializers included, should be `@inline(__always)`.
  <!-- src: AGENTS.md "`@inlinable` doesn't mean inlined" -->
- `@inline(always)` (Swift Evolution proposal SE-0496, in Swift 6.3) is a guarantee for every call the compiler can see
  through (a call it can't devirtualize stays a call, with no diagnostic). Our DEFLATE decoder depends on it: splitting
  it into small functions that each hold their cursors as locals, and inlining them with `@inline(always)`, is the
  largest part of what separates a decoder half as fast as zlib from one that is faster. It also inlines Brotli's match
  search where `@inline(__always)` is declined (quality 5 runs 2–8% more instructions without it).
  <!-- src: Bytes/OPTIMIZATION.md (old) §5 "2. A function that isn't inlined" (SE-0496, DEFLATE); AGENTS.md "@inline(__always) is a hint; @inline(always) is a guarantee" (quality 5, 2–8%) -->

The difference between the last two is visible in the pipeline. `@inline(always)` has a mandatory pass of its own,
`InlineAlwaysInlining`, which runs in the mandatory stage and weighs nothing; `@inline(__always)` is a heuristic input
to the performance inliners, which weigh it against the callee's cost, as the Brotli case shows.
<!-- src: probe pass-name list (InlineAlwaysInlining, pass 49 of the Mandatory Diagnostic Passes stage, Swift 6.4.4); AGENTS.md "@inline(__always) is a hint; @inline(always) is a guarantee" -->

An inlinable function is not free to *add*: a rare path inlined into a hot function grows it, and can slow the inputs
that never take it. So inlining is chosen per function, measured both ways; Part II (["Rare paths stay out of
line"](OPTIMIZATION.md#rare-paths-stay-out-of-line)) has the DEFLATE case.
<!-- src: AGENTS.md "Rare paths stay out of line even when they're the thing being optimized" -->

### 4.3 Generics, specialization, and metadata

A generic function compiled once for all types must work without knowing a type's size or how to copy it. It receives
**type metadata** and **witness tables** (per-type tables of function pointers for protocol requirements) and calls
through them: slow, and opaque to the optimizer. Specialization ([section 4.1](#41-the-pipeline-sil-then-llvm)) makes a
copy for the concrete type, in which the metadata calls become direct operations or disappear. It happens when the
generic function's body is visible (in the same module, or from another module through `@inlinable`) and the call site
knows the type. Otherwise the unspecialized fallback runs, with calls through metadata.
<!-- src: general background; Bytes/OPTIMIZATION.md (old) §13 glossary "Value witness table"; AGENTS.md "Byte-only formats use AlignedBytesReader" ("Check new ones with Tools/calls … --callee metadata") -->

The Swift project's tips say the same: the compiler emits one block of code that works for any `T`, taking "a table of
function pointers and a box containing `T`"; with optimizations on, if the generic function's definition is visible and
the concrete type is known, it emits a specialized version, and the standard library's definitions are visible in every
module
([OptimizationTips.rst](https://github.com/swiftlang/swift/blob/main/docs/OptimizationTips.rst), "Generics").
<!-- src: https://github.com/swiftlang/swift/blob/main/docs/OptimizationTips.rst "Generics" and "Advice: Put generic declarations in the same module where they are used" -->

An example makes the three cases visible: one generic function, called with two element types, and the same function
reached only through a public generic entry point.

```swift
@inline(never)
func total<T: FixedWidthInteger & UnsignedInteger>(_ xs: Span<T>) -> Int {
    var t = 0
    for i in 0..<xs.count { t &+= Int(truncatingIfNeeded: xs[i]) }
    return t
}
public func totalBytes(_ s: Span<UInt8>) -> Int { total(s) }
public func totalWords(_ s: Span<UInt16>) -> Int { total(s) }
```

`-emit-sil -O` shows one generic function and two specializations (`Tg5` again):

```sil
sil hidden [noinline] @$s5Probe5totalySis4SpanVyxGs17FixedWidthIntegerRzSURzlF            : <T where T : FixedWidthInteger, T : UnsignedInteger> (@guaranteed Span<T>) -> Int
sil shared [noinline] @$s5Probe5totalySis4SpanVyxGs17FixedWidthIntegerRzSURzlFs5UInt8V_Tg5  : (@guaranteed Span<UInt8>) -> Int
sil shared [noinline] @$s5Probe5totalySis4SpanVyxGs17FixedWidthIntegerRzSURzlFs6UInt16V_Tg5 : (@guaranteed Span<UInt16>) -> Int

// in the generic one, the element is copied into a temporary of unknown size, and read through a witness table
// (the witness lookup itself was hoisted out of the loop):
  %17 = witness_method $T, #BinaryInteger._lowWord!getter
  ...
  %32 = alloc_stack [lexical] $T
  copy_addr %31 to [init] %32
  %34 = apply %17<T>(%32)
  destroy_addr %32

// in the UInt8 specialization, the same step is two instructions:
  %36 = load %35                                           // a byte
  %37 = builtin "zextOrBitCast_Int8_Int64"(%36)            // widen it
```
<!-- src: probe generic.swift, `xcrun swiftc -module-name Probe -O -emit-sil -parse-as-library` (Swift 6.4.4); the UInt16 copy uses zextOrBitCast_Int16_Int64 -->

The SIL type of the generic one has `<T where …>` and its body calls through `witness_method`; the specializations
have concrete types and `builtin`s only. Each specialization is compiled and optimized on its own, so each gets its own
loop shape (the element width differs). The cost is code size: in the object file (`nm` symbol addresses) the `UInt8`
copy is 512 bytes, the `UInt16` copy 432 bytes, and the generic fallback 204 bytes.
<!-- src: probe generic.swift, `-c` object, symbol address differences from `xcrun nm --defined-only` (totalUInt8 Tg5 0x0–0x200, UInt16 Tg5 0x200–0x3b0, generic 0x3b0–0x47c) -->

Visibility across modules is a pipeline fact too. The `SerializeSILPass` stage of the high-level optimizer is where the
bodies that other modules may inline and specialize (`@inlinable` functions) are written into the module's interface;
a generic function without `@inlinable` keeps its body private, so a client module can only call the unspecialized
entry point. The next example is a public generic function over a protocol, `sumGeneric<R: Reader>`, not `@inlinable`,
with a second function in the same module that calls it with a known type, so both forms are in one object file:

```asm
; sumGeneric<R: Reader>(_:_:)   the fallback: x2 = metadata for R, x3 = witness table for Reader
; In the loop x0 = the current index, x23 = the running total, x22 = the count, x21 = the metadata for R (copied from
; x2), x19 = the witness table (copied from x3), and x24 = the address of byte(at:) taken from that table.
; Notation: <loop> is a label; b.ne reads the flags set by the cmp above it; "w0, uxtb" is the low byte of w0,
; zero-extended, as the operand of the add.
<loop>:
  add   x25, x0, #1             ; next index (x0 + 1)
  mov   x1, x21                 ; metadata for R, as the second argument
  mov   x2, x19                 ; witness table, as the third argument
  blr   x24                     ; call Reader.byte(at:) THROUGH the witness table (x24 = [x3, #8])
  add   x23, x23, w0, uxtb      ; total += byte (the call returned it in w0)
  mov   x0, x25                 ; the next index becomes the first argument of the next call
  cmp   x22, x25                ; compare the count with the next index, setting the flags
  b.ne  <loop>                  ; 8 instructions and one indirect call per element

; the specialization for ArrayReader (suffix …AA05ArrayD0V_Tg5), called from the same-module caller
  ...                           ; byte(at:) inlined, one bounds check before the loop (cmp x1, x8 ; b.hi trap),
<main>: ldp q28, q29, [x8, #-0x10] ; then the same vectorized loop as the Span example: 32 bytes per iteration
```
<!-- src: probe arc.swift (sumGeneric, sumArrayReader), `xcrun swiftc -O -module-name Probe -parse-as-library -c` and `xcrun objdump -d -r --no-show-raw-insn --symbolize-operands --disassemble-symbols=…` (Swift 6.4.4); both symbols are in the same object: nm shows `…sumGenericySix_SitAA6ReaderRzlF` and `…AA05ArrayD0V_Tg5` -->

The unspecialized loop cannot vectorize (an indirect call per element), cannot hoist the bounds check, and cannot keep
anything in registers across the call. The specialized one inlined `byte(at:)`, proved the check once, and vectorized.
Same source, same compiler: the difference is whether the optimizer could see the type.

<!-- viz: found-swift-specialize -->
| Version | Where the element read goes | Loop | Code size |
|---|---|---|---|
| Generic `total<T>` | Copy into a temporary of unknown size, `witness_method` call for `_lowWord`, destroy | Calls per element | 204 bytes |
| `total<UInt8>` (`Tg5`) | `load`, `zextOrBitCast_Int8_Int64` | Vectorized | 512 bytes |
| `total<UInt16>` (`Tg5`) | `load`, `zextOrBitCast_Int16_Int64` | Vectorized | 432 bytes |
| `sumGeneric<R>` fallback (`Reader`) | `blr` through the witness table | 8 instructions and one indirect call per element | |
| `sumGeneric<ArrayReader>` (`Tg5`) | Inlined | Vectorized, one check before the loop | |
<!-- /viz -->

This is why Bytes' cursors are generic over a mode: `GenericBytesReader<Mode>` with `BitAddressable` and `ByteAligned`
modes. After specialization, the byte-aligned mode's bit offset is the constant 0 and every test of it folds. An
out-of-line helper on the cursor that is not constrained to one mode stays generic and takes type metadata at every
call, so such helpers belong in the `BitAddressable`-constrained extensions. Searching the disassembly (`xcrun objdump
-d -r`) for calls to type metadata accessors finds the ones that slip.
<!-- src: AGENTS.md "Byte-only formats use AlignedBytesReader and AlignedBytesWriter" ("Out-of-line helpers on the cursors belong in the BitAddressable-constrained extensions, so they aren't generic. Check new ones with Tools/calls … --callee metadata"); Bytes/Benchmarks/RESULTS.md line 843, 850 -->

**How a body reaches another module.** `@inlinable` writes the body into the module's interface, as above, and the
library still compiles its own copy too. `@export(implementation)` (Swift 6.3; close to `@_alwaysEmitIntoClient`) gives
clients the same body and the library no copy. For generic code that matters: the library's unspecialized generic copies
survive `-dead_strip` in executables, and marking Bytes' generic declarations `@export(implementation)` rather than
`@inlinable` takes 9.6–20.3% off the `__text` of each benchmark binary, with the same instruction counts (and LEB128's
read runs 8.7% fewer: with `@inlinable`, an `@usableFromInline` helper is a thunk to a copy that exists only because the
library emits the generic caller). On an internal stored property it replaces `@usableFromInline` and drops the
accessors nothing uses. Bytes' rule is generic code and stored properties `@export(implementation)`, non-generic code
`@inlinable`: on non-generic code that isn't inlined, `@export(implementation)` compiles one copy per client module,
each a little differently (Base64 on 40-byte inputs moves ±0.6%). It also refuses what `@inlinable` allows (partially
consuming a non-frozen `@usableFromInline` type), and on a type it does nothing. Inside an internal or `package` type,
members keep `@inlinable` and `@usableFromInline`: a 6.5-dev compiler fails SIL verification on an
`@export(implementation)` member of a non-public type under `-enable-testing`, which every debug build passes
(swiftlang/swift#90225). `@export(interface)` is for public API only and changed nothing on helpers already out of line.
So use `@export(implementation)` where the library's own copy is waste (generic code and stored properties of public
types), and `@inlinable` where clients may as well call that copy.
<!-- src: LESSONS.md "A benchmark pass on the M3 Ultra" (`@export` and cross-module optimization; "Not inside an internal or `package` type"; Swift 6.4.4); Bytes/Benchmarks/RESULTS.md (`__text` 2,854,096 → 2,471,144 B, 1,769,740 → 1,411,176, 3,887,784 → 3,512,800 for the `@export` step alone: 613 declarations, 78 of them then back to `@inlinable`/`@usableFromInline`); Bytes/Benchmarks/RESULTS.md (2026-12-05: LEB128 2.19 M → 1.99 M, −8.7%); AGENTS.md "Swift style" (`@export(implementation)`); SE-0497 (Implemented in Swift 6.3) -->

**What reaches a client with no mark.** SwiftPM's release builds are whole-module and use the driver's default
cross-module optimization, which carries small public and `@usableFromInline` bodies, the synthesized `==` of public
enums, and small getters to clients unmarked. It is load-bearing: with it off (`-disable-cmo`), Bytes' bit-reading
benchmarks are 267% slower. A mark matters only for what it doesn't carry, generics and large bodies. Three bigger
switches lose: `-cross-module-optimization` (it breaks linking swift-argument-parser's conformance descriptor in
package-benchmark's tool, and on library targets alone its 14% gain on CRC-32 of 64 bytes is available from `@inlinable`
wrappers over an `@usableFromInline` `_update`); full LTO (Bytes' benchmarks 50–200% slower, `__text` 7–9% larger); and
one LLVM module per Swift module, where LLVM inlines two of Brotli's decode functions into their caller (8% slower
decoding). A hot callee that must stay out of line says `@inline(never)`: the file split isn't a promise.
<!-- src: LESSONS.md "A benchmark pass on the M3 Ultra" (Default CMO is load-bearing; Rejected); Bytes/Benchmarks/RESULTS.md (2026-12-05) -->

Standard-library generics can also fail to inline. `SIMD8<UInt16>(truncatingIfNeeded:)` in our LZBITMAP decoder is
inlined while it is the module's only user; once the LZFSE and LZVN encoders in the same module use SIMD conversions
too, it stays a call (6 per 16 groups), and decoding runs 12–15% more instructions with no change to the decoder. So
Bytes widens with a byte zip and narrows with `_lowBytes` instead.
<!-- src: AGENTS.md "Generic standard-library SIMD conversions are inlined only while they have few callers" -->

**Existentials.** A value of type `any P` is an **existential**: a box holding a value of unknown type plus the witness
table for `P`. Calls through it are dynamic and the box may allocate. Bytes' cursor design avoids them: "no class, no
buffer, no existential".
<!-- src: Bytes/OPTIMIZATION.md (old) §3 "A small struct of plain values" (no class, no buffer, no existential) -->

A function `sumExistential(_ r: any Reader, _ n: Int)` makes the box visible. In MemoryLayout terms an `any Reader` is
40 bytes: a three-word inline buffer for small values (larger values are boxed on the heap), the type's metadata, and
the witness table. Each element costs a call to open the box and then the indirect call:

```asm
; sumExistential(_:_:)  x21 = the existential's address
; Notation: <loop> is a label; [x21, #0x18] is the address x21 + 24; ldp loads two registers from consecutive words.
<loop>:
  ldp   x23, x24, [x21, #0x18]      ; x23 = type metadata, x24 = witness table (words 3 and 4 of the 40 bytes)
  mov   x0, x21                     ; first argument: the box's address
  mov   x1, x23                     ; second argument: the type metadata
  bl    ___swift_project_boxed_opaque_existential_1   ; find the value inside the box (a call per element)
  ...                               ; (code omitted: set up the call's arguments)
  ldr   x8, [x24, #0x8]             ; the witness for byte(at:): the second word of the witness table
  blr   x8                          ; call it (an indirect call: the address is in x8)
```
<!-- src: probe arc.swift (sumExistential), objdump (Swift 6.4.4); 40-byte size from probe layout.swift (MemoryLayout<any Reader>: size 40, stride 40, alignment 8) -->

Generic code can be specialized into direct code; existential code cannot, short of the compiler proving the dynamic
type (`ExistentialSpecializer` in the pass list attempts it for arguments). A generic parameter `some P` or `<R: P>`
costs nothing at run time once specialized; `any P` costs a call per use.

**Devirtualization.** A method call on a class instance is dynamic by default: the call loads the method from the
class's table of methods (its **vtable**) and calls it indirectly, which blocks inlining. The `Devirtualizer` pass turns
the call into a direct one when it can prove which method runs; `final` (or a `private` method, or whole-module
optimization seeing no subclass) gives it that proof
([OptimizationTips.rst](https://github.com/swiftlang/swift/blob/main/docs/OptimizationTips.rst), "Reducing Dynamic
Dispatch"). Take two identical classes, one `public` and open to subclassing and one `public final`:

```asm
; callOpen(_ o: Open) -> Int  { o.width() }       x0 = the object
; Notation: [x8, #0x58] is the address x8 + 88 (an immediate offset); the result of a call comes back in x0.
  ldr   x8, [x0]              ; the object's first word: its class metadata
  ldr   x8, [x8, #0x58]       ; the vtable slot for width(): x8 now holds the method's address
  mov   x20, x0               ; self goes in x20 (Swift's context register)
  blr   x8                    ; indirect call (to the address in x8); the body stays opaque to the caller

; callClosed(_ c: Closed) -> Int  { c.width() }
  mov   w0, #0x4              ; direct, inlined, folded to the constant 4 (w0 is the low half of x0, the result)
  ret                         ; return to the caller
```
<!-- src: probe dispatch.swift, `xcrun swiftc -O -module-name Probe -parse-as-library -c` and objdump (Swift 6.4.4); the vtable offset 0x58 is this class layout's; https://github.com/swiftlang/swift/blob/main/docs/OptimizationTips.rst "Reducing Dynamic Dispatch", "Advice: Use 'final' when you know the declaration does not need to be overridden" -->

A struct has no such table: its methods are always direct calls, which is one more reason Bytes' cursors are structs.

### 4.4 Reference counting (ARC)

Classes (and closures that capture, and arrays' storage) are reference counted: copying a reference **retains** (adds
one to its count) and dropping it **releases** (subtracts one, freeing at zero). These are runtime calls
(`swift_retain`, `swift_release`) that update the count with atomic operations (indivisible, so that threads can share
an object), costly in any loop that makes them. SIL has passes that remove pairs. A `swift_retain` or `swift_release` in
a hot loop's disassembly means one survived.
<!-- src: AGENTS.md "Workflow" step 4 ("If something is called that shouldn't be (retain/release, outlined destroy, swift_task_switch, unspecialized generics): Tools/calls, then Tools/sil-trace"); mechanism is general background -->

SILGen writes every copy of a reference as a `copy_value` (a retain) and every end of life as a `destroy_value` (a
release), and leaves the optimizer to delete the ones that cancel. The passes that do it are `ARCSequenceOpts` (finds a
retain and a release of the same object with nothing in between that can observe the count), `ReleaseHoisting`,
`RetainSinking`, `CopyPropagation`, and `SemanticARCOpts`, which remove or move them
([ARCOptimization.md](https://github.com/swiftlang/swift/blob/main/docs/SIL/ARCOptimization.md), "ARC Sequence
Optimization"). A parameter passed `@guaranteed` is borrowed: the caller keeps the value alive for the call, so the
callee needs no retain for it, and every function in the examples above takes its arguments that way
([Ownership.md](https://github.com/swiftlang/swift/blob/main/docs/SIL/Ownership.md)). Whatever survives SIL is
lowered to `swift_retain` and `swift_release` calls, and Swift's LLVM passes (`SwiftARCOptPass`, `SwiftARCContractPass`)
get a last go.
<!-- src: https://github.com/swiftlang/swift/blob/main/docs/SIL/ARCOptimization.md "Reference Counting Instructions", "ARC Sequence Optimization"; https://github.com/swiftlang/swift/blob/main/docs/SIL/Ownership.md (guaranteed ownership); pass names from the probe's pass lists (HighLevel stage, LLVM run list); `(@guaranteed …)` in the probes' SIL signatures -->

Pairing retains and releases is sound only where nothing in between can observe the count, which is why a call to an
unknown function between them (a closure, a witness-table call) keeps the pair alive.

Three functions show the range, from everything removed to a retain that must stay (compiled with `-O`):

```swift
public final class Node { public let value: Int; public let next: Node?; … }
public func sumArray(_ a: [UInt8]) -> Int { var t = 0; for b in a { t &+= Int(b) }; return t }
public func walk(_ n: Node?) -> Int { var t = 0; var cur = n; while let c = cur { t &+= c.value; cur = c.next }; return t }
public func keep(_ n: Node, _ a: inout [Node]) { a.append(n) }
```

| Function | Owned copies in raw SIL (`copy_value`, `load [copy]`) | Reference-count calls in the `-O` assembly |
|---|---|---|
| `sumArray` | 1 (the array copied to make an iterator) | 0: the loop reads through the borrowed array, and LLVM vectorizes it |
| `walk` | 3 (`n` copied into `cur`; a copy of `cur` at each loop test; a copy of `c.next`) | 1 `swift_retain` before the loop, then 1 `swift_retain` and 1 `swift_release` **per node** |
| `keep` | 1 (`n` copied to be stored) | 1 `swift_unknownObjectRetain`: the array now owns a reference, so the retain is required |
<!-- src: probe arc2.swift: owned copies counted by grep in the -emit-silgen output (sumArray: copy_value %13; walk: copy_value %13, load [copy] %17, %38; keep: copy_value %4); call counts read from `xcrun objdump -dr` of the `-O` object (walk: bl swift_retain before the loop, swift_retain + swift_release in the loop; keep: bl _swift_unknownObjectRetain; sumArray: none) (Swift 6.4.4) -->

The optimized SIL of `walk` shows what the optimizer could not remove. `cur` is a variable holding an owned
reference, and each step stores a new one (`retain_value %21`) and drops the old one (`release_value %8`):

```sil
bb2(%11 : $Node):                                  // loop body, %11 = c
  %15 = load %14                                   // c.value        (a plain load: the class is `let`-immutable)
  %21 = load %20                                   // c.next         (a reference)
  retain_value %21                                 // the new cur is a second owner
  release_value %8                                 // the old cur is dropped
  br bb1(%18, %21)
```

Two atomic read-modify-write operations per element is the cost the pass cannot hide: the list's links are references,
so walking it means taking and dropping references. The remedy is in the design: indices into one array instead of a
chain of objects, or values that hold no references. `sumArray` shows the other side: `for b in a` borrows the array, so
nothing is retained, and the loop is as fast as a loop over a `Span`.

<!-- viz: found-swift-arc -->
| Function | Raw SIL | Optimized SIL | Assembly runtime calls |
|---|---|---|---|
| `sumArray` | `copy_value %0` of the array | none | none |
| `walk` | `copy_value`, `load [copy]` ×2 | `retain_value %0` before the loop; `retain_value %21`, `release_value %8` per node | `swift_retain` before the loop; `swift_retain` and `swift_release` per node |
| `keep` | `copy_value %0` | `strong_retain %41` | `swift_unknownObjectRetain` |
<!-- /viz -->

Two examples show runtime calls that even simple class code makes. The first reads a stored property of a `final class`
instance:

```swift
public final class Node { public var next: Node?; public let value: Int; init(_ v: Int) { value = v } }
func second(_ n: Node) -> Int { n.next?.value ?? 0 }
```

```asm
; second(_:)    x0 = the Node
; Notation: [sp, #0x20] is the stack address sp + 32 (sp does not change); <L1> and <L2> are labels.
; The first four lines are the same frame setup as in the bumpTwice listing in section 3.5.
  sub   sp, sp, #0x40                   ; a stack frame, because the function makes a call...
  stp   x20, x19, [sp, #0x20]           ; (saving registers)
  stp   x29, x30, [sp, #0x30]           ; (saving the frame pointer and return address)
  add   x29, sp, #0x30                  ; set the frame pointer
  mov   x19, x0                         ; keep the object across the call
  add   x0, x0, #0x10                   ; x0 = address of the `next` field (the first argument)
  add   x1, sp, #0x8                    ; x1 = scratch space for the access record
  mov   x2, #0x0                        ; x2 = 0: "read access"
  mov   x3, #0x0                        ; x3 = 0 (the fourth argument)
  bl    <relocation: swift_beginAccess> ; ...the DYNAMIC EXCLUSIVITY CHECK: is anyone else modifying `next` right now?
  ldr   x8, [x19, #0x10]                ; load `next` from the address x19 + 16
  cbz   x8, <L1>                        ; nil (zero)? then go to <L1>
  ldr   x0, [x8, #0x18]                 ; load next.value (x8 + 24) into x0, the result
  b     <L2>                            ; jump to the shared exit (not shown)
```

<!-- src: scratchpad probe d.swift `second`; relocation names from xcrun objdump -dr d.o (swift_beginAccess) -->

The call is **exclusivity enforcement**: Swift checks at run time that a class property is not read while being
modified. It also shows the cost of a class property in a hot loop: a runtime call where a struct field would be a load.
The second example, which pushes an object into an array, calls `swift_unknownObjectRetain` (the array then holds a
reference) and the array's append machinery.
<!-- src: scratchpad probe d.swift `keep` (relocations: swift_unknownObjectRetain, specialized Array._appendElementAssumeUniqueAndCapacity) -->

Exclusivity enforcement is chosen per access. For a local variable the compiler can prove no overlap, so the access is
`[static]` and costs nothing (the `begin_access [modify] [static]` in the canonical SIL above, removed later by
`AccessMarkerElimination`); for a class property it cannot, so the access is `[dynamic]` and calls `swift_beginAccess`;
`AccessEnforcementOpts` merges or removes dynamic checks it can prove redundant
([SILMemoryAccess.md](https://github.com/swiftlang/swift/blob/main/docs/SIL/SILMemoryAccess.md)). A last example puts
the two side by side: the same loop over a `final class` cursor and a `struct` cursor passed `inout`. The class version
calls `swift_beginAccess` twice before the loop (once for each property, the per-iteration checks having been merged)
and keeps `position` in the object, storing it on every pass of its scalar tail (`str x10, [x19]`); the struct version
has no runtime call and stores `position` once, after the loop (`str x9, [x0, #0x8]`).
<!-- src: probe arc.swift (sumClass, sumStruct), `xcrun objdump -dr` (Swift 6.4.4): sumClass has two `bl _swift_beginAccess` (x2 = 0 read of `bytes`, x2 = 1 modify of `position`) before the loop and `str x10, [x19]` in its scalar loop; sumStruct has none and `str x9, [x0, #0x8]` after the loop; https://github.com/swiftlang/swift/blob/main/docs/SIL/SILMemoryAccess.md -->

The remedy is in the design. Bytes' cursors are structs of plain values (a `RawSpan`, the untyped span of bytes; a byte
offset; a bit offset; a bit order: 40 bytes), and parsed values are views of the input, so there is nothing to retain.
The packet views in our MQTT 5 library parse 8.6x faster than conventional parsing into `[UInt8]` and `String` on one
core, and 18.6x on all cores, where the conventional code's allocations contend for the allocator.
<!-- src: Bytes/OPTIMIZATION.md (old) §3 "A small struct of plain values" (40 bytes); MQTT/Benchmarks/RESULTS.md 2026-11-19 "The views against the conventional code" (8.6x one core, 18.6x all cores on the M3; supersedes the older 5.5x / 11x) and "Interpretation" (the Current section attributes the poor scaling to the allocator) -->

**Value witnesses and resilience.** A struct that contains a resilient field (one whose layout the compiler cannot see,
such as `Date?` from a framework) is copied through its type's value-witness functions (the per-type functions that
copy, move, and destroy a value; `swift_cvw_initWithCopyImpl` in profiles) instead of with a `memcpy`. Jobs that are
queued, sorted, and handed between tasks are cheaper as final classes.
<!-- src: AGENTS.md "Payload structs with resilient fields (`Date?`) copy through value witnesses" -->
Likewise, a `~Escapable` struct (a type whose values cannot outlive what they borrow; Part I, ["`~Escapable`: the
compiler checks the lifetime"](OPTIMIZATION.md#escapable-the-compiler-checks-the-lifetime)) with more than 6 leaf fields
is destroyed at `-O` even when every field is trivial; from another module, the destroy is an indirect call to a no-op
through the type's value witness table, costing 2.5–3% of MQTT's per-packet time.
<!-- src: Bytes/OPTIMIZATION.md (old) §12 table row "~Escapable structs with more than 6 leaf fields" -->

An `outlined destroy` or `outlined copy` in a profile is the compiler's out-of-line helper for copying or destroying a
compound value; like the above, it signals values the optimizer could not keep in registers.
<!-- src: AGENTS.md "Workflow" step 4 (outlined destroy named among things to chase); Bytes/OPTIMIZATION.md (old) §11 "Big enums are expensive to pass around" ("each test of its case calls an outlined ... get tag function") -->

Big enums show the same effect: MQTT's `MQTTPacket` enum is 153 bytes, too big for registers, so it is returned through
a pointer, and testing its case calls an out-of-line "get tag" function. Giving each packet type its own
`init(parsing:)` and `write(to:)`, dispatched once on the frame's type, raised encoding throughput 68% and parsing
throughput 58%.
<!-- src: Bytes/OPTIMIZATION.md (old) §11 "Big enums are expensive to pass around"; AGENTS.md "Enums" -->

### 4.5 Lazy globals: `swift_once`

A `static let` or a global is initialized **lazily**: every use checks a once-token inline and, until the token says
done, calls `swift_once`, which runs the initializer the first time. If the compiler can evaluate the initializer at
compile time (a literal), the value is stored statically and no check remains. A probe makes both visible:

```swift
public struct Table { public static let squares: [Int] = (0..<256).map { $0 * $0 } }   // computed: lazy
public struct Tag   { public static let magic: UInt32 = 0x504B0102 }                   // literal: static
```

```asm
; Table.squares[i & 255]       x0 = i; x9 = the index (i & 255), computed in the omitted code
; Notation: <L0>, <L1>, <L3> are labels; b.ne and b.hs read the flags set by the cmn or cmp just above them;
; "x9, lsl #3" shifts x9 left by 3 (times 8) before the add. The "..." at the start of one line stands for omitted code.
  adrp  x8, <the once-token page>       ; x8 = address of the "has it been initialized" token
  ldr   x8, [x8]                        ; load the token
  cmn   x8, #0x1                        ; compare with -1 ("done"): cmn adds, so the sum is zero when x8 is -1
  b.ne  <L1>                            ; not done yet: go call swift_once, which runs the initializer
<L0>:
  ... ldr x10, [x8, #0x10]              ; load the array's count (x8 points at the array)
  cmp   x9, x10                         ; index in range? (the array bounds check)
  b.hs  <L3>                            ; index >= count (unsigned): trap
  add   x8, x8, x9, lsl #3              ; address = base + index*8
  ldr   x0, [x8, #0x20]                 ; load the element (the elements start 0x20 into the array object)

; Tag.magic
; w0 is the low 32 bits of x0, the result register. lsl #16 shifts the constant left 16 bits first.
  mov   w0, #0x102                      ; 0x504B0102 as two instructions: the constant is in the code
  movk  w0, #0x504b, lsl #16            ; (move-keep: put 0x504B into the upper half-word)
  ret                                   ; no check, no load
```

<!-- src: scratchpad probe d.swift `square` and `magic` (relocation _swift_once in square) -->

Only computed initializers are lazy: literal `static let` arrays and `InlineArray`s are statically initialized with no
`swift_once` (`nm` shows no once token, and `xcrun objdump -d -r` shows no call to `swift_once`).
<!-- src: AGENTS.md "Literal `static let` arrays and `InlineArray`s are statically initialized" -->

The pass list has a SIL pass named `InitializeStaticGlobals` near the end of the mandatory stage, which is where a
literal initializer can be turned into statically initialized data; the literal case above produces no once-token. The
lazy case stays a check because the initializer runs arbitrary code (here, a `map`), and Swift promises it runs once and
on demand.
<!-- src: probe pass-name list (pass 43: InitializeStaticGlobals in the Mandatory Diagnostic Passes stage, Swift 6.4.4); that it is the pass responsible is inferred from its name and the probe above (literal: no once-token) -->

The cost shows in measurements. An initializer that the compile-time evaluator can't fold costs zip-record parsing 41%
more instructions, and a lazy global read inside a measured loop makes a benchmark bimodal (78 K or 104 K instructions
per iteration). Removing a lazy global can also cost: with CRC-32's tables written as literals, 64-byte checksums run
10.7% more instructions unless the inner update is kept out of line. Part II (["Technique 6: no lazy globals on the hot
path"](OPTIMIZATION.md#technique-6-no-lazy-globals-on-the-hot-path) and ["No lazy globals inside a measured
loop"](OPTIMIZATION.md#no-lazy-globals-inside-a-measured-loop)) has the details.
<!-- src: Bytes/OPTIMIZATION.md (old) §11 "Write constants as literals" (41%); AGENTS.md "No lazy globals inside a measured loop" (78 K / 104 K); AGENTS.md "A table that becomes a compile-time constant can make LLVM rematerialize its address in the loop" (+10.7%) -->

For a few tens of milliseconds after first use, libdispatch doesn't yet mark the token done (it stores a generation
until a quiescent counter moves), so each check calls `swift_once` and then `dispatch_once_f`, about 36 instructions.
That is why a lazy global in a measured loop looks like a regression that moves with load.
<!-- src: Tools/README.md "No lazy globals inside a measured loop" (~36 instructions; tens of milliseconds) -->

### 4.6 Bounds checks and overflow checks

Swift checks array and span indices and traps on integer overflow. Each check is a compare and a well-predicted branch
([section 3.4](#34-compare-branch-and-select)), cheap on its own, but two things make them costly in hot code. A failing
check is an *early exit*, which blocks vectorization ([section 2.1](#21-what-simd-is)). And the checks that the
optimizer cannot merge add up.
<!-- src: Bytes/OPTIMIZATION.md (old) §6 intro -->

In SIL a check is a `cond_fail` (trap if the condition holds) or a call like `Span._checkIndex`. The worked example
showed a check's whole life: SILGen emits it as a call, inlining turns part of it into `cond_fail`s, `BoundsCheckOpts`
proves the index in range from the loop's own bounds, and LLVM folds the one test left. It folds because the loop runs
`0..<s.count` over the same span. The same function with an index the loop does not control keeps its check, and then
the check blocks the vectorizer. Here the index comes from a second span (`gather`):

```swift
public func gather(_ s: Span<UInt8>, _ idx: Span<Int>) -> UInt32 {
    var total: UInt32 = 0
    for i in 0..<idx.count { total &+= UInt32(s[idx[i]]) }     // idx[i] is not known to be < s.count
    return total
}
```

LLVM's remark for that loop: `loop not vectorized: Cannot vectorize early exit loop with reductions or recurrences`.
The check on `s[idx[i]]` can fail on any iteration, which makes the loop exit early, and an early-exit loop that also
accumulates a total (a reduction) is not something the vectorizer handles. The loop of the worked example (`sumAll`)
reports `vectorized loop (vectorization width: 16, interleaved count: 4)`.
<!-- src: probe remarks.swift, `-save-optimization-record=yaml -save-optimization-record-path … -save-optimization-record-passes loop-vectorize` (Swift 6.4.4): sumAll Passed/Vectorized (VectorizationFactor 16, InterleaveCount 4); gather Analysis/RecurrencesInEarlyExitLoop "Cannot vectorize early exit loop with reductions or recurrences" -->

`&+`, `&-`, `&*` are the **wrapping** operators: they never trap, and compile to the bare instruction (the `overflow`
and `wrap` example in [section 3.4](#34-compare-branch-and-select): `adds`+`b.vs`+`brk` against one `add`). Bytes'
cursor arithmetic uses them where overflow is impossible by construction.
<!-- src: scratchpad probe d.swift; Bytes/OPTIMIZATION.md (old) §6 ("with wrapping arithmetic (&-) because the cursor knows it can't overflow") -->

The Swift project's own tips give the same advice: use wrapping arithmetic "when you can prove that overflow cannot
occur", and note that `&+` is fully defined (the result wraps)
([OptimizationTips.rst](https://github.com/swiftlang/swift/blob/main/docs/OptimizationTips.rst), "Wrapping operations").
In the worked example it is the difference between `uadd_with_overflow_Int32` with its trap flag off (the loop above)
and a `cond_fail "arithmetic overflow"` after every add.
<!-- src: https://github.com/swiftlang/swift/blob/main/docs/OptimizationTips.rst "Wrapping operations"; probe sum.swift SIL (flag %19 = integer_literal $Builtin.Int1, 0) -->

Wrapping is also how a check itself goes wrong. `count + overrun <= room` guards unchecked moves only while the sum
cannot wrap: for a `count` near `Int.max` the signed sum wraps negative, passes `<= room`, and the moves behind the
guard write past the buffer. `BytesWriter.copy(fromDistance:count:allowingOverrun:)` is a place where this matters, and
`offset + width
<= limit` has the same shape in bit fields and in `RawSpan.commonPrefixLength`. Two forms don't wrap: compare in
unsigned (a negative count becomes a huge number and fails), or subtract on the side that cannot go negative (`room -
count` with `room` known non-negative, the shape of the `subs` and `b.lo` in the `readBE32` listing below). Each costs
something, so each is measured: across Brotli decoding's millions of short copies, the extra instruction per copy adds
0.8–2.1% to the instruction count.
<!-- src: LESSONS.md "A benchmark pass on the M3 Ultra" (Bounds that wrapped); Bytes/Sources/Bytes/BytesWriter.swift (copy(fromDistance:count:allowingOverrun:) and its comment); Bytes/Benchmarks/RESULTS.md (+0.8–2.1%) -->

An index of a plain `Array` shows both a sign test and a count compare:

```asm
; func spanAt(_ s: [UInt8], _ i: Int) -> UInt8 { s[i] }     x0 = array object, x1 = i
; Notation: <L0> and <L1> are labels (here each labels a trap); b.hs reads the flags set by the cmp above it.
; [x0, #0x10] is the address x0 + 16. w0 is the low 32 bits of x0 (the byte result, zero-extended).
  tbnz  x1, #0x3f, <L0>                 ; test bit 63 of i: if it is set, i < 0, so jump to the trap
  ldr   x8, [x0, #0x10]                 ; the array's count (stored at offset 0x10 of the object)
  cmp   x1, x8                          ; compare i with the count
  b.hs  <L1>                            ; i >= count (unsigned: also catches negatives)? trap
  add   x8, x0, x1                      ; x8 = object address + i
  ldrb  w0, [x8, #0x20]                 ; load the byte at x8 + 32: the bytes start at offset 0x20
  ret                                   ; return the byte
<L0>: brk #0x1                          ; trap: negative index
<L1>: brk #0x1                          ; trap: index past the end
```

<!-- src: scratchpad probe a.swift `spanAt` -->

(The first test is redundant with the unsigned compare; the compiler emitted both for the array subscript.) A `RawSpan`
read at a byte offset has the same two ingredients, one compare for the range and the load itself. The function
`readBE32` (a big-endian `UInt32` at an offset of a `RawSpan`, the shape of a cursor's field read; compare the worked
example of [section 3.7](#37-a-worked-example-a-cursor-read)) compiles to:

```asm
; readBE32(_ s: RawSpan, _ offset: Int) -> UInt32      x0 = pointer, x1 = count, x2 = offset
; Notation: <trap> is a label; b.lo and b.lt read the flags set by the subs or cmp just above them; w8 is the low
; 32 bits of x8, so loading into w8 reads 4 bytes.
  subs  x8, x1, x2             ; x8 = count - offset, and set the flags from the result
  b.lo  <trap>                 ; the subtraction borrowed (unsigned lower): offset > count, out of range
  cmp   x8, #4                 ; at least 4 bytes left?
  b.lt  <trap>                 ; fewer than 4 (signed less than): trap
  ldr   w8, [x0, x2]           ; the unaligned 4-byte load from pointer + offset
  rev   w0, w8                 ; byte swap: big-endian to native, into w0 (the result)
  ret                          ; return to the caller
<trap>: brk #0x1               ; stop the program: the failed bounds check lands here
```
<!-- src: probe read.swift (readBE32 using RawSpan.unsafeLoadUnaligned(fromByteOffset:as:).bigEndian), `xcrun swiftc -O -S` (Swift 6.4.4) -->

Two compares guard one load and one byte swap, and `bigEndian` costs a single `rev`. Part II (["Remove the checks the
compiler cannot prove away"](OPTIMIZATION.md#2-remove-the-checks-the-compiler-cannot-prove-away)) shows how Bytes
removes them: a loop over typed spans leaves one check per span; `assume` states an invariant the cursor maintains; a
count check is a single unsigned compare (`UInt(bitPattern: n) <= UInt(bitPattern: remaining)`).
<!-- src: Bytes/OPTIMIZATION.md (old) §6; AGENTS.md "A count check is one unsigned compare" -->

**`assume`, `likely`, `unlikely`.** Bytes has wrappers over compiler builtins: `assume(_:)` (internal) tells the
optimizer a condition holds ("Unchecked: if `condition` is false, behavior is undefined"), and `likely`/`unlikely`
(public, so the codecs in BytesCompression, our compression package, can use them) set a branch's weight. They are
`@_transparent` wrappers over `Builtin.assume_Int1` and `Builtin.int_expect_Int1`, which reach LLVM as `llvm.assume` and
`llvm.expect`; LLVM's `LowerExpectIntrinsicPass` turns the second into branch weights. `assume(_byteOffset <=
span.byteCount)` lets LLVM merge field checks. But hints can hurt: the fourth assumption, `_byteOffset >= 0`, is true
but deliberately left out, because it alone stops LLVM from vectorizing loops of single reads (14 GB/s against 113
GB/s). Without `likely`/`unlikely`, bit-field parsing takes 14% more instructions (787 K against 689 K).
<!-- src: Bytes/Sources/Bytes/Builtins.swift (assume: `@unsafe @usableFromInline @_transparent func assume`, internal; likely/unlikely: `@_transparent public func`; docs); Bytes/OPTIMIZATION.md (old) §6 ("14 against 113 GB/s") and §11 "Measure hints" (689 K → 787 K); llvm.assume and llvm.expect seen in the probe IR (sum.irgen.ll); LowerExpectIntrinsicPass run 5 in the probe's LLVM pass list -->

### 4.7 `unsafe` and strict memory safety

Bytes compiles most targets with Swift's **strict memory safety** (the `.strictMemorySafety()` build setting): the
compiler flags every use of an unsafe construct (a raw pointer, an unchecked load) unless it is marked with the `unsafe`
keyword. Our rule is that every `unsafe` expression carries a comment saying why it is safe. This confines
unchecked code to a few functions, each behind the cursor's own check, instead of scattering it.
<!-- src: Bytes/Package.swift lines 21 (strictSettings uses .strictMemorySafety()); AGENTS.md "Swift style here" ("every unsafe expression with a comment saying why it's safe"); Bytes/OPTIMIZATION.md (old) §6 ("the unchecked accesses stay, confined to a few functions") -->

`unsafe` is a compile-time marker: it changes no machine code. What it changes is where the checks in the previous
section stand. A safe accessor (`Span` subscript) carries a check that the optimizer must prove away or leave in place;
an unsafe accessor (`unsafeLoadUnaligned`, a pointer load) carries none, and whoever writes the access takes on the
proof. The pairing that works in Bytes is one check at the boundary (the cursor's count compare) and unchecked loads
behind it.

Checked cursor reads cost 24% more instructions than unchecked ones for field parsing and 2–8x for odd widths, and they
stop bulk loops from vectorizing; the standard library's span bounds check needs `offset >= 0`, which the cursor
deliberately does not assume, so it stays a second check.
<!-- src: Bytes/OPTIMIZATION.md (old) §6 "When the standard library's safe accessors cost too much" -->

### 4.8 Typed throws and error boxing

A function that `throws` (untyped) can throw any error, so the error travels as an `any Error` box and creating one
allocates (`swift_allocError`). **Typed throws** (`throws(BytesError)`) says exactly which error, so it can travel as a
plain value. Two functions show the difference at the throw site:

```swift
enum E: Error { case bad }
func check(_ x: Int) throws(E) -> Int    { if x < 0 { throw .bad }; return x }   // typed
func checkAny(_ x: Int) throws -> Int    { if x < 0 { throw E.bad }; return x }  // untyped
```

The untyped version's throw path calls `swift_allocError` (a heap allocation to box the error) and `swift_willThrow`.
The typed version calls `swift_willThrowTypedImpl` instead (after an OS-version availability check,
`_stdlib_isOSVersionAtLeastOrVariantVersionAtLeast`) and allocates nothing. The success path of both is the same two
instructions (`tbnz`, `ret`).
<!-- src: scratchpad probe d.swift `check` and `checkAny`, relocations from xcrun objdump -dr (check: _stdlib_isOSVersionAtLeastOrVariantVersionAtLeast, _swift_willThrowTypedImpl; checkAny: _swift_allocError, _swift_willThrow); the availability-check overhead matches Bytes/OPTIMIZATION.md (old) §12 table row "Typed-throw sites check OS availability" -->

Two traps. A `do { } catch` around a typed-throws call boxes the error (`swift_allocError`) unless it is written
`do throws(E) { }`. And an unannotated closure `{ x in … }` passed to a generic `throws(E)` parameter is inferred as
`throws(any Error)` (Swift 6.4, without the `FullTypedThrows` feature). Such a closure is not inlined into Bytes' array
builder: the writer goes through memory, at 3% more instructions. Annotated `{ (x) throws(BytesError) in … }`, it is
inlined.
<!-- src: AGENTS.md "Typed throws: do { } catch ... boxes the error"; AGENTS.md "Closures passed to a generic throws(E) parameter" -->

### 4.9 Function merging, and benchmarks that lie

LLVM merges functions whose code is identical, and in Swift's pipeline also functions that differ only in constants,
which become a parameter of one `merged …` function. That is useful as a proof (two functions becoming one symbol shows
an abstraction is free), and it is also a trap. When a benchmark compares two variants chosen by a constant `Bool`, LLVM
can fold the two copies back into one `merged …` function taking the constant as a parameter, so both variants test it
in the hot loop. Part II (["Function merging can undo a
specialization"](OPTIMIZATION.md#function-merging-can-undo-a-specialization)) has the cases and how to check for them.
<!-- src: AGENTS.md "Old and new code in one benchmark run" paragraph; Bytes/OPTIMIZATION.md (old) §2 "Check a new API's code from another module" -->

The merge pass is visible in the LLVM pass list as `SwiftMergeFunctionsPass` (Swift's, which handles functions that
differ in constants) followed by LLVM's `MergeFunctionsPass`
([MergeFunctions](https://llvm.org/docs/MergeFunctions.html) describes the latter). To see it, compile the generic
example of [section 4.3](#43-generics-specialization-and-metadata) with the generic specializer switched off (`-Xllvm
-sil-disable-pass=generic-specializer`, which overstates the cost of the fallback and serves here only to produce two
near-identical functions). `totalBytes` and `totalWords` then differ only in three constants, the witness tables and the
metadata of their element type, and the object file holds one body, `…totalBytes…Tm`, with each public function reduced
to loading its constants and branching:

```asm
; totalBytes           ; totalWords        (two functions side by side: left and right columns)
; "adrp/add" stands for two instructions: adrp puts the address of a 4 KB page in the register, and add puts the
; offset within the page on top, which together form the address of a constant. adrp/ldr is the same with a load.
; The first two rows put the addresses of two witness tables in x2 and x3, the third loads the element type's
; metadata into x4; in each row the left instruction pair belongs to totalBytes and the right one to totalWords.
  adrp/add x2, <UInt8 : FixedWidthInteger witness>     adrp/add x2, <UInt16 : FixedWidthInteger witness>
  adrp/add x3, <UInt8 : UnsignedInteger witness>       adrp/add x3, <UInt16 : UnsignedInteger witness>
  adrp/ldr x4, <UInt8 metadata>                        adrp/ldr x4, <UInt16 metadata>
  b  …totalBytes…Tm           ; both branch to the one merged function, which takes the constants in x2, x3, x4
```
<!-- src: probe generic.swift, `-Xllvm -sil-disable-pass=generic-specializer -c`; `xcrun nm` lists `_$s5Probe10totalBytesySis4SpanVys5UInt8VGFTm` (a local merged body), and objdump of totalBytes and totalWords shows the three constants and `b …Tm` (Swift 6.4.4); SwiftMergeFunctionsPass and MergeFunctionsPass in the LLVM pass list (runs 112 and 115) -->

The `Tm` suffix is Swift's mangling for a merged function. When two variants of a benchmark merge, the shared body reads
the constant that used to select between them, which is the trap above.

### 4.10 The two vectorizers and their remarks

LLVM has two relevant vectorizers. The **loop vectorizer** rewrites a loop to handle several iterations per pass: it
needs a loop whose iterations are independent, without early exits or per-lane addresses. The **SLP vectorizer**
(superword-level parallelism) merges *straight-line* scalar operations on neighboring data into vector operations: for
example, 16 scalar loads or stores in a kernel become vector ops with lane moves. Both estimate with a cost model
([section 4.2](#42-inlining-and-its-cost-model)) whether the vector form pays, and Swift has no loop pragma (a source
annotation that would force the choice) to override it.
<!-- src: Bytes/OPTIMIZATION.md (old) §7 table ("Two 64-bit lanes: LLVM's cost model ... Swift has no loop pragma"); AGENTS.md "Vectorize independent work, not a dependent chain" (SLP turns a scalar kernel's 16 loads or stores into vector ops with lane moves); AGENTS.md "Tools/remarks" (passes slp-vectorizer, licm) -->

LLVM's documentation describes both, including what the loop vectorizer builds around the vector body: a scalar
remainder (epilogue) loop for the iterations that do not fill a vector, with the epilogue itself vectorized at a smaller
width when the trip count is small, and "partial unrolling" (the interleave count) to keep several independent
accumulators going ([Auto-Vectorization in LLVM](https://llvm.org/docs/Vectorizers.html)). Our `sum` shows all three at
once, and the layout depends on the count:

<!-- viz: found-swift-vloop -->
| Count `n` | Main loop (64 bytes, 8 instructions per iteration) | 8-byte epilogue (4 instructions per iteration) | Scalar tail (4 instructions per byte) | Loop-body instructions | Scalar loop alone |
|---|---|---|---|---|---|
| 5 | 0 | 0 | 5 bytes | 20 | 20 |
| 40 | 0 | 5 | 0 | 20 | 160 |
| 150 | 2 | 2 | 6 bytes | 48 | 600 |
| 200 | 3 | 1 | 0 | 28 | 800 |
| 203 | 3 | 1 | 3 bytes | 40 | 812 |
<!-- /viz -->
<!-- src: probe sum.swift, sum.O.ll (vector.main.loop.iter.check: n < 64; n.vec = n & ~63; vec.epilog: n & 56, n & ~7; iter.check: n < 8) and sum.O.s (main loop: 2 ldp, 4 udot, subs, b.ne = 8 instructions; 8-byte loop: ldr d, udot.2s, adds, b.ne = 4; scalar loop: ldrb, add, subs, b.ne = 4); loop-body instruction counts computed from those loop bodies, excluding setup and the final reduction -->

LLVM's optimization remarks say why (`-save-optimization-record=yaml -save-optimization-record-passes
loop-vectorize`). Typical answers: "Cannot vectorize early exit loop" (usually a bounds-check trap),
and "loop control flow is not understood" (branches in the body). The second is often caused by LLVM's **jump
threading**, a pass that turns correlated `if`s into direct jumps between their outcomes.
<!-- src: AGENTS.md "Tools/remarks" description -->

Swift 6.4.4's LLVM words the first answer more precisely, and the exact text depends on the loop. For three loops:

| Loop | Remark |
|---|---|
| `for i in 0..<s.count { total &+= UInt32(s[i]) }` | `vectorized loop (vectorization width: 16, interleaved count: 4)` |
| `for i in 0..<s.count where s[i] == 0 { return true }` | `loop not vectorized: Cannot vectorize potentially faulting early exit loop` |
| the `gather` loop of [section 4.6](#46-bounds-checks-and-overflow-checks) | `loop not vectorized: Cannot vectorize early exit loop with reductions or recurrences` |
<!-- src: probe remarks.swift, remarks.opt.yaml (Swift 6.4.4): Passed/Vectorized (VectorizationFactor 16, InterleaveCount 4); Analysis/PotentiallyFaultingEarlyExitLoop for hasZero; Analysis/RecurrencesInEarlyExitLoop for gather -->

LLVM's documentation lists "early exit vectorization" among the loop vectorizer's features for a loop with a single
early exit. The `hasZero` remark says why it still declines here: "potentially faulting" refers to the loads a vector
loop would do past the point where the scalar loop exits, which could touch memory the program may not read.

The early-exit case, `for b in s where b == 0 { return true }`, compiles to:

```asm
; x0 = pointer into the bytes, x9 = bytes remaining, w10 = the current byte, w8 = the answer so far
; Notation: [x0], #0x1 is post-increment (use x0, then add 1); <L0> is a label; cset, ccmp and b.ne read the flags that
; the cmp before them set. ccmp is a conditional compare: if the condition (ne) holds it compares x9 with 0 as
; usual; if not, it sets the flags to the constant #0x4 (Z set), which makes the b.ne below fall through.
<L0>:                                   ; one byte per iteration
  ldrb  w10, [x0], #0x1                 ; load a byte into w10; then pointer += 1
  cmp   w10, #0x0                       ; is it zero? (sets the flags)
  cset  w8, eq                          ; the answer so far: w8 = 1 if the byte is zero, else 0
  cmp   w10, #0x0                       ; the same test again, for the exit condition
  ccmp  x9, #0x0, #0x4, ne              ; keep going only if (byte != 0) AND (count remaining != 0)
  sub   x9, x9, #0x1                    ; count -= 1 (no "s": the flags are left as ccmp set them)
  b.ne  <L0>                            ; flags say "not equal": next byte
```

<!-- src: scratchpad probe a.swift `firstNonzero` -->

The loop leaves when it finds a zero, so it must examine bytes in order: scalar, 7 instructions per byte. The fix, in
Bytes, is explicit SIMD that tests 16 bytes per step (Part I, ["Scanning and shuffles: `ByteLanes`, `ByteMatches`,
`GroupShuffle`, `CBytesNEON`"](OPTIMIZATION.md#7-scanning-and-shuffles-bytelanes-bytematches-groupshuffle-cbytesneon)),
and the zip signature search that uses it is 15x faster (34 µs to 2.3 µs for 64 KB).
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final): BytesBenchmarks rows "Search 64 KB backwards: RawSpan.load per offset" 33,983 ns and ": lastByteOffset(of:)" 2,293 ns (14.8x); Bytes/OPTIMIZATION.md (old) §8 "Searching 16 positions at once" -->

### 4.11 Value types and memory layout

Everything above depends on how Swift lays values out, because the layout decides what fits in a register, what must
live in memory, and what a copy costs. The table gives `MemoryLayout` for the types this document keeps
meeting (`size` is the bytes a value occupies, `stride` the distance between array elements, `alignment` the address
multiple):

| Type | Size | Stride | Alignment | What it means |
|---|---|---|---|---|
| `UInt8` | 1 | 1 | 1 | |
| `Int` | 8 | 8 | 8 | |
| `Optional<UInt8>` | 2 | 2 | 1 | A tag byte beside the value |
| `Optional<Int>` | 9 | 16 | 8 | Tag byte, then padding to the stride: an array of them is half padding |
| `Span<UInt8>`, `RawSpan` | 16 | 16 | 8 | A pointer and a count: two registers (`x0`, `x1`) |
| `Array<UInt8>` | 8 | 8 | 8 | One reference to heap storage: count at offset `0x10`, bytes from `0x20` |
| a `final class` reference | 8 | 8 | 8 | A pointer; a copy is a retain |
| `any Reader` (existential) | 40 | 40 | 8 | Three-word inline buffer, metadata, witness table |
| `struct { UInt8, UInt64 }` | 16 | 16 | 8 | 7 bytes of padding between the fields |
| `struct { UInt64, UInt8 }` | 9 | 16 | 8 | Size 9, but stride 16: padding at the end |
| cursor shape (`UnsafeRawPointer?`, `Int`, `Int`, `Int`, `UInt8`) | 33 | 40 | 8 | The 40 bytes of Bytes' cursor |
| `enum { none, int(Int), bytes([UInt8]) }` | 9 | 16 | 8 | Payload plus a tag byte |
| `InlineArray<4, UInt8>` | 4 | 4 | 1 | The elements in place: no header, no reference |
| `SIMD16<UInt8>` | 16 | 16 | 16 | One `q` register |
<!-- src: probe layout.swift (MemoryLayout size, stride, alignment printed by the built program, Swift 6.4.4, arm64; sizes only, nothing timed); array layout offsets 0x10 and 0x20 from the spanAt probe above; Span passed as (i64, i64) in sum.O.ll; the cursor's 40 bytes: Bytes/OPTIMIZATION.md (old) §3 -->

Four consequences follow, and each shows up in the stages above.

- **Size decides registers.** A value of a few words travels in registers (`Span` is `x0`, `x1`); a value too big for
  registers is passed and returned through memory. A 153-byte enum is the second kind ([section
  4.4](#44-reference-counting-arc)). SIL calls a type whose layout the compiler knows **loadable** (it can be an SSA
  value) and one whose layout it cannot know **address-only** (it can only live in memory, reached by address)
  ([SIL.md](https://github.com/swiftlang/swift/blob/main/docs/SIL/SIL.md), "Loadable vs. Address-only Types"). An
  unspecialized generic `T` is address-only, which is the `alloc_stack $T` and `copy_addr` of the generic probe.
- **Value semantics cost nothing for trivial types.** `Span`, the integers, and the cursor are **trivial**: copying
  them is copying their bits, with no retain and no value-witness call. A struct with one reference in it is not
  trivial, and every copy of it carries a retain.
- **A reference is a heap object.** `Array<UInt8>`, a class, a closure that captures, and an existential's large payload
  each point to a heap allocation with a header; a `Span` or an `InlineArray` does not.
- **Stride, not size, is what an array pays.** Fields are aligned, so padding appears: one `UInt8` and one `UInt64` have
  stride 16 in either order, 7 of those bytes padding, and `Optional<Int>` is 9 bytes of content in a 16-byte slot.
  Arrays of small structs and optionals are where that adds up.

Swift's tips make the same point about large values: copying a big struct costs, and the standard remedy is
copy-on-write storage behind a small value
([OptimizationTips.rst](https://github.com/swiftlang/swift/blob/main/docs/OptimizationTips.rst), "The cost of large
Swift values").
<!-- src: https://github.com/swiftlang/swift/blob/main/docs/OptimizationTips.rst "The cost of large Swift values", "Advice: Use copy-on-write semantics for large values"; https://github.com/swiftlang/swift/blob/main/docs/SIL/SIL.md "Loadable vs. Address-only Types" -->

### 4.12 Reading a symptom back to its stage

When something is slow, the compiler's output usually names the stage that caused it. The table maps the
symptoms you see in disassembly and remarks to the stage where the cause enters and the section that explains the fix.

| Symptom in the machine code | Stage that left it | Usual cause | Where |
|---|---|---|---|
| `bl swift_retain` / `swift_release` in a loop | SIL ARC passes could not pair them | Class references, a struct holding one, a captured closure | [4.4](#44-reference-counting-arc) |
| `bl swift_beginAccess` | `AccessEnforcementSelection` chose dynamic | Class or global property touched in a loop | [4.4](#44-reference-counting-arc) |
| `bl swift_once`, a once-token load | SILGen's lazy global; `InitializeStaticGlobals` could not make it static | A computed `static let` or global | [4.5](#45-lazy-globals-swift_once) |
| `bl swift_allocObject`, `swift_allocError` | A box: a capturing closure, an untyped `throw`, an existential | Boxed locals, `do/catch` over typed throws | [4.8](#48-typed-throws-and-error-boxing) |
| `blr` through a witness table, type-metadata accessors | `GenericSpecializer` had no body or no concrete type | A generic neither `@inlinable` nor `@export(implementation)`, or an `any P` | [4.3](#43-generics-specialization-and-metadata) |
| `outlined copy` / `outlined destroy` | IRGen for a type too big or too opaque for registers | Big enums, resilient fields | [4.4](#44-reference-counting-arc), [4.11](#411-value-types-and-memory-layout) |
| `brk #0x1` branches inside a hot loop; "early exit" remark | A check `BoundsCheckOpts` could not prove | An index the loop does not control | [4.6](#46-bounds-checks-and-overflow-checks), [4.10](#410-the-two-vectorizers-and-their-remarks) |
| A call to a tiny function (`SIMD.init`, a getter) | Inliner declined (cost model) | A function grown past the threshold, or a generic with many callers | [4.2](#42-inlining-and-its-cost-model) |
| A `merged` or `…Tm` symbol | `SwiftMergeFunctionsPass` | Two variants differing in a constant | [4.9](#49-function-merging-and-benchmarks-that-lie) |
| The loop is scalar, no vector ops | Loop vectorizer declined | Early exit, per-lane address, dependence between iterations | [4.10](#410-the-two-vectorizers-and-their-remarks) |
<!-- src: AGENTS.md "The workflow" step 4 and "Rules the lessons keep teaching" (inlining, hidden allocations, typed throws, no lazy globals); Tools/README.md "Compiler flags worth knowing"; stage attributions from the probes in this section -->

To work one of these back: find the call in the disassembly, print the SIL after every pass to find the one that leaves
it, read the vectorizer's remarks for a scalar loop, and confirm a suspect pass with `-Xllvm -sil-disable-pass=NAME`
([section 5.6](#56-the-workflow-in-one-pass)).
<!-- src: AGENTS.md "The workflow" steps 2–4; Tools/README.md "Compiler flags worth knowing" -->

### 4.13 Sources for this section

The compiler's own documentation, in the order this section used it: the [SIL
reference](https://github.com/swiftlang/swift/blob/main/docs/SIL/SIL.md) (stages, ownership SSA, types), the [SIL
instruction reference](https://github.com/swiftlang/swift/blob/main/docs/SIL/Instructions.md), [Ownership
SSA](https://github.com/swiftlang/swift/blob/main/docs/SIL/Ownership.md), [ARC
optimization](https://github.com/swiftlang/swift/blob/main/docs/SIL/ARCOptimization.md), [SIL memory
access](https://github.com/swiftlang/swift/blob/main/docs/SIL/SILMemoryAccess.md) (exclusivity), [Design of the Swift
optimizer](https://github.com/swiftlang/swift/blob/main/docs/OptimizerDesign.md), [High-level SIL
optimizations](https://github.com/swiftlang/swift/blob/main/docs/HighLevelSILOptimizations.rst) (`@_semantics`),
[`@_transparent`](https://github.com/swiftlang/swift/blob/main/docs/TransparentAttr.md), [Type checker
design](https://github.com/swiftlang/swift/blob/main/docs/TypeChecker.md), and [Writing high-performance Swift
code](https://github.com/swiftlang/swift/blob/main/docs/OptimizationTips.rst). On the LLVM side: [Auto-Vectorization in
LLVM](https://llvm.org/docs/Vectorizers.html), [the LLVM pass list](https://llvm.org/docs/Passes.html), [the code
generator](https://llvm.org/docs/CodeGenerator.html), and [MergeFunctions](https://llvm.org/docs/MergeFunctions.html).
<!-- src: URLs read 2026-11-27 (SIL.md, OptimizerDesign.md, OptimizationTips.rst, ARCOptimization.md, HighLevelSILOptimizations.rst, TransparentAttr.md, TypeChecker.md; llvm.org Vectorizers); Passes, CodeGenerator, MergeFunctions, Instructions, Ownership, SILMemoryAccess cited by title, not read in full -->

## 5. Measuring

Every claim about speed in this document rests on a measurement, and the measurement habits matter as much as the
techniques. We follow two rules: *measure, don't assume* (every optimization claim gets a benchmark baseline before and
after), and *check the machine code, not just the timing*.
<!-- src: AGENTS.md "Ground rules" first two bullets -->

The two halves of that rule answer different questions. The machine code (sections [3](#3-reading-arm64-assembly) and
[4](#4-how-swift-becomes-machine-code)) says what the compiler asked the core to do. A measurement says what the core
did with it, and what the whole program cost. A claim that "this loop is vectorized" is checked in the first; a claim
that "this is 20% faster" is checked in the second; neither substitutes for the other.

```mermaid
flowchart LR
  S["source change"] --> C["compiler output: disassembly, SIL, remarks"]
  C --> I["instruction counts: deterministic"]
  I --> Y["cycles and counters: what the core did"]
  Y --> T["wall-clock time: what users feel"]
```

### 5.1 Instructions, cycles, and time

A **cycle** is one tick of the core's clock; at about 4.05 GHz, the maximum of an M3 Ultra performance core, there are
about four billion a second.<!-- src: Bytes/Benchmarks/RESULTS.md "Instructions" (the dependent-add calibration read 4.02 GHz, 3.90–4.05 in three runs) and the machine table ("P-core max clock ~4.05 GHz"); Tools/probes/results/M3-Ultra-2026-12-30/insn-clock.tsv (3.844–4.046 GHz in three runs); Tools/probes/results/M3-Ultra-2026-12-16/insn-clock.tsv (median 4.055) --> An
**instruction retired** is one instruction that finished and whose result became final; the core also runs instructions it
later throws away (a mispredicted path), and those do not count. Modern cores keep hardware **performance counters** that
count events such as cycles, instructions retired, branch mispredictions, and cache misses; Instruments' CPU Counters
reads them (`xctrace` records them from the command line), and so does the benchmark harness. Three numbers follow from one run, and they are tied
together:

```
time = cycles / clock rate
cycles = instructions / IPC          (IPC: instructions retired per cycle)
```

So time falls when the instruction count falls, when the instructions per cycle rise (the core overlaps more of them;
[section 1.1](#11-instructions-pipelines-and-issue-width)), or when the clock rises. The Base64 kernel runs at 3.5 IPC;
RSA's multiply chains at 6.2. A change that reduces instructions without raising IPC saves time only if the removed work
was on the critical path.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (clock 4.02 GHz, 3.4 IPC for Base64) and "2026-12-31, evening: Base64 against simdutf and Foundation" (2,799,615 instructions in 798,719 cycles: 3.5; see section 3.8 above); Bytes/Benchmarks/RESULTS-rsa.md "v6 → v8, two carry chains" ("At 6.2 instructions per cycle, fewer instructions stopped paying") -->

Three quantities, three roles:

- **Time** is what users feel, but it drifts: single-core times move 5–10% between runs minutes apart, up to 10% between
  days (unchanged controls such as Foundation's encoder move too), and transfers vary ±20%. Memory-bound runs can be
  worse: one of ours switches between two levels about 20% apart (about 2,250 and 2,760 µs), unchanged code and `memset`
  included.
  <!-- src: AGENTS.md "Compare times only within one interleaved run"; Bytes/OPTIMIZATION.md (old) §2 "Compare times only within one interleaved run" (2,250 and 2,760 µs) -->
- **Instructions** are deterministic for single-threaded work: a run with far fewer iterations gives a p50 (the median)
  within 0.3% of a 1,000-iteration run's. But counts under about 100 K per iteration vary ±10% between processes, and
  file-system benchmarks include the kernel's instructions and vary 20–40% between samples. Judge by the larger
  single-threaded counts.
  <!-- src: AGENTS.md "Benchmarks" bullet "Size iterations by the work" (within 0.3%) and "What one run can't tell" (±10%, 20–40%) -->
- **Cycles** (from hardware counters) show what the core was doing with its time. Set beside instructions they explain a
  mismatch: a change that cuts 20% of instructions but no time means the loop is bound by something else (latency,
  memory, one busy execution unit), which is itself information.
  <!-- src: Bytes/OPTIMIZATION.md (old) §2 "Count instructions, not just time" and "Ask the CPU"; AGENTS.md "Tools/counters" -->

The **p50** (the 50th percentile, the median) is the value half of the samples fall below; the benchmark tool also
reports p0 (the minimum), p25, p75, p90, p99, and p100 (the maximum). The median is stable against the occasional slow
sample, which is why this document quotes it.

Use instruction counts to judge a change and times to confirm it. On a second machine, keep both: an M1 Max core took
1.31x as long as an M3 Ultra core over 773 benchmarks with *identical* instruction counts, which is how we know that the
same code runs on both.
<!-- src: Writeups/M1-Max-vs-M3-Ultra.md "The short version" 1 and "How the comparison was made" -->

Two cases show instruction counts and cycles disagreeing, in both directions. For HTTP/1 request heads (the lines of
text at the start of a request), the simpler scanner (A) runs fewer instructions per byte than the structural index (B)
and more cycles, because its many short scans mispredict. (These prototypes ran on the M1 Max.) For Base64's encoder,
the three kernels differ in table lookups per 48 bytes, and throughput follows the lookups.

<!-- viz: found-asm-instr-cycles -->
| HTTP/1 request heads (M1 Max) | Instructions per byte | Cycles per byte |
|---|---|---|
| A: scan each line with `firstByteOffset` (16-byte tests, overlapping short-span loads) | 2.62 | 0.93 |
| B: structural index (64-byte blocks classified once into masks, walked with `ctz`) | 3.18 | 0.62 |
| picohttpparser (scalar on ARM) | 7.81 | 1.23 |
| llhttp | 6.55 | 1.20 |

| Base64 encoding, 1 MB (M3 Ultra) | Table lookups per 48 bytes | Throughput |
|---|---|---|
| `vld3q`, 4 × `vqtbl4q`, `vst4q` (C) | 4 | 23.1 GB/s |
| 3 × `vqtbl3q`, 4 × `vqtbl4q`, 8 `zip`s (Bytes' design) | 7 | 21.8 GB/s |
| 3 × `vqtbl3q`, 4 × `vqtbl4q`, 4 × `vqtbl4q` to interleave | 11 | 19.5 GB/s |
<!-- /viz -->
<!-- src: HTTPBytes/RESULTS.md "2026-11-23: HTTP/1 head parsing", "The design, from three prototypes" table (A 168 ns/head, 2.62 instr/B, 0.93 cycles/B; B 112, 3.18, 0.62; picohttpparser 225, 7.81, 1.23; llhttp 220, 6.55, 1.20) and "A runs fewer instructions and more cycles: its many short scans (header lines are 15–40 bytes) mispredict"; Bytes/Benchmarks/RESULTS-base64.md "The ceiling: a C kernel with ld3 and st4" table (4 / 7 / 11 lookups; 23.1 / 21.8 / 19.5 GB/s) and bullet "The bottleneck is table lookups, not instructions" -->

Even instruction counts can mislead. One of our benchmarks, on 3-byte runs, reads 104 K instructions in one build and 78
K in the next with no change to its code. It looks like code layout, but the cause is a lazy global read inside the
measured loop ([section 4.5](#45-lazy-globals-swift_once)). Identical code can also differ by a constant of about 1.3 K
instructions per iteration between two builds of a harness. So a move under about 1% needs a second look before it is
called a regression or a win.
<!-- src: Bytes/OPTIMIZATION.md (old) §2 "Track every change across every package" (104 → 78 → 104 K, "layout"; under about 1% needs a second look); AGENTS.md "No lazy globals inside a measured loop" (Bytes' "Runs: … 3-byte" rows bimodal, 78 K and 104 K, from swift_once); AGENTS.md "Old and new code in one benchmark run" (~1.3 K) -->

### 5.2 package-benchmark and its process model

Benchmarks use [ordo-one/package-benchmark](https://github.com/ordo-one/package-benchmark): `swift package
--disable-sandbox benchmark [--filter REGEX]`, `… baseline update NAME` to save a baseline, and `… baseline compare A B`
to compare two. It reports wall-clock time, instructions, and `malloc` counts at percentiles (p0, p25, p50, p75, p90,
p99, p100); this document's numbers are p50.
<!-- src: AGENTS.md "Repository" paragraph and "Benchmarks (ordo-one/package-benchmark)" first bullet; Tools/bench-table usage (--percentile p0 p25 p50 p75 p90 p99 p100, default p50) -->

The framework's **process model** shapes how benchmarks must be written: it starts the benchmark executable once to list
the benchmarks and again for *each* benchmark, and every start runs the whole `benchmarks` closure. That closure should
only register. Fixtures (the input data a benchmark works on) are made lazily in a benchmark's `setup:` (which runs only
in that benchmark's process, unmeasured). [Part II, section 13](OPTIMIZATION.md#13-measuring-honestly) gives what eager
fixtures cost and the other rules for the measured loop.
<!-- src: AGENTS.md "A benchmark costs a few seconds at most" bullet (process model) -->

```mermaid
sequenceDiagram
  participant P as package-benchmark plugin
  participant X as benchmark executable
  P->>X: start 1: list the benchmarks
  X->>X: run the benchmarks closure, which registers every benchmark
  X-->>P: names
  loop for each benchmark
    P->>X: start: run this benchmark only
    X->>X: run the whole benchmarks closure again (registration)
    X->>X: setup, unmeasured: this benchmark's fixture
    X->>X: measured loop over scaledIterations
    X-->>P: metrics at the percentiles
  end
```

The cost of getting this wrong is large: a fixture built in the closure is built on every start. With eager fixtures,
our Base64 suite pays 3 s per start, 340 s in all against 53 s with lazy ones. Our compression suite would pay 20 s per
start (RSA key generation and every codec's checks) over 830 starts: 5.6 hours against 6.6 minutes.

<!-- viz: found-asm-process-model -->
| Suite | Eager fixtures in the closure | Lazy, in `setup:` |
|---|---|---|
| Base64 (3 s per start) | 340 s | 53 s |
| CompressionBenchmarks (20 s per start, 830 starts) | 5.6 hours | 6.6 minutes |
<!-- /viz -->
<!-- src: Tools/README.md "Benchmarks (ordo-one/package-benchmark)" third bullet ("Base64's eager fixtures cost 3 s per start: 340 s a suite, 53 s lazy; CompressionBenchmarks 20 s per start (RSA key generation, every codec's checks), 830 starts: 5.6 hours, 6.6 minutes lazy") -->

Two practical rules: every plugin invocation costs about 25 s of build, so batch filters into one invocation, and
`--filter` must match the whole benchmark name. And it prints "Build complete!" for its own tool, then builds the
benchmark targets, so an edit made after that line can break a queued baseline's build: save every "before" baseline
before the first edit, and don't touch a package (or what it depends on) until the first result table prints.
<!-- src: AGENTS.md "Benchmarks" bullets "Every plugin invocation costs about 25 s", "--filter must match the whole benchmark name"; "One implementation each" lesson "package-benchmark prints 'Build complete!' for its tool, then builds the benchmark targets" -->

### 5.3 Allocation gates

A workload that should not allocate gets a benchmark counting only `malloc` calls against a **threshold** file at 0: a
**gate** that fails if anything allocates. To find a source when one fails, look for calls to `swift_allocObject`,
`swift_slowAlloc`, and `malloc` in the disassembly, count them at run time with lldb breakpoints, and ask Instruments'
Allocations for the callers. The malloc interposer (the framework's replacement `malloc` that counts calls) costs about
10% on large transfers and biases comparisons with libraries that allocate per call ([Part
II](OPTIMIZATION.md#malloc-counting-biases-comparisons-with-libraries)), so allocation and timing benchmarks are kept
separate. It also traps on thread exit, so benchmarks that start threads cannot count mallocs; count them in
single-threaded ones.
<!-- src: AGENTS.md "Allocations: package-benchmark's malloc counter with a Thresholds/ file at 0 is the gate"; "The malloc interposer costs ~10%" bullet; "package-benchmark's malloc interposer traps on thread exit"; Bytes/Benchmarks/RESULTS.md "Benchmark coverage pass (2026-11-19)" ("the timed configurations no longer count mallocs (the interposer biased comparisons with libraries that allocate per call") -->

```mermaid
flowchart TD
  G["a zero-malloc gate fails"] --> S["static: objdump -d -r, calls to swift_allocObject, swift_slowAlloc, malloc"]
  S -->|"nothing found, or unclear"| D["dynamic: lldb breakpoints that count"]
  D --> A["who allocates: Instruments' Allocations"]
  A -->|"freed again, so no caller listed"| H["malloc stack logging and malloc_history"]
```

Instruments' Allocations is not always enough to find a source, and the reason is worth knowing. Its export lists only
the allocations *still live* at the end of the recording, and the callers of allocations made before it attached read
`<Call stack limit reached>`. Anything allocated and freed again, such as a heap box per item or a temporary array,
shows up only in the counts by size class, never with a caller. Two methods find those. One is lldb breakpoints on
`swift_slowAlloc`, `malloc`, `malloc_type_malloc`, `calloc`, and `realloc`, each running `bt 14` and continuing, with
the stops grouped by the first stack frame in your own code (an allocation through `swift_slowAlloc` stops twice, so
drop a `malloc` stop whose caller is `swift_slowAlloc`). The other is **malloc stack logging in full mode**: run the
program under lldb with `MallocStackLoggingNoCompact=1` (every event is recorded with its stack, where the lite mode
keeps only live allocations), stop it at `exit`, dump the events with `malloc_history PID -allEvents`, and group them by
the innermost frame of your own image. Full mode changes what it measures: libobjc then gives each autorelease pool push
a fresh 4 KiB page, and Swift Concurrency pushes a pool per job on Darwin, so those pages, which a normal run does not
allocate, are left out and left out of the count. Use full mode to find *where* allocations come from, and a benchmark's
malloc counter or a breakpoint count to say *how many* there are. Traced this way, a whole extraction by NativeAEA, our
Apple Archive extractor (30,363 entries in 189 segments, about 40 s under the debugger), makes 7,364 heap allocations,
none per file, and the two that grow with the data show up with their callers ([Part
II](OPTIMIZATION.md#technique-9-a-var-pointer-borrowed-by-spans-is-heap-boxed)).
<!-- src: Tools/allocations --help (Instruments' export lists live allocations only; `<Call stack limit reached>`; --history, MallocStackLoggingNoCompact, malloc_history -allEvents, autorelease pool pages left out); NativeAEA/RESULTS.md "2026-11-22, evening: allocations in an extraction, traced" "Method" and "What it found" (the breakpoint list and `bt 14; continue`; 189 segments, 30,363 entries, "about 40 s under the debugger"; "7,364 heap allocations in the whole process … none per file") -->

There is a second process-level trap. A session started from a downloaded terminal is tracked by the kernel, which then
owns `com.apple.provenance` on everything the session creates, so a test that restores that attribute never reads back
its own value. Running the command as a `launchd` job (`launchctl submit`) puts it outside the tracked process tree.
<!-- src: AGENTS.md "Tools/untracked"; NativeZipArchive/Benchmarks/RESULTS.md "2026-11-21 (later)" parenthetical (2026-11-22) ("in a session macOS tracks, the kernel puts it on everything made, references included") -->

### 5.4 Interleaved A/B runs

Time drifts between runs, so two timings taken minutes apart cannot be compared. An **interleaved A/B run** alternates
the old and the new build, so both see the same machine state, and compares them round by round.

To verify a timing change, extract the old code beside the new (`git archive OLD_COMMIT | tar -x -C old`), build both,
and alternate old and new runs (`baseline update ab-old-1`, `ab-new-1`, `ab-old-2`, …), then compare round by round. A
regression that shows in both rounds of one comparison can vanish in three more alternating runs. For parallel changes,
compare old and new in one process. Interleaved, one `concurrentPerform` per call with workers taking the next chunk is
8–22% faster than two rounds of one chunk per lane (parallel worker) and 22–41% faster than four, while across separate
benchmark runs those rows swing 10–30%.
<!-- src: AGENTS.md "Compare times only within one interleaved run" and "Parallel compression: avoid rounds"; Bytes/OPTIMIZATION.md (old) §2 (regression vanished in three more alternating runs) -->

```mermaid
flowchart LR
  O1["old-1"] --> N1["new-1"] --> O2["old-2"] --> N2["new-2"] --> C["compare round by round: baseline compare"]
```

Sharing a function misleads too. With a new path and its reference in one function behind a run-time flag, a change to
the new path moves the reference's register allocation: in one case the unchanged reference went from 70 K to 102 K
instructions. So variants compared in one run each get their own `@inline(never)` function over a shared
`@inline(__always)` body.
<!-- src: AGENTS.md "Old and new code in one benchmark run" (70 → 102 K) -->

### 5.5 The tools behind the measurements, one example each

All of these ship with Xcode or come from Homebrew. `xcrun` finds the ones in the selected toolchain, and
`TOOLCHAINS=<bundle id>` switches it. We wrap most of them in scripts that find the loops in a function, list its calls,
or compare runs; the commands underneath are what you need.

```mermaid
flowchart TD
  Q1["is it compiled the way I think?"] --> ST["static: objdump, swiftc -emit-sil/-emit-ir/-S, remarks, llvm-mca"]
  Q2["what did the program do?"] --> DY["dynamic: xctrace, sample, lldb, malloc_history"]
  Q3["did it change?"] --> CMP["package-benchmark baselines"]
```

**Static: what the compiler produced.**

- **`xcrun objdump`** disassembles a built object or executable, and `-r` adds the relocations that name each call's
  target. That answers *"is `swift_retain` still called from the hot function?"*. Read the loop itself too: a vectorized
  one works on `v` or `q` registers, and lane inserts (`ins`, `mov.b`) inside it are a sign of a poor one.
  Example: `xcrun objdump -d -r --no-show-raw-insn --symbolize-operands File.o | xcrun swift-demangle`.
- **`swiftc -emit-sil`, `-emit-ir`, `-S`** print each stage ([section 4.1](#41-the-pipeline-sil-then-llvm)). Example:
  `swiftc -O -wmo -emit-sil File.swift -o File.sil`.
- **SIL optimization remarks** say what the SIL inliner and specializer did, as compiler notes. Example:
  `swiftc -O -wmo -c File.swift -Rpass=sil-inliner -Rpass-missed=sil-inliner`.
- **Optimization records** carry LLVM's remarks, which never reach the console: loops vectorized (and how wide) or not,
  and why. Example: `swiftc -O -wmo -c File.swift -save-optimization-record=yaml -save-optimization-record-passes
  loop-vectorize -save-optimization-record-path File.opt.yaml`. Delete the object file first: when it already matches
  the code, the compiler skips LLVM and the record is empty.
- **`llvm-mca`** (from Homebrew's `llvm`) estimates a loop's throughput from its assembly, which you copy into a file of
  its own. Treat the answer as a lower bound only: LLVM's Apple models derive from Cyclone, an early Apple core (every
  `tbl` is one micro-op whatever its table count). It predicts 7.7 cycles per 48 bytes for two Base64 kernels that
  measure 9.1 and 8.4. Example: `$(brew --prefix llvm)/bin/llvm-mca -mtriple=arm64-apple-macos -mcpu=apple-m3 loop.s`.
  <!-- src: Tools/mca --help (the 7.7 / 9.1 / 8.4 caveat); Tools/mca (mtriple, mcpu) -->

**Dynamic: what the program did.**

- **CPU Counters** (through `xctrace`, no `sudo`) gives the share of cycles that are useful, discarded, or limited by
  the front end or the back end, and can count SIMD instructions, the run-time proof of vectorization: our Base64 driver
  executes 18.5 billion, its scalar variant none. Choose the counting mode in the template's recording options. Example:
  `xcrun xctrace record --template 'CPU Counters' --launch -- ./program`.
  <!-- src: Bytes/OPTIMIZATION.md (old) §2 point 4 (18.5 billion; zero) -->
- **Time Profiler** samples stacks. Give it a dSYM (`dsymutil program`) and its leaf frames include *inlined* functions:
  in our Base64 encoder, that shows an interleaving step taking 39% inside one kernel. Example:
  `xcrun xctrace record --template 'Time Profiler' --launch -- ./program`, then `xcrun xctrace export` or Instruments.
  <!-- src: AGENTS.md "Tools/profile" -->
- **`sample`** prints the call trees of a live process, per thread. Example: `sample PID 5`.
- **lldb breakpoints that count** answer how often something happens (`swift_task_switch`, `swift_allocObject`,
  `malloc`, `swift_retain`). Set `breakpoint set --name swift_allocObject --auto-continue true`, run, and read the hit
  count from `breakpoint list`. Each hit costs tens of microseconds and perturbs timing, so run two workload sizes to
  separate per-iteration counts from fixed ones. In NativeAEA, marking internal async functions
  `nonisolated(nonsending)` (which keeps an async function on its caller's executor; [Part
  III](OPTIMIZATION.md#part-iii-concurrency)) takes task switches for 1,001 files from 21,374 to under 1,500.
  <!-- src: AGENTS.md "Tools/runtime-count" and "Threads to structured concurrency" bullet 1 (21,374 → 1,467–1,481) -->
- **The Swift Concurrency template** shows each task's runs, its thread and actor switches, and its waits. It records
  moves but not executor checks, so pair it with a breakpoint count. Example: `xcrun xctrace record --template 'Swift
  Concurrency' --launch -- ./program`.
- **System Trace** (no `sudo`) names every system call and who makes it. It shows our parallel encoders' waiting workers
  spinning on `sched_yield` if they never sleep: 1,600–1,900 system calls per encode at 32 lanes, against 35–60 when a
  worker parks on a semaphore after 16 spins, at the same wall time. Example: `xcrun xctrace record --template 'System
  Trace' --launch -- ./program`.
  <!-- src: BytesCompression/RESULTS.md (2026-12-05); LESSONS.md "Parking workers" -->
- **Allocations** counts by size class and by responsible caller when a malloc threshold fails. It lists callers only
  for allocations still live at the end; malloc stack logging finds the ones freed again ([section
  5.3](#53-allocation-gates)). Example: `xcrun xctrace record --template 'Allocations' --launch -- ./program`.

Anything that attaches to a process (Instruments' Allocations, lldb, `sample`) needs the target signed with the
`com.apple.security.get-task-allow` entitlement, so sign a copy of a release binary that way. Attaching also needs an
authorization the first time, which shows a prompt you may not see. When a tool hangs or fails to attach, suspect the
prompt first.
<!-- src: AGENTS.md "Attaching needs get-task-allow, and prompts need the user" -->

### 5.6 The workflow in one pass

1. Benchmark the package; save a baseline.
2. Disassemble the hot function and find its loop.
3. If it isn't vectorized, ask the compiler why (the optimization record).
4. If something is called that shouldn't be (retain/release, outlined destroy, `swift_task_switch`, unspecialized
   generics), print the SIL after each pass and find the one that leaves it.
5. Estimate the loop's throughput bound with `llvm-mca`; measure what the CPU does with CPU Counters; find time per
   function with Time Profiler.
6. Count runtime events (hops, allocations) with lldb breakpoints; explain allocations with Allocations.
7. Benchmark again, save a new baseline, compare the two, and write the result down.
<!-- src: AGENTS.md "The workflow" -->

```mermaid
flowchart TD
  B["1. benchmark, save a baseline"] --> L["2. disassemble: find the hot loop"]
  L --> V{"vectorized?"}
  V -->|"no"| R["3. optimization record: why not"]
  V -->|"yes"| K{"calls that should not be there?"}
  R --> K
  K -->|"yes"| C["4. SIL after each pass"]
  K -->|"no"| M["5. llvm-mca, CPU Counters, Time Profiler"]
  C --> M
  M --> E["6. lldb counts, Allocations"]
  E --> A["7. benchmark again, compare, record"]
```

### 5.7 Two habits that paid for themselves

**Check a new API's code from another module.** Clients see only what is inlinable or exported with implementation (or
what default cross-module optimization carries), so the proof that an abstraction is free is a throwaway package that
depends on the library, with `@inline(never)` functions that use it beside hand-written equivalents, compiled and
disassembled. LLVM merges identical functions, so "the two functions became one symbol" is the check. Our named bit
fields pass it; a `BitPattern` literal passes it only with `@inline(__always)` on both its initializers (otherwise each
call parses the pattern string at run time).
<!-- src: AGENTS.md "Check a new API's codegen from another module" -->

**Track every change across every package.** Each of Bytes' clients keeps a benchmark baseline. A change that helps the
library's own benchmarks can move a client by 10%, and moving code between modules can cost 1.3–1.7% on small Brotli
streams where nothing else changes. Neither shows up if you benchmark only the code you edit. [Part
II](OPTIMIZATION.md#13-measuring-honestly) returns to this.
<!-- src: Bytes/OPTIMIZATION.md (old) §2 "Track every change across every package" -->

## Glossary

Each term is bold where the text first defines it; this list collects them alphabetically. Terms about the Bytes APIs,
the codecs, and concurrency are in [OPTIMIZATION.md's glossary](OPTIMIZATION.md#glossary).

- **Address-only, loadable (types)**: how the compiler handles a value. A loadable value's size and layout are known
  where it is used, so it can live in registers; an address-only value (an unspecialized generic, a resilient type from
  another module) is handled through a pointer to memory and value witness calls.
- **Addressing mode**: how a load or store forms its address: a base register plus an immediate offset, plus a
  register (optionally shifted), or with the base updated before or after the access.
- **Architectural registers, physical registers**: the registers an instruction names (31 general-purpose and 32
  vector on ARM64), and the larger pool the core actually computes in; renaming maps one onto the other.
- **Assembly, mnemonic, disassembler**: the text form of machine code, one line per instruction; an instruction's
  name (`add`, `ldr`); the tool that turns machine code back into assembly (`objdump`).
- **AST, parser, type checker**: the program as a tree; the stage that builds it from source text; the stage that
  resolves names and types (Swift's is constraint-based).
- **Auto-vectorization**: the compiler turning a loop that handles one element per iteration into one that handles
  several with vector instructions.
- **Basic block, control-flow graph, back edge**: a run of instructions entered only at the top and left only at the
  bottom; the graph of blocks and the branches between them; a branch to an earlier block, which makes a loop.
- **Bounds check**: a test that an index or offset is within a buffer, with a trap or throw if not.
- **Branch, branch prediction, mispredict**: an instruction that may change control flow; the core's guess of its
  direction before it is known; the cost of a wrong guess (17 to 18 cycles on an M1 Max and an M3 Ultra, the work
  fetched after the branch thrown away). A branch on random-looking data is predicted right half the time.
- **`brk`**: ARM64's trap instruction; where Swift's failed checks land.
- **Cache, cache line, hit, miss**: small fast memories between the core and main memory; the fixed block they are
  filled in (128 bytes on Apple silicon); finding the data there; not finding it, and waiting for the next level.
- **Callee-saved, caller-saved registers**: registers a called function must restore before returning (`x19`–`x28`),
  and registers it may overwrite, which the caller saves if it needs them.
- **Canonical SIL, raw SIL**: SIL after the mandatory passes (definite initialization, ownership checks, transparent
  inlining, diagnostics) have made it valid, and SIL as SILGen first produces it.
- **Carry-less multiplication (`pmull`)**: multiplication in which the shifted copies are combined with XOR instead of
  addition, so nothing carries; what CRCs and AES-GCM's authentication are made of.
- **Cluster**: 2 to 6 cores of one kind that share a second-level cache and a clock.
- **Compute-bound, memory-bound, latency-bound**: limited by the core's arithmetic units, by memory delivery, or by a
  dependency chain's latencies.
- **Conditional select (`csel`)**: pick one of two registers by the condition flags, with no branch.
- **Constant pool**: constants the compiler stores beside the code and loads with an address relative to the program
  counter.
- **Cost model**: a compiler's estimate of whether an inlining or vectorization pays.
- **Critical path**: the longest dependency chain in a loop; sets its minimum time per iteration.
- **Cycle**: one tick of the core's clock, about 0.25 ns at about 4 GHz.
- **Dependency chain**: instructions that each need the previous one's result, so they cannot overlap; it runs at one
  step's latency per link however wide the core is.
- **Die**: one piece of silicon. An Ultra, and from the M5 generation a Pro and a Max too, is made of several.
- **Devirtualization**: replacing a call through a vtable or witness table with a direct call, when the compiler can
  prove which implementation runs; the direct call can then be inlined.
- **Dot product (`udot`)**: products of pairs of values, added up; the instruction does it for four bytes in each 32-bit
  lane.
- **Efficiency core (E core), performance core (P core), super core**: the kinds of cores on Apple silicon. Up to the M4
  there are performance and efficiency cores; from the M5 on the fastest are called super cores, and some chips have
  performance cores as a middle kind. The scheduler places threads by quality of service.
- **Epilogue (of a function), prologue**: the code that saves registers and makes the stack frame on entry, and undoes
  it before returning.
- **Epilogue (of a vector loop), main loop**: the vectorized loop that handles full vectors, and the code after it that
  handles the elements left over.
- **Existential (`any P`)**: a box holding a value of unknown type plus its witness table; calls through it are dynamic.
- **Exclusivity enforcement**: the run-time check (`swift_beginAccess`) that a class property or global is not
  accessed in conflicting ways at the same time; static checks cover everything else.
- **Feature (`FEAT_…`)**: a named group of instructions that a processor may have or lack; `sysctlbyname` with
  `hw.optional.arm.FEAT_…` says whether this one has it.
- **Flags (condition flags)**: four bits (negative, zero, carry, overflow) that compare instructions set and
  conditional branches and selects read.
- **Folding (a CRC)**: moving a checksum's state forward over a stretch of input with carry-less multiplications, so
  that several stretches can be worked on at once.
- **Function merging**: LLVM folding identical functions into one, and, in Swift's pipeline, functions that differ only
  in constants into one `merged …` function that takes them as a parameter. It can undo a specialization.
- **Gather**: loading each lane from a different, computed address; NEON cannot gather from memory, `tbl` gathers from
  registers.
- **Generic specialization**: a copy of a generic function for concrete types, removing the metadata and witness calls.
- **I8MM, BF16, SME**: instructions that Apple's chips gained after the M1: products of small byte matrices and a 16-bit
  floating-point format (from the M2 on), and operations on whole matrices (from the M4 on).
- **Immediate**: a constant written into the instruction itself.
- **Independent chains**: separate dependency chains interleaved in one loop so their latencies overlap.
- **Inlining, outlining**: replacing a call with the callee's body; moving code into a separate function.
- **Instruction, micro-op**: what the program is made of; the smaller operations an instruction splits into inside the
  core.
- **Instruction selection, register allocation, scheduling**: LLVM's back end: choosing machine instructions for the IR,
  assigning registers (and spilling when they run out), and ordering instructions.
- **Instructions retired**: instructions that completed and were committed, as the performance counters count them;
  exact and repeatable, unlike time.
- **Interleaved A/B run**: verifying a timing change by building the old and new code and alternating their runs,
  comparing round by round, because times drift between runs.
- **IPC**: instructions retired per cycle.
- **IRGen**: the stage that lowers SIL to LLVM IR.
- **Lane, arrangement**: one element slot of a vector register; how the 128 bits are divided (`.16b` sixteen bytes,
  `.8h` eight halfwords, `.4s` four words, `.2d` two doublewords).
- **Latency, throughput**: cycles until an instruction's result is ready; instructions of that kind the core can start
  per cycle.
- **Lazy initialization (`swift_once`)**: running a global's or `static let`'s initializer on first use, guarded by a
  once-token checked on every access.
- **LLVM IR**: the lower-level representation SIL is turned into, where LLVM's general passes run.
- **Load, store, load/store architecture**: moving data from memory into a register, and from a register to memory; an
  architecture where only loads and stores touch memory and arithmetic works on registers.
- **Loop-carried dependency**: a value one iteration computes and the next needs, which stops iterations running in
  parallel unless it is a reduction the vectorizer knows.
- **Loop vectorizer, SLP vectorizer**: LLVM passes that vectorize a loop across iterations, or straight-line scalar
  operations on neighboring data (superword-level parallelism).
- **Mask**: a value with all bits set or clear in each lane, used to select or zero values without a branch.
- **Memory-level parallelism**: several cache misses in flight at once, so their waits overlap.
- **NEON**: Arm's 128-bit SIMD instruction set.
- **Out-of-order execution, window**: running later instructions while earlier ones wait for inputs; the instructions
  in flight the core can choose from (a few hundred).
- **Ownership SSA**: SIL's form in which every value has one owner and the compiler checks copies and destroys.
- **p50**: the median of a benchmark's samples.
- **Performance counters**: the core's hardware counters of cycles, instructions retired, branches, and cache events,
  read by Instruments' CPU Counters.
- **Narrowing, widening**: turning lanes into lanes of half the width, and of twice the width.
- **Pipeline, superscalar**: overlapping the stages of successive instructions; starting several instructions per cycle.
- **Pointer chase**: a loop of loads in which each address is the previous load's result; it measures latency, because
  no two loads can overlap.
- **Prefetching**: loading cache lines before they are asked for, when the hardware detects a pattern, or on request
  (`prfm`).
- **Process model (package-benchmark)**: one process to list the benchmarks, then one per benchmark, each running the
  whole registration closure.
- **Program counter**: the address of the instruction being executed.
- **Quality of service (QoS)**: how urgent a thread's work is, from user-interactive to background; macOS chooses the
  kind of core by it.
- **Reduction**: combining all lanes of a vector into one value (`umaxv`, `addv`).
- **Register, register file**: a storage slot inside the core, the only place it computes.
- **Register renaming**: giving each new result a fresh physical register, so instructions that reuse a register name
  but not its value can run in parallel (removing write-after-read and write-after-write hazards).
- **Reorder buffer, retire**: the queue that keeps in-flight instructions in program order; committing an instruction's
  result once everything before it has completed.
- **Retain, release (ARC)**: incrementing and decrementing a heap object's reference count; Swift's automatic reference
  counting inserts them, and the optimizer removes the pairs it can prove unnecessary.
- **Scalar**: one value at a time, as opposed to SIMD.
- **Scalar replacement (SROA)**: breaking a struct into its fields and keeping each in a register, which the optimizer
  does only if nothing takes the struct's address.
- **Scheduler, issue**: the core's queues that hold instructions until their inputs are ready; sending one to an
  execution unit.
- **SIL (Swift Intermediate Language), SILGen**: the compiler's Swift-aware representation, where inlining,
  specialization, and ARC passes run; the stage that produces it from the type-checked tree.
- **SIMD, vector instruction**: Single Instruction, Multiple Data: one instruction operating on several values at once.
- **Speculation**: running instructions past a branch before its direction is known, and discarding them if the guess
  was wrong.
- **Spill**: storing a register's value to the stack because the compiler ran out of registers or needed its address.
- **SSA (static single assignment)**: a form in which every value is assigned once, which the SIL and LLVM optimizers
  work on.
- **Stack, stack pointer**: the memory a function uses for its frame (saved registers, locals that need an address);
  the register that points at it.
- **Store buffer, store-to-load forwarding**: the queue of stores waiting to reach the cache; passing a stored value
  straight to a later load of the same address, which still takes several cycles.
- **Structure load, structure store (`ld3`, `st4`)**: a load that sorts the members of groups into registers of their
  own, and a store that puts them back in turn.
- **Strict memory safety**: the Swift mode requiring `unsafe` on every use of an unsafe construct.
- **SVE**: Arm's vector instructions for registers that may be longer than 128 bits. No Apple chip has them.
- **System on a chip (SoC)**: processor cores, graphics processor, memory controllers, and other units on one piece of
  silicon.
- **System-level cache**: the cache shared by every core and the GPU on Apple silicon, before main memory.
- **Table lookup (`tbl`, `tbx`)**: an instruction that uses each lane of one register as an index into a table of bytes
  in other registers.
- **Threshold, gate**: a stored limit for a measured count, such as 0 allocations; a check that fails when it's
  exceeded.
- **TLB, page walk**: the core's cache of virtual-to-physical page translations; the lookup through the page tables when
  it misses.
- **Trivial (type)**: a type whose copy is a plain copy of its bytes and whose destruction does nothing (integers,
  structs of them); it costs no ARC.
- **Type metadata, witness table, value witness table**: the run-time descriptions generic code uses for types it cannot
  see: the type's layout, its protocol conformances, and how to copy, move, and destroy it.
- **Unified memory**: one memory, in the chip's package, for processor cores, graphics processor, and Neural Engine.
- **Typed throws**: `throws(E)`, a function that throws one named error type, traveling as a plain value with no box.
- **Vector slot**: one start of one of the core's four vector units; what a vector instruction costs when nothing waits.
- **Vectorization**: turning a loop that handles one element per iteration into one that handles several (16 bytes on
  ARM64) with vector instructions.
- **Vtable**: a class's table of method implementations, through which an overridable method is called.
- **Working set**: the memory a loop touches repeatedly; whether it fits a cache level decides its speed.
- **Wrapping arithmetic (`&+`, `&-`, `&*`)**: Swift's operators that wrap on overflow instead of trapping; one bare
  instruction each.

## Further reading

- Apple's [Tuning your code's performance for Apple
  silicon](https://developer.apple.com/documentation/apple-silicon/tuning-your-code-s-performance-for-apple-silicon)
  says how macOS uses the kinds of cores and what to do about it, and the [Apple Silicon CPU Optimization
  Guide](https://developer.apple.com/documentation/apple-silicon/cpu-optimization-guide) (with a developer account) has
  the sizes of the cores' structures, and tables of latencies and bandwidths, from the people who built them.
- Dougall Johnson's [Apple M1 microarchitecture research](https://dougallj.github.io/applecpu/firestorm.html) measures
  one performance core of the M1, instruction by instruction.
- John Hennessy and David Patterson, *Computer Architecture: A Quantitative Approach*: the textbook behind section 1,
  for pipelines, out-of-order execution, and caches.
- Arm's [A64 instruction set](https://developer.arm.com/documentation/ddi0602/latest) has a page for every instruction,
  and the [Neon intrinsics reference](https://developer.arm.com/architectures/instruction-sets/intrinsics/) the C name
  of each vector instruction.
- The Swift project's [Writing high-performance Swift
  code](https://github.com/swiftlang/swift/blob/main/docs/OptimizationTips.rst) and its [SIL
  reference](https://github.com/swiftlang/swift/blob/main/docs/SIL/SIL.md) go on where section 4 stops. [Section
  4.13](#413-sources-for-this-section) lists the rest.
- LLVM's [Auto-vectorization in LLVM](https://llvm.org/docs/Vectorizers.html) says which loops its vectorizers can
  handle.
- In this series: [Fast Swift for Binary Data](OPTIMIZATION.md) turns what this document explains into techniques,
  [Inside Swift's Inliners](../Writeups/INLINERS.md) continues section 4.2, [Every core, no waiting](CONCURRENCY.md) is
  about using all the cores, and [From Bits to Ciphertext](CRYPTO-FOUNDATIONS.md) about the AES, SHA, and carry-less
  instructions of section 2.9.
<!-- src: Apple's two pages: read through Xcode's documentation search (the guide's overview lists "sizes of key CPU structures and instruction latency and bandwidth tables"; access needs a registered developer account); the others are cited in the sections named -->

<!-- src: definitions adapted from Bytes/OPTIMIZATION.md (2026-11-27) Glossary and the sections of this document where each term is defined -->
