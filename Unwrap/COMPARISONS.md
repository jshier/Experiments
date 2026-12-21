# Unwrap: the command-line tool against the last release and every other tool

`Scripts/compare-cli`'s runs, newest first: `unwrap` against the released helper, and against each format's usual
tool (the public README's tables come from here). The app's own numbers, and why things are as fast as they are, are
in `RESULTS.md`; comparisons before 2026-12-17 are in its dated sections (2026-12-13, 2026-12-11).

## How it's run

**`mise run compare [SET…]`** (`Scripts/compare-cli`; `--list` names the sets: `sdk`, `xar`, `big`, `rar4`,
`stuffit` by default, `xcode` opt-in). Each section times old `unwrap` (default `/Applications/Unwrap.app`'s helper),
new (the `mise run build --release` product), and each format's usual tool with hyperfine: every run on a fresh folder
made by an untimed `--prepare` (`unwrap` expands an APFS clone beside itself, the others extract into an empty folder),
in two passes with the commands in opposite orders, half the runs each, pooled. Then `Tools/compare-runs` runs each
command interleaved for instructions, cycles and peak memory. Output goes to `~/Scratch/unwrap-compare.noindex/DATE`:
`info.txt` (machine, load, binaries' versions and SHA-256, tools' versions), `results.tsv`, hyperfine's JSON,
`log.txt`, and `summary.md`, which flags a row where new is more than 5% slower and by more than old's σ, or runs more
than 3% more instructions. Re-run flagged rows with more runs: `mise run compare --filter 'REGEX' --runs 20 SET…`.

To update this file: run every set (`mise run compare sdk xar big rar4 stuffit xcode`), re-run the flagged rows, and
add a dated section on top with `summary.md`'s two tables (old against new; new against the others, in the README's
form). Times are means; at the loads these run under, compare rows within one run, not across runs.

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
