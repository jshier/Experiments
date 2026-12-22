# Archive formats still to support (2026-12-22)

**Revised the same afternoon**, after 1.4.0. Items 2 to 6 of the morning's list (below, kept for its findings) were built that day.
This is the list now.

## What's left, in priority order

Checked by making one of each and running `unwrap test`, by `7zz i` and Archive Utility's declared types, and by a sweep of all
22,935 files in `TestData`'s archive sets with `unwrap`, `7zz`, and `unar`. Demand is still judgement.

| # | Format | Why here | What's missing | Size |
|--:|---|---|---|---|
| 1 | Sparse files in tar | **macOS's own `tar` writes them** for any file with holes (VM, simulator, and Docker disks), and one refuses the whole archive | pax `GNU.sparse` 0.0, 0.1, 1.0; GNU's type `S`; holes left as holes on disk | Small |
| 2 | `.pkg`, `.mpkg` | The most common Mac file we recognize and refuse; every decoder exists | Component discovery, four payload forms ("Findings" below) | Small |
| 3 | `.zipx` with PPMd (98) | The last method current tools write in ZIPs that we lack | PPMd variant I | Medium |
| 4 | StuffIt X's preprocessors | 11 of the 74 `.sitx` samples need them, and `unar` reads those | English, M68k, x86; no specification, and `unar` is LGPL (not a source) | Large |
| 5 | 7z and RAR self-extractors | 7z's `.exe`; RAR's Linux ones | Finding the archive in the program (`PortableExecutable` has the PE half) | Small |
| 6 | `winmail.dat` (TNEF) | Outlook's attachments, which Mail shows as one useless file; BetterZip opens it | A small tagged container; attachments are stored | Small |
| 7 | Compact Pro (`.cpt`) | Classic Mac, beside StuffIt; `unar` and Keka read it | Container, RLE, LZH | Small |
| 8 | ZIP Shrink, Reduce, Implode (1–6) | PKZIP 1.x's archives | Three small decoders | Small |
| 9 | ARJ, Zoo, ARC; LHA's lh2, lh3, PMarc | DOS and CP/M; 10 of our LHA samples | Containers, small decoders | Medium |
| 10 | `.msi` | Usually cabinets in a compound file; Keka reads it | The compound file and its tables | Medium |

**Needs samples or reverse engineering**: StuffIt X's encryption and method 7 (`StuffIt-Plan-2026-12-12.md`); RAR 1.3's compression. **No other
user found**: 7z's LZ5, Lizard, and Brotli with large windows.

**The user's call**: `.iso`. Images have been out of scope, and macOS mounts it, but The Unarchiver, Keka, BetterZip, and 7-Zip all extract
it. `.dmg` stays out: macOS mounts every kind.

**Two wrong answers the sweep found**, both fixed after 1.4.0: sparse and multi-volume tars were called invalid (they're valid; now
"unsupported"), and a disk image whose first block starts like an LZFSE, xz, or bzip2 file was taken for one (16 KB of an LZFSE image
came out as if whole; an xz one was called damaged). Of the archives `unwrap` calls damaged, `unrar` 7.30 passes no RAR but those of RAR
1.3 (named unsupported), and what `7zz` or `unar` still pass is malformed by its own project's tests (libarchive's, Go's, unrar's).
One difference stands: a RAR5 archive cut exactly before its end block is "All OK" to `unrar`, and has a warning from us.

## The morning's list

Replaces the list last revised in conversation on 2026-12-12. Since then RAR 1.5–4.x landed, `.pkg` didn't, and the
rest is unchanged. "Reads today" was checked against the code, `.pkg` payloads by building packages with `pkgbuild` on
macOS 27.3.1. Demand is judgement, not measurement: no usage numbers were found.

### In priority order, that morning

| # | Format | What's missing | Size | Compare with |
|--:|---|---|---|---|
| 1 | `.pkg`, `.mpkg` | Component discovery and payload expansion; every decoder exists | Small | `pkgutil --expand-full` |
| 2 | Split sets: `.z01`…`.zip`, `.7z.001`, StuffIt's | One reader over several files; set detection beyond RAR's names | Medium | `7zz`, `unar` |
| 3 | 7z with Zstandard, Brotli, LZ4 coders | Mapping coders to decoders we have (named in errors today) | Small | 7-Zip-zstd |
| 4 | `.deb`, `.rpm` | The `ar` container; RPM's header; RPM's own cpio variant | Small | `7zz`, `unar`, `bsdtar` |
| 5 | `.cab` | Container, MSZIP's 32 KB blocks over DEFLATE, new LZX and Quantum decoders | Medium | `7zz`, `unar`, `bsdtar` |
| 6 | `.lzh`, `.lha` | Container (header levels 0–3), the static Huffman methods (`-lh4-` to `-lh7-`) | Medium | `7zz`, `unar`, `bsdtar` |
| 7 | `.zipx` PPMd (98) | PPMd variant I; we have H (7z, RAR) and G (StuffIt X) | Medium | `7zz` |
| 8 | Compact Pro (`.cpt`) | Container, RLE and LZH | Small | `unar` |
| 9 | ZIP Shrink, Reduce, Implode (1–6) | Three small 1990s decoders | Small | `unar`, `7zz` |
| 10 | ARJ, Zoo, ARC | Containers; ARJ and Zoo share most of LHA's decoder, so after 6 | Medium | `7zz` (ARJ), `unar` |

