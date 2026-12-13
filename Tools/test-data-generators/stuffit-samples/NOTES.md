# StuffIt sample corpus: notes

Collected 2026-12-12. 465 files, about 50 MB, all listed in `downloads.txt` (URL, SHA-256, path). `coverage.tsv` is
made by `coverage.sh > coverage.tsv` beside it: `lsar -j` per file (with the known password), then
`unar -o EXTRACT/<path> -f -D`. Wrappers lsar does not look into (AppleSingle, and
MacBinary/BinHex around StuffIt X) are unwrapped by unar and the inner data fork is listed and extracted again
(`lsar_format` shows `>(unwrapped)`; `unar` says `ok(unwrapped)` or `FAIL-unwrapped`).

## Sources

| Directory | Source | What it is |
|---|---|---|
| `ssokolow-stuffit-test-files/` | github.com/ssokolow/stuffit-test-files @ b523c64 | Made with registered StuffIt 4.5 (Mac OS 9), 6.5.1 and 7 (OS 9 and OS X), StuffIt 7 Windows, Deluxe 2009/2010 Windows. Same 4–6 source files each time (text, PICT with a resource fork, JPEG, PNG). Every variant as raw, `.sea`, `.bin`, `.hqx`, `.as`/`.AS`, Windows `.exe`; comment, password (`password`), "return receipt", recoverability/redundancy, and sitx AES/Blowfish/DES/RC4. CC0. |
| `StuffIt-Go/` | github.com/ObsoleteMadness/StuffIt-Go @ 915dc49 | Classic methods 0, 2, 3, 5, 6, 8, 13; DES-encrypted (`password123`); StuffIt 5 with comment, Mac SEA data fork; `doom-i-101.hqx`. |
| `StuffItReader/` | github.com/hughbe/StuffItReader @ 1d68ff0 | Real archives (Apple system disks, DiskCopy, ResEdit, Excel 2.2): classic and StuffIt 5, method 2/13/15, folders. Only files under 1 MB taken. |
| `stuffit-rs/` | github.com/benletchford/stuffit-rs @ 4981e0e | Tiny StuffIt 5 files (0, 13, folders); the other three are synthetic (see oddities). |
| `kasper5/` | github.com/gregesposito/kasper5 @ 198770a | Encrypted StuffIt 5 from a password-recovery tool. Passwords guessed from the file names (`holy` works for `holy.sit`); `TCDB…` password unknown. |
| `XADMaster/` | github.com/MacPaw/XADMaster @ 347adbc (XADMasterTests) | Classic DES-encrypted `.sit.bin`, password = file stem (7 and 12 characters). |
| `archive.org-mg-icons/`, `archive.org-Macintosh_Garden_*/` | archive.org Macintosh Garden items | Real 1990s–2000s downloads: classic, StuffIt 5, `.sit_.hqx`, `.sea_.hqx`, `.sit_.bin`; a few Compact Pro (`LZH+RLE`) mislabelled `.hqx`. |
| `archive.org-macgarden-sitx/` | archive.org Macintosh Garden items | 23 real StuffIt X files (2002–2010), raw and MacBinary-wrapped. |
| `archive.org-misc/` | archive.org `BirdFlu_Samples`, `Mormonoids1.25.sitx`, `galax_202408` | sitx of WAV files; sitx with methods 7 and 11; one StuffIt 5. |
| `funet-mac-*/` | ftp.funet.fi/pub/mac/{arcers,fkey,da,init,cdev} (dated 1992) | Pre-1992 classic archives (StuffIt 1.5.1/Classic/Deluxe 2) in MacBinary. Not pinned (plain HTTPS mirror), but unchanged since 1992. |

## Coverage (as lsar names them)

- **Classic** (`SIT!`/`rLau`): 0 None, 2 Compress, 3 Huffman, 5 LZAH, 6 Fixed Huffman, 8 MW, 13 LZ+Huffman. Folders
  (many), resource forks (most Mac-made files), comments, DES encryption with known passwords (`StuffIt-Go`,
  `XADMaster`, ssokolow 4.5 `password`), Mac SEA data forks.
