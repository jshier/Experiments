# Unwrap: results

(Nunarchiver until 1.1, 2026-12-11; the sections before then use the old names: the app Nunarchiver, its tool
`nunarchive`.)

The app's own numbers: expansions through the app, timed from its log line. The libraries' numbers are in their
packages' records (`Disk/RESULTS.md`, `NativeAEA/RESULTS.md`, `NativeZipArchive/Benchmarks/RESULTS.md`,
`Native7z/RESULTS.md`, `NativeMacEncodings/RESULTS.md`); earlier app timings of Xcode's archives are in
`NativeAEA/RESULTS.md` (2026-11-21).

## How it's measured

`mise run bench [--app APP] [--rounds N] [--xcode] [--cli UNWRAP]` (`mise.toml`): every archive in its list cloned into a directory of
its own under `~/Scratch/unwrap-bench.noindex`, opened with `open -W -n -a APP`, and timed by the app's log line
(`NAME: expanded to … in S s, N entries, B bytes`: the expansion from its start to the tree published, without the
launch). "Wall" is
`open -W` around the whole launch, expansion, and the second the app waits before quitting. Inputs: `sdk-shaped` (one
SDK tree of 6,649 items, 91 MB, in six formats), `sdk-compressed` (the same tree's tar, plain and as every single-file
codec; new set), `archive-coverage`, `nativezip-formats`, `native7z-formats`, `mac-encodings`, and with `--xcode` the
Xcode archives in `~/Scratch`.

**Measure what `mise run build --release` made last.** `mise run test --release` builds into the same place, with the
packages as frameworks in the app: a different program (its helper loads BytesCompression twice). Build again after it;
a product to measure has no `Contents/Frameworks`.

**The CLI against the last release and the other tools** (`mise run compare`, `Scripts/compare-cli`): its runs, and
how they're made, are in `COMPARISONS.md` from 2026-12-17 on; the README's tables come from there.

## Open items

Left open by the inspector and "archives together" work (2026-12-19; designs in `DESIGN.md`).

**Inspector, not built**: the Stream and Layers views (`Designs/Inspector/DESIGNS.md`); "Extract to…" a chosen folder
(`ArchiveExpansion.stage` could serve it now); dragging the map's tiles out; window restoration; listing an encrypted ZIP without its password (a later
library option).

**Inspector, unconfirmed**: Quick Look's panel and a real drag to the Finder (2026-12-30: tested up to AppKit's edge, and not by 1.6.0's UI tests either;
`DESIGN.md`, "Quick Look and dragging out"). 120 Hz. Every frame recording ran with the screen locked (60 Hz); confirm on an awake,
unlocked XDR display (`Tools/frames`, whose `target_ms` should read about 8.1), and HDR's look there too. While
zooming the base canvas's Draw runs p50 3.14 ms, max 5.99 ms, against the zoom design's 1.5 ms target (under a 120 Hz
frame's 8.3 ms, but over a third of it: "Continuous zoom" below).

**Inspector, known defects** (found by the reviews, left):
- A tar's stored `.` component makes its reader refuse the path as unsafe, in whole-archive expansion too (Disk's
  sanitizer would drop it).
- A path's empty and `.` components show as folders in the tree (`a//b`, `a/./c`; from `PathClaims`).
- A duplicate's resource fork adds its bytes to the first entry's node.
- Copies of an `ArchiveTree` share `PathClaims`' fold arena: safe to read while the original appends, not to append to
  two copies at once.
- A truncated tar catalogues without an error.
- A hard link to a duplicated name gets the later entry's data on extraction.

**Archives together, deferred or kept**:
- Disk's post passes, a lone extraction's first 4 inline jobs, and `Removal` take no `VolumeSlots` slots: contention
  from them never showed once admission ran Xcode-sized expansions in turn.
- The width formulas (`DiskDefaults.fileSystemWidth`, `passWidth`) rest on M3 Ultra measurements only; admission adapts
  instead, and they stay until another machine is measured.
- No CPU share per expansion (the cooperative pool shares the cores); revisit only if decoders crowd writers.
- Across containers each admits on its own, not measured in the app (two Xcode archives, SSD and RAM disk, by hand:
  12.1 s against 8.9 s alone).
- A younger extraction may hold an older one's slot for up to 64 jobs (hand-over counts jobs, not time); the
  oldest-waiter atomic shares a cache line with the pool's lock (one relaxed load a job past 64).
- `Archive.knownEntryCount` counts entries, not the folders they imply, and 1 for uuencode, which can hold a few
  files (both still small).
- `unwrap extract -d` runs stream-format archives (`.aea`, `.aar`, `.xip`, tar, cpio) in turn with any other: they have
  no footprint without reading them through.
- With several archives, `expand`'s published names (`X`, `X 2`) follow which finishes first, as in the app; tool rows
  count East Asian ambiguous characters as one column; off a terminal, notes come in the order archives finish.

## 2027-01-01, evening: a smaller app (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 3 to 7)

Archived as a release is, both signed for this Mac alone. Why it was big, and what else could go: `../Writeups/Binary-Size-2027-01-01.md`.

| Bytes | 1.7.0 | Now | |
|---|---:|---:|---:|
| The app | 31,154,271 | **24,234,779** | −22% |
| Its zip | 15,759,625 | **11,689,987** | −26% |
| `Contents/MacOS/Unwrap` | 16,978,176 | 14,317,632 | −16% |
| `Contents/Helpers/unwrap` | 11,496,608 | 9,427,264 | −18% |
| `Assets.car` | 2,547,352 | 354,952 | −86% |

