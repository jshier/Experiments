# Why the binaries are big, and what shrinks them (2027-01-01)

Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1, Xcode 27.3, Swift 6.4.4. About Unwrap 1.7.0 (14) and the command-line tools. Sizes are bytes on disk of stripped programs (MB = 10⁶ bytes), measured with `Tools/binary-size`, which was written for this. The first two recommendations are done since (the next section); the rest of the page is the analysis as it was made, of variants built from copies.

## Done: the first two recommendations

| | 1.7.0 | Now | |
|---|---:|---:|---:|
| Unwrap.app | 31.15 MB | **24.23** | −22% |
| Its download (zip) | 15.76 MB | **11.69** | −26% |
| The app's program | 16.98 MB | 14.32 | −16% |
| `unwrap` | 11.50 MB | **9.43** | −18% |
| `unwrap`, compressed | 5.44 MB | 4.62 | −15% |
| The icon and other assets | 2.55 MB | 0.35 | −86% |

(All signed for this Mac alone, like for like.) Extracting, listing, testing, and launching take what they did, or less: `NativeAEA/RESULTS.md` and `Unwrap/RESULTS.md`, 2027-01-01. Two things the analysis below didn't know:

- **Most of the walkers' copies never ran.** Tar, cpio, `ar`, and RPM archives come from `StreamArchive`, which hands out its source as `any ChunkSource`, and that always called the unspecialized version. Only Apple Archive's and `.xip`'s copies were used, and those that read one entry by its place.
- **What the sharing costs is the `async` calls, not the generics**, and the one made for every entry never waited. As a plain function it made all five formats faster than before, by 3 to 8% of the cycles of an archive of nothing but headers.

## The answers

- **Are they stripped properly?** The tools, yes: 0.6% of `unwrap` is symbols. **The app, no**: Xcode's `strip` leaves a dead table of 721 KB of exported names in it. One build setting removes it.
- **Are there unexpected resources?** One: the 1,024-pixel icon is stored twice, once for an App Store this app isn't in. That's 2.2 MB, and a seventh of the download. One build setting.
- **So what's big?** Machine code: 87% of `unwrap`. It isn't that we have that much code: **42% of it is further copies** of functions that are already there, one for each combination of types, and each copy of an async function is cut into parts at every `await`, each with its own cleaning up.
- **And the app has all of it twice**: the engine is in the app (9.9 MB of code) and again in the `unwrap` it embeds (8.8 MB).
- **What can be had**: the app from 31.2 to 20.9 MB and its download from 15.8 to 10.8 MB, `unwrap` from 11.5 to 7.3 MB, with no measurable change in how fast archives are extracted. One engine for both would take about 4 to 8 MB more off the app (estimated).

## What's in them

| | File | Code | Everything else |
|---|---:|---:|---|
| Unwrap.app | 31.2 MB | | the app's program 17.0, `unwrap` 11.5, assets 2.5 |
| the app's program | 17.0 MB | 13.4 (79%) | dead exports 0.72, constants 0.94, unwinding 0.47, Swift's types and reflection 0.55 |
| `unwrap` 1.7.0 | 11.5 MB | 10.0 (87%) | constants 0.54, unwinding 0.31, Swift's types and reflection 0.30, symbols 0.06 |
| `swurl` (as it would be released now) | 5.45 MB | 4.27 | |
| `swerf` | 1.41 MB | 1.09 | |
| `swing` | 0.74 MB | 0.54 | |

For scale: 7-Zip's `7zz` is 2.4 MB (1.3 of code), `xaea` 2.2, ripunzip 5.1, `xh` 12.9, `gh` 39.6. Unwrap does more than any of the archive tools, but not five times as much.

### `unwrap`'s code by kind

| | Share |
|---|---:|
| Functions as written | 28% |
| **Parts of async functions** | **38%** (25% of specialized ones) |
| Other specialized generic functions | 19% |
| Copying and destroying values, metadata | 9% |
| Thunks, partial applications, closures | 6% |

### Where the copies come from

The walkers that read tar, cpio, RPM, `ar`, and Apple's archives are generic over where bytes come from and where entries go. That makes 12 combinations, plus the unspecialized version, and nobody asked for 13 fast ones: they handle headers, not bytes.

| Function | Bytes | Copies |
|---|---:|---|
| `CpioWalker.walk` | 664,776 | 13, in 10 or 5 parts each |
| `TarWalker.walk` | 491,092 | 97 parts |
| `RPMStrippedWalker.walk` | 322,380 | 60 parts |
| `ParallelBlockDecoder.decodeTask` | 319,544 | 6 |
| `ArWalker.walk` | 241,960 | 63 parts |

