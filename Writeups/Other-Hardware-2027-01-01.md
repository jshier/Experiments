# Can other hardware than the CPU's cores speed up Bytes' work? (2027-01-01)

Asked: whether the Neural Engine, the GPU, or any other accelerator of the M3 Ultra (24P+8E, 80 GPU cores, 32 Neural Engine cores, no SME, 256 GB) could take work off Bytes' compression, checksums, cryptography, archives, and images.

**Short: only the GPU can, for two jobs, and neither is worth building now.** Apple's decoders, file loading, and image frameworks run on the CPU too. The reasons are the same almost everywhere: our formats are chains, each step waiting for the one before; a GPU thread is some
hundred times slower than a core, so it takes thousands of independent pieces at once to win; and where an archive is large enough for that, the file system is the limit, not the computing.

"Measured" is by our own probes, their output checked against the CPU's; CPU speeds are ours on this Mac. Probes, kernels, and how to run them: `~/Scratch/other-hardware.noindex/probes`.

| Work | Verdict | GPU or other hardware | Our CPU code | Pays from |
|---|---|---|---|---|
| LZBITMAP encoding of 64 KiB chunks (files stored compressed) | **as fast as 24 cores, beside them; files 7 to 21% larger** (measured) | 13–17 GB/s, or 7–9 for the smaller files | 0.45 GB/s a core, 9–10 on 24 | 256 chunks (16 MiB) |
| Colors of images, matrix profiles | **faster than one core, hardly than all** (measured) | 12 megapixels in 0.3 to 0.9 ms | about 15 ms on one, 1 to 2 on all | 0.7 megapixels against one core |
| Colors, table profiles | the same, but our CPU code comes first: it makes 23–37 megapixels a second, vImage 140–220 | 12 megapixels in 0.9–1.2 ms | | |
| SHA-256 and HMAC of an archive's segments | no (measured) | 7.8 MB/s a message: 4.9 GB/s for 624 segments | 63 GB/s on 24 cores | 8,000 messages at once |
| LZMA decoding | no (measured) | 1.1 MB/s a segment: 0.69 GB/s for Xcode's 624 | over 2.8 GB/s on 24 cores | 5,000 segments or more |
| LZ4 decoding (LZFSE, LZBITMAP alike) | no (measured) | 14 GB/s for 8,192 blocks | 104 GB/s on 24 | never |
| Adler-32, CRC-32, XXH64 | no (measured for Adler-32) | 490 GB/s for 1 GiB | 70–100 GB/s a core | 256 MiB that the CPU doesn't touch anyway |
| bzip2's inverse transform | no (estimated) | 260–705 ns for each dependent load | 7 ns | |
| PNG's filters, match finding for encoders | no (estimated) | serial, or a level 1's ratio | | |
| Metal's file loading (`MTLIOCommandQueue`) | **it decompresses on the CPU** (measured) | one core of our own process, at the Compression framework's speed | | |
| Neural Engine | no | tensors only; its 16-bit floats hold no integer past 2,048 exactly | | |
| The matrix coprocessor, through Accelerate | no (measured) | Adler-32 8.2 GB/s (vDSP), 1.7 (`sgemm`); a 3×3 color matrix 135 megapixels/s | 85 GB/s; 919 megapixels/s | |
| Compression, ImageIO | no hardware for our formats (measured: wall time equals CPU time) | hardware for JPEG, HEVC, ProRes, AV1; not for PNG | | |
| Secure Enclave | no (measured) | 4.5 ms a P-256 signature | 0.1 ms | |

**What using the GPU costs**: 17 µs for an empty round trip and 0.2 ms for a small dispatch, 0.8 ms after 2 ms of idling; once a process 43–48 ms for the device and 6–7 for the first dispatch; 13.8 million instructions at every launch for a program that links Metal at all
(and Foundation with it, which our tools don't have). Memory is shared without copies, files' mappings too (0.1 ms for 1 GiB), and the GPU reads it at 405–613 GB/s where the cores together read at 254.

**What the encoder would bring to Xcode's extraction**: up to 26 of 107 s of CPU time, and next to nothing of the time it takes. The cores wait for the file system there (`../Disk/RESULTS.md`, 2027-01-01), and 0.3 to 0.9 GB more would have to be written. On a Mac whose cores are the limit it could help, but its GPU is smaller too.
It would be an algorithm in Metal's language where ours are in Swift, its output wouldn't be `aa`'s, and only an app could link it.

**Worth remembering**

- Efficiency cores aren't left unused: work that's handed out in pieces gains 3 to 12% from them, work that's split evenly loses 20 to 35% (`../LESSONS.md`, "Sizes chosen on 10 cores, measured on 32").
- Colors from table profiles are the one place where the survey found slow CPU code of ours.
- Look again with the M4's and M5's matrix instructions (SME, public, and streaming vectors of 512 bits), which this Mac doesn't have: table lookups and byte sums are what they'd be tried for.
