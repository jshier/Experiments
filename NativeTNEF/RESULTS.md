# NativeTNEF: results

## 2026-12-22, Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1, Swift 6.4.4

Counts, taken on a busy machine; no times. Extraction with one writer. `Benchmarks/NativeTNEFBenchmarks`, thresholds in
`Thresholds/`.

| Row (200 / 2,000 attachments) | mallocs | system calls |
|---|--:|--:|
| Open | 9 / 9 | |
| Verify | 1 / 1 | |
| Extract | 52 / 57 | 667 / 6,518 |

Verify of one 64 MiB attachment: 1 malloc, 30.6 M instructions (0.46 a byte, `byteSum`'s UDOT). Open of 2,000: 9.9 M
instructions.

Against `tnef` 1.5.0: the same names and bytes as `tnef-samples`' `tree.tsv`. `tnef` writes an embedded message as its stream (a
folder here) and nothing for a file with a wrong sum (the good files and a report here).