StuffIt's leftovers (encryption, method 7, Blend, the preprocessors) stay in `StuffIt-Plan-2026-12-12.md`: they need
samples or reverse engineering.

## Findings that change the work

- **`.pkg` has four payload forms**, not the two assumed. The outer file is XAR, already read:

  | `pkgbuild` options | Member | Bytes |
  |---|---|---|
  | default, `--compression legacy` | `Payload` | gzip of an odc cpio |
  | `latest`, minimum macOS 11 or 12 | `Payload` | `pbzx` (16 MiB blocks, xz) |
  | `latest`, minimum macOS 27 | `Payload` | `pbze` (4 MiB blocks, LZFSE) |
  | `--large-payload` | `LargeSegmentedPayload` | either of the above; `large-segmented="true"` in `PackageInfo` |

  `PBZ` takes the algorithm from the magic's last letter, so `pbze` should decode as it is (not yet run on one). Open:
  how a file of 8 GiB or more is segmented, which needs a package holding one; where between macOS 12 and 27 `pbze` starts;
  and whether Unwrap should give the installed tree alone or `pkgutil --expand-full`'s folders (with `Bom`,
  `PackageInfo`, `Scripts`). `XARReading.open` refuses packages by extension only.
- **`.7z.001` was missing from the old list.** `SevenZipError.multiVolumeUnsupported` exists; Unwrap can't open a set.
  Plain split files are the parts end to end; ZIP's `.z01` sets address by disk number and offset. `ArchiveExpansion.volumeSet`
  asks only `RarArchive`.
- **RPM isn't only cpio.** RPM 6's format uses a stripped cpio with the magic `07070X`, whose entries hold just the
  file's index in the RPM header; v4 packages use it too for files over 4 GB. Our cpio reader takes `070701`, `070702`, and `070707`,
  so names, sizes, and modes have to come from the RPM header.
- **`.deb` needs no new decoder**: members are uncompressed, gzip, xz, bzip2, lzma, or zstd (dpkg 1.21.18 and later).
- **LZX pays twice**: `.cab` needs it, and `.chm` and WIM use forms of it. libmspack (LGPL 2) is a reference to test
  against, not to port. MS-PATCH documents only LZX DELTA, a derivative.
- **LHA** starts from `StuffItLZAHDecoder` (`-lh1-`). Lhasa (ISC) ships regression archives from several tools, a ready
  test corpus.
- 7-Zip-zstd's coder IDs: Zstandard 4F71101, Brotli 4F71102, LZ4 4F71104, LZ5 4F71105, Lizard 4F71106; its Fast LZMA2
  writes plain LZMA2 (21), which we read. LZ5 and Lizard would be new decoders with no other user. Check how each
  coder frames its stream against files it wrote before mapping.

## What others open

- **Archive Utility** registers none of the ten as file types beyond plain `.zip` and `.7z`; split and Zstandard sets weren't tried in it.
- **The Unarchiver** lists `.zipx`, CAB, MSI, ISO, split files (basic), LZH, ARJ, ARC, Zoo, Compact Pro, RPM, Deb.
- **Keka** lists `.zipx`, CAB, MSI, ISO, WIM, APPX, lrzip, CPT.
- **BetterZip** says over 30 formats and names joining `.001` sets; its page has no full list.

## Not recommended

- **Disk and file-system images** (`.dmg`, `.iso`, squashfs, WIM): out of scope as before. `.iso` and `.msi` are the ones both
  The Unarchiver and Keka list. `.iso` mounts in macOS; `.msi` is a compound file usually holding CABs, so reconsider it after 5.
- **OpenZL** (`.zl`): 0.3 in September 2026, still 0.x with frame versions changing between releases, and no published format
  specification found. Look again at 1.0.
- **lrzip, ZPAQ, ACE, ALZip, LZO, Snappy**: no sign of demand on the Mac; lrzip also needs ZPAQ and LZO decoders.

## Sources

[RPM v6 format](https://rpm.org/docs/6.0.x/manual/format_v6.html) (a draft) ·
[deb(5)](https://manpages.debian.org/testing/dpkg-dev/deb.5.en.html) ·
[APPNOTE 6.3.10](https://techheap.packetizer.com/compression/zip/appnote_2022.html) ·
[Microsoft Cabinet format](https://learn.microsoft.com/en-us/previous-versions//bb267310(v=vs.85)) ·
[MS-PATCH](https://learn.microsoft.com/en-us/openspecs/exchange_server_protocols/ms-patch/cc78752a-b4af-4eee-88cb-01f4d8a4c2bf) ·
[libmspack](https://www.cabextract.org.uk/libmspack/) ·
[Lhasa](https://github.com/fragglet/lhasa) · [LZH layout](https://formats.kaitai.io/lzh) ·
[7-Zip-zstd](https://github.com/mcmilk/7-Zip-zstd) ·
[OpenZL 0.2](https://www.phoronix.com/news/OpenZL-0.2-Released), [0.3](https://hwbusters.com/news/metas-openzl-0-3-decompresses-144-faster-than-zstd-and-hands-codec-picking-to-a-transformer/) ·
[The Unarchiver](https://theunarchiver.com/) · [Keka](https://www.keka.io/en/) · [BetterZip](https://macitbetter.com/)
