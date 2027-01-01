# How Disk writes a tree

Disk is the disk-writing half of NativeAEA and NativeZipArchive, extracted: a destination opened once, entries made
relative to it with the kernel refusing anything that leaves it, APFS transparent compression as Apple's extractors
write it, and a scheduler that keeps CPU work outside a small file-system limit. Its clients are archive readers
(NativeAEA's walkers, NativeZip's planner) and an app (Unwrap). The measurements behind each choice are in
[RESULTS.md](RESULTS.md); the lessons it inherits are in the repository's AGENTS.md and NativeAEA's
[ARCHITECTURE.md](../NativeAEA/ARCHITECTURE.md), whose extraction this generalizes.

All paths below are under `Sources/Disk/`.

## 1. The layers

| Layer | Types | For |
|---|---|---|
| Paths | `EntryPath` (`EntryPath.swift`) | A checked, canonical relative path: a `~Escapable` view of the caller's bytes |
| Destination | `Destination`, `DestinationOptions` (`Destination.swift`) | The directory, the policies, and every entry primitive, synchronous |
| Metadata | `EntryMetadata`, `EntryTimes`, `Owner`, `Quarantine`, `ExtendedAttributeBlob`, `AttributeList` (`Metadata.swift`) | Mode, owner, times, and flags in one call; xattr and ACL blobs |
| APFS compression | `Storage`, `StoragePolicy`, `DiskCodec`, `ForkLayout`, `ChunkEncoders`, `ForkUnpacker` (`Decmpfs.swift`) | `decmpfs` forms and Apple's storage rules; the forks' layouts; the chunks' codecs through BytesCompression's `Compressor` and `Decompressor` (`StoragePolicy.compressionFormat`, `DiskCodec.decompressionFormat`: BytesCompression/ARCHITECTURE.md §1) |
| One file | `FileWriter`, `WriterCore` (`FileWriter.swift`) | Compress, then make: the steps every writer runs |
| The scheduler | `Extraction`, `Planner`, `ContentSource`/`PieceSource`, `FileOutput`, `ExtractionSettings`, `ExtractionReport`, `ExtractionProgress`; the formats' `ExtractionSummary` and `EntryExtractionFailure`, and the run that plans entry by entry (`ExtractionSummary.swift`); `FileSystemLanes`, `PreparedFiles`, `PreparedOffers` (`Extraction.swift`, `Planner.swift`, `Writer.swift`, `Lanes.swift`, `PreparedFiles.swift`, `PostPasses.swift`, `Sources.swift`, `Progress.swift`) | A whole tree, in parallel |
| Duplicates | `DuplicatePolicy`, `TopLevelNames`, `PlannedItem`, `LinkReservation`; `ClaimTable`, `NameFold`, `ProbeDirectory`, `JobStates` (`Claims.swift`, `JobStates.swift`) | Entries that are one item on the volume (§6) |
| Single files | `MappedFile`, `OutputFile` (`Files.swift`) | Outside a destination: the archive a client reads, mapped; one file written at the caller's path |
| Primitives | `JobQueue` (`JobQueue.swift`); BytesAsync's `AsyncIndexPool`, `AsyncLatch`, `WaiterQueue`, `Continuation`; Bytes' `RawStorage` | Waits as `Mutex` state plus a continuation; memory made once |
| Counting | `Sys`, `SyscallCounter` (`Syscalls.swift`) | Every file system call through one wrapper, counted with the `SyscallCounting` trait |

The waiting primitives and `RawStorage` were Disk's own until 2026-11-21 (and NativeAEA had the same ones): they're in
BytesAsync and Bytes now, used by Disk, NativeAEA, and NativeZip alike, inlined into each (no count changed:
RESULTS.md). Disk's write queue stays here: its path ring and low-water wake are this scheduler's.

## 2. Paths and the destination

`EntryPath(validating:)` accepts the empty path (the destination itself) or `component(/component)*` with no empty, `.`,
or `..` component, no NUL, under `PATH_MAX`. Checked once, with a vector screen (`ByteLanes`, 16 bytes a test: no NUL,
no `/` or `.` first, no `/` last, no `/` followed by `/` or `.`) that sends anything suspicious (dot files) to an exact
check. `EntryPath.sanitize` cleans a ZIP name the way Info-ZIP does (drops a leading `/` and `..` components and says
so), so lenient formats get a valid path before they get here. `EntryPath.dropEmptyComponents` drops only empty and `.`
components, in the name's own bytes: tar's, cpio's, and LHA's walkers do that (`tar cf x.tar dir/.` writes `dir/./a`),
where `..` is still refused.

`Destination(path, options:)` makes the directory if needed and opens it; every entry is then made relative to that
descriptor:

- **Files:** `openat(root, path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH, mode | 0600)`. No link
  anywhere in the path is followed (`ELOOP`), and the kernel refuses to resolve outside the destination
  (`ENOTCAPABLE`, macOS 27). `O_EXCL` means nothing is ever written through an existing link: an existing item is
  failed, skipped, or unlinked and made again (`ExistingItemPolicy`).
