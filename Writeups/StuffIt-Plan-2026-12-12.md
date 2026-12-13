# StuffIt extraction in Swift (plan, 2026-12-12)

The user's request, 2026-12-12: "Plan and implement the sit format, then sitx if you can find examples to reverse
engineer. Are there any existing tools that you can compare against?" StuffIt was the Mac's standard archive for two
decades; Archive Utility has never opened it, and Unwrap already decodes the BinHex and MacBinary wrappers it usually
arrived in. Everything in native Swift, on the shared decoder and extractor shapes (AGENTS.md, "Shared designs").

## Review (2026-12-12): 14 findings, all accepted

A separate agent reviewed this plan against XADMaster 1.10.8's source, the repository's code, `lsar`/`unar`, and the
corpus as collected so far (256 rows), with a StuffIt X element walker (`~/Scratch/stuffit-review.noindex/
sitx-elements.pl`). I confirmed 2 (no `0x4203E853` at 4,100 in any `.exe`; StuffIt 5's header at 61,440 = 0xF000, the PE
overlay, and at 0x15600 + 0x20 in StuffIt 6.5.1's), 3 (`StartPPMdModelVariantG(…, YES)`, XADPPMdHandles.m:175), 5
(Arsenic's CRC-32 after the end marker, XADStuffItArsenicHandle.m:218-221; the CRC-16 skipped for method 15,
XADStuffItParser.m:340-341) and 10 (Deflate's HDIST as 6 bits, XADDeflateHandle.m:152) by reading or probing; the rest
cite lines I spot-checked. Sections below are revised to match.

| # | Finding | Resolution |
|---|---|---|
| 1 | `unar` fails on every Windows SEA, every StuffIt 7 (Mac) `.sitx`, every encrypted `.sitx`, and "Method 7" (JPEG recompression, probably); it succeeds on 4 `.sitx` (Cyanide or Iron) | "Done" is split per sample into three classes: **unar-checked**, **checksum-checked only** (the CRC-32 per StuffIt X element; whether catalogs carry one is checked), **unchecked**. Method 7 (JPEG) and StuffIt X encryption (AES, Blowfish, DES, RC4) are research items, out of scope |
| 2 | Windows SEAs: the archive starts at the PE overlay (0xF000 to 0x75800, sometimes + 0x20), StuffIt 5 or StuffIt X; XADMaster's `MZ` + 4,100 test matches none; detection reads only 512 bytes; `MZ` matches other SFXs too | Detect by parsing the PE header and section table, then a signature at the overlay or within 0x40 after it; StuffIt 5 offsets archive-relative (XADMaster mixes them, breaking folders when the base isn't 0); `.exe` isn't claimed by Unwrap (the CLI, or an explicit open) |
| 3 | Brimstone is PPMd **variant G** with its own suballocator and coder setup; English's dictionary is itself PPMd **variant I** (order 16, 16 MiB), 881,863 bytes decoded | No move of Native7z's PPMd (variant H, 7-Zip's coder). New: PPMd variant G (Brimstone), memory limit at `init` (exponent up to 31: a 2 GiB arena; Blend reads `1 << byte` unchecked). English: unsupported, the user's decision (its dictionary is data from XADMaster's LGPL source) |
| 4 | Classic encryption: flag 0x80 (0x10 is "folder contains encrypted"); the data is an XOR-and-rotate stream, a modified DES only for keys; 8-byte passwords masked to 7 bits; the entry key is the fork's last 16 bytes; it needs the `MKey` resource from the archive's own resource fork. A second scheme (method bytes 0x18, 0x13) unar decodes wrongly | The cipher is local to NativeStuffIt, not BytesCrypto. A file fork with 0x10 set is "encrypted, unsupported scheme" (typed), never "damaged". Step 5 depends on the resource-fork carry-through (finding 6) and a small resource-map reader |
| 5 | Arsenic (188 of the corpus's forks) stores one CRC-32 over its whole output, after the last block, not a CRC-16; its own randomization table; a custom 26-bit arithmetic coder, 9 models | The checksum bullet and the decoder table corrected. CRC-16/ARC (0xA001, init 0) added to Bytes beside CRC-32 (the repository has only XMODEM's, in NativeMacEncodings) |
| 6 | Read-through needs the wrapper's resource fork (`MKey`, `SitC` comment) and Finder info; BinHex is a streaming decode the classic parser can't seek; Disk can't write a resource fork a worker decodes (NativeMacEncodings attaches forks from memory at planning, up to 256 MiB); AppleSingle wrappers (44 rows) were left out | A **step 0.5**, reviewed on its own: read-through (MacBinary and AppleSingle as slices of the mapped file; BinHex decoded to memory or a temporary file under a limit), the wrapper's fork and Finder info carried in; Disk: a resource-fork output workers write (an xattr written at positions, as the APFS-compression path writes its fork), or decoding forks serially while planning, bounded. Read-through leaves step 1 |
| 7 | StuffIt X's catalog is a compressed data element (Brimstone in StuffIt 7's, Cyanide in 2009–2010's); all element data has P2 block framing (bit-level, LSB first, flushed at boundaries); English leaves the length unknown; Blend finds sub-blocks by a 0x77-marker heuristic and needs each sub-decoder's exact input consumed | Step 4 reordered: framing and P2 → Cyanide and Iron (the only unar-checked `.sitx`) → the container with a Cyanide catalog → Brimstone → StuffIt 7 catalogs → the rest. Decoders find their own end; Blend's sub-decoders report input consumed exactly |
| 8 | bzip2's inverse BWT is fused with its RLE2 and sized for 900 k blocks; Arsenic's blocks reach 2^24, Cyanide's are a raw UInt32 (XADMaster's `blocksize*6` overflows), Iron's a P2; Cyanide uses M1FF-2, not MTF; Iron can use the ST4 inverse; four decoders share one carryless range coder in two modes | New shared `InverseBWT` (32-bit links, a block limit at `init`), `InverseST4`, `CarrylessRangeCoder`; bzip2 untouched unless a re-measure shows the shared one no slower. `.limitExceeded` for every block size and Darkhorse's window (`1 << byte` undefined past 30; at least 1 MiB) |
| 9 | Dates: classic and StuffIt 5 use the current zone's offset (`lsar` gives different times under `TZ=UTC`); StuffIt X's are FILETIMEs (UTC); NativeMacEncodings uses the zone at each date | Manifests made under a fixed `TZ` recorded in them, comparisons under the same; ours keeps the per-date rule (as MacBinary's), a listed difference from unar; StuffIt X with `Timestamp(windowsFileTime:)` |
| 10 | `LZWDecoder` is internal, always parses compress's header, and can't finish an empty stream; StuffIt X Deflate differs only in HDIST (6 bits, up to 64 counts); RLE90 is fused into BinHex with different edge rules (`90 01`, a leading run); `Names`/`MacDates` are internal and allocate; no MD5, RC4, DES in BytesCrypto | `LZWDecoder` gains a headerless `reset(maximumBits:blockMode:)` and a `DecompressionFormat` case; `DeflateVariant.stuffItX`; a new `RLE90Decoder` (BinHex adopts it only if no slower); the Mac names and dates move to a shared `package` target under step 0.5's review; MD5 and RC4 where step 5 needs them (StuffIt 5: RC4 keyed by MD5(password)[0..<5] + the 5-byte entry key, checked by MD5(key)[0..<5]) |
| 11 | XADMaster walks StuffIt 5 entries in order and never follows links; the hostile cases are StuffIt X fork indexes (an array padded to the index), parent ids that loop, classic folder markers unbalanced; StuffIt 5's header CRC is never checked by XADMaster; it rejects encrypted entries with an empty fork carrying a 5-byte key | Sequential parsing; fork indexes bounded by the forks declared, depth by the entry count, parents resolved without cycles, unbalanced markers corrupt; the header CRC checked only after the corpus shows it holds; key bytes on empty forks skipped (a listed improvement over unar) |
| 12 | No method-1 sample; one method-0 sample; method 6 exists (`v1-fhf-faster.sit`, unar can't read it); `v1-huffman.sit` fails unar's checksum; methods 1, 14, Brimstone data, Darkhorse, Deflate, Blend, English, x86 have no samples yet; LZAH has 2, with an open question on its initial window | Step 1 is the classic container with methods 0 and 13 (13 is the default for every classic sample). Counts per method from `coverage.tsv` first; each method gated on a sample; method 6 into step 7 |
| 13 | `StuffIt?` is a text encoding XADMaster refuses; StuffIt 5's header is 80 bytes of text, then version and flags with optional blocks; Mac `.sea` data forks are byte-identical to `.sit`s; `.sidx` exists; split archives (B0 56 00, 100-byte part headers) join into a file that needs read-through and folder access | Detected and reported unsupported (`StuffIt?`); header parsed by its flags; `.sea` = `.sit` by magic; split archives after read-through, with Unwrap's folder access as RAR volumes have it |
| 14 | Only three samples exceed 1 MB | Speed gated on decoder throughput (package-benchmark on the largest forks, instruction counts) and `compare-runs` on those three; not "every sample over 1 MB" |

## Progress

- **Last performance pass** (2026-12-12). Solid StuffIt X streams decoded once: `ForkReader` goes on from the last fork
  of a stream (verify reads forks in stream order: iGlasses `-t` 2.59 s → 0.080 s, BirdFluWAVE 2.37 → 0.47 s, unar
  0.130 and 1.01 s), and extraction decodes each stream two or more files share once into memory for all writers
  (`SolidStreams`: Extract-solid 17.0 G → 0.70 G instructions, 160 → 73 ms; `unwrap -d` iGlasses 0.080 s against
  unar's 0.140). Opening allocates 4 times again for classic archives (depths in the records' padding) and 50 rather
  than 122 for iGlasses (StuffIt X fork slots without an array each); `verify` 2. Darkhorse's step `@inline(always)`:
  −9.8% instructions. Cyanide is bound by its range coder's division (3.5× unar), left as is. Tested by
  `damagedSolidStreams` (extraction against `verify` and `contents(of:)` over byte-flipped copies; fails with the
  failure rule broken). Review (an agent: 90-file, 1–8-writer stress and 58 byte flips against `verify` and
  `contents(of:)`, all alike; no use-after-free, double free, or lost wakeup found): streams held at once had no bound
  (files alternating between 8 streams of 48 MiB held 384 MiB to write 16 bytes): fixed with `maximumHeld` (256 MiB;
  a stream that doesn't fit decodes alone, as before; `heldWithinBudget` fails with it removed); the shared decode now
  stops when cancelled; RC4-obscured streams documented as shared. Kept: `verify` after damage decodes each later fork
  of the stream from the start up to the error (quadratic only in damaged streams; the answers are right).
- **Step 6, done without a sample** (2026-12-12). StuffIt's split files (`B0 56 00`, a 100-byte header per part: part
  number, name, Finder fields, dates, fork lengths; the parts' payloads joined are the resource fork, then the data
  fork; no checksum) are a Mac encoding in NativeMacEncodings (`StuffItSplit.swift`, `MacEncodingFormat.stuffItSplit`),
  read as XADMaster's `XADStuffItSplitParser`: the parts are the files beside the opened one whose names start with its
  name less its extension and whose headers share its name and the 26 bytes at 68, numbered from 1 to the first gap.
  Opening any part joins them into an unlinked temporary file with MacBinary's layout, so extraction and read-through
  need nothing new: a split `.sit` opens as the StuffIt archive (`ArchiveTests/stuffItSplit`, from the first and the
  last part, the same entries as the archive). `.truncated` for a missing part or a gap before the opened one,
  `.invalid` for parts holding more than the forks. Finder flags kept as Apple's decoders keep them (no Apple tool
  reads these). Not done: no real sample to check against (the corpus has none, `NOTES.md`); Unwrap claims no
  extension for parts (their names are unknown: XADMaster recognizes them by content), and opening several parts of
  one set at once expands it once per part (`ArchiveExpansion.volumeSet` knows RAR's names only).
- **Step 7, method 6; Step 4, Darkhorse** (2026-12-12, two agents). Method 6 reverse-engineered from StuffIt-Go's
  `v1-fhf-faster.sit` against the same files stored (`v1-nocompression.sit`): PackBits in blocks of ≤ 32,767 bytes,
  each stored (a negative Int32 size) or coded with a fixed canonical code (3–13 bits) given to the block's byte values
  by frequency rank, then filler (`StuffItFixedHuffmanDecoder`; its 3 forks decode to their CRCs, beyond unar). Darkhorse
  (`StuffItDarkhorseDecoder`, XADMaster's coder and LZSS) decodes the corpus's one stream to its exact size and a
  consistent resource fork, but the stream is M68k-preprocessed and the filter wasn't found (BSR/JSR absolute ↔
  relative rewrites in every variant tried miss the CRC; next ideas: an x86-style state machine, positions per resource,
  or a StuffIt X build to compare with). Preprocessed streams are refused as `StuffItMethod.preprocessing(n)` ("M68k
  preprocessing"), not as their compression. Corpus: 2,416 forks checked, 79 refused (encryption, method 7, M68k);
  2,035 items match unar. Review (an agent: Darkhorse checked against XADMaster line by line; 120 mutated Darkhorse
  and 400 Fixed Huffman streams decoded whole, trickled, and into tiny rooms, all alike; ASan clean): neither decoder
  latched after a throw (fixed; Fixed Huffman's lookup held a later block's codes, decoding the earlier block's silently
  wrong in the test); Darkhorse's window, shrunk to a short stream's size, read decoded bytes where the stream's own
  window reads zeros for matches reaching before the start (272 of 300 random streams differed; fixed by reading the
  stated window's slot); a 6-byte stream without a size zeroed a 1 GiB window (1,045 MiB resident; now 0: fresh memory
  is zeroed, reused memory clears only what was written). Kept: Fixed Huffman without a size fails on padding after
  the last block (StuffIt always states the size; documented). Each fix's test fails with the fix broken.
- **Step 4, Cyanide and Iron** (2026-12-12, an agent). `StuffItCyanideDecoder` (compression 1: a carry-less range coder
  with ternary Markov models, MTF, inverse BWT) and `StuffItIronDecoder` (compression 6: a range coder over run tables,
  plain or ranking MTF, inverse BWT or ST4; stored blocks) in BytesCompression, sharing `StuffItXStaging`, through
  `StuffItCoding.cyanide`/`.iron`. Both resume at any symbol (fast unchecked steps while 512 bytes are staged; near the
  end without `.finish`, trial steps from a checkpoint of the models, restored and replayed on overrun). Every distinct
  corpus stream decodes to its CRC-32 (15 Cyanide, 16.1 MB; 9 Iron, 4.57 MB; whole and trickled); zero mallocs and
  syscalls in their benchmarks (Cyanide 2.76 G instructions, 430 per byte; Iron 635 M, 246 per byte). The ranking MTF
  is used by no corpus stream. With them, NativeStuffIt's corpus checks 2,413 forks and refuses 82 (13 more after a fix: a StuffIt X file with only a resource fork got an empty data fork named `.storedX`, which the stream-less path refused as an unsupported method; the corpus test now refuses only the methods without decoders); StuffIt X archives
  in Windows self-extractors (2009, 2010) verify; Unwrap claims `com.stuffit.archive.sitx`. Review (an agent: a Swift port of
  XADMaster's Iron and its BWT/ST4 unsorts matched on all 9 streams and on toggled ST4/ranking bits; the ranking MTF
  against XADMaster's over 200 random sequences; 19 streams × 300 mutations decoded whole, in pieces, and a byte at a
  time, plus 100 more under ASan: no trap, hang, or mismatch): errors weren't latched (fixed: a call after a failure
  throws until a reset; Cyanide's test fails with the latch broken, Iron's input can't tell); an empty block didn't end
  the stream as in XADMaster (fixed for both; tested on Cyanide); Cyanide reserved block memory before checking the
  origin (fixed). Left for the performance pass: `step` isn't inlined (3 call sites), and trickled input costs ~20×
  per byte (two checkpoint copies per call; linear).
- **Step 5, done for classic and StuffIt 5** (2026-12-12). Classic encryption (StuffIt 1.5–4.5: XADMaster's
  DES-derived keys from the password, 8 bytes at a time, and the `MKey` resource of the archive file's resource fork,
  then its own 8-byte block cipher; the fork's last 16 packed bytes are its key, its padding byte at header offset
  104/105) and StuffIt 5's (MD5 of the password checked against the archive's 5-byte hash; RC4 keyed by the archive key
  and each fork's 5-byte key) in `Encryption.swift`; `ForkReader.decodeEnciphered` deciphers into a buffer of its own
  ahead of the decoder. BytesCrypto gained `MD5` (RFC 1321 and CryptoKit at every length 0–200; `HashBuffer.pad`'s
  little-endian length). API: `StuffItArchive.init(file:range:path:resourceFork:)`, `hasEncryptedForks`,
  `passwordMatches(_:)` (nil when nothing can check it), `contents(…password:)`, `verify(password:)`,
  `StuffItExtractionOptions.password`; errors `.passwordRequired` and `.incorrectPassword`, `.encrypted` for what can't
  be decrypted (StuffIt X's AES/Blowfish/RC4 forks, a classic archive without its `MKey`, StuffIt 5 key lengths other
  than 5); a StuffIt X catalog encrypted (the DES sample) is `unsupportedFormat("StuffIt X (its catalog encrypted)")`.
  The `MKey` comes from a wrapper's resource fork (MacBinary, AppleSingle, BinHex: `MacEncodedFile.dataForkMapping()`
  now returns it, at most 1 MiB) or a bare archive's `com.apple.ResourceFork` (read only for a classic archive with
  encrypted forks). NativeArchives asks for the password at open (`.credential`, a retry for a wrong one, as for ZIP and
  7z). Tests: `EncryptionSampleTests` (12 samples with known passwords decode to their CRCs; none or a wrong one fails
  every encrypted fork saying so; the encrypted 4.5 archive extracts the same tree as its unencrypted twin; long
  passwords; Mac Roman passwords; the bare archive with and without its xattr; StuffIt X's refusals; breaking the
  cipher's rotation, the password's composition, or the xattr's read fails them), `ArchiveTests/stuffItPasswords`; the
  corpus and the unar comparison use the samples' known passwords (with Cyanide and Iron: 2,413 forks checked, 82
  refused; 2,035 items match unar, the decrypted ones included; StuffIt 7 Mac's encrypted archives, whose parsing unar
  fails, decode here). Review (an agent, re-encrypting 798 forks of 37 samples with its own encryptor at three piece
  sizes: all byte-identical): passwords past 8 bytes derived the wrong key (XADMaster's PR #156 takes them 8 at a time,
  but its loop adds a zero block at exactly 8, rejecting the samples' "password"; here `max(1, ⌈n/8⌉)` blocks:
  `123456789012.sit.bin`, which unar 1.10.8 rejects, decodes); non-ASCII passwords never became Mac Roman (`MacNames`
  decomposes `é`: both sides composed now); padding of 8 refused (accepted as XADMaster does); `.invalidHeader`
  messages replaced by "sizes of stored" when named; a classic fork too short for its key reported as unsupported
  encryption rather than damage; the bare archive's xattr. All fixed. Accepted as is: StuffIt 5 decrypts a fork with a
  key but no encryption flag, and an empty encrypted fork (XADMaster refuses both; neither gives a wrong result).
  Not done: StuffIt 1's "new DES" (methods 19/24, no encryption bit; unar fails too).
- **Step 0, done.** `stuffit-samples` (465 files, pinned in `Tools/test-data-generators/stuffit-samples/downloads.txt`,
  every SHA-256 verified by `Tools/test-data fetch`) and `stuffit-reference-sources` (XADMaster 1.10.8) are sets;
  `coverage.tsv`, `NOTES.md`, and `coverage.sh` beside the list. `stuffit-manifests` (generated: `lsar -j` under
  `TZ=UTC` for the 137 samples lsar reads as StuffIt, `make-manifests.sh`): NativeStuffIt's `ManifestTests` list 113
  classic and StuffIt 5 archives and match every path in order, and per fork with bytes (1,279) its size, method, and
  stored CRC, Finder type, creator, flags, and modification wall-clock time, with nothing decoded (lsar refuses the
  other 6: encrypted).
- **Step 4, started** (2026-12-12). The StuffIt X container (`StuffItX.swift`): XADMaster's elements (bits least
  significant first, P2 integers, a byte read dropping the partial byte), data streams as block ranges with their
  CRC-32, forks placed in their streams by index (a stream missing one, or an index past the forks declared, is
  damage; padding bounded by the forks declared), several files naming one fork (copies), the catalog's names, dates
  (FILETIMEs), and Finder information. A fork decodes its stream from the start and drops the bytes before it; one
  ending the stream checks its CRC-32 (unar checks none before the end). Tested on synthetic archives with stored
  catalogs and streams. Every real catalog is Brimstone, so the samples are refused (`unsupportedFormat`) until its
  decoder (an agent's, in a clone) lands. Archives with recovery records (`recoverability`, `redundancy`) are another
  element layout, which lsar can't parse either: refused as damaged, not pursued.
- **Review of steps 3 and 0.5** (2026-12-12): 5 findings. Fixed: forks were bounded by the mapping, not the
  archive's range (an archive inside MacBinary could hand back the wrapper's bytes after it: now `.truncated`, tested);
  nesting was unbounded, making naming quadratic in depth (now refused past 512 levels: `Record.checkDepth`, tested);
  BinHex read-through swallowed cancellation and disk errors (now thrown; a damaged encoding still falls back to the
  wrapper); the temporary file's close wasn't Disk's (`MappedFile.closeTemporaryFile`); an untyped catch; stale docs.
  Rejected: reading names per archive as UTF-8 only when every one validates turns all names to Mac Roman if one is cut
  mid-character at 31 bytes; unar decides per archive the same way, and no sample shows it.
- **Step 2, done** (2026-12-12). Methods 2 (headerless LZW), 3 (Huffman), 5 (LZAH), 8 (MW), and 15 (Arsenic) decode
  (BytesCompression's `RESULTS.md`), behind `DecompressionFormat.stuffIt(StuffItCoding, decodedSize:)`. Every corpus
  fork of these methods decodes to its CRC and matches unar byte for byte; StuffIt 1's "new DES" forks (methods 19 and
  24, no encryption bit) fail as in unar. Adversarial reviews: the classic decoders' (one defect, LZAH's sizes near
  `Int.max`, fixed with a test); Arsenic's ran after the merge: it found a decoder continued after a throw without a
  reset could write past its block (now latched: every call throws `.invalidValue` until a reset; tested with the
  reviewer's 11-byte stream, which traps without the latch), and its memory doc.
- **Step 4, Brimstone, Deflate, RC4, StuffIt 7's catalogs** (2026-12-12). Brimstone (`StuffItBrimstoneDecoder`, an
  agent's, merged unchanged) decodes catalogs and data streams; Deflate (the container reads the window byte, 15) and
  RC4-obscured streams (2 bytes, a key byte, RC4 over stored bytes) through `ForkReader`. The samples use Deflate 105
  times, Cyanide 71, Iron 15, Brimstone 13, RC4 5 (encrypted ones included), Darkhorse once (behind M68k preprocessing, which nothing decodes),
  and 3 streams name a compression 7 (unknown; probably JPEG). StuffIt 7's Mac catalogs, which unar fails on, differ
  from XADMaster's reading in one place: key 10's strings each start at a whole byte (XADMaster reads the first length
  from the count's partial byte, running off the catalog). A second catalog after the files (StuffIt 7's archive
  comment, named by a type 9 element) describes no object: each catalog now covers the objects listed since the last,
  one with none is skipped. `slnkrhap` Finder information makes a symbolic link to its data fork (Final Vinyl.app's
  framework links match unar's). Tests: Deflate in stored blocks across 7-byte element blocks (and window 14, a cut),
  RC4 against a keystream written in the test, a link extracted. The cross-block carry in `decodeX` (a unit a decoder
  leaves unconsumed at a block's end) isn't reached by Brimstone or Deflate, which consume all they're given.
- **Step 3, done** (2026-12-12). The StuffIt 5 container (`StuffIt5.swift`: XADMaster's reading, folders found by
  header offset with a binary search, placeholder folder headers skipped, entry version 1's longer block, comments);
  every container parses into one `Record` per entry (forks, Finder info, raw dates, name ranges), so entries,
  extraction, and verification don't know the container. Names: UTF-8 when every name is valid UTF-8 and one isn't
  ASCII (StuffIt on Mac OS X wrote UTF-8; unar's charset detector decides per archive too), else Mac Roman (Disk's
  `MacNames.appendUTF8`). Keys on forks of any length are skipped and the fork marked encrypted (XADMaster refuses the
  archive for a key on an empty fork, as StuffIt 7 writes). Windows self-extractors: the archive at the PE overlay or
  32 bytes past it (StuffIt 6.5 and 7 for Windows put a constant tag first); StuffIt X ones recognized and refused.
  Corpus: 119 archives open (39 classic, 80 StuffIt 5 and Mac `.sea`), 1,226 forks decode to their CRCs, 749 refused
  (Arsenic, mostly); compared with unar item by item, 968 items match (one sample unar and this both find damaged:
  `Jaz_Install_4.3.img_.sit`, its CRC wrong).
- **Step 0.5's read-through, done** (2026-12-12). `Archive.open` reads a StuffIt archive inside MacBinary, AppleSingle
  (both in place: `StuffItArchive(file:range:path:)` on the wrapper's mapping) and BinHex (decoded, its CRC checked, into
  an unlinked temporary file: Disk's `MappedFile.unlinkedTemporaryFile()`), from NativeMacEncodings'
  `dataForkPrefix(_:)` and `dataForkMapping()`; anything else inside, or an archive this can't read (StuffIt X,
  damaged), falls back to the wrapper's file. The expanded folder of `old.sit.hqx` is `old`. Tested on the same archive
  plain and in all three wrappers (classic and StuffIt 5: the same entries and failures), and `.exe` detection. The
  wrapper's own resource fork and Finder info aren't carried into the archive (nothing in the corpus needs them).
- **Step 1, started.** Bytes' `CRC16ARC` (check value 0xBB3D; table generated, every entry tested). BytesCompression's
  `StuffIt13Decoder` (method 13) on the shared decoder shape, its fixed sets generated from the reference source by
  `BytesCompression/Generators/stuffit13-tables.pl`, codes through `HuffmanTable.CanonicalCode` (LSB-first streams by
  `bitReversed`; up to 24 bits). Checked: all 433 method-13 forks of the corpus's classic archives decode to their
  CRC-16s (whole; 7-byte pieces into 100-byte rooms; without a size, where every stream's end code falls exactly at
  its size), by a probe (since replaced by NativeStuffIt's `CorpusTests`, every sample's forks against unar); round trips of all
  five fixed sets and stored codes (every offset size, shared and not), trickled input, cuts at every byte, malformed
  codes (`StuffIt13DecoderTests`). Two bugs found and fixed on the way: a margin compared in bits against one in bytes
  (a loop with nothing to do), and the stated size checked before the input's end (a cut stream "finished").
  Then, for the user's standing requirements (no allocations or system calls, vectorized, fast tests and benchmarks):
  a sliding linear window with `LZCopy.match` (−29% instructions, −20% time: 2.68 ms for 2.43 MB, 908 MB/s; zero
  mallocs, syscalls, context switches, with a zero threshold); a third bug, found by the corpus's large forks (`.finish`
  taken as the end before all input was staged); the fast tests at 0.54 s (corpus forks, every cut, and the whole
  corpus in the bulk set); `StuffItTestArchives` (BytesCompression's fork lister for tests and benchmarks).
  Then: `DecompressionFormat.stuffIt13(decodedSize:)` and `stuffIt(method:decodedSize:)` (every format's `Decompressor`
  tests include it); a fourth fix, streams ending themselves without `.finish` (the shared shape; a tail mode decodes the
  last symbols one at a time, and a short stream's codes, rolling back what reads past the staged input). Reviewed
  (decoder and package): a stated size ending inside the match that crosses the slide line slid undelivered bytes (a
  debug assertion; release output right): the stated size now ends the stream before a slide; the slack is zeroed after
  compaction too. Re-benchmarked unchanged (24.0 M instructions, zero mallocs, syscalls, context switches; `vector128`).
- **Step 0.5, started.** Design reviewed (10 findings, all accepted, below). Disk part 1 landed (an agent):
  `FileOutput.writeResourceFork`, gathered forks written in the finishing job, larger ones appended, order-free, forked
  files plain and never prepared; part 2 (shortfalls, blob forks, progress) landed too. Reviewed: two defects confirmed
  by probes and fixed, each with a test that fails without its fix (a fork too big to gather arriving between staged
  data writes made the file twice: the staged data now streams into it; a superseded forked job's progress sum
  trapped on a hostile size: saturated); a partial fork's removal now goes through `Sys` and fails the file if it fails.
  Not fixed: a blob fork for a hard link of a forked file (no format makes one), refused forks counted in
  `storedBytes` (as documented). `MacNames` (with `appendMacRoman(_:to:)`, names into a caller's buffer),
  `FinderInfo`, and `Timestamp(macLocal:)`/`(appleSingle:)` moved into Disk; NativeMacEncodings uses them (its 38
  tests pass). Read-through (MacBinary, AppleSingle, BinHex around a `.sit`) is still to do.
- **NativeStuffIt, started.** The classic container (signatures, headers, folders, names, dates, Finder info),
  `contents(of:fork:)`, `verify()` through a `ForkReader` reusing one `Decompressor` and a 1 MiB buffer. Fast tests on
  built archives (folders, names, damage, unsupported methods) and two samples; bulk: all 39 samples with a classic
  signature at their start open, 700 forks match their CRCs, 57 refused (methods 2, 15, …, encryption), none fail.
  Extraction through Disk: each writer decodes its file's forks with its own `ForkReader` (`WriterLocal`), the resource
  fork through `writeResourceFork`, Finder info and dates as metadata, paths kept as bytes (`PathWalker`). Compared
  with `unar` item by item (bulk): 584 items, the same paths, data, forks, Finder info, and dates (an hour apart at most
  since 1970: unar applies today's UTC offset). Review fixes: bit 0x10 on a file isn't encryption and a resource fork
  needs a size (as XADMaster reads them), `contents(of:)` reserves at most 16 MiB from a header. NativeArchives:
  `ArchiveFormat.stuffIt` (classic signatures; StuffIt 5 and X recognized, unsupported), `StuffItReading`, `unwrap`
  lists, tests, expands, and `--info`s classic archives; the expansion's warning names files left without forks.
  Benchmarks (`NativeStuffIt/RESULTS.md`): verifying takes 2 mallocs whatever the entries (thresholds), extraction's are
  fixed per run. Next: Unwrap's document types, read-through, then step 2's methods.

## What "done" means

- Unwrap and `unwrap` expand `.sit` (classic StuffIt 1.5–4.5 and the StuffIt 5 format), Mac `.sea` (the same bytes as a
  `.sit`), and `.sitx` (StuffIt X), with resource forks, Finder type, creator and flags, and dates. `unwrap` also opens
  Windows self-extractors (`.exe`) that carry a StuffIt 5 or StuffIt X archive; the app doesn't claim `.exe`.
- A wrapped archive (`.sit.hqx`, `.sea.bin`, `.sit.bin`, AppleSingle) expands to the archive's contents in one step, as
  StuffIt Expander did, with the wrapper's resource fork and Finder info available to the archive (step 0.5).
- Every stored checksum is verified: CRC-16/ARC per classic and StuffIt 5 fork, except Arsenic's, which is one CRC-32
  over its whole output; CRC-32 per StuffIt X data element (after the preprocessor). A mismatch is the same "damaged"
  answer every format gives.
- What isn't supported says so with a typed error naming the method, preprocessor, or encryption scheme
  (`unsupportedMethod`, method first, then the entry's name), never "damaged".
- Correctness, per sample, in one of three classes recorded in the corpus's manifest:
  - **unar-checked**: the extracted tree equals `unar`'s (contents, forks, Finder info, flags, names; dates under a
    fixed `TZ`, by the written rule below), with a written list of deliberate differences;
  - **checksum-checked**: `unar` fails, and every stored checksum passes;
  - **unchecked**: no checksum covers it (recorded, never claimed as verified).
- Speed: decoder throughput measured by package-benchmark on the corpus's largest forks of each method (instructions
  and time), faster per byte than XADMaster where a comparison is possible; `Tools/compare-runs` against `unar` on the
  three samples over 1 MB; many forks expanded in parallel through Disk.
- The usual gates: no warnings, swiftformat, fast and bulk tests (truncation at every cut, trickled input, hostile
  sizes and indexes), zero-malloc thresholds on the decoders' steady state, DocC links checked.

## The references

| Tool | What it reads | Use |
|---|---|---|
| `unar`/`lsar` 1.10.8 (The Unarchiver's XADMaster; Homebrew, installed) | Classic methods 0, 1, 2, 3, 5, 8, 13, 14, 15 (not 6); StuffIt 5; StuffIt X methods 0–6 with preprocessors English and x86 only; classic and StuffIt 5 encryption. It fails on every Windows SEA in the corpus, StuffIt 7's `.sitx`, encrypted `.sitx`, and method 7 | The oracle where it succeeds: `lsar -j` manifests, `unar` trees, `Tools/compare-runs` timings |
| XADMaster 1.10.8's source (LGPL-2.1), `Tools/test-data fetch stuffit-reference-sources` | as above | Format knowledge. Read to understand the formats, as unrar's source was for RAR; the Swift is written from that understanding and the archives, not translated line by line |
| The archives' own checksums | every fork or element that has one | The oracle past `unar`, including any decoder reverse-engineered from samples |
| deark (jsummers/deark, MIT) | Classic StuffIt | A tie-breaker if built from source in `~/Scratch` (not installed), only if `unar` and the checksums disagree |

## Where the code goes

- **`NativeStuffIt`**, a new package like NativeRar and Native7z: the three containers, entries, forks and Finder info,
  the content source, extraction and verification through Disk's `Extraction.run`, `StuffItError` (typed throws), and
  the classic cipher (local: it exists only for this format).
- **The decoders in BytesCompression**, as RAR5's is, on the shared shape (limits at `init`, `reset(…)`,
  `decompress(_:into:) -> TransformProgress`, `~Copyable`), reached through `DecompressionFormat` mappings. They find
  their own end (StuffIt X's English output has no stated length); Blend's sub-decoders report exactly the input they
  consumed. StuffIt-only codecs go in `Sources/BytesCompression/StuffIt/`.
- **Shared primitives** (new ones where their second users can reach them):
  - LZW (method 2): `LZWDecoder` gains a headerless `reset(maximumBits:blockMode:)` that can finish empty, and a
    `DecompressionFormat` case.
  - Deflate (StuffIt X): `DeflateVariant.stuffItX`, HDIST in 6 bits (up to 64 counts; an error only when a distance
    code past 29 is used).
  - New `RLE90Decoder` (classic method 1, XADMaster's edge rules); BinHex adopts it only if it measures no slower.
  - New `InverseBWT` (32-bit links, block limit at `init`; Arsenic, Cyanide, Iron), `InverseST4` (Iron),
    `CarrylessRangeCoder` (Brimstone and Cyanide in one mode, Iron and Darkhorse in the other). bzip2 keeps its own
    fused inverse unless the shared one measures no slower.
  - New PPMd variant G (Brimstone) with its suballocator; Native7z's variant H stays as it is.
  - CRC-16/ARC in Bytes beside CRC-32.
  - Names (MacRoman), Mac dates, and Finder info move from NativeMacEncodings into Disk as public API (step 0.5).
  - MD5 and RC4 in BytesCrypto when step 5 needs them, documented as for reading old archives.
- **NativeArchives**: a `StuffItReading` adapter, an `Archive.Reader` case, `ArchiveFormat.stuffIt(StuffItFormat)`,
  extensions `sit`, `sea`, `sitx`; magic detection (`SIT!` and the `ST??` variants with `rLau` at offset 10;
  `StuffIt (c)1997-`; `StuffIt!`, and `StuffIt?` reported unsupported; Windows `MZ` by its PE overlay, step 3). The
  Mac-encoded adapter reads through to a StuffIt archive inside (step 0.5).
- **Unwrap**: imports `com.stuffit.archive.sit` (sit, sea) and `com.stuffit.archive.sitx`, which CoreTypes declares.

## The containers

1. **Classic** (`SIT!`, `STin`, `STi0`–`STi9`, `ST00`–`ST99`, all with `rLau` at offset 10): a 22-byte archive header,
   then 112-byte entry headers (CRC-16/ARC over the first 110 bytes) with both forks' methods, lengths, and CRC-16s;
   folders as start (0x20) and end (0x21) markers (as XADMaster reads them: an end without a start is ignored, a folder
   left open ends with the archive, a header CRC mismatch stops the archive). Names are 31 MacRoman bytes at most. A method
   byte's 0x80 is encryption; 0x10 on a folder means it contains encrypted items, and nothing on a file (XADMaster
   decodes the low 4 bits; a resource fork exists only with a non-zero size).
2. **StuffIt 5** (`StuffIt (c)1997-…Aladdin Systems…`): 80 bytes of text with wildcard years, version 5 and flags at
   82–83, optional blocks by flag; entries read in sequence (directory pseudo-entries skipped, parents looked up among
   directories already read), per-fork methods (0, 13, 15 in practice), a header CRC-16 checked only once the corpus
   shows it holds; offsets relative to the archive's start.
3. **StuffIt X** (`StuffIt!`): elements with P2 variable-length integers and bit-level block framing; the catalog is a
   compressed data element; data elements name a compression algorithm, a preprocessor, and a checksum algorithm; data
   shared by several forks (solid). Fork indexes bounded by the forks declared, parents resolved without cycles.
4. **Windows self-extractors**: the archive (StuffIt 5 or StuffIt X) at the PE overlay or within 0x40 after it.
5. **Split archives** (B0 56 00, 100-byte part headers): joined, then read through.

## The decoders

| Method | Where | Corpus | Notes |
|---|---|---|---|
| Classic 0 none | — | 1 | |
| 1 RLE90 | `RLE90Decoder` | 0 | Written only with a sample |
| 2 Compress | `LZWDecoder` | counted in step 0 | 14-bit, block mode, no header |
| 3 Huffman | new | 1 (fails unar's CRC) | A tree stored as bits, then codes |
| 5 LZAH | new | 2 | LHarc's adaptive Huffman; the initial window is an open question |
| 6 Fixed Huffman | step 7 | 1 | `unar` can't read it: checksum-checked only |
| 8 MW | new | counted in step 0 | Miller–Wegman LZW |
| 13 LZ+Huffman | new | the default | LZ77 with Huffman tables (fixed sets or stored) |
| 14 Installer | new | 0 | Written only with a sample |
| 15 Arsenic | new, `InverseBWT` | 188 forks | A 26-bit arithmetic coder with 9 models, MTF, its own randomization table; one CRC-32 over the output |
| X 0 Brimstone | PPMd variant G | catalogs (StuffIt 7) | Order and memory per element; memory limit at `init` (exponent to 31) |
| X 1 Cyanide | `InverseBWT`, `CarrylessRangeCoder` | unar-checked | M1FF-2, not MTF; block size a raw UInt32, limited |
| X 2 Darkhorse | `CarrylessRangeCoder` | 0 | LZ77, window `1 << byte` (≥ 1 MiB), limited |
| X 3 Deflate | `DeflateDecoder.stuffItX` | 0 | |
| X 4 Blend | new | 0 | Sub-blocks found by 0x77 markers; sub-decoders' exact input |
| X 5 obscured | RC4 | ? | A one-byte key |
| X 6 Iron | `InverseBWT`/`InverseST4`, `CarrylessRangeCoder` | unar-checked | Raw blocks too |
| X 7 (JPEG, probably) | out of scope | 2009–2010 samples | Research item: no reference |
| X preprocessors English, x86 | new | 0 | English: unsupported (the user's decision, 2026-12-12: its dictionary is XADMaster's LGPL data; typed `unsupportedMethod`), x86 only with a sample |
| X preprocessors BIFF, PEFF, M68k, SPARC, TIFF, WAV, WRT | step 7, only with samples | ? | CRC-32 covers the preprocessed output, so a wrong guess is caught |

## Order

0. **Corpus and references** (in progress): the `stuffit-samples` download set (pinned URLs, SHA-256s), `coverage.tsv`
   with counts per method, and reference manifests made at generation time under a fixed `TZ` (`lsar -j`, `unar`'s
   trees with forks and xattrs), each sample's oracle class; XADMaster's source as `stuffit-reference-sources`.
0.5. **Mac plumbing**, reviewed on its own: the shared Mac names, dates, and Finder info target; Disk's output for
   resource forks written by workers (or decoded serially while planning, bounded); read-through of MacBinary,
   AppleSingle (slices of the mapped file), and BinHex (decoded to memory or a temporary file under a limit), carrying
   the wrapper's resource fork and Finder info.
1. **Classic container, methods 0 and 13, end to end**: parsing, extraction with forks and Finder info through Disk,
   verification (CRC-16/ARC), the NativeArchives adapter, `unwrap`, Unwrap's document types.
2. **The other classic methods**, by the corpus's counts: 15 (Arsenic), 2, 5, 3, 8. Each with a fast test (one
   sample), a bulk test (every sample with it), truncation and trickle tests, and a codegen check of its hot loop.
3. **StuffIt 5** container, Windows self-extractors, then read-through of wrapped archives end to end.
4. **StuffIt X**: framing and P2 → Cyanide and Iron (the `unar`-checked ones) → the container with a Cyanide catalog →
   Brimstone (PPMd G) → StuffIt 7's catalogs → Darkhorse, Deflate, RC4, Blend, x86 as samples allow.
5. **Encryption**: classic (needs 0.5's resource fork for `MKey`) and StuffIt 5 (RC4 + MD5), each only with a sample
   whose password is known; `credentials` through NativeArchives as ZIP and 7z take them.
6. **Split archives**.
7. **Beyond `unar`**: method 6, the StuffIt X preprocessors the corpus has, checked by their CRCs.
8. Benchmarks, records (`NativeStuffIt/RESULTS.md`, `LESSONS.md`, PACKAGES.md, AGENTS.md's table).

The biggest steps (0.5, the classic and StuffIt X containers, Arsenic, Brimstone) get their own adversarial reviews.

## Dates

Classic and StuffIt 5 dates are seconds since 1904 in local time with no zone. Ours converts with the zone's offset at
that date (as MacBinary's already do); `unar` uses the offset now, so the two differ by an hour across daylight saving
time. Listed as a deliberate difference; manifests and comparisons run under one fixed `TZ`. StuffIt X stores Windows
FILETIMEs (UTC).

## Step 0.5 design: resource forks written by workers, read-through, shared Mac helpers

Revised after its own review (below). Today every extended attribute comes from the planner as bytes (`attachments`,
applied after the writers), and `FileOutput` writes only the data fork, so a fork a worker decodes would have to be
decoded serially while planning.

**Disk: a resource fork the source writes.**

- `Planner.file(…)` takes `resourceForkSize: Int` (default 0: none). Only `file(…)`: large and streamed files keep
  forks as attachments, bounded by `maximumResourceForkSize`. BinHex over 1 MiB is unchanged. NativeStuffIt decodes
  inside `ContentSource.write`, and `FileOutput` streams big data forks anyway. A size over `UInt32.max` is refused when
  planning, since `fsetxattr`'s position is 32-bit and StuffIt X's lengths are 64-bit. The size rides in the file job's
  unused `count`, so the job ring doesn't grow.
- A forked file is never stored APFS-compressed, since setting `com.apple.ResourceFork` decompresses it (§3). It is
  stored plain and counted plain. It isn't prepared at first; carrying a fork in the arena when `size + fork ≤
  largestPreparedFile` is a measured follow-up.
- `FileOutput.writeResourceFork(_ bytes: RawSpan) async throws(DiskError)`. The fork's next bytes, in order, are
  **order-free with the data fork**. StuffIt X's solid streams can give a file's fork before its data, and classic
  StuffIt stores it first.
  - A fork up to `stagingCapacity` (1 MiB) is gathered in a fork buffer the writer owns. The buffer is allocated once
    per writer, on first use, and costs nothing per file.
  - The gathered fork is written in the finishing lane job: fork, quarantine, `fsetattrlist`, `close`. That is one
    `fsetxattr` and no extra lane hand-off, which also meets exFAT/FAT's 286-byte minimum on a first write.
  - A larger fork is appended by position as it comes, with the file created on its first piece: a fork before the
    data puts the data on the streaming `pwrite` path. Disk tracks the offset, so gaps can't happen.
  - Sizes: more bytes than planned, or fewer by `complete()`, are `invalidMetadata`, as for the data fork.
  - Under `ExistingItemPolicy.skip` there is no descriptor: the bytes are counted and not written.
- **Volumes:**
  - A 0-byte fork is never written.
  - On `ENOTSUP`/`EOPNOTSUPP`, or `EINVAL` for a fork under 286 bytes, the data fork is kept. A Resource Manager fork
    is at least a 256-byte header plus a 30-byte map, so a smaller one is damaged. The new `VolumeShortfalls` kind
    "made without its resource fork" is counted, as quarantine's is.
  - The same goes for the attachments path, which fails small forks on FAT today (a bug that predates this design).
- **A planner blob with a fork for the same file:** the deferred pass (`PostPasses`, which already finds the fork with
  `setsResourceFork`) skips the blob's fork entry and counts a duplicate. Positioned writes overwrite in place, so
  applying both would mix the bytes.
- **Progress:** fork bytes count everywhere a file's bytes do: `complete()`, `.skip`, superseded jobs, and the
  planner's drop, refuse, failure and hidden paths. They count in `finishedBytes` but not in `StoredForm.resourceFork`
  or the report's `fork` counter, which mean APFS compression. `ExtractionReport` gets `resourceForkBytes`, and
  `fileBytes` stays data only, as today. `ExpectedWork` is the client's sum, and its documentation says to add forks.
- **Order:** data, then the fork, then quarantine, then one `fsetattrlist`. `fsetxattr` checks the file's mode, and
  locking flags come last.
- **Copies:** a fork goes with hard links and `COPYFILE_XATTR` copies. `fileCopy(ofPath:)` copies data only, so StuffIt
  X's repeated entries are each written, not copied.

**Read-through**, in `Archive.open`, so `format`, `list`, `verify` and credentials describe the inner archive. Scoped to
StuffIt inside MacBinary, AppleSingle and BinHex.

- MacBinary and AppleSingle: the data fork is a range of the mapped file, with no copy. NativeStuffIt opens from a
  `(MappedFile, Range)`, and the inner archive owns the mapping.
- BinHex: decoded at open into an unlinked temporary file in `$TMPDIR` (`open`, `unlink`, write, map), owned by the
  Archive and freed by `close()`. Nothing is left behind on success, failure, cancellation or a crash. The output is
  capped by what RLE90 can expand the input to, and the loop checks cancellation.
- The wrapper's resource fork, Finder info and name go to the inner archive as a `MacWrapper` value. StuffIt reads
  `MKey` and the `SitC` comment from it.
- An inner archive whose open throws a typed unsupported error (encrypted `.sitx`, method 7, …) falls back to
  extracting the wrapped file, as today.
- The expanded folder's name drops compound endings (`.sit.hqx`, `.sit.bin`, `.sea.hqx`, `.sea.bin`, `.sitx.bin`,
  `.sitx_.bin`). The outer file's name wins over the wrapper header's.

**Shared Mac helpers:** public in the Disk module, not a `package` target (separate packages can't see `package`
symbols). `FinderInfo` and `Timestamp(macLocal:)`/`Timestamp(appleSingle:)` follow `Timestamp(windowsFileTime:)` and
`AppleDouble`. The MacRoman names write into a caller's buffer. NativeMacEncodings moves to them, and its tests pass
unchanged.

**Tests:**
- Disk:
  - forks of 0, 285, 286, 1 MiB and 1 MiB + 1 bytes;
  - before and after data, in one call and many;
  - too many and too few bytes;
  - a compressed policy stored plain;
  - `.skip`, superseded, and a blob's fork skipped;
  - exFAT and FAT32 volumes (`TestVolume`) for the shortfall;
  - quarantine and times set after the fork;
  - a failure removes the file;
  - zero mallocs per file in the steady state, with a threshold.
- Read-through:
  - each wrapper around a classic archive, its fork and Finder info reaching the parser;
  - BinHex's temporary file gone after close, failure and cancellation;
  - the fallback on an unsupported inner archive;
  - folder names.

### Step 0.5 review (2026-12-12): 10 findings, all accepted

| # | Finding | Resolution (above) |
|---|---|---|
| 1 | exFAT/FAT refuse a first fork write under 286 bytes (`EINVAL`) and an empty one (probed again on exFAT: 285 fails, 286 works, appends after work) | Forks gathered and written once; none for 0 bytes; a shortfall, not a failure, on `ENOTSUP` or a small fork; the attachments path too |
| 2 | Large and streamed files have no `FileOutput` to write a fork | Only `file(…)`; the others keep attachments |
| 3 | StuffIt stores the fork first, and StuffIt X interleaves forks | Order-free forks |
| 4 | "Never prepared" plus a lane job per fork is the slowest path for the common small forked file | Gathered, written in the finishing job; arena forks measured later |
| 5 | `package` doesn't cross packages | Public in Disk |
| 6 | No destination at open; the staging directory is published output | An unlinked `$TMPDIR` file the Archive owns, capped |
| 7 | Read-through in `extract` leaves `list`, `verify` and credentials describing the wrapper | In `Archive.open`, scoped to StuffIt, falls back to the wrapped file; compound endings |
| 8 | Positioned writes overwrite in place: a blob's fork would mix with the worker's | The blob's fork is skipped; offsets tracked; > `UInt32.max` refused |
| 9 | Progress has more sites than one | Listed; `resourceForkBytes` in the report |
| 10 | `fileCopy(ofPath:)` copies data only | Repeated entries written each |

## Decisions to revisit

- **A stated size shorter than the stream ends it** (2026-12-12, the user's decision: keep it). StuffIt's decoders stop
  at the entry header's size and report `.finished`, as XADMaster does, though the stream goes on; the shared decoder
  shape says a size the container states is exact, so more output past it is `.mismatch`. Changing it means: the
  decoders keep decoding past the size to the end code and fail if anything follows (method 13 has an end code; methods
  without one, Huffman and LZW, end at the size anyway); check the corpus first (all 433 method-13 forks end at their
  size today, so the change would refuse none of them, but archives from other writers may differ).

## Risks

- **The corpus decides the scope.** Without a sample using a method, it isn't written (nothing to test it against).
- **StuffIt X's undocumented preprocessors** may be impossible without samples, and need a checksum that covers the
  preprocessed bytes; if the CRC covers the output only, a wrong filter is still caught, but finding a right one may
  take many guesses.
- **Mac dates**: classic StuffIt stores local time since 1904 with no zone; follow `unar`'s interpretation and record it.
- **Names**: 31-byte MacRoman names with `/` and `:` in them; Disk's contained paths already refuse traversal, the
  mapping of `/` follows `unar`.
- **Licensing**: XADMaster is LGPL-2.1. The format knowledge is used; its code isn't copied.
