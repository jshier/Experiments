# Open work

What hasn't been built or settled, across the projects. Each project's own list stays the record (its `RESULTS.md` or `ARCHITECTURE.md`, named here); this is the index. Checked against the code on 2026-12-31, except items marked *(unchecked)*, which are as they were noted on
2026-12-20: look at the code before starting one. Gains are as the sources state them. The plans that were carried out are in git's history (deleted on 2026-12-31, and a first set on 2026-12-20).

Lists of their own: what the last survey of swurl and its libraries found, `Network-Survey-2027-01-01.md` (all of it done but what its second paragraph leaves out); what rivals still do faster, `Performance-Summary-2027-01-01.md`, "What could still be gained", and `Comparisons-Plan-2026-12-30.md`; stronger compression and more encoders, `Codecs-Plan-2026-11-28.md`; formats nobody here reads, `Archive-Formats-2026-12-22.md`; StuffIt's methods, `../NativeStuffIt/RESULTS.md`; what's left from moving between Macs, `Moving-Macs-2026-12-30.md`.

## Compression (BytesCompression)

- **Brotli's streams at qualities 1 and 2 store messages of up to about 300 bytes** that would shrink (3 and up compress them since 2027-01-01). `writeMetablock` checks the real size now, so the estimate may be wrong safely; their output would change.
- **Brotli 7 to 9 on text** takes up to 1.2 times Google's cycles, 9 more than it did (`BytesCompression/RESULTS.md`, 2027-01-01).
- **Brotli decoding of small inputs**: 1.10 to 1.24 times Apple's at 1.6 KB. Half of it is the header; most of what's left is `HuffmanTable.build` in Bytes, which steps each code from the one before: reversing a counter would let the steps overlap, for every codec.
- **The streaming rounds of the parallel encoders** (C6): 22% of the calling thread's running time is outside `concurrentPerform`, with the other lanes idle; 4 chunks for each flush of 256 KB, for 24 lanes. Needs a design. *(unchecked)*
- **LZBITMAP**: 1.37 times Compression's on mozilla in pieces of 64 KB. Where its instructions go there, before another change; the attempt with runs was declined by instructions, cycles not measured (`~/Scratch/codec-improvements.noindex/LZBitmapDecoder-runs-try5.swift`). The encoder's speculative groups weren't tried.
- **bzip2**: table entries for two symbols. *(unchecked)*
- `shape`'s walks that count mapped frames only size slots now, and may be removable. *(unchecked)*

## Cryptography (Bytes)

- A codegen gate for AES-GCM's tails of 65 to 127 bytes (`aggregate`, whose steps are written out because LLVM stopped unrolling them): it needs "no loops" as a requirement of `Tools/loops`.
- PEM's 3 mallocs; P-384's square saves flags (56 `mrs`/`msr`); RSA with p in the general and q in the vector registers at once (both in the vector registers since 2027-01-01); PBKDF2 with two chains side by side, and its output blocks in parallel; hashing many messages at once; `async` forms of the ciphers that use several lanes; TLS records decrypted in parallel (a design). *(unchecked)*
- The portable builds' hashes against BoringSSL's portable C: SHA-1 1.20 times, SHA-256 1.08, SHA-512 1.05. *(unchecked)*
- NativeAEA's `CertificateChain` on the validator that TLS uses (`CertificateVerifier`).
- **Never run**: x509-limbo against the certificate validator, ed25519-speccheck's vectors.
- A two-lane CRC-32 fold for 32 to 63 bytes (`Bytes/Benchmarks/RESULTS.md`).

## Archives

- **Replacing a large file at full speed**: when something is at its name, an `.xz` is decoded in order so that a damaged archive doesn't cost the old file. Written beside it and moved into place it could keep both; Disk has no such move for one entry.
- **Tests that lose packets**: in one of four full runs of swurl's suite a loopback test fails or used to hang (`reducedLimits`, `cancelledMeanwhile`, `loops(use:)`), in the code of 2026-12-31 as well.
- **NativeRar**: volumes' names derived once into one buffer (opening 7 volumes takes 168 mallocs, about 50 would do); chunks of 8 MiB, and checking without an output buffer; old comments that are packed and compressed (a TODO in `RarArchive.swift`); BLAKE2sp beside decoding or over two threads (1.29 s where CRC-32 takes 0.025, for 1.7 GB), and its
  review, which was never recorded. `RAR5Decoder`'s spills in rare calls, an output API without copies. *(the last two unchecked)*
