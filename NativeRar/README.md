# NativeRar

RAR archives in Swift: RAR 5.0 and later (RAR5's container, compression algorithms 0 and 1, which RAR 5 to 7 write),
single archives, self-extractors, and volume sets, listed, verified, and extracted through Disk. RAR 1.5–4.x archives
are recognized and refused for now (`RarError.unsupportedVersion`). The decoder is BytesCompression's `RAR5Decoder`;
checksums are Bytes' CRC-32 and BytesCrypto's BLAKE2sp. Writeups/RAR-Plan-2026-12-09.md is the plan (this is its
step 3, RAR5).

```swift
import NativeRar

let archive = try RarArchive(path: "/tmp/set.part2.rar")   // any volume of a set
for entry in archive.entries { print(entry.path, entry.kind, entry.size ?? 0) }
let failures = try await archive.verify()                    // `unrar t`
let summary = try await archive.extract(to: "/tmp/out")      // `unrar x`, with unar's modes
```

## What it reads

- **Container**: the signature at the start or in the first 4 MiB (a self-extractor's stub before it, unrar's rules);
  main, file, service, encryption, and end headers, each CRC-checked; extra records (encryption, BLAKE2sp hash, times
  to the nanosecond, versions, links and file copies, owner). The archive comment (`CMT`) is read; quick-open,
  recovery, ACL, and stream service headers are skipped.
- **Volumes**: `name.partN.rar` and `name.rar`, `name.r00`, …, found from any volume as unrar finds them (a first
  volume may be `name.part1.exe`); each mapped once. A missing volume is an error naming it; one that isn't the set's
  (its number, its solid flag, a split file that doesn't continue) is refused. A split file's parts are checked against
  the checksums each volume records for its part.
- **Data**: stored files from the mapping; compressed files through `RAR5Decoder` (dictionaries up to 4 GiB by default,
  unrar's limit; RAR7's up to 64 GiB with `maximumDictionarySize`), solid streams decoded once in order. As unrar, a
  file is right when its checksum is (a file whose data ends before its stated size, without a checksum, is written as
  far as it goes), and its data is the decoder's output up to its stated size (`UnpWriteData`): the rest of a filtered
  block written past it is dropped, and not checksummed. A compressed file with no data at all is decoded (to nothing)
  and checked.
- **Memory**: the catalog keeps 88 bytes an entry, its names in one arena; stream tables cost their files, not the
  sizes they claim; decoders' windows come from a budget (`decoderMemory`, 1 GiB), granted to streams in order.
- **Encryption**: parsed, not decrypted yet. Encrypted files fail with `passwordRequired` (no password) or
  `unsupportedFeature` (a password given); an archive with encrypted headers can't be opened. AES-256-CBC and
  PBKDF2-HMAC-SHA256 slot in at `Decryption` (Encryption.swift).

## Extraction

As Native7z's: Disk's `Extraction.run`; small compressed files decoded by the writers in parallel; solid streams and
large files decoded by stream workers into chunks the writers write as they arrive; stored files written from the
mapped volumes. As unrar extracts: older versions of files skipped, symbolic links whose targets leave the destination
skipped (absolute, or more `..` than the link has directories), Windows links and junctions converted (`\??\` dropped,
`\` made `/`), hard links made as hard links, file copies as copies, modification times to the nanosecond. Modes as
`unar` leaves RAR entries: 0666 for files and 0777 for directories less the umask (`appliesUnixModes` applies a Unix
archive's modes instead, as unrar does).

A file copy is made from the extracted source, as unrar copies it, never decoded again: planned with Disk's
`Planner.fileCopy` (the copy's path claimed as a file, duplicates and existing items settled like any file's), made
after the writers from the destination's source (`fcopyfile`, data only) with the copy's own mode and times. Copies' and
hard links' targets are resolved as unrar's `ConvertPath` resolves them. A stream whose files
Disk won't write (failed, dropped as duplicates, or the extraction stopped) isn't decoded further; one whose file is
skipped as an existing item still is, as Disk doesn't tell a source (a proposed `FileOutput.isSkipped`).

## Tests and test data

`swift test` (debug) runs the fast set; `BULK_TESTS=1 swift test -c release` adds every cut and flipped byte of the
small samples and the corpora's verification. They read `TestData/rar-samples` (`Tools/test-data fetch rar-samples`:
the samples and unrar 7.30's verdict on each), `TestData/rar-extractions` (TestDataGenerators/make-extractions.sh:
what unar and unrar extract from each RAR5 sample), and `TestData/rar-corpora`; each suite is skipped, saying why,
without its set. RESULTS.md has the outcomes and the benchmarks.

## The unRAR licence

The decoder (BytesCompression's `RAR5Decoder`) and this package's container rules are derived from unrar's source:

> UnRAR source code may be used in any software to handle RAR archives without limitations free of charge, but cannot
> be used to develop RAR (WinRAR) compatible archiver and to re-create RAR compression algorithm, which is proprietary.
> Distribution of modified UnRAR source code in separate form or as a part of other software is permitted, provided
> that full text of this paragraph, starting from "UnRAR source code" words, is included in license, or in
> documentation if license is not available, and in source code comments of resulting package.
