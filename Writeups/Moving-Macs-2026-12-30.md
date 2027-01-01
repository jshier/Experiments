# Moving to the other Mac

2026-12-30, leaving the M1 Max for the M3 Ultra. Git carries the sources, results, limits, and baselines. This is what it doesn't carry, how to set up
a clone, and what waits for the other machine.

## What to copy

`~/Scratch/transfer-2026-12-30.noindex` on the M1 Max (under 1 MB), to the same place on the other Mac:

| In it | What | Where it goes |
|---|---|---|
| `homebrew-tap/` | The casks for swurl, swing, and swerf, and the README: uncommitted in `~/Code/homebrew-tap` | the clone there |
| `bug-reports/` | Swift (22 to 31), macOS (2, for Feedback Assistant), nginx, SwiftFormat | `~/Scratch/swift-bugs` and so on; look for newer ones there first |
| `memory/` | The agent's notes on how to work here | merge into the other Mac's by hand: it may have its own |
| `reports/` | What reviewers and surveys wrote on 2026-12-29 and 30 | to read, or nowhere |

## Setting up

NativeArchives, swurl, swing, swerf, and Fuzzing need the branch `combined` (9eddf02) of the fork of swift-argument-parser: on GitHub since 2026-12-30.

```sh
cd ~/Code/swift-argument-parser
git fetch https://github.com/jshier/swift-argument-parser combined:combined

cd ~/Code/Experiments
Tools/doctor | awk -F '\t' '$1 == "packages" && $3 == "error" { print $2 }' | while read -r package; do
    for url in https://github.com/apple/swift-argument-parser https://github.com/apple/swift-argument-parser.git; do
        (cd "$package" && swift package config set-mirror --original "$url" --mirror ~/Code/swift-argument-parser)
    done
done
Tools/doctor                          # its `packages` row now says ok
Tools/test-data fetch                 # everything but the RAR corpora; before any test: without it they fail, NativeZipArchive's with a trap
Tools/test-data fetch rar-corpora     # 4.9 GB: NativeRar's limits need it
Tools/swift-syntax-prebuilt build     # for macros; `install` makes it Xcode's default, for every project
```

`JSONComparison/Typed` and `BytesSerialization` need the fork of swift-serialization at `~/Code/swift-serialization` (its `main` is pushed).

The branch the other Mac has, `unwrap`, stays as it is: `combined` comes beside it. A clone with the mirrors of `unwrap` keeps them, since both are in one repository.

This was rehearsed on the M1 Max: a copy of exactly what the commit holds, in an empty folder, with the fork cloned from GitHub and `combined` fetched from a bundle of the same commit (it was pushed afterwards). Results at the end.

## What waits for the M3 Ultra

1. ~~Memory of `.aea` and `.xip` on 32 cores~~: measured on 2026-12-30, and it did need the width (`NativeAEA/RESULTS.md`). `extraBuffersPerDecoder` went from 3 to 2 on measurements with 10 cores and a simulation of 32. Compare
   both with `unwrap test` on Xcode's archives (`NativeAEA/RESULTS.md`, 2026-12-30): if 2 is slower there, the formula needs the width.
2. ~~The two `@DirectParsing`s~~: one since 2026-12-30, on the M3 Ultra's `combined` (9eddf02; `NativeArchives/ARCHITECTURE.md`, "The argument-parser branch") and on GitHub. The M1 Max's clone has to fetch it before the pins resolve there.
3. ~~Limits~~: all checked on 2026-12-31 (`BytesCompression/RESULTS.md`: they found the DEFLATE encoder slowing PNGs down), 20 lowered. What was known before: Rows `NAME-serial` and `NAME-8P2E` describe the same on every Mac, `NAME` that Mac's width. Known
   here: `Package-gzip` 168 mallocs for a limit of 163; three rows of NativeMacEncodings vary between 41 and 48.
4. ~~Threads of the PNG encoder and decoder~~ beyond 8 performance cores: measured on 2026-12-30 (`BytesImage/RESULTS.md`, "Threads on 32 cores").
5. ~~`Tools/probe sys`~~: all probes run again on 2026-12-30 (`Tools/probes/results/M3-Ultra-2026-12-30/`); `Tools/probe compare` puts the Macs side by side.
6. ~~Without Foundation~~: `unwrap` and `nunzip` too since 2026-12-30 (`Unwrap/RESULTS.md`).
7. **The app**: dragging to the real Finder, by hand, is left. Its unit and UI tests pass, and 1.6.0 is released (2026-12-31, `Unwrap/RESULTS.md`).
8. **`Tools/bulk-tests`** on the large trees, which this Mac doesn't have.

## The rehearsal

2026-12-30, M1 Max. In the copy, with nothing built before and the test data fetched by its own scripts:

- `Tools/doctor` named the packages without a mirror; after the loop all resolved. It missed `WebTransportComparison/Ours`, and looks into every subfolder now.
- Built with their tests, no warnings: NativeArchives, Fuzzing, swurl, swerf. Tests passed: swing 55, BytesImage 103, NativeZipArchive 130 (one only after `archive-coverage` was fetched too).
- `JSONComparison/Typed` compiles, and links once `./compare` has built its Rust library (cargo).
- Not rehearsed: the app, the benchmarks, and the other packages.