- **Native7z**: LZMA2 blocks decoded straight into chunks, raw LZMA in steps, a vector scan for x86's BCJ, 45 → 32 mallocs for the header (`Native7z/RESULTS.md`). `DuplicateTests` sleeps 60 ms: Disk needs a hook that says an item was planned.
- **Disk**: one large file's compression split among writers; both `PreparedFiles` in one allocation; "1 GB, one write" went from 31 to 61 system calls, unexplained; post passes, jobs done in place, and removal take no shared slots. On Linux: `user.*` attributes passed on, ext4's folders that ignore case, device majors past 255 (`Disk/ARCHITECTURE.md`).
- **NativeAEA, NativeZip, NativeMacEncodings**: a borrowed view of an AEA entry; ZIP's DEFLATE workspaces in one allocation a writer; the mallocs of Finder info and a fork's head. *(unchecked)*
- **Small things**: a classic StuffIt whose stated size is short, a tar with headers after a block of zeros, lh1's tree update, StuffIt X's streams on `SolidStreamTable`. *(unchecked)*
- **The archive layer** (`NativeArchives/ARCHITECTURE.md`): a catalog that's kept, if chosen (it writes names to the disk): a second `cat` from Xcode's `.aea` in 0.1 s; a walker that skips, only if a probe of the read-ahead shows a gain (21% at most); `--regex`, filters as find's, archives inside archives, `--literal`. `-j` for what a header says, and AEA segments to stdout as they
  come (TODOs in `Commands.swift`).
- **Memory that's given back in parts** while an archive is checked or extracted: nobody does.

## Unwrap

`Unwrap/RESULTS.md`, "Open items": the Stream and Layers views, "Extract to…", window restoration, the names in an encrypted ZIP without its password; a tar's stored `.`, empty and `.` parts of paths shown as folders, a duplicate's resource fork counted with the first entry, a truncated tar that lists without an error.
To be confirmed by hand: a real drag to the Finder, 120 Hz and HDR on an unlocked display, drawing while zooming (p50 3.14 ms, for a goal of 1.5).

## Network

- swurl: what isn't built is in `swurl/ARCHITECTURE.md`, "Left out on purpose". Several sessions on one WebTransport connection (HTTPBytes' `Session` has one); which sockets HTTP/3 should use, measured on the M3 Ultra. An HTTP/3 upload's poll loop beside a TCP connection that's held back has no test of its own.
- HTTPBytes: RFC 2231's continuations, a policy for `Host`, a server's side of the connections (`HTTPBytes/RESULTS.md`); tiny heads (hparse takes half the time, checking less).
- `makeRoom(for:)` in Bytes' `ByteBuffer`; seeded handshakes from NIST's vectors in tests; NativeRar's keys after the last entry. *(the last two unchecked)*
- SocketStream: destroying an `MQTTPublish` goes through an indirect metadata call, 2.5% of a packet. *(unchecked)*
- swift-argument-parser: proposals upstream (#1023, #1024, #1025, open on 2026-12-18), all in use here by the fork (`SwiftArgumentParser-Performance-2026-12-18.md`).

## Bytes' API

`Bytes-API-Review-2026-12-15.md`: one chunk exchange for 7z and RAR (C15, some 700 lines, recommended), one range coder for Iron and Darkhorse (C16), a structure for what's restored (C17), `AsyncByteTransform` back from `public`, `PascalBytes<N>`, NativeISO8601's entry point for `Timestamp`; proposals 4, 15, and 19 (`Bytes/Proposals/INDEX.md`). *(unchecked)*

## Not worth doing, with the reason

- Several threads for one RAR5 stream: 1.3 times on one large file for 55% more CPU (`BytesCompression/RESULTS.md`, 2026-12-10). Parallel Brotli decoding: impossible. Cyanide is bound by its range coder's division.
- MGF1 for RSA-4096 PSS: it isn't slower than PKCS #1 v1.5. In one process over nine keys both take 136 to 139 K cycles; the benchmark's rows differ by 1.3 to 3.5 µs for a reason not found.
- The `crc32x` hybrid: up to 35%, only in the cache, and no client is bound by CRC. DIT around the symmetric ciphers: 38 ns each time, 30 to 37% of an empty AEAD (the user's call, off).
- Codec windows made when they're needed (a malloc more for streams), pops in batches from `AsyncQueue`, Robin Hood hashing, Poly1305 on NEON. The decoder-shape items of `BytesCompression/ARCHITECTURE.md` §6.
