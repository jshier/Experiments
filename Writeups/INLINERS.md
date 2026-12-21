# Inside Swift's inliners: how two Bytes reads become one `rev` instruction

Bytes' `reader.read(UInt32.self)` is a public generic method that, with everything it calls, is fifteen Swift functions
in Bytes and the standard library. Compiled into a client with `-O`, two of those reads come out as two bounds checks,
one load pair, and one byte reverse. This document follows that call through every stage of the Swift compiler, then
explains how its two inliners decide, what each inlining and export annotation changes, and what going wrong looked
like in this repository.
<!-- src: ~/Scratch/inliner-report.noindex/Probe (Client.swift), rebuilt 2026-12-20 with Xcode 27.3's Swift 6.4.4 (notes/INLINERS-update-scratch/client.s: chunkHeader is 12 instructions on the success path and the throw paths); the call tree is section 1.3 -->

**Who it is for.** You write Swift and have a computer science degree, but you have not read a compiler's output. The
only background assumed is what a function call costs and what a compiler is. Terms are built up where they first
appear, and the [Glossary](#glossary) collects them. The CPU side (registers, pipelines, reading ARM64 assembly) is in
[FOUNDATIONS.md](../Bytes/FOUNDATIONS.md), whose [section 4](../Bytes/FOUNDATIONS.md#41-the-pipeline-sil-then-llvm) is
a shorter tour of the same compiler; this document is the deep version of its
[inlining section](../Bytes/FOUNDATIONS.md#42-inlining-and-its-cost-model).

**Where it comes from.** The example is a small probe package that depends on Bytes the way any client would (`Client`),
beside two probes that isolate the annotations (`Layers`, `LayersClient`) and the cost models (`Decisions`). Every
listing of SIL, LLVM IR, and assembly, every cost and benefit, and every count of calls and instructions comes from
that probe. The cases in [section 9](#9-when-inlining-goes-wrong-cases-from-bytes) come from the repository's own
measurements, recorded in `LESSONS.md` and the `RESULTS` files. Statements about what the compiler does with a
function come from its source, `swiftlang/swift` and its LLVM at `main`, December 2026. Each number is followed by an
HTML comment naming its source, invisible in rendered Markdown (the online page shows them on request). The online page
draws the figures marked in the text as interactive diagrams; in the Markdown each has a text version in its place.
<!-- src: ~/Scratch/inliner-report.noindex/Probe/Sources (Client, Layers, LayersClient, Decisions) -->

**The machine and the compiler.** The probe was built for the first version of this document on 2026-12-09 and rebuilt
on 2026-12-20, once, against the current Bytes source, on an Apple M3 Ultra (24 performance and 8 efficiency cores)
with Xcode 27.3's `swiftc`, Swift 6.4.4 (swiftlang-6.4.4.3.6), target `arm64-apple-macosx27.3.0`, SwiftPM's release
configuration (whole-module, default cross-module optimization on). The assembly, the matrix of annotations, and every
optimization remark came out the same as in the first build, so each listing below is that compiler's output.
Two things differ from the first version and are marked where they appear: Bytes' `Load.rawBytes` now covers widths 9
to 15 (section 1.2), and the repository's rules about forced inlining gained the `-Onone` and debug-build findings
(sections 5.5 and 9).
<!-- src: sysctl -n machdep.cpu.brand_string hw.perflevel0.physicalcpu hw.perflevel1.physicalcpu (Apple M3 Ultra, 24, 8) on 2026-12-20; xcrun swift --version (Apple Swift version 6.4.4 (swiftlang-6.4.4.3.6), Target: arm64-apple-macosx27.3.0); notes/INLINERS-update-scratch/client.s, rem/d.yaml, lc.s (identical to ~/Scratch/inliner-report.noindex/client.sil, rpass/) -->

## Contents

- [1. The example: one read through three modules](#1-the-example-one-read-through-three-modules)
  - [1.1 The client](#11-the-client)
  - [1.2 What Bytes runs](#12-what-bytes-runs)
  - [1.3 The call tree](#13-the-call-tree)
- [2. The pipeline: two optimizers, two inliners](#2-the-pipeline-two-optimizers-two-inliners)
- [3. Stage by stage: calls disappear in the SIL inliners](#3-stage-by-stage-calls-disappear-in-the-sil-inliners)
  - [3.1 SILGen: four calls, two of them generic](#31-silgen-four-calls-two-of-them-generic)
  - [3.2 Mandatory passes: transparent functions are already gone](#32-mandatory-passes-transparent-functions-are-already-gone)
  - [3.3 Specialization: the same four calls, now concrete](#33-specialization-the-same-four-calls-now-concrete)
  - [3.4 The early inliner: everything but the semantic calls](#34-the-early-inliner-everything-but-the-semantic-calls)
  - [3.5 Common subexpressions: one `byteCount`](#35-common-subexpressions-one-bytecount)
  - [3.6 The performance inliner: the success path has no calls](#36-the-performance-inliner-the-success-path-has-no-calls)
  - [3.7 IRGen: SIL becomes LLVM IR](#37-irgen-sil-becomes-llvm-ir)
  - [3.8 LLVM: the temporary goes, and two swaps become one](#38-llvm-the-temporary-goes-and-two-swaps-become-one)
  - [3.9 Assembly: a load pair and a reverse](#39-assembly-a-load-pair-and-a-reverse)
- [4. In a loop, inlining is what lets LLVM vectorize](#4-in-a-loop-inlining-is-what-lets-llvm-vectorize)
- [5. The annotations: who can see a body, and who must inline it](#5-the-annotations-who-can-see-a-body-and-who-must-inline-it)
  - [5.1 The annotations side by side](#51-the-annotations-side-by-side)
  - [5.2 Visibility: what crosses the module boundary](#52-visibility-what-crosses-the-module-boundary)
  - [5.3 Cross-module optimization: bodies without annotations](#53-cross-module-optimization-bodies-without-annotations)
  - [5.4 Decision: what the inliners do with a visible body](#54-decision-what-the-inliners-do-with-a-visible-body)
  - [5.5 Unoptimized builds: the one attribute that still inlines](#55-unoptimized-builds-the-one-attribute-that-still-inlines)
- [6. Across a module boundary, measured](#6-across-a-module-boundary-measured)
- [7. How the SIL inliner decides: cost against benefit](#7-how-the-sil-inliner-decides-cost-against-benefit)
- [8. How LLVM decides: cost against a threshold of 50](#8-how-llvm-decides-cost-against-a-threshold-of-50)
- [9. When inlining goes wrong: cases from Bytes](#9-when-inlining-goes-wrong-cases-from-bytes)
- [10. Checking your own code](#10-checking-your-own-code)
- [Glossary](#glossary)
- [Further reading](#further-reading)

## 1. The example: one read through three modules

### 1.1 The client

The probe is a client module that parses the first eight bytes of a PNG chunk: a big-endian length and a four-byte
type. It depends on Bytes through its public API.

```swift
public import Bytes

@inline(never)   // kept out of line so it can be read on its own
public func chunkHeader(_ bytes: RawSpan) throws(BytesError) -> ChunkHeader {
    var reader = BigEndianBytesReader(bytes)
    let length = try reader.read(UInt32.self)
    let type = try reader.read(UInt32.self)
    return ChunkHeader(length: length, type: type)
}
```

The result, at `-O`, is the listing below: the success path in order, with the three throw paths left out (they follow
the `ret` in the object file). No call survives on this path, and the three lines that do the reading are the ones
that matter. Hover an instruction on the online page for what it does.

```asm
chunkHeader:                 ; x0 = address of the 8 bytes, x1 = how many bytes there are
    sub   sp, sp, #0x20      ; make a 32-byte stack frame (only the throw paths call anything)
    stp   x29, x30, [sp, #0x10]   ; save the frame pointer and return address in it
    add   x29, sp, #0x10     ; point the frame pointer at the saved pair
    cmp   x1, #0x4           ; are there at least 4 bytes left for the first read?
    b.lo  throw1             ; no (unsigned lower): jump to the throw path for the first read
    cmp   x1, #0x7           ; are there at least 8 bytes in all?  (x1 > 7)
    b.ls  throw2             ; no (unsigned lower or same): jump to the throw path for the second read
    ldp   w9, w8, [x0]       ; load both 32-bit words at once: w9 = bytes 0-3, w8 = bytes 4-7
    orr   x8, x8, x9, lsl #32 ; put them in one register: x8 = (first << 32) | second
    rev   x0, x8             ; reverse all 8 bytes: both big-endian swaps in one instruction
    ldp   x29, x30, [sp, #0x10]   ; restore the frame pointer and return address
    add   sp, sp, #0x20      ; drop the stack frame
    ret                      ; the two UInt32s come back packed in x0
```
<!-- src: notes/INLINERS-update-scratch/client.s (objdump -d --no-show-raw-insn --symbolize-operands of Client.o from the 2026-12-20 rebuild, `chunkHeader` at 0x44-0x74), Xcode 27.3, Swift 6.4.4, M3 Ultra; same as ~/Scratch/inliner-report.noindex's 2026-12-09 listing -->

`ChunkHeader` is two `UInt32`s, which the Swift calling convention returns together in one 64-bit register: that is
why one `rev x0, x8` can finish the job. The first word ends up in the register's high half, which is where
`ChunkHeader(length:type:)` expects it on a little-endian machine. How LLVM turned two byte swaps into one is
[section 3.8](#38-llvm-the-temporary-goes-and-two-swaps-become-one).

### 1.2 What Bytes runs

`BigEndianBytesReader` is `GenericBytesReader<BigEndianBytes>`, a `~Copyable`, `~Escapable` struct holding a `RawSpan`
and an offset. Its `read` is generic twice over: over the cursor's mode (which fixes the byte order) and over the
integer type. Here is the part of Bytes it runs, as written today:

```swift
// Bytes/ByteOrderedCursors.swift
@export(implementation) @inline(__always)
mutating func read<I: FixedWidthInteger & ConvertibleFromBytes>(_ type: I.Type) throws(BytesError) -> I {
    let value = try peek(I.self)
    _byteOffset &+= MemoryLayout<I>.size
    return value
}

@export(implementation) @inline(__always)
func peek<I: FixedWidthInteger & ConvertibleFromBytes>(_ type: I.Type) throws(BytesError) -> I {
    _assumeInvariant()                                    // tells the optimizer offset <= count
    guard likely(span.byteCount &- _byteOffset >= MemoryLayout<I>.size) else { throw .insufficientData }
    let raw = unsafe Load.rawBytes(I.self, from: span, at: _byteOffset)
    return switch Mode.byteOrder { case .bigEndian: I(bigEndian: raw); case .littleEndian: I(littleEndian: raw) }
}

// Bytes/BytesReader.swift: an internal enum, visible to inlined code
@usableFromInline @unsafe enum Load {
    @unsafe @inlinable @inline(__always)
    static func native<I: FixedWidthInteger & ConvertibleFromBytes>(_: I.Type, from span: RawSpan, at offset: Int) -> I {
        unsafe span.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: I.self)
    }
}
```
<!-- src: Bytes/Sources/Bytes/ByteOrderedCursors.swift (`peek`, `read`, trimmed of comments), Bytes/Sources/Bytes/BytesReader.swift (`Load`, `native`; `_assumeInvariant`), Bytes/Sources/Bytes/Builtins.swift (`likely`, `assume`), read 2026-12-20 -->

`Load.rawBytes` (in `ByteRepresentable.swift`, not shown) switches on `MemoryLayout<R>.size`: sizes 1, 2, 4, 8, and 16
call `native` and reinterpret the integer with `bitCast`; sizes 9 to 15 are two overlapping 64-bit loads joined in a
`UInt128`; the remaining odd widths load directly. The switch costs nothing at run time once the size is a constant,
and it only becomes one after the generic parameter is replaced by `UInt32`. (The 9 to 15 case is new since the first
version of this document; it does not run for the example.) Below Bytes, the standard library supplies
`RawSpan.byteCount`, `unsafeLoadUnaligned`, `UnsafeRawPointer.loadUnaligned`, `bitCast`, `init(bigEndian:)`, and
`byteSwapped`, and at the bottom three builtins: `Builtin.loadRaw`, `Builtin.int_bswap_Int32`, and the two hints
`Builtin.assume_Int1` and `Builtin.int_expect_Int1`. **Builtins** are the compiler's own primitives; each becomes an
LLVM instruction or intrinsic.
<!-- src: Bytes/Sources/Bytes/ByteRepresentable.swift (`Load.rawBytes`: cases 1, 2, 4, 8, 16, 9...15, default); ~/Scratch/inliner-report.noindex/client.sil -->

Every function on that list carries an annotation that makes its body visible to the client: without one, the client
could only call it. [Section 5](#5-the-annotations-who-can-see-a-body-and-who-must-inline-it) explains each, and
[section 6](#6-across-a-module-boundary-measured) shows what happens without them. Note the pairing: public generic API
is `@export(implementation) @inline(__always)`, the internal enum `Load` and its members are
`@usableFromInline`/`@inlinable`, not `@export(implementation)`. A 6.5-development compiler fails SIL verification on an
`@export(implementation)` member of an internal or `package` type under `-enable-testing`, which every debug SwiftPM
build passes (swiftlang/swift#90225, fixed upstream after that toolchain), so the repository's rule is
`@export(implementation)` for generic code and stored properties of public types, and `@inlinable`/`@usableFromInline`
inside internal and `package` types.
<!-- src: LESSONS.md "A benchmark pass on the M3 Ultra: `@export`, CMO, bounds that wrapped, parking workers (2026-12-05)" ("Not inside an internal or `package` type"); AGENTS.md "Swift style" -->

### 1.3 The call tree

<!-- viz: inl-calltree -->
The call tree of `chunkHeader(_:)`, indented by call depth, one row per function. Every row below the first is inlined
in the result. Modules: C is the client, B is Bytes, S is the standard library, X is a builtin (becomes LLVM IR). The figure folds the rows into their callers in the order the compiler inlines them: the `@_transparent` rows and their builtins were already gone when Bytes was compiled, the early inliner takes everything else but `RawSpan.byteCount`, and the performance inliner takes that.

```text
C chunkHeader(_:)                      @inline(never)
  B GenericBytesReader.init(_:)        @export(implementation)
  B read(_:) (twice)                   @export(implementation) @inline(__always)
    B peek(_:)                         @export(implementation) @inline(__always)
      B _assumeInvariant()             @export(implementation) @inline(__always)
        B assume(_:)                   @_transparent
          X Builtin.assume_Int1
      B likely(_:)                     @_transparent
        X Builtin.int_expect_Int1
      S RawSpan.byteCount              @_alwaysEmitIntoClient @_semantics
      B Load.rawBytes(_:from:at:)      @inlinable @inline(__always)
        B Load.native(_:from:at:)      @inlinable @inline(__always)
          S RawSpan.unsafeLoadUnaligned        @_alwaysEmitIntoClient
            S RawSpan._start()                 @_alwaysEmitIntoClient
            S UnsafeRawPointer.loadUnaligned   @inlinable @_alwaysEmitIntoClient
              X Builtin.loadRaw
        S bitCast(_:to:)               @_transparent
      B BigEndianBytes.byteOrder       @inlinable @inline(__always)
      S FixedWidthInteger.init(bigEndian:)     @inlinable
        S UInt32.byteSwapped           @_transparent
          X Builtin.int_bswap_Int32
  C ChunkHeader.init(length:type:)     memberwise
```
<!-- /viz -->
<!-- src: ~/Scratch/inliner-report.noindex/client.sil and trace-chunk.txt (the callees at SILGen and after each pass), attributes from Bytes/Sources/Bytes and the Swift 6.4.4 standard library; 18 Swift functions = 2 client, 9 Bytes, 7 standard library, plus 4 builtins -->

## 2. The pipeline: two optimizers, two inliners

Swift compiles in two halves. The front half works on **SIL** (Swift Intermediate Language), which still knows Swift's
types, generics, protocols, ownership, and reference counting. The back half is **LLVM**, which sees only integers,
pointers, structs of them, and calls. Each half has its own inliner, and they decide differently: the SIL inliner can
see that a call is generic or that an argument is a closure, which LLVM can't; LLVM can see what the code costs as
machine operations, which SIL can only estimate.

<!-- viz: inl-pipeline -->
Stations in the order a file passes through them at `-O`, with the places a body gets inlined marked. The figure sends `chunkHeader(_:)` through them as a token carrying its calls left on the success path and on the throw paths (4 and 0 after SILGen, 2 and 4 after the early inliner, 1 and 4 after CSE, 0 and 4 after the performance inliner, 0 and 6 after IRGen, 0 and 5 in the object file), with callee bodies flowing in from the swiftmodules at the early and performance inliners.

| Half | Station | What happens | Inlining here |
|---|---|---|---|
| Swift: SIL | Parse and SILGen | raw SIL from the checked syntax tree | none |
| Swift: SIL | Mandatory passes | diagnostics, on every build, `-Onone` too | `@_transparent`, then `@inline(always)` |
| Swift: SIL | High-level SIL | devirtualizer, generic specializer, ARC | the early inliner |
| Swift: SIL | CMO, serialize | a library's bodies go into its `.swiftmodule` | none |
| Swift: SIL | Mid and low-level SIL | closure specialization, signature optimization | the performance inliner, twice |
| LLVM | IRGen | SIL becomes LLVM IR | none |
| LLVM | Simplification | SROA, InstCombine, Swift's ARC optimizer | the always-inliner, the CGSCC inliner |
| LLVM | Optimization | the vectorizers, function merging | none |
| LLVM | Code generation | instruction selection, register allocation | none |
<!-- /viz -->

The library's own compile ends with its `.swiftmodule`; a client's compile reads the bodies serialized there and runs
them through its own performance pipeline, which is why inlining across modules happens in the client.

### What runs where

- **Mandatory pipeline**, every build, `-Onone` included. Its `MandatoryInlining` pass inlines `@_transparent` callees;
  a separate pass at its end inlines `@inline(always)` callees. Both devirtualize first and inline recursively. Neither
  weighs cost.
- **High-level SIL** (`-O`). Within each function's run of passes the order is devirtualizer, generic specializer,
  devirtualizer again, ARC optimization, then the inliner. At this level it is the **early inliner**, which skips
  functions the optimizer still needs to recognise by name: `@_semantics` functions such as array and span counts,
  functions with `@_effects`, and availability checks.
- **Serialization.** A library's compile writes its inlinable bodies to the `.swiftmodule` here, after the early
  inliner and before any `@_semantics` function is inlined, so a client receives bodies that are already partly
  optimized but still name `RawSpan.byteCount` as a call its own optimizer can recognise. Cross-module optimization,
  which picks extra bodies to serialize, runs just before.
- **Mid- and low-level SIL.** The **performance inliner** runs twice more, with nothing held back except the standard
  library's `inline_late` functions; closure specialization and function signature optimization run between and after.
- **LLVM.** IRGen lowers SIL; LLVM's **always-inliner** handles `alwaysinline` functions; the **CGSCC inliner** walks the
  call graph bottom-up, interleaved with the passes that simplify each function (SROA, EarlyCSE, InstCombine, Swift's
  ARC optimizer, SimplifyCFG); then the loop and SLP vectorizers, function merging, and the back end.

The SIL pass manager also visits functions bottom-up, callees before callers, and every time the inliner inlines
something into a function, that function's passes restart (up to 20 times), so the specializer gets another look at
what the inlined code exposed. That loop is how `read`, specialized, inlined, exposed `peek`, which then specialized
and inlined in turn.
<!-- src: swiftlang/swift lib/SILOptimizer/PassManager/PassPipeline.cpp and PassManager.cpp (main, December 2026), read for the first version of this document; Tools/sil-trace output in ~/Scratch/inliner-report.noindex/trace-chunk.txt -->

## 3. Stage by stage: calls disappear in the SIL inliners

The figure counts the calls left in `chunkHeader(_:)` after each stage, split into calls on the success path and calls
on the throw paths. The SIL counts come from `Tools/sil-trace`, which prints the function after every pass that
changed it; IR and assembly come from `-emit-ir` and `objdump`.

<!-- viz: inl-stages -->
Calls left in `chunkHeader(_:)` after each stage.

| Stage | Calls on the success path | Calls on the throw paths |
|---|---:|---:|
| 1. SILGen | 4 | 0 |
| 2. Mandatory (in Bytes, earlier) | 4 | 0 |
| 3. Specializer | 4 | 0 |
| 4. Early inliner | 2 | 4 |
| 5. CSE | 1 | 4 |
| 6. Performance inliner | 0 | 4 |
| 7. IRGen | 0 | 6 |
| 8. LLVM | 0 | 6 |
| 9. Assembly | 0 | 5 |
<!-- /viz -->
<!-- src: Tools/sil-trace --target Probe Client 'chunkHeader' 'apply|try_apply|function_ref' (~/Scratch/inliner-report.noindex/trace-chunk.txt: "before SILGen Passes", "GenericSpecializer", "EarlyPerfInliner", "CSE", "PerfInliner"); IR counts from client.unopt.ll and client.ll; assembly call sites from the object file (client.s, 5 `bl`s after the `ret`) -->

The success path loses its last call in the performance inliner. What is left are the throw paths' calls into the
runtime, which are meant to stay out of line.

### 3.1 SILGen: four calls, two of them generic

SILGen turns the type-checked syntax tree into **raw SIL**. Nothing is inlined yet. Each `read` is a `try_apply` of the
generic function with its substitutions written out, `<BigEndianBytes, UInt32>`, and the result comes back indirectly
through a stack slot (`@out`), because generic code can't know its size. The reader lives in a box (`alloc_box`) until
later passes prove it can be a plain value.

```sil
%3  = alloc_box ${ var GenericBytesReader<BigEndianBytes> }, var, name "reader"
%8  = function_ref @GenericBytesReader<>.init(_:) : $<τ_0_0 where τ_0_0 : ByteAlignedCursorMode> …
%9  = apply %8<BigEndianBytes>(%7, %6)
%11 = alloc_stack $UInt32
%16 = function_ref @GenericBytesReader<>.read<A>(_:) : $<τ_0_0 …><τ_1_0 where τ_1_0 : ConvertibleFromBytes, τ_1_0 : FixedWidthInteger>
      (@thick τ_1_0.Type, @inout GenericBytesReader<τ_0_0>) -> (@out τ_1_0, @error BytesError)
try_apply %16<BigEndianBytes, UInt32>(%11, %13, %15), normal bb1, error bb3
  …                                       // the same again for the second read, then:
%38 = function_ref @ChunkHeader.init(length:type:)
%39 = apply %38(%21, %34, %37)
```
<!-- src: ~/Scratch/inliner-report.noindex/client.silgen (`-emit-silgen`), Swift 6.4.4; trace-chunk.txt "before SILGen Passes" (12 distinct function_ref/apply lines, 4 calls on the success path) -->

### 3.2 Mandatory passes: transparent functions are already gone

Before any optimization, every SIL function goes through the **mandatory pipeline**: diagnostics (definite
initialization, ownership and move checking, lifetime checking for `~Escapable` values) and **mandatory inlining**,
which inlines every `@_transparent` function, at every optimization level, `-Onone` included. For Bytes this ran when
Bytes itself was compiled: `likely(_:)` and `assume(_:)` are `@_transparent`, so the bodies of `peek` and
`_assumeInvariant` saved in Bytes' module already contain the builtins in their place. The same holds for the standard
library's `byteSwapped`.

```swift
// Bytes/Builtins.swift
@_transparent
public func likely(_ condition: Bool) -> Bool {
    Bool(Builtin.int_expect_Int1(condition._value, true._value))
}

@unsafe @usableFromInline @_transparent
func assume(_ condition: Bool) {
    _ = Builtin.assume_Int1(condition._value)
}
```
<!-- src: Bytes/Sources/Bytes/Builtins.swift (`likely`, `assume`), read 2026-12-20 -->

### 3.3 Specialization: the same four calls, now concrete

The **generic specializer** copies each generic callee whose body it can see, substitutes the concrete types, and
redirects the call. The copies get a `Tg5` suffix in their mangled names. Nothing is inlined yet, but every type is now
known: `read` returns a `UInt32` in a register instead of through memory, and `Mode.byteOrder` inside it is now
`BigEndianBytes.byteOrder`, a function returning a constant. The optimization record says:

```text
Specialized function Bytes.GenericBytesReader<>.init(_:) with type
  (@owned RawSpan, @thin GenericBytesReader<BigEndianBytes>.Type) -> @owned GenericBytesReader<BigEndianBytes>
Specialized function Bytes.GenericBytesReader<>.read<A>(_:) with type
  (@thick UInt32.Type, @inout GenericBytesReader<BigEndianBytes>) -> (UInt32, @error BytesError)
```
<!-- src: ~/Scratch/inliner-report.noindex/rpass/ and trace-chunk.txt "GenericSpecializer" (the `Tg5` function_refs); Tools/remarks --passes sil-generic-specializer -->

### 3.4 The early inliner: everything but the semantic calls

The **early performance inliner** inlines the four calls: both specialized `read`s (and the `peek`, `rawBytes`,
`native`, `byteOrder`, and `init(bigEndian:)` inside them), the initializer, and `ChunkHeader.init`. Inlined, the calls
inside those bodies become visible in `chunkHeader`: six of them. Two are `RawSpan.byteCount`, which the early inliner
deliberately leaves alone because it carries `@_semantics("fixed_storage.get_count")`: semantic functions stay whole
until the passes that understand them (bounds-check and array optimizations) have run. The other four are on the throw
paths: an availability check and `swift_willThrowTypedImpl`, the runtime hook that lets a debugger stop where a typed
error is thrown.

```sil
%_ = function_ref @RawSpan.byteCount.getter        // @_semantics: kept for now
%_ = apply %_(%_)
%_ = function_ref @RawSpan.byteCount.getter
%_ = apply %_(%_)
%_ = function_ref @_stdlib_isOSVersionAtLeastOrVariantVersionAtLeast   // throw path
%_ = function_ref @swift_willThrowTypedImpl                            // throw path
  … and the same pair for the second read's throw
```
<!-- src: ~/Scratch/inliner-report.noindex/trace-chunk.txt "EarlyPerfInliner (early-inline) 18 lines" (2 byteCount getters, 4 throw-path function_refs: 2 pairs) -->

### 3.5 Common subexpressions: one `byteCount`

With both reads in one function, **common subexpression elimination** (CSE) sees two calls of the same getter on the
same span. The getter has no side effects, so the second call is replaced by the first's result. Five calls are left.
<!-- src: trace-chunk.txt "CSE (cse)" (one byteCount getter left with the four throw-path calls) -->

### 3.6 The performance inliner: the success path has no calls

The mid-level **performance inliner** inlines `byteCount`, which is now allowed. The success path has no calls left.
The remaining passes then clean up: the reader's box became a value, its offset became the constants 0, 4, and 8, the
`switch` on the size folded to the 4-byte case, the `switch` on the byte order folded to the big-endian case, and
`_assumeInvariant`'s conditions became the constant `true` (`-1` as an `Int1`) once the offsets were known. This is the
optimized SIL that IRGen receives, trimmed of debug values:

```sil
bb0(%0 : $RawSpan):
  %5  = struct_extract %0, #RawSpan._count
  %7  = builtin "assumeNonNegative_Int64"(%6)
  %12 = integer_literal $Builtin.Int64, 4
  %13 = builtin "cmp_sge_Int64"(%7, %12)                 // count >= 4
  %14 = builtin "int_expect_Int1"(%13, %8)               // likely(…)
  cond_br %14, bb1, bb2
bb1:
  %18 = struct_extract %17, #UnsafeRawPointer._rawValue
  %19 = pointer_to_address %18 to [align=1] $*UInt32
  %21 = load %20
  %22 = builtin "int_bswap_Int32"(%21)                 // length
  %30 = builtin "ssub_with_overflow_Int64"(%7, %12, %29)
  %32 = builtin "cmp_sge_Int64"(%31, %12)                // count - 4 >= 4
  cond_br %33, bb6, bb7
bb6:
  %52 = index_raw_pointer %18, %51                       // + 4
  %55 = load %54
  %56 = builtin "int_bswap_Int32"(%55)                 // type
  %60 = struct $ChunkHeader (%24, %58)
  return %60
bb2:                                                     // and bb7: the throw paths
  %35 = enum $BytesError, #BytesError.insufficientData!enumelt
  %42 = apply %41(…)                                     // availability check
  %45 = apply %44<BytesError>(%36)                      // swift_willThrowTypedImpl
```
<!-- src: ~/Scratch/inliner-report.noindex/client.sil (`-emit-sil`, `chunkHeader` after the whole SIL pipeline) -->

The optimization record shows the cost model at work on the two calls that weren't forced: the initializer, which is
only `@export(implementation)`, and the memberwise `ChunkHeader.init`:

```text
specialized Bytes.GenericBytesReader<>.init(_:) inlined into Client.chunkHeader(_:) (cost = 1, benefit = 20)
Client.ChunkHeader.init(length:type:) inlined into Client.chunkHeader(_:) (cost = 0, benefit = 20)
```
<!-- src: ~/Scratch/inliner-report.noindex/rpass/ (`-Rpass=sil-inliner`, Client) -->

### 3.7 IRGen: SIL becomes LLVM IR

**IRGen** lowers each SIL instruction to LLVM IR. Builtins map one to one: `int_bswap_Int32` becomes
`@llvm.bswap.i32`, `int_expect_Int1` becomes `@llvm.expect.i1`, `assume_Int1` becomes `@llvm.assume`. Returning
`ChunkHeader` follows the Swift calling convention: two `UInt32`s fit one 64-bit register, so IRGen writes them to a
stack temporary and reloads it as an `i64` (`%temp-coercion.coerced`). Throwing a `BytesError` as a typed error also
needs its witness table for `Error`, fetched through a lazy accessor: two more calls, on the throw paths.

```llvm
  %11 = load i32, ptr %._value, align 1
  %12 = call i32 @llvm.bswap.i32(i32 %11)
  …
  %26 = load i32, ptr %._value1, align 1
  %27 = call i32 @llvm.bswap.i32(i32 %26)
  store i32 %12, ptr %temp-coercion.coerced.length._value, align 8
  store i32 %27, ptr %temp-coercion.coerced.type._value, align 4
  %29 = load i64, ptr %28, align 8
  ret i64 %29
```
<!-- src: ~/Scratch/inliner-report.noindex/client.unopt.ll (`-emit-ir -Xfrontend -disable-llvm-optzns`), `chunkHeader` success path -->

### 3.8 LLVM: the temporary goes, and two swaps become one

LLVM's **SROA** pass (scalar replacement of aggregates) removes the stack temporary: its two stores and one load become
shifts and an `or` that build the `i64` in a register. **InstCombine** then recognises `bswap(a) | bswap(b) << 32` as
the byte reverse of `b | a << 32`, which is one `@llvm.bswap.i64`. LLVM's own inliner has nothing to do here: every call
left is to a runtime function with no body in this module, or to the witness table accessor, which IRGen marks
`noinline`. Its remarks say so:

```llvm
  %17 = load i32, ptr %16, align 1
  %19 = load i32, ptr %18, align 1
  %22 = shl nuw i64 %21, 32
  %23 = or disjoint i64 %22, %20
  %… = tail call i64 @llvm.bswap.i64(i64 %23)
```

```text
'lazy protocol witness table accessor for type BytesError and conformance BytesError' not inlined into
  'chunkHeader(_:)' because it should never be inlined (cost=never): noinline function attribute
swift_willThrowTypedImpl will not be inlined into chunkHeader(_:) because its definition is unavailable
```
<!-- src: ~/Scratch/inliner-report.noindex/client.ll (`-emit-ir`, optimized) and `-save-optimization-record` remarks for the `inline` pass -->

### 3.9 Assembly: a load pair and a reverse

The back end selects instructions and allocates registers. The two adjacent 32-bit loads become one `ldp` (load pair);
the 64-bit byte reverse is `rev`. The listing is in [section 1.1](#11-the-client). On the throw paths, the two
`swift_willThrowTypedImpl` calls were merged into one shared tail, so the object file has five call sites, all after
the `ret`.
<!-- src: notes/INLINERS-update-scratch/client.s (the `bl`s at 0x94, 0x9c, 0xd0, 0xd8, 0xec of the 2026-12-20 object file: the availability check, the witness accessor, and one shared willThrow tail) -->

## 4. In a loop, inlining is what lets LLVM vectorize

The same read in a loop shows why inlining matters beyond saving a call. This sums big-endian 16-bit words until the
input runs out:

```swift
@inline(never)
public func sumWords(_ bytes: RawSpan) -> UInt32 {
    var reader = BigEndianBytesReader(bytes)
    var sum: UInt32 = 0
    while let word = try? reader.read(UInt16.self) { sum &+= UInt32(word) }
    return sum
}
```

After the SIL inliners, the loop body is a load, a `bswap.i16`, an add, and the bounds test from `peek`. Because the
test compares against `byteCount - offset` and the offset grows by exactly 2, LLVM can compute the trip count before
the loop starts. That makes it a counted loop, which the **loop vectorizer** handles. Its remark: `vectorized loop
(vectorization width: 8, interleaved count: 2)`, that is, eight 16-bit lanes per 128-bit register, two registers per
iteration. The vector loop, from the object file:

```asm
loop:                              ; x10 walks the input; x11 counts the bytes still to go (in 16-byte steps)
    ldp      q4, q5, [x10, #-0x10] ; load 32 bytes into two vector registers: 16 words
    rev16.16b v4, v4               ; swap the two bytes of every 16-bit word in v4: 8 big-endian reads at once
    rev16.16b v5, v5               ; the same for v5
    uaddw2.4s v1, v1, v4           ; widen v4's top four words to 32 bits and add them to the running sums in v1
    uaddw.4s  v0, v0, v4           ; widen v4's bottom four words and add them to v0
    uaddw2.4s v3, v3, v5           ; the same for v5's top four words, into v3
    uaddw.4s  v2, v2, v5           ; and its bottom four, into v2
    add      x10, x10, #0x20       ; move on 32 bytes
    subs     x11, x11, #0x10       ; count down 16 (and set the flags)
    b.ne     loop                  ; not zero yet: go round again
```
<!-- src: notes/INLINERS-update-scratch/client.s (`sumWords`, 0x188-0x1ac of the 2026-12-20 object file: ldp q4, q5; rev16.16b ×2; uaddw2.4s/uaddw.4s ×4; subs; b.ne); the remark from Tools/remarks --target Probe Client --function sumWords on 2026-12-09 ("vectorized loop (vectorization width: 8, interleaved count: 2)") -->

None of this is possible while `read` is a call: the vectorizer works on one loop body, and a call it can't see into is a
wall. The SIL inliner put the body in the loop; LLVM did the rest. The [cases](#9-when-inlining-goes-wrong-cases-from-bytes)
below include loops where a single call left in the body cost far more than the call itself.

## 5. The annotations: who can see a body, and who must inline it

Two separate questions decide whether a library function is inlined into a client. First, **can the client see the body
at all?** A module normally exports only declarations; a body crosses the module boundary only if it is serialized into
the `.swiftmodule`. Second, **given the body, should the inliner use it?** That is the cost model's call, unless an
annotation overrides it. The table separates the two.

### 5.1 The annotations side by side

<!-- viz: inl-annotations -->
| Annotation | Body visible to clients | Library still emits its own copy | Inlining decision | Use it for |
|---|---|---|---|---|
| none | Only if default CMO serializes it: small, public, referring only to public things | Yes | Cost model | Most code |
| `@inlinable` | Yes, and it becomes ABI: clients may run an old copy | Yes | Cost model | Non-generic public API whose body may be inlined |
| `@usableFromInline` | No (declaration only) | Yes | n/a | Internal helpers that inlinable bodies call |
| `@export(implementation)` (SE-0497; `@_alwaysEmitIntoClient` before it) | Yes | **No**: each client emits it | Cost model | Generic API: no unspecialized copy in the library |
| `@export(interface)` (SE-0497) | **No**, even with CMO | Yes | Never inlined across modules | Bodies that must stay replaceable |
| `@_transparent` | Yes | Yes | Always, in the mandatory pipeline, even at `-Onone` | Tiny wrappers over builtins |
| `@inline(__always)` | Doesn't change visibility | n/a | At `-O`, skips the SIL cost test if the caller has under 64 blocks or the callee at most 64. Nothing at `-Onone`; LLVM never hears of it | Hot helpers |
| `@inline(always)` (SE-0496) | On public declarations it implies `@inlinable` | n/a | Inlined in the mandatory pipeline at every level, never weighed | When the hint was declined |
| `@inline(never)` | Doesn't change visibility | n/a | Never, in SIL and in LLVM (`noinline`) | Cold paths, measurement |
| `@frozen` | Exposes the type's layout | n/a | Lets clients keep values in registers under library evolution | Public structs and enums in resilient modules |
<!-- /viz -->
<!-- src: swiftlang/swift lib/SILOptimizer/Transforms/PerformanceInliner.cpp, lib/SILOptimizer/Mandatory/MandatoryInlining.cpp, lib/SILOptimizer/IPO/CrossModuleOptimization.cpp, SE-0193, SE-0260, SE-0496, SE-0497 (main, December 2026); the matrix in section 6 confirms the visibility and copy columns on Swift 6.4.4; LESSONS.md 2026-12-11 "Debug test time is `for … in` over ranges" for `@inline(always)` at `-Onone` -->

### 5.2 Visibility: what crosses the module boundary

`@inlinable` (SE-0193) serializes the body and keeps the library's symbol, so clients either inline the body or call
the library. Because clients keep the copies they inlined, the body is part of the library's **ABI**: under library
evolution, a new version of the library can't change what old clients already compiled in. Anything an inlinable body
names must be public or `@usableFromInline`, which makes an internal declaration's symbol ABI-public without exposing
its body.

`@export(implementation)` (SE-0497) is the new spelling of the old `@_alwaysEmitIntoClient`: the compiler source calls
the old one its "historical spelling", and both give the function a `PublicNonABI` linkage. The body is serialized, and
the library emits no symbol, so every client compiles its own copy. For generic code that is free, since a client
specializes anyway; and the library sheds the unspecialized copy nobody calls. For non-generic code that isn't inlined,
it means one copy per client module. `@export(interface)` is the opposite (formerly `@_neverEmitIntoClient`): the
symbol only, never the body, which also keeps cross-module optimization away. `@export` can't be combined with
`@inlinable` or `@usableFromInline`.

Three limits turned up in Bytes, each from a compiler error or a measurement. `@export(implementation)` refuses what
`@inlinable` allows: partially consuming a stored property of a non-frozen `@usableFromInline` type inside it is an
error ("cannot partially consume … within a function annotated `@_alwaysEmitIntoClient`"), so four of `AsyncQueue`'s
members stayed `@inlinable`; on a type declaration it is a silent no-op. An `@export(interface)` declaration can't be
combined with `@usableFromInline`, and an internal or `package` one can't be called from `@inlinable` code: it is for
public API only. And the internal-type crash from [section 1.2](#12-what-bytes-runs) applies to every
`@export(implementation)` member of a non-public type.
<!-- src: LESSONS.md "A benchmark pass on the M3 Ultra: `@export`, CMO, bounds that wrapped, parking workers (2026-12-05)" (the three bullets under "`@export` and cross-module optimization"); swiftlang/swift#90225 -->

`@_transparent` implies `@inlinable` on a public function, and adds the mandatory inlining. Its inlined code takes the
caller's debug location, which is why a debugger never stops inside `likely(_:)`. Use it only for thin wrappers over
builtins: it can't be turned off, and it inlines into debug builds too.

### 5.3 Cross-module optimization: bodies without annotations

The driver adds `-enable-default-cmo` to every optimized build that isn't built for library evolution, and SwiftPM's
release builds are whole-module, which **cross-module optimization** (CMO) needs. Default CMO serializes a public
function's body if its SIL cost is at most 20 units (400 for a generic function) and it refers only to public
declarations, no Clang declarations, and no non-public stored properties. That is why `plainGeneric` and `plainSmall`
in the [matrix](#6-across-a-module-boundary-measured) were inlined with no annotation, and `plainLarge` wasn't.
`-cross-module-optimization` (the aggressive mode) lifts the size limits for generic functions and makes the internal
functions they call public. Neither applies to a module built with library evolution, such as Apple's SDK frameworks,
where only annotated bodies cross.

In Bytes, default CMO is load-bearing. Turning it off (`-disable-cmo`, the driver flag; `-Xfrontend -disable-cmo` is
overridden) made the bit-reading rows 267% slower: small public bodies, small getters, and the synthesized `==` of a
public enum (`BitOrder`, called 14 times in a hot loop) no longer crossed the module boundary. A mark matters only for
what CMO doesn't carry: generics and large bodies.
<!-- src: swiftlang/swift lib/SILOptimizer/IPO/CrossModuleOptimization.cpp and lib/Frontend (main, December 2026); LESSONS.md "A benchmark pass on the M3 Ultra: `@export`, CMO, bounds that wrapped, parking workers (2026-12-05)" ("Default CMO is load-bearing": Bits rows +267%); Bytes/Benchmarks/RESULTS.md "2026-12-05, M3 Ultra: a benchmark pass, `@export`, and bounds that wrapped" -->

### 5.4 Decision: what the inliners do with a visible body

`@inline(__always)` becomes `[heuristic_always_inline]` in SIL, and the performance inliners take such a call without
weighing it, as long as the caller has fewer than 64 basic blocks or the callee has at most 64. Past that, it is weighed
like any other call, which is how Brotli's match search came to be declined ([section 9](#9-when-inlining-goes-wrong-cases-from-bytes)).
`@inline(always)` becomes `[always_inline]` and is inlined by the mandatory pipeline, at `-Onone` too; it can't be
combined with `@usableFromInline`, and the compiler gives no error if a call can't be inlined (one it can't
devirtualize, say). `@inline(never)` stops inlining of that function only: calls inside it are inlined as usual, and
IRGen marks it `noinline` for LLVM.

**LLVM never sees the hints.** IRGen emits `noinline` for `@inline(never)`, but nothing for `@inline(__always)` or
`@inline(always)`; the source says "We do not currently transfer AlwaysInline since doing so results in test
failures". A call the SIL inliner declined reaches LLVM as an ordinary call, weighed against a threshold of 50.
<!-- src: swiftlang/swift lib/SILOptimizer/Transforms/PerformanceInliner.cpp (the 64-block rule), lib/IRGen/GenFunc.cpp / IRGenModule (the "We do not currently transfer AlwaysInline" comment), main, December 2026 -->

### 5.5 Unoptimized builds: the one attribute that still inlines

Debug builds run the mandatory pipeline and nothing else, so only two things inline at `-Onone`: `@_transparent`, and
`@inline(always)`. `@inline(__always)` is a hint for the performance inliner, which doesn't run, and leaves a call.
That matters because a debug build's cost is where tests run. Bytes' `ByteGroup.init(integerLiteral:)`, called per
element in tests, is now `@inline(always)`: a probe showed that a generic body inlined into a concrete caller is concrete
there (a generic `a &+ b` became a plain add), where the unspecialized one calls through metadata at every element.
It can't reach the standard library's iterators: a `for … in` over a range at `-Onone` calls libswiftCore's unspecialized
`IndexingIterator.next()` for each element, which fetched tuple type metadata every time (88 ns an element against 14
for a `while` loop). Hot loops in code that tests run in debug are `while` loops, and a test builds its bodies once.

One more debug-build trap comes from inlined bodies: SwiftPM did not always recompile a client after a body-only change
to an inlined function in another module (an `@inline(always)` body in Bytes, then an `@export(implementation)
@inline(__always)` one under the Swift Build backend, whose log doesn't say whether the client was rebuilt), so a test
ran the old body, passing with the fix reverted. After changing an inlinable body, touch the clients' files before
believing a test or a measurement.
<!-- src: LESSONS.md "Debug test time is `for … in` over ranges (2026-12-11)" (88 ns against 14 for a `while` loop at one thread; `@inline(__always)` leaves a call at -Onone, `@inline(always)` inlines it; the generic `a &+ b` probe); "A benchmark pass on the M3 Ultra: `@export`, CMO, bounds that wrapped, parking workers (2026-12-05)" (SwiftPM debug builds didn't recompile a test file; again 2026-12-06); "A child task can't be raised above its parent, and other priority traps (2026-12-11)" (SwiftPM didn't recompile a client after a body-only change to an `@export(implementation)` function) -->

## 6. Across a module boundary, measured

To see each annotation on its own, the probe has a library module, `Layers`, with one small body, `x.byteSwapped &+ 1`,
under each annotation, and a client module that calls each one with a `UInt32` from its own `@inline(never)` function.
Built with SwiftPM in release (whole-module, default CMO on), Swift 6.4.4 on Xcode 27.3 (the table is the same on the
2026-12-09 build):

<!-- viz: inl-matrix -->
| Library function | In `Layers.o` | In the client | Client instructions |
|---|---|---|---:|
| `plainGeneric<T>`, no annotation | Generic copy (99 instructions) | Specialized and inlined: default CMO carried the body | 2 |
| `@inlinable` | Generic copy | Specialized and inlined | 2 |
| `@export(implementation)` | **Nothing** | Specialized and inlined | 2 |
| `@_transparent` | Generic copy | Inlined (mandatory) | 2 |
| `@export(interface)` | Generic copy | Generic call: metadata, witness table, the 99-instruction body | 15 + call |
| `@inlinable @inline(never)` | Generic copy | A specialized copy in the client, called | 1 + 3 |
| `plainSmall(UInt32)`, no annotation | Function | Inlined: default CMO carried the body | 2 |
| `@export(interface)`, non-generic | Function | Called | 1 + call |
| `plainLarge(UInt32)`, no annotation | Function | Called: too large for default CMO | 1 + call |
<!-- /viz -->
<!-- src: ~/Scratch/inliner-report.noindex/Probe/Sources/Layers and LayersClient; Layers.o and LayersClient.o disassembled (nm, objdump) on 2026-12-09, and LayersClient.o again on 2026-12-20 (notes/INLINERS-update-scratch/lc.s: callPlainSmall is `rev`, `add`, `ret`; the four generic callers and callPlainLarge, callInlinableNeverGeneric, callExportInterfaceSmall are single branches or calls; callExportInterfaceGeneric has the metadata and witness-table calls) -->

Four things stand out.

- **The unannotated generic function was inlined.** Default cross-module optimization serialized its small body, and
  the client specialized and inlined it like an `@inlinable` one. A larger body wouldn't have been: `plainLarge`, about
  25 lines, stayed a call.
- **`@export(implementation)` is the only one with no generic copy in the library.** Each of the others left an exported
  generic symbol marked `[no dead strip]`, so it survives into every executable that links the library; behind them is
  a 99-instruction unspecialized body (LLVM merged the identical ones). That copy is what a caller gets when it can't
  specialize: five calls through witness tables and two runtime lookups for one `byteSwapped &+ 1`. In Bytes this
  copy was the cost: moving 613 generic declarations to `@export(implementation)` took 9.6 to 20.3% off the `__text` of
  each benchmark binary (BytesBenchmarks 2,854,096 to 2,471,144 bytes, Base64Benchmarks 1,769,740 to 1,411,176,
  CompressionBenchmarks 3,887,784 to 3,512,800) with every row's instruction count equal, except one read that got
  8.7% faster. After 78 of those declarations, members of internal and `package` types, went back to `@inlinable`
  (section 1.2), 535 stayed.
- **`@export(interface)` turns that copy into the only option.** The client passed `UInt32`'s type metadata and witness
  table and called the generic body.
- **Four callers compiled to the same code, and LLVM merged them.** `callInlinableGeneric`,
  `callExportImplementationGeneric`, `callTransparentGeneric`, and `callPlainGeneric` are each a single `b
  callPlainSmall`: identical bodies are folded by **function merging**. A benchmark of one of them runs the other's
  code, which is harmless here and misleading when two variants are being compared
  ([FOUNDATIONS.md, section 4.9](../Bytes/FOUNDATIONS.md#49-function-merging-and-benchmarks-that-lie)).
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-05, M3 Ultra: a benchmark pass, `@export`, and bounds that wrapped" (`__text` of BytesBenchmarks 2,854,096 → 2,471,144 B (−13.4%), Base64Benchmarks 1,769,740 → 1,411,176 (−20.3%), CompressionBenchmarks 3,887,784 → 3,512,800 (−9.6%); 613 declarations, 78 went back; LEB128's read −8.7% instructions); LESSONS.md "A benchmark pass on the M3 Ultra: `@export`, CMO, bounds that wrapped, parking workers (2026-12-05)"; the 99-instruction body and the merged callers: ~/Scratch/inliner-report.noindex/Probe (Layers.o, LayersClient.o) -->

## 7. How the SIL inliner decides: cost against benefit

The performance inliner looks at each call site in a function and goes through these checks in order. The first one that
applies decides.

1. **Never:** the callee is `@inline(never)`, `@_optimize(none)`, recursive, compiled for different target features, or
   not visible from a caller whose own body is serialized. The early inliner also refuses `@_semantics`, `@_effects`,
   and availability functions here.
2. **Always:** the callee is transparent, `@inline(always)`, or `@inline(__always)` within the 64-block rule. No cost is
   computed and no remark is written.
3. **Not yet:** a call to a generic function whose type arguments are all concrete isn't inlined: the generic
   specializer will make a concrete copy first, and the copy's call is weighed on the next round. That is the order
   [section 3](#3-stage-by-stage-calls-disappear-in-the-sil-inliners) showed.
4. **Caller too big:** once the caller has more than 400 basic blocks, only callees of 8 blocks or fewer are considered.
   A cold block (one leading to a trap or a throw) takes only callees costing 18 or less.
5. **Otherwise, weigh it:** inline if **cost <= benefit**.

**Cost** is a count of the callee's instructions that will become real code. Literals, struct and tuple operations,
casts, address arithmetic, `function_ref`, debug values, and the `likely` hints are free (0); loads, stores, calls,
allocations, reference counting, switches, and traps cost 1. The walk follows the callee with the call's constant
arguments substituted, and blocks that become unreachable aren't counted.

**Benefit** starts at 20 for removing the call (`RemovedCallBenefit`), plus 55 for each parameter or result beyond five.
Then it grows with what the caller gains from seeing the body:

| When | Benefit |
|---|---:|
| A terminator in the callee folds because of a constant argument | +30 each |
| A closure argument that disappears once inlined | +70 |
| A call inside the callee that inlining would devirtualize, or let the specializer resolve | +320 |
| Reference counting, loads, and stores that would cancel against the caller's | +25 to 40 |
| The call sits in a loop: more the deeper and the shorter the loop's path | up to 20 + 64 per level |
| The caller is large: N basic blocks subtract (N²/3000)·(N/3000) | negative |
<!-- src: swiftlang/swift lib/SILOptimizer/Transforms/PerformanceInliner.cpp (main, December 2026): RemovedCallBenefit 20, the 55 per parameter beyond five, 30, 70, 320, the loop bonus, the large-caller penalty, the 400-block and 8-block limits, the cold-block 18 -->

As a rule of thumb, that lets through about 40 costly SIL instructions for a call outside a loop and about 100 for one
in a tight loop. Under `-Osize` the base benefit halves and class methods get almost none. Calls to pure functions with
constant arguments are always inlined, since the result folds to a constant.

### The decisions, from the optimization record

The probe's `Decisions` module has a 30-instruction mixer `mix`, a `select(kind, x)` that switches over six cases, and a
`big` function of mixer rounds in a loop. Each bar is the callee's cost; the tick is the call's benefit. Inlined calls
are drawn in the accent colour; declined ones in the neutral colour.

<!-- viz: inl-silcost -->
Every row is a remark the compiler wrote; the numbers are its own. The two `select` rows are the same function: with a
constant `kind`, five of its six cases are dead and not costed, and the folded switch adds 30 to the benefit.

| Call | Cost | Benefit | Decision |
|---|---:|---:|---|
| `init(_:)` into `chunkHeader` | 1 | 20 | inlined |
| `ChunkHeader.init` into `chunkHeader` | 0 | 20 | inlined |
| `mix` into `once` | 16 | 20 | inlined |
| `mix` into `inLoop`, in a loop | 16 | 68 | inlined |
| `select(1, x)` into `constantKind` | 6 | 50 | inlined |
| `select(kind, x)` into `variableKind` | 71 | 40 | declined |
| `rotated(by:)` into `select` | 44 | 50 | inlined |
| `rotated(by:)` into `mix` | 44 | 30 | declined |
| `big` into `bigTwice` | 95 | 20 | declined |
<!-- /viz -->
<!-- src: notes/INLINERS-update-scratch/rem/ (`swiftc -O -wmo -Rpass=sil-inliner -Rpass-missed=sil-inliner` on Decisions.swift, 2026-12-20, Swift 6.4.4: "mix … inlined into once (cost = 16, benefit = 20)", "inLoop (cost = 16, benefit = 68)", "select … constantKind (cost = 6, benefit = 50)", "Not profitable to inline function select (cost = 71, benefit = 40)", "rotated(by:) … select (cost = 44, benefit = 50)", "Not profitable … rotated(by:) (cost = 44, benefit = 30)", "Not profitable … big (cost = 95, benefit = 20)"); init and ChunkHeader.init rows from the Client remarks (2026-12-09) -->

The exact remark text is `Not profitable to inline function Decisions.big(_:) (cost = 95, benefit = 20)`, or `… inlined
into … (cost = 16, benefit = 68)` when it passes. The settings are hidden LLVM-style options you can change for an
experiment, such as `-Xllvm -sil-inline-generics`, and `-Xllvm -sil-inline-never-function=NAME` to keep one function out
of line.

## 8. How LLVM decides: cost against a threshold of 50

By the time LLVM sees Swift code, the SIL inliner has already done the inlining that needs Swift's knowledge. LLVM's
inliner handles what is left: calls SIL declined, compiler-made helpers such as thunks and outlined copies, and calls
that only became cheap after LLVM's own simplification.

It runs in two parts. The **always-inliner** first inlines every function marked `alwaysinline`; Swift never sets that
attribute. Then the **CGSCC inliner** walks the call graph bottom-up, one strongly connected component at a time. After
it inlines into a function, that function goes through SROA, EarlyCSE, InstCombine, Swift's ARC optimizer, and
SimplifyCFG before its own callers are considered, so every decision weighs a callee that is already simplified.

### The threshold

Clang's `-O2` uses a threshold of 225 and `-O3` 250. Swift sets LLVM's inliner threshold to 50, LLVM's own value for
optimizing for size. On Swift's main branch the pipeline is LLVM's `O2` pipeline with that threshold; before August
2026 it was the `Os` pipeline, which used 50 too. Swift 6.4.4's remarks show the same 50. With `-Osize`, every function
is `minsize` and the threshold drops to 5. A threshold starts as that base, plus two bonuses that are withdrawn if not
earned:

| Part | Value | Kept when |
|---|---:|---|
| Base | 50 | Always |
| Single-block bonus | +50%, 25 | The callee is one basic block |
| Vector bonus | +150%, 75 | More than 10% of the callee's instructions are vector ones (half the bonus up to 50%) |
| Last call to an internal function | +15,000 | The callee is local and this is its only call, so its body disappears |
| Cold call site | 45 | Replaces the base where profile data says the call is rarely reached |
<!-- src: llvm/llvm-project llvm/lib/Analysis/InlineCost.cpp and swiftlang/swift lib/LLVMPasses and lib/IRGen (main, December 2026); the remarks' thresholds in notes/INLINERS-update-scratch/rem/d.yaml (Threshold 75 with the single-block bonus, 50 base) -->

### The cost

Each callee instruction that doesn't simplify away costs 5 (`InstrCost`); each call inside the callee costs 25 plus 5
per argument. From that, LLVM subtracts what the call itself costs the caller, 5 per argument + 5 + 25, since that
disappears. Constant arguments are substituted and only the live side of a folded branch is analyzed; uses of the
caller's stack slots that SROA can split are free. The call is inlined if **cost < threshold**, and the analysis stops
early as soon as the cost reaches the threshold.

<!-- viz: inl-llvmcost -->
LLVM's remarks for the same probe. The first row's cost is negative.

| Call | Cost | Threshold | Decision |
|---|---:|---:|---|
| `rotated(by:)` into `mix`, inside `big` | -25 | 75 | inlined |
| `select` into `variableKind` | 125 | 125 | declined (cost must be below) |
| `big` into `bigTwice` | 145 | 50 | declined |
<!-- /viz -->
<!-- src: notes/INLINERS-update-scratch/rem/d.yaml (`-save-optimization-record`, the `inline` pass on Decisions.swift, 2026-12-20: Cost -25 against Threshold 75 for `rotated(by:)`, Cost 125 against 125 for `select`, Cost 145 against 50 for `big`; the same rows as the 2026-12-09 record in ~/Scratch/inliner-report.noindex/rpass/d.o) -->

The three rows show each part at work:

- **`rotated(by:)` inlined at cost -25 against 75.** The SIL inliner had declined it inside `mix` (cost 44, benefit 30):
  Swift's `<<` with a variable shift checks for over-shifting. In LLVM, with the shift amount 17 a constant, the checks
  fold and three instructions remain: a shift left, a shift right, and an `or`. That is 3 × 5 = 15, minus 40 for the call
  it removes (two arguments: 10, plus 5, plus 25) = -25. The callee is one block, so the threshold kept its single-block
  bonus: 50 + 25.
- **`select` declined at 125 against 125.** Not inlined, since the cost must be below the threshold. The threshold is
  50 + 75: the single-block bonus went as soon as the switch was seen, and the analysis stopped when the cost reached
  the threshold, before the unearned vector bonus would have been withdrawn at the end.
- **`big` declined at 145 against 50.** Both bonuses withdrawn: many blocks, no vector instructions.

The remark text: `'big(_:)' not inlined into 'bigTwice(_:)' because too costly to inline (cost=145, threshold=50)`, and
`'UInt64.rotated(by:)' inlined into 'big(_:)' with (cost=-25, threshold=75) at callsite mix(_:_:):7:11 @ big(_:):3:16;`,
where the call-site chain says the call came from `mix`, itself inlined into `big`.

**The large bonus.** The 15,000 for the last call to an internal function is why function boundaries inside one LLVM
module are weak: a private helper with one caller is inlined whatever its size. Swift splits a module into several LLVM
modules when it compiles in parallel, and a call across them can't be inlined. Building each Swift module as one LLVM
module (`-num-threads 0`) let LLVM inline two Brotli decode functions into their caller and cost 8%
([section 9](#9-when-inlining-goes-wrong-cases-from-bytes)).
<!-- src: LESSONS.md "A benchmark pass on the M3 Ultra: `@export`, CMO, bounds that wrapped, parking workers (2026-12-05)" ("Rejected": one LLVM module per Swift module made LLVM inline `BrotliStream.decodeCommands` and `decodeCommandsFast` into `run`, +8% on Brotli decode) -->

## 9. When inlining goes wrong: cases from Bytes

Each of these was measured in this repository and is recorded in `LESSONS.md` with its numbers. They are the reason for
the rules at the end of this section. Every number here is from an M3 Ultra, Xcode's Swift 6.4.4, unless the entry says
otherwise.

### `@inline(__always)` declined in a grown loop

Brotli's encoder calls its match search from the parse loop. As the loop grew, the SIL inliner stopped inlining the
`@inline(__always)` search: its remark read "Not profitable to inline … cost = 785". LLVM then found it too costly as
well. Quality 5 ran 2 to 8% more instructions. Marking the search `@inline(always)` inlined it again, because that
annotation isn't weighed at all. The fix has its own price: at quality 9, `@inline(always)` puts a second whole copy of
the bucket search in the lazy-matching step (+3.8% and +5.0% instructions on two inputs), so that call site keeps its
own out-of-line wrapper.
<!-- src: LESSONS.md "Compression and crypto" (the "`@inline(__always)` is a hint; `@inline(always)` is a guarantee" bullet: cost = 785, q5 2–8% more instructions); Bytes/Benchmarks/RESULTS.md "Quality 5 and 9: `@inline(always)`, and a lazy-matching bug" (q9 +3.8% (Main.js) and +5.0% (dickens) instructions against final-1) -->

### A loop that outgrew the caller limit

HTTPBytes' header parser forced its helpers inline. The parse loop got large enough that the inliner stopped inlining
*ordinary* functions into it, including `RawSpan.byteCount`, a two-instruction getter called three times per field.
Each call clobbered the vector registers the loop kept its lookup tables in. Moving a once-per-head scan out of the loop
brought the getter back inline: 16% faster on short fields. After forcing inlining, grep the hot function's
disassembly for `bl` to trivial getters.
<!-- src: LESSONS.md "HTTP/1 heads against cursed-http (2026-11-23)" ("A loop of `@inline(always)` code can outgrow the inliner's caller limit": −16% on short fields) -->

A variant of the same trap: a function of many forced-inline calls still calls its trivial callees. A `newc` header
parser with 13 `read(_:asciiHexDigits:)` calls, each `@inline(always)`, kept `RawSpan.byteCount`, `extracting`, and the
reader's initializer as calls, so the per-field bounds checks didn't fold.
<!-- src: LESSONS.md "The record macros' expansions (2026-11-28)" ("A function of many forced-inline calls still calls its trivial callees") -->

### `@inlinable` isn't inlined

A new `BytesWriter` initializer, marked only `@inlinable`, stayed an out-of-line call from NativeZip's decode function,
and the writer came back through memory: 789 to 891 instructions per entry. `@inlinable` makes inlining possible; the
cost model still decides. Anything a hot function calls once per entry, initializers included, is `@inline(__always)` in
Bytes.
<!-- src: LESSONS.md "Allocations, concurrency, and codegen" ("`@inlinable` doesn't mean inlined": 789 → 891 instructions per entry); AGENTS.md "Rules the lessons keep teaching" ("Inlining") -->

### Forcing a callee can push its caller over

With `@BinaryRecord`'s generated initializer `@inline(always)`, Bytes' generic `read(_:)` wrapper around it, only
`@inline(__always)`, stayed a call: the callee's size now counted against the wrapper. Making the wrapper
`@inline(always)` too fixed it. Check the call site, not the callee. The generated initializer itself needs the same:
`init(parsing:)` for a 17-field record, left a call, returned the record through memory and took 297 K instructions
against 199 K for the hand-written parser, equal once forced.
<!-- src: LESSONS.md "The record macros' expansions (2026-11-28)" ("Forcing a callee inline can push its caller over the hint"); "API design and code generation (2026-11-17)" ("Generated code needs `@inline(__always)`": 297 K against 199 K) -->

### An out-of-line getter on a throw path blocks the success path

A public, non-`@inlinable` `static var` used as an error constant is a call at every throw site. With typed throws'
availability check and `swift_willThrowTypedImpl` (the calls in [section 3.4](#34-the-early-inliner-everything-but-the-semantic-calls))
it pushed a three-line slice past the inliner: 44 to 48 instructions. Making the constants `@inlinable` and dropping
preconditions the guard had already proven cut the zip parser 34 to 54% in instructions. A related finding: an error
that carries its location makes every throw site its own block, which blocks merging and raises register pressure; a
one-byte error enum merges the throw paths, and the location can come from the cursor.
<!-- src: LESSONS.md "Bytes against swift-binary-parsing `main`: why a library's reads don't inline (2026-12-06)" ("An out-of-line getter on a throw path blocks inlining of the success path", "An error that carries its location makes every throw site its own block"); BinaryParsingComparison/RESULTS.md -->

### A function past the inliner's budget keeps its helpers as calls

P-256's ladder, with point doubling and addition inlined into it, had 5,383 calls to `specialized
InlineArray<>._checkIndex` and ran 2.4 times the instructions it had two days before. Nothing in its source changed but
access levels (`internal` to `package`), which moved the inliner's decisions. Point operations kept out of line, each
small enough to fold its checks, brought it back. Check hot functions with `Tools/calls --callee _checkIndex`, and
compare instruction counts against old baselines after any sweeping change, even an access-level one.
<!-- src: LESSONS.md "BytesCrypto against BoringSSL, and a regression nobody saw (2026-11-28, last)" ("A function past the inliner's budget keeps `InlineArray`'s index checks as calls") -->

### A shared generic conversion inlined only while it had few callers

`SIMD8<UInt16>(truncatingIfNeeded:)` was inlined into the LZBITMAP decoder until the LZFSE and LZVN encoders, in the same
module, started using it too. Same function, same call site; more callers in the module changed the decision. Bytes
now narrows with its own `_lowBytes` (one `xtn`) instead.
<!-- src: LESSONS.md "Apple's formats, curves, and running five agents at once (2026-11-18)" ("Generic standard-library SIMD conversions are inlined only while they have few callers": 12–15% more instructions); Bytes/Sources/Bytes/Builtins.swift (`_lowBytes`) -->

### The library's generic copies

Moving 613 generic declarations in Bytes from `@inlinable` to `@export(implementation)` took 9.6 to 20.3% off the
`__text` of every benchmark binary, with the same instruction counts, except one read that got 8.7% faster: an
internal helper had been a thunk to a signature-optimized copy that existed only because Bytes emitted the generic
caller. On non-generic code that isn't inlined, the same change makes each client compile its own copy, so non-generic
API stays `@inlinable`. Bytes now has 685 `@export(implementation)` annotations and none of `@export(interface)`.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-05, M3 Ultra: a benchmark pass, `@export`, and bounds that wrapped"; LESSONS.md "A benchmark pass on the M3 Ultra: `@export`, CMO, bounds that wrapped, parking workers (2026-12-05)"; count: grep -rho "@export(implementation)" Bytes/Sources | wc -l on 2026-12-20 (685), grep for "@export(interface)" (0) -->

### Default CMO is load-bearing; more isn't better

Turning off default cross-module optimization (`-disable-cmo`) made the bit-reading rows 267% slower: small getters and
the synthesized `==` of a public enum, called 14 times in a hot loop, stopped crossing the module boundary. Going the
other way, full LTO made Bytes rows 50 to 200% slower and binaries 7 to 9% larger, and one LLVM module per Swift module
let LLVM inline two Brotli decode functions into their caller, costing 8%. The aggressive `-cross-module-optimization`
broke linking in package-benchmark's own tool, and on library targets alone took CRC-32 of 64 bytes 14% off, which
`@inlinable` wrappers over an `@usableFromInline` `_update` give without it. A hot callee that must stay out of line
says `@inline(never)`; the file split isn't a promise.
<!-- src: LESSONS.md "A benchmark pass on the M3 Ultra: `@export`, CMO, bounds that wrapped, parking workers (2026-12-05)" ("Default CMO is load-bearing": Bits rows +267%; "Rejected": LTO Bytes rows +50-200%, `__text` +7-9%; one LLVM module per Swift module +8% on Brotli decode; cross-module-optimization CRC-32 of 64 B −14%) -->

### Inlining a rare path grows every caller

A back-reference copy inlined into DEFLATE's decode loop grew the loop 15% and cost 12 to 14% on text, where it never
runs. As a static function taking values, called out of line, it kept its gain on pixel runs (-38%) at no cost
elsewhere.
<!-- src: LESSONS.md "Allocations, concurrency, and codegen" (the back-reference bullet: loop +15%, text +12–14%, pixel runs −38%) -->

### What these led to

**The rules.** Public generic API: `@export(implementation) @inline(__always)` where it is a thin layer. Non-generic
public API: `@inlinable`. Generic code and stored properties inside a public type: `@export(implementation)`; inside an
internal or `package` type: `@inlinable` or `@usableFromInline` (swiftlang/swift#90225). Anything a hot function calls
once per entry, initializers included: `@inline(__always)`. A hint that was declined in a grown loop: `@inline(always)`,
and the wrappers around it. Rare paths: out of line, as static functions taking values. After any of these, check the
call site, and compare instruction counts against the old baselines.
<!-- src: AGENTS.md "Swift style" and "Rules the lessons keep teaching" ("Inlining", "Hot state in locals") -->

## 10. Checking your own code

The commands used for this document, all from this repository's `Tools/`:

```sh
# Which calls survive in a compiled function (exit 1 when none match)
Tools/calls --target Probe Client 'chunkHeader' --callee 'read|peek|byteCount'

# Calls left after each SIL pass, for one function
Tools/sil-trace --target Probe Client 'chunkHeader' 'apply|try_apply|function_ref'

# Both inliners' decisions with their costs, plus the specializer
Tools/remarks --target Probe Decisions --passes 'inline|sil-inliner|sil-generic-specializer'

# Was the loop vectorized, and how wide
Tools/remarks --target Probe Client --function sumWords

# SIL, IR before and after LLVM, assembly, with the target's exact flags
Tools/swiftc-target Probe Client -- -emit-sil -o /abs/client.sil
Tools/swiftc-target Probe Client -- -emit-ir -Xfrontend -disable-llvm-optzns -o /abs/client.unopt.ll
Tools/swiftc-target Probe Client -- -emit-ir -o /abs/client.ll
```
<!-- src: Tools/README.md (`Tools/remarks`: "`--passes` picks others: `sil-inliner`, `sil-generic-specializer`, `inline`, `slp-vectorizer`, `licm`"), AGENTS.md "Tools" table (`calls`, `sil-trace`, `remarks`, `swiftc-target`, `loops`, `codegen-gates`) -->

Two more tools keep a result from rotting. `Tools/loops --require vector128` (or `--forbid`) asserts what a hot loop
compiled to, and `Tools/codegen-gates PKG` runs a package's whole list of such assertions (`codegen-gates.tsv`: target,
pattern, required and forbidden operations, reason) on a release build, so an access-level change that moves the
inliner's decisions fails a gate instead of showing up months later in a benchmark. And `Tools/calls` names the calls
left in a function, and exits 1 when none match: that exit status is how "no `swift_retain`" and "no `bl` to a getter"
are checked.
<!-- src: AGENTS.md "Tools" table (`loops`, `codegen-gates`, `calls`), "Ground rules" ("Check the machine code, not just the timing") -->

Without the tools:

- `-Rpass=sil-inliner -Rpass-missed=sil-inliner` prints the SIL inliner's remarks as compiler notes (the pattern is a
  regular expression over SIL pass names).
- LLVM's remarks never reach the console: IRGen's diagnostic handler swallows them, so `-Xllvm -pass-remarks` prints
  nothing. `-save-optimization-record=yaml -save-optimization-record-passes 'sil-inliner|inline'` writes both inliners'
  remarks to one file.
- `-Xllvm -sil-print-function=NAME -Xllvm -sil-print-all` prints a function's SIL after every pass;
  `-Xllvm -sil-print-inlining-callee` prints each callee as it is inlined.

## Glossary

Each term is bold where the text first defines it, or defined here. CPU terms are in
[FOUNDATIONS.md's glossary](../Bytes/FOUNDATIONS.md#glossary).

- **ABI**: the binary contract between compiled modules: symbol names, calling conventions, type layouts. An `@inlinable` body becomes part of it, since clients keep inlined copies.
- **always-inliner**: LLVM's pass that inlines every call to a function marked `alwaysinline`, before and regardless of the cost model.
- **benefit**: the SIL inliner's estimate of what inlining a call saves: the call itself, plus constant arguments, closures, and loops that would simplify.
- **builtin**: a primitive the compiler implements directly, such as `Builtin.int_bswap_Int32`; each lowers to an LLVM instruction or intrinsic.
- **call site**: one place a function is called. Inliners decide per call site: the same function can be inlined at one and called at another.
- **CGSCC inliner**: LLVM's main inliner. It visits the call graph bottom-up, one strongly connected component at a time, so callees are simplified before their callers decide whether to inline them.
- **cost (LLVM)**: LLVM's estimate of the code an inlined call adds, in units where one ordinary instruction is 5, after crediting simplifications the call site's arguments allow.
- **cost (SIL)**: the SIL inliner's estimate of a callee's size: a sum over its instructions, where free ones (casts, struct extracts) count 0.
- **CMO (cross-module optimization)**: making function bodies available to other modules without annotations. Default CMO, on in SwiftPM release builds, does it for small functions; `-cross-module-optimization` for many more.
- **CSE**: common subexpression elimination, replacing a repeated computation by the first result.
- **early inliner**: the performance inliner's first run, in the high-level SIL passes, which leaves `@_semantics`, `@_effects`, and availability functions alone.
- **function merging**: an LLVM pass that replaces functions with identical machine code by a jump to one of them.
- **generic specialization**: copying a generic function with its type parameters replaced by concrete types, so calls through witness tables become direct operations.
- **inlining**: replacing a call with a copy of the callee's body. It removes the call's cost, and more importantly lets the optimizer see both sides at once.
- **InstCombine**: LLVM's peephole pass that rewrites instruction patterns into cheaper equivalents, such as two 32-bit swaps into one 64-bit swap.
- **intrinsic**: an LLVM function with built-in meaning, such as `llvm.bswap.i64` or `llvm.expect.i1`, that the back end turns into instructions.
- **IRGen**: the Swift compiler stage that lowers optimized SIL to LLVM IR.
- **library evolution**: building a module so it can change without recompiling its clients (`-enable-library-evolution`). Types are opaque to clients unless `@frozen`; only explicitly inlinable bodies cross.
- **LLVM IR**: LLVM's intermediate representation: typed, in SSA form, with no notion of Swift generics or reference counting.
- **loop vectorizer**: LLVM's pass that rewrites a counted loop to process several elements per iteration in SIMD registers.
- **mandatory inlining**: the inlining of `@_transparent` functions (and `@inline(always)` ones) in the mandatory pipeline, at every optimization level.
- **mandatory pipeline**: the SIL passes every build runs, `-Onone` included: diagnostics such as definite initialization and ownership checking, and mandatory inlining.
- **optimization record**: a YAML file of the optimizer's remarks: what each pass did or declined, and why (`-save-optimization-record`).
- **performance inliner**: the SIL inliner that weighs cost against benefit; it runs three times in the `-O` pipeline, the first as the early inliner.
- **performance pipeline**: the SIL optimization passes run at `-O` and `-Osize`: specialization, the inliners, ARC and memory optimizations, loop passes.
- **`@_semantics`**: an attribute naming a function's meaning to the optimizer (`"array.count"`, `"fixed_storage.get_count"`), so passes can reason about it before it is inlined.
- **serialization**: writing SIL bodies into the `.swiftmodule` file, which is how a body reaches another module.
- **SIL**: Swift Intermediate Language, the compiler's representation between the syntax tree and LLVM IR. It keeps Swift's types, generics, ownership, and protocol dispatch.
- **SILGen**: the stage that produces raw SIL from the type-checked syntax tree.
- **SROA**: scalar replacement of aggregates, LLVM's pass that turns stack structs and temporaries into individual values held in registers.
- **type metadata**: the run-time description of a type that unspecialized generic code receives as a hidden argument: size, alignment, how to copy and destroy it.
- **witness table**: the table of a type's implementations for one protocol conformance. Unspecialized generic code calls protocol requirements through it.

## Further reading

- [Swift to Silicon](../Bytes/FOUNDATIONS.md): the companion document: CPU pipelines, NEON, reading ARM64 assembly, and a shorter tour of the compiler.
- [Fast Swift for Binary Data](../Bytes/OPTIMIZATION.md#5-inlining-and-specialization): the Bytes API and the techniques that came out of measuring it; its section 5 is the repository's inlining practice.
- [Writing High-Performance Swift Code](https://github.com/swiftlang/swift/blob/main/docs/OptimizationTips.rst): the Swift project's optimization tips: whole-module optimization, generics, inlining.
- [Design of the Swift optimizer](https://github.com/swiftlang/swift/blob/main/docs/OptimizerDesign.md): how the SIL pass manager, analyses, and invalidation work.
- [SIL reference](https://github.com/swiftlang/swift/blob/main/docs/SIL/SIL.md): the language this document's SIL listings are written in.
- [SIL function attributes](https://github.com/swiftlang/swift/blob/main/docs/SIL/FunctionAttributes.md): `[noinline]`, `[always_inline]`, `[serialized]`, and the rest, as SIL prints them.
- [High-level SIL optimizations](https://github.com/swiftlang/swift/blob/main/docs/HighLevelSILOptimizations.rst): what `@_semantics` functions are and why the early inliner leaves them alone.
- [Library evolution](https://github.com/swiftlang/swift/blob/main/docs/LibraryEvolution.rst): resilience, `@frozen`, and what inlinable code promises.
- [SE-0193: Cross-module inlining and specialization](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0193-cross-module-inlining-and-specialization.md): `@inlinable` and `@usableFromInline`.
- [SE-0260: Library evolution for stable ABIs](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0260-library-evolution.md): `@frozen`.
- [SE-0496: @inline(always)](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0496-inline-always.md): the guaranteed form, and why `@inline(__always)` wasn't enough.
- [SE-0497: Controlling function definition visibility in clients](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0497-definition-visibility.md): `@export(implementation)` and `@export(interface)`.
- [PerformanceInliner.cpp](https://github.com/swiftlang/swift/blob/main/lib/SILOptimizer/Transforms/PerformanceInliner.cpp): the SIL inliner's cost model.
- [PassPipeline.cpp](https://github.com/swiftlang/swift/blob/main/lib/SILOptimizer/PassManager/PassPipeline.cpp): the order of every SIL pass.
- [CrossModuleOptimization.cpp](https://github.com/swiftlang/swift/blob/main/lib/SILOptimizer/IPO/CrossModuleOptimization.cpp): what default and full CMO make serializable.
- [LLVM InlineCost.cpp](https://github.com/llvm/llvm-project/blob/main/llvm/lib/Analysis/InlineCost.cpp): LLVM's cost analysis, thresholds, and bonuses.
- [LLVM's analysis and transform passes](https://llvm.org/docs/Passes.html): one paragraph per pass: SROA, InstCombine, the inliners, the vectorizers.
- [LLVM remarks](https://llvm.org/docs/Remarks.html): the format behind the optimization records.