- **Directories** have no flag-taking `mkdirat`: the scheduler's planner makes each parent before its contents and
  remembers it (`DirectoryTable`), checking any it didn't make with `fstatat(AT_SYMLINK_NOFOLLOW_ANY)`; a directory is
  made only under a parent this destination made or checked. A link where a directory goes is an error (or, with
  `.replace`, unlinked: replaced, never followed). A directory that was there without its owner's read, write, or
  search (a user's read-only folder) is lent them (0700) for the entries that go in it and gets its own mode back at
  the end (`DirectoryOutcome.lent`, `DirectoryFix.restoresMode`; after a failure too, without the directory pass),
  unless the archive lists it (then the listing's mode is set). A parent the archive doesn't list (ZIP archives often list none) is
  made 0755 less the umask on the way to its first entry and, with a quarantine, gets it like everything else extracted:
  when the planner makes it (below), or at the end (`DirectoryFix.quarantineOnly`: one `setxattr`, nothing without a
  quarantine). A directory the archive lists only after something made it, or that was there already, gets the
  entry's mode at the end whatever it has (`setsMode`); one the entry's own `mkdir` made is touched again only if something differs.
- **Symbolic links, FIFOs, devices** (`symlinkat`, `mkfifoat`, `mknodat` take no flags): in their parent, opened
  `O_NOFOLLOW_ANY | O_RESOLVE_BENEATH`, by name.
- **Hard links:** one `linkat(root, target, root, path, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH)`, and only to a
  file the plan wrote (`Planner.hardLink(_:to:)` takes the target's `EntryToken`). A link the volume refuses (`ENOTSUP`
  on exFAT and FAT, `EMLINK`) is a copy, made after the deferred pass so the target is finished: the target opened
  `O_NOFOLLOW_ANY | O_RESOLVE_BENEATH`, the copy created like any file, `fcopyfile(DATA | XATTR)`, the quarantine, the
  ACL, then mode, times, and flags in one `fsetattrlist` (`copyRefusedHardLink`; removed if anything fails).
- **File copies** (`Planner.fileCopy(_:ofPath:metadata:tag:)`, RAR's): the copy's path is claimed as a file
  (duplicates and `existingItems` apply as to any file), and the copy is made in its own pass after the writers and
  before the hard links: the source opened as a refused link's is (and checked to be the item the plan made), the copy
  created like any file, `fcopyfile(DATA)` only, then the copy's own metadata (`makeFileCopy`; removed if anything
  fails). A hard link to a copy's path links the copy; a copy of a hard link, a copy, or a link to a copy copies what it
  resolves to, resolved at planning (the copies are made in parallel: none reads another); a copy of a symbolic link is
  refused. A copy of a path with nothing planned copies a file already there, but fails if a later entry makes one there
  (checked before the pass, through the volume's probe for names that fold alike: a probe that fails fails the copy
  with its error, as the copy can't be known safe). The copies are timed as `ExtractionPhase.fileCopies`, refused
  links' copies as `.refusedLinkCopies`. The source is opened `O_NONBLOCK`, so a FIFO there is refused at once rather than waited
  on.
- **What the volume can't hold** isn't a failure (`VolumeShortfalls`, counted on the destination and shared with
  reopened ones): a quarantine it refuses, a hard link copied, a symbolic link or special file it refuses (skipped),
  flags it refuses (dropped on a retry), a resource fork it refuses (the file kept without it: `ENOTSUP`, or exFAT's
  and FAT's `EINVAL` for a fork under 286 bytes, §3). The destination reads the volume's capabilities once: files are written plain
  where it has no `decmpfs`, and `onlyItem` ignores `._NAME` beside `NAME` where extended attributes live in
  AppleDouble files.
- **A full volume** is `ENOSPC` or `EDQUOT` (`DiskError.isVolumeFull`), and on exFAT and FAT also `EINVAL` where the
  volume shows it full (`VolumeSpace`, only on a failure: a write's `EINVAL` when the free bytes are below what the
  call needed, a create's when the name is valid UTF-8 and less than a cluster is free; a 256 KB exFAT image answers
  `EINVAL` with 32 KiB shown free). Nothing is refused before writing: no reference tool does, and "important usage"
  capacity reads 0 on disk images.
- **Metadata by path:** `setattrlistat(… FSOPT_NOFOLLOW | FSOPT_NOFOLLOW_ANY)` on a link itself. Nothing is set by a
  path the destination's own name is part of: a directory the planner makes is quarantined right away by
  `setxattr("/.vol/DEV/INO/RELATIVE", XATTR_NOFOLLOW_ANY)`, the destination named by its device and inode (taken with
  `fstat` when the planner starts) and the rest by the entry's checked path, so no link is followed and a rename of
  the destination changes nothing (`Claim.quarantined`, `DirectoryFix.quarantined`: the directory pass skips it). The
  first such call that fails (a volume without `/.vol`, a refused attribute) turns it off: that directory and the
  rest get theirs at the end, through a descriptor opened from the destination's (it went by the path `F_GETPATH`
  gave when the destination was opened, which a rename of the destination made another directory's). A parent the
  archive doesn't list costs one `setxattr` instead of an `openat`, `fsetxattr`, and `close` at the end.
- **What the passes reopen is what was made.** The passes after the writers reopen files by path (deferred metadata,
  attachments by path, a refused hard link's copy). `O_NOFOLLOW_ANY` refuses links but not a hard link to someone
  else's file put at the path by another user who can write the directory, so each such file's device and inode are
  recorded when it's made (`FileIdentities`: the writer's `fstat` on the new descriptor, only for deferred files: one
  per file measured +0.8–1.3% of the small-file rows' instructions; where the volume's inodes are stable,
  `VOL_CAP_FMT_PERSISTENTOBJECTIDS`: not exFAT or FAT, whose inode numbers changed after a file was written) and
  checked when it's reopened, with its link count (no more names than the plan made: the check attachments by path to
  a file planned without them get alone). A mismatch is refused
  (`.refused`, "replaced after it was written").
- **Attributes go only to what the extraction made.** A file or copy that wasn't made (`.skip` or `.fail` kept what was
  there) is listed as such (`ExtractionContext.notMade`, by its path in the planner's arena: nothing for the files that are
  made), and the pass leaves its path alone. Attachments by path go to the file planned there, or a hard link's file through
  that file's own path; with no entry at the path, or a link, FIFO, or device, they're dropped
  (`resolveAttachmentTargets`). Before, those were set on whatever was at the path: a tar's `._NAME` on the user's own `NAME`
  that was kept (`KeptItemTests`). Files are reopened with `O_NONBLOCK`: `open` waited for a writer on an archive's own FIFO
  that had a `._NAME`, and the extraction never ended.
- **Symbolic links within the destination** (`.withinDestination`): a target is followed as the kernel follows it
  (`LinkResolution`), a component at a time, and a component that names another link is replaced by that link's
  target (32 at most, `MAXSYMLINKS`): checked lexically, `a/b -> ..` then `a/escape -> b/..` left the destination.
  An extraction checks every link, and every hard link to one (at its own depth), against the whole plan (its links,
  then what's on disk) before any is made, so their order doesn't matter (`Planner.refuseLinksLeavingDestination`);
  the synchronous `makeSymbolicLink` checks against the links on disk when it's called.

`DirectoryResolution.descriptors` opens each directory and makes its contents relative to it (one component per call);
`.paths` (default) names everything from the root. Every flag-taking call refuses links either way. The difference is
`mkdirat`: by path, it would follow a link in the parent, so `.paths` relies on the parent having been made or checked
earlier in the extraction; another process with write access to the destination could swap a checked directory for a
link in between and have one empty directory made where the link points (nothing written into it: file creation
refuses the link). `.descriptors` closes that window at the cost of an `open` and a descriptor per directory (equal
here, +3% for Xcode's 30,000 in NativeAEA; RESULTS.md).

`Destination.staging(for:)` makes `.NAME.partial-HOST.PID.START.RANDOM` beside the final name (this Mac, the process
and its start time, so `sweepAbandoned(in:)` takes only what an ended process of this Mac left; `discard()` renames the
tree aside to `.NAME.discarded-…` and removes it in the background, holding its descriptor; a staging directory whose
destination fails to open, its quarantine refused, is removed again); `publish(as:uniquing:)` renames it into
place with `RENAME_EXCL` (`NAME 2`, `NAME 3` when taken, as the Finder names them; where the volume has no
`RENAME_EXCL`, exFAT and FAT, over a placeholder made exclusively: `renameExclusively`), only beside itself (a `final`
whose parent is another directory, by device and inode, is refused), lifting locking flags its root entry gave it for
the rename (`EPERM`) and putting them back; and `discard()` removes it (`TreeRemoval`: descriptors, `O_NOFOLLOW`, flags
and read-only modes cleared on the way). What an app shows the user appears all at once, or not at all.

`TreeRemoval` is iterative, its levels on the heap: a path can be 512 directories deep, and removals run on a dispatch
queue's 512 KB stacks, where a frame per level overflowed at about 380. It keeps at most 32 directories open
(`defaultDescriptorBudget`: an app's soft limit is 256 descriptors, and one per level left the whole tree there), closing
the shallowest open level when it goes deeper; coming back up, a closed parent is reopened through its child's `..`
(checked to be the same directory, device and inode) or, failing that, one name at a time from the nearest open
ancestor, and its listing resumes after the entries it kept. `d_name` is read in place, never copied.

`publishUnwrapped(as:)` is Archive Utility's rule on top of that (measured against it, RESULTS.md 2026-11-21): a
staging directory holding exactly one item has that item renamed out beside it under its own name (`hello.txt`, then
`hello 2.txt`; what keeps its owner from renaming it is lifted for the rename and put back) and is then
removed; anything else is published as the folder. Given the extraction's `TopLevelNames` (`publishUnwrapped(as:topLevel:)`,
from `ExtractionReport.topLevelNames`), the archive's names decide first, as Archive Utility counts them: several
top-level names publish the folder even when one item came out (a dropped duplicate, a failed entry); one name still
needs one item there (a refused link or a skipped device publishes the folder). The folder keeps the staging directory's 0700, as Archive Utility's
folders have, unless the plan had an entry for the root (`planner.directory` with the empty path: the destination
wasn't made with that entry's mode, so the directory pass sets it, with its times); it's quarantined when the
options say (`quarantinesDestination`, applied when the staging directory is made). `Destination.isCaseSensitive` is the volume's answer (`fpathconf`), for clients
that must know two names are one item (NativeZip's duplicate entries).

`publishItem(at:as:)` moves one item out to exactly the name a caller gives beside the staging directory (the promises of
a drag from Unwrap's inspector), the rest staying for the next call or `discard`. All three rename through `ItemMove.swift`:
`renameatx_np` with `RENAME_EXCL`, so a name taken at any moment is an error and never replaced (`FileManager.moveItem`
looks first and renames after), and `LiftedLocks`, which takes off what an archive gave an item that stops its owner (`uchg`
and `uappnd`, a directory's mode without writing, an ACL that denies deleting: macOS puts one on `~/Pictures` and its
like, and `aa` and `pkgbuild` keep it) and puts it back through the item's descriptor, wherever it is then. `TreeRemoval`
clears ACLs as it clears flags. An item asked for by a name that the volume lists in another case is missing
(`Sys.listedName`): it's the entry that won the name, not the one asked for.

**Outside a destination** (`Files.swift`), two types for the files a client names itself, where the rules above
don't apply (the path is the caller's, links in it followed as `open` follows them):

- `MappedFile`: a read-only mapping of an archive (`mmap`, `MAP_PRIVATE`), its bytes at a stable address for the
  object's life: `bytes` is a `RawSpan` borrowing it, `buffer(_:)` a checked range for work that outlives a borrow
  (a decode loop across `await`s). `Access.sequential` adds `MADV_SEQUENTIAL`. It was NativeZip's `MappedFile` and
  NativeAEA's `RawMapping`; errors are the kernel's `Errno`, as both threw them. A mapped file someone else
  truncates faults on some volumes: on FAT and exFAT a read past the new end raises `SIGBUS` (675 of 676 pages, an
  exFAT image), while APFS and HFS+ keep the mapping's bytes, cold pages too (C probes, 2026-11-23). So `init(path:)`
  maps the file itself on APFS and HFS+ and, elsewhere, a private copy: `fcopyfile` into an unlinked temporary file
  on the internal volume (`Source.automatic`; `.file` and `.copy` force either), mapped as far as the copy goes (a
  file cut short between its open and the copy made a shorter copy, and the mapping, sized at the open, faulted). From a cold exFAT image the copy and
  its first pass took 94 ms for 256 MB against 137 ms of page faults on the file; cached, 131 against 12. A clone
  would cost nothing to make but has its own page cache (1.5 s against 46 ms for a cached gigabyte), and FAT has none.
  Removing the media under a mapping of an APFS volume's file presumably still faults (not tested): only reading
  instead of mapping would avoid that, so `InputFile.mappingCanFault` (since 2026-12-19; was `mappingFaultsOnTruncation`)
  answers for readers that can choose positioned reads (NativeAEA's segments): a mapping can't fault only on a local
  (`MNT_LOCAL`), internal (not `MNT_REMOVABLE`) APFS or HFS+ volume, from the same `fstatfs`. The kernel sets
  `MNT_REMOVABLE` for external disks and every disk image (macOS 27.3: an external Thunderbolt APFS volume, the
  simulators' and `/System/Developer`'s images, `hdiutil` images), never for the internal disk's volumes; Foundation's
  `volumeIsInternal` agrees through Disk Arbitration, while `volumeIsRemovable`/`volumeIsEjectable` (the media's and
  the drive's) are false for an external disk. `Source.automatic` keeps the truncation rule only: its alternative is a
  copy of the whole file. `isPrivateCopy` says which was mapped. `willNeed(_:)` asks the kernel to read
  a range in ahead: `F_RDADVISE` through the file's descriptor, which starts the reads and returns, where `MADV_WILLNEED` on
  macOS returns only as the last ones finish (146 MB: 5 ms against 53). So a mapping of 1 MiB or more made by path keeps its
  descriptor and closes it with itself, 64 of them a process at most (a set's later volumes, ranges of an open file, and
  file systems without the advice use `madvise`; Linux always does, where it doesn't wait).
  `readAhead(at:within:)` is the one read-ahead every reader of a mapping shares: the file is cut into stretches of 16 MiB by
  position, and a reader entering one has it and the next asked for, with three more, unless another reader did: 16 to 80 MiB are on
  their way wherever anyone reads, one call for each 64 MiB of archive however many readers and entries, and never more
  ahead (the page cache isn't the archive's to fill). When the readers go over nearly all of the file between them
  (`readsWhole`: every entry extracted, a verification) they ask within the whole file, small entries included; else each
  within what it reads itself, under 1 MiB not at all. `ReadAhead` is one reader's place in it: a comparison or two a piece.
  `forEachPiece(in:readsWhole:_:)` is a pass over a range (a checksum before the decoding), and `MappedParts` goes on into
  the next files. The rule is a pure step (`AskedStretches.step(at:within:)`), tested apart from the advice. Every mapped
  reader uses it (cold runs −20 to −84% where a fault a page was the limit, warm ones unchanged: RESULTS.md, 2026-12-22).
- `OutputFile`: one file created at a path (`O_EXCL`, or truncated when replacing), written with positioned writes
  to the end (`write(_:at:)`, the same loop the writers use), closed by `close()` (which reports `close`'s error:
  the last sign data didn't reach the disk): NativeAEA's decryption to a file.
- `PortableExecutable`: a Windows program's section table and resources, for the archives in self-extractors: where its sections end
  (`overlayStart`: StuffIt's, and cabinets appended to `extract.exe`) and a raw data resource by name (`rawDataResource(named:)`: IExpress's cabinets).
  Moved here from NativeStuffIt when NativeCab needed it (2026-12-22); RAR, 7z, and ZIP self-extractors could use `overlayStart`.

## 3. Metadata, in order

| Step | Call | Why here |
|---|---|---|
| Create | `openat(…, (mode & 0777) | 0600)` | Owner-writable: `fsetxattr` checks the file's mode, not the descriptor's |
| Contents | `pwrite`, or `fsetxattr` of the fork and `com.apple.decmpfs` | |
| Resource fork the source writes | one `fsetxattr(com.apple.ResourceFork)` of the gathered fork, in the finishing lane job (none for 0 bytes) | After the data, before the quarantine and the mode: `fsetxattr` checks the file's mode |
| Quarantine | `fsetxattr(com.apple.quarantine)` | |
| Everything else | one `fsetattrlist`: creation, modification, access times, owner, group, mode, flags; or, flags alone, `fchflags` | One call instead of up to four, and the order lessons hold inside it (below) |
| Close | `close` | |

`fchflags(UF_COMPRESSED)` sets the modification time to now, and locking flags stop later calls, so NativeAEA set flags,
then times, then locking flags. Measured here (RESULTS.md, "one call"): a single `fsetattrlist` with
`ATTR_CMN_MODTIME | ATTR_CMN_ACCESSMASK | ATTR_CMN_FLAGS` keeps the times given, with `UF_COMPRESSED` and with
`UF_IMMUTABLE`, so a compressed file costs open, fork, header, attributes, close, and a plain file with times open,
write, attributes, close. The call is skipped when nothing differs from what `open` made. When flags are all there is
to set (a compressed file with no times, mode change, or owner: every file of Xcode's `.aea`), `fchflags` sets them:
62,000 kernel instructions less than `fsetattrlist` with only `ATTR_CMN_FLAGS`, and with no times to keep, its new
modification time is the one `open` gave anyway (`AttributeList.apply`; RESULTS.md, 2026-11-20 follow-ups).

Policies (`DestinationOptions`): the umask applied (read once with `getumask()`, never set) or the archived mode exact;
setuid, setgid, and sticky stripped unless kept; owners only as root and when asked; `SF_` flags only as root; devices
refused unless allowed; symbolic link targets anywhere or only inside (`SymbolicLinkPolicy`).

A resource fork the source writes (`Planner.file(…resourceForkSize:)`, `FileOutput.writeResourceFork`; only whole
files, not large or streamed ones, which keep forks as attachments) comes in any order with the data. Its size rides
in the file job's otherwise unused `count` (the ring doesn't grow) and is refused above `UInt32.max` (`fsetxattr`'s
position is 32-bit). A fork up to `stagingCapacity` is gathered in a fork buffer the writer makes on first use (not
the staging buffer, which the data may be using) and set in the finishing job: data, fork, quarantine, `fsetattrlist`,
`close`. A larger one goes through the same buffer and is set a full buffer at a time, by position (pieces as small as
the source gives them would fail exFAT's and FAT's 286-byte first write); if it comes first it creates the file, and
the data then streams. A forked file is stored plain (setting the fork would decompress it, §4) and never prepared.
Too many or too few fork bytes are `invalidMetadata`, and the file is removed; under `ExistingItemPolicy.skip` the bytes
are taken and not written.

A volume that refuses the fork (`ENOTSUP`, `EOPNOTSUPP`; or `EINVAL` for a fork under 286 bytes, which exFAT and FAT
refuse as a first write, and which as a Resource Manager fork, a 256-byte header and a 30-byte map at least, is damaged
anyway) keeps the file without it, counted in `VolumeShortfalls.filesWithoutResourceForks`; a large fork refused after
its first buffer is removed (`fremovexattr`), and its later bytes are taken. Forks in attachments
(`com.apple.ResourceFork` in an `XAT` blob) are held to the same rule, where every error used to fail the file. A
blob's fork for a file whose source writes its own (the claim's `forked` flag, given with the token or by path) is
passed over by the deferred pass and counted in `duplicatesDropped`: both set the attribute by position, in place, so
their bytes would mix.

Progress: a fork counts with its file's data, when the file is done (`complete()`, written or `.skip`), for a
superseded job (its `count`), and in the planner's drop, refuse, failure, and hidden paths; in `finishedBytes` and as
stored, but not as `StoredForm.resourceFork` or the report's `forkFiles`, which mean APFS compression.
`ExtractionReport.resourceForkBytes` counts them, `fileBytes` stays data only, and clients add forks' sizes to
`ExpectedWork` themselves. Mallocs: none per forked file (`Single-writer-2000-forked-files`, threshold).

**Extended attributes known when a file is planned** (`Planner.file` and `hiddenFile`'s `extendedAttributes`) are set by
its writer, on the descriptor it made the file with, after the quarantine and before the one call for its mode, times,
and flags (`WriterCore.finish`): nothing is opened again. The planner copies the blob into the extraction's
`AttributeBlobs` (64 KB chunks that never move, freed with the extraction; nothing is allocated without attributes),
and the job carries a pointer to it. The planner chooses, callers don't: a blob over
`ExtendedAttributeBlob.maximumWriterByteCount` (64 KB), one with a resource fork (it decompresses the file), a file
planned with `attachments` too (an ACL, or attributes its caller only knows later), a hard-linked file with locking
flags, and large, streamed, and sparse files (`beginLargeFile` …) get theirs in the pass after the writers, as if
added with `addExtendedAttributes`. Whoever sets them, **an attribute, mode, or time that can't be set never costs the
file**: it's finished with the rest, counted as made, and the entry's failure recorded once. Only a compressed file
whose `UF_COMPRESSED` can't be set either is removed (it would read as empty), and one whose quarantine can't be set.
An archive's `com.apple.decmpfs` is never set: on a file Disk compressed it replaced the contents. Tests:
`WriterAttributeTests` (item by item against the pass).

A writer tells a source its file is skipped (`FileOutput.isSkipped`, after a write: something at the path is kept):
the source may return without the rest; `complete()` counts the file as skipped whatever was given.

Files with other extended attributes or an ACL (`attachments: true`), and hard-link targets with locking flags, are left
owner-writable with only `UF_COMPRESSED` set (`fchflags`); the pass after the writers applies the blobs, then the rest
in one call, so their times are set after the flags (`DestinationTests.flagsAloneThenTimes`). It reopens each by path
and checks it's the file its writer made (§2). Attachments given by path come to a file its writer already finished:
lent owner-write and its locks for the calls (as before), and opened write-only when its mode denies its owner read,
or after lending read by path when it denies both. A resource fork among a compressed file's attributes (AppleDouble
from a ZIP, cpio, or tar carries one) makes the kernel decompress the file when it's set (data intact,
`UF_COMPRESSED` gone): the report counts it plain (it counted it compressed), and the flags put back don't claim
compression. (`ditto --hfsCompression` onto APFS left a file with a fork, and one without, uncompressed: no reference
for what Apple's tools do here.)
Directories get their mode, times, flags, and attachments last of all, together and in any order, but for those whose mode or ACL
may close them to their owner (and those that were there and get their own mode back): these come after the rest, deepest first, each
depth in parallel, since nothing in them can be opened by path afterwards. Finishing one directory doesn't change the times of the one
it's in, except where attributes are files (`._NAME`: exFAT, FAT), where all of them go by depth.

## 4. APFS compression

`Storage.compressed(StoragePolicy)` stores a file as `decmpfs`: inline in the attribute (one 64 KiB chunk that fits it) or in the resource fork (each chunk compressed on its own, or a raw marker and the bytes,
behind a table). Codecs: LZBITMAP (13/14), LZFSE (11/12), LZVN (7/8), all BytesCompression's and byte for byte
Compression's; zlib (3/4), BytesCompression's DEFLATE at the policy's `level` (1–9, 6 by default).

The fork's layout is the codec's (`ForkLayout`): the Apple codecs' is a table of `chunks + 1` little-endian offsets
from the fork's start, then the chunks; zlib's (type 4) is the Resource Manager's, as afsctool writes it: a 256-byte
resource header (big-endian: data offset 0x100, map offset M, data length M − 0x100, map length 50), the resource's
length (M − 0x104) at 0x100, the chunk count and little-endian (offset from 0x104, size) pairs at 0x104, the chunks,
and a 50-byte resource map at M (the kernel refuses a fork without it: `EINVAL`). Every path records each chunk's
start in the layout's own table form as it compresses (`storeEntry`), starts the chunks at `dataStart(chunks:)`, and
completes the table (`completeTable`: the end entry, or the pairs' sizes and the header) once the end is known; pieces
write their own entries (offsets, or pairs) and the last writer the rest (`finishStreamedFork(writesTable: false)`:
nothing, or the header and map). `ForkUnpacker` reads either table back. Whether a fork pays counts all of it
(table, chunks, map).

| Policy | Inline | Pays when | Room per chunk | Skips | Matches |
|---|---|---|---|---|---|
| `.appleArchive.savingBlocks`, `.appleArchiveLZFSE.savingBlocks` | up to 128 bytes for a file of one block, 3,802 for a larger one | fork < 93% of the bytes, and a block less than the file | 64 KiB | — | what an archive asks for (`forArchivedType`); the codec is `aa`'s, the choice of files isn't |
| `.appleArchive` | up to 3,584 bytes | fork < 93% of the bytes | 64 KiB | — | `aa extract`, byte for byte (tests compare with `aa`) |
| `.appleArchiveLZFSE` | yes | same | 64 KiB | — | `aa`'s forms and contents |
| `.xipExpand` | no | fork's 4 KiB blocks ≤ 4/5 of the file's | the chunk's size | ≤ 16 KiB, PNGs | `xip --expand`, byte for byte (NativeAEA) |
| `.lzvnForks` | no | same | same | PNGs | an archive's own `AFT` 7/8 |
| `.zlibInline` | yes, never a fork | < 93% | 64 KiB | — | an archive's own `AFT` 3 |
| `.compressing(codec, level:)` | as `savingBlocks` (not LZVN) | as `savingBlocks` | 64 KiB | — | a codec the caller chooses; zlib forks are type 4 |

**Where compressing saves a block** (`savingBlocks`, 2027-01-01). APFS keeps an extended attribute of up to 128 bytes in the file's own record (`com.apple.decmpfs`, whatever the name's length and the other attributes); a longer one takes blocks of its own. So a file of up to one
block (4 KiB) with a longer attribute takes as much space as plain, for two system calls more, and is slower to read: that was half of Xcode's files and a sixth of its extraction's time. `aa extract` stores them so all the same; its rules stay as policies of their own, for the tests that compare stored bytes
with it. 3,802 bytes is the longest attribute the kernel reads (`MAX_DECMPFS_XATTR_SIZE`): a longer one can be set, and the file then reads as nonsense, in silence. The volume says how large its blocks are and whether attributes take any (`VolumeBlocks`, from the call that reads its capabilities): HFS+ keeps
them in a tree, so a short file goes in one whatever its length. `SavingBlocksTests` checks the rule against the volume's own counts.

`.compressing(.lzbitmap)` and `.compressing(.lzfse)` are `.appleArchive.savingBlocks` and `.appleArchiveLZFSE.savingBlocks`. An archive's type
4 has no preset (`forArchivedType(4)` is `nil`): `aa extract`'s handling of it isn't checked.

A fork's offsets (its table's entries, `fsetxattr`'s position) are 32-bit: a file is compressed into one only while
its fork fits however its chunks compress (`Decmpfs.forkFits(size:layout:)`: every chunk raw, a marker and its bytes,
behind the table, and zlib's map; with the Apple codecs' table the fork ends at `(chunks + 1) * 4 + size + chunks`, at
most 65,531 chunks and 15 bytes, about 4 GiB less 320 KiB; zlib's table and map make its limit a little lower), on
every path (whole, streamed, in pieces); a larger one is written plain. The streamed path allowed up to 4 GiB and trapped storing an entry past it; the wrappers' positions
fail (`EFBIG`) rather than wrap.

`StoragePolicy.forArchivedType(_:)` maps an archive's `AFT` field. Whether a fork pays is decided on the whole file: a
file in memory that doesn't pay is written plain from memory; a streamed one, or a large file written in pieces, is
read back from its fork and rewritten plain (`ForkUnpacker`).

## 5. The scheduler

```mermaid
sequenceDiagram
    autonumber
    participant P as Planner (calling task)
    participant Q as JobQueue (jobs + path ring)
    participant W as Writers (N child tasks)
    participant S as Source (client)
    participant L as File system lanes (width)
    participant K as Kernel
    P->>K: mkdirat (parents first, remembered)
    P->>Q: await push(job, path bytes) — suspends when full
    W->>Q: await pop(path into its buffer)
    W->>S: await source.write(contents, to: &output)
    S->>W: output.write(span) — in place, or gathered, or streamed
    W->>W: compress (on the writer)
    S->>W: write returns (or throws: the file is removed)
    W->>L: a small file: publish(its record), and on with the next job
    W->>S: release(contents)
    W->>L: a large one: await run(make it, or a part of it)
    L->>K: openat, pwrite / fsetxattr, fsetattrlist (or fchflags), close
    P->>P: plan ends: close queue, await writers, await the last record
    P->>K: file copies, hard links, special files, symbolic links, deferred metadata, refused links' copies, directories (lanes of width)
```

`Extraction.run(into:source:settings:_:)` is `@concurrent`; everything inside is `nonisolated(nonsending)`. It starts the
first writer in a `DiscardingTaskGroup`, runs the plan closure on the calling task, closes the queue, waits for the writers,
waits until the lanes have made every file they published, then runs the passes after them. **Writers start as files need them**: a writer that takes a job while none waits for the
next starts one for each job still queued, and at least one, as child tasks in a group of its own, before it works on the
job (`JobQueue.Taken.starts`, decided under the queue's lock), up to `ExtractionSettings.writers`. So a job never waits
behind busy writers while another could start (a source's write may wait for a later file's), and one stream's pieces
start a few writers rather than 24. Several at once keep the tree of writers shallow: in a chain, each starts and ends a
turn of the thread pool after the one before. The planner can't start them itself without its group escaping into it. One `withTaskCancellationHandler` around the group is the operation's only
cancellation handler.

**The client's side.** A `ContentSource` names a file's contents with a small `Contents` value the queue carries. A
writer calls `source.write(contents, to: &output)` on its own task, not on a file system lane (decoding is CPU work,
like compressing), and `release(contents)` exactly once when it's done, whatever happened. The source gives the bytes to
`FileOutput.write(_:)`:
- the whole file in one write (the usual case): written from the source's memory, no copy;
- several writes of a file up to `stagingCapacity` (1 MiB): gathered in the writer's staging buffer, then written as
  one (pages past 2 MiB given back after);
- larger, or of unknown size: streamed, each write written as it comes, or compressed a chunk at a time into the fork, a
  batch of 16 chunks per call.

A file is finished (its attributes, `close`) only after `write(_:to:)` returns, so a source can still fail it after its
last write (NativeZip checks an entry's CRC-32 after writing it): it throws, and the file is removed (a prepared
file is forgotten: it was never made). A source's own error comes back as it threw it, in `DiskError.source(any Error)` (`sourceError`).

`MemorySource` (an `@unsafe` initializer over a mapped or held buffer) is the source for contents already in memory.

**What the formats' drivers share** (`ExtractionHelpers.swift`). A source that decodes keeps a decoder and a buffer per
writer: `WriterLocal<Value>` (`Value` may be noncopyable) holds one slot per writer, made on that writer's first use
and reached through `FileOutput.writerIndex`. A writer's jobs run one at a time, so a slot is never used by two jobs at
once; that guarantee, which RAR's, 7z's, and Zip's sources each relied on, is written down there once. The slots are a
fixed table each writer writes only at its own index, so making one takes no lock. Around the run:
`ExpectedWork` sums a header walk's entries and file bytes with saturation for `ExtractionProgress.addExpected(_:)`;
`Extraction.run(into:source:settings:mappingDisk:_:)` is the run for a format whose plan and source fail with its own
error type, Disk's errors mapped into it and the target closed on every path; `EntryError.flattened(_:)` does the
same mapping for a failure listed without stopping. `Timestamp(windowsFileTime:)` converts RAR's and 7z's FILETIMEs,
exactly for every value.

**Entries compressed one by one** (`PayloadPump`, 2026-12-22): a `Payload` (a range of the mapped archive, its format, its stated
size) read in pieces, each checksummed and given to an async body. The body is what differs: a writer's `write`, a router that cuts
a Mac file's stream into forks, or nothing (verification). Contents of 4 MiB and over are decoded by a child task into one buffer while
the body has the other, which is why it's a class: a child can't borrow a noncopyable value's `mutating` self. Synchronous readers
(contents to a sink) call `begin(_:of:)` and `next(into:)` themselves. NativeLha is on it. ZIP's three writers have the same loops, and
would keep `ZipDecoder` for encrypted entries (their input is staged as it's deciphered); classic StuffIt's `ForkReader` likewise for
its plain forks.

**Large files in pieces** (`PieceSource`, `Planner.beginLargeFile`, `piece(_:of:at:count:)`): NativeAEA's design.
The planner opens the file, and each piece is a job; every piece writes in its turn, in order (a `Mutex` plus
continuations): plain pieces are `pwrite`s (APFS serializes one file's writes, and racing for them costs 40%: RESULTS.md,
2026-11-27, later); compressed pieces compress in parallel first, in place over their own consumed input, then write the
fork. A piece in which no chunk ends is held (`retain`) by the job of the piece that completes its chunk (a
bridge, up to 8 pieces); the job carries the bridged pieces' byte count, so the progress counts them when it's written.
The bridge's first piece is held in the job itself (`Bridge`: 72 bytes more per queued job), so a bridge of one piece,
the only kind pieces of at least a chunk make (NativeAEA's segments), allocates nothing; only pieces smaller than a chunk
make longer bridges, whose further pieces go in an array. The writer reads the bridge once, gathering the head chunk's
start from the bridged pieces' tails into its chunk buffer before any wait.
Pieces must tile the file: each starts where the last ended, holds a byte at least (a streamed file's last may be
empty), and ends within its size; one that doesn't fails the file (`.invalidMetadata`, recorded for its tag or
stopping), as does a plan that returns with the file still open (it was dropped without a word).
The last job's completion finishes the file (the whole-file storage decision, the header, the attributes, `close`); 128
slots, since a slot is held until its last piece is written, behind the queue. A slot is made the first time the planner
takes it (`LargeFileTable`): an extraction without large files makes none. `LargeFileToken.entry` and `isCompressed`
are public (a large file's blobs and hard links need its `EntryToken`).

**Sparse files** (`Planner.beginSparseFile`, `SparseMap`): a large file whose pieces are the bytes stored, one after another, and a map
of where they go. The planner checks and queues them as any large file's (their offsets, sizes, progress, and counts are of
stored bytes, so a size that's only an archive's word overflows nothing), as jobs of their own kind (`sparsePiece`): an ordinary
piece's path is as it was. The map is copied into the file's slot, and the job whose turn it is moves a cursor over it: a run of bytes
to each place, in the turn of their piece. A file with nothing stored is one job, queued with it. On APFS a hole under 16 MiB lasts only if
it's punched once the page it's in is last written, and a small one costs least as zeros: pieces and the holes up to 128 KiB between them go
in one `pwritev` of up to 4 MiB, larger holes are left out, and the punches follow 16 to 32 MiB behind the writes, which is all the zeros ever
take on the disk. (A write for each piece allocates for each; a stretch written without a gap makes the punches in it three times as fast.) The size is
set before the first piece. Only with 4 GiB free, asked for each file: the zeros are space that a file
beside this one can't have meanwhile, and its write would fail for good. If such a write fails all the same, what it wrote is punched away and the rest of the
file goes a piece at a time. Every
hole stays one, to the block (`SparseFileTests` checks it after `fsync`). Other file systems need no punch: Linux's keep their holes, and HFS+,
exFAT, and FAT have none, where the size is set last, so zeros aren't written under the pieces. A punch that fails only costs space, and
a size the volume refuses fails the file (APFS takes 2^55 - 1 bytes). Never compressed.

**Writers.** Each owns its scratch (`WriterCore`: compressed output for a batch, a chunk table, a chunk buffer, a staging
buffer, encoders), made on its first job, each buffer the first time it's needed, and moves it into the `FileOutput`
while the source writes; the path buffers are one allocation for all writers (`ExtractionContext.writerPaths`). A writer
that never gets a job costs its task and nothing else, and one writing plain
files whole makes no buffer at all (about 2.3 MB and 8 allocations a writer when everything is used). A writer suspends only where a thread would
have blocked: for a job, a file system lane's work, and a fork's turn.

**File system lanes** (`FileSystemLanes`): the writers' file system calls run off the cooperative pool, on global
dispatch queues' threads (`run`, which the writer awaits). Writers are tasks on the cooperative pool they share with
the source's decoders, and a writer resumed to make its files (when a permit limited the width) first waited for a
pool thread, which left the file system idle while the cores decoded. A lane is a drain of the lanes' queue: work
starts one while fewer than `fileSystemWidth` run, at the quality of service of the task that submits it, and it ends
when the queue is empty, its `WriterCore` (for paths) kept for the next. Threads of the extraction's own, made as work
needed them, cost a one-file extraction 40% (dispatch's are reused); the first 4 jobs run on the caller, so a
one-file extraction costs what it did before the lanes. Lane work never waits for anything but the file system, and
nothing is submitted once the writers are done (`close`, checked). In debug builds a job carries its submitter's
injected faults and descriptor audit (task locals, which a lane's thread hasn't).

**Slots shared across extractions** (`VolumeSlots`): every running lane holds one of its container's slots, a
process-wide pool per APFS container (`/dev/diskNsM…` → `diskN`; other file systems by `fsid`),
`max(fileSystemWidth + 1, passWidth)` wide (the + 1 leaves a small archive a slot beside a large one where both are
equal), so extractions into one container together never run more lanes than it takes. Lanes are capped at the pool's
width, so a lone extraction runs as before. The pool's lock nests inside the lanes': a failed acquire
and joining the pool's queue are one step; a release frees a slot only when nobody waits, otherwise it pops the
oldest waiting extraction (by seniority: when its lanes were made) and offers it the slot outside the pool's lock
(`slotOffered`: taken if it still has jobs and room, else declined and offered on). After 64 jobs a lane hands its slot
over when an older extraction waits (queueing its own behind it first), never to a younger one: an extraction started
later runs in the slots earlier ones leave and doesn't slow them. The pool also keeps **backlog time**: how long jobs
on the container waited for a lane, which NativeArchives' `ExpansionAdmission` reads. Not slot-bound (deferred: contention from them never showed once admission
ran Xcode-sized expansions in turn): inline jobs, post passes, removal. The design and its measurements: Unwrap's
`DESIGN.md`, "Archives together", and `RESULTS.md`, "many archives at once".

**Prepared files** (`PreparedFile`, `PreparedBlock`; 2027-01-01): a whole file of up to one batch of chunks (1 MiB) is compressed on the writer and copied, with its path and all that its making needs, into the writer's **block**, as a record. When its source has returned without an error the
writer **publishes** the record and goes on with the next job. It never waits for the file to be made, nor holds a finished one back.

Why: an archive of many small files and then large ones is limited by the file system first and by the cores afterwards. Writers that waited for the files they had prepared left three quarters of an M3 Ultra's cores idle for the first two thirds of Xcode's extraction, and the lanes idle for the rest. Now the cores run
ahead, and finished files wait in the form they're stored in: up to 420 MB of Xcode's.

- **Lanes take records** from the block that has had some the longest, after the jobs somebody waits for; the two in turns while somebody waits for a file (`awaitingFile`: a replacement's planner or writer). One at a time, or up to 8 or 128 KiB where many wait, so that they come to the lock less often; a record's job state is finished, and it's
  counted, by the lane that makes it, and its failure is its own (its path, its tag).
- **A block** (1 MiB and a page) is filled by one writer from its start. The writer starts again at the beginning when everything in it is made, and gives it up when the next file doesn't fit; the last record made then frees it for whoever needs one. There are as many as `ExtractionSettings.waitingBytes` (a 64th of the memory, 64 MiB to 1 GiB) holds and
  at least two more than writers, in slabs that double (`PreparedSlab`: a dozen allocations for a gigabyte; pages nobody writes to take no memory, and a block given back is used before one that's new); past that a writer waits for a free one. That wait ends: whoever waits has given its block up, the others have one open each at most, and lanes wait for nothing but the file system.
- **After a stop** (`dropFiles`) what no lane has taken is dropped at once, by whoever stops the extraction: it needs no lane, nor a slot that another extraction may hold for long. Blocks get free, so a writer that waits for one goes on, to its end.
- **The first 16 files** are made by their writers, one at a time: an archive of a few costs no lane's start.
- **A folder's quarantine** is a record too: the planner makes each folder itself (what goes in it needs it) but leaves its mark to the lanes, or everybody waits for the planner (30,000 of Xcode's folders: 1.5 s). These come before all files: files are going into the folder. One that fails is left to the directory pass, which says what fails then; after a stop, when no pass comes, those that no lane has
  set are set at the end (`quarantineFoldersLeft`): what a stopped extraction leaves is quarantined, a bundle's folder too (`StoppedQuarantineTests`).

Who runs out of work lingers before it sleeps: the last lane before it ends, and the first writer that finds the queue empty, look again for about 30 µs, resting between the looks (Bytes' `pauseBriefly()`, `wfe`). Waking either costs its waker about 5 µs, and for writers that's the planner, for whom everybody waits.

**The queue** (`JobQueue`) is a ring of jobs plus a ring of path bytes: the planner's path is copied in by `push` and
out by `pop`, into the writer's NUL-terminated buffer (two paths for a file that replaces an earlier one, §6: its own,
a NUL, and the earlier item's; the writer's buffer holds both). Jobs leave in order, so the path ring's tail is always the oldest
path; nothing is allocated per job. The job ring is allocated uninitialized (a slot is initialized by `push` and moved
out by `pop`), so its pages are touched only as far as jobs fill it. Writers that sleep are woken one after another: a push wakes one unless one is on its way (a few jobs for each that is), and a writer that takes a job while more are queued wakes the next before it works. So no job waits behind a busy
writer, whose source may wait for a later file's. A planner waiting for room is woken at a low-water
mark, once the queue is down to half its jobs and half its path bytes (an empty queue always is), not by every pop: it
then refills the queue in one run. For 20,000 small files that's 1 wait instead of about 2,000 with the default queue,
and a 64-job queue behaves like the default one (RESULTS.md).

**Failures.** `stopsOnFirstFailure` (default): the first failure stops everything; writers skip what's left, the
planner's next call throws it, and `run` throws `.disk(error)`. Off: each failing entry is recorded
(`ExtractionReport.failures`, with the caller's `tag`) and the rest goes on. A file that fails partway is removed; a
plan that throws its own error gets `.plan(error)`.

**Cancellation** stops every part promptly: the handler fails the context with `.cancelled`; the planner throws at its
next call; writers drain the queue without writing. A file being written is removed; finished files stay, and
directories made keep their temporary owner-writable mode (documented; a staging destination's `discard()` removes it
all). Tests check no descriptor is left open under the destination and every content is released once.

**Progress** (`ExtractionProgress`): per-worker slots of five relaxed atomics padded to 256 bytes (a slot is a heap
object aligned to 16 bytes, not 128: its 40 bytes of counters can cross into the next line, and with 128 bytes two
slots' counters would be 104 bytes apart; a test checks the object's size and every alignment); one wrapping add per
entry (one `ldadd`; a checked `add` is a compare-and-swap loop) (files: entries and bytes together; large files: bytes per piece, a
bridged piece's with the piece that writes it). An entry skipped because something is kept there
(`ExistingItemPolicy.skip`) counts done, with its bytes.
A client polls `entries`, `bytes`, and `fractionCompleted`; nothing is published. Totals are set (`setExpected`) or
added to as a client learns them (`addExpected`: NativeZip's extractor, an archive at a time).

**Stored bytes** (`finishedBytes`, `storedBytes`, `codecs`): what APFS compression saves, live. A regular file counts
once, when its stored form is final, in its writer's slot with its entry (`Slot.addFile`): its size to `finished`; its
stored bytes less its size to `storedLessFinished` (0, and no add, for a plain file); its codec's bit OR'd into
`codecBits` the first time (a plain load first). Reading sums the slots and builds the `Set`. Each site knows its stored
size from what it wrote (`StoredSize`): a plain file's size; an inline attribute's count (header and data, from
`WriterCore.Form.inline`); a fork's count (table, chunks, and zlib's 50-byte map: `ForkLayout.forkCount(end:)`) plus the
16-byte header. The sites:

| Site | Stored size from |
|---|---|
| `FileOutput.complete()`: whole (`writeWhole`), one batch or several (`writeBatches`), streamed (`finishStream`) | `Form.stored(count:)`; the batches' or stream's fork end; plain when the fork didn't pay (rewritten or unpacked) |
| Prepared files (`ExtractionContext.make`) | `PreparedFile.storedSize`: the record's count (the attribute, or the fork plus the header) |
| Large files in pieces (`finishLargeFile`) | the last piece's fork end, plus the map; the size when the fork was unpacked |
| The deferred pass, when a resource fork among a compressed file's attachments makes the kernel decompress it | two `fgetxattr` size queries before the attachments (that file only), then `st_size − before` on slot 0 |

Not counted: files not written (skipped by `ExistingItemPolicy.skip`, superseded under `keepLast`, dropped, refused,
failed), hard links (a volume without them gets copies: links, not files of the archive), `FileWriter.writeFile` (no
progress). A file a later one replaces stays counted (as in `bytes`). A decompressed file's codec stays in `codecs` (a
mask can't be taken back: it says which codecs were used).

**Deferred files** (`DiskError.deferred`): a source that can't finish a file now (NativeRar: a stream needing a
larger PPMd model than the decoder memory had free) throws `.disk(.deferred)`. Its writer removes what it wrote, as
for a failure, takes streamed bytes back out of its progress slot, and parks the job instead of failing it: the job's
fields and its own path's bytes are copied (`ParkedJob`; the queue's ring and the writer's buffer are reused), it's
listed in the context, and its `JobStates` entry goes to `parked`, which waiters read as `unmade` (a replacement goes
on). The plan, once the source has new contents, takes the parked jobs in push order (`Planner.deferredTags()`) and
queues them again (`requeueDeferred(_:)`, beside whatever produces the contents: it suspends while the queue is full).
A parked file a later entry replaced (`keepLast`) is dropped then, counted done as a superseded one is, or, if other
names link to it, written straight to the hidden name it was kept under (`Planner.displaced`; `supersedeParked` when
it was parked before the later entry came). Its claim is kept, so it's never a duplicate of itself; what it set aside
was set aside before its source wrote. Directory descriptors stay open until the run ends. Pieces never park.
Parked jobs left when the writers end fail with `deferred`. Tests: `DeferredFileTests`.

## 6. Entries that are one item

Two entries can be one item on the destination's volume: one path named twice, or names the volume folds together
(`Readme.txt` and `README.txt` where case folds; `é` composed and decomposed on every Mac volume). No folding function
matches every volume (APFS folds σ/ς and ß/ss, which `lowercased()` doesn't; HFS+ keeps the Kelvin sign apart from K;
exFAT keeps combining marks in different orders apart; FAT folds no non-ASCII case), so **the planner finds candidates
and the volume decides** (`Claims.swift`):

- **Claims.** Every planned path is claimed (`ClaimTable`, open addressing, about 48 bytes a claim plus the path, kept
  in the planner's arena) under a deliberately generous fold (`NameFold`): ASCII capitals lowered eight bytes at a time,
  anything else through Core Foundation (uppercased, then case, diacritic, and width folding, then NFKD, and the
  characters HFS+ ignores removed: APFS folds case fully, which lowercasing alone misses for U+0345, U+1C80–1C88,
  and the Greek iota subscripts), hashed with
  `Hasher` (keyed per process). An ASCII name allocates nothing; a non-ASCII one allocates once (its string, for
  Core Foundation's validation; the mutable string and the folded bytes are reused) and costs about 28 K instructions
  (RESULTS.md). Invalid UTF-8 is hashed as it is. A claim is taken only once its entry's plan succeeded.
  Directories are claimed in `ensureDirectory`, so only on a `DirectoryTable` miss.
- **Confirming.** A claim with the same hash is only a candidate. The volume confirms: the parents are the same
  directory (equal bytes, or `fstatat` inodes), and the names collide when created in a private probe directory
  (`ProbeDirectory`: `open(O_CREAT | O_EXCL)` of the first name, then the second; `EEXIST` means one name; both
  unlinked through the spelling that made each). The probe directory (`.probe.partial-…`, a staging name, so a sweep
  takes one a crash leaves: in a destination that isn't a staging directory, only when its client sweeps that
  directory too, `sweepAbandoned(in:)` on it) is made on the first need and removed before the directories' metadata pass (the
  destination's times stay the archive's), or at the end of a failed run. Names whose parent is on another volume (a
  mount point inside the destination) are probed in a short-lived probe directory on that volume. A probe create that
  fails for anything but a name the volume can't hold is an error, naming the destination. Exact on every volume type, unknown ones
  included, at a few calls per candidate and none otherwise.
- **The rule** (`ExtractionSettings.duplicates`, `DuplicatePolicy`; the default `.keepLast`): `.keepFirst` drops the
  later entry (contents released, counted done in the progress and in `ExtractionReport.duplicatesDropped`);
  `.keepLast` replaces the earlier; `.fail` fails the later without stopping (`failWithoutStopping`: listed, and thrown
  once everything else is extracted when `stopsOnFirstFailure` is on). Directories merge under every rule, with one
  directory fix per folded path (the first listing's, the last's under `.keepLast`). A directory never replaces a file
  and a file never replaces a directory (the later is dropped or fails); an entry beneath a path a file or link claims
  is the directory that path would need (`ensureDirectory` checks the claim before `mkdir`); under `.keepLast` a
  directory replaces a symbolic link (not a special file). An entry whose plan fails after it replaced another (its
  `mkdir` or `create`) leaves the claim vacant: passed over, so the next entry there neither drops nor replaces again.
- **Replacing** (`displace`): a queued file is superseded (its writer skips it); one under way, or done, is waited for
  by the later file's writer and then set aside through its own spelling (exFAT finds a case-folded name, and FAT a
  decomposed one, only through the spelling that made it): renamed into the probe directory (`rN`, locking flags
  cleared if the rename needs it) and unlinked (on another volume, `EXDEV`: unlinked where it is; one kept hidden for
  the names linked to it can't go there, and the later entry fails with `EXDEV`: a mount point inside the destination
  holding a replaced hard-link target, left as it is). `.replace` of an
  earlier extraction's item (`existingItems`) unlinks through the other normalizations too where the entry's spelling
  finds it but can't unlink it (exFAT). Only the extraction's own item is set aside (its job ended `made`),
  whatever `existingItems` says. A link, hard link, or special file is struck from the post-pass lists. A later link
  or special file that replaces a file sets it aside after the writers (`setAsideReplaced`, before the hard-link
  pass); a large file the planner opens waits in the planner, before its `create`. Whatever a replaced or dropped
  entry carried goes with it: its deferred record, attachments given by path (struck through a chain on the claim;
  `._NAME` right after a dropped or refused entry goes with it too), its directory fix.
- **Hard links.** A dropped or replaced file that other names link to (planned `hardLinked`, or named by a tar link by
  path; dropped for its own name or for its parent's) is still written, under a hidden name in the probe directory
  (`hN`), and its links (planned, and planned later
  through its token: `redirects`; and by path, resolved after the replacement) are made from there; its deferred
  metadata goes there too. The hidden name goes with the probe directory, after the links and copies are made: unlinked
  first, a lock or a deny-delete ACL lifted through a descriptor and put back on the inode the links share. A tar link
  by path to an entry dropped or refused (kept as a `.dropped` claim, which no other lookup sees) goes with it; one to
  a symbolic link is made after the symbolic links and links the link itself (another symbolic link where the volume
  refuses hard links). A link by path to a name resolves to the entry the volume
  says is there now (the survivor), and a link to a link to its file.
- **Clients' answers.** `Planner.claim(at:)` says what's planned at a path (kind, modification time), folded and
  confirmed the same way, for a client's own decisions (NativeZip's `-n`, `-f`, `-u`); `reserveSymbolicLink` and
  `fillSymbolicLink` claim a link's path in archive order when its target comes later (Native7z). The planner counts the
  archive's top-level names as planned (`TopLevelNames`: first components, exact bytes, the root entry left out,
  dropped duplicates included) for `publishUnwrapped(as:topLevel:)`.

**Job states** (`JobStates`, `.keepLast` only): every file job (and large file) has a sequence number and one byte of
state (queued, started, made, unmade, superseded; a waited bit on top) in chunks of 16,384 allocated as jobs are pushed,
through a chunk directory allocated once (zeroed pages) and never moved. A writer starts a job with a
compare-and-exchange from queued (superseded: skipped, counted done, `unmade` stored) and ends it with an exchange to
`made` or `unmade`; if the old value has the waited bit, it takes the lock and resumes the job's waiters. A waiter
takes the lock, sets the waited bit by compare-and-exchange (returning at once if the job is done), and appends its
continuation before unlocking: no lost wake-up. Waits are on the planner or a writer, never on a lane; jobs are popped
in push order, so the job waited for was popped earlier and a writer has it, has published it, or is done with it. A published file is
made by a lane, which waits for nothing but the file system and takes records first while somebody waits for a file. Jobs skipped after a stop
store their end too, and a stop (a failure, cancellation) resumes every waiter (`ExtractionContext.fail`), so a
replacement never outlives its extraction. A file planned while a large file is still open can't replace it (its
pieces come later): it fails (a link or special file can: it sets the file aside after the writers).

## 7. Concurrency rules followed

- Internal async functions `nonisolated(nonsending)`; the entry point `@concurrent`.
- Waits are `Mutex` state plus a continuation, taken synchronously under the lock when nothing has to wait, checked
  again under the lock inside the continuation's body, removed under the lock, resumed outside it. `UnsafeContinuation`
  in release (a `@safe` wrapper), `CheckedContinuation` in debug: BytesAsync's `Continuation` and `withContinuation`,
  which the slot pool, the latch, this package's queue, the job states, and a large file's fork turns all wait
  with (a lane's `run` takes an `UnsafeContinuation` in debug too: its job resumes it exactly once).
- One cancellation handler per operation.
- Writer counts and widths from a description of the machine (BytesAsync's `SystemResources`, given to
  `ExtractionSettings(resources:)`; `DiskDefaults`): writers = performance cores of every level, width = half of
  them and at most one cluster's, 2 to 5 (RESULTS.md, "Lanes, width 5 (the default now)" for the M3 Ultra's 5, and
  2026-12-26 for an M1 Max's 4), the later passes = one cluster's. Configurable.
- A container's speed is found from the writes extractions make (`WriteRateMeter`, in `VolumeSlots`): bytes over the
  time any write of 1 MiB or more was in flight, per GiB, the latest standing. `Destination.storage` gives it to
  whoever chooses decoders; nothing is written to find it, so a process's first GiB on a volume goes without.
- Memory is bounded by the queue (16,384 jobs, 4 MiB of paths), the client's own buffers (released as written), and
  each writer's scratch (about 1.2 MB plus its staging buffer, made on its first job). What isn't used isn't made:
  writers' scratch, large-file slots, and the job ring's pages (RESULTS.md: a one-file extraction went from 963 to
  193 mallocs and 532 to 44 process syscalls).
- Settings are `ExtractionSettings` (it was `ExtractionOptions`, which NativeZip's public options type shares a name
  with).

## 8. Counting calls

Every file system call goes through `Sys` (`Syscalls.swift`). With the `SyscallCounting` trait each wrapper adds one to
an atomic per kind; without it (the default) the wrappers are the calls. `SyscallCounter` reads them; the
benchmarks report the total as `Disk syscalls` beside package-benchmark's process-wide `.syscalls` (which on macOS
counts every thread's Unix and Mach calls: waits, the allocator, the runtime).

In debug builds the same wrappers take injected failures (`SyscallFaults`, a task-local: a kind of call and the `errno`
it sets, for the task that sets it and the tasks it starts) and record every descriptor opened and closed, in order.
Release builds compile none of it. Tests reach the paths a working volume rarely takes (a refused quarantine, a full
disk, a failed link) and check `doubleCloses` and `leftOpen` are empty.

Debug builds also tell an app of calls on its main thread (`MainThreadCalls`): each wrapper, and a client's own calls
marked with `note(_:)`, reports to the handler the app sets as it launches, or to a test's (`reporting(to:_:)`, a
task-local). No handler, no check: a tool's main thread is its own.

## 9. Descriptor lifetimes

A descriptor is closed where the code decides its use ends, never whenever its owner happens to be destroyed: the
extraction's descriptors when Disk's last pass returns, a file's after its last write, a client's destination when the
client is done with it (`Destination.close()`, or `publish`, `publishUnwrapped`, `discard`, which close it). Nothing
relies on `deinit` (RAII) to close.

- `OwnedDescriptor` (`Descriptors.swift`): one owner (noncopyable), `consuming close()` and `release()`. Closing twice,
  or using it after closing, doesn't compile. A writer's file is an `OwnedDescriptor?`, taken when it's closed.
- `DescriptorSlot`: a descriptor several threads read (a destination's, used by every writer). `close()` swaps in -1
  atomically and closes once, so a late reader gets `EBADF`, never a number the kernel has since given another file.
  `Destination`, `InputFile`, `OutputFile`, and a large file's state hold slots; their `close()` is safe to call more
  than once, from any thread.
- `deinit` is an audit. A descriptor still open when its owner goes was never closed on purpose: `DescriptorAudit`
  counts it (per task, for tests running in parallel), names it on standard error in debug builds, and closes it, so a
  missed close doesn't also leak in a shipped build.

The checks run with every test, not as a separate audit: Bytes' `LifetimeChecks` trait (`.diskLifetimes` in Disk's,
NativeZip's, and NativeAEA's suites) fails a test that drops a descriptor (the audit's count through `DiskLifetimes`,
DiskTestSupport) or leaves anything open under its `TemporaryDirectory`s when they're removed (`OpenFiles`, from
`proc_pidinfo`). `LifetimeTests` checks the checks: a dropped destination is counted, an open file is seen, the
survey's double close (a destination whose quarantine failed closed its descriptor, then `deinit` closed the number
again) fails against the old code, and every descriptor closes once when any one call of an extraction fails.

The cost: an `OwnedDescriptor?` is 8 bytes (its kind is a byte), and taking it is a load, a tag test, and a store:
13–17 instructions per file on the writers' paths, no calls (RESULTS.md, 2026-11-23).

## 10. Split files

A file cut into parts is read as one through two types; a single file pays nothing for either (one nil check).

- **`MappedParts`** for what reads mappings (7z, ZIP): the parts' mappings and where each starts. `run(at:)` gives the
  longest stretch in one part, in place; `withBytes(_:scratch:_:)` joins a short range that crosses, `mapped(_:)` one that
  must be kept (an archive's directory), `joined()` everything, in an unlinked temporary file, for readers that take one
  mapping (StuffIt, XAR, RAR inside numbered parts, StuffIt's own split files). Parts are any ranges of mapped files.
- **`InputFile(parts:)`** for what reads with `pread` (NativeAEA's formats): parts are opened as they're read, 16 idle ones
  kept, so a set of thousands works under a limit of 256 descriptors.
- **`NumberedParts`** is the names' rule (`NAME.EXT.001`, …): one `stat` a part, ended only by `ENOENT`; a part that can't
  be asked about, and a set numbered from 000, are errors that name the file. `7zz x` joins what it finds before a gap and
  reports success; this never does.
- **`SplitParts.shortPart` and `cutPart`** say which part seems cut short: one before the last smaller than another, or the
  last when what's in the set goes on past it. When the last is as long as the others and the set isn't whole, the next is
  missing. Sizes aren't proof (`7zz -v10m -v20m`): a format whose own sizes add up is right first.

**Not contiguous mappings.** Parts that are multiples of the page size can be mapped end to end with `MAP_FIXED` (probed:
ten parts of 10 MiB compare equal to the whole), and a set would then be one `MappedFile`. Not done: floppy, decimal, and
4 GiB − 1 parts can't be, so pieces are needed anyway, and would then run only on rare sets, by the page size (4, 16, or
64 KiB). Pieces cost 7z and ZIP under 1% on 100 MB in nine parts (`Native7z/RESULTS.md`, 2026-12-22).

## 11. Linux

Disk, the format packages, and `unwrap`/`nunzip` build and run on Linux arm64 (glibc; swift.org's image through
`Tools/linux`) and extract the same trees as on macOS, with the same containment (2026-12-13). Every Linux path is
behind `#if`, so the Darwin side compiles to what it did. The Linux calls are in `SyscallsLinux.swift`, the same `Sys`
as Darwin's `Syscalls.swift` (counted and failed the same way), so call sites keep Darwin's names and flags.

**Imports.** `import System` becomes swift-system's `SystemPackage` on Linux (a dependency built only there; public
API keeps `FilePath`), `import Darwin` becomes `Glibc`; Core Foundation and `membership` are Darwin-only. Swift's Glibc
module is imported without `_GNU_SOURCE` (no `O_PATH`, `openat2`, `renameat2`, `copy_file_range`, `AT_EMPTY_PATH`,
`UTIME_OMIT`, `fstatfs`, `mallinfo2`), so the Linux-only C target `CDiskLinux` holds one-call wrappers; its header
includes no system header (one that did claimed `struct stat` from Swift's Glibc module), its `.c` includes glibc's
with `_GNU_SOURCE`.

**Containment, as strong as macOS's.** Darwin's `O_NOFOLLOW_ANY`, `O_RESOLVE_BENEATH`, `AT_SYMLINK_NOFOLLOW_ANY`,
`AT_RESOLVE_BENEATH` are Disk-private bits above every Linux flag (`__O_TMPFILE` is bit 22, `AT_RECURSIVE` bit 15),
stripped before every call; `openat2` refuses unknown bits, so a stray one fails loudly.
- A path opened with them goes through `openat2` with `RESOLVE_NO_SYMLINKS` (any link, the last component's included,
  is `ELOOP`) and `RESOLVE_BENEATH`. No `openat2` (kernels before 5.6): extraction fails ("Function not implemented"),
  never falls back to weaker containment.
- An item by path (`fstatat`, `fchmodat`, `setattrlistat` with `*_NOFOLLOW_ANY`) is opened once with
  `openat2(O_PATH | O_NOFOLLOW | O_CLOEXEC)` (a trailing link opens as itself; `link/` is `ELOOP`, `file/` `ENOTDIR`),
  then `fstat`, or `fchown`/`fchmod`/`futimens` on an open descriptor; `fchownat`/`fchmodat`/`utimensat` with
  `AT_EMPTY_PATH` on an `O_PATH` one, falling back to `/proc/self/fd/N` where `AT_EMPTY_PATH` is refused (only
  `fchmodat2`, kernel 6.6, takes it for modes; `utimensat` before 5.8), never for a link, whose times are then left.
  Not by splitting at the parent: an empty leaf, and a trailing slash follows a link even with `AT_SYMLINK_NOFOLLOW`.
- A name to create, link, unlink, or rename: its parent resolved with `openat2(O_PATH | O_DIRECTORY, …)`, the call on
  the leaf verbatim; `.`/`..` leaves refused when resolving beneath. `renameatx_np(RENAME_EXCL)` is
  `renameat2(RENAME_NOREPLACE)`. (`linkat(AT_EMPTY_PATH)` needs `CAP_DAC_READ_SEARCH`: not used.)
- `EXDEV` from an `openat2` resolution becomes Disk's own `ENOTCAPABLE` (past Linux's errno range), so
  `escapesDestination`; `EXDEV` from `linkat`/`renameat2` stays a cross-device error. Refusals Linux spells
  differently become `ENOTSUP`: `EPERM` from links, symlinks, and special files on vfat and exFAT, and
  `renameat2(RENAME_NOREPLACE)`'s `EINVAL` off the local file systems.
- `O_SYMLINK` is `O_PATH | O_NOFOLLOW`; `openat2` refuses `O_PATH` with an access mode or `O_NONBLOCK`, so it doesn't
  combine with the private flags (no caller does).

**Mac metadata** goes down the paths Disk has for volumes that refuse it, counted in `VolumeShortfalls`, never failing
an entry: extended attributes and ACLs are dropped where they're applied (`withoutExtendedAttributes`,
`withoutAccessControlList`); an `AttributeList` with BSD flags returns `ENOTSUP` before any call, so the retry drops
them (`withoutFlags`); owner (`fchown` first: it clears set-ID bits), mode, and times are applied, creation times
dropped, modes skipped for links. Volume capabilities: no `decmpfs` compression, native extended attributes (so no
AppleDouble `._` files), file identities only on the local file systems `VolumeKind` lists by `f_type` (off on vfat,
exFAT, network, FUSE, cluster). Case-insensitive: vfat and exFAT; everything else sensitive.

**Everything else.** `fcopyfile` is `copy_file_range`, `pread`/`pwrite` where it refuses; archives are mapped directly
(`truncationFaults` false), and the explicit private copy is an `O_TMPFILE` in `$TMPDIR` (or `/tmp`), `mkstemp` and
unlink where that's refused. The umask comes from `/proc/self/status` (glibc's `getumask` exists only on Hurd), else
0o077, never more permissive; Disk's public `getumask()` serves NativeZip, Native7z, NativeRar. CPUs from
`sched_getaffinity` (a container's or `taskset`'s share). Staging tags: a hash of `/etc/machine-id` (stable across
boots, so a crash's staging is swept) and the PID namespace's inode (containers sharing a volume don't judge each
other's processes), a process's start from `/proc/PID/stat` field 22 parsed after the last `)`; unreadable, or a
`/proc` that isn't this namespace's, no sweep. The sweep runs only on the local file systems `VolumeKind` lists (ext2–4,
XFS, Btrfs, tmpfs, overlayfs, F2FS, ZFS, bcachefs, JFS, ReiserFS, ntfs3, HFS+, ramfs, vfat, exFAT), never on cluster
ones (Lustre, GPFS, OCFS2, GFS2, BeeGFS) where one host could judge another's live PID gone. Devices: the walkers pack
Darwin's `major << 24 | minor`, Linux's `mknodat` wrapper unpacks it for `makedev`. `HeapUsage.bytesInUse` is
`malloc_zone_statistics` on Darwin, `mallinfo2` on Linux. Lanes start with `queue.async` (Dispatch's queue is a Swift
object there), QoS classes compared by case. `dev_t`/`ino_t` widths differ (Darwin's `Int32`/`UInt64`, Linux's
`UInt`); `MAXSYMLINKS` is 40.

**Checked** (2026-12-13, kernel 6.18): the `archive-coverage` and `nativezip-formats` sets (54 archives) give the same
paths, types, modes, sizes, mtimes, SHA-256s, and link targets as macOS, debug and release, and again with
`fchmodat2` made to return `ENOSYS` under seccomp (an older kernel); hostile tars (links out then files through them,
`../../x`, absolute names) refused or contained as on the Mac. Differences are the volume's: ext4 is case-sensitive, so
the collision archives extract every name. DOS times are local: compare with `TZ=America/Detroit` (swift-foundation
takes a zone name from `TZ`, not a POSIX rule).

**Tests on other disks** (2026-12-22). Disk's suite runs whole on Linux and macOS: 283 tests, what a disk can't have shown
as skipped with its reason. Tests don't ask which platform they're on but what their disk does: `TestDisk`
(DiskTestSupport), measured by making items on it, never by Disk's own code. `TestDisk.current` is the disk the
temporary directories are on; `spelling(_:of:)` gives a second name that is the same item there (another case, or the
same name where case counts), so the duplicate tests collide on every format; `kept(_:_:)` is a value where the disk
keeps it and `nil` elsewhere; `.needs(…)` is for tests with nothing left to check. One disk is tested on each platform so
far, the image's and the boot volume; `EXPERIMENTS_TEST_DIRECTORY` (`TemporaryDirectory.root`) or `TestVolume.disk` point
the same tests at another format. Time zones are compared with the C library there, not with Foundation, whose Linux
build carries its own copy of the zone database.

**Left open**: archived `user.*` extended attributes from Linux tars (a passthrough must never pass `security.*`,
`trusted.*`, or `system.*`); ext4 `casefold` directories are treated as case-sensitive; device majors past 255 are cut
by the walkers; a hard link whose source has a trailing slash fails (`EPERM`, nothing escaping; `EntryPath` gives no
such source); on kernels before 5.8 a link's times are left; musl/static SDK builds, the Unwrap app, and benchmarks
on Linux were out of the port's scope, and the archive packages' tests build there but haven't been run
(`Tools/README.md`).
