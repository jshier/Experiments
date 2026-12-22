# NativeLha: how it's built

LHA archives (`.lzh`, `.lha`, LArc's `.lzs`), 2026-12-22. The plan, with what was considered and declined, is
`Writeups`' New-Formats plan and its stream D design; numbers are in `RESULTS.md`.

## Pieces

| Piece | Where | Who else could use it |
|---|---|---|
| `LHADecoder` (`-lh4-`–`-lh7-`, `-lhx-`, LHARK), `LZHUFDecoder` (`-lh1-`), `LArcDecoder` (`-lzs-`, `-lz5-`) | BytesCompression, `LHA/` | StuffIt's method 5 is `LZHUFDecoder`; ARJ 1–3 and Zoo's `lh5` have the same blocks, so each should be another `LHADecoder.Parameters` (unchecked) |
| `PairedCodeTable` (lookups with literal pairs, rules as a type) | BytesCompression | RAR, LZX |
| `CRC16ARC`, folded; `CRCFold` | Bytes | classic StuffIt, StuffIt 5 |
| `CodePage932`, its `Evidence`; `CodePage1252` | Bytes | ZIP and RAR names from Japanese Windows |
| `PayloadPump` | Disk | ZIP's three writers, classic StuffIt's `ForkReader` |
| Headers, names, Mac files, extraction | here | |

## Decisions

- **Headers are walked twice.** The first counts entries and name bytes and gathers what the names say about their encoding; the
  second fills two arrays reserved at the right size. Opening makes 4 allocations for 200 entries or 2,000.
- **One encoding for the archive's names.** LHA says nothing of it. UTF-8 where it's valid; else code page 932 if all the archive's
  names together are likely to be (`CodePage932.Evidence`), else each entry's system decides (Mac Roman, Latin-1, 437).
  `LhaNameEncoding` overrides all of it but a header that names its own; the archive layer doesn't expose that yet.
- **Separators.** 0xFF splits the stored bytes (it's in no character of 932 or UTF-8), `\` and a link's `|` are looked for in decoded text
  (they're half of `ソ` and others). Backslashes separate only at levels 0 and 1.
- **Nothing trusts a size.** Contents come in pieces of a megabyte, however many bytes a header claims: seven bytes of `-lh5-` can be
  16 MiB, so no ratio could refuse a size. Cancellation is checked between pieces.
- **A damaged header ends the archive**, and is never silent: nothing says where the next one is, so what's before it is extracted, then
  `damage` (with the header's offset) is reported, by `list`, `info`, and `cat` too (`Archive.damage`). The clean ends are a 0 byte (what follows
  it is ignored), the file's end, and CP/M's 0x1A padding. Anything else after an entry is damage, as is a folder's or link's data running past
  the end. A damaged first header is an error: an archive behind a program is looked for only in a program (`MZ`, the Amiga's hunk header, or
  a name that says so).
- **Stated sizes are exact** for the static Huffman methods: a stream going on past its size, in a match or its block, is a mismatch. `-lh1-`,
  `-lzs-`, and `-lz5-` stop at the size (StuffIt's readers do, and nothing in those streams says what's left); the CRC judges them.
- **Mac files.** MacLHA packs a MacBinary header and both forks as one stream. It's recognized when the archive is opened, so listings
  show the forks' sizes: 128 bytes are decoded of entries marked `m`, and of level-0 entries (which have no mark) of a size that is a
  multiple of 128. The header must match the entry's name, date, and size. The CRC covers the whole stream.
- **Every file is decoded by the writer that writes it.** One `PayloadPump` a writer; files of 4 MiB or more decode in a child task
  beside the writes.

## Where lhasa does otherwise

`CorpusTests.differences` lists the archives; the reasons:
all-capital names stay as stored (lhasa lowercases them); `..` in a path is refused (lhasa drops it); files without a name become
`Untitled`, `Untitled 2` (lhasa skips them); a later entry of a path replaces the earlier; a file that fails is removed; MacBinary
headers are taken off at level 0 too; OS-9's permissions aren't read; pm1 and pm2 aren't decoded.
