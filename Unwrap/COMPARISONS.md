# Unwrap: the command-line tool against the last release and every other tool

`Scripts/compare-cli`'s runs, newest first: `unwrap` against the released helper, and against each format's usual
tool (the public README's tables come from here). The app's own numbers, and why things are as fast as they are, are
in `RESULTS.md`; comparisons before 2026-12-17 are in its dated sections (2026-12-13, 2026-12-11).

## How it's run

**`mise run compare [SET…]`** (`Scripts/compare-cli`; `--list` names the sets: `sdk`, `xar`, `big`, `rar4`,
`stuffit`, `packages`, `cabinets`, `lha`, `split`, `small` by default, `xcode` opt-in). Each section times old `unwrap` (default `/Applications/Unwrap.app`'s helper),
new (the `mise run build --release` product; once more with one decoder and one writer, for the tools that use one thread), and each format's usual tool and its fastest rivals with hyperfine
(those Homebrew lacks are built by `Scripts/compare-tools`; macOS's and Homebrew's `bsdtar` run with `--nopreserveHFSCompression`, or they compress again what was stored compressed): every run on a fresh folder
made by an untimed `--prepare` (`unwrap` expands an APFS clone beside itself, the others extract into an empty folder),
in two passes with the commands in opposite orders, half the runs each, pooled. A command runs once to warm up, then as often as 3 seconds
allow (`--budget`): `unwrap` 4 to 10 times, another tool 2 to 10, twice that under 0.1 s. That and hyperfine 2's own counts of instructions,
cycles and peak memory (before 2026-12-23, three more rounds with `Tools/compare-runs`) took 20 minutes for 74 sections (2026-12-22); with every rival and archives of 2 GB, 82 take 56 (2026-12-31). Each tool's own memory (footprint) is from a run under `time -l`, and what each wrote is compared item by item with ours. A single program runs
without a shell; a pipeline has no counts. Output goes to `~/Scratch/unwrap-compare.noindex/DATE`:
`info.txt` (machine, load, binaries' versions and SHA-256, tools' versions), `results.tsv`, hyperfine's JSON,
`log.txt`, and `summary.md`, which flags a row where new is more than 5% slower and by more than old's σ, or runs more
than 3% more instructions. Re-run flagged rows with more runs: `mise run compare --filter 'REGEX' --runs 20 SET…`.

To update this file: run every set (`mise run compare` and `mise run compare xcode`), re-run the flagged rows, and
add a dated section on top with `summary.md`'s two tables (old against new; new against the others, in the README's
form). Times are means; at the loads these run under, compare rows within one run, not across runs.

## 2027-01-01: 1.7.0, against 1.6.0 and every other tool

`~/Scratch/unwrap-compare.noindex/2027-01-01-1.7.0` and `-1.7.0-xcode`; what was run again, `~/Scratch/recheck-1.7.noindex`. Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 3–7, archives in the page cache. New: 1.7.0 (14)'s helper, the program that's released but for the 16 bytes of its
UUID. Old: the installed 1.6.0 (13). One pass, no section failed.

- **Xcode's `.aea`**: 9.53 → 6.96 s, and in four rounds in turn 8.38–8.53 → 6.44–7.04. Without the quarantine mark, as `xaea` leaves it, 5.51–5.81 where `xaea` takes 5.89–6.60, with 1.7 GB of memory for its 4.9. (`compare-cli` has that row now; its one run came after all the others and took 8.5 s: not used.)
- **One 2 GB file**: `xz -9` 2.28 → 1.34 s, ahead of `7zz` (1.57) for the first time, in half the memory of before; in a 7z 1.05 → 0.85 (`7zz` 1.16).
- **Four rows were flagged**, and run again 20 times each in turn (sg2 10): three came out level. tar.lzfse 0.155 and 0.156 s by the least, XAR 0.167 and 0.169, sg2 0.383 and 0.389, though with up to 8% more cycles: more files wait in memory to be written beside the decoding, which is what made Xcode's faster.
- **One is real: StuffIt X's Cyanide (BirdFluWAVE), 0.305 → 0.319 s**, 5% more cycles. Its code is what it was; optimization across the whole program lays its loop out with 270 instructions for 248. Of 28 archives verified with one decoder, that optimization made 25 faster (up to 7%), left `.Z` and a RAR5 level, and only this one slower. Kept out of line, and with
  its two constants in memory, it took the same: both taken back.
- **More memory for archives of many files**: 91 MiB for the SDK as a ZIP (44 before), 818 for sg2 (64), 962 for howfar (191). What waits is at most 1/64 of the Mac's memory, 64 MiB to 1 GiB.

**1.6.0 against 1.7.0.** Mean ± σ seconds; the fewest instructions. (Formats that the old tool isn't timed on have no old figures and are only in the next table.)

| Section | old s | new s | Time | old instructions | new | Instructions | CPU s old → new | Footprint old → new |
|---|---:|---:|---:|---:|---:|---:|---|---|
| SDK zip (ditto -c -k) | 0.217 ± 0.012 | 0.214 ± 0.007 | -1.6% | 7.41 G | 7.19 G | -3.0% | 0.96 → 1.01 | 44 MiB → 91 MiB |
| SDK zip (zip -ry) | 0.218 ± 0.017 | 0.216 ± 0.013 | -0.8% | 7.47 G | 7.26 G | -2.8% | 0.99 → 1.00 | 43 MiB → 87 MiB |
| SDK 7z | 0.257 ± 0.016 | 0.251 ± 0.012 | -2.3% | 8.48 G | 8.49 G | +0.1% | 1.00 → 1.11 | 82 MiB → 79 MiB |
| SDK aar | 0.214 ± 0.013 | 0.212 ± 0.018 | -0.6% | 7.2 G | 7.38 G | +2.5% | 0.91 → 0.96 | 113 MiB → 148 MiB |
| SDK cpgz | 0.222 ± 0.013 | 0.213 ± 0.013 | -4.1% | 7.57 G | 7.67 G | +1.3% | 0.96 → 0.99 | 62 MiB → 108 MiB |
| SDK tar | 0.215 ± 0.016 | 0.219 ± 0.015 | +1.7% | 6.89 G | 7 G | +1.6% | 0.86 → 0.94 | 63 MiB → 101 MiB |
| SDK tar.gz | 0.212 ± 0.014 | 0.217 ± 0.013 | +2.4% | 7.49 G | 7.58 G | +1.2% | 0.91 → 0.98 | 64 MiB → 97 MiB |
| SDK tar.bz2 | 0.220 ± 0.018 | 0.230 ± 0.016 | +4.5% | 10.5 G | 10.7 G | +1.9% | 1.24 → 1.34 | 280 MiB → 313 MiB |
| SDK tar.xz | 0.254 ± 0.018 | 0.260 ± 0.016 | +2.5% | 8.91 G | 8.88 G | -0.3% | 1.07 → 1.13 | 169 MiB → 200 MiB |
| SDK tar.lzma | 0.257 ± 0.010 | 0.253 ± 0.009 | -1.2% | 8.84 G | 8.65 G | -2.1% | 1.04 → 1.08 | 45 MiB → 48 MiB |
| SDK tar.lz4 | 0.199 ± 0.014 | 0.205 ± 0.011 | +2.7% | 7.29 G | 7.26 G | -0.4% | 0.87 → 0.93 | 70 MiB → 102 MiB |
| SDK tar.lzfse (!) | 0.202 ± 0.017 | 0.200 ± 0.009 | -0.8% | 7.12 G | 7.49 G | +5.2% | 0.87 → 0.91 | 66 MiB → 99 MiB |
| SDK tar.Z | 0.238 ± 0.016 | 0.238 ± 0.011 | -0.3% | 8.1 G | 8.29 G | +2.3% | 1.00 → 1.04 | 43 MiB → 46 MiB |
| SDK tar.zst | 0.241 ± 0.015 | 0.236 ± 0.014 | -2.2% | 7.64 G | 7.71 G | +0.9% | 0.93 → 0.97 | 73 MiB → 107 MiB |
| SDK tar.br | 0.232 ± 0.025 | 0.223 ± 0.015 | -3.9% | 7.69 G | 7.6 G | -1.2% | 0.93 → 0.97 | 110 MiB → 119 MiB |
| SDK tar.lz (one member) | 0.271 ± 0.016 | 0.267 ± 0.014 | -1.6% | 8.83 G | 8.82 G | -0.1% | 1.04 → 1.10 | 47 MiB → 53 MiB |
| SDK tar.lz (16 MiB members) | 0.273 ± 0.026 | 0.261 ± 0.014 | -4.6% | 8.99 G | 9.05 G | +0.7% | 1.11 → 1.15 | 170 MiB → 201 MiB |
| SDK XAR (gzip) (!) | 0.240 ± 0.025 | 0.232 ± 0.020 | -3.1% | 7.64 G | 7.97 G | +4.3% | 0.98 → 1.05 | 51 MiB → 96 MiB |
| one file, gz | 0.075 ± 0.015 | 0.066 ± 0.001 | -12.3% | 2.51 G | 2.5 G | -0.4% | 0.28 → 0.29 | 40 MiB → 40 MiB |
| one file, bz2 | 0.062 ± 0.002 | 0.060 ± 0.001 | -3.4% | 12.8 G | 12.8 G | +0.0% | 1.13 → 1.12 | 283 MiB → 283 MiB |
| one file, xz | 0.214 ± 0.002 | 0.191 ± 0.002 | -10.6% | 12 G | 11.7 G | -2.5% | 1.22 → 1.22 | 288 MiB → 172 MiB |
| one file, zst | 0.136 ± 0.002 | 0.136 ± 0.002 | +0.1% | 2.09 G | 2.08 G | -0.5% | 0.15 → 0.17 | 13 MiB → 13 MiB |
| one file, zst in frames (pzstd) | 0.043 ± 0.001 | 0.042 ± 0.001 | -1.6% | 2.02 G | 2.02 G | +0.0% | 0.18 → 0.18 | 240 MiB → 240 MiB |
| one file, lz4 | 0.048 ± 0.000 | 0.047 ± 0.001 | -1.3% | 1.14 G | 1.08 G | -5.3% | 0.09 → 0.10 | 14 MiB → 14 MiB |
| one file, br | 0.279 ± 0.005 | 0.275 ± 0.005 | -1.4% | 3.11 G | 3.11 G | +0.0% | 0.30 → 0.31 | 59 MiB → 61 MiB |
| one file, lz | 0.166 ± 0.002 | 0.149 ± 0.004 | -10.4% | 12.3 G | 12 G | -2.4% | 1.25 → 1.25 | 289 MiB → 234 MiB |
| one 2 GB file, xz -9 | 2.279 ± 0.011 | 1.342 ± 0.132 | -41.1% | 83.2 G | 80 G | -3.8% | 10.38 → 11.16 | 1958 MiB → 910 MiB |
| one 2 GB file, one-bcj2.7z | 1.702 ± 0.018 | 1.681 ± 0.022 | -1.2% | 93.9 G | 89.7 G | -4.5% | 11.33 → 11.15 | 1213 MiB → 1213 MiB |
| one 2 GB file, one-delta.7z | 2.947 ± 0.021 | 2.948 ± 0.020 | +0.0% | 155 G | 151 G | -2.6% | 20.86 → 20.84 | 1202 MiB → 1202 MiB |
| big.7z | 0.725 ± 0.004 | 0.727 ± 0.006 | +0.3% | 98.6 G | 101 G | +2.4% | 8.92 → 8.90 | 761 MiB → 778 MiB |
| big.7z, verify | 0.319 ± 0.005 | 0.315 ± 0.004 | -1.0% | 95.6 G | 98.5 G | +3.0% | 9.21 → 9.14 | 71 MiB → 71 MiB |
| one 2 GB file.7z | 1.047 ± 0.003 | 0.848 ± 0.124 | -19.0% | 86.5 G | 82.3 G | -4.9% | 11.42 → 11.54 | 638 MiB → 729 MiB |
| VTK RAR5 solid | 0.915 ± 0.007 | 0.924 ± 0.009 | +1.1% | 10.1 G | 10.1 G | +0.0% | 1.06 → 1.09 | 60 MiB → 60 MiB |
| sg2 RAR5, 7 volumes (!) | 0.406 ± 0.011 | 0.427 ± 0.060 | +5.2% | 46.5 G | 46.7 G | +0.4% | 4.65 → 4.96 | 64 MiB → 818 MiB |
| RAR 2.9 howfar.rar | 1.442 ± 0.142 | 1.408 ± 0.111 | -2.3% | 52.5 G | 53.8 G | +2.5% | 5.98 → 6.27 | 191 MiB → 962 MiB |
| RAR 2.9 MITgcm_c67k.rar | 0.140 ± 0.018 | 0.119 ± 0.016 | -14.8% | 9.48 G | 9.5 G | +0.2% | 1.02 → 1.05 | 312 MiB → 246 MiB |
| RAR 2.9 S3.rar | 0.128 ± 0.022 | 0.114 ± 0.010 | -11.1% | 16 G | 15.9 G | -0.6% | 1.73 → 1.78 | 111 MiB → 177 MiB |
| RAR 2.9 code4bench.rar | 2.656 ± 0.009 | 2.654 ± 0.002 | -0.1% | 42.5 G | 42.7 G | +0.5% | 4.07 → 4.14 | 67 MiB → 71 MiB |
| StuffIt BirdFluWAVE.sitx (!) | 0.307 ± 0.007 | 0.322 ± 0.005 | +5.1% | 4.62 G | 4.72 G | +2.2% | 0.51 → 0.54 | 39 MiB → 40 MiB |
| StuffIt iGlasses.sitx | 0.084 ± 0.005 | 0.082 ± 0.003 | -2.4% | 748 M | 731 M | -2.3% | 0.09 → 0.09 | 13 MiB → 13 MiB |
| StuffIt OrgPlus1.0.sit | 0.009 ± 0.004 | 0.008 ± 0.001 | -10.6% | 97.6 M | 88.7 M | -9.1% | 0.01 → 0.01 | 10 MiB → 9 MiB |
| StuffIt YellowView_2.1.2.sit | 0.014 ± 0.001 | 0.013 ± 0.001 | -9.9% | 279 M | 274 M | -1.8% | 0.03 → 0.03 | 11 MiB → 10 MiB |
| Xcode_27.3_Release_Candidate.xip | 10.863 ± 0.373 | 10.261 ± 1.056 | -5.5% | 1350 G | 1347 G | -0.2% | 141.16 → 142.39 | 1250 MiB → 1621 MiB |
| Xcode_27.3_Release_Candidate.aea | 9.528 ± 0.555 | 6.958 ± 0.406 | -27.0% | 950 G | 909 G | -4.3% | 110.10 → 103.13 | 1244 MiB → 1782 MiB |

**1.7.0 against the others.** Mean seconds, CPU seconds over them in brackets, and each one's own memory; in bold the fastest. `new, one decoder` is one decoder and one writer.

| Section | new | new, one decoder | Others, fastest first | Fastest other | Fastest on one thread |
|---|---:|---:|---|---:|---:|
| SDK zip (ditto -c -k) | **0.214** (4.7), 91 MiB | 0.435 (1.2), 73 MiB | `ripunzip (links as files)` 0.505 (8.2), 14 MiB; `bsdtar` 0.763 (1.0), 5 MiB; `7zz` 0.809 (1.0), 7 MiB; `unar` 0.910 (1.0), 22 MiB; `unzip` 1.099 (1.0), 4 MiB; `ditto` 1.705 (1.0), 3 MiB | 2.36x | 1.76x (`bsdtar`) |
| SDK zip (zip -ry) | **0.216** (4.6), 87 MiB | 0.450 (1.2), 73 MiB | `ripunzip (links as files)` 0.508 (8.1), 14 MiB; `7zz` 0.782 (1.0), 7 MiB; `bsdtar` 0.804 (1.0), 5 MiB; `unar` 0.886 (1.0), 22 MiB; `unzip` 1.107 (1.0), 4 MiB; `ditto` 1.627 (1.0), 3 MiB | 2.35x | 1.74x (`7zz`) |
| SDK 7z | **0.251** (4.4), 79 MiB | 0.470 (1.4), 90 MiB | `7zz, one thread` 0.822 (1.0), 38 MiB; `7zz` 0.829 (1.0), 101 MiB; `bsdtar` 1.028 (1.0), 37 MiB | 3.28x | 1.75x (`7zz, one thread`) |
| SDK aar | **0.212** (4.5), 148 MiB | 0.464 (1.1), 109 MiB | `aa` 1.080 (12.9), 218 MiB | 5.09x |  |
| SDK cpgz | **0.213** (4.7), 108 MiB | 0.448 (1.2), 87 MiB | `ditto` 1.033 (1.0), 19 MiB | 4.86x | 2.31x (`ditto`) |
| SDK tar | **0.219** (4.3), 101 MiB | 0.470 (1.1), 80 MiB | `gtar` 0.528 (1.0), 2 MiB; `7zz` 0.633 (1.0), 8 MiB; `bsdtar (macOS)` 0.653 (1.0), 3 MiB; `bsdtar` 0.715 (1.0), 2 MiB | 2.42x | 1.12x (`gtar`) |
| SDK tar.gz | **0.217** (4.5), 97 MiB | 0.463 (1.2), 83 MiB | `pigz+gtar` 0.551 (1.2); `gtar` 0.560 (1.1), 2 MiB; `rapidgzip+gtar` 0.571 (1.7); `libdeflate+gtar` 0.579 (1.0); `bsdtar (macOS)` 0.660 (1.0), 3 MiB; `bsdtar` 0.790 (1.0), 3 MiB | 2.54x | 1.21x (`gtar`) |
| SDK tar.bz2 | **0.230** (5.8), 313 MiB | 0.505 (1.5), 45 MiB | `lbzip2+gtar` 0.569 (3.1); `7zz+gtar` 1.146 (1.2); `gtar` 1.249 (1.3), 2 MiB; `bsdtar (macOS)` 1.609 (1.0), 7 MiB; `bsdtar` 1.749 (1.0), 6 MiB | 2.47x | 3.19x (`bsdtar (macOS)`) |
| SDK tar.xz | **0.260** (4.3), 200 MiB | 0.482 (1.5), 57 MiB | `gtar` 0.547 (1.7), 2 MiB; `xz+gtar` 0.551 (1.7); `bsdtar (macOS)` 0.968 (1.0), 11 MiB; `bsdtar` 1.079 (1.0), 11 MiB | 2.10x | 2.01x (`bsdtar (macOS)`) |
| SDK tar.lzma | **0.253** (4.3), 48 MiB | 0.476 (1.5), 61 MiB | `xz+gtar` 0.605 (1.4); `bsdtar` 0.956 (1.0), 11 MiB | 2.39x | 2.01x (`bsdtar`) |
| SDK tar.lz4 | **0.205** (4.5), 102 MiB | 0.449 (1.1), 83 MiB | `lz4+gtar` 0.534 (1.1); `bsdtar` 0.728 (1.0), 3 MiB | 2.61x | 1.19x (`lz4+gtar`) |
| SDK tar.lzfse | **0.200** (4.5), 99 MiB | 0.444 (1.2), 83 MiB | `compression_tool+gtar` 0.554 (1.1) | 2.76x | 1.25x (`compression_tool+gtar`) |
| SDK tar.Z | **0.238** (4.4), 46 MiB | 0.486 (1.4), 49 MiB | `gzip+gtar` 0.691 (1.4); `bsdtar` 1.084 (1.0), 3 MiB | 2.91x | 2.23x (`bsdtar`) |
| SDK tar.zst | **0.236** (4.1), 107 MiB | 0.470 (1.2), 90 MiB | `gtar` 0.551 (1.1), 2 MiB; `zstd+gtar` 0.572 (1.1); `bsdtar (macOS)` 0.656 (1.1), 3 MiB; `bsdtar` 0.751 (1.0), 11 MiB | 2.34x | 1.17x (`gtar`) |
| SDK tar.br | **0.223** (4.4), 119 MiB | 0.474 (1.2), 118 MiB | `brotli+gtar` 0.607 (1.0) | 2.72x | 1.28x (`brotli+gtar`) |
| SDK tar.lz (one member) | **0.267** (4.1), 53 MiB | 0.503 (1.5), 57 MiB | `xz+gtar` 0.636 (1.4); `plzip+gtar` 0.669 (1.6) | 2.39x |  |
| SDK tar.lz (16 MiB members) | **0.261** (4.4), 201 MiB | 0.493 (1.5), 62 MiB | `plzip+gtar` 0.608 (1.9); `xz+gtar` 0.612 (1.4) | 2.33x |  |
| SDK XAR (gzip) | **0.232** (4.5), 96 MiB | 0.483 (1.2), 72 MiB | `7zz` 0.890 (1.0), 39 MiB; `xar` 1.438 (1.0), 24 MiB | 3.83x | 1.84x (`7zz`) |
| one file, gz | **0.066** (4.3), 40 MiB | 0.165 (1.2), 17 MiB | `rapidgzip` 0.090 (8.4); `libdeflate` 0.193 (0.9); `gzip (macOS)` 0.225 (1.0); `pigz` 0.248 (1.4); `7zz` 0.591 (1.0), 3 MiB | 1.36x | 1.17x (`libdeflate`) |
| one file, bz2 | **0.060** (18.7), 283 MiB | 0.731 (1.0), 14 MiB | `lbzip2` 0.144 (27.6); `7zz` 1.669 (1.5), 8 MiB; `bzip2` 3.387 (1.0) | 2.40x | 4.64x (`bzip2`) |
| one file, xz | **0.191** (6.4), 172 MiB | 1.064 (1.0), 20 MiB | `7zz` 0.227 (5.9), 257 MiB; `xz` 0.385 (5.1); `xz, one thread` 1.756 (1.0) | 1.19x | 1.65x (`xz, one thread`) |
| one file, zst | **0.136** (1.2), 13 MiB | **0.136** (1.2), 13 MiB | `zstd` 0.156 (1.2) | 1.15x |  |
| one file, zst in frames (pzstd) | **0.042** (4.3), 240 MiB | 0.132 (1.2), 13 MiB | `pzstd` 0.048 (4.7), 280 MiB; `zstd` 0.151 (1.2) | 1.13x |  |
| one file, lz4 | **0.047** (2.2), 14 MiB | 0.072 (1.4), 17 MiB | `lz4` 0.050 (1.9) | 1.07x |  |
| one file, br | **0.275** (1.1), 61 MiB | **0.275** (1.1), 59 MiB | `brotli` 0.332 (1.0) | 1.21x | 1.21x (`brotli`) |
| one file, lz | **0.149** (8.4), 234 MiB | 1.079 (1.0), 23 MiB | `plzip` 0.363 (7.8); `xz` 1.640 (1.0) | 2.44x | 1.52x (`xz`) |
| one 2 GB file, xz -9 | **1.342** (8.3), 910 MiB | 8.245 (1.0), 86 MiB | `7zz` 1.569 (7.3), 2635 MiB; `xz` 2.677 (6.0) | 1.17x |  |
| one 2 GB file, one-bcj2.7z | **1.681** (6.6), 1213 MiB | 7.828 (1.1), 91 MiB | `7zz` 1.939 (6.2), 2623 MiB | 1.15x |  |
| one 2 GB file, one-delta.7z | **2.948** (7.1), 1202 MiB | 15.164 (1.0), 62 MiB | `7zz` 3.162 (7.3), 2921 MiB | 1.07x |  |
| big.7z | **0.727** (12.2), 778 MiB | 7.476 (1.1), 20 MiB | `7zz` 1.118 (8.1), 45 MiB; `7zz, one thread` 8.265 (1.0), 3 MiB | 1.54x | 1.11x (`7zz, one thread`) |
| big.7z, verify | **0.315** (29.0), 71 MiB | 7.467 (1.0), 5 MiB | `7zz` 0.557 (15.5), 45 MiB; `7zz, one thread` 7.730 (1.0), 3 MiB | 1.77x | 1.04x (`7zz, one thread`) |
| one 2 GB file.7z | **0.848** (13.6), 729 MiB | 7.901 (1.0), 55 MiB | `7zz` 1.160 (9.5), 2638 MiB; `7zz, one thread` 8.317 (1.0), 35 MiB | 1.37x | 1.05x (`7zz, one thread`) |
| VTK RAR5 solid | **0.924** (1.2), 60 MiB | **0.913** (1.2), 100 MiB | `unrar` 1.208 (2.1), 43 MiB; `unrar, one thread` 1.962 (1.0), 34 MiB; `unar` 3.815 (1.0), 38 MiB | 1.31x | 2.15x (`unrar, one thread`) |
| sg2 RAR5, 7 volumes | **0.427** (11.6), 818 MiB | 3.272 (1.3), 15 MiB | `unrar` 7.823 (1.6), 10 MiB; `unar` 11.930 (1.0), 28 MiB | 18.32x | 3.65x (`unar`) |
| RAR 2.9 howfar.rar | **1.408** (4.5), 962 MiB | 2.564 (1.6), 449 MiB | `7zz` 5.400 (1.0), 16 MiB; `unrar` 6.298 (1.1), 7 MiB; `unar` 9.060 (1.0), 82 MiB | 3.83x | 2.11x (`7zz`) |
| RAR 2.9 MITgcm_c67k.rar | **0.119** (8.8), 246 MiB | 0.389 (2.0), 120 MiB | `7zz` 1.175 (1.0), 10 MiB; `unrar` 1.425 (1.1), 12 MiB; `unar` 2.060 (1.0), 19 MiB | 9.83x | 3.02x (`7zz`) |
| RAR 2.9 S3.rar | **0.114** (15.6), 177 MiB | 1.145 (1.3), 17 MiB | `7zz` 1.817 (1.0), 10 MiB; `unrar` 2.257 (1.1), 12 MiB; `unar` 2.634 (1.0), 17 MiB | 15.94x | 1.59x (`7zz`) |
| RAR 2.9 code4bench.rar | **2.654** (1.6), 71 MiB | 3.378 (1.2), 77 MiB | `unrar` 7.649 (1.1), 7 MiB; `7zz` 7.656 (1.0), 8 MiB; `unar` 12.392 (1.0), 9 MiB | 2.88x | 2.26x (`unrar`) |
| StuffIt BirdFluWAVE.sitx | **0.322** (1.7), 40 MiB | 0.507 (1.0), 29 MiB | `unar` 1.024 (1.0), 26 MiB | 3.18x | 2.02x (`unar`) |
| StuffIt iGlasses.sitx | **0.082** (1.1), 13 MiB | **0.082** (1.0), 10 MiB | `unar` 0.135 (1.0), 8 MiB | 1.65x | 1.65x (`unar`) |
| StuffIt OrgPlus1.0.sit | **0.008** (1.5), 9 MiB | 0.011 (0.8), 5 MiB | `unar` 0.022 (0.9), 5 MiB | 2.61x | 2.03x (`unar`) |
| StuffIt YellowView_2.1.2.sit | **0.013** (2.6), 10 MiB | 0.032 (1.0), 5 MiB | `unar` 0.060 (1.0), 6 MiB | 4.70x | 1.90x (`unar`) |
| deb golang-1.22-src | **0.348** (5.1), 148 MiB | 0.811 (1.2), 123 MiB | `dpkg-deb` 1.004 (1.1), 2 MiB | 2.88x | 1.24x (`dpkg-deb`) |
| deb linux-headers-6.8.0-31 | **0.535** (5.2), 122 MiB | 1.159 (1.2), 96 MiB | `dpkg-deb` 1.421 (1.1), 2 MiB | 2.66x | 1.23x (`dpkg-deb`) |
| deb perl-modules-5.36 | **0.084** (2.9), 28 MiB | 0.110 (1.6), 23 MiB | `dpkg-deb` 0.166 (1.5), 2 MiB | 1.97x |  |
| rpm git-core | **0.022** (2.4), 36 MiB | 0.028 (1.4), 24 MiB | `bsdtar` 0.039 (1.0), 11 MiB; `rpm2cpio+bsdcpio` 0.155 (1.3) | 1.73x | 1.39x (`bsdtar`) |
| cab lzx | **0.120** (1.1), 7 MiB | **0.119** (1.1), 7 MiB | `7zz` 0.203 (1.0), 4 MiB; `cabextract` 0.309 (1.0), 4 MiB; `bsdtar` 0.355 (1.0), 4 MiB; `unar` 0.441 (1.0), 6 MiB | 1.69x | 1.71x (`7zz`) |
| cab mszip | **0.086** (1.1), 5 MiB | **0.086** (1.1), 5 MiB | `unar` 0.119 (1.0), 4 MiB; `bsdtar` 0.120 (1.0), 2 MiB; `cabextract` 0.255 (1.0), 2 MiB; `7zz` 0.265 (1.0), 2 MiB | 1.37x | 1.38x (`unar`) |
| cab small-10000 | **0.219** (7.6), 41 MiB | 0.586 (1.0), 39 MiB | `7zz` 0.706 (1.0), 5 MiB; `bsdtar` 0.785 (1.0), 3 MiB; `unar` 0.865 (1.0), 21 MiB; `cabextract` 0.941 (1.0), 3 MiB | 3.23x | 1.20x (`7zz`) |
| cab folders | **0.010** (3.6), 25 MiB | 0.027 (1.1), 7 MiB | `7zz` 0.065 (1.0), 4 MiB; `unar` 0.078 (1.0), 6 MiB; `bsdtar` 0.079 (1.0), 4 MiB; `cabextract` 0.084 (1.0), 4 MiB | 6.39x | 2.42x (`7zz`) |
| cab Aug2009_d3dcsx_42_x86 | **0.013** (1.0), 5 MiB | 0.013 (1.0), 5 MiB | `bsdtar` 0.014 (1.0), 2 MiB; `unar` 0.017 (0.9), 4 MiB; `cabextract` 0.023 (1.0), 2 MiB; `7zz` 0.026 (1.0), 2 MiB | 1.05x | 1.04x (`bsdtar`) |
| lha silesia-lh5 | **0.075** (1.7), 12 MiB | 0.109 (1.1), 5 MiB | `bsdtar` 0.393 (1.0), 2 MiB; `7zz` 0.457 (1.0), 2 MiB; `unar` 0.651 (1.0), 4 MiB; `lha` 1.129 (1.0), 2 MiB | 5.26x | 3.61x (`bsdtar`) |
| lha silesia-lh7 | **0.067** (1.6), 12 MiB | 0.093 (1.1), 5 MiB | `bsdtar` 0.355 (1.0), 2 MiB; `7zz` 0.433 (1.0), 2 MiB; `unar` 0.614 (1.0), 4 MiB; `lha` 1.044 (1.0), 2 MiB | 5.30x | 3.84x (`bsdtar`) |
| lha silesia-lh1 | **0.059** (1.3), 7 MiB | 0.073 (1.0), 5 MiB | `lha` 0.245 (1.0), 2 MiB; `unar` 0.247 (1.0), 4 MiB | 4.19x | 3.36x (`lha`) |
| lha small-lh5 | **0.056** (5.1), 17 MiB | 0.132 (1.2), 12 MiB | `bsdtar` 0.219 (1.0), 2 MiB; `7zz` 0.222 (1.0), 3 MiB; `unar` 0.308 (1.0), 7 MiB; `lha` 0.357 (1.0), 2 MiB | 3.90x | 1.66x (`bsdtar`) |
| SDK 7z in 2 parts (.001) | **0.239** (4.5), 82 MiB | 0.457 (1.5), 92 MiB | `7zz` 0.784 (1.0), 101 MiB; `unar` 1.164 (1.0), 58 MiB | 3.28x | 1.71x (`7zz`) |
| SDK zip in 4 parts (.001) | **0.187** (5.1), 88 MiB | 0.429 (1.2), 73 MiB | `7zz` 0.834 (1.0), 7 MiB; `unar` 1.045 (1.0), 22 MiB | 4.46x | 1.94x (`7zz`) |
| SDK zip in 4 parts (.z01) | **0.185** (5.2), 88 MiB | 0.434 (1.2), 72 MiB | `7zz` 0.800 (1.0), 7 MiB | 4.32x | 1.84x (`7zz`) |
| SDK 7z (zstd) | **0.199** (4.7), 92 MiB | 0.452 (1.1), 126 MiB | `7zz-zstd` 0.627 (1.0), 8 MiB; `7zz-zstd, one thread` 0.629 (1.0), 8 MiB | 3.15x | 1.39x (`7zz-zstd`) |
| SDK 7z (brotli) | **0.200** (4.6), 167 MiB | 0.452 (1.2), 96 MiB | `7zz-zstd` 0.617 (1.2), 233 MiB; `7zz-zstd, one thread` 0.663 (1.0), 16 MiB | 3.08x | 1.47x (`7zz-zstd, one thread`) |
| SDK 7z (lz4) | **0.196** (4.4), 170 MiB | 0.448 (1.1), 143 MiB | `7zz-zstd` 0.614 (1.1), 110 MiB; `7zz-zstd, one thread` 0.620 (1.0), 11 MiB | 3.13x | 1.37x (`7zz-zstd`) |
| tar sparse gnu | 0.070 (1.0), 22 MiB | 0.070 (0.8), 15 MiB | `7zz` **0.055** (1.0), 3 MiB; `bsdtar` 0.103 (1.0), 3 MiB; `gtar` 0.195 (1.0), 2 MiB | 0.79x | 0.78x (`7zz`) |
| tar sparse pax10 | **0.064** (1.0), 21 MiB | 0.065 (0.9), 14 MiB | `bsdtar` 0.111 (0.9), 3 MiB; `gtar` 0.196 (1.0), 2 MiB | 1.74x | 1.71x (`bsdtar`) |
| tar sparse pax10-ok | 0.004 (0.9), 3 MiB | 0.004 (0.9), 3 MiB | `gtar` **0.003** (0.8), 2 MiB; `bsdtar` 0.003 (0.9), 2 MiB | 0.60x | 0.63x (`gtar`) |
| pkg gzip | **0.010** (2.1), 15 MiB | 0.011 (1.3), 10 MiB | `7zz (XAR only)` 0.017 (0.9), 4 MiB; `pkgutil` 0.024 (0.9), 5 MiB | 1.64x | 1.46x (`7zz (XAR only)`) |
| pkg latest-12 | 0.028 (1.3), 10 MiB | 0.029 (1.1), 9 MiB | `7zz (XAR only)` **0.025** (1.0), 8 MiB; `pkgutil` 0.047 (1.0), 16 MiB | 0.89x | 0.84x (`7zz (XAR only)`) |
| pkg product-3 | 0.013 (2.0), 16 MiB | 0.014 (1.3), 11 MiB | `7zz (XAR only)` **0.007** (0.9), 2 MiB; `pkgutil` 0.037 (0.9), 10 MiB | 0.52x | 0.46x (`7zz (XAR only)`) |
| pkg links | 0.006 (0.9), 3 MiB | 0.006 (0.9), 3 MiB | `7zz (XAR only)` **0.004** (0.8), 2 MiB; `pkgutil` 0.009 (0.8), 4 MiB | 0.68x | 0.73x (`7zz (XAR only)`) |
| sfx 7z2606-x64.exe | **0.039** (1.6), 19 MiB | 0.048 (1.2), 17 MiB | `7zz` 0.052 (1.1), 12 MiB | 1.32x | 1.10x (`7zz`) |
| sfx elf-7z | 0.005 (1.0), 4 MiB | 0.006 (0.9), 4 MiB | `7zz` **0.005** (0.8), 3 MiB | 0.89x | 0.86x (`7zz`) |
| sfx macho-7z | 0.005 (1.0), 4 MiB | 0.005 (0.9), 4 MiB | `7zz` **0.005** (0.8), 3 MiB | 0.85x | 0.87x (`7zz`) |
| sfx elf-rar5 | 0.006 (1.0), 5 MiB | 0.006 (1.0), 4 MiB | `unrar` **0.003** (1.1), 7 MiB; `unar` 0.007 (0.9), 4 MiB | 0.51x | 0.54x (`unrar`) |
| sfx rar5-linux.sfx | 0.004 (0.9), 3 MiB | 0.004 (0.8), 3 MiB | `unrar` **0.003** (0.9), 11 MiB; `unar` 0.006 (0.9), 4 MiB | 0.60x | 0.60x (`unrar`) |
| tnef big | **0.016** (0.8), 3 MiB | **0.014** (0.9), 3 MiB | `tnef` 0.045 (1.0), 102 MiB | 2.84x | 3.30x (`tnef`) |
| tnef many | **0.040** (4.8), 7 MiB | 0.112 (1.0), 5 MiB | `tnef` 0.116 (1.0), 2 MiB | 2.89x | 1.03x (`tnef`) |
| tnef one | 0.004 (0.8), 3 MiB | 0.004 (0.8), 3 MiB | `tnef` **0.002** (0.7), 2 MiB | 0.36x | 0.37x (`tnef`) |
| cpt robsmovie | **0.006** (0.9), 3 MiB | **0.006** (0.9), 3 MiB | `unar` 0.012 (0.9), 4 MiB | 2.14x | 2.18x (`unar`) |
| cpt dvorak | **0.006** (0.9), 3 MiB | **0.006** (0.9), 3 MiB | `unar` 0.007 (0.9), 3 MiB | 1.08x | 1.10x (`unar`) |
| zip implode-8k-3-text-large | **0.044** (1.0), 5 MiB | **0.043** (1.0), 5 MiB | `7zz` 0.121 (1.0), 3 MiB; `unzip` 0.128 (1.0), 3 MiB; `unar` 0.136 (1.0), 4 MiB | 2.77x | 2.81x (`7zz`) |
| zip implode-8k-3-binary-large | **0.035** (1.1), 5 MiB | **0.034** (1.1), 5 MiB | `7zz` 0.105 (1.0), 3 MiB; `unzip` 0.109 (1.0), 3 MiB; `unar` 0.123 (1.0), 4 MiB | 3.02x | 3.04x (`7zz`) |
| zip implode-8k-3-text-small | 0.005 (0.8), 3 MiB | 0.004 (0.8), 3 MiB | `unzip` **0.002** (0.6), 3 MiB; `7zz` 0.004 (0.8), 2 MiB; `unar` 0.006 (0.8), 3 MiB | 0.41x | 0.42x (`unzip`) |
| zip shrink-text-large | **0.029** (1.1), 5 MiB | **0.029** (1.1), 5 MiB | `7zz` 0.141 (1.0), 3 MiB; `unzip` 0.197 (1.0), 3 MiB | 4.89x | 4.94x (`7zz`) |
| Xcode_27.3_Release_Candidate.xip | **10.261** (13.9), 1621 MiB | 70.567 (1.6), 298 MiB | `unxip -c (nor compresses)` 20.869 (5.8), 2727 MiB; `unxip (checks nothing, no dates)` 22.186 (8.7), 2776 MiB; `xip` 50.537 (3.7) | 2.03x |  |
| Xcode_27.3_Release_Candidate.aea | **6.958** (14.8), 1782 MiB | 47.798 (1.7), 360 MiB | `xaea, LZBITMAP (no dates)` 7.090 (14.5), 4892 MiB; `xaea (LZ4 too, no dates)` 7.551 (13.0), 4876 MiB; `aa` 42.533 (9.8), 1264 MiB | 1.02x |  |

**Where it's behind**, by the median and by the least of the runs, both:

| Section | | new s | Other s | Times |
|---|---|---:|---:|---:|
| one file, lz4 | every core | 0.0471 | `lz4` 0.0454 | 1.04 |
| tar sparse gnu | every core | 0.0679 | `7zz` 0.0517 | 1.31 |
| tar sparse gnu | one decoder | 0.0656 | `7zz` 0.0517 | 1.27 |
| tar sparse pax10-ok | every core | 0.0044 | `gtar` 0.0027 | 1.63 |
| tar sparse pax10-ok | one decoder | 0.0042 | `gtar` 0.0027 | 1.56 |
| pkg latest-12 | every core | 0.0278 | `7zz (XAR only)` 0.0248 | 1.12 |
| pkg latest-12 | one decoder | 0.0294 | `7zz (XAR only)` 0.0248 | 1.19 |
| pkg product-3 | every core | 0.0127 | `7zz (XAR only)` 0.0064 | 1.98 |
| pkg product-3 | one decoder | 0.0141 | `7zz (XAR only)` 0.0064 | 2.20 |
| pkg links | every core | 0.0058 | `7zz (XAR only)` 0.0041 | 1.41 |
| pkg links | one decoder | 0.0056 | `7zz (XAR only)` 0.0041 | 1.37 |
| sfx elf-7z | every core | 0.0054 | `7zz` 0.0047 | 1.15 |
| sfx elf-7z | one decoder | 0.0056 | `7zz` 0.0047 | 1.19 |
| sfx macho-7z | every core | 0.0053 | `7zz` 0.0046 | 1.15 |
| sfx macho-7z | one decoder | 0.0052 | `7zz` 0.0046 | 1.13 |
| sfx elf-rar5 | every core | 0.0063 | `unrar` 0.0032 | 1.97 |
| sfx elf-rar5 | one decoder | 0.0059 | `unrar` 0.0032 | 1.84 |
| sfx rar5-linux.sfx | every core | 0.0045 | `unrar` 0.0026 | 1.73 |
| sfx rar5-linux.sfx | one decoder | 0.0044 | `unrar` 0.0026 | 1.69 |
| tnef one | every core | 0.0044 | `tnef` 0.0015 | 2.93 |
| tnef one | one decoder | 0.0043 | `tnef` 0.0015 | 2.87 |
| zip implode-8k-3-text-small | every core | 0.0046 | `unzip` 0.0019 | 2.42 |
| zip implode-8k-3-text-small | one decoder | 0.0044 | `unzip` 0.0019 | 2.32 |

- The same archives as in 1.6.0, but for `xz -9`, Xcode's `.aea`, `many.dat`, and `dvorak.cpt`, which it's ahead on now. But for `.lz4` and the sparse tar, these take every tool under 30 ms, most of them under 8.
- `.lz4`: ahead by the mean (0.047 and 0.050 s), behind by the median.

## 2026-12-31: 1.6.0, against 1.5.0 and every other tool

`~/Scratch/unwrap-compare.noindex/2026-12-31-first` and `-first-xcode`. Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2.5–8, archives in the page
cache. New: 1.6.0 (13)'s helper, built 2026-12-31 16:48. Old: the installed 1.5.0 (12). One pass. New in this run: each tool's own memory (footprint), our tool with one
decoder beside the tools that use one thread, what each tool wrote compared item by item, and rivals that weren't compared before (ripunzip, unxip, xaea, lbzip2,
rapidgzip, plzip, pigz, libdeflate, pzstd, lz4).

**One regression from 1.5.0, fixed before the release.** `big.7z`, 3% slower here and not flagged, was 20% slower in more runs, now and then by seconds: today's writing of large files in any order, where the archive had no need of it (`Native7z/RESULTS.md`, "Later the same day").
Fixed in the released build: 0.76 s against 0.76. Nothing else: five rows were flagged; run again 20 times each (`2026-12-31-recheck`), four came out level: cpgz 0.169 s both, tar.gz by the median 0.208 → 0.198, tar.lz4
0.177 → 0.180 (σ 0.014), MITgcm 0.163 → 0.160 (one run of the first pass had taken far longer). cpgz and tar.gz do run 4% more instructions, which fits decoding a large stream on
several cores. The fifth, one `.gz` file, runs 57% more instructions on purpose: 0.191 → 0.067 s. Xcode's `.xip`, six runs of each in turn: 10.52 s and 10.61, instructions −5%, CPU −2%.

**1.5.0 against 1.6.0.** Mean ± σ seconds; the fewest instructions. (Formats that 1.5.0's rows were never made for have no old figures and are only in the next table.)

| Section | old s | new s | Time | old instructions | new | Instructions | CPU s old → new | Footprint old → new |
|---|---:|---:|---:|---:|---:|---:|---|---|
| SDK zip (ditto -c -k) | 0.194 ± 0.014 | 0.186 ± 0.015 | -3.9% | 6.93 G | 6.9 G | -0.4% | 0.92 → 0.92 | 45 MiB → 45 MiB |
| SDK zip (zip -ry) | 0.204 ± 0.016 | 0.206 ± 0.015 | +0.6% | 7.21 G | 7.2 G | -0.1% | 0.96 → 0.96 | 44 MiB → 43 MiB |
| SDK 7z | 0.258 ± 0.013 | 0.245 ± 0.011 | -4.8% | 8.85 G | 8.37 G | -5.4% | 1.00 → 0.98 | 79 MiB → 78 MiB |
| SDK aar | 0.190 ± 0.015 | 0.186 ± 0.018 | -2.1% | 7.01 G | 6.98 G | -0.4% | 0.89 → 0.87 | 122 MiB → 113 MiB |
| SDK cpgz (!) | 0.196 ± 0.020 | 0.185 ± 0.013 | -5.2% | 6.84 G | 7.14 G | +4.4% | 0.89 → 0.89 | 64 MiB → 62 MiB |
| SDK tar | 0.198 ± 0.019 | 0.203 ± 0.018 | +2.3% | 6.65 G | 6.73 G | +1.2% | 0.84 → 0.86 | 64 MiB → 63 MiB |
| SDK tar.gz (!) | 0.212 ± 0.014 | 0.202 ± 0.014 | -5.0% | 7.07 G | 7.39 G | +4.5% | 0.89 → 0.91 | 66 MiB → 64 MiB |
| SDK tar.bz2 | 0.218 ± 0.015 | 0.216 ± 0.015 | -0.7% | 10.7 G | 10.6 G | -0.9% | 1.26 → 1.25 | 283 MiB → 275 MiB |
| SDK tar.xz | 0.253 ± 0.014 | 0.253 ± 0.016 | -0.0% | 9.22 G | 8.77 G | -4.9% | 1.07 → 1.07 | 169 MiB → 168 MiB |
| SDK tar.lzma | 0.262 ± 0.008 | 0.248 ± 0.009 | -5.3% | 8.93 G | 8.49 G | -4.9% | 1.03 → 1.01 | 44 MiB → 44 MiB |
| SDK tar.lz4 (!) | 0.197 ± 0.017 | 0.204 ± 0.014 | +3.6% | 6.89 G | 7.1 G | +3.0% | 0.85 → 0.87 | 74 MiB → 70 MiB |
| SDK tar.lzfse | 0.202 ± 0.019 | 0.206 ± 0.015 | +1.9% | 7.09 G | 7.11 G | +0.3% | 0.86 → 0.89 | 66 MiB → 66 MiB |
| SDK tar.Z | 0.239 ± 0.014 | 0.231 ± 0.011 | -3.4% | 8.24 G | 8.24 G | +0.0% | 0.99 → 0.98 | 37 MiB → 47 MiB |
| SDK tar.zst | 0.208 ± 0.017 | 0.214 ± 0.015 | +3.0% | 7.31 G | 7.38 G | +1.0% | 0.88 → 0.89 | 73 MiB → 73 MiB |
| SDK tar.br | 0.215 ± 0.018 | 0.203 ± 0.016 | -5.8% | 7.48 G | 7.38 G | -1.3% | 0.92 → 0.88 | 110 MiB → 110 MiB |
| SDK tar.lz (one member) | 0.263 ± 0.006 | 0.250 ± 0.007 | -4.6% | 9.09 G | 8.69 G | -4.4% | 1.03 → 1.01 | 44 MiB → 44 MiB |
| SDK tar.lz (16 MiB members) | 0.246 ± 0.016 | 0.226 ± 0.013 | -8.0% | 9.18 G | 8.75 G | -4.7% | 1.07 → 1.02 | 169 MiB → 168 MiB |
| SDK XAR (gzip) | 0.200 ± 0.012 | 0.196 ± 0.018 | -1.9% | 7.3 G | 7.41 G | +1.5% | 0.94 → 0.93 | 52 MiB → 50 MiB |
| one file, gz (!) | 0.191 ± 0.002 | 0.067 ± 0.000 | -64.9% | 1.61 G | 2.52 G | +56.5% | 0.21 → 0.28 | 41 MiB → 40 MiB |
| one file, bz2 | 0.065 ± 0.004 | 0.062 ± 0.002 | -3.9% | 12.8 G | 12.8 G | +0.0% | 1.11 → 1.11 | 284 MiB → 282 MiB |
| one file, xz | 0.235 ± 0.004 | 0.217 ± 0.003 | -8.0% | 14.4 G | 12 G | -16.7% | 1.31 → 1.22 | 289 MiB → 288 MiB |
| one file, zst | 0.151 ± 0.003 | 0.136 ± 0.002 | -9.7% | 2.17 G | 2.09 G | -3.7% | 0.17 → 0.16 | 12 MiB → 13 MiB |
| one file, zst in frames (pzstd) | 0.047 ± 0.001 | 0.046 ± 0.002 | -2.6% | 2.04 G | 2.03 G | -0.5% | 0.18 → 0.18 | 240 MiB → 240 MiB |
| one file, lz4 | 0.084 ± 0.001 | 0.048 ± 0.001 | -42.7% | 1.16 G | 1.15 G | -0.9% | 0.10 → 0.09 | 18 MiB → 15 MiB |
| one file, br | 0.323 ± 0.006 | 0.275 ± 0.005 | -14.8% | 3.68 G | 3.12 G | -15.2% | 0.34 → 0.30 | 59 MiB → 60 MiB |
| one file, lz | 0.184 ± 0.002 | 0.168 ± 0.001 | -8.3% | 14.7 G | 12.3 G | -16.3% | 1.34 → 1.24 | 290 MiB → 289 MiB |
| one 2 GB file, xz -9 | 9.181 ± 0.035 | 2.303 ± 0.020 | -74.9% | 103 G | 83.3 G | -19.1% | 9.44 → 10.41 | 91 MiB → 1958 MiB |
| one 2 GB file, one-bcj2.7z | 10.062 ± 0.036 | 1.725 ± 0.009 | -82.9% | 140 G | 94.1 G | -32.8% | 10.28 → 11.30 | 52 MiB → 1190 MiB |
| one 2 GB file, one-delta.7z | 17.921 ± 0.087 | 2.939 ± 0.015 | -83.6% | 210 G | 156 G | -25.7% | 18.15 → 20.96 | 48 MiB → 1209 MiB |
| big.7z | 0.740 ± 0.007 | 0.766 ± 0.028 | +3.4% | 112 G | 98.9 G | -11.7% | 9.02 → 8.97 | 765 MiB → 672 MiB |
| big.7z, verify | 0.322 ± 0.005 | 0.316 ± 0.006 | -1.8% | 108 G | 95.6 G | -11.5% | 9.32 → 9.24 | 71 MiB → 71 MiB |
| one 2 GB file.7z | 7.020 ± 0.040 | 1.060 ± 0.010 | -84.9% | 103 G | 86.7 G | -15.8% | 9.32 → 11.44 | 775 MiB → 642 MiB |
| VTK RAR5 solid | 0.941 ± 0.048 | 0.936 ± 0.013 | -0.6% | 10.2 G | 10.3 G | +1.0% | 1.08 → 1.09 | 60 MiB → 60 MiB |
| sg2 RAR5, 7 volumes | 0.429 ± 0.021 | 0.424 ± 0.008 | -1.1% | 46.5 G | 46.5 G | +0.0% | 4.61 → 4.60 | 64 MiB → 64 MiB |
| RAR 2.9 howfar.rar | 1.180 ± 0.134 | 1.132 ± 0.202 | -4.1% | 50.2 G | 48.5 G | -3.4% | 5.59 → 5.50 | 194 MiB → 194 MiB |
| RAR 2.9 MITgcm_c67k.rar (!) | 0.155 ± 0.010 | 0.184 ± 0.154 | +18.7% | 9.76 G | 9.63 G | -1.3% | 1.04 → 1.05 | 311 MiB → 317 MiB |
| RAR 2.9 S3.rar | 0.113 ± 0.009 | 0.110 ± 0.009 | -3.0% | 15.9 G | 15.9 G | +0.0% | 1.73 → 1.71 | 111 MiB → 110 MiB |
| RAR 2.9 code4bench.rar | 2.668 ± 0.045 | 2.671 ± 0.011 | +0.1% | 43.1 G | 43.2 G | +0.2% | 4.12 → 4.14 | 136 MiB → 67 MiB |
| StuffIt BirdFluWAVE.sitx | 0.305 ± 0.006 | 0.303 ± 0.006 | -0.7% | 4.63 G | 4.62 G | -0.2% | 0.51 → 0.51 | 39 MiB → 39 MiB |
| StuffIt iGlasses.sitx | 0.080 ± 0.002 | 0.079 ± 0.002 | -1.6% | 755 M | 746 M | -1.2% | 0.09 → 0.08 | 14 MiB → 14 MiB |
| StuffIt OrgPlus1.0.sit | 0.009 ± 0.001 | 0.007 ± 0.000 | -22.1% | 111 M | 97.5 M | -12.2% | 0.01 → 0.01 | 11 MiB → 11 MiB |
| StuffIt YellowView_2.1.2.sit | 0.014 ± 0.001 | 0.012 ± 0.000 | -15.4% | 290 M | 278 M | -4.1% | 0.03 → 0.03 | 11 MiB → 10 MiB |
| Xcode_27.3_Release_Candidate.xip | 10.891 ± 0.185 | 11.140 ± 0.643 | +2.3% | 1421 G | 1347 G | -5.2% | 144.16 → 141.14 | 1343 MiB → 1257 MiB |
| Xcode_27.3_Release_Candidate.aea | 9.212 ± 0.320 | 8.814 ± 0.479 | -4.3% | 1028 G | 950 G | -7.6% | 113.86 → 111.02 | 1239 MiB → 1237 MiB |

**1.6.0 against the other tools.** Mean seconds (CPU seconds over them: about 1 is one thread), and the memory each needed for itself; the fastest in bold. `new, one decoder` is one decoder
and one writer: planning and checksums still overlap. Some rivals do less, as their names say; `7zz (XAR only)` unpacks a package's outer archive and leaves its payload packed.

| Section | new | new, one decoder | Others, fastest first | Fastest other | Fastest on one thread |
|---|---:|---:|---|---:|---:|
| SDK zip (ditto -c -k) | **0.186** (4.9), 45 MiB | 0.480 (1.0), 12 MiB | `ripunzip (links as files)` 0.466 (8.6), 13 MiB; `bsdtar` 0.774 (1.0), 5 MiB; `7zz` 0.790 (1.0), 7 MiB; `unar` 0.888 (1.0), 21 MiB; `unzip` 1.091 (1.0), 4 MiB; `ditto` 1.690 (1.0), 3 MiB | 2.50x | 1.61x (`bsdtar`) |
| SDK zip (zip -ry) | **0.206** (4.7), 43 MiB | 0.489 (1.0), 12 MiB | `ripunzip (links as files)` 0.482 (8.4), 14 MiB; `bsdtar` 0.749 (1.0), 5 MiB; `7zz` 0.803 (1.0), 7 MiB; `unar` 0.900 (1.0), 21 MiB; `unzip` 1.052 (1.0), 4 MiB; `ditto` 1.569 (1.0), 3 MiB | 2.35x | 1.53x (`bsdtar`) |
| SDK 7z | **0.245** (4.0), 78 MiB | 0.461 (1.4), 78 MiB | `7zz` 0.785 (1.0), 101 MiB; `7zz, one thread` 0.807 (1.0), 38 MiB; `bsdtar` 0.956 (1.0), 37 MiB | 3.20x | 1.70x (`7zz`) |
| SDK aar | **0.186** (4.7), 113 MiB | 0.446 (1.1), 54 MiB | `aa` 1.053 (12.8), 210 MiB | 5.66x |  |
| SDK cpgz | **0.185** (4.8), 62 MiB | 0.450 (1.1), 24 MiB | `ditto` 1.035 (1.0), 19 MiB | 5.58x | 2.30x (`ditto`) |
| SDK tar | **0.203** (4.2), 63 MiB | 0.464 (1.1), 21 MiB | `gtar` 0.503 (1.0), 2 MiB; `7zz` 0.582 (1.0), 8 MiB; `bsdtar (macOS)` 0.647 (1.0), 3 MiB; `bsdtar` 0.702 (1.0), 2 MiB | 2.48x | 1.09x (`gtar`) |
| SDK tar.gz | **0.202** (4.5), 64 MiB | 0.462 (1.1), 23 MiB | `gtar` 0.543 (1.1), 2 MiB; `pigz+gtar` 0.562 (1.2); `libdeflate+gtar` 0.570 (1.0); `rapidgzip+gtar` 0.577 (1.6); `bsdtar (macOS)` 0.644 (1.0), 3 MiB; `bsdtar` 0.784 (1.0), 3 MiB | 2.69x | 1.17x (`gtar`) |
| SDK tar.bz2 | **0.216** (5.8), 275 MiB | 0.511 (1.5), 28 MiB | `lbzip2+gtar` 0.575 (3.1); `7zz+gtar` 1.149 (1.2); `gtar` 1.247 (1.3), 2 MiB; `bsdtar (macOS)` 1.620 (1.0), 7 MiB; `bsdtar` 1.694 (1.0), 6 MiB | 2.66x | 3.17x (`bsdtar (macOS)`) |
| SDK tar.xz | **0.253** (4.2), 168 MiB | 0.479 (1.5), 35 MiB | `gtar` 0.570 (1.7), 2 MiB; `xz+gtar` 0.572 (1.7); `bsdtar (macOS)` 0.953 (1.0), 11 MiB; `bsdtar` 1.042 (1.0), 11 MiB | 2.25x | 1.99x (`bsdtar (macOS)`) |
| SDK tar.lzma | **0.248** (4.1), 44 MiB | 0.477 (1.5), 35 MiB | `xz+gtar` 0.589 (1.4); `bsdtar` 0.983 (1.0), 11 MiB | 2.38x | 2.06x (`bsdtar`) |
| SDK tar.lz4 | **0.204** (4.3), 70 MiB | 0.458 (1.1), 31 MiB | `lz4+gtar` 0.528 (1.1); `bsdtar` 0.716 (1.0), 3 MiB | 2.59x | 1.15x (`lz4+gtar`) |
| SDK tar.lzfse | **0.206** (4.3), 66 MiB | 0.466 (1.1), 24 MiB | `compression_tool+gtar` 0.539 (1.1) | 2.62x | 1.16x (`compression_tool+gtar`) |
| SDK tar.Z | **0.231** (4.2), 47 MiB | 0.471 (1.3), 24 MiB | `gzip+gtar` 0.688 (1.4); `bsdtar` 1.023 (1.0), 3 MiB | 2.98x | 2.17x (`bsdtar`) |
| SDK tar.zst | **0.214** (4.2), 73 MiB | 0.467 (1.1), 31 MiB | `gtar` 0.541 (1.1), 2 MiB; `zstd+gtar` 0.541 (1.1); `bsdtar (macOS)` 0.680 (1.1), 3 MiB; `bsdtar` 0.815 (1.0), 11 MiB | 2.53x | 1.16x (`gtar`) |
| SDK tar.br | **0.203** (4.3), 110 MiB | 0.462 (1.2), 68 MiB | `brotli+gtar` 0.591 (1.0) | 2.92x | 1.28x (`brotli+gtar`) |
| SDK tar.lz (one member) | **0.250** (4.0), 44 MiB | 0.480 (1.4), 35 MiB | `xz+gtar` 0.598 (1.4); `plzip+gtar` 0.648 (1.7) | 2.39x |  |
| SDK tar.lz (16 MiB members) | **0.226** (4.5), 168 MiB | 0.480 (1.5), 35 MiB | `plzip+gtar` 0.588 (1.9); `xz+gtar` 0.599 (1.4) | 2.60x |  |
| SDK XAR (gzip) | **0.196** (4.7), 50 MiB | 0.520 (1.0), 17 MiB | `7zz` 0.827 (1.0), 39 MiB; `xar` 1.367 (1.0), 24 MiB | 4.21x | 1.59x (`7zz`) |
| one file, gz | **0.067** (4.1), 40 MiB | 0.165 (1.1), 18 MiB | `rapidgzip` 0.091 (8.3); `libdeflate` 0.188 (0.9); `gzip (macOS)` 0.229 (1.0); `pigz` 0.251 (1.4); `7zz` 0.588 (1.0), 3 MiB | 1.36x | 1.13x (`libdeflate`) |
| one file, bz2 | **0.062** (17.8), 282 MiB | 0.736 (1.0), 14 MiB | `lbzip2` 0.143 (27.9); `7zz` 1.672 (1.5), 8 MiB; `bzip2` 3.379 (1.0) | 2.31x | 4.59x (`bzip2`) |
| one file, xz | **0.217** (5.6), 288 MiB | 1.079 (1.0), 20 MiB | `7zz` 0.230 (5.9), 257 MiB; `xz` 0.393 (5.0); `xz, one thread` 1.792 (1.0) | 1.06x | 1.66x (`xz, one thread`) |
| one file, zst | **0.136** (1.1), 13 MiB | **0.136** (1.1), 13 MiB | `zstd` 0.157 (1.2) | 1.16x |  |
| one file, zst in frames (pzstd) | **0.046** (4.0), 240 MiB | 0.131 (1.1), 14 MiB | `pzstd` 0.051 (4.5), 292 MiB; `zstd` 0.151 (1.2) | 1.11x |  |
| one file, lz4 | 0.048 (1.9), 15 MiB | 0.073 (1.3), 18 MiB | `lz4` **0.045** (2.1) | 0.94x |  |
| one file, br | **0.275** (1.1), 60 MiB | 0.276 (1.1), 59 MiB | `brotli` 0.327 (1.0) | 1.19x | 1.18x (`brotli`) |
| one file, lz | **0.168** (7.4), 289 MiB | 1.075 (1.0), 23 MiB | `plzip` 0.360 (7.8); `xz` 1.641 (1.0) | 2.14x | 1.53x (`xz`) |
| one 2 GB file, xz -9 | 2.303 (4.5), 1958 MiB | 8.373 (1.0), 86 MiB | `7zz` **1.575** (7.2), 2635 MiB; `xz` 2.685 (6.0) | 0.68x |  |
| one 2 GB file, one-bcj2.7z | **1.725** (6.6), 1190 MiB | 7.895 (1.1), 87 MiB | `7zz` 1.971 (6.1), 2623 MiB | 1.14x |  |
| one 2 GB file, one-delta.7z | **2.939** (7.1), 1209 MiB | 15.131 (1.0), 62 MiB | `7zz` 3.198 (7.2), 2921 MiB | 1.09x |  |
| big.7z | **0.766** (11.7), 672 MiB | 7.590 (1.1), 16 MiB | `7zz` 1.192 (7.6), 45 MiB; `7zz, one thread` 8.324 (1.0), 3 MiB | 1.56x | 1.10x (`7zz, one thread`) |
| big.7z, verify | **0.316** (29.2), 71 MiB | 7.516 (1.0), 5 MiB | `7zz` 0.557 (15.5), 45 MiB; `7zz, one thread` 7.741 (1.0), 3 MiB | 1.76x | 1.03x (`7zz, one thread`) |
| one 2 GB file.7z | **1.060** (10.8), 642 MiB | 7.896 (1.0), 55 MiB | `7zz` 1.267 (8.7), 2638 MiB; `7zz, one thread` 8.418 (1.0), 35 MiB | 1.20x | 1.07x (`7zz, one thread`) |
| VTK RAR5 solid | **0.936** (1.2), 60 MiB | **0.931** (1.2), 100 MiB | `unrar` 1.244 (2.1), 43 MiB; `unrar, one thread` 1.994 (1.0), 34 MiB; `unar` 3.767 (1.0), 38 MiB | 1.33x | 2.14x (`unrar, one thread`) |
| sg2 RAR5, 7 volumes | **0.424** (10.9), 64 MiB | 3.799 (1.0), 11 MiB | `unrar` 7.505 (1.6), 10 MiB; `unar` 11.805 (1.0), 28 MiB | 17.71x | 3.11x (`unar`) |
| RAR 2.9 howfar.rar | **1.132** (4.9), 194 MiB | 3.611 (1.0), 70 MiB | `7zz` 5.379 (1.0), 16 MiB; `unrar` 6.068 (1.1), 7 MiB; `unar` 9.029 (1.0), 82 MiB | 4.75x | 1.49x (`7zz`) |
| RAR 2.9 MITgcm_c67k.rar | **0.184** (5.7), 317 MiB | 0.445 (1.8), 217 MiB | `7zz` 1.194 (1.0), 9 MiB; `unrar` 1.407 (1.1), 12 MiB; `unar` 2.074 (1.0), 19 MiB | 6.50x | 2.68x (`7zz`) |
| RAR 2.9 S3.rar | **0.110** (15.7), 110 MiB | 1.309 (1.0), 17 MiB | `7zz` 1.812 (1.0), 9 MiB; `unrar` 2.264 (1.1), 12 MiB; `unar` 2.578 (1.0), 17 MiB | 16.55x | 1.38x (`7zz`) |
| RAR 2.9 code4bench.rar | **2.671** (1.5), 67 MiB | 3.364 (1.2), 77 MiB | `7zz` 7.701 (1.0), 8 MiB; `unrar` 7.791 (1.1), 7 MiB; `unar` 12.345 (1.0), 9 MiB | 2.88x | 2.29x (`7zz`) |
| StuffIt BirdFluWAVE.sitx | **0.303** (1.7), 39 MiB | 0.485 (1.0), 30 MiB | `unar` 1.032 (1.0), 27 MiB | 3.41x | 2.13x (`unar`) |
| StuffIt iGlasses.sitx | **0.079** (1.1), 14 MiB | 0.081 (1.0), 13 MiB | `unar` 0.127 (1.0), 8 MiB | 1.60x | 1.58x (`unar`) |
| StuffIt OrgPlus1.0.sit | **0.007** (1.6), 11 MiB | 0.009 (0.9), 5 MiB | `unar` 0.020 (0.9), 4 MiB | 2.73x | 2.30x (`unar`) |
| StuffIt YellowView_2.1.2.sit | **0.012** (2.7), 10 MiB | 0.030 (1.0), 5 MiB | `unar` 0.056 (1.0), 5 MiB | 4.63x | 1.89x (`unar`) |
| deb golang-1.22-src | **0.349** (4.8), 87 MiB | 0.869 (1.2), 41 MiB | `dpkg-deb` 1.125 (1.1), 2 MiB | 3.22x | 1.30x (`dpkg-deb`) |
| deb linux-headers-6.8.0-31 | **0.465** (5.0), 75 MiB | 1.172 (1.2), 44 MiB | `dpkg-deb` 1.382 (1.1), 2 MiB | 2.97x | 1.18x (`dpkg-deb`) |
| deb perl-modules-5.36 | **0.086** (2.8), 28 MiB | 0.111 (1.6), 23 MiB | `dpkg-deb` 0.166 (1.5), 2 MiB | 1.92x |  |
| rpm git-core | **0.023** (2.3), 37 MiB | 0.029 (1.3), 22 MiB | `bsdtar` 0.039 (1.0), 11 MiB; `rpm2cpio+bsdcpio` 0.156 (1.3) | 1.73x | 1.36x (`bsdtar`) |
| cab lzx | **0.122** (1.1), 13 MiB | 0.122 (1.1), 7 MiB | `7zz` 0.209 (1.0), 4 MiB; `cabextract` 0.315 (1.0), 4 MiB; `bsdtar` 0.359 (1.0), 4 MiB; `unar` 0.439 (1.0), 6 MiB | 1.71x | 1.71x (`7zz`) |
| cab mszip | **0.087** (1.1), 5 MiB | **0.087** (1.1), 5 MiB | `unar` 0.120 (1.0), 4 MiB; `bsdtar` 0.125 (1.0), 2 MiB; `cabextract` 0.255 (1.0), 2 MiB; `7zz` 0.269 (1.0), 2 MiB | 1.37x | 1.38x (`unar`) |
| cab small-10000 | **0.211** (4.8), 20 MiB | 0.610 (1.0), 17 MiB | `7zz` 0.716 (1.0), 4 MiB; `bsdtar` 0.759 (1.0), 3 MiB; `unar` 0.906 (1.0), 21 MiB; `cabextract` 0.966 (1.0), 3 MiB | 3.39x | 1.17x (`7zz`) |
| cab folders | **0.010** (3.5), 26 MiB | 0.027 (1.1), 7 MiB | `7zz` 0.064 (1.0), 4 MiB; `bsdtar` 0.078 (1.0), 4 MiB; `unar` 0.079 (1.0), 6 MiB; `cabextract` 0.085 (1.0), 4 MiB | 6.17x | 2.35x (`7zz`) |
| cab Aug2009_d3dcsx_42_x86 | **0.014** (1.0), 5 MiB | **0.013** (1.0), 5 MiB | `bsdtar` 0.014 (1.0), 2 MiB; `unar` 0.017 (0.9), 4 MiB; `cabextract` 0.022 (1.0), 2 MiB; `7zz` 0.026 (1.0), 2 MiB | 1.04x | 1.04x (`bsdtar`) |
| lha silesia-lh5 | **0.075** (1.7), 12 MiB | 0.110 (1.1), 5 MiB | `bsdtar` 0.393 (1.0), 2 MiB; `7zz` 0.456 (1.0), 2 MiB; `unar` 0.685 (1.0), 4 MiB; `lha` 1.135 (1.0), 2 MiB | 5.26x | 3.58x (`bsdtar`) |
| lha silesia-lh7 | **0.068** (1.6), 12 MiB | 0.094 (1.1), 5 MiB | `bsdtar` 0.357 (1.0), 2 MiB; `7zz` 0.433 (1.0), 2 MiB; `unar` 0.620 (1.0), 4 MiB; `lha` 1.063 (1.0), 2 MiB | 5.24x | 3.81x (`bsdtar`) |
| lha silesia-lh1 | **0.061** (1.3), 7 MiB | 0.072 (1.0), 5 MiB | `lha` 0.243 (1.0), 2 MiB; `unar` 0.249 (1.0), 4 MiB | 4.00x | 3.35x (`lha`) |
| lha small-lh5 | **0.061** (4.6), 10 MiB | 0.157 (1.0), 4 MiB | `7zz` 0.219 (1.0), 3 MiB; `bsdtar` 0.222 (1.0), 2 MiB; `unar` 0.312 (1.0), 8 MiB; `lha` 0.351 (1.0), 2 MiB | 3.60x | 1.40x (`7zz`) |
| SDK 7z in 2 parts (.001) | **0.242** (4.0), 73 MiB | 0.461 (1.4), 79 MiB | `7zz` 0.830 (1.0), 101 MiB; `unar` 1.124 (1.0), 58 MiB | 3.43x | 1.80x (`7zz`) |
| SDK zip in 4 parts (.001) | **0.183** (5.0), 43 MiB | 0.474 (1.1), 12 MiB | `7zz` 0.802 (1.0), 7 MiB; `unar` 1.039 (1.0), 22 MiB | 4.39x | 1.69x (`7zz`) |
| SDK zip in 4 parts (.z01) | **0.179** (5.1), 43 MiB | 0.479 (1.1), 12 MiB | `7zz` 0.790 (1.0), 7 MiB | 4.42x | 1.65x (`7zz`) |
| SDK 7z (zstd) | **0.195** (4.1), 52 MiB | 0.466 (1.1), 78 MiB | `7zz-zstd` 0.616 (1.0), 8 MiB; `7zz-zstd, one thread` 0.621 (1.0), 8 MiB | 3.15x | 1.32x (`7zz-zstd`) |
| SDK 7z (brotli) | **0.197** (4.2), 117 MiB | 0.463 (1.1), 81 MiB | `7zz-zstd` 0.600 (1.2), 233 MiB; `7zz-zstd, one thread` 0.678 (1.0), 16 MiB | 3.05x | 1.46x (`7zz-zstd, one thread`) |
| SDK 7z (lz4) | **0.201** (4.0), 119 MiB | 0.462 (1.0), 91 MiB | `7zz-zstd` 0.599 (1.1), 110 MiB; `7zz-zstd, one thread` 0.602 (1.0), 11 MiB | 2.97x | 1.30x (`7zz-zstd`) |
| tar sparse gnu | 0.067 (0.9), 24 MiB | 0.071 (0.9), 10 MiB | `7zz` **0.054** (1.0), 3 MiB; `bsdtar` 0.102 (1.0), 3 MiB; `gtar` 0.193 (1.0), 2 MiB | 0.81x | 0.76x (`7zz`) |
| tar sparse pax10 | **0.067** (1.0), 23 MiB | **0.065** (0.9), 14 MiB | `bsdtar` 0.104 (1.0), 3 MiB; `gtar` 0.194 (1.0), 2 MiB | 1.56x | 1.60x (`bsdtar`) |
| tar sparse pax10-ok | 0.005 (0.9), 3 MiB | 0.005 (0.9), 3 MiB | `gtar` **0.003** (0.8), 2 MiB; `bsdtar` 0.003 (0.9), 2 MiB | 0.50x | 0.51x (`gtar`) |
| pkg gzip | **0.011** (1.8), 15 MiB | 0.013 (1.3), 11 MiB | `7zz (XAR only)` 0.016 (0.9), 4 MiB; `pkgutil` 0.024 (0.9), 5 MiB | 1.42x | 1.28x (`7zz (XAR only)`) |
| pkg latest-12 | 0.029 (1.2), 10 MiB | 0.029 (1.1), 9 MiB | `7zz (XAR only)` **0.025** (1.0), 8 MiB; `pkgutil` 0.046 (1.0), 16 MiB | 0.87x | 0.86x (`7zz (XAR only)`) |
| pkg product-3 | 0.014 (1.7), 16 MiB | 0.015 (1.2), 11 MiB | `7zz (XAR only)` **0.006** (0.9), 2 MiB; `pkgutil` 0.035 (0.9), 10 MiB | 0.44x | 0.43x (`7zz (XAR only)`) |
| pkg links | 0.006 (0.9), 3 MiB | 0.006 (0.9), 3 MiB | `7zz (XAR only)` **0.004** (0.8), 2 MiB; `pkgutil` 0.009 (0.8), 4 MiB | 0.68x | 0.68x (`7zz (XAR only)`) |
| sfx 7z2606-x64.exe | **0.041** (1.6), 20 MiB | 0.049 (1.2), 16 MiB | `7zz` 0.051 (1.1), 12 MiB | 1.25x | 1.05x (`7zz`) |
| sfx elf-7z | 0.006 (1.0), 4 MiB | 0.006 (0.9), 4 MiB | `7zz` **0.005** (0.8), 3 MiB | 0.81x | 0.81x (`7zz`) |
| sfx macho-7z | 0.006 (1.0), 4 MiB | 0.006 (0.9), 4 MiB | `7zz` **0.005** (0.8), 3 MiB | 0.74x | 0.77x (`7zz`) |
| sfx elf-rar5 | 0.008 (0.9), 5 MiB | 0.007 (0.9), 4 MiB | `unrar` **0.003** (1.1), 7 MiB; `unar` 0.008 (0.8), 4 MiB | 0.45x | 0.47x (`unrar`) |
| sfx rar5-linux.sfx | 0.005 (0.9), 3 MiB | 0.005 (0.9), 3 MiB | `unrar` **0.003** (0.9), 11 MiB; `unar` 0.006 (0.8), 4 MiB | 0.50x | 0.50x (`unrar`) |
| tnef big | **0.014** (0.9), 3 MiB | 0.015 (0.9), 3 MiB | `tnef` 0.051 (0.8), 102 MiB | 3.56x | 3.34x (`tnef`) |
| tnef many | **0.047** (4.5), 5 MiB | 0.125 (1.0), 4 MiB | `tnef` 0.121 (1.0), 2 MiB | 2.56x | 0.97x (`tnef`) |
| tnef one | 0.005 (0.9), 3 MiB | 0.005 (0.8), 3 MiB | `tnef` **0.002** (0.7), 2 MiB | 0.30x | 0.31x (`tnef`) |
| cpt robsmovie | **0.006** (0.9), 3 MiB | **0.006** (0.9), 3 MiB | `unar` 0.012 (0.9), 4 MiB | 1.92x | 2.05x (`unar`) |
| cpt dvorak | 0.008 (0.8), 3 MiB | 0.007 (0.8), 3 MiB | `unar` **0.007** (0.8), 3 MiB | 0.87x | 0.93x (`unar`) |
| zip implode-8k-3-text-large | **0.045** (1.0), 5 MiB | **0.044** (1.0), 5 MiB | `7zz` 0.126 (1.0), 3 MiB; `unzip` 0.130 (1.0), 3 MiB; `unar` 0.137 (1.0), 4 MiB | 2.81x | 2.89x (`7zz`) |
| zip implode-8k-3-binary-large | **0.035** (1.0), 5 MiB | 0.036 (1.0), 5 MiB | `7zz` 0.103 (1.0), 3 MiB; `unzip` 0.111 (1.0), 3 MiB; `unar` 0.123 (1.0), 4 MiB | 2.92x | 2.90x (`7zz`) |
| zip implode-8k-3-text-small | 0.005 (0.9), 3 MiB | 0.005 (0.9), 3 MiB | `unzip` **0.002** (0.6), 3 MiB; `7zz` 0.004 (0.8), 2 MiB; `unar` 0.006 (0.8), 3 MiB | 0.38x | 0.40x (`unzip`) |
| zip shrink-text-large | **0.029** (1.0), 5 MiB | **0.029** (1.0), 5 MiB | `7zz` 0.143 (1.0), 3 MiB; `unzip` 0.195 (1.0), 3 MiB | 4.88x | 4.98x (`7zz`) |
| Xcode_27.3_Release_Candidate.xip | **11.140** (12.7), 1257 MiB | 79.313 (1.5), 276 MiB | `unxip -c (nor compresses)` 20.572 (6.1), 2755 MiB; `unxip (checks nothing, no dates)` 22.725 (8.7), 2854 MiB; `xip` 50.049 (3.8) | 1.85x |  |
| Xcode_27.3_Release_Candidate.aea | 8.814 (12.6), 1237 MiB | 54.325 (1.6), 279 MiB | `xaea (LZ4 too, no dates)` **7.262** (13.6), 4932 MiB; `xaea, LZBITMAP (no dates)` 7.401 (13.8), 4854 MiB; `aa` 42.923 (9.7), 1277 MiB | 0.82x |  |

**The released build** (20:38, `2026-12-31-released`; its only differences here are large 7z files): `big.7z` 0.777 ± 0.046 s, `7zz` 1.260; one 2 GB file.7z 1.064 ± 0.012, `7zz` 1.225. The README has these two, MITgcm from the recheck, and the rest from the table above. In that run `old` was 1.6.0 too (it had been installed by then), and took 0.738 ± 0.007
for `big.7z`: that's how far the same program moves.

**Where it's behind**, by the median and by the least of the runs, both:

| Section | | new s | Other s | Times |
|---|---|---:|---:|---:|
| one file, lz4 | every core | 0.0480 | `lz4` 0.0448 | 1.07 |
| one 2 GB file, xz -9 | every core | 2.3044 | `7zz` 1.5748 | 1.46 |
| tar sparse gnu | every core | 0.0658 | `7zz` 0.0525 | 1.25 |
| tar sparse gnu | one decoder | 0.0698 | `7zz` 0.0525 | 1.33 |
| tar sparse pax10-ok | every core | 0.0050 | `gtar` 0.0025 | 2.00 |
| tar sparse pax10-ok | one decoder | 0.0048 | `gtar` 0.0025 | 1.92 |
| pkg latest-12 | every core | 0.0289 | `7zz (XAR only)` 0.0250 | 1.16 |
| pkg latest-12 | one decoder | 0.0294 | `7zz (XAR only)` 0.0250 | 1.18 |
| pkg product-3 | every core | 0.0141 | `7zz (XAR only)` 0.0063 | 2.24 |
| pkg product-3 | one decoder | 0.0147 | `7zz (XAR only)` 0.0063 | 2.33 |
| pkg links | every core | 0.0063 | `7zz (XAR only)` 0.0042 | 1.50 |
| pkg links | one decoder | 0.0061 | `7zz (XAR only)` 0.0042 | 1.45 |
| sfx elf-7z | every core | 0.0058 | `7zz` 0.0048 | 1.21 |
| sfx elf-7z | one decoder | 0.0058 | `7zz` 0.0048 | 1.21 |
| sfx macho-7z | every core | 0.0062 | `7zz` 0.0046 | 1.35 |
| sfx macho-7z | one decoder | 0.0059 | `7zz` 0.0046 | 1.28 |
| sfx elf-rar5 | every core | 0.0075 | `unrar` 0.0034 | 2.21 |
| sfx elf-rar5 | one decoder | 0.0072 | `unrar` 0.0034 | 2.12 |
| sfx rar5-linux.sfx | every core | 0.0050 | `unrar` 0.0026 | 1.92 |
| sfx rar5-linux.sfx | one decoder | 0.0049 | `unrar` 0.0026 | 1.88 |
| tnef many | one decoder | 0.1212 | `tnef` 0.1144 | 1.06 |
| tnef one | every core | 0.0050 | `tnef` 0.0015 | 3.33 |
| tnef one | one decoder | 0.0047 | `tnef` 0.0015 | 3.13 |
| cpt dvorak | every core | 0.0078 | `unar` 0.0067 | 1.16 |
| cpt dvorak | one decoder | 0.0072 | `unar` 0.0067 | 1.07 |
| zip implode-8k-3-text-small | every core | 0.0050 | `unzip` 0.0019 | 2.63 |
| zip implode-8k-3-text-small | one decoder | 0.0048 | `unzip` 0.0019 | 2.53 |
| Xcode_27.3_Release_Candidate.aea | every core | 8.8426 | `xaea (LZ4 too, no dates)` 7.2617 | 1.22 |

- Most of these are archives that take every tool a few milliseconds: ours needs about 5 ms for the smallest, `unzip`, `tnef`, `gtar` and `unrar` 2 to 3.
- **One 2 GB file by `xz -9`**: the 2 GiB it may take for blocks is what holds it back (1,958 MiB against `7zz`'s 2,635; `BytesCompression/RESULTS.md`, ".xz files in blocks of 192 MiB").
- **Xcode's `.aea`**: `xaea` may use LZ4 for what it writes compressed, sets no dates, and takes 4.9 GB of memory against 1.2.
- The sparse tar: `7zz` writes 88 MB to the disk where ours writes the 20 that aren't holes.

## 2026-12-29: Xcode's archives on the M1 Max (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4 at the start)

`Scripts/compare-cli xcode`: the installed 1.5.0 against this tree's release build (also 1.5.0 (12); TCA26 `da4df76`, the other dependencies already at their newest). Three runs each, one of Apple's tools; mean ± σ in seconds, 10 GB written a run, archives in the page cache. Output: `~/Scratch/unwrap-compare.noindex/2026-12-29-2144`.

| Archive | 1.5.0 | Now | Time | Instructions | Cycles | CPU s | Peak MB | Apple's tool |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| Xcode 27.3 beta 2 `.xip` (2.08 GB) | 27.24 ± 0.28 | 26.32 ± 0.36 | −3% | 1,415 → 1,342 G (−5%) | 509 → 504 G | 173 → 172 | 707 → 704 | `xip --expand` 68.8 (2.6×), 1,188 MB |
| Xcode 27.3 beta 2 `.aea` (2.17 GB) | 20.15 ± 0.07 | 18.25 ± 0.31 | **−9%** | 1,027 → 952 G (−7%) | 374 → 382 G | 127 → 130 | 2,652 → 2,654 | `aa extract` 46.8 (2.6×), 474 MB |
| Xcode 27.3 RC `.aea` (2.17 GB) | 20.25 ± 0.50 | 18.48 ± 0.29 | **−9%** | 1,028 → 954 G (−7%) | 373 → 381 G | 126 → 130 | 2,648 → 2,648 | `aa extract` 46.9 (2.5×), 474 MB |

- The same Xcode as `.aea` takes 31% less time than as `.xip` (1.5.0: 26%).
- The `.aea`s take less time but 2% more cycles and 3% more CPU time: more of the work overlaps, it isn't cheaper. Which change did it wasn't measured apart.
- **The peak above is the resident size, which counts the mapped archive.** Memory of our own (the footprint, 2026-12-30): extracting the `.aea` takes 599 MB, `aa` 497 MB; checking it 526 MB (694 before). The table has a `footprint` column from now on.
- Not comparable with the sections below: those are an M3 Ultra's (24P+8E), where the RC's `.xip` took 10.99 s and its `.aea` 8.55 s.

## 2026-12-22, night: 1.5.0, against 1.4.0 and every other tool

`~/Scratch/unwrap-compare.noindex/2026-12-22-1.5.0`. Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 3–7, archives in the page cache.
New: the Release app's helper, 1.5.0 (12). Old: the installed 1.4.0 (11). 74 sections in 20 minutes. **Nothing flagged**: no row is slower by more than 5% and its σ,
nor runs 3% more instructions.

**1.4.0 against 1.5.0.** Mean ± σ seconds; the fewest instructions.

| Section | old s | new s | Time | old instructions | new | Instructions | CPU s old → new | Peak memory old → new |
|---|---:|---:|---:|---:|---:|---:|---|---|
| SDK zip (ditto -c -k) | 0.201 ± 0.017 | 0.199 ± 0.013 | -0.7% | 6.98 G | 6.98 G | +0.0% | 0.96 → 0.96 | 70.1 MiB → 70.1 MiB |
| SDK zip (zip -ry) | 0.217 ± 0.013 | 0.205 ± 0.023 | -5.6% | 7.14 G | 6.9 G | -3.4% | 0.96 → 0.95 | 70.4 MiB → 70.6 MiB |
| SDK 7z | 0.266 ± 0.014 | 0.258 ± 0.011 | -3.2% | 8.71 G | 8.55 G | -1.8% | 1.00 → 0.99 | 96.9 MiB → 97.9 MiB |
| SDK aar | 0.204 ± 0.020 | 0.197 ± 0.021 | -3.0% | 6.96 G | 6.93 G | -0.4% | 0.88 → 0.88 | 130 MiB → 129 MiB |
| SDK cpgz | 0.205 ± 0.017 | 0.196 ± 0.017 | -4.2% | 6.91 G | 6.74 G | -2.5% | 0.89 → 0.87 | 72 MiB → 71.7 MiB |
| SDK tar | 0.207 ± 0.012 | 0.204 ± 0.005 | -1.1% | 6.79 G | 6.74 G | -0.7% | 0.85 → 0.85 | 70 MiB → 70.7 MiB |
| SDK tar.gz | 0.217 ± 0.019 | 0.216 ± 0.020 | -0.6% | 7.02 G | 7 G | -0.3% | 0.89 → 0.91 | 73.5 MiB → 73.5 MiB |
| SDK tar.bz2 | 0.219 ± 0.020 | 0.216 ± 0.020 | -1.5% | 10.5 G | 10.5 G | +0.0% | 1.24 → 1.23 | 289 MiB → 290 MiB |
| SDK tar.xz | 0.267 ± 0.016 | 0.265 ± 0.023 | -0.7% | 9.2 G | 9.15 G | -0.5% | 1.08 → 1.08 | 177 MiB → 177 MiB |
| SDK tar.lzma | 0.268 ± 0.012 | 0.271 ± 0.017 | +1.1% | 9.08 G | 9.09 G | +0.1% | 1.05 → 1.05 | 56.2 MiB → 55.5 MiB |
| SDK tar.lz4 | 0.213 ± 0.027 | 0.190 ± 0.021 | -10.7% | 6.79 G | 6.76 G | -0.4% | 0.89 → 0.86 | 113 MiB → 113 MiB |
| SDK tar.lzfse | 0.201 ± 0.025 | 0.208 ± 0.023 | +3.9% | 6.93 G | 7.09 G | +2.3% | 0.85 → 0.90 | 73.8 MiB → 73.6 MiB |
| SDK tar.Z | 0.237 ± 0.017 | 0.234 ± 0.019 | -1.5% | 8 G | 7.9 G | -1.2% | 0.97 → 0.97 | 61 MiB → 60.3 MiB |
| SDK tar.zst | 0.201 ± 0.022 | 0.208 ± 0.026 | +3.5% | 7.05 G | 7.1 G | +0.7% | 0.89 → 0.88 | 81.4 MiB → 81.3 MiB |
| SDK tar.br | 0.208 ± 0.018 | 0.202 ± 0.021 | -2.8% | 7.47 G | 7.31 G | -2.1% | 0.91 → 0.89 | 118 MiB → 118 MiB |
| SDK tar.lz (one member) | 0.268 ± 0.007 | 0.271 ± 0.011 | +1.0% | 9.13 G | 9.01 G | -1.3% | 1.06 → 1.08 | 53.3 MiB → 54.1 MiB |
| SDK tar.lz (16 MiB members) | 0.244 ± 0.017 | 0.245 ± 0.023 | +0.3% | 9.17 G | 9.13 G | -0.4% | 1.08 → 1.09 | 177 MiB → 177 MiB |
| SDK XAR (gzip) | 0.237 ± 0.017 | 0.233 ± 0.016 | -1.9% | 7.82 G | 7.63 G | -2.4% | 1.00 → 0.99 | 77.4 MiB → 76.7 MiB |
| big.7z | 0.738 ± 0.005 | 0.754 ± 0.017 | +2.2% | 111 G | 111 G | +0.0% | 9.05 → 9.03 | 819 MiB → 859 MiB |
| big.7z, verify | 0.325 ± 0.007 | 0.325 ± 0.007 | -0.2% | 108 G | 108 G | +0.0% | 9.31 → 9.30 | 129 MiB → 129 MiB |
| VTK RAR5 solid | 0.966 ± 0.036 | 0.960 ± 0.017 | -0.6% | 10.2 G | 10.2 G | +0.0% | 1.12 → 1.12 | 247 MiB → 246 MiB |
| sg2 RAR5, 7 volumes | 0.391 ± 0.011 | 0.389 ± 0.005 | -0.3% | 46.6 G | 46.5 G | -0.2% | 4.64 → 4.67 | 680 MiB → 680 MiB |
| RAR 2.9 howfar.rar | 1.299 ± 0.252 | 1.282 ± 0.355 | -1.3% | 48.9 G | 47.3 G | -3.3% | 5.73 → 5.66 | 460 MiB → 458 MiB |
| RAR 2.9 MITgcm_c67k.rar | 0.138 ± 0.009 | 0.140 ± 0.005 | +1.5% | 9.55 G | 9.59 G | +0.4% | 1.03 → 1.04 | 443 MiB → 443 MiB |
| RAR 2.9 S3.rar | 0.115 ± 0.007 | 0.113 ± 0.008 | -1.3% | 16 G | 16 G | +0.0% | 1.74 → 1.74 | 215 MiB → 214 MiB |
| RAR 2.9 code4bench.rar | 2.703 ± 0.023 | 2.679 ± 0.013 | -0.9% | 42.6 G | 42.7 G | +0.2% | 4.17 → 4.18 | 692 MiB → 684 MiB |
| StuffIt BirdFluWAVE.sitx | 0.313 ± 0.006 | 0.308 ± 0.005 | -1.4% | 4.64 G | 4.63 G | -0.2% | 0.52 → 0.51 | 53.9 MiB → 53.6 MiB |
| StuffIt iGlasses.sitx | 0.086 ± 0.003 | 0.082 ± 0.002 | -4.6% | 763 M | 755 M | -1.0% | 0.09 → 0.09 | 22.4 MiB → 21.7 MiB |
| StuffIt OrgPlus1.0.sit | 0.011 ± 0.001 | 0.011 ± 0.001 | -4.5% | 120 M | 112 M | -6.7% | 0.01 → 0.01 | 18.2 MiB → 17.9 MiB |
| StuffIt YellowView_2.1.2.sit | 0.015 ± 0.000 | 0.015 ± 0.001 | -1.3% | 299 M | 291 M | -2.7% | 0.03 → 0.04 | 17.9 MiB → 17.7 MiB |

**1.5.0 against the other tools.** Mean seconds (CPU seconds). `new, one thread`: `unwrap extract` with one decoder and one writer.

| Section | new | Others |
|---|---:|---|
| SDK zip (zip -ry) | 0.205 (0.95) | `ditto` 1.595 (1.56), 7.8x, `unzip` 1.121 (1.11), 5.5x |
| SDK 7z | 0.258 (0.99) | `7zz` 0.804 (0.80), 3.1x |
| SDK aar | 0.197 (0.88) | `aa` 1.103 (14.24), 5.6x |
| SDK tar | 0.204 (0.85) | `bsdtar` 1.601 (1.58), 7.8x |
| SDK tar.gz | 0.216 (0.91) | `bsdtar` 1.643 (1.62), 7.6x |
| SDK tar.bz2 | 0.216 (1.23) | `bsdtar` 2.659 (2.64), 12.3x |
| SDK tar.xz | 0.265 (1.08) | `bsdtar` 1.968 (1.95), 7.4x |
| SDK tar.zst | 0.208 (0.88) | `zstd+bsdtar` 1.621 (1.68), 7.8x |
| SDK tar.br | 0.202 (0.89) | `brotli+bsdtar` 1.678 (1.69), 8.3x |
| SDK tar.lz (one member) | 0.271 (1.08) | `xz+bsdtar` 1.623 (1.93), 6.0x |
| SDK tar.lz (16 MiB members) | 0.245 (1.09) | `xz+bsdtar` 1.610 (1.93), 6.6x |
| SDK XAR (gzip) | 0.233 (0.99) | `xar` 1.417 (1.41), 6.1x |
| big.7z | 0.754 (9.03) | `7zz` 1.080 (9.11), 1.4x |
| big.7z, verify | 0.325 (9.30) | `7zz` 0.557 (8.62), 1.7x |
| VTK RAR5 solid | 0.960 (1.12) | `unrar` 1.221 (2.59), 1.3x, `unar` 3.991 (3.98), 4.2x |
| sg2 RAR5, 7 volumes | 0.389 (4.67) | `unrar` 8.191 (12.58), 21.0x, `unar` 12.164 (12.15), 31.2x |
| RAR 2.9 howfar.rar | 1.282 (5.66) | `unrar` 6.002 (6.48), 4.7x, `7zz` 5.450 (5.36), 4.3x, `unar` 9.051 (8.94), 7.1x |
| RAR 2.9 MITgcm_c67k.rar | 0.140 (1.04) | `unrar` 1.421 (1.62), 10.2x, `7zz` 1.205 (1.20), 8.6x, `unar` 2.095 (2.09), 15.0x |
| RAR 2.9 S3.rar | 0.113 (1.74) | `unrar` 2.280 (2.43), 20.1x, `7zz` 1.825 (1.82), 16.1x, `unar` 2.689 (2.68), 23.7x |
| RAR 2.9 code4bench.rar | 2.679 (4.18) | `unrar` 7.775 (8.61), 2.9x, `7zz` 7.802 (7.72), 2.9x, `unar` 12.615 (12.55), 4.7x |
| StuffIt BirdFluWAVE.sitx | 0.308 (0.51) | `unar` 1.022 (1.02), 3.3x |
| StuffIt iGlasses.sitx | 0.082 (0.09) | `unar` 0.129 (0.13), 1.6x |
| StuffIt OrgPlus1.0.sit | 0.011 (0.01) | `unar` 0.021 (0.02), 2.0x |
| StuffIt YellowView_2.1.2.sit | 0.015 (0.04) | `unar` 0.060 (0.06), 4.0x |
| deb golang-1.22-src | 0.361 (1.69) | `new, one thread` 0.824 (0.98), 2.3x, `dpkg-deb` 1.004 (1.11), 2.8x |
| deb linux-headers-6.8.0-31 | 0.447 (2.30) | `new, one thread` 1.082 (1.38), 2.4x, `dpkg-deb` 1.395 (1.48), 3.1x |
| deb perl-modules-5.36 | 0.094 (0.25) | `new, one thread` 0.113 (0.17), 1.2x, `dpkg-deb` 0.167 (0.24), 1.8x |
| rpm git-core | 0.025 (0.05) | `new, one thread` 0.025 (0.05), 1.0x, `rpm2cpio+bsdcpio` 0.154 (0.20), 6.0x, `bsdtar` 0.042 (0.04), 1.7x |
| cab lzx | 0.128 (0.14) | `new, one thread` 0.128 (0.14), 1.0x, `7zz` 0.209 (0.21), 1.6x, `cabextract` 0.309 (0.31), 2.4x, `unar` 0.457 (0.46), 3.6x, `bsdtar` 0.370 (0.37), 2.9x |
| cab mszip | 0.097 (0.10) | `new, one thread` 0.096 (0.10), 1.0x, `7zz` 0.267 (0.27), 2.8x, `cabextract` 0.261 (0.26), 2.7x, `unar` 0.121 (0.12), 1.3x, `bsdtar` 0.126 (0.13), 1.3x |
| cab small-10000 | 0.223 (1.03) | `new, one thread` 0.582 (0.60), 2.6x, `7zz` 0.723 (0.72), 3.2x, `cabextract` 0.921 (0.91), 4.1x, `unar` 0.840 (0.83), 3.8x, `bsdtar` 0.769 (0.75), 3.4x |
| cab folders | 0.013 (0.04) | `new, one thread` 0.031 (0.03), 2.4x, `7zz` 0.065 (0.06), 5.0x, `cabextract` 0.084 (0.08), 6.4x, `unar` 0.084 (0.08), 6.4x, `bsdtar` 0.082 (0.08), 6.3x |
| cab Aug2009_d3dcsx_42_x86 | 0.016 (0.02) | `new, one thread` 0.016 (0.01), 1.0x, `7zz` 0.026 (0.03), 1.6x, `cabextract` 0.024 (0.02), 1.5x, `unar` 0.018 (0.02), 1.1x, `bsdtar` 0.014 (0.01), 0.9x |
| lha silesia-lh5 | 0.078 (0.13) | `new, one thread` 0.114 (0.12), 1.5x, `lha` 1.125 (1.12), 14.4x, `unar` 0.690 (0.69), 8.8x, `7zz` 0.457 (0.46), 5.9x, `bsdtar` 0.399 (0.40), 5.1x |
| lha silesia-lh7 | 0.071 (0.11) | `new, one thread` 0.098 (0.11), 1.4x, `lha` 1.067 (1.07), 15.1x, `unar` 0.645 (0.64), 9.1x, `7zz` 0.433 (0.43), 6.1x, `bsdtar` 0.361 (0.36), 5.1x |
| lha silesia-lh1 | 0.062 (0.08) | `new, one thread` 0.077 (0.08), 1.2x, `lha` 0.247 (0.25), 4.0x, `unar` 0.259 (0.26), 4.2x |
| lha small-lh5 | 0.057 (0.27) | `new, one thread` 0.153 (0.15), 2.7x, `lha` 0.346 (0.34), 6.1x, `unar` 0.311 (0.31), 5.5x, `7zz` 0.217 (0.22), 3.8x, `bsdtar` 0.217 (0.21), 3.8x |
| SDK 7z in 2 parts (.001) | 0.248 (0.96) | `new, one thread` 0.432 (0.67), 1.7x, `7zz` 0.748 (0.74), 3.0x, `unar` 1.133 (1.12), 4.6x |
| SDK zip in 4 parts (.001) | 0.177 (0.93) | `new, one thread` 0.460 (0.50), 2.6x, `7zz` 0.776 (0.77), 4.4x, `unar` 0.987 (0.98), 5.6x |
| SDK zip in 4 parts (.z01) | 0.174 (0.92) | `new, one thread` 0.459 (0.50), 2.6x, `7zz` 0.785 (0.78), 4.5x |
| SDK 7z (zstd) | 0.191 (0.81) | `new, one thread` 0.430 (0.49), 2.3x, `7zz-zstd` 0.618 (0.61), 3.2x, `7zz-zstd, one thread` 0.623 (0.62), 3.3x |
| SDK 7z (brotli) | 0.186 (0.85) | `new, one thread` 0.442 (0.54), 2.4x, `7zz-zstd` 0.587 (0.71), 3.1x, `7zz-zstd, one thread` 0.661 (0.65), 3.5x |
| SDK 7z (lz4) | 0.192 (0.81) | `new, one thread` 0.426 (0.48), 2.2x, `7zz-zstd` 0.552 (0.60), 2.9x, `7zz-zstd, one thread` 0.606 (0.60), 3.2x |
| tar sparse gnu | 0.071 (0.07) | `new, one thread` 0.066 (0.06), 0.9x, `gtar` 0.202 (0.20), 2.8x, `bsdtar` 0.096 (0.09), 1.3x, `7zz` 0.019 (0.02), 0.3x |
| tar sparse pax10 | 0.068 (0.06) | `new, one thread` 0.070 (0.06), 1.0x, `gtar` 0.198 (0.20), 2.9x, `bsdtar` 0.098 (0.10), 1.4x |
| tar sparse pax10-ok | 0.007 (0.01) | `new, one thread` 0.007 (0.01), 0.9x, `gtar` 0.003 (0.00), 0.4x, `bsdtar` 0.003 (0.00), 0.4x |
| pkg gzip | 0.012 (0.02) | `new, one thread` 0.013 (0.01), 1.1x, `pkgutil` 0.025 (0.02), 2.0x, `7zz (XAR only)` 0.016 (0.01), 1.3x |
| pkg latest-12 | 0.033 (0.04) | `new, one thread` 0.034 (0.03), 1.0x, `pkgutil` 0.049 (0.05), 1.5x, `7zz (XAR only)` 0.027 (0.03), 0.8x |
| pkg product-3 | 0.015 (0.02) | `new, one thread` 0.016 (0.02), 1.1x, `pkgutil` 0.037 (0.03), 2.5x, `7zz (XAR only)` 0.007 (0.01), 0.4x |
| pkg links | 0.009 (0.01) | `new, one thread` 0.008 (0.01), 1.0x, `pkgutil` 0.011 (0.01), 1.2x, `7zz (XAR only)` 0.005 (0.00), 0.6x |
| sfx 7z2606-x64.exe | 0.047 (0.07) | `new, one thread` 0.056 (0.06), 1.2x, `7zz` 0.051 (0.06), 1.1x |
| sfx elf-7z | 0.008 (0.01) | `new, one thread` 0.008 (0.01), 1.0x, `7zz` 0.005 (0.00), 0.6x |
| sfx macho-7z | 0.008 (0.01) | `new, one thread` 0.008 (0.01), 1.0x, `7zz` 0.005 (0.00), 0.6x |
| sfx elf-rar5 | 0.008 (0.01) | `new, one thread` 0.008 (0.01), 1.0x, `unrar` 0.004 (0.00), 0.4x, `unar` 0.008 (0.01), 1.0x |
| sfx rar5-linux.sfx | 0.007 (0.01) | `new, one thread` 0.007 (0.01), 0.9x, `unrar` 0.003 (0.00), 0.4x, `unar` 0.007 (0.01), 0.9x |
| tnef big | 0.016 (0.01) | `new, one thread` 0.016 (0.01), 1.0x, `tnef` 0.046 (0.04), 2.9x |
| tnef many | 0.045 (0.19) | `new, one thread` 0.116 (0.12), 2.6x, `tnef` 0.115 (0.11), 2.5x |
| tnef one | 0.007 (0.01) | `new, one thread` 0.007 (0.01), 1.0x, `tnef` 0.002 (0.00), 0.2x |
| cpt robsmovie | 0.009 (0.01) | `new, one thread` 0.009 (0.01), 1.0x, `unar` 0.013 (0.01), 1.5x |
| cpt dvorak | 0.008 (0.01) | `new, one thread` 0.007 (0.01), 1.0x, `unar` 0.007 (0.01), 0.9x |
| zip implode-8k-3-text-large | 0.048 (0.05) | `new, one thread` 0.046 (0.05), 1.0x, `unzip` 0.129 (0.13), 2.7x, `7zz` 0.119 (0.12), 2.5x, `unar` 0.142 (0.14), 3.0x |
| zip implode-8k-3-binary-large | 0.038 (0.04) | `new, one thread` 0.039 (0.04), 1.0x, `unzip` 0.114 (0.11), 3.0x, `7zz` 0.104 (0.10), 2.7x, `unar` 0.124 (0.12), 3.2x |
| zip implode-8k-3-text-small | 0.007 (0.01) | `new, one thread` 0.007 (0.01), 1.0x, `unzip` 0.002 (0.00), 0.3x, `7zz` 0.004 (0.00), 0.6x, `unar` 0.007 (0.00), 0.9x |
| zip shrink-text-large | 0.032 (0.03) | `new, one thread` 0.032 (0.03), 1.0x, `unzip` 0.200 (0.20), 6.2x, `7zz` 0.139 (0.14), 4.3x |
| zip reduce4-text-large | 0.054 (0.05) | `new, one thread` 0.054 (0.05), 1.0x |

- **Lost, all by launch time**: archives of a few KB against C tools that start in 2–5 ms (`tnef`, `unzip`, `7zz`, `unrar`, `tar`). A launch of `unwrap` is 7 ms (`RESULTS.md`, same night).
- `7zz` on a `.pkg` unwraps the XAR around the payloads and leaves them packed; on GNU's sparse tar it writes the holes as zeros (93 MB on disk for 20).
- `tar` and `gtar` keep no hole under 16 MiB; `unwrap` keeps every one, and is faster by a third.

## 2026-12-22: 1.4.0, against 1.3.2 and every other tool

Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4. Old: the released 1.3.2 (10). New: `mise run build --release` of
today's tree, 1.4.0 (11): cabinets, LHA, Debian and RPM packages, `ar`, split sets, 7z's Zstandard, Brotli and LZ4,
and read-ahead for archives not in the page cache. All sets, 10 runs (`rar4` 5,
`xcode` 3), two passes, on a quiet machine: `~/Scratch/unwrap-compare.noindex/2026-12-22-all/`, `-xcode/`. **No row was flagged**, so none was
re-run.

**Every tool now starts alike.** Until today `unwrap` expanded a fresh clone, which isn't in the page cache, while the others read the
original, which is: rows of single large archives were up to 70 ms too slow for both `unwrap`s. The clone is now read once first. `--cold` gives
every tool a fresh clone instead (below).

**`unwrap`, 1.3.2 against 1.4.0.** Mean ± σ seconds; instructions the minimum of 3 rounds; peak memory in MiB.

| Archive | 1.3.2 s | 1.4.0 s | Time | 1.3.2 instructions | 1.4.0 | Instructions | Peak memory |
|---|---:|---:|---:|---:|---:|---:|---:|
| SDK zip (ditto -c -k) | 0.191 ± 0.021 | 0.192 ± 0.020 | 0 | 6.96 G | 6.88 G | −1.1% | 54 → 45 |
| SDK zip (zip -ry) | 0.181 ± 0.015 | 0.176 ± 0.008 | −3% | 7 G | 7.04 G | +0.6% | 54 → 44 |
| SDK 7z | 0.253 ± 0.005 | 0.251 ± 0.007 | −1% | 8.71 G | 8.7 G | −0.1% | 85 → 76 |
| SDK aar | 0.175 ± 0.006 | 0.167 ± 0.006 | −5% | 7.01 G | 6.92 G | −1.3% | 139 → 124 |
| SDK cpgz | 0.162 ± 0.006 | 0.163 ± 0.006 | +1% | 6.72 G | 6.74 G | +0.3% | 73 → 65 |
| SDK tar | 0.166 ± 0.006 | 0.163 ± 0.007 | −2% | 6.5 G | 6.51 G | +0.2% | 74 → 64 |
| SDK tar.gz | 0.178 ± 0.005 | 0.174 ± 0.005 | −2% | 6.97 G | 6.87 G | −1.4% | 76 → 66 |
| SDK tar.bz2 | 0.177 ± 0.008 | 0.176 ± 0.006 | −1% | 10.2 G | 10.3 G | +1.0% | 292 → 284 |
| SDK tar.xz | 0.228 ± 0.004 | 0.224 ± 0.008 | −1% | 8.98 G | 8.98 G | 0 | 179 → 169 |
| SDK tar.lzma | 0.255 ± 0.006 | 0.261 ± 0.006 | +2% | 8.96 G | 8.93 G | −0.3% | 51 → 46 |
| SDK tar.lz4 | 0.176 ± 0.008 | 0.172 ± 0.009 | −2% | 7.01 G | 6.94 G | −1.0% | 91 → 106 |
| SDK tar.lzfse | 0.175 ± 0.011 | 0.167 ± 0.009 | −4% | 6.96 G | 6.95 G | −0.1% | 76 → 67 |
| SDK tar.Z | 0.222 ± 0.012 | 0.213 ± 0.007 | −4% | 7.93 G | 7.99 G | +0.8% | 46 → 42 |
| SDK tar.zst | 0.179 ± 0.012 | 0.164 ± 0.008 | −8% | 7.03 G | 6.99 G | −0.6% | 83 → 75 |
| SDK tar.br | 0.183 ± 0.010 | 0.170 ± 0.007 | −7% | 7.47 G | 7.42 G | −0.7% | 118 → 110 |
| SDK tar.lz (one member) | 0.263 ± 0.004 | 0.261 ± 0.006 | −1% | 8.96 G | 9.11 G | +1.7% | 50 → 47 |
| SDK tar.lz (16 MiB members) | 0.223 ± 0.010 | 0.214 ± 0.010 | −4% | 9.06 G | 9.26 G | +2.2% | 180 → 170 |
| SDK XAR (gzip) | 0.190 ± 0.009 | 0.193 ± 0.010 | +1% | 7.53 G | 7.58 G | +0.7% | 63 → 52 |
| big.7z | 0.910 ± 0.213 | 0.950 ± 0.131 | +4% | 112 G | 112 G | 0 | 805 → 814 |
| big.7z, verify | 0.376 ± 0.003 | 0.332 ± 0.006 | −12% | 108 G | 108 G | 0 | 54 → 71 |
| VTK RAR5 solid | 0.994 ± 0.046 | 1.000 ± 0.053 | +1% | 10.2 G | 10.3 G | +1.0% | 68 → 60 |
| sg2 RAR5, 7 volumes | 0.448 ± 0.106 | 0.455 ± 0.125 | +2% | 46.7 G | 46.8 G | +0.2% | 84 → 65 |
| RAR 2.9 howfar.rar | 0.976 ± 0.089 | 0.994 ± 0.142 | +2% | 45.5 G | 45.4 G | −0.2% | 208 → 197 |
| RAR 2.9 MITgcm_c67k.rar | 0.137 ± 0.020 | 0.130 ± 0.006 | −5% | 9.5 G | 9.51 G | +0.1% | 360 → 322 |
| RAR 2.9 S3.rar | 0.114 ± 0.009 | 0.109 ± 0.004 | −5% | 16 G | 16 G | 0 | 129 → 112 |
| RAR 2.9 code4bench.rar | 2.755 ± 0.050 | 2.725 ± 0.019 | −1% | 43 G | 43.6 G | +1.4% | 120 → 116 |
| StuffIt BirdFluWAVE.sitx | 0.320 ± 0.015 | 0.312 ± 0.011 | −2% | 4.67 G | 4.67 G | 0 | 41 → 41 |
| StuffIt iGlasses.sitx | 0.086 ± 0.005 | 0.089 ± 0.003 | +4% | 792 M | 789 M | −0.4% | 14 → 14 |
| StuffIt OrgPlus1.0.sit | 0.013 ± 0.000 | 0.010 ± 0.000 | −19% | 160 M | 145 M | −9.4% | 12 → 11 |
| StuffIt YellowView_2.1.2.sit | 0.016 ± 0.000 | 0.015 ± 0.000 | −7% | 337 M | 324 M | −3.9% | 11 → 11 |
| Xcode_27.3_Release_Candidate.xip | 11.353 ± 0.781 | 10.990 ± 1.008 | −3% | 1,420 G | 1,420 G | 0 | 1354 → 1342 |
| Xcode_27.3_Release_Candidate.aea | 8.316 ± 0.313 | 8.546 ± 0.772 | +3% | 1,030 G | 1,030 G | 0 | 1256 → 1237 |

- **Testing `big.7z` is 12% faster**: its LZMA2 blocks take every core (24 before; `NativeArchives/RESULTS.md`, "The sweeps behind the rules"), for 17 MiB more.
- Peak memory is down in nearly every row, by about the same 8–10 MiB (not looked into); MITgcm's by 38. `tar.lz4` takes 15 MiB more.

**Not in the page cache** (`--cold`, `2026-12-22-cold/`): as an archive just copied, or opened after a restart.

| Archive | 1.3.2 s | 1.4.0 s | Time | 1.3.2 instructions | 1.4.0 | Instructions | Peak memory |
|---|---:|---:|---:|---:|---:|---:|---:|
| SDK zip (ditto -c -k) | 0.181 ± 0.009 | 0.169 ± 0.006 | −7% | 6.89 G | 6.82 G | −1.0% | 54 → 45 |
| SDK zip (zip -ry) | 0.177 ± 0.010 | 0.167 ± 0.008 | −6% | 6.89 G | 6.82 G | −1.0% | 55 → 46 |
| SDK 7z | 0.251 ± 0.008 | 0.244 ± 0.010 | −3% | 8.56 G | 8.53 G | −0.4% | 84 → 76 |
| SDK XAR (gzip) | 0.191 ± 0.007 | 0.179 ± 0.004 | −6% | 7.39 G | 7.35 G | −0.5% | 61 → 52 |
| big.7z | 0.981 ± 0.252 | 0.964 ± 0.177 | −2% | 112 G | 112 G | 0 | 805 → 814 |
| big.7z, verify | 0.368 ± 0.007 | 0.325 ± 0.003 | −12% | 108 G | 108 G | 0 | 54 → 72 |
| VTK RAR5 solid | 1.120 ± 0.096 | 1.014 ± 0.098 | −10% | 10.3 G | 10.3 G | 0 | 69 → 60 |
| sg2 RAR5, 7 volumes | 1.234 ± 0.033 | 0.763 ± 0.014 | −38% | 48.2 G | 47.8 G | −0.8% | 83 → 65 |
| StuffIt OrgPlus1.0.sit | 0.013 ± 0.001 | 0.011 ± 0.000 | −17% | 157 M | 142 M | −9.6% | 12 → 12 |

One 146 MB entry, 8 runs: stored ZIP 0.263 → 0.040, stored 7z 0.261 → 0.041, deflated ZIP 0.249 → 0.144. Mapped readers took a page fault at a
time; they now ask for what's ahead (`Disk/RESULTS.md`, `~/Scratch/new-formats-plans-2026-12-22.noindex/COLD-report.md`).

**1.4.0 against every other tool.** Mean seconds, and how many times 1.4.0's. "One thread" is `unwrap extract` with one decoder and one writer, for
the tools that use one.

| Archive | `unwrap` | One thread | Others |
|---|---:|---:|---|
| SDK zip (zip -ry) | 0.176 | – | `ditto` 1.639 (9.3×), `unzip` 1.072 (6.1×) |
| SDK 7z | 0.251 | – | `7zz` 0.775 (3.1×) |
| SDK aar | 0.167 | – | `aa` 1.032 (6.2×) |
| SDK tar | 0.163 | – | `bsdtar` 1.603 (9.8×) |
| SDK tar.gz | 0.174 | – | `bsdtar` 1.641 (9.4×) |
| SDK tar.bz2 | 0.176 | – | `bsdtar` 2.660 (15.1×) |
| SDK tar.xz | 0.224 | – | `bsdtar` 1.962 (8.8×) |
| SDK tar.zst | 0.164 | – | `zstd+bsdtar` 1.638 (10.0×) |
| SDK tar.br | 0.170 | – | `brotli+bsdtar` 1.663 (9.8×) |
| SDK tar.lz (one member) | 0.261 | – | `xz+bsdtar` 1.631 (6.3×) |
| SDK tar.lz (16 MiB members) | 0.214 | – | `xz+bsdtar` 1.628 (7.6×) |
| SDK XAR (gzip) | 0.193 | – | `xar` 1.437 (7.4×) |
| big.7z | 0.950 | – | `7zz` 1.274 (1.3×) |
| big.7z, verify | 0.332 | – | `7zz` 0.558 (1.7×) |
| VTK RAR5 solid | 1.000 | – | `unrar` 1.288 (1.3×), `unar` 4.006 (4.0×) |
| sg2 RAR5, 7 volumes | 0.455 | – | `unrar` 7.559 (16.6×), `unar` 12.120 (26.6×) |
| RAR 2.9 howfar.rar | 0.994 | – | `unrar` 6.079 (6.1×), `7zz` 5.471 (5.5×), `unar` 9.158 (9.2×) |
| RAR 2.9 MITgcm_c67k.rar | 0.130 | – | `unrar` 1.446 (11.2×), `7zz` 1.214 (9.4×), `unar` 2.089 (16.1×) |
| RAR 2.9 S3.rar | 0.109 | – | `unrar` 2.292 (21.1×), `7zz` 1.841 (17.0×), `unar` 2.670 (24.6×) |
| RAR 2.9 code4bench.rar | 2.725 | – | `unrar` 7.952 (2.9×), `7zz` 8.075 (3.0×), `unar` 12.796 (4.7×) |
| StuffIt BirdFluWAVE.sitx | 0.312 | – | `unar` 1.047 (3.4×) |
| StuffIt iGlasses.sitx | 0.089 | – | `unar` 0.137 (1.5×) |
| StuffIt OrgPlus1.0.sit | 0.010 | – | `unar` 0.020 (1.9×) |
| StuffIt YellowView_2.1.2.sit | 0.015 | – | `unar` 0.056 (3.7×) |
| deb golang-1.22-src | 0.303 | 0.814 | `dpkg-deb` 1.004 (3.3×) |
| deb linux-headers-6.8.0-31 | 0.429 | 1.050 | `dpkg-deb` 1.438 (3.4×) |
| deb perl-modules-5.36 | 0.096 | 0.115 | `dpkg-deb` 0.162 (1.7×) |
| rpm git-core | 0.025 | 0.025 | `rpm2cpio+bsdcpio` 0.151 (6.0×), `bsdtar` 0.038 (1.5×) |
| cab lzx | 0.134 | 0.132 | `7zz` 0.206 (1.5×), `cabextract` 0.307 (2.3×), `unar` 0.448 (3.4×), `bsdtar` 0.406 (3.0×) |
| cab mszip | 0.096 | 0.096 | `7zz` 0.261 (2.7×), `cabextract` 0.258 (2.7×), `unar` 0.129 (1.3×), `bsdtar` 0.132 (1.4×) |
| cab small-10000 | 0.203 | 0.574 | `7zz` 0.699 (3.4×), `cabextract` 0.875 (4.3×), `unar` 0.844 (4.2×), `bsdtar` 0.744 (3.7×) |
| cab folders | 0.014 | 0.032 | `7zz` 0.065 (4.7×), `cabextract` 0.086 (6.2×), `unar` 0.083 (6.0×), `bsdtar` 0.083 (6.0×) |
| cab Aug2009_d3dcsx_42_x86 | 0.018 | 0.018 | `7zz` 0.027 (1.5×), `cabextract` 0.023 (1.3×), `unar` 0.018 (1.0×), `bsdtar` 0.014 (0.8×) |
| lha silesia-lh5 | 0.079 | 0.112 | `lha` 1.164 (14.8×), `unar` 0.684 (8.7×), `7zz` 0.462 (5.9×), `bsdtar` 0.398 (5.1×) |
| lha silesia-lh7 | 0.073 | 0.099 | `lha` 1.054 (14.5×), `unar` 0.671 (9.2×), `7zz` 0.450 (6.2×), `bsdtar` 0.352 (4.9×) |
| lha silesia-lh1 | 0.064 | 0.077 | `lha` 0.250 (3.9×), `unar` 0.266 (4.2×) |
| lha small-lh5 | 0.051 | 0.149 | `lha` 0.332 (6.5×), `unar` 0.291 (5.7×), `7zz` 0.206 (4.0×), `bsdtar` 0.217 (4.2×) |
| SDK 7z in 2 parts (.001) | 0.241 | 0.425 | `7zz` 0.755 (3.1×), `unar` 1.110 (4.6×) |
| SDK zip in 4 parts (.001) | 0.160 | 0.470 | `7zz` 0.725 (4.5×), `unar` 1.009 (6.3×) |
| SDK zip in 4 parts (.z01) | 0.163 | 0.449 | `7zz` 0.751 (4.6×) |
| SDK 7z (zstd) | 0.171 | 0.419 | `7zz-zstd` 0.572 (3.3×), `7zz-zstd, one thread` 0.595 (3.5×) |
| SDK 7z (brotli) | 0.165 | 0.421 | `7zz-zstd` 0.563 (3.4×), `7zz-zstd, one thread` 0.650 (3.9×) |
| SDK 7z (lz4) | 0.167 | 0.418 | `7zz-zstd` 0.558 (3.4×), `7zz-zstd, one thread` 0.581 (3.5×) |
| Xcode_27.3_Release_Candidate.xip | 10.990 | – | `xip` 49.638 (4.5×) |

- **`unwrap` is first in every row but one**: a 3 MB cabinet, where `bsdtar` takes 14 ms to its 18 (and `unar` ties). It's start-up: `unwrap` spends
  about 21 M cycles before it opens anything, most of it Foundation and argument-parser
  (`NativeArchives/ARCHITECTURE.md`, "The argument-parser branch").
- On one thread it's first against every tool on one thread, but for that row.

## 2026-12-19: archive inspection, the selection followups, and the `.aea`'s mapping, against 1.2.1 and every other tool

M3 Ultra (24P+8E, 256 GB), macOS 27.3 (26C62). Old: the released 1.2.1 (7) (SHA-256 7c1c40e1…). New: `mise run build
--release` of today's tree (Info.plist still 1.2.1 (7)). It adds the `cat`/`list`/`test`/`extract -- SELECTORS`
subcommands, the selection followups, and NativeAEA's mapped
segments with three times the decoders' buffers for readers (`NativeAEA/RESULTS.md`, 2026-12-19). All six sets, 10 runs
(`rar4` 5, `xcode` 3), two passes: `~/Scratch/unwrap-compare.noindex/2026-12-19-0611/`. Load 2.3 at the start.
Five rows were flagged and re-run: four with 20 runs and 5 counting rounds (`2026-12-19-0703/`), and the `.aea` with
8 runs (`2026-12-19-0706/`).

The `.aea` was real: +10% in the re-run. An A/B on one binary put it on the mapping, which cost 8.5% against
positioned reads. Asking `MADV_WILLNEED` over each segment before decoding it removed the cost (`NativeAEA/RESULTS.md`,
"Later the same day"). The row below is that build, 8 runs (`2026-12-19-0742/`).

**`unwrap`, 1.2.1 against new.** Mean ± σ seconds (hyperfine); instructions are the minimum over `compare-runs`' rounds.
Peak memory is within 3% except where noted.

| Archive | 1.2.1 s | new s | Time | 1.2.1 instructions | new | Instructions |
|---|---:|---:|---:|---:|---:|---:|
| SDK zip (`ditto`), re-run | 0.181 ± 0.008 | 0.184 ± 0.007 | +2% | 6.89 G | 6.94 G | +0.7% |
| SDK zip (`zip -ry`) | 0.215 ± 0.043 | 0.201 ± 0.035 | −6% | 7.32 G | 7.12 G | −2.7% |
| SDK 7z, re-run | 0.259 ± 0.006 | 0.259 ± 0.005 | 0 | 8.77 G | 8.77 G | 0 |
| SDK aar | 0.322 ± 0.173 | 0.300 ± 0.118 | −7% | 7.09 G | 7.04 G | −0.7% |
| SDK cpgz | 0.165 ± 0.013 | 0.160 ± 0.005 | −3% | 6.86 G | 6.83 G | −0.4% |
| SDK tar | 0.169 ± 0.010 | 0.164 ± 0.010 | −3% | 6.59 G | 6.59 G | 0 |
| SDK tar.gz | 0.179 ± 0.013 | 0.171 ± 0.006 | −5% | 6.94 G | 6.80 G | −2.0% |
| SDK tar.bz2 | 0.181 ± 0.012 | 0.175 ± 0.011 | −3% | 10.3 G | 10.2 G | −1.0% |
| SDK tar.xz | 0.235 ± 0.013 | 0.223 ± 0.008 | −5% | 9.09 G | 8.90 G | −2.1% |
| SDK tar.lzma | 0.256 ± 0.007 | 0.256 ± 0.005 | 0 | 8.79 G | 8.96 G | +1.9% |
| SDK tar.lz4 | 0.180 ± 0.012 | 0.178 ± 0.014 | −1% | 7.10 G | 6.96 G | −2.0% |
| SDK tar.lzfse | 0.178 ± 0.014 | 0.183 ± 0.027 | +3% | 7.12 G | 7.10 G | −0.3% |
| SDK tar.Z | 0.216 ± 0.007 | 0.214 ± 0.007 | −1% | 8.19 G | 7.97 G | −2.7% |
| SDK tar.zst, re-run | 0.185 ± 0.013 | 0.191 ± 0.012 | +3% | 6.95 G | 7.04 G | +1.3% |
| SDK tar.br | 0.180 ± 0.009 | 0.178 ± 0.013 | −2% | 7.66 G | 7.56 G | −1.3% |
| SDK tar.lz (one member) | 0.260 ± 0.005 | 0.260 ± 0.005 | 0 | 9.43 G | 9.02 G | −4.3% |
| SDK tar.lz (16 MiB members) | 0.219 ± 0.010 | 0.217 ± 0.010 | −1% | 9.14 G | 9.21 G | +0.8% |
| SDK XAR (gzip) | 0.208 ± 0.013 | 0.210 ± 0.010 | +1% | 7.68 G | 7.84 G | +2.1% |
| big.7z | 0.814 ± 0.054 | 0.807 ± 0.043 | −1% | 111 G | 111 G | 0 |
| big.7z, verify (`-t`) | 7.482 ± 0.009 | 0.362 ± 0.002 | **−95%** | 108 G | 108 G | 0 |
| VTK RAR5 solid | 0.989 ± 0.019 | 0.986 ± 0.010 | 0 | 10.2 G | 10.2 G | 0 |
| sg2 RAR5, 7 volumes | 1.222 ± 0.058 | 1.223 ± 0.054 | 0 | 48.1 G | 48.0 G | −0.2% |
| howfar, RAR 2.9 | 1.475 ± 0.125 | 1.309 ± 0.159 | −11% | 48.0 G | 47.4 G | −1.2% |
| MITgcm, RAR 2.9 | 0.144 ± 0.004 | 0.147 ± 0.005 | +2% | 9.54 G | 9.62 G | +0.8% |
| S3, RAR 2.9 PPMd | 0.194 ± 0.004 | 0.192 ± 0.004 | −1% | 16.1 G | 16.1 G | 0 |
| code4bench, RAR 2.9 | 2.970 ± 0.015 | 2.997 ± 0.039 | +1% | 42.7 G | 42.7 G | 0 |
| BirdFluWAVE.sitx | 0.317 ± 0.006 | 0.320 ± 0.004 | +1% | 4.67 G | 4.68 G | +0.2% |
| iGlasses.sitx | 0.080 ± 0.000 | 0.081 ± 0.001 | +1% | 779 M | 787 M | +1.0% |
| OrgPlus1.0.sit, re-run | 0.012 ± 0.001 | 0.012 ± 0.001 | +3% | 148 M | 155 M | +4.7% |
| YellowView_2.1.2.sit | 0.015 ± 0.000 | 0.016 ± 0.000 | +4% | 324 M | 331 M | +2.2% |
| Xcode 27.3 RC `.xip` | 10.35 ± 0.69 | 10.17 ± 0.41 | −2% | 1,400 G | 1,410 G | +0.7% |
| Xcode 27.3 RC `.aea`, with `willNeed` | 8.66 ± 0.36 | 8.24 ± 0.56 | **−5%** | 1,020 G | 1,020 G | 0 |

- **The `.aea` is 5% faster than 1.2.1 and peaks at 1,256 MiB instead of 1,464** (−14%). Before the `willNeed` fix
  the mapping made it 8.5–10% slower.
- **OrgPlus1.0.sit runs 7 M more instructions** (+4.7%, repeated with 5 rounds) in an 11 ms process, within σ in
  time. YellowView is +2.2% (7 M). Both are classic StuffIt; NativeStuffIt changed for the stream-count work
  (followups item 15). Small enough to leave, noted for the next StuffIt pass.
- **`code4bench` peaks at 116 MiB instead of 100** (the RAR 2.9 decoder's buffers, unchanged code; it was 100 → 100 on
  2026-12-18): one run's peak, not repeated.
- Every other row is within ±7% and its σ, with instructions within ±2.7%. The `SDK aar` row's σ (0.17 s) is one
  slow run on each side.

**The README's tables, new `unwrap` against each format's usual tool.** Mean seconds (hyperfine); in brackets, the
other tool's time over `unwrap`'s. Rows as in the run above; the re-run rows from the re-runs.

| Archive | `unwrap` s | Others s |
|---|---:|---|
| SDK zip (`zip -ry`) | 0.20 | `ditto -x -k` 2.63 (13.1×), `unzip` 1.59 (7.9×) |
| … 7z | 0.27 | `7zz x -snld20` 1.81 (6.7×; σ 1.56 s, one 5 s run) |
| … aar | 0.30 | `aa extract` 1.43 (4.8×; 12.7 s CPU) |
| … tar / tar.gz / tar.bz2 / tar.xz | 0.16 / 0.17 / 0.18 / 0.22 | `bsdtar -xf` 1.50 / 1.55 / 2.48 / 1.87 (9.2× / 9.1× / 14.2× / 8.4×) |
| … tar.zst | 0.18 | `zstd -dc \| bsdtar -xf -` 1.58 (8.6×) |
| … tar.br | 0.18 | `brotli -dc \| bsdtar -xf -` 1.62 (9.1×) |
| … tar.lz (one member / 16 MiB members) | 0.26 / 0.22 | `xz --format=lzip -dc \| bsdtar -xf -` 1.57 / 1.58 (6.0× / 7.3×) |
| … XAR (gzip) | 0.21 | `xar -xf` 1.33 (6.3×) |
| big.7z | 0.81 | `7zz x` 1.00 (1.2×) |
| … verified (`-t`) | 0.36 | `7zz t` 0.56 (1.6×) |
| VTK RAR5 solid | 0.99 | `unrar x` 1.17 (1.2×), `unar` 3.62 (3.7×) |
| sg2 RAR5, 7 volumes | 1.22 | `unrar x` 7.37 (6.0×), `unar` 11.61 (9.5×) |
| howfar, RAR 2.9 | 1.31 | `unrar x` 5.81 (4.4×), `7zz x` 5.21 (4.0×), `unar` 8.76 (6.7×) |
| MITgcm, RAR 2.9 | 0.15 | `unrar x` 1.39 (9.5×), `7zz x` 1.13 (7.7×), `unar` 2.00 (13.6×) |
| S3, RAR 2.9 PPMd | 0.19 | `unrar x` 2.22 (11.6×), `7zz x` 1.79 (9.3×), `unar` 2.55 (13.3×) |
| code4bench, RAR 2.9 | 3.00 | `unrar x` 7.53 (2.5×), `7zz x` 7.46 (2.5×), `unar` 12.01 (4.0×) |
| BirdFluWAVE.sitx / iGlasses.sitx | 0.32 / 0.08 | `unar` 1.00 / 0.13 (3.1× / 1.6×) |
| OrgPlus1.0.sit / YellowView_2.1.2.sit | 0.011 / 0.016 | `unar` 0.019 / 0.056 (1.6× / 3.5×) |
| Xcode 27.3 RC `.xip` | 10.17 | `xip --expand` 47.5 (4.7×; 186 s CPU) |

The other tools' SDK rows ran slower than on 2026-12-18 (`ditto` 2.63 against 1.63 s, `aa` 1.43 against 1.06,
`7zz` 1.81 against 0.76), with `fseventsd` and Spotlight busy during the first sets. The `unwrap` rows didn't move,
so the ratios above run high: the 2026-12-18 ratios are the steadier figures.

## 2026-12-18: the passes spread and split 7z verification, against 1.2.1 and every other tool

M3 Ultra (24P+8E, 256 GB), macOS 27.3 (26C62). Old: the released 1.2.1 (7) (`/Applications/Unwrap.app`'s helper,
SHA-256 7c1c40e1…). New: `mise run build --release` of today's tree (Info.plist still 1.2.1 (7); SHA-256 7251bb88…),
with Disk's passes spread at their own width (`Disk/RESULTS.md`) and 7z verification split into LZMA2 runs
(`Native7z/RESULTS.md`), both 2026-12-18. All six sets, 10 runs (`rar4` 5, `xcode` 3), two passes; load 3.3 at the
start, 7.5 at the end: `~/Scratch/unwrap-compare.noindex/2026-12-18-later/`. Nothing flagged, so no re-runs. The new
row, `big.7z, verify`, times `unwrap -t` against `7zz t`. Tools as on 2026-12-17. (A run earlier the same day, before
the verification change, is in `2026-12-18/`: `.xip` 10.96 → 10.72 s, the rest the same within noise.)

**`unwrap`, 1.2.1 against new.** Mean ± σ seconds (hyperfine); instructions are the minimum over `compare-runs`'
rounds (3, Xcode 1). Peak memory is within 3% except where noted; CPU time within 5%.

| Archive | 1.2.1 s | new s | Time | 1.2.1 instructions | new | Instructions |
|---|---:|---:|---:|---:|---:|---:|
| SDK zip (`ditto`) | 0.194 ± 0.014 | 0.192 ± 0.013 | −1% | 7.19 G | 7.18 G | 0 |
| SDK zip (`zip -ry`) | 0.188 ± 0.016 | 0.187 ± 0.012 | 0 | 6.99 G | 7.07 G | +1.1% |
| SDK 7z | 0.261 ± 0.012 | 0.254 ± 0.009 | −3% | 8.61 G | 8.55 G | −0.7% |
| SDK aar | 0.169 ± 0.012 | 0.173 ± 0.009 | +2% | 6.95 G | 6.93 G | −0.3% |
| SDK cpgz | 0.158 ± 0.008 | 0.159 ± 0.009 | +1% | 6.77 G | 6.74 G | −0.4% |
| SDK tar | 0.178 ± 0.027 | 0.168 ± 0.016 | −6% | 6.63 G | 6.64 G | +0.2% |
| SDK tar.gz | 0.165 ± 0.011 | 0.173 ± 0.011 | +5% | 6.98 G | 6.94 G | −0.6% |
| SDK tar.bz2 | 0.165 ± 0.006 | 0.167 ± 0.017 | +1% | 10.2 G | 10.2 G | 0 |
| SDK tar.xz | 0.217 ± 0.013 | 0.220 ± 0.012 | +1% | 8.97 G | 8.92 G | −0.6% |
| SDK tar.lzma | 0.254 ± 0.004 | 0.258 ± 0.005 | +2% | 8.97 G | 9.00 G | +0.3% |
| SDK tar.lz4 | 0.165 ± 0.009 | 0.162 ± 0.011 | −2% | 6.90 G | 6.90 G | 0 |
| SDK tar.lzfse | 0.166 ± 0.010 | 0.164 ± 0.012 | −2% | 7.13 G | 7.08 G | −0.7% |
| SDK tar.Z | 0.214 ± 0.011 | 0.217 ± 0.014 | +1% | 8.10 G | 8.09 G | −0.1% |
| SDK tar.zst | 0.184 ± 0.018 | 0.186 ± 0.029 | +1% | 7.02 G | 7.09 G | +1.0% |
| SDK tar.br | 0.174 ± 0.013 | 0.165 ± 0.015 | −5% | 7.46 G | 7.47 G | +0.1% |
| SDK tar.lz (one member) | 0.264 ± 0.009 | 0.256 ± 0.005 | −3% | 9.02 G | 8.98 G | −0.4% |
| SDK tar.lz (16 MiB members) | 0.200 ± 0.007 | 0.200 ± 0.007 | 0 | 9.09 G | 9.08 G | −0.1% |
| SDK XAR (gzip) | 0.194 ± 0.013 | 0.192 ± 0.016 | −1% | 7.43 G | 7.51 G | +1.1% |
| big.7z | 0.804 ± 0.064 | 0.802 ± 0.040 | 0 | 111 G | 111 G | 0 |
| big.7z, verify (`-t`) | 7.606 ± 0.089 | 0.364 ± 0.003 | **−95%** | 108 G | 108 G | 0 |
| VTK RAR5 solid | 1.062 ± 0.064 | 1.024 ± 0.017 | −4% | 10.2 G | 10.2 G | 0 |
| sg2 RAR5, 7 volumes | 1.211 ± 0.021 | 1.207 ± 0.012 | 0 | 48.1 G | 48.1 G | 0 |
| howfar, RAR 2.9 | 1.394 ± 0.266 | 1.197 ± 0.259 | −14% | 48.3 G | 46.4 G | −3.9% |
| MITgcm, RAR 2.9 | 0.159 ± 0.016 | 0.161 ± 0.008 | +1% | 9.66 G | 9.76 G | +1.0% |
| S3, RAR 2.9 PPMd | 0.206 ± 0.028 | 0.192 ± 0.004 | −7% | 16.2 G | 16.2 G | 0 |
| code4bench, RAR 2.9 | 3.011 ± 0.066 | 3.042 ± 0.108 | +1% | 42.7 G | 42.7 G | 0 |
| BirdFluWAVE.sitx | 0.322 ± 0.006 | 0.323 ± 0.004 | 0 | 4.67 G | 4.68 G | +0.2% |
| iGlasses.sitx | 0.081 ± 0.001 | 0.081 ± 0.001 | 0 | 782 M | 783 M | +0.1% |
| OrgPlus1.0.sit | 0.012 ± 0.000 | 0.012 ± 0.000 | +1% | 148 M | 149 M | +0.7% |
| YellowView_2.1.2.sit | 0.016 ± 0.001 | 0.017 ± 0.001 | +4% | 326 M | 327 M | +0.3% |
| Xcode 27.3 RC `.xip` | 11.53 ± 0.43 | 11.21 ± 0.87 | −3% | 1,440 G | 1,440 G | 0 |
| Xcode 27.3 RC `.aea` | 8.82 ± 0.24 | 8.80 ± 0.54 | 0 | 1,040 G | 1,040 G | 0 |

- **Verifying big.7z: 7.61 → 0.36 s** for the same instructions (CPU 7.60 → 8.44 s across 25 threads), and peak
  memory 5.1 → 54 MiB (a 1 MiB buffer and a decoder per worker). It's now 1.5× `7zz t`.
- **The `.xip` is back below 1.2.1**, by 0.32 s here (σ 0.87 s; the earlier run's 10.72 s had σ 0.50). Yesterday's
  new build took 13.98 s.
- **howfar flips again**, now new 14% faster with 3.9% fewer instructions (σ 0.26 s for both): the noise documented
  in `RESULTS.md`, 2026-12-18.
- Every other row is within ±7% and its σ, with instructions within ±1.1%.

**The README's tables, new `unwrap` against each format's usual tool.** Mean seconds (hyperfine); in brackets, the
other tool's time over `unwrap`'s.

| Archive | Written | `unwrap` s | Others s |
|---|---:|---:|---|
| SDK zip (`zip -ry`, 19.4 MB) | 91 MB | 0.19 | `ditto -x -k` 1.63 (8.7×), `unzip` 1.07 (5.7×) |
| … 7z | | 0.25 | `7zz x -snld20` 0.76 (3.0×) |
| … aar | | 0.17 | `aa extract` 1.06 (6.1×; 13.6 s CPU) |
| … tar / tar.gz / tar.bz2 / tar.xz | | 0.17 / 0.17 / 0.17 / 0.22 | `bsdtar -xf` 1.58 / 1.60 / 2.52 / 1.94 (9.4× / 9.2× / 15.1× / 8.8×) |
| … tar.zst | | 0.19 | `zstd -dc \| bsdtar -xf -` 1.66 (8.9×) |
| … tar.br (9.8 MB) | | 0.17 | `brotli -dc \| bsdtar -xf -` 1.65 (10.0×) |
| … tar.lz (8.9 MB, one member) | | 0.26 | `xz --format=lzip -dc \| bsdtar -xf -` 1.60 (6.2×) |
| … tar.lz (9.1 MB, 16 MiB members) | | 0.20 | the same, 1.65 (8.2×) |
| … XAR (17.9 MB, `xar -cf`, gzip) | | 0.19 | `xar -xf` 1.40 (7.3×) |
| big.7z (54 MB) | 4.8 GB | 0.80 | `7zz x` 1.01 (1.3×) |
| … verified (`-t`) | | 0.36 | `7zz t` 0.56 (1.5×) |
| VTK RAR5 solid (189 MB) | 1.78 GB | 1.02 | `unrar x` 1.26 (1.2×), `unar` 3.84 (3.7×) |
| sg2 RAR5, 7 volumes (640 MB) | 2.66 GB | 1.21 | `unrar x` 7.49 (6.2×), `unar` 11.74 (9.7×) |
| howfar, RAR 2.9 (266 MB, 29,210 items) | 945 MB | 1.20 | `unrar x` 5.88 (4.9×), `7zz x` 5.22 (4.4×), `unar` 8.73 (7.3×) |
| MITgcm, RAR 2.9 (99 MB, 3,720 items) | 298 MB | 0.16 | `unrar x` 1.42 (8.8×), `7zz x` 1.17 (7.3×), `unar` 2.08 (12.9×) |
| S3, RAR 2.9 PPMd (101 MB, 3,922 items) | 156 MB | 0.19 | `unrar x` 2.25 (11.7×), `7zz x` 1.80 (9.4×), `unar` 2.61 (13.6×) |
| code4bench, RAR 2.9 (636 MB, 13 items) | 6.86 GB | 3.04 | `unrar x` 7.61 (2.5×), `7zz x` 7.65 (2.5×), `unar` 12.29 (4.0×) |
| BirdFluWAVE.sitx (6.8 MB, 20 items) | 10.8 MB | 0.32 | `unar` 1.01 (3.1×) |
| iGlasses.sitx (861 KB, 56 items) | 2.6 MB | 0.08 | `unar` 0.13 (1.6×) |
| OrgPlus1.0.sit, classic (491 KB, 19 items) | 1.5 MB | 0.012 | `unar` 0.020 (1.7×) |
| YellowView_2.1.2.sit, StuffIt 5 (543 KB, 12 items) | 1.3 MB | 0.017 | `unar` 0.056 (3.3×) |
| Xcode 27.3 RC `.xip` | 9.57 GB | 11.21 | `xip --expand` 48.94 (4.4×) |
| Xcode 27.3 RC `.aea` | 10.43 GB | 8.80 | |

The small StuffIt rows are about 40% launch: `unwrap` needs about 5.5 ms before it reads an archive (`RESULTS.md`,
2026-12-18, splits it).

## 2026-12-17: today's tree against 1.2.1, and every other tool again

M3 Ultra (24P+8E, 256 GB), macOS 27.3 (26C62). Old: the released 1.2.1 (7) (`/Applications/Unwrap.app`'s helper,
SHA-256 7c1c40e1…). New: `mise run build --release` of today's tree (Info.plist still 1.2.1 (7); SHA-256 15fb6343…).
First run of `Scripts/compare-cli` (all six sets, 10 runs, `rar4` 5, `xcode` 3; load 2.3 at the start, 7.6 at the
end; one hyperfine pass per section: the two-pass order came after it): `~/Scratch/unwrap-compare.noindex/2026-12-17/`.
It flagged 12 rows, re-run with the two-pass script: the SDK rows, howfar and sg2 with 20 runs (load 3–6;
`2026-12-17-recheck/`, `2026-12-17-sg2/`), Xcode's with 4 (load 4.6–8.4; `2026-12-17-xcode/`). The table takes the
re-run's numbers for those rows (marked †). Tools: hyperfine 2.0.0, 7-Zip 26.06, UnRAR 7.30 beta 2, unar 1.10.7,
bsdtar 3.5.3 (libarchive 3.7.4), xz 5.8.5, zstd 1.6.0, brotli 1.2.1, xar 1.8dev, and macOS 27.3's `ditto`, `unzip`,
`aa`, `xip`.

**`unwrap`, 1.2.1 against new.** Mean ± σ seconds (hyperfine); instructions are the minimum over `compare-runs`'
rounds (3, Xcode 1). Peak memory is within 3% everywhere (`summary.md`) and CPU time within 3% except where noted.

| Archive | 1.2.1 s | new s | Time | 1.2.1 instructions | new | Instructions |
|---|---:|---:|---:|---:|---:|---:|
| SDK zip (`ditto`) † | 0.189 ± 0.012 | 0.188 ± 0.012 | −1% | 7.24 G | 7.06 G | −2.5% |
| SDK zip (`zip -ry`) | 0.243 ± 0.023 | 0.229 ± 0.023 | −6% | 7.45 G | 7.24 G | −2.8% |
| SDK 7z † | 0.267 ± 0.009 | 0.271 ± 0.011 | +2% | 9.15 G | 9.04 G | −1.2% |
| SDK aar | 0.202 ± 0.016 | 0.207 ± 0.015 | +2% | 7.29 G | 7.26 G | −0.4% |
| SDK cpgz | 0.196 ± 0.014 | 0.196 ± 0.011 | 0 | 7.15 G | 7.19 G | +0.6% |
| SDK tar | 0.196 ± 0.015 | 0.193 ± 0.011 | −2% | 7.13 G | 7.01 G | −1.7% |
| SDK tar.gz † | 0.184 ± 0.014 | 0.183 ± 0.008 | 0 | 7.03 G | 7.12 G | +1.3% |
| SDK tar.bz2 † | 0.194 ± 0.016 | 0.190 ± 0.015 | −2% | 10.3 G | 10.5 G | +1.9% |
| SDK tar.xz | 0.265 ± 0.018 | 0.266 ± 0.025 | 0 | 9.57 G | 9.30 G | −2.8% |
| SDK tar.lzma † | 0.263 ± 0.010 | 0.262 ± 0.009 | 0 | 9.31 G | 9.12 G | −2.0% |
| SDK tar.lz4 | 0.200 ± 0.019 | 0.200 ± 0.017 | 0 | 7.47 G | 7.18 G | −3.9% |
| SDK tar.lzfse † | 0.185 ± 0.020 | 0.182 ± 0.015 | −2% | 7.27 G | 7.25 G | −0.3% |
| SDK tar.Z | 0.239 ± 0.014 | 0.237 ± 0.011 | −1% | 8.38 G | 8.53 G | +1.8% |
| SDK tar.zst † | 0.196 ± 0.016 | 0.194 ± 0.016 | −1% | 7.25 G | 7.43 G | +2.5% |
| SDK tar.br | 0.200 ± 0.011 | 0.206 ± 0.013 | +3% | 7.89 G | 7.77 G | −1.5% |
| SDK tar.lz (one member) † | 0.261 ± 0.008 | 0.260 ± 0.004 | 0 | 9.18 G | 9.27 G | +1.0% |
| SDK tar.lz (16 MiB members) | 0.259 ± 0.019 | 0.259 ± 0.016 | 0 | 9.64 G | 9.57 G | −0.7% |
| SDK XAR (gzip) | 0.235 ± 0.013 | 0.238 ± 0.017 | +1% | 7.99 G | 7.98 G | −0.1% |
| big.7z | 0.840 ± 0.062 | 0.812 ± 0.006 | −3% | 111 G | 111 G | 0 |
| VTK RAR5 solid | 1.016 ± 0.018 | 1.014 ± 0.015 | 0 | 10.2 G | 10.2 G | 0 |
| sg2 RAR5, 7 volumes † | 1.214 ± 0.023 | 1.223 ± 0.011 | +1% | 48.1 G | 48.1 G | 0 |
| howfar, RAR 2.9 † | 1.657 ± 0.122 | 1.637 ± 0.124 | −1% | 49.8 G | 55.2 G | **+10.8%** |
| MITgcm, RAR 2.9 | 0.158 ± 0.006 | 0.149 ± 0.010 | −6% | 9.60 G | 9.68 G | +0.8% |
| S3, RAR 2.9 PPMd | 0.198 ± 0.004 | 0.199 ± 0.007 | 0 | 16.3 G | 16.4 G | +0.6% |
| code4bench, RAR 2.9 | 2.967 ± 0.019 | 2.974 ± 0.013 | 0 | 42.7 G | 42.7 G | 0 |
| BirdFluWAVE.sitx | 0.324 ± 0.008 | 0.318 ± 0.002 | −2% | 4.67 G | 4.68 G | +0.2% |
| iGlasses.sitx | 0.081 ± 0.001 | 0.081 ± 0.000 | 0 | 781 M | 783 M | +0.3% |
| OrgPlus1.0.sit | 0.012 ± 0.001 | 0.012 ± 0.002 | +1% | 148 M | 149 M | +0.7% |
| YellowView_2.1.2.sit | 0.016 ± 0.001 | 0.016 ± 0.001 | +2% | 326 M | 326 M | 0 |
| Xcode 27.3 RC `.xip` † | 11.49 ± 0.54 | 13.98 ± 0.42 | **+22%** | 1,440 G | 1,440 G | 0 |
| Xcode 27.3 RC `.aea` † | 9.03 ± 0.32 | 8.87 ± 0.12 | −2% | 1,040 G | 1,040 G | 0 |

**One regression: the `.xip`, +2.5 s, in Disk's hard-link pass.** Both runs agree: new 13.7–16.0 s in every run, old
10.9–12.2 s, whichever ran first; CPU time the same (143.9 → 142.4 s) and instructions the same, so it's waiting, not
work. `unwrap -v` splits it (one expansion each, `xipv/`): hard links 3,261 → 6,165 ms (the `.xip`'s 32,169 links),
planning 6,452 → 7,312 ms, the other passes equal. The `.aea` holds the same tree without hard links (0 in its `-v`
line) and is unchanged. Two suspects in the diff, neither confirmed here (the first was the cause, fixed on
2026-12-18: `RESULTS.md` and `Disk/RESULTS.md` of that date; howfar below was cleared the same day):
- 3169fe2 (the API cleanup) moved Disk's `inLanes` from strided lanes (lane *k* takes items *k*, *k*+width, …) to
  BytesAsync's `forEachClaimed` (each worker claims the next item). `inLanes` runs the hard-link, deferred,
  refused-link-copy, file-copy, metadata and directory passes. Claimed workers stay within `width` consecutive items,
  often linking into one directory or to one file.
- f8f8e01 (Linux support) added `ExtractionSettings.scheduled(for:)`, which re-derives the file system width the pass
  gets.

Planning's +0.86 s comes before any of those passes. Disk/RESULTS.md and Native7z/RESULTS.md, 2026-12-18, tell these
apart.

**howfar: more instructions, not slower.** +5.0% instructions in the first run (48.0 → 50.4 G, 1.49 → 1.80 s at load
7) and +10.8% in the re-run, whose 20 runs' means are 1.66 and 1.64 s. Decoding is identical (`unwrap -t`: 17.1 G
both). The system calls are the same ones in the same numbers (`Tools/syscalls --summary`, `hfs/`: 29,103 `openat`,
29,098 `pwrite`, 29,092 `fsetattrlist`), but each takes longer (`openat` 94.6 → 107.3 µs, `pwrite` 86.9 → 103.8 µs),
system time +0.15–0.2 s, user time equal: the extra instructions are the kernel's. Two alternating `-v` expansions
(`hfv`) put new 0.14–0.25 s behind (planning 575/623 → 817/694 ms). Unconfirmed in wall time, so it's in the plan as a
measurement, not a fix.

**The README's tables, new `unwrap` against each format's usual tool.** Mean seconds; rows marked † from the re-runs.

| Archive | Written | `unwrap` s | Others s |
|---|---:|---:|---|
| SDK zip (`zip -ry`, 19.4 MB) | 91 MB | 0.23 | `ditto -x -k` 1.61 (7.0×), `unzip` 1.11 (4.9×) |
| … 7z † | | 0.27 | `7zz x -snld20` 0.76 (2.8×) |
| … aar | | 0.21 | `aa extract` 1.05 (5.1×; 13.6 s CPU) |
| … tar / tar.gz † / tar.bz2 † / tar.xz | | 0.19 / 0.18 / 0.19 / 0.27 | `bsdtar -xf` 1.54 / 1.59 / 2.51 / 1.92 (8.0× / 8.7× / 13.2× / 7.2×) |
| … tar.zst † | | 0.19 | `zstd -dc \| bsdtar -xf -` 1.61 (8.3×) |
| … tar.br (9.8 MB) | | 0.21 | `brotli -dc \| bsdtar -xf -` 1.64 (8.0×) |
| … tar.lz (8.9 MB, one member) † | | 0.26 | `xz --format=lzip -dc \| bsdtar -xf -` 1.60 (6.1×) |
| … tar.lz (9.1 MB, 16 MiB members) | | 0.26 | the same, 1.60 (6.2×) |
| … XAR (17.9 MB, `xar -cf`, gzip) | | 0.24 | `xar -xf` 1.47 (6.2×) |
| big.7z (54 MB) | 4.8 GB | 0.81 | `7zz` 0.98 (1.2×) |
| VTK RAR5 solid (189 MB) | 1.78 GB | 1.01 | `unrar x` 1.20 (1.2×), `unar` 3.72 (3.7×) |
| sg2 RAR5, 7 volumes (640 MB) † | 2.66 GB | 1.22 | `unrar x` 7.59 (6.2×), `unar` 11.63 (9.5×) |
| howfar, RAR 2.9 (266 MB, 29,210 items) † | 945 MB | 1.64 | `unrar x` 6.39 (3.9×), `7zz x` 5.74 (3.5×), `unar` 9.16 (5.6×) |
| MITgcm, RAR 2.9 (99 MB, 3,720 items) | 298 MB | 0.15 | `unrar x` 1.42 (9.5×), `7zz x` 1.15 (7.7×), `unar` 2.03 (13.6×) |
| S3, RAR 2.9 PPMd (101 MB, 3,922 items) | 156 MB | 0.20 | `unrar x` 2.24 (11.3×), `7zz x` 1.81 (9.1×), `unar` 2.61 (13.1×) |
| code4bench, RAR 2.9 (636 MB, 13 items) | 6.86 GB | 2.97 | `unrar x` 7.53 (2.5×), `7zz x` 7.52 (2.5×), `unar` 12.11 (4.1×) |
| BirdFluWAVE.sitx (6.8 MB, 20 items) | 10.8 MB | 0.32 | `unar` 1.01 (3.2×) |
| iGlasses.sitx (861 KB, 56 items) | 2.6 MB | 0.08 | `unar` 0.13 (1.6×) |
| OrgPlus1.0.sit, classic (491 KB, 19 items) | 1.5 MB | 0.012 | `unar` 0.020 (1.7×) |
| YellowView_2.1.2.sit, StuffIt 5 (543 KB, 12 items) | 1.3 MB | 0.016 | `unar` 0.056 (3.4×) |
| Xcode 27.3 RC `.xip` † | 9.57 GB | 13.98 (1.2.1: 11.49) | `xip --expand` 48.70 (3.5×; 4.2× for 1.2.1) |
| Xcode 27.3 RC `.aea` † | 10.43 GB | 8.87 | |

Against 2026-12-13's table (fastest of `compare-runs`' rounds) these are means, 0.02–0.05 s higher on the SDK rows
for every tool alike; the fastest runs match (`zip -ry` new 0.200, `unzip` 1.07, `bsdtar` tar.gz 1.55–1.56). howfar's
don't settle it: fastest 1.26 and 1.49 s for 1.2.1 (first run, re-run), 1.69 and 1.45 s for new, against 1.2.0's
1.21 s on 12-13; its σ is 0.12 s at these loads, which is why the plan measures it again.
