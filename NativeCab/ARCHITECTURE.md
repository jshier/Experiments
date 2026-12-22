# NativeCab: how a cabinet is read

Written from Microsoft's Cabinet SDK documents ("Microsoft Cabinet File Format", "Microsoft LZX Data Compression Format"),
[MS-PATCH], and Matthew Russotto's description of Quantum. No code from libmspack, cabextract, 7-Zip, or unar was read; those
tools were run as black boxes.

## The pieces

| File | What |
|---|---|
| `Structures.swift` | The fixed records (`@BinaryRecord`), and the data blocks' checksum |
| `CabinetArchive.swift`, `CabinetSet.swift` | Opening a cabinet, or the one in a program; its directory, the rest of its set, and how they are put together |
| `Entries.swift` | A file as clients see it, made from its 32-byte record; names |
| `FolderReader.swift` | One folder from its start: blocks found, checked, joined, decoded |
| `Extraction.swift` | Folders to tables, planning, and Disk's extraction |
| `Contents.swift` | Verification, and reading entries' contents |

The codecs are BytesCompression's `CabinetDecoder` (its files say how each works); the decoding-to-writers engine is BytesAsync's
`SolidStreamTable` with Disk's `FileOutput.write(_:of:checking:)`; programs are Disk's `PortableExecutable`.

## A set is read as one archive

A cabinet names the one before and the one after it. Opening any of them walks back to the first, then on to the last, beside the
file (exact name, then without case). Each must be its neighbour's neighbour in every way the format has: the same set number, the next place in it, and
the other's file name as its own neighbour's (so a set whose files were renamed isn't followed). Its directory must read. The set ends
before the first that fails, as missing or damaged, with the reason. That is one of the archive's `problems`, which `extract` and `verify` report as
failures, and `list` and `info` say, whether or not a file reaches into the gap.

Nothing is joined over a gap. A folder goes on in the next cabinet only if that cabinet is the very next one, both say so (a file "continued to
next" in one, "from previous" in the other), and both compress it alike; otherwise the files on either side fail.

A folder may go on from one cabinet to the next. It is then one `CabinetFolder` of several runs, and the files the second cabinet
lists again ("continued from previous") are dropped. A data block split between them has size 0 in every cabinet but the last holding a part;
each part has a checksum of its own, and the parts are joined before decoding.

## Damage to the directory

No checksum covers a cabinet's directory, so its parts are held against each other: folder records, file records, and data must follow each other without
overlapping; bytes between the last file counted and the data must not be more file records (a count too low hides files); a folder that goes on in the next
cabinet must not have another good block after its last (a count too low loses 32 KiB from its middle); a file listed in two cabinets must be
listed alike, or it fails.

One thing can't be seen: what a single record says of its own file (place, size, folder, name, date, attributes), when the values are possible ones.
The file is then wrong and nothing contradicts it. The other tools can't see it either. `SetTests.everyField` changes every field of every cabinet of a set
of three and holds every file nobody complains of to its bytes, but for these.

## What fails, and how much of it

The directory is believed or the cabinet refused: a cut header, folder, or file record, or a file in a folder that doesn't exist (7-Zip,
cabextract, and unar refuse that too). Everything else fails the files it touches:

- a file that ends past anything its folder can hold (32 KiB a block): that file;
- a damaged, cut, or missing block: the files with bytes from there on in its folder. Files that end before it, even in the same chunk, are whole;
- an unknown method, or a folder that starts in a missing cabinet: that folder's files.

So 8 bytes of archive can claim at most 32 KiB, and nothing is allocated for a claim: tables cost their files, buffers come from the pool.

## Extraction

One worker decodes one folder into 1 MiB chunks; Disk's writers write each file as its chunks arrive. A folder can't be divided (every
block needs the one before), so a cabinet of one folder uses one core for decoding and others for writing.

Files may lie anywhere in a folder: with gaps, in any order, over one another (7-Zip refuses overlaps; cabextract and unar read them). A
table takes files over one another while together they span at most 8 chunks. Then its progress argument holds with one writer and any pool: the
first unfinished file never waits for a chunk while every buffer holds chunks for files after it. A larger overlap goes to a second table over the
same folder, decoded again, up to 16; past that the files fail, by name. Files are planned in the tables' order, which is the directory's in every
cabinet a tool writes.

## Choices, with their reasons

- **Names** without the UTF-8 flag are UTF-8 if they are valid UTF-8, else code page 1252. The format says "the current locale"; the tools
  disagree (unar guesses 1252, 7-Zip writes private-use characters, bsdtar and cabextract the raw bytes, which APFS refuses).
- **Modes** are cabextract's: 0644, 0755 with the "run" attribute, no write bits with read-only, less the umask.
- **Dates** are local times, with the offset in force on that date (7-Zip applies today's).
- **Checksums** may cover a block's reserved area or not. 7-Zip and libarchive accept only the first, cabextract only the second. Either is
  accepted here. A checksum of 0 is none: such files read as `noChecksum`.
- **A short block that isn't its folder's last** is read in stored and MSZIP folders, as 7-Zip and cabextract read it. In LZX and Quantum folders it ends what
  can be read: 7-Zip, cabextract, and libarchive all failed on such streams (written for the question, two windows, three layouts).
- **Duplicate names**: the directory's order decides which stays, as for cabextract; 7-Zip goes by folder. When the files aren't listed in the order they
  lie in, the deciding ones are planned in a second round, which decodes their folders again.
- **A set that isn't whole** fails an extraction even if every file listed came out: with `stopsOnFirstFailure`, once they have.
- **Nothing is searched for** in a program: the cabinet is the `CABINET` resource (IExpress) or starts the overlay.