- **Two settings of the app's target.** `ASSETCATALOG_COMPILER_SKIP_APP_STORE_DEPLOYMENT` leaves out the 1,024-pixel bitmaps of the icon, one for the App Store; macOS draws the icon from its layers, the same at 512 and 1,024 pixels and within 2 of 255 below. `LD_EXPORT_SYMBOLS` is off where Xcode strips, which is when archiving (it follows `DEPLOYMENT_POSTPROCESSING`): `strip` empties that table and leaves its 721 KB. Other builds keep it, as the unit tests link against it in Release too.
- **The archive readers once instead of up to 13 times**: `../NativeAEA/RESULTS.md`, same date.
- **Expansions take the same time**: 52 archives through both apps, two rounds in turn, and six archives that differed then, six rounds more: medians 0.195 and 0.202 s (`sdk.tar.gz`), 0.258 and 0.236 (`.bz2`), 0.249 and 0.249 (`.xz`), 0.270 and 0.267 (7z).
- Tests: the unit tests in Debug (144) and Release (140), 40 on real archives. The UI tests weren't run.
- **Released as 1.7.1 (15)** the same day: 24,272,858 bytes, its zip 11,710,401, the tool 9,445,360 (the Developer ID's signature and the ticket are a little larger). 263 archives list and test as with 1.7.0. The first release whose `archive` ran the machine-code gates, 189 of them.

## 2027-01-01: 1.7.0 (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

The tool alone, in turn with 1.6.0's: Xcode 27.3 RC `.aea` 9.03 → 6.98 s (`--no-quarantine` 8.03 → 5.49, xaea 6.16), one 2 GB `.xz` by `xz -9` 2.17 → 1.23 (7-Zip 1.65), one 2 GB file in a 7z 1.05 → 0.80 (7-Zip 1.26), archives of small files level. `../Writeups/Performance-Summary-2027-01-01.md`.

The app has two new settings, both as before unless changed: General, "Don't keep the archive's dates" (`IgnoresDates`, `unwrap --no-dates`), and LZ4 among the ways to compress expanded files. Tests and the comparison: below and in `COMPARISONS.md`.

### The app's `unwrap`, built by SwiftPM (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 5)

The app embeds the program that `Tools/build-cli` makes of NativeArchives, as swurl, swing, and swerf are made: Xcode's own link of it keeps what nothing uses. The `UnwrapTool` target compiles nothing now; its script runs `mise run tool` (`Scripts/build-tool`) when one of the
packages changed, and signs what comes of it. 61 starts in turns by `posix_spawn`, without a shell; the least, and in brackets the median. Both programs stripped and signed with the hardened runtime. Old is 1.6.0's:

| | 1.6.0 | now | |
|---|--:|--:|--:|
| `--version`: M instructions | 42.1 | **33.4** | −21% |
| … ms | 3.59 (3.90) | **3.00** (3.16) | −16% |
| `list one.zip`: M instructions | 43.5 | **35.1** | −19% |
| … ms | 3.94 (4.26) | **3.36** (3.62) | −15% |
| Symbols looked up | 1,649 | **1,128** | |
| Size, MB | 14.2 | **11.5** | |

- **The same program everywhere but in Debug**: by its UUID, the one in the Release app that the tests run, in the archive's Developer ID export, and from `mise run tool`. Its dSYM is the archive's. The notarization checks pass (`mise run archive`, nothing sent). It has no `__info_plist` section any more: nothing read it.
- **1,249 command lines** beside 1.6.0's: 30 differ, by `--dates`, `--no-dates`, and `lz4` in help, messages, and completions, and one time.
- **Debug apps have a debug build of it**, as the link takes 65 s on one core. Seconds for a Debug build of the app: 10 when nothing changed, 14 after a file of the app, 15 after a file of a codec (the tool 4 of them, beside the app's own compiling). The tool from nothing: 37 s in debug, 142 to 218 for Release, 71 after a change.
- The unit tests (144) and those on real archives (40) pass.

### 1.7.0's app (the same machine, load 4 to 6)

`mise run bench --rounds 3` (Xcode two rounds), the expansion alone as the app logs it, archives read from the disk, the least (the README's app tables). `~/Scratch/unwrap-release.noindex/app-1.7.0*.tsv`.

| Archive | 1.6.0, 2026-12-31 | 1.7.0 |
|---|--:|--:|
| Xcode 27.3 RC `.aea` (until the app quits) | 8.5 (9.9) | **6.6** (8.0) |
| Xcode 27.3 RC `.xip` (until the app quits) | 9.9 (11.3) | 9.2 (11.0) |
| The SDK tree in 17 formats | 0.153 to 0.242 | 0.156 to 0.246 |
| `big.7z`, 4.8 GB | 0.749 | 0.726 |
| One 2 GB file in a 7z, 7-Zip's settings | 1.467 | 1.474 |
| `howfar.rar`, 29,210 files | 1.279 | 1.243 |
| sg2, RAR5, 7 volumes | 0.713 | 0.733 |

- `sdk.tar.xz`, `.bz2`, and `.gz` looked slower than the day before. Both apps in turn, six rounds: medians of 0.228 and 0.208 s, 0.178 and 0.185, 0.178 and 0.166. No difference.
- The 2 GB file is read from the disk here, which is what it waits for; from memory the tool takes 0.85 s for 1.05.
- The tool against 1.6.0 and everyone else: `COMPARISONS.md`, same date.
- **Tests at the release**: 144 unit tests, 40 on real archives, 15 UI tests, the suites of the 13 packages in the tool, and `Tools/bulk-tests`. Not run on a Mac with ten cores.

## 2026-12-31: 1.6.0's app (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4 to 7)

The notarized 1.6.0 (13), `mise run bench --rounds 3`, the expansion alone as the app logs it, archives read from the disk, the fastest of three or more (the README's app tables). `~/Scratch/unwrap-release.noindex/app-1.6.0*.tsv`.

| Archive | 1.5.0, 2026-12-23 | 1.6.0 |
|---|--:|--:|
| The SDK tree in 17 formats | 0.15 to 0.26 | 0.153 to 0.242 |
| `big.7z`, 4.8 GB | 0.74 | 0.749 |
| One 2 GB file in a 7z, 7-Zip's settings | not measured (the tool: 7.0) | 1.467 |
| VTK RAR5, solid | not recorded | 0.937 |
| sg2, RAR5, 7 volumes | 0.75 | 0.713 |
| `howfar.rar`, 29,210 files | 1.21 | 1.279 |
| `code4bench.rar` | 2.64 | 2.740 |
| `S3.rar`, PPMd | not recorded | 0.159 |
| Xcode 27.3 RC `.xip` (until the app quits) | 10.2 (12.1) | 9.9 (11.3) |
| Xcode 27.3 RC `.aea` | 9.0 (10.5) | 8.5 (9.9) |

- **Times of two days aren't a comparison.** `howfar.rar` and `sdk.tar.bz2` looked slower in the first three rounds (1.44 and 0.19 s). 1.5.0 and 1.6.0 in turn: `sdk.tar.bz2` level (medians 0.170 and 0.164, six runs each); `howfar.rar` 1.47 and 1.55, each from 1.2 to 2.0 s, and with the tools, 20 rounds read from the disk, 1.50
  and 1.49. No difference.
- The tool against 1.5.0 and everyone else: `COMPARISONS.md`, same date.
- **Tests at the release**: 144 unit tests, 39 on real archives, 15 UI tests (they take the screen, and macOS asks for a password first). The UI tests found what the unit tests hadn't: the search field that Find puts back into the toolbar had no keyboard focus, as it isn't in the window before the next layout.
- The inspector's toolbar is AppKit's and can be customized (`DESIGN.md`).

## 2026-12-30: the tools without Foundation, and one argument parser (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 9 to 11 from Spotlight and builds before)

The fork's two branches are one (`NativeArchives/ARCHITECTURE.md`, "The argument-parser branch"), and `unwrap` and `nunzip` load neither Foundation nor Core Foundation, as swurl, swing, and swerf already
didn't. Release builds with `-internalize-at-link`, `Tools/compare-runs`, the fewest of 15 launches (21 for the last seven rows), millions of instructions, the kernel's included:

| Launch | Before | The merged parser | and no Foundation | |
|---|--:|--:|--:|--:|
| `unwrap --version` | 68.9 | 67.8 | **56.0** | −19% |
| `unwrap list one.zip` | 70.2 | 69.3 | **57.0** | −19% |
| `unwrap extract --help` | 73.3 | 70.3 | **58.4** | −20% |
| `unwrap --generate-completion-script zsh` | 94.6 | 77.8 | **65.9** | −30% |
| `nunzip -l one.zip` | 63.6 | | **50.4** | −21% |
| `swurl --version` | 47.8 | | **46.4** | −3% |
| `swurl --help` | 68.8 | | **59.3** | −14% |
| `swing -c 1 127.0.0.1` | 42.8 | | **42.2** | −1% |
| `swerf --version` | 46.2 | | **45.9** | −1% |

- **In time**, `unwrap list one.zip` 6.21 → **4.89 ms**, CPU 4.78 → 3.97 ms, peak memory 8.4 → 5.9 MB (hyperfine without a shell, medians of 400 runs each, one after the other). 99 libraries are loaded, not 734.
- **What the parser's `Foundation` trait costs who asks for it**: swurl 57.4 M (+11.0), swing 53.5 (+11.3), swerf 57.1 (+11.2), and 2 ms of 8.
- **Core Foundation alone costs what Foundation does**: a program that prints a letter takes 24.2 M, linked with Core Foundation 36.0, with Foundation 37.0. So taking out `import Foundation` and leaving Disk's `import CoreFoundation`
  would have saved 1 M (which is why it looked not worth doing on 2026-12-22). It's loaded by the first name that isn't ASCII now.
- **An archive with such a name pays for it**: `unwrap test -q -i accent.zip -- É.TXT` 70.6 → 72.6 M.
- **What changed for people**: the progress rows' numbers are English in every language, as their words are, and `--fetch-wkms-key` goes through `/usr/bin/curl`, which takes a proxy from the environment, not from System Settings.
- 2,953 command lines (every option of every subcommand of the four tools, alone and with values) print the same and end alike, before and after, but for times, and names that took longer to look up than the script waited.

## 2026-12-26: `@DirectParsing` written again, and help made when it's shown

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4. The parser's `combined` branch at 22cff63 and at f07909c with `@DirectParsing` on every command and
option group (`NativeArchives/ARCHITECTURE.md`, "The argument-parser branch"). Release builds with `-internalize-at-link`; user and kernel instructions of the process alone, millions, fewest of
15 launches (so about 12 M below what `Tools/compare-runs` says of the same launch).

| Launch | Before | After |
|---|--:|--:|
| `unwrap --version` | 58.2 | **52.3** |
| `unwrap list x.zip` | 58.5 | **53.5** |
| `unwrap test -q x.zip` | 58.1 | **53.5** |
| `unwrap list --nope x.zip` (refused) | 70.8 | **55.6** |
| `unwrap extract --help` | 75.4 | **56.5** |
| `unwrap --generate-completion-script zsh` | 136.1 | **77.9** |
| `swurl --version` | 43.7 | **32.2** |
| `swurl -s -o /dev/null file://…` | 44.3 | **33.0** |
| `swurl --nope` (refused) | 50.7 | **35.9** |
| `swing --version` | 29.9 | **26.0** |
| `swing -c 1 127.0.0.1` | 31.0 | **27.8** |
| `swerf --version` | 35.5 | **30.0** |

- **About 50 M of `unwrap`'s launch comes before the first argument is read** (the loader, Foundation). Parsing `list x.zip` and opening it is about 1 M more than `--version`.
- **The other Mac's version** (2026-12-22, below) had `list` at 55.3 M, a refused line at 54.8, help at 55.6, and completions at 63.1, on the M3 Ultra: parsing costs about the same, completions more here.
  Which of the two is faster has to be measured on one machine.
- The same 4,416 command lines of the four tools (every option alone, with a good and a bad value, twice, each help screen, completions for three shells) give the same output and exit status before and after.

## 2026-12-22: 1.4.0's app (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, quiet)

`mise run bench`, one round, the app's logged seconds: the SDK tree in 17 formats 0.155 (tar.gz) to 0.270 (tar.lz), archive-coverage's nine 0.063–0.099,
the solid VTK RAR 1.065. The bench's clones aren't in the page cache, so read-ahead shows here.

Against the installed 1.3.2, three alternated rounds:

| Archive | 1.3.2 | 1.4.0 |
|---|---|---|
| big.7z (4.8 GB out) | 0.788, 0.985, 1.245 | 1.126, 0.972, 1.013 |
| sg2, RAR5, 7 volumes | 1.207, 1.264, 1.225 | 1.037, 0.750, 0.805 (−30%) |

(`big.7z` took 2.753 in the first full round, once: the disk. A single round can't be compared.) Tests: 77 unit tests, and 52 on real archives, on the
Release build. The tool against 1.3.2 and every other tool: `COMPARISONS.md`, same date. The `unwrap` tool is 11.6 MB stripped (1.3.2: 9.1) for the
four new formats, and starts with 62.8 M instructions (70.8).

**The public README's app tables**: the notarized 1.4.0 (11), `mise run bench --rounds 3`, archives not in the page cache, minimum of three: Xcode 27.3 RC
`.xip` 9.87 (`open -W` 11.31), `.aea` 8.05 (9.34); the SDK tree in 17 formats and XAR 0.156 (aar) to 0.255 (7z); big.7z 0.847, VTK RAR 0.975, sg2 0.708,
howfar 1.215, code4bench 2.730, S3 0.159, MITgcm 0.143; small archives 0.002–0.040. Raw: `~/Scratch/unwrap-release.noindex/app-all.tsv`. Archive
Utility's Xcode times there are still 1.2's, from macOS 27.2.1.

New here: file types for `.cab`, `.lzh`/`.lha`/`.lzs`, `.deb`, `.rpm`, `.zipx`, and a split set's first part (`.001`, `.z01`; as an alternate, like
`.a`); an archive's own problems shown in the inspector and as an expansion's warning.

## 2026-12-23: 1.5.0's app (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, quiet)

`mise run bench --rounds 3` on the Release build, the expansion alone as the app logs it, archives read from the disk, the fastest of three: an SDK tree in 0.15–0.26 s in
every format, big.7z 0.74, sg2's seven volumes 0.75, howfar.rar 1.21, code4bench.rar 2.64; a sparse tar 0.06, a 52 MB `winmail.dat` 0.013. Xcode 27.3's release candidates, the faster of two:
`.xip` 10.2 s and `.aea` 9.0 s (12.1 and 10.5 until the app quits). The tool against 1.4.0 on the `.xip`, eight runs each in both orders: 10.65 s against 10.75 (medians), 1,387 G
instructions each. The comparison with every other tool is in `COMPARISONS.md`.

## 2026-12-22, night: what a launch costs, by stage, and a folder check that started CarbonCore

Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 3–10: instructions and page faults, the fewest of 21 launches.

`ArchiveFormat.isFolder` asked Foundation (`URL.resourceValues`) whether a `.pkg` is a folder, and a process's first such question starts CoreServices and
CarbonCore, which lists every mounted volume. It's `lstat` now: 3.2 M instructions, 52 faults, and 35 system calls fewer for each `.pkg`.

| M instructions / faults | Before | Now | `pkgutil` |
|---|--:|--:|--:|
| extract `scripts-only.pkg` (3.6 KB) | 64.6 / 846 | 61.4 / 795 | 54.2 / 343 |
| extract `links.pkg` (7 KB) | 78.5 / 865 | 75.3 / 806 | 83.1 / 384 |

Where the 61.4 M go: a C program that returns takes 8.3; linking what `unwrap` links, 22.5; binding its 1,543 imported symbols, 45.6 (libswiftCore's 1,024 are 11.7 M,
libSystem's 166 are 8.1); `main` at 46.5; parsing 2.2; opening 2.2; extracting four files and two folders 8.9; ending 0.1.

**What's left is Foundation, 10 to 14 M and about 1.5 ms**, and only if it leaves entirely: argument-parser imports it (`LocalizedError`, `JSONEncoder`), and so do the
progress rows' localized byte counts and lists, for which no other system formatter gives the same text. With the parser as it is, taking it out of our own
modules saves 1.5–1.8 M: not done. No linker option helps (`-dead_strip_dylibs`, `-delay_framework`, stripping, 16 KB signature pages).

## 2026-12-22, evening: `unwrap` and `nunzip` with argument-parser's `@DirectParsing`

Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4–5. The same sources built twice: on the fork's `unwrap` branch at 1f4b386, and at
c8db78e with `@DirectParsing` on every command and option group. 25 launches each, in turn, `/usr/bin/time -l`; millions of instructions, the
minimum (a 4 KB ZIP where one is named).

| Command | Before | After | |
|---|--:|--:|--:|
| `unwrap --version` | 60.2 | 53.4 | −11% |
| `unwrap list X.zip` | 60.8 | 55.3 | −9% |
| `unwrap test X.zip` | 198.6 | 193.0 | −3% |
| `unwrap extract -d DIR X.zip` | 220.6 | 212.2 | −4% |
| `unwrap list --nope X.zip` (refused) | 72.8 | 54.8 | −25% |
| `unwrap extract --help` | 77.3 | 55.6 | −28% |
| `unwrap --generate-completion-script zsh` | 138.0 | 63.1 | −54% |
| `nunzip -l X.zip` | 56.8 | 53.5 | −6% |
| `nunzip --help` | 59.3 | 53.0 | −11% |

Output, errors, and exit status of 67 command lines (every help screen, refusals, completion scripts, `--experimental-dump-help`) are the same, byte for
byte. The program is 0.5% larger. Not timed on a quiet machine, nor against other tools: the full comparison comes with the next release.

## 2026-12-22, after 1.4.0: `unwrap` on the argument-parser branch

Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4. The same sources on argument-parser 1.8.2 and on the fork's
`unwrap` branch (NativeArchives/ARCHITECTURE.md, "The argument-parser branch"), SwiftPM release builds, fewest of three launches
on a one-file ZIP:

| Command | 1.8.2 | Branch |
|---|--:|--:|
| `list` | 62.0 M | 60.1 M |
| `list -l` | 62.0 M | 60.3 M |
| `--version` | 63.3 M | 60.1 M |
| `--help` | 64.5 M | 61.2 M |
| An unknown option | 78.2 M | 72.6 M |

In time it's under the noise: about 7 ms either way, the order of the two deciding which was ahead (400 launches each, both orders).

**What's left of a parse** (`list a.zip` through `Unwrap.parseAsRoot`): the first 6–8 M, each later one 1.9 M (0.11 ms). So a launch
pays the runtime's first uses, not the library's work: about 1.1 M at the first generic container (33 page faults), 0.5 M for
`Mirror`'s first `CustomReflectable` check, which a type fails only after every loaded image is searched, and 0.1 M for each
command's and option group's `KeyedDecodingContainer`. The warm 1.9 M is spread thin: reflecting the option groups 47%, decoding
20%. **Before `main` is most of a launch**: a C program is 10.8 M, a Swift one with Foundation 25.1 M (734 libraries loaded, whose
initializers even make ColorSync profiles), `unwrap` about 46 M. Only fewer imports, or no Foundation, would change that.

## 2026-12-21: what a launch of the tool costs, against 1.2.1 (1.4)

M3 Ultra (24P+8E), macOS 27.3.1, load 3–5. `COMPARISONS.md`'s +4.7% for a small StuffIt archive was the tool's own: a
one-file ZIP, tar, or tar.gz costs 1.3.2 the same 8.5 M instructions more than 1.2.1. 1.2.1's source and today's, built
alike, each stage's instructions and time read inside the process (`proc_pid_rusage`, the fewest of 9–15 runs):

| Stage | 1.2.1 | 1.4, before | 1.4 |
|---|--:|--:|--:|
| Launch, to `main` (dyld, libSystem) | 48.9 M, 5.2–5.5 ms | 52.3 M, 5.5–5.7 ms | the same |
| Arguments parsed | 9.5 M, 0.88 ms | about 14 M | **11.2 M**, 0.97 ms |
| Opened, extracted, published | 8.1 M, 1.05 ms | 8.5 M, 1.13 ms | 8.4 M |
| A one-file ZIP, whole process | 63.8 M, 8.0 ms | 72.3 M, 8.7 ms (1.3.2) | **69.4 M, 8.5 ms** |

- **A command line is parsed as the one command it names** (`Unwrap.parseCommand`; `expand` when it names none), not from
  the root, which reflects over the whole tree first. Whatever that parse refuses is parsed again from the root, whose
  answer is shown, so help, errors, the version, and completions are argument-parser's as before
  (`theCommandNamedParsesAsFromTheRoot` compares the two over about 60 command lines). −2.2 M; naming the parent
  command, which skips the completion script's checks, −0.75 M.
- `SystemResources` reads the machine with 11 calls to `sysctl` instead of 14 (a name costs two, about 5 µs each).
- **Left: 5.5 M instructions, 0.5 ms a launch, the price of the subcommands.** dyld looks up each of 1,531 imported symbols
  (1,380 in 1.2.1), about 1 µs each; Swift makes argument-parser's generic types for six option groups. No linker or
  compiler setting changes it: `-conditional-runtime-records`, `-no_exported_symbols`, and stripping each left the same
  fixups and counts. What would: libSystem's symbols bound to its sub-libraries directly (about 0.45 ms; declined
  2026-12-18) or parsing by hand (against the rules).
- A trap in the measuring: 1.2.1 has no `-q`, so a loop passing it timed a usage error, 1 ms faster than an expansion.

## 2026-12-19, later: `extract` runs its archives together (1.3)

`unwrap extract -d DIR A B …` runs them through the same admission as `expand` and the app, in turns only where their
paths may meet (`DESIGN.md`, "Archives together"). M3 Ultra (24P+8E),
release build, `Tools/compare-runs`, 3 rounds, minimum wall times. Eight disjoint ZIPs each time; "in turn" is one
process per archive (the old behaviour plus 7 process starts, ~5 ms each); "expand together" copies the ZIPs beside
themselves and expands them (`unwrap A B …`, the app's path); 1.2.1 is the release's tool, which ran `-d` archives in turn.

| Archives | together | in turn | expand together | 1.2.1 |
|---|---|---|---|---|
| SDK frameworks split by framework (33,552 files, 298 MB: small files) | 0.36 s | 0.44 s | 0.43 s | 0.36 s |
| 8 × one 50 MB text file (4 MB ZIPs) | 0.15 s | 0.21 s | 0.30 s | 0.14 s |
| 8 × one 100 MB base64 file (77 MB ZIPs, deflate -1) | **0.75 s** | 1.65 s | 0.90 s | 1.58 s |

Where one archive leaves the machine idle (one large file: a single decoding stream each), eight together take 2.1×
less time than in turn. Small files are bound by the volume's file-system lanes, which one archive already fills
(the admission runs many-entry archives in turn on one container): no gain, no loss. Instructions match 1.2.1's
(13.3 against 13.2 G; 11.6 against 11.5 G): footprints and turns cost nothing measurable. After the review's fixes
(footprints from cleaned, folded paths, folder entries), the framework set again: 0.41 s against 1.2.1's 0.38 s in one
interleaved run, 13.4 against 13.2 G instructions (each of its 33,552 names cleaned and folded: ~0.1 G). `extract`
together beats `expand` together because nothing is staged, published, or copied.

200 disjoint ZIPs of 500 small files (the review's case), 3 rounds:

| Run | Wall | CPU | Instructions | Peak memory |
|---|---|---|---|---|
| together, before | 6.16–14.1 s | 16.5 s | 127 G | 39 MiB |
| together, after | **2.35 s** | 11.5 s | 83.6 G | 55 MiB |
| 1.2.1, one process, in turn | 2.44 s | 11.6 s | 82.7 G | 9.5 MiB |
| `expand` together | 2.74 s | 12.6 s | 86.5 G | 27.5 MiB |

The extra CPU was the turns' bookkeeping: every event (an archive saying its footprint, starting, ending) re-checked
every waiting archive against every earlier one with set intersections under the lock. Disjoint archives never stop
the check early, so 200 waiters × 200 earlier archives × 5 intersections of 500 paths, hundreds of times (two thirds
of the samples). Meetings are now found once, as each archive says its footprint, by looking its paths up in an index
of those said before (`ExtractionFootprintIndex`), and kept as each archive's set of earlier ones it waits for; a
waiter's check is two comparisons. Small files gain nothing together (the volume's lanes are the limit, as in turn);
the memory is 200 archives open at once and the index's 100,000 paths.

## 2026-12-19, late night: the tool takes several archives as the app does (1.3)

`unwrap A B C` expands them together through `ExpansionAdmission.shared`, a row each on a terminal
(`DESIGN.md`, "Archives together"). M3 Ultra (24P+8E), release build.

| Run | Time | Notes |
|---|---|---|
| Xcode `.xip` and `.aea` together, rows | 20.2 s | the `.xip` first (~10 s), the `.aea` waiting for its writing, then ~9.9 s: the app's order and times (8.5 + 10.2 s) |
| Xcode `.aea` alone, rows against `--no-progress`, both in a pty, alternated | 9.10, 9.52 s against 9.35, 9.02 s | instructions 1,021.5 and 1,020.4 G against 1,022.0 G twice: rows cost nothing measurable |
| A 2,171-entry ZIP, rows against none | 0.08–0.09 s | +24–34 M instructions: Foundation's number formats loading (ICU) and the summary, once |

Rows are redrawn every 250 ms from polled counters (one `ioctl` for the size and one `write` per tick); nothing
changes where standard error isn't a terminal (pipes, files, `compare-cli`).

## 2026-12-19, night: performance pass against 1.2.1, and late opens

M3 Ultra (24P+8E), macOS 27.3, load 2–10 (`corespotlightd` at 2+ cores much of the time). 1.2.1 is the installed
release (`/Applications/Unwrap.app`); the new build is `mise run build --release`.

**One Xcode archive, the tool** (`Scripts/compare-cli --runs 4 xcode`, `~/Scratch/unwrap-compare.noindex/2026-12-19-2006`):

| Archive | 1.2.1 | 1.3 | Instructions | CPU s |
|---|---|---|---|---|
| Xcode 27.3 RC `.xip` | 11.24 ± 0.65 s | 11.32 ± 0.75 s | 1.40 → 1.41 T (+0.7%) | 143.0 → 146.1 |
| Xcode 27.3 RC `.aea` | 8.64 ± 0.25 s | 8.71 ± 0.45 s | 1.02 → 1.03 T (+1.0%) | 113.1 → 113.1 |

Where the instructions went (exact counts from `/usr/bin/time -l`, the `.aea`, alternated): 1.2.1 1,019.9 and 1,021.1 G;
1.3 with positioned reads (`--read-mode read`) 1,022.6 and 1,023.6 G; 1.3 as shipped (mapped segments) 1,024.4–1,029.2
G. The mapping (2026-12-19, `InputFile.mappingCanFault`) faults each 16 KB page once though every segment is asked
for ahead (`willNeed`): 132,587 page faults against 28, 1.7 GB more resident (file pages), 2–8 G kernel instructions,
at the same cycles (401–404 G every run), system time, and wall time, for 200 MB less peak footprint (1.26 against
1.46–1.55 GB) and no read buffers or `pread`s. Kept. The rest is within 0.2% of 1.2.1, the noise of a 32-thread run.

**One Xcode archive, the app** (`mise run bench --app`, alternated): `.aea` 8.96 and 8.84 s (1.2.1) against 8.86 and
8.40 s; `.xip` 10.17 and 10.15 s against 10.28 and 10.09 s.

**Small archives** (`compare-cli --runs 6 sdk xar stuffit`): every time within noise. Instructions swing ±4% both ways
between runs of the same path on the SDK tree (6,649 items: ditto's ZIP −2.6%, Info-ZIP's +4.1%). The StuffIt rows
each grew by the same ~8 M instructions, a cost per launch: `unwrap --version` runs 67.7 M instructions against 61.5 M
(about 1.5 ms). A launch's ~7 ms is dyld binding (~3.8 ms; 20 K fixups against 17 K) and swift-argument-parser
building the command tree (~2 ms, `ArgumentSet.init`): 1.3's subcommands (expand, extract, list, cat, test, info,
decrypt) and a 22% larger `__text` (5.74 → 7.02 MB). Not changed: hand-parsing is against the rules, and the
libraries' binding stays through the umbrella.

**Late opens** (`~/Scratch/parallel-expand.noindex/run-late.sh`: the app launched expanding the `.aea`, another archive
opened in it 2 s later as the Finder does):

| Run | The `.aea`'s own time | The late one |
|---|---|---|
| Alone | 8.55, 9.12 s | — |
| A 611-entry ZIP opened 2 s in | 8.85, 8.32 s | 0.12 s, started at once |
| Xcode's `.xip` opened 2 s in | 8.47 s | 16.70 s from its open: waited for the first's writing, then ~10.2 s (alone-speed) |

Inspecting both Xcode archives opened together: the first read 1.61 s (alone 1.6–1.9 s), the second 3.49 s from its
open (read in turn). Three archives inspected one after another (2 s apart) made one window of three tabs.

## 2026-12-19, late: many archives at once (1.3)

Archives opened together (one Finder open; `~/Scratch/parallel-expand.noindex/run-app.sh`, wall from launch to each
archive's log line; M3 Ultra 24P+8E, 256 GB, one volume):

| Set | Before (each takes the machine) | 1.3 (`ExpansionAdmission`) | In turn |
|---|---|---|---|
| 4 Xcode archives (2 `.aea`, 2 `.xip`, 167 K entries each) | 64.3 s | 40.1 s, ready at 12.0 / 23.3 / 30.4 / 40.1 s | 38.9 s (sum alone) |
| 2 Xcode archives | 17.8 s | not re-measured (slots alone: 18.8 s) | 18.9 s |
| 8 × 400 MB single-file `.xz` | 2.47 s | 2.74 s | ~17 s (2.17 s each) |

Many-file archives on one volume run in turn (each starts as the last reaches its passes): together they took as long
(2) or 1.65× (4), because file creation inside APFS is the limit and nothing the process sees (lanes, CPU) says so.
Archives of few large files run together. Design: `DESIGN.md`, "Archives together".

**Before the design** (Xcode archives, 167 K entries, 10 GB written, 3.8 GB stored; `unwrap extract` unless "the
app"):

| Run | Wall |
|---|---|
| One `.aea` alone | 8.9–9.1 s (79.6 s user, 35 s sys: ~12.5 cores busy) |
| 2 / 4 / 6 processes at once, defaults | 18.6 / 62.3 / 134.9 s |
| 4 processes at once, budget split (6 writers, 8 decoders, 1–2 lanes each; post passes still 6 each) | 41.5 / 39.6 s |
| 2 `.aea`, one after the other / 2 processes at once, half budget each | 17.2 / 17.3 s, same CPU (227 s) |
| 2 `.aea` at once, one on the SSD, one on an APFS RAM disk (alone 8.9 / 7.7 s) | 12.1 s (~25 cores busy) |
| The app, archives opened together: 1 / 2 / 4 | 8.7 / 17.8 / 64.3 s (the last archive's own time) |
| The app, a 400 MB single-stream `.xz`: 1 alone / 8 together | 2.17 / 2.47 s (7× the throughput) |

Past APFS's peak of about 6 creators, contention collapses throughput; splitting lanes alone didn't fix it (41.5 s)
because post passes and inline jobs weren't bounded. Across containers runs overlap up to the CPU.

**Admission, each iteration** (4 Xcode archives, two `.aea` and two `.xip`, one volume; 8 × 400 MB `.xz`):

| Admission | 4 Xcode | 8 `.xz` |
|---|---|---|
| None (each expansion takes the machine) | 64.3 s | 2.47 s |
| `VolumeSlots` only, no admission | 44.7 s | — |
| Saturation (the lanes' backlog) from the first write | all 4 admitted (no backlog while decoders ramp) | — |
| Settle scaled by entries, single-tick fraction | a third let in by noise | one per 200 ms |
| Windowed fraction, doubling for every kind | 41.2 s (two at once at the tail) | — |
| Heavy archives 1 per step | 39.7 s (pairs) | — |
| **Shipped: many entries in turn, few entries doubling** | **40.1 s** (ready at 12.0 / 23.3 / 30.4 / 40.1 s) | **2.74 s** |
| In turn, each alone (sum) | 38.9 s (8.98 + 9.95 + 9.54 + 10.41) | ~17 s |

`VolumeSlots` cost a lone extraction +2.5% instructions and one `fstatfs` on Disk's 32 KB one-file row (2.28 → 2.33
M); the 2,000- and 20,000-file rows were unchanged or better (`Disk/RESULTS.md`).

## 2026-12-19, night: continuous zoom

Apple M3 Ultra, the Release build on `Xcode_27.3_Release_Candidate.aea`, launched with `-FrameProbe YES -MapZoomProbe
YES` (once the archive is read, 90 zoom steps of 6% into the view's centre 8 ms apart, to about 190×, settled, then 90
back out), os_signposts recorded with xctrace (design: `DESIGN.md`, "Data colors", "Zoom"). Targets were Layout p95
≤ 5 ms and Draw ≤ 1.5 ms: Layout meets it, Draw (p50 3.14 ms) doesn't, though every draw fits a 120 Hz frame.

| Signpost | Count | p50 | p95 | Max |
|---|---|---|---|---|
| Layout (a snapshot for the transform) | 62 | 0.42 ms | 3.23 ms | 3.86 ms |
| Draw (the base canvas) | 199 | 3.14 ms | 4.94 ms | 5.99 ms |
| Apply | 62 | 0.01 ms | 0.03 ms | 0.05 ms |
| ZoomProbe (each direction, 90 steps) | 2 | 911 ms | | |

A layout runs about one step in three (a new snapshot only when the scale leaves [0.8, 1.25] of the last one's or the
view leaves its overscan), off the main actor; every draw is under the 8.3 ms of a 120 Hz frame. The first runs of the
probe crashed: opening a run of small items whose own first members merge into a run again found the outer run's
cached layout (keyed by parent and first member) and opened it without end, a stack overflow in `Walk.place`. Runs are
now keyed by both ends and open with their largest member alone, so each inner run is smaller;
`UnwrapArchiveTests`' "a small item inside runs within runs has its own place" hangs with the old key.

## 2026-12-19, evening: the map's cells and HDR

Same machine, build, archive, and recording as below (screen locked, 60 Hz; the os_signpost instrument for 7 s), after
the map's cells became rounded, bordered, and translucent (three paths per palette entry instead of one) and the
brighter palette (DESIGN.md, "Data colors"). One run each:

| Map signpost | Flat fills (below, three runs) | Cells, SDR | Cells, HDR |
|---|---|---|---|
| Draw (main) p50 | 0.85–1.09 ms | 0.91 ms | 0.93 ms |
| Draw max | 1.23–1.34 ms | 1.36 ms | 1.56 ms |
| Layout (off main, builds the paths) p50 | 1.9–2.7 ms | 2.25 ms | 2.22 ms |
| Transition frame p50 | 0.14 ms | 0.20 ms | 0.19 ms |

The Draw interval measures what the canvas records on the main thread; rasterizing happens later in the render
server and isn't in it. HDR can't be seen on a locked screen: whether it reaches the display needs a look on an
awake XDR display.

## 2026-12-19, later: the inspector

M3 Ultra (24P+8E), macOS 27.3, `mise run build --release`, Xcode 27.3 RC's `.aea` (167,552 entries) opened in the
inspector (`-OpenAction inspect -FrameProbe YES`), recorded with xctrace's os_signpost instrument for 7 s from launch
(`record.sh` in the session's scratch: launch, attach, open after 2.5 s). **The screen was locked for every run**, so
AppKit ran its update cycles at 60 Hz (a 16.2 ms budget), not 120: these runs show the map's own costs, and 120 Hz
remains to be confirmed on an awake, unlocked display (`Tools/frames --trace … --process Unwrap --warmup 0.3 --list`,
whose `target_ms` should then read about 8.1).

- **Reading**: 1.89–1.92 s from open to the last entry (the app's log line), the map laid out about 14 times on the
  way and 6 transitions while streaming.
- **Frames** (`Tools/frames`, after the first 0.3 s), the last three runs: 389–397 frames, p99 19.6–19.9 ms, max
  24.6–28.0 ms; one or two frames over 1.5× per run: the window's first appearance (about 385 ms in, every run) and,
  in one of three, the frame where reading ends (1,936 ms, 25.4 ms).
- **The map's own work** (its signposts, category `inspection`, Begin/End pairs; the three runs of the final build):
  Layout (off the main actor, 14 per read) p50 1.9–2.7 ms, max 3.5–6.9 ms; Draw (main) p50 0.85–1.09 ms, max
  1.23–1.34 ms; Apply (main) 0.02 ms, max 0.03; a transition frame 0.14 ms, max 0.21; ingesting the feed's batches
  (off the main actor) up to 20.6–26.6 ms for a burst. Time Profiler (before the review's changes): the main thread
  busy about 390 ms of 6 s, about 1 ms per frame.
- **What the window's first frame spends** (Time Profiler with the signposts, the 143 ms gap at the open): 91 of 127
  main-thread samples in making the inspector window (the app delegate's observation creating the `NSWindow` and its
  SwiftUI hierarchy, type metadata, generic instantiation); the later 25–28 ms gaps held about 17 samples each, mostly
  SwiftUI layout and text.

What changed to get here: the pump and layouts moved from the cooperative pool (where the walk's decoding left a 33 ms
timer running every 300 ms) to a queue of the document's own; the base canvas stays in the hierarchy under
transitions (a swap cost a 6.9 ms first draw); after the adversarial review, the main actor takes only a small lock of
its own (it had waited behind layouts on resize and zoom), and the reader's calls are `@concurrent` (they ran on the
main actor from the feature's task). `LESSONS.md`, 2026-12-19, "The inspector".

## 2026-12-19: inspection and the selection followups, no app regression

M3 Ultra (24P+8E), macOS 27.3, load 2–5. New: `mise run build --release` of the tree with `unwrap`'s inspection
subcommands, the selection followups, and NativeAEA's mapped segments (later with `willNeed` per segment). The CLI's full
comparison against 1.2.1 and the other tools is in `COMPARISONS.md`, 2026-12-19. Nothing is slower outside noise. The
`.aea` is 5% faster and peaks 207 MiB lower; that took one fix found by the comparison (mapped segments faulted page
by page: `NativeAEA/RESULTS.md`, "Later the same day").

`mise run bench`, one round, every default archive through the app (app seconds from its log line): the SDK-shaped
set 0.156–0.260 s (aar 0.168, ditto zip 0.177, 7z 0.252, tar.lzma 0.260), archive-coverage 0.054–0.073 s, big.7z
0.875 s, sg2 1.207 s, VTK 0.984 s, each within the run-to-run spread of the 2026-12-18 rows. Per-row output:
`~/Scratch/jobs.noindex/unwrap-final.log`.

One file out of Xcode's `.aea` (`unwrap extract … -- …/SDKSettings.json`): 8,315 heap allocations in the whole
process, none per entry walked (`NativeArchives/RESULTS.md`, 2026-12-19).

## 2026-12-18: the `.xip` fixed, howfar cleared, and what the margins are made of

M3 Ultra (24P+8E), macOS 27.3. New: `mise run build --release` with Disk's passes spread and given their own width
(Disk/RESULTS.md, 2026-12-18). Full `Scripts/compare-cli` runs: `COMPARISONS.md`.

**The `.xip`: from 22% slower than 1.2.1 to 2% faster.** 10.96 ± 0.40 s for 1.2.1, 10.72 ± 0.50 s new, 3 runs, same
instructions; 4.5× `xip --expand` (48.79 s), up from 3.5× yesterday. `-v`, alternating with 1.2.1, three rounds: hard
links 3,164–3,180 → 2,826–3,066 ms, totals 10.68–11.36 → 10.42–10.58 s. The `.aea` 8.75 → 8.61 s. Every other row
is within ±3% of 1.2.1 in time, or within its σ, except howfar.

**howfar: no regression.** Flagged a third time (1.47 → 1.69 s, +15%), so it was bisected with SwiftPM release
builds of 580cadf (the release commit), f8f8e01, 3169fe2 and today's tree, interleaved with the 1.2.1 helper
(`compare-runs`, 6 rounds): fastest 1.24, 1.24, 1.38, 1.36, 1.18 s; instructions 49.8, 48.5, 49.1, 48.5, 47.6 G. No
step. Then the Xcode-built helper against the SwiftPM build of the same tree and 1.2.1 (8 rounds): 1.11, 1.13, 1.21 s
and 46.4, 47.1, 48.0 G, the new build fastest. An earlier 10 rounds had it 4.7% behind on CPU time. Over 31
interleaved rounds the sign changes from batch to batch: howfar's 29,092 files make it sensitive to the kernel's
other work (`fseventsd` here). The trees match item for item (mode, times, flags, size, owner; neither has extended
attributes).

**Against the other tools**: `COMPARISONS.md`, 2026-12-18.

**What the narrow margins are made of** (`Tools/profile`, the SwiftPM build):
- **VTK (RAR5, one 1.78 GB file, solid)**: one thread decoding, 853 ms busy, with `pwrite` overlapped on the file
  system lanes. `RAR5Decoder.decodeFast` 59% of it, the bit refill 9%, unaligned loads and stores 13%; the only calls
  out of the loop are filters, far copies, and errors. A single solid stream can't be split: a faster RAR5 decoder is
  the only lever (BytesCompression/RESULTS.md has its history).
- **big.7z (LZMA2, one 4.8 GB file)**: 95% of samples in the LZMA range decoder on 25 threads, `pwrite` 5%. The
  wall time is flat from 12 to 32 decoders (`--decode-threads`: 700–740 ms, 8.3–8.5 s user), so decoding stops being
  the limit at about 12; `7zz t` decodes it in 0.56 s, so writing costs about 0.15 s.
- **`unwrap -t big.7z` took 7.48 s on one thread, against 0.56 s for `7zz t` (13×); fixed, now 0.36–0.62 s.**
  Verification decoded folders in parallel but each folder on one worker, and big.7z is one folder of many LZMA2
  blocks, which extraction splits into segments. Verification now splits it the same way and combines each entry's
  CRC from the pieces (Native7z/RESULTS.md, 2026-12-18). No other verify row was far off: `sdk.7z` (one block) 0.22 s,
  as `7zz t`.
- **The small rows' floor**: `unwrap --help` 5.2 ms, a one-file zip 5.6 ms (`unar` 5.6 ms, `unzip` 1.6 ms), against
  1.9 ms for a Swift "hello" and 2.4 ms with Foundation: 40% of the 12–16 ms StuffIt rows. By stage (a scratch
  executable linking the same modules, returning at chosen points; medians of `time -l`'s instructions):

  | Up to | Instructions | Of which |
  |---|---:|---|
  | A Swift "hello" with Foundation (async) | 24.9 M | the process, dyld, the runtime, Foundation |
  | The top of `unwrap`'s `main` | 45.9 M | +21 M: dyld binding 1,365 imports (927 libswiftCore's, 137 libSystem's) |
  | Arguments parsed | 55.1 M | +9.1 M: swift-argument-parser (conformance lookups, Unicode properties, allocations) |
  | A one-file zip listed | 56.9 M | +1.8 M: the work |

  Page faults differ by 17, so it's CPU work. Imports cost 39 K instructions each from libSystem (dyld searches its
  re-exported sub-libraries in turn) and about 10 K from libswiftCore, measured with C programs importing the same
  symbols. Lazy binding is worse (+3 M: most imports are data). Binding libSystem's sub-libraries directly saves 3.8 M
  a launch (−7%), at the risk of a launch failure on a macOS that moves a symbol between them: declined, the
  compatible binding stays (LESSONS.md, 2026-12-18). The rest is the size of the binary and the argument parser.

## 2026-12-13: 1.2.0 against 1.1.2

M3 Ultra (24P+8E), macOS 27.2.1 (26B131), load average 3–12 throughout (`mediaanalysisd`, `fseventsd`, Spotlight's
updaters busy; the load at each section's start is in the raw files): wall times good to ~5–10% on the small rows, use
instructions and CPU time there. Old: the notarized 1.1.2 (5) (`Unwrap.app` and `unwrap-cli-1.1.2.zip`, whose `unwrap`
is byte-identical to the app's helper). New: `mise run build --release` of today's tree (its Info.plist still says
1.1.2 (5): the version is bumped by `mise run archive`). Drivers and raw output in `~/Scratch/unwrap-1.2.noindex/`:
`compare.sh` (`cli-results.txt`, `cli-results-2.txt`), `app-bench.sh` and `app-recheck.sh` (`app-*.tsv`,
`recheck-*.tsv`, `app-load.txt`, `app-summary.pl` → `app-summary.tsv`), `au.sh` (`au.tsv`), `same-tool.sh`
(`same-tool/`).

**One tool.** The Xcode target `UnwrapTool` compiles only its synchronized folder `UnwrapTool/` (`project.xcproj`'s
`files[]`: `UnwrapTool` → target membership `UnwrapTool`; the folder holds `UnwrapMain.swift` and the entitlements) and
links only NativeArchives' `UnwrapCommand` product; NativeArchives' `unwrap` target has `UnwrapMain.swift` and depends
only on `UnwrapCommand`. The two mains are the same five lines (comments differ). The built binaries (the app's helper
and `swift build -c release --product unwrap`) gave identical `--help`, `-h`, usage errors and exit statuses, and for 8
archives (a zip, a 7z, a RAR 2.9 (LIAM2Suite), `aes.7z` and `bsdtar-aes256.zip` with and without `--password`, an
`.lz`, an encrypted classic StuffIt, a missing file) × list, test, extract with `-d`, and expand beside: identical
stdout, stderr, exit status, and trees (every path's type, size, mode, SHA-256): `same-tool.sh`, 0 differences. There
is no `--version` option in either (or in 1.1.2): exit 64, "Missing expected argument". `mise run notarize` zips the
notarized app's own `Contents/Helpers/unwrap` (`cli_package`), and `publish` checks the zip holds exactly that binary
(`cmp`): no separate build.

**`unwrap`, 1.1.2 against new** (`Tools/compare-runs`, interleaved, each command on a clone in a new `mktemp -d`
folder, `exec`ed: the instruction and memory columns are the tool's). Fastest of 5 (Xcode 2); the rows marked again
were re-run with 10 rounds after the first run flagged them:

| Archive | 1.1.2 s | new s | 1.1.2 instructions | new | Peak memory 1.1.2 → new |
|---|---:|---:|---:|---:|---|
| SDK zip (`ditto`) | 0.18 | 0.20; again 0.18 / 0.18 | 6.36 G; again 6.11 G | 6.57 G; 6.21 G | 54.3 → 54.3 MiB |
| SDK zip (`zip -ry`) | 0.20 | 0.18 | 6.34 G | 6.32 G | 53.7 → 54.3 MiB |
| SDK 7z | 0.27 | 0.28 | 8.10 G | 8.22 G | 88.4 → 91.9 MiB |
| SDK aar | 0.17 | 0.20; again 0.16 / 0.17 | 6.22 G; again 6.05 G | 6.40 G; 6.23 G | 137.9 → 138.6 MiB |
| SDK cpgz | 0.16 | 0.17; again 0.16 / 0.17 | 6.25 G; again 5.93 G | 6.45 G; 6.07 G | 74.3 → 74.1 MiB |
| SDK tar | 0.17 | 0.16 | 5.79 G | 5.83 G | 74.0 → 73.1 MiB |
| SDK tar.gz | 0.20 | 0.18 | 6.58 G | 6.26 G | 75.7 → 76.6 MiB |
| SDK tar.bz2 | 0.20 | 0.18 | 9.73 G | 9.75 G | 292.5 → 292.8 MiB |
| SDK tar.xz | 0.22 | 0.23 | 8.30 G | 8.31 G | 179.5 → 178.7 MiB |
| SDK tar.lzma | 0.26 | 0.26 | 8.28 G | 8.40 G | 55.5 → 53.7 MiB |
| SDK tar.zst | 0.18 | 0.17 | 6.43 G | 6.38 G | 84.1 → 83.6 MiB |
| SDK tar.lz4 | 0.18 | 0.17 | 6.29 G | 6.09 G | 92.2 → 91.4 MiB |
| SDK tar.lzfse | 0.18 | 0.17 | 6.68 G | 6.35 G | 76.9 → 76.3 MiB |
| SDK tar.Z | 0.23 | 0.22 | 7.67 G | 7.63 G | 61.5 → 61.3 MiB |
| big.7z | 1.38 | 1.30 | 112 G | 112 G | 804.4 → 804.5 MiB |
| VTK RAR5 solid | 1.02 | 1.01 | 9.85 G | 10.2 G (+3.6%) | 68.4 → 68.5 MiB |
| sg2 RAR5, 7 volumes | 1.21; again 1.20 | 1.25; again 1.26 (+5%) | 44.8 G; again 44.9 G | 47.2 G; 47.2 G (+5.1%) | 81.6 → 83.0 MiB |
| Xcode 27.3 RC `.xip` | 11.34 | 11.56 | 1,380 G | 1,380 G | 1,355 → 1,358 MiB |
| Xcode 27.3 RC `.aea` | 8.59 | 8.60 | 1,010 G | 1,010 G | 1,456 → 1,462 MiB |

The SDK rows' times are at `compare-runs`' 10 ms resolution: the flagged ones (zip, aar, cpgz) came out 0–0.01 s apart
with 10 rounds, instructions +1.6–3%. **sg2** is the only row past 5% twice: +5.1% instructions and +0.05 s wall, for
5% less CPU time (5.20 → 4.94 s) and 5% fewer cycles (18.3 → 17.4 G). Verifying alone (`unwrap -t`, 5 rounds,
`sg2-split.txt`): 35.9 → 38.2 G instructions (+6.4%), 13.1 → 12.1 G cycles (−7.6%), 0.16 s both. That's the RAR5
decoder's lookahead order (BytesCompression/RESULTS.md, "The next symbol looked up before the refill (variant D)": sg2
36.0 → 38.4 G instructions, −7.5% cycles), a trade made on purpose; the extraction's remaining +0.05 s wall wasn't
broken down (decoding is faster; Disk's writer and planner changed too) and is within this load's noise for a 1.2 s row.
The app's sg2 row shows no change (1.190 → 1.191 s).

**The app, 1.1.2 against new** (`mise run bench`, one round per pass, passes old new new old old new, load 3–9; each
app given only what it reads: 1.1.2 the default list without `.br`/`.lz`, new the whole list plus RAR 4, StuffIt and
the XAR; both Xcode's RC `.xip` and `.aea`). All 342 rows expanded. Fastest of three, app's logged seconds
(`app-summary.tsv` has every row):

| Archive | 1.1.2 | new | Change |
|---|---:|---:|---:|
| SDK zip (`ditto` / `zip -ry`) | 0.168 / 0.165 | 0.172 / 0.171 | +2–4% |
| SDK 7z | 0.253 | 0.259 | +2% |
| SDK aar | 0.154 | 0.167; recheck 0.158 / 0.158 | +8%; 0 |
| SDK cpgz | 0.151 | 0.154; recheck 0.162 / 0.169 | +2%; +4% |
| SDK tar | 0.160 | 0.168; recheck 0.162 / 0.166 | +5%; +2% |
| SDK tar.gz | 0.153 | 0.170; recheck 0.159 / 0.161 | +11%; +1% |
| SDK tar.bz2 | 0.171 | 0.191; recheck 0.166 / 0.163 | +12%; −2% |
| SDK tar.xz / tar.lzma / tar.zst | 0.215 / 0.256 / 0.174 | 0.213 / 0.253 / 0.178 | −1% / −1% / +2% |
| SDK tar.lz4 | 0.167 | 0.179; recheck 0.168 / 0.158 | +7%; −6% |
| SDK tar.lzfse / tar.Z | 0.149 / 0.220 | 0.151 / 0.204 | +1% / −7% |
| archive-coverage `tree-lz4-64k.aar` | 0.064 | 0.068; recheck 0.070 / 0.061 | +6%; −13% |
| big.7z | 0.783 | 0.773 | −1% |
| ppmd.7z | 0.281 | 0.231 | −18% |
| VTK RAR5 / sg2 RAR5 | 1.042 / 1.190 | 1.003 / 1.191 | −4% / 0 |
| Xcode RC `.xip` / `.aea` | 9.761 / 8.097 | 9.844 / 8.112 | +1% / 0 |

The first passes flagged seven SDK-sized rows (+6–12%, 10–20 ms); `app-recheck.sh` ran those nine archives again,
alternating (stopped after two passes each when the time box ran out): every one came back within ±4%, or faster.
Rows under 10 ms move by a millisecond either way. No app regression.

New in 1.2, the app's fastest of three: SDK tar.br 0.168, tar.lz 0.259 (16 MiB members 0.205), XAR 0.178; RAR 4
howfar 1.189 (29,210 items, 945 MB), MITgcm 0.153, S3 (PPMd) 0.188, code4bench 2.949 (6.86 GB); StuffIt
BirdFluWAVE.sitx 0.313, iGlasses.sitx 0.087, OrgPlus1.0.sit 0.011, YellowView_2.1.2.sit 0.013.

**The README's tables, new `unwrap` against each format's usual tool** (same runs; RAR 1.5–4.x 3 rounds; the new
formats' rows are new):

| Archive | Written | `unwrap` s | Others s |
|---|---:|---:|---|
| SDK zip (`zip -ry`, 19.4 MB) | 91 MB | 0.18 | `ditto -x -k` 1.20, `unzip` 1.07 |
| … 7z | | 0.28 | `7zz x -snld20` 0.72 |
| … aar | | 0.20 | `aa extract` 1.15 (14.5 s CPU) |
| … tar.gz / tar.bz2 / tar.xz | | 0.18 / 0.18 / 0.23 | `bsdtar -xf` 1.55 / 2.45 / 1.84 |
| … tar.zst | | 0.17 | `zstd -dc \| bsdtar -xf -` 1.56 |
| … tar.br (9.8 MB) | | 0.17 | `brotli -dc \| bsdtar -xf -` 1.56 |
| … tar.lz (8.9 MB, one member) | | 0.27 | `xz --format=lzip -dc \| bsdtar -xf -` 1.54 (no `lzip` installed) |
| … tar.lz (9.1 MB, 16 MiB members) | | 0.21 | the same, 1.53 |
| … XAR (17.9 MB, `xar -cf`, gzip) | | 0.22 | `xar -xf` 1.30 |
| big.7z (54 MB) | 4.8 GB | 1.30 | `7zz` 1.61 |
| VTK RAR5 solid (189 MB) | 1.78 GB | 1.01 | `unrar x` 1.19, `unar` 3.67 |
| sg2 RAR5, 7 volumes (640 MB) | 2.66 GB | 1.25 | `unrar x` 7.54, `unar` 11.73 |
| howfar, RAR 2.9 (266 MB, 29,210 items) | 945 MB | 1.21 | `unrar x` 5.88, `7zz x` 5.20, `unar` 8.63 |
| MITgcm, RAR 2.9 (99 MB, 3,720 items) | 298 MB | 0.14 | `unrar x` 1.40, `7zz x` 1.15, `unar` 2.05 |
| S3, RAR 2.9 PPMd (101 MB, 3,922 items) | 156 MB | 0.19 | `unrar x` 2.20, `7zz x` 1.78, `unar` 2.54 |
| code4bench, RAR 2.9 (636 MB, 13 items) | 6.86 GB | 3.01 | `unrar x` 7.79, `7zz x` 7.59, `unar` 12.25 |
| BirdFluWAVE.sitx (6.8 MB, 20 items) | 10.8 MB | 0.32 | `unar` 1.00 |
| iGlasses.sitx (861 KB, 56 items) | 2.6 MB | 0.09 | `unar` 0.13 |
| OrgPlus1.0.sit, classic (491 KB, 19 items) | 1.5 MB | 0.01 | `unar` 0.02 |
| YellowView_2.1.2.sit, StuffIt 5 (543 KB, 12 items) | 1.3 MB | 0.02 | `unar` 0.06 |
| Xcode 27.3 RC `.xip` | 9.57 GB | 11.56 | `xip --expand` 50.31 |
| Xcode 27.3 RC `.aea` | 10.43 GB | 8.60 | |

`7zz x` for the RAR 1.5–4.x rows is `TestData/rar-references/7zz` (the same 7-Zip 26.06 with its RAR codecs); Homebrew's
`7zz` refuses them ("Unsupported Method", exit 2). The plain XAR was made for this from the SDK tree (`xar -cf`, xar's
default gzip; `~/Scratch/unwrap-1.2.noindex/data/sdk.xar`): TestData has no XAR set. Versions: 7-Zip 26.06, UnRAR 7.30
beta 2, unar 1.10.7, bsdtar 3.5.3 (libarchive 3.7.4, liblzma 5.4.3), xz 5.8.5, zstd 1.6.0, brotli 1.2.1, xar 1.8dev,
and macOS 27.2.1's `ditto`, `unzip`, `aa`, `xip`; no `lzip`.

**Archive Utility on the RC archives** against the 1.2 app (`au.sh`: `open -W` around each, own clone, interleaved,
order alternating by round, the app's settings pinned to their defaults; load average 7 at the start, 15 at the end).
All 12 runs expanded. Raw rows: `~/Scratch/unwrap-1.2.noindex/archive-utility.tsv`. Archive Utility reveals its result
in Finder, which wrote a `.DS_Store` into each run's folder after `au.sh` removed the tree; `au.sh`'s `rm -r` then
failed on the folder, which held only that `.DS_Store`.

| Archive | Archive Utility s | Unwrap `open -W` s | Unwrap's log s | Ratio (wall) |
|---|---:|---:|---:|---:|
| `.xip` | 53.76–53.98 | 11.49–11.63 | 9.84 | 4.7× |
| `.aea` | 72.16–73.05 | 9.42–9.82 | 8.11 | 7.7× |

The log times are from the app passes above, where 1.1.2 logged 9.76 s and 8.10 s. Wall times are lower than on
2026-12-11 (the README's 12.9 s and 12.0 s) for both versions: the CLI rows above show 1.1.2 and 1.2 equal (`.aea`
8.59 against 8.60 s), so the change is the machine's state, not the code.

**sg2 again** (2026-12-13, load 6.5–10, 12 rounds, `Tools/compare-runs` interleaved): 1.1.2 1.23 s fastest, 5.20 s
CPU, 44.9 G instructions, 18.3 G cycles; 1.2 1.25 s, 4.93 s, 47.2 G, 17.3 G. Within 2% on wall time; fewer cycles.
Not a regression.

## 2026-12-11, final: the tool against the app, priority, and the Xcode 27.3 RC

M3 Ultra (24P+8E), macOS 27.2.1, load average 7–15 (Spotlight's `corespotlightd` busy throughout): times good to
~5%. The current release build (1.1.1's code plus the fixes below). Raw output:
`~/Scratch/unwrap-readme.noindex/final.txt`, `final-sdk-big.txt`.

**Why `unwrap` was slower than the app on the RC `.aea`** (11.2–11.7 s against 9.4–10.0 s), in three parts:

1. **Priority.** BytesAsync's `withPriority(.userInitiated)` ran the work in a task group's child with
   `addTask(priority:)`, and a child task runs at its parent's priority: the tool's main task is `.medium`, so its
   decoders and writers ran at default QoS (`sample` named their queues). The app's caller was already
   user-initiated. The scheduling priority barely differs: an app's user-initiated threads sit at 37, but a tool started
   from an iTerm2 shell has 31 for every class above utility, and 20 as a launchd job (`ps -M`, 2026-12-12; LESSONS.md,
   "A child task can't be raised"). `withPriority` now escalates the calling task (SE-0462), and the tools start their
   work in `Task(priority: .userInitiated)`. Worth ~0.3 s on the `.aea` (10.9–11.0 s).
2. **The comparison.** The app read the saved Settings: "don't add the quarantine" was on, which skips the
   quarantine on 167,552 items; the tool copies it by default. With every setting at its default (`mise run bench` now
   pins them for each launch: `-RevealsExpandedItems NO -IgnoresQuarantine NO -DiskCompression archived`), the app
   takes 1.2–1.5 s longer: 10.33–10.81 s.
3. **What's left**: with both at their defaults the tool takes ~0.7 s longer on both archives, for the same CPU time
   (`ps` user and total: tool 1:48 / 2:25, app 1:50 / 2:24 on the `.xip`). Not the launch context (the tool wrapped
   as an app and launched by `open -W`: 10.5–11.2 s against 10.9–11.4 s from the shell), not its exit (15 ms after
   the last line), not opening (`--info` returns at once). Unexplained; left.

| Archive | App s | `unwrap` s | Other |
|---|---:|---:|---|
| `Xcode_27.3_Release_Candidate.xip` (167,526 items, 9.57 GB) | 11.31 (max 11.56) | 12.05 (max 12.74) | `xip --expand` 51.03 (`unwrap` 12.29 in that run) |
| `Xcode_27.3_Release_Candidate.aea` (167,552 items, 10.43 GB) | 10.33 (max 10.81) | 11.01 (max 11.30) | |

App: `mise run bench --rounds 3 --cli`, minimum of three, the app's own logged time; `unwrap`: the whole process.

**Archive Utility on the RC archives** (macOS 27.2.1's; load average 3.5 at the start, 16 at the end), interleaved
with the app, order alternating by round, each run on its own clone with `open -W` around it (launch to quit), the
app with every setting pinned to its default; both copied the archives' quarantine. Driver and raw rows:
`~/Scratch/unwrap-readme.noindex/au.sh`, `archive-utility.tsv`. All 12 runs expanded.

| Archive | Archive Utility s | Unwrap `open -W` s | Unwrap's log s | Ratio (wall) |
|---|---:|---:|---:|---:|
| `.xip` | 55.56–56.44 | 12.89–13.02 | 11.43–11.55 | 4.3× |
| `.aea` | 74.18–74.38 | 11.95–12.34 | 10.59–11.04 | 6.2× |

November's Archive Utility on the beta archives (macOS 27.2): 59 s and 103 s; the `.aea` is ~28% faster on 27.2.1.
Three of the runs' folders gained a `.DS_Store` while the run was ongoing (Finder looked into them; which app's run
wasn't recorded).

**The command-line tables again, in the app's mode** (`unwrap ARCHIVE`: beside the archive, through a staging folder;
the earlier tables used `-d .`, which extracts in place without staging). `compare.sh` now clones the archive into a
new folder and `exec`s the tool, so `compare-runs`' instruction and memory columns are the tool's. Fastest of 5 (SDK)
or 3 (large):

| Archive | `unwrap` s | Others s |
|---|---:|---|
| SDK zip | 0.20 | `ditto -x -k` 1.55, `unzip` 1.11 |
| … 7z | 0.28 | `7zz x -snld20` 0.77 |
| … aar | 0.22 | `aa extract` 1.37 (17.3 s CPU) |
| … tar.gz / tar.bz2 / tar.xz | 0.24 / 0.21 / 0.26 | `bsdtar -xf` 1.69 / 2.63 / 1.97 |
| … tar.zst | 0.24 | `zstd -dc \| bsdtar -xf -` 1.67 |
| big.7z (4.8 GB out) | 0.94 (max 1.40) | `7zz` 1.03 |
| VTK RAR5 solid | 1.06 | `unrar x` 1.23, `unar` 3.91 |
| sg2 RAR5, 7 volumes | 1.22 | `unrar x` 7.64, `unar` 12.18 |

Against the `-d .` tables: the SDK rows take 0–0.08 s longer (tar.gz the most, 0.16 → 0.24; not broken down).
big.7z came out faster for both tools (`unwrap` 1.40 → 0.94, `7zz` 2.09 → 1.03; the earlier run reused one archive
file, this one clones it per round; not investigated). sg2's 0.39 s best didn't recur: 1.22–1.52 s over five rounds,
as `mise run bench --cli` measured before (1.19–1.25).

**The concurrency review** (an independent agent; each finding confirmed by its probe, rerun):
- The unstructured-task `withPriority` (the first fix) dropped the caller's task executor preference (a test under
  `.ownThreads` would leave its threads): fixed by escalating the calling task, which keeps it, cancellation, and
  task-locals. New tests (`raisesPriority`, `neverLowersPriority`, `priorityKeepsExecutorPreference`, …): the task
  group form fails the first, the unstructured task the last.
- `withPriority(.utility)` under a higher caller never lowered it (the old test's QoS check passed only because
  `qos_class_self()` reports the class asked for): documented as "at least", tested as such.
- Disk's removal queue (serial, `.utility`) ran a removal a user waits on (a full volume's failure, Ctrl-C, quit) at
  thread priority 20, behind any launch sweep: `Removal.wait()` now queues an `.enforceQoS` block at the waiter's QoS,
  which raises the queue (20 → 31).
- Stale comments ("child task") in the tools and the app; `LESSONS.md`'s advice to use a child task. Fixed.
- Checked and fine: Disk's lanes (global queues at the writers' QoS), `JobQueue`/`WaiterQueue`, the worker loops and
  codecs' groups (children inherit), no `Task.detached` on the expansion path (the launch sweep's `.utility` one is
  right).

## 2026-12-11, last: the 1.1.1 app on every archive, and launching without taking focus

**The app's times for the README** (its "The app, format by format" and Xcode tables): `mise run bench --app
1.1.1 --xcode --rounds 3` on the notarized 1.1.1 (4) extracted from its zip; load average 3–10 (Spotlight and other
system daemons busy). Raw rows: `~/Scratch/unwrap-readme.noindex/app-1.1.1.tsv`. Minimum app seconds of three:
Xcode_27.3_beta.xip 10.09 (max 10.28; November's first build 10.09–10.3), Xcode_27.3_beta_2.aea 7.96 (max 8.42;
November 8.99–10.0), the SDK tree in 14 formats 0.156 (tar.gz) – 0.265 (tar.lzma), big.7z 0.815, the VTK RAR 1.081,
sg2 1.403, bench-4000-solid-on.7z 0.102, ppmd.7z 0.283, every small archive 0.002–0.072. Every one expanded.

**sg2 is 6,714 files and 2.66 GB written**, not "1,103 files, 437 MB" as the README first said (`unwrap -l`, and a
tree counted with `find`/`stat`). The tool's fastest round (0.39–0.41 s) is real but rare: in `mise run bench --cli`,
which deletes each tree between rounds, the app and the tool both take 1.19–1.25 s. The gap is the page cache and
APFS's work freeing the last tree, not the app.

**Focus**: launched to open archives (Finder, `open`, the bench), 1.1.1 became the active app for its whole run (23
of 70 samples at 50 ms, `lsappinfo front`), taking the keyboard from what the person was typing in. Now the app is
`LSBackgroundOnly` in Info.plist and makes itself `.regular` in `applicationDidFinishLaunching`, without activating:
0 samples frontmost, from Finder-like launches (NSWorkspace, yielding) and `open` alike; the progress window
`orderFrontRegardless()` so it shows above the active app's windows. The open panel (a launch without archives), a
password prompt, and failure alerts come forward with `NSRunningApplication.current.activate(from: frontmost)`:
`NSApp.activate()` and `activate(ignoringOtherApps:)` were refused. Details in `LESSONS.md` (2026-12-11, "An app
that doesn't take focus").

## 2026-12-11, latest: `unwrap` 1.1.1 against each format's usual tool (the public README's tables)

M3 Ultra (24P+8E), macOS 27.2.1, load average 4–8. `Tools/compare-runs`, interleaved, fastest of 5 rounds (SDK) or 3
(large) or 2 (xip), each command extracting into a new `mktemp -d` folder (an `rm -rf` of the last round's tree inside
the timed command had doubled every time: zip 0.23 → 0.54 s). Driver and raw output:
`~/Scratch/unwrap-readme.noindex/compare.sh`, `results.txt`. Only wall and CPU times are valid there: the commands
were compound (`cd D && tool`), so the instruction, cycle, and memory columns are bash's (Tools/README.md, now noted).

| Archive | `unwrap` s | Others s |
|---|---:|---|
| SDK (6,649 items, 91 MB) zip | 0.20 | `ditto -x -k` 1.30, `unzip` 1.10 |
| … 7z | 0.26 | `7zz x -snld20` 0.70 (without `-snld20` 7-Zip refuses the SDK's relative links, exit 2) |
| … aar | 0.19 | `aa extract` 1.23 (15.7 s CPU) |
| … tar.gz / tar.bz2 / tar.xz | 0.16 / 0.19 / 0.23 | `bsdtar -xf` 1.62 / 2.65 / 2.02 |
| … tar.zst | 0.19 | `zstd -dc \| bsdtar -xf -` 1.69 (macOS's bsdtar 3.5.3 has no zstd) |
| big.7z (4.8 GB out) | 1.40 | `7zz` 2.09 |
| VTK RAR5 solid (1.8 GB out) | 1.06 | `unrar x` 1.27, `unar` 4.08 |
| sg2 RAR5, 7 volumes (6,714 files, 2.66 GB out) | 0.41 (max 1.29); again with `exec`, 5 rounds: 0.39 (max 1.07) | `unrar x` 7.79, `unar` 11.99; again 7.74, 11.98 |
| Xcode 27.3 beta `.xip` | 11.17 | `xip --expand` 50.99 |

`unwrap`'s CPU time is comparable to the others' (zip 0.93 against `ditto`'s 1.25; 7z 0.95 against 0.68): the speed is
parallelism plus faster decoders, not more work. The shipped binary links no compression library (`otool -L`:
Foundation, libobjc, libSystem, libc++, the Swift runtime); the C targets are one-instruction shims (`tbl`, CRC32, AES).

## 2026-12-11, later: 1.1.1 (4)

The icon's exclamation mark in dark gray (0x3A3D46 → 0x5A5E69) instead of the flames' red. Notary submission
b7bbd2f1-e012-4796-a508-2f020c571a4c accepted with no issues, stapled; `Unwrap-1.1.1.zip` SHA-256
41a34d550e3d2f23e62eff4ecdb4017729cbffb2eb5a0692901a9b80f142b117. The app's executable is the same code as 1.1.0's
(dSYM UUID A3C02AFA-D4B3-370E-A14A-03595A67C3E4 again); the tool's is 5169059B-2BE2-3C23-BEF0-C0AC302D6984 (its
embedded Info.plist carries the version). `mise run bench` now launches the app with `--args -RevealsExpandedItems NO`:
with the toggle saved on, every row opened a Finder window.

## 2026-12-11: 1.1.0 against 1.0.1, the distributed builds

M3 Ultra (24P+8E), macOS 27.2.1; load average 4–9 (other work on the machine): times good to ~10%. `mise run bench`
alternating the notarized Unwrap 1.1.0 (3) (three runs) and Nunarchiver 1.0.1 (2) from /Applications (two), every
default archive except RAR, which 1.0.1 can't read (its first run met the three RAR archives and raised an alert
for each: give an older build only what it reads). Minimum app seconds per archive.

| Archives | 1.0.1 s | 1.1.0 s | Why |
|---|---|---|---|
| Small (nativezip-formats, most of native7z-formats, mac-encodings: 19) | 0.05–0.21 | 0.002–0.045 | the ~46 ms main-thread wait at each expansion's end, fixed 2026-12-10 (`@concurrent`); a few took 1.0.1 longer still (deflate.7z 0.21 → 0.008, macbinary3.bin 0.15 → 0.003; not profiled) |
| archive-coverage trees (9) | 0.07–0.21 | 0.06–0.09 | the same, plus faster zip and zlib/LZMA `.aar` (tree-zlib-4m 0.214 → 0.062, tree-ditto.zip 0.192 → 0.063) |
| bench-4000-solid-on.7z | 0.249 | 0.114 | |
| SDK tree (91 MB, 6,649 items) in 14 formats | 0.19–0.31 | 0.19–0.30 | 0–19% faster, mostly within the spread |
| big.7z (4.8 GB out), ppmd.7z | 0.785, 0.347 | 0.789, 0.322 | unchanged: decoding and the disk dominate |
| Sum of the 46 | 7.41 | 5.07 | −32% |

From double-click to the process's end ("wall": launch, expansion, the second the app waits before quitting), the 46
took 75.3 s against 71.9 s (−4.5%): the launch (~0.33 s) and the wait (1 s) are most of every small archive's wall.
Only 1.1.0 reads RAR: sg2 (7 volumes) 1.73 s, the 1.78 GB VTK solid archive 1.23 s.

## 2026-12-11: 1.1.0 (3), renamed Unwrap, the `unwrap` tool inside

M3 Ultra (24 performance + 8 efficiency cores), macOS 27.2.1, Xcode 27.3.

**The bundle.** The app embeds NativeArchives' command as `Contents/Helpers/unwrap` (the `UnwrapTool` target, an
`@main` calling `UnwrapCommand`'s `Unwrap.main()`; `Helpers`, not `MacOS`, where `unwrap` and `Unwrap` are one name on
a case-insensitive volume). Release is fully static, as 1.0.1 was: no `Contents/Frameworks`, no `@rpath` loads; the
app's executable 14.3 MB, the tool's 10.9 MB. The tool is signed `com.jonshier.Unwrap.cli`, Hardened Runtime, with no
entitlements (an explicit empty file: Xcode's derived entitlements otherwise give a tool
`com.apple.application-identifier`, a profile's entitlement no bare executable can carry; preflight now fails on it).
It runs through a symbolic link (`/usr/local/bin/unwrap`, Homebrew's `binary`) with an empty environment.

**Debug only: the tool's packages twice.** In Debug, Xcode makes the package products the app and its tests share
into frameworks (`Contents/Frameworks`, `BytesCompression_…_PackageProduct.framework`), and the tool links those *and*
static copies through `UnwrapCommand` (6,806 BytesCompression functions in it; the app's debug dylib has the same
6,803, from before the tool): every Debug run of the tool prints three `objc` "implemented in both" warnings. Its run
path (`@executable_path/../Frameworks`) is what lets the Debug tool start at all. Release builds have neither.

**Profile: SwiftUI template, the Release app, nine archives at once.** `xctrace record --template SwiftUI
--all-processes` while `open -W -n -a Unwrap.app` expanded Xcode 27.3 beta's `.xip` (2 GB, ~10 GB written), the SDK
tree as `.aar`, `.zip`, `.7z`, `.tar.xz`, `.tar.zst`, `big.7z`, a 189 MB solid RAR5, and a BinHex file, then quit:
19 s from `open` to exit, every core busy.

- Hangs: none while the app worked. The one reported (a 41 s "Severe Hang" from 19.6 s) is its quit: 41.7 ms of
  main-thread CPU, all in `-[NSApplication terminate:]` from `AppDelegate.requestTermination()`, then no process to
  end the interval.
- SwiftUI long updates (over 500 µs): none in Unwrap.
- Hitches: 8 frames in 19 s, seven of 8–17 ms and one of 50 ms at 4.9 s, all at the progress window's resizes as
  rows came and went; the main thread used 6.6 ms in the 150 ms around the longest.
- `applicationWillFinishLaunching` (the defaults migration from Nunarchiver's domain): 28 ms.

The Settings window wasn't exercised: opening it takes a click or UI scripting (a permission prompt).

**Distributed.** `mise run archive --notarize` (Xcode 27.3, 27C47): notary submission
812ea792-358a-4cac-bfe1-2f5a0c33b905 accepted with no issues (a 6.9 MB upload), stapled; `Unwrap-1.1.0.zip` SHA-256
69c5a200b4991ef9c6d50397adb81cb53703f7ba62cdbf986402475bfe963a3b. From the zip: the app "Notarized Developer ID" to
`spctl`; the tool signed Developer ID with a timestamp and the Hardened Runtime, no entitlements, running through a
link. dSYMs: app A3C02AFA-D4B3-370E-A14A-03595A67C3E4, tool D7B5BE6C-29F1-389A-8C2E-F12088FB62F5.

## 2026-12-10, later: the app against `nunarchive`

M3 Ultra (24 performance + 8 efficiency cores), macOS 27.2.1, Xcode 27.3, local Release builds, load average 4–8 (other
agents' builds): times are good to ~10%. Each tool expanded its own fresh clone of each archive beside itself, both
timed from before the archive is opened. That's the bench's new `--cli NUNARCHIVE` column: the whole process, its
open included, as in the app's time. (`nunarchive -v` prints a time that starts after the open: comparing it with the
app's time made the app look ~0.5 s slower on sg2.)

**The expansion is as fast in the app** (two to three rounds each):

| Archive | App s | `nunarchive` s |
|---|---|---|
| sdk.tar.gz | 0.20–0.23 | 0.23–0.24 |
| sdk.7z | 0.27–0.31 | 0.31–0.42 |
| sdk-ditto.zip | 0.22 | 0.27–0.28 |
| big.7z (4.8 GB out) | 0.79–0.80 | 0.80–1.03 |
| VTK .rar (1.78 GB out) | 1.26–1.31 | 1.30–1.31 |
| sg2 .rar, 7 volumes (before the volume fix below) | 1.41–1.42 | 1.41–1.42 |
| sg2 .rar (after) | 1.17–1.22 | 1.18–1.46 |

**What's slower is around it**, from double-click to the item in the folder (a 3 MB `ditto` zip, three rounds, the
item's change time against the `open`):

| Tool | Item appears | Process ends |
|---|---|---|
| `nunarchive` | 0.017 s | 0.022 s |
| Nunarchiver | 0.35–0.38 s | 1.45–1.49 s |
| Archive Utility | 0.49–0.62 s | 0.72–0.86 s |

- **Launching takes ~0.33 s**: ~170 ms before the process logs anything (LaunchServices, `launchd`, `dyld`), ~165 ms more
  until the open-documents event starts the expansion. The process itself used ~8 ms of CPU (Time Profiler, every
  process): the rest is waiting on system services. Archive Utility's launch is slower still.
- **The app stays a second** after the last expansion (`AppDelegate.observe`: a moment for a reveal to land and for
  archives opened right after). It's the Dock icon only; the item is there.
- **Fixed: each expansion's end waited ~46 ms for the main thread.** `LiveArchiveExpander.expand` was a nonisolated
  async function. With approachable concurrency these run on the caller's actor, and the TCA task calling it runs on the
  main actor. So its bookkeeping (the sweep journal's write, the App Nap activity, the log line, the cleanup) ran on a
  main thread busy launching the app. The work itself ran in its child task and published the tree in 3.9 ms; three
  archives in one launch each logged ~58 ms and all finished within a millisecond. Now `@concurrent`: 3–4 ms each, as
  `nunarchive`. This is the ~0.045 s "fixed cost" the 2026-11-29 baseline saw on small archives.
- **Fixed in NativeRar: opening a multi-volume set cold** walked each volume's headers one page fault at a time (sg2:
  0.48 s of its 1.42 s; 0.023 s warm). The volumes are now parsed concurrently, in batches: 0.25–0.28 s (`NativeRar/RESULTS.md`).

## 2026-12-10: RAR (NativeRar through NativeArchives)

M3 Ultra (32 cores), macOS 27.2.1, Xcode 27.3, a local Release build (`mise run build --release`), load average 3–5.
`mise run bench --rounds 2` on three RAR sets added to the default list (a volume set is cloned whole and its size
summed; the app is opened on one volume). Every archive expanded with no warning; sg2's tree is identical to unrar's
(contents, modes, times).

| Archive | Packed | Written | Entries | App s (two rounds) | Before read-ahead |
|---|---|---|---|---|---|
| `sg2.part03.rar` (7 volumes, 6,714 files, opened on the third) | 640 MB | 2.66 GB | 6,715 | 1.43, 1.50 | 1.41, 1.42 |
| `local3b_kf5_15_utm_vtk.rar` (one solid stream, one file) | 189 MB | 1.78 GB | 1 | 1.06, 1.06 | 1.58, 1.60 |
| `test_read_format_rar5_multiple_files_solid.rar` | 4 KB | 16 KB | 4 | 0.056, 0.057 | 0.06 |

The bench reads each archive from a fresh clone, so its pages aren't cached: VTK's single decoding thread stalled on
each page fault until NativeRar asked for its volume's pages 32 MiB ahead (Disk's `MappedFile.willNeed`,
`Disk/RESULTS.md` 2026-12-10). Warm, `nunarchive -d` expands VTK in 0.99 s (unrar 1.30 s) and sg2 in 1.06 s (unrar 8.1
s). Opening several volumes of one set at once expands it once (`Archiver.volumeSet(of:)`).

## 2026-11-29: baseline, 1.0 (1), the distributed build

M3 Ultra (32 cores), macOS 27.2.1, Xcode 27.3 (27C5035i). The app measured is the exported Developer ID build
(`~/Scratch/nunarchiver-release.noindex/export-developer-id/Nunarchiver.app`, from commit 331729b). One round, an otherwise
idle machine. Every archive expanded with no warning. Raw rows:
`~/Scratch/nunarchiver-bench.noindex/baseline-1.0-1.tsv`.

**One tree, every container and codec** (6,649 items, 90.4–91.1 MB written: tar, aar, and cpgz write the 36 hard-link
groups once, the ZIPs and 7z store each name separately):

| Archive | Format | Size | App s |
|---|---|---|---|
| sdk.aar | Apple Archive, LZFSE | 14.4 MB | 0.195 |
| sdk-ditto.zip | ZIP (`ditto -c -k`, AppleDouble) | 19.4 MB | 0.235 |
| sdk-zip-ry.zip | ZIP (Info-ZIP `zip -r -y`) | 19.4 MB | 0.212 |
| sdk.tar.gz | tar + gzip | 15.3 MB | 0.193 |
| sdk.cpgz | cpio + gzip | 14.9 MB | 0.209 |
| sdk.7z | 7z, LZMA2 | 8.8 MB | 0.277 |
| sdk.tar | tar | 101.7 MB | 0.219 |
| sdk.tar.bz2 | tar + bzip2 -9 | 11.5 MB | 0.200 |
| sdk.tar.xz | tar + xz -6 | 9.1 MB | 0.242 |
| sdk.tar.lzma | tar + LZMA-alone | 8.9 MB | 0.281 |
| sdk.tar.zst | tar + zstd -19 | 9.1 MB | 0.198 |
| sdk.tar.lz4 | tar + lz4 -9 | 17.7 MB | 0.185 |
| sdk.tar.lzfse | tar + LZFSE | 14.5 MB | 0.196 |
| sdk.tar.Z | tar + compress (LZW) | 27.3 MB | 0.225 |

**Xcode's archives** (`--xcode`):

| Archive | Items | Written | App s | Wall s | Earlier (2026-11-21) |
|---|---|---|---|---|---|
| Xcode_27.3_beta.xip | 167,521 | 9.57 GB | 10.09 | 11.75 | 10.3, 10.3 |
| Xcode_27.3_beta_2.aea | 167,541 | 10.43 GB | 8.99 | 10.38 | 10.0 |

**archive-coverage** (2,171 items, 13.5 MB: modes, flags, ACLs, extended attributes, resource forks, links, 255-byte
and NFD names): raw, zlib, LZFSE, LZ4, LZMA, LZBITMAP, and LZRAVEN `.aar` and both ZIPs, 0.060–0.069 s each.

**Methods and coders on small inputs** (the app's fixed cost is ~0.045 s):

| Archive | Content | App s |
|---|---|---|
| nativezip-formats: bzip2-large, deflate64, lzma, xz, zstd-large .zip | one entry, 0.3–6 MB | 0.044–0.056 |
| native7z-formats: big.7z | one 4.8 GB file, 54 MB archive | 1.347 |
| native7z-formats: bench-4000 solid on / off | 4,040 entries, 8.2 MB | 0.117 / 0.110 |
| native7z-formats: lzma, lzma2-blocks, bzip2, deflate, deflate64, copy | 72 entries, 4.6 MB (lzma2-blocks: 1, 10.6 MB) | 0.049–0.055 |
| native7z-formats: ppmd.7z | 72 entries, 4.6 MB | 0.298 |
| native7z-formats: filter-bcj2, filter-arm64, filter-delta4 | 3 entries, 0.8 MB | 0.045–0.047 |
| mac-encodings: MacBinary III, BinHex, uuencode, base64, AppleSingle | one file, 5.6 KB | 0.047–0.091 |

Observations:

- **Nothing failed and nothing warned**; every count of entries matches the tree on disk (an `.aar`'s and a cpgz's
  root entry counts once more, and several items in a 7z are put in a folder that adds one).
- **The 91 MB SDK tree takes 0.19–0.28 s in every format**, the uncompressed tar (0.219 s) in the middle of them.
  The LZMA family is the slowest: LZMA-alone 0.281 s, 7z's LZMA2 0.277 s, xz 0.242 s.
- **7z PPMd is the slow coder**: 4.6 MB in 0.30 s against ~0.05 s for every other coder on the same files. Look
  there first if 7z PPMd matters (not profiled here).
- **Xcode's `.aea` is 10% faster than on 2026-11-21** (8.99 s against 10.0 s, one run each: a single run on a different
  day, not a comparison) and the `.xip` 2% faster.
- `nativezip-formats/ppmd.zip` fails with "'sample.txt' uses unsupported compression method 98 (PPMd)", as it should:
  the fixture is method 98 patched onto a payload that isn't PPMd, the unsupported-method case of NativeZip's
  `FormatTests`. ZIP's PPMd (variant I) isn't implemented; the bench task leaves the file out.
