# Tests and benchmarks on Linux: common interfaces for platform-specific code (2026-12-13)

Goal: every test target and benchmark executable of BytesCompression, Disk, NativeZipArchive, NativeAEA, Native7z,
NativeRar, NativeMacEncodings, NativeStuffIt and NativeArchives **builds** on Linux (`Tools/linux swift PKG build
--build-tests`, debug, and the benchmark executables in release) with no warnings in our sources, and macOS builds the
same targets with no warnings and unchanged behavior. Nothing is run on either platform in this step.

The second half of the request: the platform-specific code added for Linux (`Linux-Unwrap-Plan-2026-12-13.md`), and
what tests already do per platform, get one interface callers share, so a caller never writes `#if os(Linux)` to do
the same thing.

## Where things stand

Bytes builds and tests on Linux. `unwrap` and `nunzip` build and run. The first Linux `--build-tests` of
BytesCompression stops at `BytesReferenceCodecs` (`no such module 'Compression'`). The static survey of tests,
benchmarks and support targets shows:

| What | Where | Count |
|---|---|---|
| `import System` (Apple's) | tests and benchmarks of every Disk-based package | ~100 files |
| `import Darwin` | Disk tests (25), NativeAEA, NativeRar, NativeArchives, support targets | ~40 |
| xattrs by syscall (`setxattr`, `fsetxattr`, `getxattr`) | Disk, NativeAEA, NativeZip, NativeArchives, NativeStuffIt tests; NativeZip benchmarks | ~60 calls |
| File flags (`chflags`, `st_flags`, `UF_*`) | Disk tests (38 `UF_*`), NativeAEA, NativeZip, Disk benchmarks | ~80 |
| Creation times (`setattrlist`, `st_birthtime`) | Disk, NativeAEA tests | ~15 |
| ACLs (`acl_*`, ACL text) | Disk tests, DiskTestSupport | ~30 |
| `decmpfs` (APFS compression) readers | Disk, NativeAEA tests; DiskTestSupport | ~50 |
| `TestVolume` (hdiutil disk images) | Disk, NativeAEA, NativeZip, NativeArchives, NativeMacEncodings tests | ~40 |
| Reference tools by absolute path (`/usr/bin/aa`, `ditto`, `zip`, `tar`, `xar`, `xip`, `compression_tool`, `openssl`, …) | NativeAEA (~60), NativeZip, NativeArchives, Disk tests; NativeZip/NativeAEA benchmarks | ~110 |
| Apple's `Compression` (`compression_encode_buffer`, `COMPRESSION_*`) | `BytesReferenceCodecs` (public API takes `compression_algorithm`), 26 BytesCompression tests, benchmarks, NativeAEA, NativeZip | ~60 |
| SDK `zlib` module | `BytesReferenceCodecs`, BytesCompression and NativeZip tests and benchmarks | 16 |
| CryptoKit, Security, CommonCrypto, AppleArchive, ObjectiveC | BytesCompression benchmarks/tests, NativeAEA tests, `DiskTestSupport/Manifest.swift`, one Disk test | ~15 |
| `copyfile(3)` | Disk, NativeAEA, NativeMacEncodings tests | ~15 |
| `getumask()` | Disk, NativeZip, Native7z sources; Disk, NativeAEA, NativeRar tests | ~15 |
| Process measurements: `proc_pid_rusage` (footprint), `mach_vm_region` (resident pages), `sysctlbyname` (core counts) | BytesCompression tests and benchmarks, NativeRar tests | 4 sites |
| Volume facts: `pathconf(_PC_CASE_SENSITIVE)`, `statfs` | Disk, NativeAEA, NativeArchives tests | 3 |
| `F_NOCACHE`/`F_PREALLOCATE` write probes | Disk benchmarks | 1 file |
| System libraries missing from `swift:6.4.3-resolute` | `bzlib.h` (CBZip2), `libdeflate.h` (CLibDeflate); zlib, zstd, xz and brotli headers are there | 2 |

## Does swift-system expose `System`?

No. swift-system builds its own module, `SystemPackage`, with its own `FilePath`, `FileDescriptor` and `Errno`, even
on macOS (checked in 1.9.0: `public struct FilePath` in `Sources/System`, no re-export of Apple's module). The API
matches, but the types differ from Apple's. The Unwrap app imports Apple's `System` and passes `FilePath` values into
Disk, so macOS must stay on Apple's module. Today 50 library files in Disk and the formats, and about 100 test and
benchmark files, repeat a conditional import. The fix is one re-export (§1), not a single module.

## Rules for the change

- **One interface, per-platform bodies in one place.** `#if canImport(Darwin)`/`#if os(Linux)` lives in the file that
  implements a primitive, never at its callers. Tests and benchmarks call the primitive and gate on what it reports.
- **Unsupported is a value, not a compile error.** Where Linux can't do something (xattrs, as Disk decided; file
  flags; ACLs; `decmpfs`; disk images; Apple's frameworks and tools), the primitive compiles on Linux and reports
  that it isn't available: a `false` from `isSupported`, `nil` from a reader, or a thrown `Unsupported` error from a
  writer.
- **Tests skip visibly.** A test needing a capability carries a trait (`.enabled(if:, "reason")`), never `#if` around a
  whole `@Test`. A body that names an Apple-only symbol keeps that symbol inside the helper. Where a body must name
  it directly (a CryptoKit comparison), the body is `#if canImport(…)`, under BytesTesting's `.appleReference(…)`
  trait (already the pattern in Bytes).
- **Benchmarks register only what can run.** A row comparing with an Apple framework or tool is registered when the
  primitive says it's available (a runtime `if`, compiled everywhere). Darwin-only write strategies are
  per-platform cases of the strategy enum.
- **macOS behavior is unchanged.** Every helper's Darwin body is the code it replaces. Thresholds, baselines and
  benchmark names stay the same on macOS.
- Access follows usage. Helpers that test and benchmark targets in other packages use are `public` in the support
  products (`BytesTestSupport`, `BytesTesting`, `DiskTestSupport`, `DiskTesting`). Library primitives the formats or
  the app use are `public` in Disk.

## 1. `FilePath` and the C library: imports

- **Disk re-exports the system module**, in one file (`Disk/Sources/Disk/SystemModule.swift`):
  `#if canImport(System) @_exported public import System #else @_exported public import SystemPackage #endif`. The
  repo already uses `@_exported` once (BytesMacros re-exports Bytes). Every Disk-based target drops its conditional
  import and gets `FilePath` from `import Disk`. A file whose public API names `FilePath` imports Disk `public`, as it
  imported System `public` before. The seven other `Package.swift`s drop their Linux-only swift-system dependency;
  only Disk keeps it.
- **Tests and benchmarks drop `import Darwin`** where they import Foundation, which re-exports the C library on both
  platforms (`Darwin` and `Glibc`). The few that use libc without Foundation import Disk, which re-exports neither,
  so those keep `#if canImport(Darwin) import Darwin #else import Glibc #endif`. Expected to be ~0 files after the
  helpers below take the Darwin-only calls.

## 2. Library primitives in Disk (public: the formats, the app, tests and benchmarks use them)

Each replaces a per-platform split that already exists or that callers would otherwise write.

| Primitive | Replaces | Darwin | Linux |
|---|---|---|---|
| `Umask.current: UInt16` (reads the mask without setting it) | `getumask()`: Darwin's libc returns `mode_t` (`UInt16`), my Linux `public func getumask() -> UInt32` | `getumask()` | `/proc/self/status` `Umask:` (today's code, moved) |
| `ExtendedAttributes`: `names(ofItemAt:)`, `value(_:ofItemAt:)`, `set(_:_:onItemAt:)`, `remove`; descriptor forms; `isSupported` | raw `getxattr`/`setxattr`/`fsetxattr`/`listxattr` in tests, `StuffItArchive.resourceFork(of:)`'s `#if`, `Quarantine.init?(copyingFrom:)`'s `#if`, DiskTestSupport's readers | the syscalls with `XATTR_NOFOLLOW` | readers return `nil`/`[]`, writers throw `ENOTSUP` (Disk writes no xattrs on Linux: counted as `withoutExtendedAttributes`) |
| `FileFlags: OptionSet` (`UInt32`, Darwin's values: `.noDump`, `.immutable`, `.appendOnly`, `.opaque`, `.compressed`, `.tracked`, `.dataVault`, `.hidden`, `.systemImmutable`, …), plus `FileFlags.isSupported` | `UF_*`/`SF_*` in tests and benchmarks, the private Darwin-valued constants in `SyscallsLinux.swift` | the `UF_*` values | the same values; setting non-empty flags throws `ENOTSUP` |
| `VolumeTraits(at:)`/`(descriptor:)`: `isCaseSensitive`, `kind` (`.fat`, `.local`, `.other`), `compresses`, `storesExtendedAttributes`, `storesFileFlags`, `identifiesFiles` | `pathconf(_PC_CASE_SENSITIVE)` and `statfs` in tests, the internal Linux `VolumeKind`, `Destination`'s capability reads, `Files.isCaseSensitive` | today's `getattrlist`/`pathconf`/`statfs` reads | `fstatfs` `f_type` (today's allow-list) |
| `DirectoryReader` (a `~Copyable` stream on a descriptor): `forEach { (name: Span<UInt8>, type: EntryType) in … }`, no allocation per entry | `readdir` loops with `d_namlen` (Darwin) or `strlen` of `d_name` (Linux) in Disk (Destination ×2, Staging, TreeRemoval, Descriptors), `StuffItSplit`, DiskTestSupport `Tree.swift`, two tests | `d_namlen` | `strlen(d_name)` bounded by the record |
| `HeapUsage.bytesInUse` | already common | `malloc_zone_statistics` | `mallinfo2` |

Kept internal with one internal interface (callers are only in Disk): `Sys` (Darwin and Linux files with the same
signatures), the `stat` field names (`st_mtimespec` and the others), `DirectoryStream`, the CPU count, temporary
files, the staging host tag. They need no further work.

**`ArchiveCommandLine` (NativeArchives' shared CLI layer)**: `nunzip`'s `fnmatch` with a private Linux
`FNM_CASEFOLD`, and its `Darwin.write`/`Glibc.write`, become `NamePattern.matches(_:_:ignoringCase:)` and
`StandardOutput.write(_:)`, next to `Console.readPassword`, which already hides `readpassphrase` versus termios.

## 3. Test support: capabilities, helpers, traits

**`DiskTestSupport` (no Swift Testing)**:
- `TestCapabilities` (or static members on the primitives above): `extendedAttributes`, `fileFlags`,
  `creationTimes`, `accessControlLists`, `fileCompression` (decmpfs), `diskImages` (hdiutil). All are `true` on
  macOS and `false` on Linux.
- Writers for setting up tests, which throw `Unsupported` where the capability is false:
  - `setFlags(_:ofItemAt:)` (chflags);
  - `setCreationTime(_:ofItemAt:)` (setattrlist);
  - `setAccessControlList(text:ofItemAt:)`;
  - `copyItem(_:to:preservingMetadata:)` (copyfile `COPYFILE_ALL`; Linux copies data, mode and times).
- Readers that return `nil` on Linux: `accessControlListText`, `decmpfsType`, `decmpfsStoredBytes`. The new
  `TreeItem.creation` (birth time) is `nil` on Linux, and `TreeItem.flags` is `nil` there as well. Tests that read
  `stat` fields directly switch to `readItem`.
- `TestVolume`: `TestVolume.isSupported` (hdiutil present); `init` throws `Unsupported` on Linux.
- `Manifest.swift`: SHA-256 from BytesCrypto (the repo's own, already a dependency through Bytes) instead of CryptoKit.
- `FileCache.bypass(descriptor)` for benchmarks: `F_NOCACHE` on Darwin; on Linux, `posix_fadvise(DONTNEED)` after
  writes. The Disk write probes get per-platform strategy lists: `F_PREALLOCATE` on Darwin, `fallocate` on Linux.

**`DiskTesting` (Swift Testing)**: one trait per capability, as `.appleReference` is in BytesTesting:
`.needs(.extendedAttributes)`, `.needs(.fileFlags)`, `.needs(.diskImages)`, …, with a reason ("Disk writes no
extended attributes on Linux").

**`BytesTestSupport`/`BytesTesting`**:
- `ExternalTool`: callers name tools (`"ditto"`, `"zip"`, `"bsdtar"`), not `/usr/bin/…` paths. `ExternalTool.locate`
  (it exists) finds them on `PATH`, and `ExternalTool.isAvailable(_:)` answers. Trait `.tool("ditto")`: "needs
  ditto, which this system lacks". On Linux, tools that exist there (`zip`, `unzip`, `tar`, `bsdtar`, `cpio`, `gzip`,
  `bzip2`, `openssl`) run; Apple's (`aa`, `aea`, `ditto`, `xar`, `xip`, `compression_tool`, `xattr`, `hdiutil`) skip.
- `ProcessMemory.physicalFootprint` (Darwin: `proc_pid_rusage` `ri_phys_footprint`; Linux: `RssAnon` from
  `/proc/self/status`) and `ProcessMemory.residentBytes(in:)` for NativeRar's region probe (Darwin:
  `mach_vm_region_recurse`; Linux: `/proc/self/smaps` `Rss` of the region). Linux numbers aren't the same quantity,
  so tests that compare against a bound stay tied to the platform's own measure, which documents what it means.
- `Machine.performanceCores`/`Machine.cores` for benchmark labels and widths (Darwin: `hw.perflevel0.physicalcpu`;
  Linux: `sysconf(_SC_NPROCESSORS_ONLN)`).

## 4. Reference codecs and Apple frameworks

- **zlib**: a `CZlib` system library target (`pkgConfig: "zlib"`, header `zlib.h`, link `z`) in BytesCompression,
  used on both platforms in place of the SDK's `zlib` module. One import everywhere (`BytesReferenceCodecs`, tests,
  benchmarks, NativeZip's tests and benchmarks).
- **`BytesReferenceCodecs.AppleCompression`** takes its own `AppleCompression.Algorithm` enum (`lzfse`, `lz4`,
  `lz4Raw`, `lzbitmap`, `lzraven`, `lzma`, `zlib`, `brotli`) instead of `compression_algorithm`, and gains
  `isAvailable`. On Linux, `encode`/`decode` aren't callable in practice, because tests and benchmarks gate on
  `isAvailable` (they trap with a message if called). A `Codec` value holds preallocated scratch for benchmark loops,
  which today call `compression_encode_buffer` directly with scratch they made. Every `import Compression` in tests and
  benchmarks goes; tests carry `.appleReference("Compression")`.
- **CryptoKit, Security, CommonCrypto, AppleArchive**: equivalence checks use swift-crypto's `Crypto`, as Bytes'
  tests do now. Comparisons that measure or need Apple's implementation specifically keep it, with
  `.appleReference(…)`, the symbols under `#if canImport` inside the body, and benchmark rows registered only where
  `hasAppleFrameworks`. `LZVNTests` makes fixtures with AppleArchive: `.appleReference("AppleArchive")`.
  `StoredProgressTests`'s `import ObjectiveC` and `CorpusTests`' `NSString` become Swift equivalents.

## 5. `Tools/linux`: an image with the reference libraries

- `Tools/linux/Containerfile` (or `Tools/lib/linux.Containerfile`): `FROM swift:<tag>-resolute`, plus `libbz2-dev`,
  `libdeflate-dev` and `pkg-config`, the reference tools tests will want later (`zip`, `unzip`, `libarchive-tools`,
  `cpio`, `xz-utils`, `bzip2`, `zstd`, `brotli`, `openssl`), and `procps`. The image is tagged
  `experiments-swift:<tag>-<hash of the file>` and built on demand by `Tools/linux swift` (~40 s).
- `container build` resolves through its builder VM. In the probe the builder's default resolver failed (`apt-get
  update` found no packages). The tool starts the builder with the host's resolver (`scutil --dns`, first
  nameserver), never a fixed public one. It stops the builder only if it started it.
- `list`/`prune` cover the derived images (current vs. stale by hash) and the builder. `Tools/tests/linux.sh` checks
  the image build.

## 6. Order of work

1. Library primitives in Disk (§2) and `SystemModule.swift`, with Disk's sources and the formats' sources moved onto
   them; `ArchiveCommandLine` helpers. Build macOS (all packages, Unwrap's `mise run build`) and Linux
   (`NativeArchives build`).
2. Support layers (§3) and reference codecs (§4: CZlib, `AppleCompression`); the derived image (§5).
3. Callers, in parallel by package once 1 and 2 land (at most three agents, `-j 8`, `--cpus 8`):
   - (a) BytesCompression tests and benchmarks;
   - (b) Disk tests and benchmarks, NativeMacEncodings, NativeStuffIt;
   - (c) NativeAEA, NativeZip, NativeRar, Native7z, NativeArchives.
   Each finishes with its packages building on macOS (`swift build --build-tests`, no warnings) and on Linux
   (`Tools/linux swift PKG build --build-tests`, plus `-c release --product` for each benchmark executable), and runs
   nothing.
4. `swiftformat .`, macOS `swift build --build-tests` everywhere again, Unwrap's build, and every package on Linux
   again. Update `LESSONS.md` ("What isn't portable yet"), `PACKAGES.md` (Disk's new public primitives, support
   targets) and `Tools/README.md` (the image).

**Checks without running tests**:
- Builds on both platforms, with no warnings in our sources.
- `grep` for stray `import System`, `/usr/bin/`, `import Compression`, and `#if os` in tests and benchmarks.
- Each new helper's Darwin body diffed against the code it replaced.

## Risks

- **`@_exported` from Disk** makes `System` (or `SystemPackage`) visible wherever Disk is imported, including in the
  app (which imports both today, so no change). Under `InternalImportsByDefault`, a file that names `FilePath` in
  public API must import Disk `public`. A misstep shows up as a compile error, not a behavior change.
- **`DirectoryReader` is on Disk's tree-removal and sweep paths.** It has to stay allocation-free and not slow them:
  check `Tools/calls` for `swift_allocObject` in the loops. No benchmark run is needed for the build step, but the
  disassembly can be read.
- **The skip conditions are only evaluated once tests run.** This step proves compilation, not that every Linux skip
  is right. The next step, running the suites, will show tests that should skip but don't.
- **Large mechanical churn** (~400 call sites across nine packages). Helpers keep each site a one-line change.
  Agents keep to their packages and format only their own files.

## Decisions after review (2026-12-13)

An adversarial review (probes on macOS and in the tools image) confirmed the re-export, Foundation's re-export of the C
library under MemberImportVisibility, `CZlib` beside the SDK's `zlib` module, and the image's libraries. Changes:

1. **Blocker, fixed: Ubuntu's libzstd exports no `ZSTD_XXH64`** (Debian links zstd against the system libxxhash), which
   `XXHash64Tests` and the benchmarks bind with `@_extern(c)`. A reference `XXHash64Reference.hash(_:seed:)` in
   `BytesReferenceCodecs` binds `ZSTD_XXH64` on Darwin (Homebrew's zstd) and `XXH64` from libxxhash on Linux
   (`libxxhash-dev` added to the Containerfile); both callers use it.
2. **`DirectoryReader` dropped.** No source uses `d_namlen` any more; Disk's loops use `d_name` with `strlen`/`strcmp`
   on both platforms, and `TreeRemoval`'s pull loop (rewind, budgeted reopen, levels in an array, C strings to
   `unlinkat`) doesn't fit a `~Copyable` callback reader.
3. **`VolumeTraits` doesn't touch `Destination`.** Each trait is computed when asked (one call each), so Disk's own
   reads, their fallbacks (`?? true` for compression and xattrs, `?? false` for file identity), and its syscall counts
   stay as they are. It serves callers outside Disk (tests).
4. **Running macOS suites after the library changes: not in this step** (the user asked for compilation only). The
   library changes are kept small: `Umask`, the import re-export, `nunzip`'s helpers, `AppleCompression`'s signature.
   `Destination`'s reads and every hot loop are unchanged. The next step, running the suites on both platforms,
   starts with macOS's Disk and format suites and Disk's zero-malloc and syscall thresholds.
5. **Survey gaps added**: `Darwin.stat`/`Darwin.write`/`Darwin.umask` qualified calls in tests; `fcntl(F_GETPATH)` in
   NativeArchives' `VolumeTests` (DiskTestSupport `path(of descriptor:)`: `F_GETPATH`, or `/proc/self/fd/N`);
   `Disk/Benchmarks/DiskBenchmarks/Probes.swift` is Darwin through and through (`getattrlist`, `st_flags`,
   `O_NOFOLLOW_ANY`), so its Darwin-only probes are registered on Darwin only, behind a helper that says which are
   available. 27 test files import `System` and a format module without Disk: they gain `import Disk`.
6. **`CZlib` reaches other packages through `BytesReferenceCodecs`**, which re-exports it (`@_exported public import
   CZlib`): a system library target isn't in a product.
7. **`hasAppleFrameworks` moves to `BytesTestSupport`** (benchmarks can't link Swift Testing). BytesTesting keeps
   the trait and reads it from there.
8. **Dependencies**: DiskTestSupport adds `BytesCrypto` (SHA-256 for manifests). Tests that only hash use BytesCrypto.
   Only real comparisons with CryptoKit use swift-crypto's `Crypto`, as Bytes' tests do.
9. **`Umask.current` returns `mode_t`** (Darwin's `UInt16`, Linux's `UInt32`), because tests combine it with `st_mode`.
10. **Disk's own nine files drop their conditional import too**: the re-export covers the whole module.

## Outcome (2026-12-13)

Every package's test targets and benchmark executables compile on Linux (`Tools/linux swift PKG build
--build-tests`, and `-c release --product …Benchmarks`) and still on macOS, with no warnings: Bytes, BytesCompression,
Disk, NativeZipArchive, NativeAEA, Native7z, NativeRar, NativeMacEncodings, NativeStuffIt, NativeArchives. Nothing
was run on either platform; library behaviour on macOS is unchanged except where noted below.

**The shared layer** (§1–§4, then the review's fixes):

- Disk: `SystemModule.swift` (the one re-export), `Umask.current`, `ExtendedAttributes`, `FileFlags`,
  `VolumeTraits` (`isCaseSensitive: Bool?`); `Quarantine.init?(copyingFrom:)` and StuffIt's `resourceFork(of:)`
  moved onto `ExtendedAttributes` (same answers: probed). `Sys.readVolumeCapabilities` (uncounted, by descriptor or
  by path) beside the counted call.
- DiskTestSupport: `TestCapability`/`Unsupported`, `creationTime(ofItemAt:)`, `path(ofDescriptor:)`,
  `TestVolume.isSupported`, public `stat` accessors (`modificationTimespec`, `accessTimespec`, `creationTimespec`,
  `fileFlags`: three packages had written their own), readers and `TreeManifest` portable (BytesCrypto's SHA-256).
  DiskTesting: `.needs(…)`.
- BytesTestSupport: `hasAppleFrameworks`, `ProcessMemory`, `Machine` (Linux: the CPUs `Cpus_allowed` gives),
  `ExternalTool.systemTool`; BytesTesting: `.tools(…)` (`locate`) and `.systemTools(…)` (`systemTool`), one trait
  per lookup.
- BytesReferenceCodecs: `CZlib` re-exported, `AppleCompression.Algorithm`/`Codec`/`isAvailable`,
  `XXHash64Reference`. ArchiveCommandLine: `NamePattern`.
- `Tools/linux`: the tools image (`Tools/lib/linux-tools.Containerfile`), `image --tools`, the builder in
  `list`/`prune`.

**The review** (adversarial, probes in `~/Scratch/linux-plan-review.noindex/probe2`) found one bug both builds passed:
`physicalFootprint` would have trapped on every Linux call (a tab after `/proc/self/status`'s colon). Also fixed:
`.tools` accepting what the body's lookup couldn't find; `VolumeTraits` needing read permission for two traits
(now `getattrlist` by path); case sensitivity guessed `true` for shares (now `nil`); ntfs3's `f_type` (Disk's
`VolumeKind` now treats ntfs3 volumes as local, a Linux library change); virtiofs's name (FUSE's number); stale
" (deleted)" paths; `ERANGE` when an attribute grows between the size query and the read; `FileFlags.set([])`
hiding a missing path on Linux. Rejected: none.

**Gated off on Linux** (visible skips): tests and benchmark rows needing Apple's Compression, CryptoKit, Security,
CommonCrypto, AppleArchive; our decoders' rows whose inputs only Apple's encoders make (LZFSE, LZ4 frames, LZBITMAP,
LZRAVEN); BytesCrypto's ECC/RSA/X.509 benchmark rows whose fixtures come from CryptoKit or Security; extended
attributes, flags, creation times, ACLs, `decmpfs`, disk images (`.needs`); Mac-made manifest comparisons
(`.needs(.fileFlags, .extendedAttributes)`); Apple's tools (`.systemTools("aa", "ditto", …)`). Disk's benchmark probes
register only on Darwin.

**macOS changes to note**: StreamedFormats' LZW and LZ4-frame benchmark rows register only when `compress`/`lz4` exist
(a missing tool used to trap in setup); the libzstd XXH64 row calls through `XXHash64Reference` (not `@inlinable`;
time it before comparing with old baselines); Disk tests set xattrs and flags without following links (every target
is a regular item: same result).

**For the step that runs the suites on Linux** (what compiles but will fail or mislead there):

- About 90 hard-coded tool paths in NativeAEA's and NativeZip's tests and benchmark fixtures have no trait yet
  (`/usr/bin/aa` 23, `openssl` 12, `zip` 9, `aea` 8, …): most AEA suites need suite-level `.systemTools("aa",
  "aea")`. `XcodeConformanceTests` (opt-in) too.
- Disk's and NativeMacEncodings' tests that check quarantine or attributes at run time beyond the gated ones
  (`DestinationTests`' other quarantine tests, `DuplicateTests`' attribute checks, `RoundTripTests`,
  `StuffItSplitTests`) need `.needs(.extendedAttributes)`; `DecmpfsTests` is gated whole, though two of its tests are
  pure and could run.
- Whether each `SyscallFaults` kind a test fails is reached on Linux.
- NativeRar's unrar reference is a downloaded Mac binary under `TestData/`: on Linux it exists but can't run, and
  those tests return early (invisible skips): give them a trait that checks the binary runs.
  `RobustnessBulkTests.solidOverrunWindows`' bound is Darwin's measure (Linux's counts glibc's large blocks).
  `VolumeFixtures` uses `uuencode -o`.
- Then macOS's Disk and format suites and Disk's zero-malloc and syscall thresholds (decision 4).

**Proposed, not done**: ECC/RSA fixtures without CryptoKit (BytesCrypto keys and a fixed RSA PEM) so those rows run
on Linux; one helper for "formats whose streams need Apple's encoder" (three files filter `Kind.available`
alike); `packAppleDouble` (`copyfile` PACK) beside DiskTestSupport's AppleDouble readers if a second user appears.