Linkers fold functions that are exactly the same (281 KB here), not ones that differ in an offset or a callee, which these do.

### What's inlined everywhere

An async function returns or throws from many places, and the compiler puts the cleaning up at each of them. Half of the code has no line in the source at all, and this is most of it.

| Inlined | Bytes | In functions |
|---|---:|---:|
| `swift_willThrowTyped`, a hook for debuggers and tests, at every typed `throw` | 372,688 | 1,638 |
| `CodecMemory.deallocate` | 183,568 | 234 |
| `BlockBufferPool.release` | 171,132 | 449 |
| `BlockBufferPool.bytes` | 149,352 | 339 |
| `rethrowing(as:)` | 148,316 | 287 |

Almost half of that hook is a question with a known answer: whether this Mac has macOS 15, asked at run time by a program that needs 27. Swift 6.5's snapshots no longer ask. (They also crash on `BytesAsync`, in `WaiterQueue.removeFirst(where:)`, so the whole program couldn't be tried.)

## What was tried

`unwrap`, each built whole. Speed is cycles to decompress and check 20 archives of every codec on one core, geometric mean; its noise is about 1%.

| | File | Code | Compressed | Codecs' cycles |
|---|---:|---:|---:|---:|
| As released | 11.50 MB | 9.99 | 5.44 | |
| **Walkers not specialized** (9 functions' attribute) | 9.44 | 7.98 | 4.63 | −0.1% |
| Cleanup out of line (6 functions) | 11.35 | 9.85 | 5.40 | |
| **Container formats, Disk, and the block pipeline for size (`-Osize`)**, codecs and crypto for speed | 9.03 | 7.46 | 5.03 | +1.2% |
| All three, and `decodeTask` shared | 7.21 | 5.73 | 4.02 | +1.5 to 1.9% |
| **The same, with the block pipeline for speed** | **7.33** | **5.85** | **4.04** | **+1.1%** |
| Everything for size | 8.26 | 6.70 | 4.80 | +6.6%, bzip2 +45% |
| Linker only: LLVM's outliner | 9.15 | 7.59 | 5.38 | +1.5% |
| Linker only: outliner, 3 more passes, LLVM's inlining threshold at 25 for 225 | 8.60 | 7.02 | 5.13 | +1.8% |
| The throwing hook removed altogether | 11.10 | 9.60 | 5.31 | |
| Source changes, outliner, less inlining, and no hook | 6.68 | 5.19 | 3.93 | +2.0% |

- **Extraction didn't change**: the SDK's 6,649 items from a tar, a cpio, an `.aar`, and a ZIP take the same time within the noise, and the same cycles within 4%, also for the smallest build. Launching takes 1% more instructions, no more time.
- The 1.1% is some 6 to 8 M cycles an archive in the compressed tars (+3 to 4% for the fastest codecs), and nothing for the rest. It looks like work for each entry in code that's now built for size; marking the few functions that matter for speed should get it back.
- **They extract the same**: 437 archives gave the same trees from the smallest build as from the released one, and 1,304 files that aren't whole archives the same messages and exit codes. (One damaged RAR differed once; it does with the released build against itself, as extraction stops at the first bad entry.)
- No effect: merging functions, tail merging, unrolling, GVN sinking, jump threading. LLVM's merging of functions that are almost the same (`-enable-global-merge-func`) makes it larger.
- The outliner replaces repeated instruction sequences by calls. What repeats also compresses, so it helps the disk (20%) and hardly the download (1%).

The linker options alone on the other tools (speed not measured; `swurl`'s and `swerf`'s loops are hotter than a header walker):

| | Now | Outliner | With more passes, less inlining, no hook |
|---|---:|---:|---:|
| `swurl` | 5.45 MB | 4.77 | 4.47 (−18%) |
| `swerf` | 1.41 MB | 1.23 | 1.19 (−16%) |
| `swing` | 0.74 MB | 0.64 | 0.62 (−15%) |

### The app

| | The app | Download (zip) |
|---|---:|---:|
| 1.7.0 | 31.2 MB | 15.8 MB |
| The two settings | 28.3 | 13.3 |
| And the source changes, in the app and the tool | **20.9** | **10.8** |
| And link-time optimization in Xcode | 19.9 | 10.6 |
| One engine for both, without that (estimated) | 13 to 17 | 7 to 8.5 |

- **`LD_EXPORT_SYMBOLS = NO`** on the app's target: −722 KB, the code unchanged to the byte. (Only on that target: set for the packages too, their macros no longer link.)
- **`ASSETCATALOG_COMPILER_SKIP_APP_STORE_DEPLOYMENT = YES`**: −2.19 MB. The icon macOS draws is the same at 512 and 1,024 pixels, and within 2 of 255 a channel below.
- **Link-time optimization in Xcode** does nothing by itself (16.3 MB for 16.3): Xcode links each package by itself first, and keeps everything public. 0.7 MB of crypto, 0.4 of Bytes, and 0.25 of JSON that the tool drops stay in the app for the same reason.
- **One engine**: a library in the app's `Frameworks` that the app and `Contents/Helpers/unwrap` both load. Tried for the tool: it runs, through a symbolic link too, and costs 1.7 M instructions a launch (48 M now), no time that could be measured. The library would have 7.3 MB (only what both use exported) to 11.4 MB (everything public). The `unwrap` cask needs the program in one file as now, so there'd be two ways to build it.

## Recommended

1. **The two settings.** No cost, 2.5 MB of the download. (Done. The exports go only where Xcode strips, when archiving: the Release tests link against them.)
2. **Walkers that aren't copied.** (Done, without the attribute used here, which is underscored: they're called as `any StreamWalker`, and a generic method called that way can't be copied.) −2 MB in `unwrap`, and about as much in the app, which has the same copies.
3. **`-Osize` for the container packages and Disk**, hot loops marked for speed, with thresholds and benchmarks run on all of them. −2.1 MB more in `unwrap`.
4. **Then decide on one engine**, which is the largest of the remaining steps and the only one with a cost in structure.
5. **The outliner** for the four tools only if the size on disk matters by itself: it takes another 0.4 MB off `unwrap`, nothing off the download, and costs 1.5% in codecs.

Not recommended: `-Osize` everywhere, or removing the throwing hook by replacing a function of the runtime (the measurement did; a release shouldn't).

## What Swift could do

None of these exist as described, unless it says so. What each would be worth is what this program showed; status as of Swift 6.4.4 and the public repositories.

| Feature | Today | Worth here |
|---|---|---|
| **"Don't specialize this"**, the other half of `@specialized` (SE-0460): one shared version by default, fast ones for the types that are named | Only the underscored `@_semantics("optimize.sil.specialize.generic.never")` | 2.05 MB (18%), no cycles |
| **Optimizing for size by function, type, or target** | `@_optimize(size)`, underscored and for functions only; `-Osize` for a target needs `unsafeFlags` in SwiftPM | 2.5 MB (21%), 1% of the codecs' cycles |
| **Inlining decided at the call**, and a limit for what a function may grow to. `@inline(always)` (SE-0496) and `@inline(never)` are all or nothing: a `deinit` that should be inlined in one loop is inlined at 177 exits | Nothing found | Less inlining by LLVM alone: 0.64 MB (6%) for 0.3% of the cycles |
| **`@cold`**, for functions and paths: errors, cancellation, refusals | Nothing official; `_slowPath` is a hint | Not measured |
| **One cleanup a function**, that every exit jumps to, instead of a copy at each exit | Nothing found | Up to what the outliner finds afterwards: 2.3 MB (20%) |
| **One copy for types that are handled alike** (same layout, other callees passed in), for async parts too | LLVM's global function merging is in Xcode's linker, and made this 51 KB larger | Part of the 4.2 MB of copies |
| **Typed throws without the debugger's hook** in release builds | 6.5's snapshots drop the version check, not the hook | 0.39 MB (3%) |
| **Link-time optimization and profiles as settings of SwiftPM**, and packages in Xcode that aren't linked one by one first | `--experimental-lto-mode`, hidden; the compiler takes profiles, SwiftPM has no setting | LTO: what makes `unwrap` carry half of the crypto the app does. Profiles: not tried |
| **Reflection only where it's asked for** | SE-0379 was returned for revision; a compiler flag turns it off, and names in `String(describing:)` with it | 0.17 MB at most (1.5%) |

The first two are the ones to ask for: small, in the language's direction (`@specialized` and `@inline(always)` became official in 6.3), and worth a third of this program together. The next best is the compiler's alone to do: cleanup that's shared and specializations that are merged.

For Apple rather than Swift: `strip` should shorten the table of exports that it empties.


## How it was measured

`Tools/binary-size PROGRAM --dsym DSYM` gives every table of "What's in them"; `--copies '^static CpioWalker.walk'` shows one function's copies and their types. `size` stops at sections and `nm` at functions, and neither says what was inlined or which functions are copies of one. Unwrap's is in the release's `dSYMs` folder; the numbers of this page are those of `~/Scratch/binary-size.noindex/*.tsv`, with the scripts that made the variants and the source changes of the recommended one (`all3.patch`).

**Not checked**: no test suite, threshold, or codegen gate was run on a variant, the smaller apps were built and never launched, and `swurl` and `swerf` weren't timed. The changes are measurements, not patches to merge as they are.