- **StuffIt 5**: 0, 13, 15; folders; comments; return-receipt; encrypted with `password` (6.5.1 Mac, 7 Mac/Windows),
  `holy`; Mac SEA data forks; Windows SEA `.exe` (lsar can't open them, see below).
- **StuffIt X**: Brimstone/PPMd, Cyanide, Deflate, Iron, None, `Method 7` (JPEG), `Method 11` (PNG?); AES, Blowfish,
  DES, RC4 encrypted (`password`); recoverability/redundancy records; Windows SEA `.exe` (2009/2010).
- **Wrapped**: BinHex (`.hqx`, `.sit.hqx`, `.sea.hqx`, `.sitx.hqx`), MacBinary (`.bin`, `.sit_.bin`, `.sitx_.bin`),
  AppleSingle (`.as`), all around classic, StuffIt 5 and StuffIt X.

## Still missing

- Classic **1 RLE**, **14 Installer**, and **15 Arsenic inside a classic archive** (Arsenic only appears in StuffIt 5
  here). The 1992 funet set is all Compress/Huffman. RLE probably needs StuffIt 1.0–1.5 archives from 1987–89
  (Info-Mac/sumex 1988 material: archive.org's `info-mac-archive` is one 5.5 GB tar.gz, too big for this).
- StuffIt X **Darkhorse** and **Blend** (`Method 4`), and **every preprocessor** (English, x86, Biff, PEFF, M68k, Sparc,
  TIFF, WAV, WRT): no sample reports `+Preprocessor`. BirdFluWAVE.sitx (WAV files) used plain Cyanide. Windows
  "Maximum compression" sitx of text and EXEs would be the place to look (English, x86).
- **Segmented** archives (StuffIt split, first bytes `B0 56 00 nn`, or `.sitx` segments): none found. Nothing named
  `.sit.1`/`.part` among ~120 Macintosh Garden items' listings.
- Classic archives with a **folder-contains-encrypted** flag and classic encryption without the archive's resource fork
  are covered only as failures (see below).

## Oddities (lsar/unar 1.10.8)

- **Method 6 Fixed Huffman is not implemented in XADMaster** (`case 6` commented out): `StuffIt-Go/v1-fhf-faster.sit`
  lists as "Fixed Huffman" and fails "File is not fully supported". unar can't be the reference here.
- **Classic DES needs the archive's resource fork** (`MKey` resource). Raw `.sit`/`.sea` data forks of encrypted
  archives fail "not fully supported" even with the right password; the `.sit.bin`/`.sit.hqx` versions of the same
  archive extract. `XADMaster/123456789012.sit.bin` (12-character password) fails "Missing or wrong password" in 1.10.8,
  though XADMaster's own test expects it to pass (fixed after 1.10.8?).
- `StuffIt-Go/v1-lzm-newde-password123.sit`: methods 24 and 19 (8 and 3 with bit 0x10 set), not flagged encrypted by
  lsar, fails "Wrong checksum". An encryption flavour XADMaster doesn't know.
- `StuffIt-Go/v1-huffman.sit`: Huffman resource fork fails "Wrong checksum" in unar (file damaged, or a decoder bug).
- **StuffIt 7 Mac encryption** (`stuffit7_dlx.*.password.sit/.sea`) and kasper5's `holy-testfile.txt.sit`,
  `ii$Qcq*.sit`: "Archive parsing failed (not fully supported)". StuffIt 6.5.1's and StuffIt 7 Windows' encrypted
  StuffIt 5 archives work.
- **Early StuffIt X (StuffIt 7, 2002–2003)**: every ssokolow `stuffit7_dlx.*.sitx` and 13 Macintosh Garden ones (most MacBinary-wrapped, from the StuffIt 7–8 years) fail
  parsing ("not fully supported" or "read more data than available"); later sitx (Deluxe 2009/2010, OS X apps)
  parse. Redundancy/recoverability sitx files fail too.
- sitx **Method 7** (JPEG) and **Method 11** (PNG, by the files in Mormonoids) aren't decoded by XADMaster.
  `adress_book_plus.sitx` fails on Cyanide and Brimstone entries with "not fully supported".
- **sitx encryption (AES/Blowfish/DES/RC4) isn't supported**; lsar lists them but doesn't flag them encrypted
  (`yes:password(lsar-unflagged)` in the table), and the 2009 DES one doesn't even parse.
- **Windows SEAs** (`.exe`, `MZ`): lsar can't recognize any of them. The archive is embedded: StuffIt 5 signatures at
  64239 and 82976 in `stuffit7.win.exe` (the second is the archive), `StuffIt!` at 209408 in the 2010 `.exe`s.
- lsar doesn't look inside **AppleSingle** or **MacBinary/BinHex around StuffIt X**; it lists the wrapper's one file.
- **65 funet MacBinary files lsar rejects**: the MacBinary header has junk after the name (a newline and bytes in the
  zero fields), so lsar says "Couldn't recognize the archive format", although a valid classic archive starts at
  offset 128 (`format` = `wrapped-bin(header-lsar-rejects)`). Some (`sitdoc.sit`, `ddarchive.sit`) are also
  truncated. `funet-mac-arcers/extractor.sea` is a MacBinary of an application, not an archive.
- `stuffit-rs/test_m3_huffman.sit`, `windows_icon.sit.bin`, `wrapped_classic.sit.bin` are synthetic files from that
  project's writer (no `rLau` at offset 10, so not real StuffIt output); lsar can't read them. Keep only as negatives.
- `Jaz_Install_4.3.img_.sit` (StuffIt 5, method 13): "Wrong checksum" (damaged download or decoder bug).
- Several `.hqx` files on Macintosh Garden hold Compact Pro, not StuffIt (`LZH+RLE` in the table).
- macutils' `macunpack` isn't installed (it would be a second reference for classic methods 1–8 and 13).
