# What got faster on 2027-01-01, what was tried, and what's left

Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1, Swift 6.4.4. Against Unwrap 1.6.0 and the tools' 1.0.0, all in turns with the rivals named. The numbers and how they were taken: each project's `RESULTS.md`, 2027-01-01; what was learned: `LESSONS.md`, same date. Released in Unwrap 1.7.0 (14) the same day; the other tools' part isn't yet.

## Archives

| | Before | Now | Best rival |
|---|---:|---:|---:|
| Xcode 27.3 RC `.aea`, without the quarantine mark (xaea writes none) | 8.03 s | **5.49 s** | 6.16, xaea, in three times the memory |
| The same as people use it, with the mark | 9.03 s | 6.98 s | – |
| One 2 GB file, `xz -9` | 2.17 s | **1.23 s** | 1.65, 7-Zip |
| One 2 GB file, `xz -6` | 0.67 s | **0.47 s** | 0.64, 7-Zip |
| One 2 GB file, `plzip -9` | 0.90 s | **0.61 s** | 1.72, plzip |
| One 2 GB file in a `.7z` | 1.05 s | **0.80 s** | 1.26, 7-Zip |
| Archives of many small files, 17 formats | 0.19 to 0.28 s | the same, with fewer allocations | 0.5 to 1.5 |

- **Writers no longer wait for the file system.** Every format writes through Disk, so every format has it; what used a quarter of the cores for two thirds of Xcode's extraction overlaps now.
- **Files are compressed only where that saves a block.** Half of Xcode's were compressed for nothing.
- **Parts of a large file are written in any order, in pieces of 8 MiB**, which macOS writes at once instead of leaving them for `close`.
- **New choices**, off by default: not keeping the archive's dates (`--no-dates`, General settings; 6 to 7% of the instructions for many small files, nothing for Xcode's `.aea`, which has no dates), and LZ4 on the disk (`--disk-compression lz4`, Compression settings; a fifth less CPU time, a fifth more space than the default, and macOS 27 or later to read).

## Codecs

| | Cycles against before | Against the best rival |
|---|---:|---|
| DEFLATE encoding, levels 1 to 9 (same bytes) | −5 to −40% | ahead of libdeflate but for two small files |
| Brotli encoding, 3 to 9 | output up to 5% smaller | smaller than Google's on average, in 0.82 to 1.0 of its time; 7 to 9 slower on text |
| LZ4 encoding | new | 1 to 24% ahead of Apple's, 11 to 34% of liblz4's |
| LZFSE decoding | −12 to −18% | ahead of Apple's on every file |
| LZBITMAP encoding | −13 to −14% | ours alone |
| PNG, level 1, and small images | −3 to −35%, −32% instructions at level 6 | ahead already |

## Everything else

- **Crypto**: an X25519 exchange takes 46 K cycles for 62 K, 0.81 of AWS-LC's assembly (it was 1.10): half of the ladder runs in the vector registers beside the other half. RSA signing −6 to −12%, ahead at every size. Reviewed independently, which replaced one instruction whose time Arm doesn't promise.
- **Base64**: encoding 0.56 to 1.04 of simdutf's cycles (it was 1.1 to 1.5), lines of 76 0.81 (1.15). **JSON**: numbers written in 22 cycles for 32, ahead of glaze; a `Float` in 28 for 154.
- **Networking**: tasks can run on the thread that has the sockets (`AsyncClient.executor` and two more, for the caller to choose): WebTransport echoes 47 → 13.5 µs of CPU, HTTP/2 posts 28 → 13 ms, HTTP/3 38 → 16. Work that grew with the square of the requests is gone for everybody.
- **Launching**: `swing` 2.64 → 1.92 ms, `swerf` 2.75 → 1.88, `swurl` 2.81 → 2.10, `unwrap` 3.59 → 3.00, smaller by 18 to 43%. Most of it is the argument-parser fork's: reflecting and `Decodable` are traits now, `DynamicParsing` and `Codable`, that no tool asks for. The app embeds the same `unwrap` (`mise run tool`).
- **Defects found on the way**, all fixed: a path of hundreds of unlisted folders overflowed the stack in debug builds; a locked and closed folder survived a discarded extraction; an empty last write failed some files; attributes for a failed entry threw.
- **Disk's tests** say what its users can rely on: 399 in 19 s for 373 in 70, and 95% of the lines.

## Tried, and not worth it

- **The Mac's other hardware** (`Other-Hardware-2027-01-01.md`): the Neural Engine, AMX, the media engines, and the GPU. Only the GPU gains anything, encoding LZBITMAP and converting colors, and not enough for the code.
- **Other allocators**: mimalloc and jemalloc gain 1 to 12% in places, and cost 0.4 ms at every launch, memory in every row, and the system allocator's protections. snmalloc and rpmalloc don't go under Swift as they are.
- **A cheaper quarantine**: a clone of a marked empty file takes 43 µs for 26. The mark costs Xcode's extraction a second, in APFS.
- **More of everything**: more lanes, writers, or segments waiting, processes for threads, other orders of files, decoders that write their own pieces. None gained.
- **Codecs**: 16 positions at once in vectors, tables twice the size, merging two stores into one, branches turned into selections where the data can be predicted. The records have the numbers.

## What could still be gained

By what it's likely worth:

1. **RSA signing with one prime in the general registers and the other in the vector registers at once**, as X25519 does now. By the count of multiplications up to half the time; two loops of different shapes, written in turns.
2. **Replacing a large file at full speed**: the new one written beside the old and moved into its place. Now it's decoded in order when something is there, so that a damaged archive doesn't cost the old file.
3. **Brotli 7 to 9 on text** (up to 1.2 of Google's time) and decoding of 1.6 KB (1.10 to 1.24 of Apple's), where building the Huffman tables is a quarter: `HuffmanTable.build` steps each code from the one before.
4. **JSON's `find` by names and short strings** (1.05 to 1.30 of simdjson's): needs an index with fewer instructions, not a better schedule.
5. **HTTP/3 with many small requests** (1.21 of Rust's h3), 16 HTTP/1.1 connections at once (1.5 of hyper's).
6. **Small things measured and left**: HMAC-SHA-512 of 64 bytes (1.03), P-256's public key (1.02), XXH64 of 64 bytes (1.03), DEFLATE decoding (1.01 to 1.09 of libdeflate's).

**Not checked**: a Mac with ten cores. Widths and memory follow the machine's description, and the limits for 8P+2E hold by count, but the M1 Max should run `mise run compare` before a release.
