# From archive to disk: how files reach APFS, and how Disk writes them fast

Expanding an archive of a hundred thousand files is mostly file-system work. Every file costs a handful of system calls,
and the volume does that work one transaction at a time, while decoding the bytes is often the cheap part. This explains
what the kernel and APFS do with each call, and how we arrange the calls so that the file system is never left waiting
and never asked for more than it can give. Arranged that way, Unwrap expands Xcode in 9 to 11 seconds, where Archive
Utility takes 54 to 73.
<!-- src: Unwrap/RESULTS.md "2026-12-22: 1.4.0's app" (`open -W`, launch to quit: `.xip` 11.31, `.aea` 9.34, M3 Ultra, macOS 27.3.1); "2026-12-13: 1.2.0 against 1.1.2" (Archive Utility 53.76–73.05 s, macOS 27.2.1) -->

**What Disk is.** Disk is our Swift package that writes an extracted tree to a volume: path containment, staging,
writers, APFS compression, metadata, and progress. The archive formats built on it (NativeAEA for Apple's archives, the
ZIP, 7z, RAR, StuffIt, cabinet, and LHA readers) and Unwrap, our macOS archive app with its `unwrap` command-line tool,
supply the entries and the bytes.

**How to read it.** [Part I](#part-i-how-a-file-reaches-the-disk) is about the system: what happens between a `write`
call and the drive, how APFS stores a file, and what creating files costs. [Part II](#part-ii-how-disk-writes-a-tree) is
about Disk. Terms are in **bold** where defined and collected in the [Glossary](#glossary);
[Swift to Silicon](../Bytes/FOUNDATIONS.md) covers the CPU, [the Bytes guide](../Bytes/OPTIMIZATION.md) the codecs,
and [the concurrency guide](../Bytes/CONCURRENCY.md) the Swift concurrency that Disk's writers run on.

**The machine.** Unless a section says otherwise, numbers come from an Apple M3 Ultra (24 performance and 8 efficiency
cores) running macOS 27.2 to 27.3.1, with Xcode 27.3 (Swift 6.4.4) and release builds. A few come from an Apple M1 Max
(8 performance and 2 efficiency cores), and those say so. File-system timings vary 20 to 40% between runs, so counts of
system calls, instructions, and allocations are the firm numbers. Where a section says "the probe", it means a small C
program that measures one effect, run on an internal SSD with an 82% full APFS volume and other work going on: it shows
the shape of the effect, not a benchmark's precision.
<!-- src: Disk/RESULTS.md headers (M3 Ultra; "instruction, call, and allocation counts are the firm numbers"); AGENTS.md "Benchmarks" ("File-system rows vary 20–40%"); probes in ~/Scratch/docs-conc-disk.noindex/disk-a/probes (load 5 to 9, volume 82% full) -->

## Contents

- [Part I. How a file reaches the disk](#part-i-how-a-file-reaches-the-disk)
  - [1. From `write` to the drive](#1-from-write-to-the-drive)
  - [2. Inside APFS](#2-inside-apfs)
  - [3. Making many files](#3-making-many-files)
  - [4. Metadata](#4-metadata)
  - [5. Transparent compression](#5-transparent-compression)
  - [6. Space](#6-space)
  - [7. Seeing file-system work](#7-seeing-file-system-work)
- [Part II. How Disk writes a tree](#part-ii-how-disk-writes-a-tree)
  - [1. The shape of an extraction](#1-the-shape-of-an-extraction)
  - [2. Paths that can't escape](#2-paths-that-cant-escape)
  - [3. Staging, publishing, and cleaning up](#3-staging-publishing-and-cleaning-up)
  - [4. Writing one file](#4-writing-one-file)
  - [5. Lanes: how many threads touch the file system](#5-lanes-how-many-threads-touch-the-file-system)
  - [6. Metadata after the data](#6-metadata-after-the-data)
  - [7. When the volume runs out](#7-when-the-volume-runs-out)
  - [8. What it measured](#8-what-it-measured)
- [Glossary](#glossary)

## Part I. How a file reaches the disk

Extracting an archive is mostly a conversation with the file system: for each of a hundred thousand files, a program
asks the kernel to create a name, put bytes under it, stamp it with times, modes, and attributes, and close it. The
decoding that produces those bytes is often the cheap part. This part explains what the other side of that conversation
does: what a system call is and what it costs, where written bytes go and when they are really
on the drive, how APFS (the Apple File System) stores names, data, and metadata, why creating many files stops scaling
at a few threads, what extended attributes, flags, and quarantine are, how transparent compression stores a file, and
what "free space" means on a volume. [Part II](#part-ii-how-disk-writes-a-tree) then shows how Disk turns these facts
into a fast and safe extractor.


### 1. From `write` to the drive

#### 1.1 System calls, and what one costs

A program runs in **user space**: it can compute on its own memory but cannot touch the drive, the network, or another
process's memory. The **kernel** (xnu, on macOS) runs with full privilege and does those things on the program's
behalf. A program asks by making a **system call** (**syscall**): it puts a call number and arguments in registers and
executes an instruction (`svc` on ARM64) that traps into the kernel; the kernel does the work, puts the result in a
register, and returns to the program. Everything that is "the file system" from a program's point of view (`open`,
`write`, `rename`, `fsetxattr`) is a syscall, wrapped by a function in libSystem.

A trap is cheap but not free: the core changes privilege level, switches to the kernel's stack, validates arguments, and
afterwards may have lost some cache and predictor state. Measured here, a call that does nothing (`getpid`) takes about
80 ns, which at 4 GHz is about 320 cycles: more than a thousand simple instructions' worth of issue slots (the pipeline
of [FOUNDATIONS.md, "1.1 Instructions, pipelines, and issue width"](../Bytes/FOUNDATIONS.md#11-instructions-pipelines-and-issue-width)
can start about 8 a cycle). A real file-system call does real work on top of that:

| Call (one thread, cached file) | Measured cost |
|---|---|
| `getpid` (does nothing) | about 80 ns |
| `stat` of a path | about 800 ns |
| 4 KiB `pwrite` overwriting a cached file | about 1,000 ns |
| `open` plus `close` of an existing file | about 9,000 to 11,000 ns |
| `open(O_CREAT)`, 100-byte `write`, `close` of a new file (see 3.1) | about 50,000 ns |

<!-- src: probe ~/Scratch/docs-conc-disk.noindex/disk-a/probes/sys.c, two runs, M3 Ultra, load 5 to 9 (getpid 77 and 85 ns; pwrite 985 and 1,079 ns; open+close 8,762 and 11,372 ns; stat 849 and 787 ns); the last row is probes/creates.c, one thread, 40,000 files in 2.020 s = 50 µs each (1 thread, shared 0) -->

So the cost of file work is in the calls, and the useful way to count it is calls per file. Disk's table of what each
kind of entry costs is what its design follows from: a plain file with a time and mode takes four calls (`openat`,
`pwrite`, `fsetattrlist`, `close`), an APFS-compressed one with a resource fork five or six, and every extended
attribute adds one more. The instruction counts tell the same story from the other side: a package benchmark of small
files retires roughly a million instructions per file, almost all of them the kernel's.
<!-- src: Disk/RESULTS.md "2026-11-20: the package" / "Calls per entry" (plain file with times 4; compressed inline 4-5, fork 5-6; +1 quarantine); Disk/RESULTS.md "2026-11-20: the package" / "Path checks" ("per-entry instructions here are dominated by the kernel's ~1 M") -->

Two more words used throughout. A **file descriptor** (**fd**) is the small integer `open` returns: an index into the
process's table of open files, each entry pointing at a kernel structure that remembers the file, the offset, and the
access mode. The table is finite (a macOS app's soft limit is 256 descriptors by default), so code that opens many
files at once must close what it opens; Disk's tree remover (3.5) keeps at most 32 directories open for this reason.
A call that takes a descriptor (`fsetxattr`, `fchflags`, `fsetattrlist`) acts on the file the descriptor names, whatever
the path now says; a call that takes a path (`setxattr`, `rename`) looks the path up again each time.
<!-- src: Disk/Sources/Disk/TreeRemoval.swift (doc comment: "an app's soft limit is 256 descriptors", defaultDescriptorBudget = 32) -->

#### 1.2 Paths, the VFS, and vnodes

A path such as `Xcode.app/Contents/MacOS/Xcode` is not looked up by the file system as a string. The kernel's **virtual
file system layer** (**VFS**) splits it into components and walks it one component at a time from the root (or, for the
`*at` calls such as `openat`, from a directory descriptor). Each step asks: in the directory I am in, what is the name
`Contents`? The kernel keeps a **name cache** of recent answers, so repeated lookups of a path cost a hash lookup, not a
file-system call. That is why opening each parent directory and creating files relative to it (`openat(parent, name)`)
is no faster than passing the full path: the name cache already makes the walk cheap, and opening the directory is one
more call.
<!-- src: LESSONS.md "Apple Encrypted Archives and the LZMA decoder (2026-11-18)" ("Creating entries relative to an open parent wasn't faster than paths from the destination (3% slower: the name cache makes lookups cheap, and opening each directory is one more call)"); NativeAEA/RESULTS.md "What didn't work" (8.28 to 8.40 s against 7.98 to 8.17 s) -->

The result of a lookup is a **vnode**: the kernel's in-memory object for one file, directory, or link, whatever file
system holds it. The VFS keeps no copy of file-system-specific details; it holds a vnode and a table of operations
(look this name up, create a file, read these pages, set these attributes) that the file system, here APFS, fills in. The
same layering is why one `write` call works on APFS, on an exFAT USB stick, and on an SMB share: the VFS calls the
volume's `write` operation, and the volume does what it can. What it cannot do surfaces as an error, and Disk asks the
volume once what it supports (section 4.7 describes the **volume capabilities** it asks for) instead of failing file by
file.
<!-- src: general background (xnu's VFS: bsd/vfs/vfs_lookup.c, vnode operations vector); Disk/ARCHITECTURE.md "2. Paths and the destination" and LESSONS.md "exFAT, FAT, and what a volume refuses (2026-11-27)" (fgetattrlist capabilities asked once per destination) -->

A **mount** attaches a file system's volume to a directory of the tree. On this machine `/` is a sealed, read-only
system volume, and your files live on a separate Data volume mounted at `/System/Volumes/Data`, both in one APFS
container (2.1). Paths under your home directory resolve through a firmlink into the Data volume. Every `statfs`,
free-space, and flag question below is asked of the volume the path is on.
<!-- src: mount | grep " / " (/dev/disk3s1s1 on / (apfs, sealed, local, read-only, journaled)); diskutil info / (APFS Container: disk3); Tools/disk-space output (path default /System/Volumes/Data) -->

#### 1.3 What `write` does: the unified buffer cache

`write(fd, buf, n)` copies `n` bytes from the program's buffer into the kernel and returns. It does **not**, in the
usual case, put them on the drive. The kernel holds recently read and written file data in memory, in the **unified
buffer cache** (**UBC**): "unified" because file data lives in the same virtual-memory pages the system uses for
everything else, which is also why a file that was just written and a file mapped with `mmap` are the same pages. A
`write` finds (or creates) the cache page for each 16 KiB range of the file (the page size on Apple silicon), copies the
bytes in, marks the page **dirty** (changed since it was last on the drive), and returns. A later `read` of the same range
hits the cache and never goes near the drive.
<!-- src: general background: Apple, "Kernel Programming Guide" / "File Systems Overview"; Singh, "Mac OS X Internals" ch. 12 (UBC); page size: sysctl -n hw.pagesize (16384 on Apple silicon) -->

This is why a `write` is fast, and why the speed of "writing a file" is mostly the speed of a memory copy:

| Probe | Result |
|---|---|
| 512 MiB as 1 MiB `write`s | 0.18 to 0.24 s, 2.2 to 3.0 GB/s |
| `close` of that file | 0.2 to 5 ms |
| 2,000 files of 4 KiB (`open`, `write`, `close`) | 44 to 48 µs a file |

<!-- src: probe ~/Scratch/docs-conc-disk.noindex/disk-a/probes/wpath.c, two runs, M3 Ultra, load 5 to 9 (write loop 0.243 s, 0.178 s; close 5.1 ms and 0.2 ms; 48 and 44 µs a file) -->

A gigabyte written from memory on a quieter machine goes at about 6.9 GB/s into the page cache, whether as 8 MiB
`pwrite`s or as a single call: the choice between them changes nothing, because the limit is the copy into the cache.
<!-- src: Disk/RESULTS.md "2026-11-20: the package" / "macOS APIs for large files" ("All bound by the same rate (about 6.9 GB/s at p50, into the page cache)"; one `pwrite` 118 / 156 ms; the section names no machine, the file's header an M3 Ultra) -->

One consequence is that writes to **one file** do not go faster with more threads: the kernel serializes them on the
file. A 1 GiB file written with 1 MiB `pwrite`s took 234 ms from one thread and 323 to 331 ms from four to eight threads
on the same file (M1 Max). Parallelism helps across files, not within one (Part II returns to this).
<!-- src: LESSONS.md "Decoding multi-unit streams in parallel (2026-11-27)" ("One file's writes go one at a time, in order" (APFS, M1 Max, 1 GiB in 1 MiB `pwrite`s: one thread 234 ms; 4-8 threads on the same file 323-331 ms; probe ~/Scratch/step6-parallel.noindex/probe-pwrite) -->

#### 1.4 Write-back: when the data really moves

A dirty page has to reach the drive eventually. The kernel does that later, in the background, in **write-back**: a
pageout path collects dirty pages and issues their writes to the file system, which allocates blocks for them (in APFS,
new blocks: 2.3) and hands them to the storage driver. Several things trigger it: the amount of dirty data grows past a
threshold, the pages age, memory is needed for something else, the file system's own transaction timer fires, or the
program asks (`fsync`, below). The program that wrote the data usually sees none of it: its `write`s returned long ago.

The picture below shows the layers a write passes, and the three moments that can be called "done". <!-- web -->Step through it.<!-- /web -->

<!-- viz: disk-a-write-path -->
Layers and moments (a text version of the figure; each row is a layer, each column a step):

| Step | Your program | Kernel (VFS, APFS, page cache) | The drive's own cache | Flash |
|---|---|---|---|---|
| 1. `write(fd, buf, n)` | traps in, `buf` is copied | pages found or made in the cache, marked dirty | | |
| 2. `write` returns | continues; believes the bytes are written | dirty pages wait in memory | | |
| 3. `close(fd)` | returns at once (about 0.2 to 5 ms for 512 MiB) | nothing forced to the drive | | |
| 4. write-back | | blocks allocated, pages handed to the driver | receives the writes, acknowledges them | |
| 5. `fsync(fd)` | waits (2 to 5 ms after 512 MiB, when write-back had already moved most pages) | pages the file still has dirty are written, then the call returns | may hold them in its volatile cache | |
| 6. `fcntl(fd, F_FULLFSYNC)` | waits (25 to 42 ms) | as `fsync`, then asks the drive to flush | flushes everything it holds | data is on persistent media |

A tool "finishes" at step 3 or 2: its data is safe from the program exiting or crashing (it is in the kernel), but not
from a power loss before step 4 or 6.
<!-- /viz -->
<!-- src: probe probes/wpath.c, M3 Ultra (fsync after 512 MiB 0.7 to 0.8 ms right after the write loop, 2 and 5 ms when the file was truncated and rewritten; F_FULLFSYNC 7.5 to 7.9 ms after, 25 and 42 ms after a rewrite); man 2 fsync and fcntl(2) (F_FULLFSYNC); /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include/sys/fcntl.h (F_FULLFSYNC 51 "fsync + ask the drive to flush to the media", F_BARRIERFSYNC 85 "fsync + issue barrier to drive") -->

Three guarantees, then, and they are different:

- **`write` returned**: the bytes are in the kernel. They survive the program crashing or being killed. They do not
  survive a power loss or kernel panic.
- **`fsync` returned**: the kernel has handed the file's dirty data and attributes to the drive. On macOS this does
  **not** mean the drive has written them to flash: `fsync(2)` says the drive "may not physically write the data to the
  platters for quite some time and it may be written in an out-of-order sequence".
- **`F_FULLFSYNC` returned**: the drive has been told to flush its volatile cache to persistent media, and has. This
  is the one that survives a power cut. It costs real drive time: 25 to 42 ms for the 512 MiB file above, and for small
  files about 4.7 ms each (200 files, each `write` then `F_FULLFSYNC`), against 56 to 61 µs each with plain `fsync` and 44
  to 48 µs with neither.

<!-- src: man 2 fsync (quoted: "the drive itself may not physically write the data to the platters for quite some time and it may be written in an out-of-order sequence"); probe probes/wpath.c, M3 Ultra (2,000 x 4 KiB: no sync 44 and 48 µs a file; fsync each 56 and 61 µs; 200 with F_FULLFSYNC each 4,650 and 4,745 µs) -->

There is a middle option, `F_BARRIERFSYNC`: it issues a barrier, so that writes made before it reach the drive's
persistent media before writes made after it, without waiting for the flush. It orders durability without paying for it
immediately; a database that needs ordering and not instant durability can use it. An extractor needs neither:
if the machine loses power halfway through unpacking an archive, you unpack it again, and a complete tree appears only
by being **renamed** into place (3.4), which is atomic with respect to what a reader can see, not durable. So Disk never
calls `fsync`: `F_BARRIERFSYNC` orders writes for durability and buys no speed.
<!-- src: Disk/RESULTS.md "2026-11-20: the package" / "macOS APIs for large files" ("`F_SETSIZE` needs root and doesn't zero; `F_PUNCHHOLE`/`F_BARRIERFSYNC` don't apply (no holes; extraction needs no `fsync`: `F_BARRIERFSYNC` is a barrier for durability ordering, not speed)"); fcntl.h (F_BARRIERFSYNC 85) -->

One measurement is worth knowing: in the probe, the `fsync` of a 512 MiB file that had just been written returned in 2
to 5 ms, far less than the drive could absorb 512 MiB in. The likely explanation, consistent with how the kernel's
cluster layer pushes pages as they fill, is that write-back began while the write loop was still running, so little was
left to flush. We have not traced the pageout path to confirm it, but it follows that the cost of `fsync` depends on
what is still dirty, not only on how much was written.

#### 1.5 Why a tool "finishes" with most of its data still in memory

Put 1.3 and 1.4 together. An extractor that writes 10 GB across 100,000 files returns from its last `close` once the
kernel has the bytes, and the machine may still be writing for seconds afterwards. Three things follow.

1. **The program's wall time is the cost of getting bytes into the cache and metadata into the file system**, not of
   the SSD. That is what Disk optimizes: calls per file (1.1), the file system's creation limit (section 3), and the
   copy into the cache.
2. **Timing "write then read it back" measures the page cache.** A cached read of a gigabyte file Disk wrote runs at
   memory speed; a cold read does not. Benchmarks that read files they just wrote, or that re-read the same extraction
   tree, say nothing about a first read from the drive.
3. **Memory pressure is a write path too.** Dirty pages hold memory until they are written; the kernel may stall a
   writer ("throttle") when too much is dirty, and a nearly full volume makes the stall worse (section 6).

An APFS **clone** is the exception to the "a read after write hits the cache" rule that surprises people: the clone shares
the original's blocks on the drive, but not its cache pages. Reading a cached gigabyte through a fresh clone took 1.5 s,
against 46 ms through the original, because the clone's pages are its own and are read from the drive again.
<!-- src: LESSONS.md "The survey's bugs (2026-11-23)" ("A truncated mapping faults on FAT and exFAT" (an APFS clone is no cheap private copy to read: its page cache is its own, a cached gigabyte through a fresh clone, 1.5 s against 46 ms); machine per that section's records -->

When the answer to "how long did that take?" matters, say which of the three moments you mean. Disk's benchmarks measure
step 2 to 3 of the figure (the calls returning), plus the kernel's work done on the program's behalf in those calls,
which is what `time -l` and a System Trace see (section 7).

#### 1.6 Reading, in short

Reads mirror writes. `read` copies from cache pages; a miss makes the kernel ask APFS where the bytes are (an extent,
2.6) and read them from the drive, usually a bigger range than asked for (**read-ahead**: the kernel notices sequential
access and fetches in advance). `mmap` maps cache pages directly into the program's address space, so reading a mapped
file is a memory load that faults when the page is not resident, with no `read` syscall at all; Disk reads archives
through a mapping (`MappedFile`) and asks for cold files' pages ahead of itself (`F_RDADVISE`: `MappedFile.willNeed`). The one
sharp edge of mapping is that a file shrinking under a mapping makes the access fault (`SIGBUS`): exFAT and FAT do it,
APFS and HFS+ return the original bytes, which is why Disk's `MappedFile` maps a private copy of a file on other volumes
(Part II, 4.1).
<!-- src: Disk/RESULTS.md "2026-12-22: cold archives"; LESSONS.md "A truncated mapping faults on FAT and exFAT, not on APFS or HFS+" (SIGBUS on 675 of 676 pages of an exFAT image; original bytes on APFS, cold pages too) -->

### 2. Inside APFS

APFS arrived in 2017. It replaced HFS+, the file system of the Mac since 1998, and is what every Mac, iPhone, iPad, Apple
TV, and Apple Watch boots from. Its design goals, from Apple's introduction at WWDC 2016, are the ones this section
explains: copy-on-write metadata (no journal), space sharing between volumes, snapshots and clones, and a
file-system structure whose operations scale to millions of files on flash. The authoritative reference is Apple's
*Apple File System Reference* (the on-disk format); what follows is that format at the level a program needs, with the
numbers we measured.
<!-- src: Apple, "Apple File System Reference" (https://developer.apple.com/support/downloads/Apple-File-System-Reference.pdf), the structure names below (nx_superblock_phys_t, omap_phys_t, j_inode_val_t, j_drec_hashed_key_t, j_file_extent_val_t, j_xattr_val_t, and the object types); WWDC 2016 session 701 "Introducing Apple File System" -->

#### 2.1 Containers and volumes

An APFS **container** is a region of a drive (a partition) that holds one or more **volumes**. The container owns the
blocks; the volumes do not have a fixed size. Each volume takes space from the container's pool as files are created
and gives it back when they are deleted, so two volumes in a container share free space and neither needs resizing. On
the M3 Ultra the container holds the System volume (13.8 GB), Preboot, Recovery, VM, and the large Data volume, together
using 1.6 TB of the 2.0 TB container, with 371.8 GB not allocated to any volume.
<!-- src: diskutil apfs list on this M3 Ultra, 2026-12-12 (Capacity Ceiling 1995218165760 B; Capacity In Use By Volumes 1623444271104 B (81.4% used); Capacity Not Allocated 371773894656 B (371.8 GB); System volume disk3s1 Capacity Consumed 13761527808 B) -->

The container is organized in blocks, 4096 bytes by default (`diskutil info` reports "Allocation Block Size: 4096
Bytes"). Everything on the container is a block, and every on-disk structure is an **object**: a block (or several)
beginning with a small header that names its type and carries a checksum, an object id, and the id of the
**transaction** that wrote it. The container has a **superblock** at a fixed place, and a **checkpoint** area: the
container's recent committed states, from which the newest consistent one is found at mount. There is no separate
journal; the checkpoint is the commit mechanism (2.3).
<!-- src: Apple File System Reference ("Container", "Objects", "Checkpoint"; obj_phys_t has o_cksum, o_oid, o_xid, o_type, o_subtype); diskutil info / (Allocation Block Size: 4096 Bytes) -->

A volume holds, in outline: a **volume superblock**, an **object map**, a **file-system tree** (all the file metadata),
and, behind both, reference trees that track shared blocks (clones and snapshots). The next three subsections take them in
turn.

#### 2.2 B-trees, and the object map

A **B-tree** is a sorted tree whose nodes are blocks, each holding many keys, so that finding one key among millions
takes a handful of block reads (a node of a few hundred entries means a tree of a million records is only three or four
levels deep). Interior nodes hold keys and the addresses of the children covering them; leaves hold the records. Insert
and lookup both walk one path from the root to a leaf, and a leaf that fills up splits in two, adding an entry to its
parent. APFS builds everything out of these trees: the object map, the file-system tree, the extent reference tree, the
snapshot tree, the space manager's own bookkeeping.
<!-- src: general background (B-trees: Bayer and McCreight 1972; Cormen et al., "Introduction to Algorithms" ch. 18); Apple File System Reference ("B-Trees", btree_node_phys_t, btree_info_t) -->

The **object map** (**omap**) is the layer of indirection that makes APFS's copy-on-write cheap. Objects that live in a
tree refer to each other by **virtual object id**, not by block address. The object map is a B-tree from `(object id,
transaction id)` to a physical block address. To follow a child pointer, APFS looks up the child's object id in the map
(taking the newest version at or before the transaction it is reading) and reads the block the map gives. The point of
the detour is in the next subsection: when a node is rewritten to a new block, only its object-map entry changes, and
its parent, which names the node by virtual id, does not need to be rewritten.
<!-- src: Apple File System Reference ("Object Maps": omap_key_t is (ok_oid, ok_xid), omap_val_t holds ov_paddr; "virtual objects ... resolved through an object map") -->

#### 2.3 Copy-on-write, and why there is no journal

A traditional file system (HFS+, ext3, NTFS) updates structures **in place**: to add a name to a directory it
overwrites the directory's block. A crash in the middle leaves a half-written block, so these systems first write the
intended change to a **journal** and replay it after a crash. Every change is written twice.

APFS never overwrites a live metadata block. To change a node it writes a **new copy** with the change into a free
block, then updates the pointer to it, and leaves the old copy where it was until nothing refers to it. This is
**copy-on-write** (**COW**). A change becomes visible, all of it at once, when the container's checkpoint is updated
to name the new blocks; before that instant the old, consistent tree is the one in force, and after a crash the
mount finds the newest checkpoint whose blocks all verify. Nothing is replayed, and nothing is half-applied.
(`mount` still prints "journaled" for APFS volumes: it is the generic flag for "has crash-safety", not a journal.)
<!-- src: Apple File System Reference ("Container Checkpoint Area"; nx_superblock_phys_t; "transactions"); mount | grep " / " on this Mac ("apfs, sealed, local, read-only, journaled"); WWDC 2016 session 701 (crash protection by copy-on-write metadata) -->

The figure shows one insert, such as the new directory entry a `create` makes, in a three-level tree with an object map.
<!-- web -->Step through it.<!-- /web --> Copy-on-write rewrites the leaf, then the object map's entries that point at it, and finally the
checkpoint that names the object map's new root; the leaf's parent and the rest of the file-system tree do not move,
because they name the leaf by its virtual id.

<!-- viz: disk-a-btree-cow -->
One insert, step by step (a simplified view, from the format's description; the number of blocks a real transaction
writes depends on the tree's depth, on how many changes were batched into it, and on node splits):

| Step | What happens | Blocks written |
|---|---|---|
| 0 | The file-system tree: root R, interior I, leaves L1 and L2 (new name belongs in L2); object map M maps each virtual id to a block | 0 |
| 1 | Read the path root to L2 through the object map; find the slot | 0 |
| 2 | Write a copy of L2 with the new record to a free block (L2') | 1 |
| 3 | Add `(L2's id, this transaction) -> L2'` to the object map: its leaf is copied too, then its parents up to its root (M') | 1 or more |
| 4 | Write the new checkpoint (container superblock) that names M' and the new transaction: this is the commit | 1 |
| 5 | The old copies L2 and M's old blocks become free once nothing (no snapshot) needs them | 0 |

Many changes can share one transaction, and the file system batches them, so the cost per file is a fraction of the
steps above.
<!-- /viz -->
<!-- src: Apple File System Reference ("Object Maps", "B-Trees", "Container Checkpoint Area"); simplified model, not measured: the number of blocks per transaction is not measured in this repository -->

Three consequences matter to everything that follows.

- **Writes are never in place, so a "write to the same place" still allocates.** Overwriting a file's data block also
  allocates a new block, unless the data has no other owner and APFS can reuse it; the allocation (the space manager's
  B-tree) is part of every create and every append.
- **Snapshots and clones are almost free to make** (2.7, 2.8): they are an extra reference to blocks that are never
  modified anyway.
- **Space is released late**: old blocks are free only after the checkpoint that stopped using them commits, and not
  at all while a snapshot still uses them (6.3). Deleting a big tree does not give the space back instantly.

#### 2.4 What the file-system tree holds: records, keyed by file id

Every file, directory, and link has an **inode number** (also called its **file id**: `ls -i`, `stat -f %i`). The
**file-system tree** (**fs-tree**) is one B-tree for the whole volume, sorted by a key made of the file id and a record
type, so that every record about one file sits together. A file's records, in key order:

| Record | Key | What it holds |
|---|---|---|
| **Inode** | (file id, inode) | Parent id, the four **timestamps**, mode, owner, group, BSD flags, link count (or children count for a directory), size, the compression flag |
| **Extended attribute** | (file id, xattr, name) | One record per attribute: the value inline (up to about 3.8 KB), or the id of a separate data stream |
| **Data stream** | (file id, stream) | Logical size, allocated size, bytes written |
| **File extent** | (file id, extent, logical offset) | A run of the file's bytes: logical offset, length, the physical block where it starts |
| **Directory entry** | (parent id, drec, hashed name) | In the *parent's* records, one per name: the child's file id, and its type |

<!-- viz: disk-a-fstree -->
A file `a.txt` (file id 42) in the directory `src` (file id 20), with a 5 KB body and one extended attribute, as a leaf
of the fs-tree (a text version of the figure; sorted by file id, then record type):

```text
(20, drec "a.txt" hash 0x1a2b3) -> file id 42, regular file   <- the name lives in the PARENT's records
(42, inode)       parent 20, mode 0644, uid 501, times (create, modify, change, access), size 5120, nlink 1
(42, xattr "com.apple.quarantine") -> "0083;674a...;Safari;..."
(42, extent @0)   logical 0, length 8192 bytes, physical block 1,234,567
```

Looking up `src/a.txt` reads the inode of `src` (id 20), then the directory entry for `a.txt` among id 20's records,
then everything about id 42 is in one place.
<!-- /viz -->
<!-- src: Apple File System Reference (j_inode_key_t, j_drec_hashed_key_t, j_xattr_key_t, j_file_extent_key_t, j_dstream_id_val_t, record types APFS_TYPE_INODE, _DIR_REC, _XATTR, _FILE_EXTENT, _DSTREAM_ID; embedded xattrs: J_XATTR_MAX_EMBEDDED_SIZE 3804); the example's ids, hash, and blocks are made up -->

Several things in that table explain behavior seen later:

- **A name is not part of the file.** The **directory entry** (also **dirent**, or *drec*) lives in the parent's
  records and says "this name in this directory is file id 42". The inode knows only its parent id. Two names for one
  file (a **hard link**) are two directory entries with the same file id and a link count of 2 in the inode. Creating a
  hard link is one record insert; deleting a name removes one entry and decrements the count, and the inode and data go
  when the count reaches zero and nothing holds the file open. APFS spends about 280 µs of kernel CPU on every `linkat`,
  more than on a create: Xcode's 26,000 later names cost 2.6 s on 6 threads.
- **Extended attributes are records, not file contents.** A resource fork or a quarantine attribute lives in the fs-tree
  next to the inode: setting one is a metadata insert (a file-system call and a tree update), not a write to the file.
  That is why each extra attribute costs a syscall (section 4) and why the same file can have a hundred bytes of data and
  four attributes.
- **The data is not in the fs-tree.** Records name extents; the bytes live in blocks elsewhere on the container, found
  through those extents (2.5). APFS does not store a file's data inline in its inode, even for a one-byte file: a small
  file costs an inode, a directory entry, one extent record, and one block.
<!-- src: LESSONS.md "Xcode's `.xip`, bzip2, RSA, and Compression's LZVN (2026-11-19)": "APFS spends ~280 µs of kernel CPU on every `linkat` (first or later link, plain or compressed file, measured alone): Xcode's 26,000 later names cost 2.6 s on 6 threads"; Apple File System Reference (APFS stores no file data in the inode; small-file data in an extent: "j_file_extent_val_t") -->

#### 2.5 Names: hashed, and insensitive to normalization

Directory entries are keyed by the parent's id and a **hash of the name**, ahead of the name's bytes. Looking up one
name in a directory of a million is a B-tree search that compares the parent's id and then a 32-bit field packing a
10-bit length and a 22-bit hash, and reads the name itself only when those match. The reference specifies the hash: the
name is converted to Unicode **normalization form D** (NFD, fully decomposed), then to UTF-32; if the volume is
case-insensitive, the characters are case-folded as well; then a CRC-32C is taken, complemented, and its low 22 bits
kept. Entries with the same hash (rare) are told apart by comparing the full name.
<!-- src: Apple File System Reference ("Directory Entries", j_drec_hashed_key_t: name_len_and_hash with J_DREC_LEN_MASK and J_DREC_HASH_MASK; "the hash is computed from the name normalized to NFD, UTF-32, case-folded when case insensitive, CRC-32C, low 22 bits"); the exact hash steps are from the reference, not re-derived here -->

Hashing the normalized form gives APFS its naming behavior, which a program that makes files must know:

- **Normalization-insensitive, and normalization-preserving.** `é` can be one code point (U+00E9, **NFC**, composed)
  or two (`e` and U+0301, **NFD**, decomposed). To a human they are one character. On APFS they are one *name*: create
  `nf_é` in NFC, and opening it in NFD works, and so does creating the NFD spelling with `O_EXCL` (it fails with
  `EEXIST`). But the file keeps the spelling it was created with: `readdir` returned the 5 bytes `6e 66 5f c3 a9`, the NFC
  form, though both spellings were used.
- **Case-insensitive by default, and case-preserving.** The default format of a Mac's volume ignores case: opening
  `NF_É` found the same file (`_PC_CASE_SENSITIVE` is 0). A volume can be formatted case-sensitive, and the volume decides:
  Disk asks `fpathconf`.
- **Folding is more than `lowercased()`.** APFS folds *full* case (the Greek final sigma with the ordinary sigma, `ß` with `ss`) and composes; HFS+ keeps the
  Kelvin sign and K apart and ignores some invisible characters; exFAT folds case but no diacritics; FAT folds no
  non-ASCII case. No folding function matches every volume, so Disk finds name collisions by letting the volume decide
  (two `O_EXCL` creates in a probe directory), and treats NFC and NFD as one name everywhere, as all five volume types
  it tested do.

<!-- src: probe ~/Scratch/docs-conc-disk.noindex/disk-a/probes/names.c (macOS 27.2.1, APFS Data volume: NFD access found; upper-case access found; NFD O_EXCL create EEXIST; readdir 5 bytes 6e 66 5f c3 a9; _PC_CASE_SENSITIVE=0); LESSONS.md "Names an archive repeats, full and read-only volumes (2026-11-28)" ("No folding function matches every volume" (APFS folds full case (σ/ς, ß/ss) and composes; HFS+ keeps Kelvin and K apart; exFAT folds case but no diacritics; FAT folds no non-ASCII case; NFC/NFD are one name on all five volume types) -->

A trap for Swift programmers: Foundation's file APIs (`Data.write(to:)`, `FileManager.moveItem`) pass paths through
`fileSystemRepresentation`, which **decomposes** the name: a test that meant to create an NFC name created an NFD one.
Swift's `String ==` also treats NFC and NFD as equal, so comparing names that way hides the difference. Code whose names'
bytes matter makes files with `open` and `rename` (a Swift `String` passed as a C string keeps its bytes), and compares
paths by their `utf8`.
<!-- src: LESSONS.md "The archive-coverage set (2026-11-24)" ("Foundation's file APIs decompose names" (Data.write(to:), FileManager.moveItem, createFile(atPath:) pass paths through fileSystemRepresentation; compare paths by utf8: Swift's == treats NFC and NFD as equal) -->

#### 2.6 Extents, blocks, and sparse files

A file's data is a list of **extents**: each says "logical bytes `[offset, offset+length)` of the file are in physical
blocks starting at block `p`". A file written in one go on a quiet volume is one extent however large; one grown by
many small appends is as many extents as the allocator could not extend. Reading a file means looking up its extents
(the file's range of fs-tree records) and reading those blocks.

An offset range of the file that has **no extent** is a **hole**, and reads as zeros: the file is **sparse**. The
probe wrote 5 bytes at offset 512 MiB of a 1 GiB file whose size had been set with a seek. `stat` reported 1,073,741,824
bytes of size and 32 blocks of 512 bytes allocated (16 KiB, one page of the file's data), so `du` shows 16K, not a
gigabyte. APFS makes sparse files by simply leaving extents out; `F_PUNCHHOLE` deallocates a range of an existing file.
Programs that copy files must decide whether to preserve holes: `cp` on macOS does. An archive extractor writing a
file's bytes in pieces must write each piece at its offset (`pwrite`), and a piece that is all zeros could be skipped
(Disk's `F_PUNCHHOLE` note records that it has no holes to punch, since archives store the bytes).
<!-- src: probe: dd if=/dev/zero of=sparse bs=1 count=0 seek=1073741824; 5 bytes at offset 536870912; stat -f 'size=%z blocks512=%b' -> size 1073741824, blocks512 32; du -h -> 16K (commands in the session, reproduced in probes/f.noindex); /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include/sys/fcntl.h (F_PUNCHHOLE 99 "Deallocate a range of the file"); Disk/RESULTS.md "macOS APIs for large files" ("`F_PUNCHHOLE` ... don't apply (no holes)") -->

The distinction between **size** (`st_size`, the logical length, what `ls -l` shows) and **allocated blocks**
(`st_blocks`, in 512-byte units, what `du` shows) matters throughout: sparse files, clones, and compressed
files all have sizes that differ from the space they use. Comparing extraction results by `st_blocks` is fragile: the
block counts of freshly extracted compressed files vary run to run, so compare contents and sizes.
<!-- src: LESSONS.md "Threads to structured concurrency (2026-11-19)" ("`stat`'s block counts of freshly extracted `decmpfs` files vary run to run: compare contents and sizes" -->

#### 2.7 Clones: copy-on-write for data

Copy-on-write applies to data as well. `clonefile(src, dst)` (or `cp -c`) makes a new file whose extents **point at the
same blocks** as the source's, and returns without reading or writing the data. The blocks have two owners now, recorded
in a **reference count** (in the extent reference tree). Writing to either file allocates a new block for the written
range and changes only that file's extent: the other still sees the old block. The clone is complete the moment the call
returns, whatever the file's size.

<!-- viz: disk-a-clone -->
A 4-block file cloned, then one block of the clone overwritten (a text version; letters are physical blocks):

| State | Original `big`'s extents | Clone `big2`'s extents | Blocks in use |
|---|---|---|---|
| Before | A B C D | | 4 (A B C D) |
| After `clonefile` | A B C D (each now owned by two files) | A B C D | 4 (A B C D): nothing copied |
| After the clone overwrites block 2 | A B C D | A **E** C D | 5 (A B C D E): one block copied |
| After the original is deleted | | A E C D | 4 (B was freed) |
<!-- /viz -->
<!-- src: man 2 clonefile (quoted: "Subsequent writes to either the original or cloned file are private to the file being modified (copy-on-write)... it is possible for a subsequent overwrite of an existing data block to return ENOSPC"); Apple File System Reference ("Physical Extents" and the extent reference tree: phys_ext_val_t has a reference count); the figure is a model -->

In the probe, `cp -c` of a 100 MB random file returned at once; the two files had different inode numbers and the clone
then grew independently (`echo more >> big2` made it 100,000,005 bytes, the original unchanged). Cloning a file costs one
inode and its extent records, wherever its size, but it is not free to *create at scale*: an extractor that clones the
identical files of an archive (Xcode has 67,065 duplicates among 126,205 files) managed only 23,000 clones a second on 4
threads against 44,000 files created, so cloning would save the duplicates' compression but not time. A clone keeps
`decmpfs` and `UF_COMPRESSED` (the compression is data and attributes cloned together). Disk does not clone: the
measured difference was +26% (190 ms against 151 ms for 2,000 files of 32 KB).
<!-- src: probe commands: head -c 100000000 /dev/urandom > big; cp -c big big2; stat -f '%i' (inodes 541801660, 541801663); echo more >> big2 -> ls -l 100000005 vs 100000000 (probes/f.noindex session); NativeAEA/RESULTS.md "What didn't work" ("`clonefile` for duplicate files: Xcode has 67,065 duplicates (59,140 distinct contents in 126,205 files...) ran at 23,000 clones a second on 4 threads against 44,000 files created"); Disk/RESULTS.md "macOS APIs for large files" ("**Identical files:** `clonefileat` from the first, 2,000 x 32 KB: 190 ms against 151 ms written (+26%)") -->

Cloning crosses volumes only within one container, and only on APFS: `clonefile` across volumes of different
containers, or onto exFAT, fails (`EXDEV`, `ENOTSUP`), and a tool that wants a clone falls back to copying
(`copyfile(3)` with `COPYFILE_CLONE`).

#### 2.8 Snapshots, in passing

A **snapshot** is a read-only, frozen view of a volume's file-system tree at a moment, made by keeping a reference
to that moment's tree instead of copying it. Because later changes copy blocks rather than overwrite them (2.3), the old
tree stays whole. Snapshots cost nearly nothing to make and then **hold space**: the blocks a snapshot refers to cannot be
freed even when the files that used them are deleted. Time Machine's local snapshots and macOS updates use them
(`tmutil listlocalsnapshots` lists the first), and they are why deleting a large tree may not raise the free-space
figure (section 6). Nothing in extraction creates or depends on snapshots.
<!-- src: Apple File System Reference ("Snapshots"); tmutil listlocalsnapshots /System/Volumes/Data (ran on this Mac; the list printed no snapshot names beyond its header in the probe: the claim about local snapshots is general background) -->

### 3. Making many files

#### 3.1 What one create costs

Creating a file with `open(path, O_CREAT | O_EXCL | O_WRONLY, mode)` asks the file system for several things at once.
The VFS resolves the parent directory (name cache, 1.2) and takes a lock on it, because two creators must not insert
the same name. APFS then allocates a new file id, builds an inode record, inserts a directory entry in the parent's
records (a B-tree insert at the position the name's hash gives, 2.5), and updates the parent's inode: its child
count, its modification time, its change time. Those changes join the current transaction, and the transaction's
blocks are written later, in the copy-on-write fashion of 2.3. Only after all of that does the call return a descriptor.

The write that follows adds an extent record and allocates blocks; `close` is cheap by comparison. In the probe's
System Trace of 1,500 small-file creations from one thread, `open` averaged 33 µs, the 100-byte `write` 7 µs, and
`close` 6.5 µs (under the tracer, so each is inflated; the ratio is the point): the create is the call that costs.
<!-- src: probe ~/Scratch/docs-conc-disk.noindex/disk-a/probes/creates.c under `Tools/syscalls --summary` (1 thread, 1,500 files: open 1,507 calls, 49,525 µs total, 32.9 µs avg; write 1,500 calls, 7.2 µs avg; sys_close 1,514 calls, 6.5 µs avg); the transaction and parent-update steps are from Apple File System Reference ("Inodes": nchildren, mod_time, change_time) and are not traced here -->

Measurements of whole extractions say the same at scale. Across all writers of an Xcode extraction (167,000
entries, 30,000 directories), the file-system calls took 33 s of thread time (summed across threads): `open` 11 to 20 s,
the `com.apple.decmpfs` attribute 10 to 18 s, the resource forks 6 to 10 s, and `fchflags` 4 to 6 s, against 11 s of
actually compressing the data. The kernel, not the codec, is where the time goes.
<!-- src: NativeAEA/RESULTS.md "The file system is the limit" ("Writers spent 33 s in file system calls in total (`open` 11-20 s, the `decmpfs` attribute 10-18 s, resource forks 6-10 s, `fchflags` 4-6 s; sums across threads, from the extractor's own timers), against 11 s compressing") -->

#### 3.2 How creation scales with threads, and why it peaks around 4 to 8

If one thread creates 20,000 files a second, eight threads should create more. They do, up to a point. The probe
creates 40,000 files of 100 bytes with 1 to 16 threads, each thread in a directory of its own, and counts files per
second; a second series puts every thread in one shared directory.

<!-- viz: disk-a-create-scaling -->
Files created per second (a text version of the figure; larger is better). The probe on the M3 Ultra, 40,000 files of
100 bytes (each `open(O_CREAT|O_EXCL)`, `write`, `close`):

| Threads | One directory per thread | One shared directory |
|---|---|---|
| 1 | 19,802 | 20,799 |
| 2 | 36,535 | not run |
| 4 | **51,042** | **54,232** |
| 8 | 38,013 | not run |
| 16 | 15,803 | 31,381 |

NativeAEA's microbenchmark (60,000 files, M3 Ultra): 1 thread 14,282, 4 threads 45,998 (peak), 8 threads 36,690, 16 threads
32,571, in one directory. And Disk's 20,000 small files with 24 writers, wall time by number of writers allowed in
the file system at once: 1,491 ms (1), 848 (2), 526 (4), **499 (6)**, 522 (8), 618 (12), 612 (16).
<!-- /viz -->
<!-- src: probe probes/creates.c, M3 Ultra, load about 5 (40,000 files, one directory per thread: 1 thread 19,802/s, 2 36,535, 4 51,042, 8 38,013, 16 15,803; shared directory: 1 20,799, 4 54,232, 16 31,381); NativeAEA/RESULTS.md "The file system is the limit" (60,000 files: one directory 14,282 / 45,998 / 36,690 / 32,571 at 1/4/8/16; one directory per thread 20,381 / 49,818 / 36,466 / 15,407; with the decmpfs attribute and flag 15,068 / 44,451 / 39,000 / 32,527); Disk/RESULTS.md "2026-11-20: the package" / "Writers and the file-system width" (20,000 files of 1-8 KB, 24 writers: width 1 1,491 ms ... 6 499 ms ... 16 612 ms; CPU 1.55 s to 5.47 s) -->

The shape is the same in each measurement: it rises to about four threads, dips, and falls. The rows in Disk's table
show what "falls" costs: **CPU time** rises with every added thread, from 1.55 s at one writer to 5.47 s at sixteen,
while wall time stops improving at six and gets worse. Past the peak the threads are not doing more creates, they are
waiting for each other: in the kernel, on locks inside APFS, spinning (CPU time) or sleeping.
Apple's own `aa extract` of Xcode, with 32 threads in the kernel, took 47 s and 347 s of system time, against 9.0 s for
an extraction that kept at most 6 threads in file-system calls (and compressed with 24).
<!-- src: Disk/RESULTS.md "Writers and the file-system width" (CPU (s) 1.55, 1.76, 2.07, 2.83, 3.57, 4.62, 5.47 at widths 1, 2, 4, 6, 8, 12, 16); LESSONS.md "Apple Encrypted Archives and the LZMA decoder (2026-11-18)" ("extracting Xcode went 11.4 -> 9.0 s with 24 writers and at most 6 in the kernel (Apple's `aa extract`, 32 threads in the kernel: 47 s, 347 s of system time)") -->

Two facts tell where the contention is, and where it is not:

- **It is not the directory.** One directory per thread peaked at the same four threads (and at 16 did worse, 15,803
  against 31,381 in a shared directory in the probe, so a directory per thread is no escape; the noise at 16 is
  large). A per-directory lock would have vanished with a directory per thread, so the shared resource is
  volume-wide: the allocator, the transaction, the trees.
- **It is not the core count.** The M3 Ultra has 24 performance cores and still peaks near 4 threads in this probe, and
  ZIP extraction on the M1 Max is best at 4 to 8. Disk's limit is half of the performance cores and at most a
  cluster's, from 2 to 5 (Part II, 5.3).
<!-- src: Disk/Sources/Disk/Progress.swift (`DiskDefaults.fileSystemWidth`: `max(2, min(5, clusterCores ?? 5, performanceCores / 2))`); Disk/RESULTS.md "| Extraction | Before | Lanes, width 6 | Lanes, width 5 (the default now) |" -->


We have not identified the lock or locks involved; the evidence is the shape of the curves and the CPU time that grows
with the thread count. What is certain is the consequence: **a program writing many files must keep the number of
threads inside file-system calls small, and do its CPU work (decompressing, hashing, compressing) outside that limit.**
Disk does this with **lanes**: a limiter around only the calls that touch the file system, wide enough to peak and no
wider, while up to 24 writers decode and compress outside it. Extracting Xcode takes 11.4 s with 12 writers doing
everything, and 9.0 s with 24 writers and at most 6 in the kernel. [Part II](#part-ii-how-disk-writes-a-tree) describes
the lanes.
<!-- src: Disk/RESULTS.md "Writers and the file-system width" ("Chosen: writers = performance cores (24 here), width = performance cores / 4, from 2 to 6 (6 here) (`DiskDefaults`). Past the peak, CPU time grows faster than wall time falls: contention in APFS."; "Both agree with NativeAEA on Xcode ... and NativeZip (4-8 best, 12+ slower)"); LESSONS.md "Compression and crypto" ("APFS creation contends beyond about 8 writers (12 or more got slower, 24 took 3x as long)"); NativeAEA/RESULTS.md (11.36 s with 12 writers doing everything; 9.0 to 9.4 with compression outside a file system semaphore) -->

Parallelism is not wasted on the kernel side of a program: it is wasted past a point. Scaling the threads in
file-system calls with the cores is the usual way to make extraction slower on a large machine, because the point where
creation stops scaling barely moves between a 10-core laptop and a 32-core desktop.

#### 3.3 What changes the cost of a create

A few measured details show what else matters, and what doesn't:

- **Path depth** costs about 20%: 12-component paths created 35,464 files a second at 4 threads against 42,921 for
  shallow ones, because each component is a lookup (the name cache makes the lookups cheap but not free).
  Creating relative to an open parent is no faster in a whole extraction (1.2), so deep trees cost what they cost.
- **Each extra call per file costs about what it costs everywhere else**: the quarantine attribute (one `fsetxattr`)
  costs 13 to 17% of an extraction's time, and separate `fchmod`, `fchflags`, and `fsetattrlist` calls cost 8% more time
  and 14% more instructions than one `fsetattrlist` over 2,000 files on one thread.
- **Hard links are expensive** (about 280 µs of kernel CPU each, 2.4): the largest serial phase of extracting Xcode.
- **`O_RESOLVE_BENEATH`**, the flag that makes the kernel refuse a path that escapes a directory, costs nothing
  measurable (with and without it, an extraction runs the same 21 G instructions).

<!-- src: NativeAEA/RESULTS.md "The file system is the limit" ("Paths 12 components deep cost about 20% (35,464 files a second at 4 threads against 42,921)"); Disk/RESULTS.md "Options, interleaved (`ab-1`, `ab-2`: wall ms, round 1 / round 2, 20,000 small files)" (O_RESOLVE_BENEATH 508 / 486 ms vs 489 / 489 ms; 21 G instructions; quarantine "costs 13-17%"); Disk/RESULTS.md "Calls per entry" ("The raw-call probe (single thread, 2,000 files, mode + flags + times): `fchmod` + `fchflags` + `fsetattrlist` 173 ms (p0), 12,000 process syscalls, 2.48 G instructions; one `fsetattrlist` 159 ms (-8%), 8,005 syscalls, 2.14 G (-14%)") -->

#### 3.4 Rename, and its atomicity

`rename(old, new)` changes a name in one step. In APFS it is a change to the directory records: delete the entry under
the old parent and name, insert one under the new, and (when the parent changes) update the child's parent id and the
directories' times and child counts, all within one transaction. The data does not move, however large the file or
directory: renaming a 100 GB directory in the same volume costs the same as renaming an empty one.

**Atomicity** is the property that matters: a program that looks (`open`, `readdir`) at any moment sees the old name
or the new, never neither and never both, and a process that crashes mid-rename leaves one of them. The rename commits
through the transaction (2.3): a power loss leaves the file system as it was before the transaction or as it was after,
never half. Atomicity is about **visibility**, not **durability** (1.4): after a crash the rename may be undone, but
the volume is whole.

That makes the staging pattern possible, and Disk uses it: extract into a hidden directory beside the destination, named
`.NAME.partial-HOST.PID.START.RANDOM`, and when everything is written, `rename` it to its final name. A reader that opens
`NAME` sees either nothing (before) or the finished tree (after); a crash leaves only a staging directory, which a later
run recognizes by its name (this Mac, a process that has ended) and removes. The call is `renameatx_np` with
`RENAME_EXCL`, which fails with `EEXIST` rather than replacing an existing item, so publishing never overwrites
something you already have there (the Finder's `NAME 2` behavior: Disk tries `NAME 2`, `NAME 3`, and so on).
<!-- src: Disk/ARCHITECTURE.md "2. Paths and the destination" ("`Destination.staging(for:)` makes `.NAME.partial-HOST.PID.START.RANDOM` beside the final name ... `sweepAbandoned(in:)` takes only what an ended process of this Mac left; `publish(as:uniquing:)` renames it into place with `RENAME_EXCL` (`NAME 2`, `NAME 3` when taken, as the Finder names them"); Disk/Sources/Disk/Destination.swift ("Renames ... without replacing anything: `renameatx_np` with RENAME_EXCL"); Apple File System Reference (rename as a transaction) -->

Three limits: `rename` works only **within one volume** (`EXDEV` across volumes: a move across volumes is a copy then a
delete, and not atomic); a volume that lacks `RENAME_EXCL` (exFAT and FAT: `ENOTSUP`) needs a workaround (Disk makes a
placeholder exclusively and renames over it); and a rename of a directory to a **different parent** changes its `..`,
so the kernel needs write permission on the directory itself, not just its old and new parents. Disk lends a read-only
directory its owner's write bit for the move.
<!-- src: LESSONS.md "exFAT, FAT, and what a volume refuses (2026-11-27)" ("`renameatx_np(RENAME_EXCL)` is `ENOTSUP`, so publishing a staging directory failed whatever the archive held"); Disk/ARCHITECTURE.md "2." ("`publishUnwrapped(as:)`... a read-only directory is lent its owner's write bit for the rename, since its `..` changes"); rename(2) (EXDEV) -->

#### 3.5 Why removing a big tree is expensive

Deleting is creation in reverse and costs about as much. Each file is a separate `unlink`: delete its directory entry,
decrement its link count, and (when no one else holds it open, and the count is zero) free its inode, extents, and
extended attributes, return its blocks to the space manager, and update the parent. Each directory is a separate
`rmdir`, and only an empty one can go, so a tree is removed from the leaves up. In the probe, removing 40,000 small files
took 1.8 s on one thread (22,000 a second, the same rate at which one thread created them: 20,000 a second), and 1.8
to 2.3 s however many threads had made them, as the removal was one `rm -r`.
<!-- src: probe probes/creates.c (rm -r after each run, one process: 1.812, 1.814, 1.795 s for 40,000 files after 1, 2, 4 threads; 2.324 and 2.213 s after 8 and 16; shared directory 1.83, 1.945, 1.904 s); time -l run: 4 threads, 40,000 files, creates 0.845 s wall then removal 2.10 s, "4.39 sys", "0.04 user", 24,075,476,632 instructions retired -->

In the same probe, a `time -l` of four threads creating 40,000 files and `rm -r` removing them shows 0.04 s of user time
and 4.39 s of system time, and 24 billion instructions retired: all of it the kernel's. This is the case where a tool
"does nothing but wait for the file system".

Removal has special problems that creation does not:

- **Depth and descriptors.** A tree can be hundreds of directories deep (Disk's path limit allows 1,023 bytes, so about
  512 levels). A recursive remover keeps a descriptor and a stack frame per level; on a dispatch queue's 512 KB stacks,
  380 levels overflowed, and an app's 256-descriptor limit left a 250-level tree whole (`EMFILE`). Disk's `TreeRemoval`
  is iterative, with its levels on the heap and at most 32 directories open at a time; deeper levels close the
  shallowest open ones and reopen them (checking device and inode) on the way back up.
- **Flags that refuse removal.** A file with `uchg` (`UF_IMMUTABLE`) or an immutable directory cannot be unlinked; extracted
  trees carry such flags, so `TreeRemoval` clears them on the way (4.3).
- **Never follow a link.** Removal opens each directory `O_NOFOLLOW` relative to its parent, so a symbolic link
  planted in the tree cannot redirect the deletion outside it.
- **Space comes back late** (2.3, 6.3).

So Disk does not remove a failed or cancelled extraction in the foreground: `discard()` **renames** the staging tree
aside (`.NAME.discarded-…`, which is instant, 3.4) and removes it in the background, holding its descriptor. The user
sees the destination clean at once; the unlinks happen later, at low priority.
<!-- src: Disk/Sources/Disk/TreeRemoval.swift (doc comment: "Iterative, with its levels on the heap: a path can be 512 directories deep (EntryPath allows 1,023 bytes), and removals run on a dispatch queue's threads (512 KB stacks), where recursing per level overflowed the stack. At most `descriptorBudget` directories are open at once ... (an app's soft limit is 256 descriptors)"; defaultDescriptorBudget = 32); Disk/RESULTS.md "2026-11-28, review 3" table row 1 (380 levels overflowed (SIGBUS); a 250-level tree left whole (EMFILE)); Disk/ARCHITECTURE.md "2." ("`discard()` renames the tree aside to `.NAME.discarded-…` and removes it in the background, holding its descriptor") -->

### 4. Metadata

A file is its bytes and everything else about it. APFS keeps "everything else" in the file's records (2.4), and macOS
adds conventions on top. Each item below is something an extractor must reproduce faithfully or deliberately leave out,
and each has a call that sets it and a cost.

#### 4.1 Extended attributes and the resource fork

An **extended attribute** (**xattr**) is a named blob attached to a file: `com.apple.quarantine`,
`com.apple.metadata:kMDItemWhereFroms`, `com.apple.FinderInfo`, a developer's own. In APFS each is a record in the
file's fs-tree records (2.4): the value inline when small (up to about 3.8 KB) or in a data stream of its own when
larger. `xattr -l FILE` lists them, `ls -l@` shows names and sizes, `getxattr`, `setxattr`, `fgetxattr`, and
`fsetxattr` read and write them, and each is a system call and a tree update.
<!-- src: man xattr, listxattr(2); Apple File System Reference (j_xattr_val_t; XATTR_DATA_EMBEDDED and XATTR_DATA_STREAM flags; J_XATTR_MAX_EMBEDDED_SIZE 3804); probe in session: `xattr -w com.example.k v x; xattr -l x; ls -lO@ x` -> "com.example.k: v"; "-rw-r--r--@ ... x" with "com.example.k 1" -->

The **resource fork** is the other half of a classic Mac file (the data fork holds the bytes; the resource fork held
icons, menus, code). On APFS it is just an extended attribute, named `com.apple.ResourceFork`, which may be large
(stream-based) and is addressed with a **position** (`fsetxattr`'s position argument writes into the middle of it). Disk uses
that position to write a compressed file's resource fork in pieces (section 5). Three behaviors are not obvious:

- **`fsetxattr` checks the file's mode, not the descriptor's.** A file created with mode `0444` cannot have an attribute
  set even through a descriptor opened for writing (`EACCES`). Disk creates every file owner-writable (`mode | 0600`),
  and sets the final mode last.
- **A directory cannot have a resource fork** (`fsetxattr("com.apple.ResourceFork")` fails with `EPERM`).
- **Setting a resource fork on a compressed file decompresses it** (5.5): the kernel turns the file back into plain data
  and clears `UF_COMPRESSED`.
- **`com.apple.decmpfs` is invisible** to `getxattr` unless the call passes `XATTR_SHOWCOMPRESSION`; `xattr -l` does not
  list it.

<!-- src: LESSONS.md "Apple Encrypted Archives and the LZMA decoder (2026-11-18)" ("Setting an extended attribute checks the file's mode, not the descriptor's: `fsetxattr` on a file created 0444 fails with `EACCES` even with the descriptor open for writing. Create owner-writable, `fchmod` at the end."); LESSONS.md "Matching Archive Utility (2026-11-21, later)" ("A directory can't have a resource fork: `fsetxattr(\"com.apple.ResourceFork\")` on one fails with `EPERM`"); LESSONS.md "Disk as a whole, reviewed (2026-11-28, review 3)" ("`com.apple.decmpfs` is invisible to `fgetxattr` without `XATTR_SHOWCOMPRESSION`, and setting `com.apple.ResourceFork` on an APFS-compressed file decompresses it."); Disk/ARCHITECTURE.md "3. Metadata, in order" -->

Files restored from other systems carry attributes in other forms. A ZIP, `cpio`, or `tar` made on a Mac stores them as
**AppleDouble** files (`._NAME` beside `NAME`, or under `__MACOSX/`): a small container of the Finder info, the
resource fork, and the extended attributes, which an extractor merges into the real file. On a volume that cannot hold
extended attributes (exFAT and FAT; some network shares) the kernel does the reverse itself: it stores each item's attributes in a
`._NAME` file next to it, so every item has a sibling, and `readdir` shows both.
<!-- src: Disk/Sources/Disk/AppleDouble.swift; LESSONS.md "exFAT, FAT, and what a volume refuses (2026-11-27)" ("Every item on such a volume has a `._NAME` file (the kernel's `com.apple.provenance` alone makes one), listed by `readdir`; a rename of `NAME` takes it along"); Disk/Sources/Disk/VolumeShortfalls.swift ("extended attributes and the quarantine are kept (in AppleDouble `._` files)") -->

#### 4.2 ACLs

Beyond the owner, group, and other bits of the mode, a file can carry an **access control list** (**ACL**): an ordered list
of entries, each allowing or denying specific rights (read, write, delete, add a subdirectory) to a user or group.
`ls -le` prints them; `acl_get_fd` and `acl_set_fd` read and write them. They are stored with the file, and
extractors apply them with a call per file, so a file with an ACL is more expensive (an ACL-bearing file in Disk's counts
makes the ACL calls and an extra reopen). A **deny-delete** entry on a hidden item can stop its own removal, which is why
a remover that clears flags must also expect ACLs.
<!-- src: acl(3); Disk/Sources/Disk/Metadata.swift (`Sys.aclSet(descriptor, acl!)`, "acl_set_fd"); Disk/RESULTS.md "Allocations" ("Extended attributes: 5,095 for 2,000 files (... and `acl_*` for ACLs only)"); Disk/RESULTS.md (suspicions list: "a deny-delete ACL on a hidden item stopped its removal (probed: the owner can't ...)") -->

#### 4.3 BSD flags

The **flags** word of an inode (`st_flags`; `chflags`, `ls -lO`) holds bits that modify how the file behaves. Two groups:
**user flags** (`UF_`), which the owner may set, and **system flags** (`SF_`), which only root may. The ones that
matter here, from `<sys/stat.h>`:

| Flag | Value | Meaning |
|---|---|---|
| `UF_NODUMP` | 0x1 | Skip when dumping |
| `UF_IMMUTABLE` | 0x2 | The file cannot be modified, renamed, or removed (`uchg`) |
| `UF_APPEND` | 0x4 | Writes may only append |
| `UF_COMPRESSED` | 0x20 | The file is stored compressed (5) |
| `UF_TRACKED` | 0x40 | Tracked for document revisions |
| `UF_DATAVAULT` | 0x80 | An entitlement is required to read |
| `UF_HIDDEN` | 0x8000 | A hint that Finder should not show it |
| `SF_IMMUTABLE`, `SF_APPEND`, `SF_NOUNLINK`, `SF_RESTRICTED` | 0x20000, 0x40000, 0x100000, 0x80000 | Root-only: as the `UF_` ones, or (`SF_RESTRICTED`) writing requires an entitlement |

`/bin/ls` on macOS 27 has flags `0x80020`: `SF_RESTRICTED | UF_COMPRESSED`. `ls -lO` prints `restricted,compressed`.
<!-- src: /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include/sys/stat.h (UF_NODUMP 0x1, UF_IMMUTABLE 0x2, UF_APPEND 0x4, UF_OPAQUE 0x8, UF_COMPRESSED 0x20, UF_TRACKED 0x40, UF_DATAVAULT 0x80, UF_HIDDEN 0x8000, SF_IMMUTABLE 0x20000, SF_APPEND 0x40000, SF_RESTRICTED 0x80000, SF_NOUNLINK 0x100000); probe: `ls -lO /bin/ls` -> "restricted,compressed"; stat -f %Xf /bin/ls -> 80020 -->

Flags interact with everything else, which is why Disk sets them last and in one call. An immutable file cannot have its
times or attributes changed afterwards; `fchflags(UF_COMPRESSED)` sets the file's modification time to now. Disk's
`fsetattrlist` sets times, mode, and flags in one call and keeps the times given: with `ATTR_CMN_MODTIME |
ATTR_CMN_ACCESSMASK | ATTR_CMN_FLAGS` the mtime sticks even with `UF_COMPRESSED` or `UF_IMMUTABLE` set in the same call.
When flags are all there is to set, `fchflags` is cheaper (62,000 fewer kernel instructions).
<!-- src: Disk/ARCHITECTURE.md "3. Metadata, in order" (`fchflags(UF_COMPRESSED)` sets the modification time to now; one `fsetattrlist` with `ATTR_CMN_MODTIME | ATTR_CMN_ACCESSMASK | ATTR_CMN_FLAGS` keeps the times; "62,000 kernel instructions less than `fsetattrlist` with only `ATTR_CMN_FLAGS`"); NativeAEA/RESULTS.md flagsprobe table (fchflags 747,000 instructions vs fsetattrlist(FLAGS) 809,000) -->

#### 4.4 The four timestamps

A file has four times, each with nanosecond resolution on APFS:

| Time | `stat` field | Meaning | Who can set it |
|---|---|---|---|
| **Birth** (creation) | `st_birthtimespec` | When the inode was created | `fsetattrlist(ATTR_CMN_CRTIME)`, by the owner |
| **Modification** | `st_mtimespec` | When the contents last changed | `utimensat`, `fsetattrlist` |
| **Change** | `st_ctimespec` | When the *inode* (mode, owner, names, links, attributes) last changed | Nobody: the kernel sets it to now on every change |
| **Access** | `st_atimespec` | When the contents were last read | `utimensat`, `fsetattrlist`; the kernel updates it lazily |

The change time is the one that surprises. It cannot be set, so an extracted file's change time is always the moment it was extracted, and
`ctime` after `touch -t` is now. It also means any later change to a file (a mode, a quarantine attribute, a flag) moves
`ctime` but not `mtime`. The creation time is rarely preserved by archive formats, but Disk's `AttributeList` sets it
when the entry has one (`ATTR_CMN_CRTIME`). Because setting times moves `ctime`, and some calls set `mtime` as a side
effect (`fchflags(UF_COMPRESSED)`), the **order** of the calls decides what the file ends up with: Disk's order is create,
contents, quarantine, then one `fsetattrlist` for the rest.
<!-- src: Disk/Sources/Disk/Metadata.swift (AttributeList.init(times:owner:mode:flags:): ATTR_CMN_CRTIME, ATTR_CMN_MODTIME, ATTR_CMN_ACCTIME, ATTR_CMN_OWNERID, ATTR_CMN_GRPID, ATTR_CMN_ACCESSMASK, ATTR_CMN_FLAGS in bit order); Disk/ARCHITECTURE.md "3. Metadata, in order" (the call order table); stat(2) (st_birthtimespec, st_ctimespec); the statement that ctime cannot be set is general POSIX background -->

Directories' times need care too: adding an entry to a directory changes its modification time, so a directory's time must be set
**after** everything in it is written, deepest first (Disk's directory pass does this, each depth in parallel). Archive Utility
itself restores a `.xip`'s directory times before it writes the files, so only directories holding nothing but directories
keep them (1,877 of Xcode's 30,068); Disk restores them all and says so.
<!-- src: Disk/ARCHITECTURE.md "3. Metadata, in order" ("Directories get their mode, times, flags, and attachments last of all, deepest first, each depth in parallel"); LESSONS.md "Matching Archive Utility (2026-11-21, later)" ("Archive Utility restores a `.xip`'s directory times before it writes the files, so only directories holding nothing but directories keep them (1,877 of Xcode's 30,068, found by classifying every directory by what it holds). Nunarchiver restores all of them and says so.") -->

#### 4.5 Ownership and permissions

The **mode** is nine permission bits (owner, group, other times read, write, execute) plus **setuid**, **setgid**, and
the **sticky bit**. A new file's mode is the requested mode with the process's **umask** bits cleared; a tool that wants the
archived mode exactly sets it with `fchmod` afterwards. Ownership (`chown`) changes only as root. Disk's policy, from
`DestinationOptions`: apply the umask (read once with `getumask()`, never set: setting it is process-wide state) or
the archived mode exact; strip setuid, setgid, and sticky unless asked to keep them (a downloaded archive should not
create a setuid-root program); set owners only as root and only when asked.
<!-- src: Disk/ARCHITECTURE.md "3. Metadata, in order" ("Policies (`DestinationOptions`): the umask applied (read once with `getumask()`, never set) or the archived mode exact; setuid, setgid, and sticky stripped unless kept; owners only as root and when asked; `SF_` flags only as root; devices refused unless allowed"); open(2) (umask) -->

A directory's mode governs what can be done in it, not to it: without write permission on a directory you cannot create or
remove entries; without search (execute) permission you cannot look anything up. An archive may contain a read-only
directory with files inside it; the extractor needs to write there first. Disk lends such a directory `0700` while it
works and restores the archived mode at the end.
<!-- src: Disk/ARCHITECTURE.md "2. Paths and the destination" ("A directory that was there without its owner's read, write, or search ... is lent them (0700) for the entries that go in it and gets its own mode back at the end") -->

#### 4.6 Quarantine and provenance

When Safari, Mail, or any quarantine-aware app downloads a file, it sets the extended attribute **`com.apple.quarantine`**
on it. The value is four semicolon-separated fields: a hexadecimal flags word, a hexadecimal timestamp, the name of the
downloading app, and a UUID that Launch Services uses to find the origin (as commonly documented: for example
`0083;5f8d3c1a;Safari;8F3A…`). Gatekeeper reads it when a program, a document with active content, or an installer is opened, and asks the user's
permission ("downloaded from the Internet") for the first launch. When an archive is quarantined, its contents should be:
extracted files inherit the archive's quarantine, which is what Archive Utility does, and what `Quarantine(copyingFrom:)`
reads. (A `.xip`'s contents are the exception: Apple's tool does not quarantine them.) Quarantining is one more
`fsetxattr` per file, so it costs 13 to 17% of an extraction's time; Disk does it in the writer, right after the
contents, on the open file, rather than in a second pass over the tree (which doubled the time of an 8,060-entry
archive in the app).
<!-- src: Disk/Sources/Disk/Metadata.swift (`Quarantine`: "The `com.apple.quarantine` attribute extracted items get, so Gatekeeper treats them as it treats the archive they came from"; `init?(copyingFrom path:)` reads it with getxattr); Disk/RESULTS.md "Options, interleaved" ("The quarantine costs 13-17%: one more call per entry. On only when the source has one."); LESSONS.md "One implementation each (2026-11-21)" ("A quarantine belongs in the writers, not in a walk afterwards: ... against a second traversal on one thread, which doubled an 8,060-entry archive's time in the app"); LESSONS.md "Matching Archive Utility (2026-11-21, later)" ("everything is quarantined, the folder too, except a `.xip`'s contents"). The field layout of the value is general macOS background, not verified here -->

**`com.apple.provenance`** is a newer attribute that the *kernel* owns: any file created by a process descended from a
quarantined app (a terminal installed by Homebrew Cask, for example) carries it, and neither `xattr -d` nor `setxattr`
can remove or restore it: calls silently do nothing. Tests that compare extended attributes must ignore it, and
a "clean" reference extraction needs a process outside the tracked tree (a `launchd` job, for example, as `launchctl
submit` starts one). `tar` made on a Mac stores it on every entry; Disk's readers leave it out.
<!-- src: LESSONS.md "Every zip method in Swift (2026-11-22, M1 Max)" ("A quarantined terminal app makes every file this session creates carry `com.apple.provenance`") and "tar and cpio (2026-11-27)" ("macOS `tar` puts `com.apple.provenance` on every entry"); Tools/README.md "Tools/untracked" ("in a tracked process ... the kernel owns `com.apple.provenance` on what it creates, so a restored value never reads back") -->

#### 4.7 Spotlight, `.noindex`, and what the volume can hold

**Spotlight** indexes the contents and metadata of files on a volume, in the background, as they appear. A program that
creates 100,000 files starts a flood of work for `mds` and its workers. The tree being extracted is exactly what is new
and unknown to the index, so the indexer competes with the extractor for CPU and for the file system, and its work loads
the machine long after the extractor has finished. The convention that stops it: **a directory whose name ends in
`.noindex` is not indexed** (so is a folder added in Spotlight's privacy list). Benchmark and scratch output goes in a
`*.noindex` directory (every probe here writes under one); Xcode's own `Intermediates.noindex` and `Build/Products`
follow it.
<!-- src: LESSONS.md "Compression and crypto" ("Put benchmark output in a `*.noindex` directory: Spotlight indexing what you extract loads the machine."); LESSONS.md "Rules the lessons keep teaching" and AGENTS.md ("benchmark output goes in a `*.noindex` directory"); the `.noindex` convention is Apple's (the mds behavior is general background) -->

Not every volume can hold everything above. The question is asked of the volume, by `getattrlist` with the volume
capabilities (`VOL_CAP_FMT_*`, `VOL_CAP_INT_*` in `<sys/attr.h>`): whether it supports sparse files, is case-sensitive,
supports `decmpfs` compression (`VOL_CAP_FMT_DECMPFS_COMPRESSION`), has extended attributes (`VOL_CAP_INT_EXTENDED_ATTR`),
hard links, `renamex_np` exclusion. exFAT and FAT lack hard links, FIFOs, most flags (only `UF_HIDDEN` and `UF_IMMUTABLE` stick),
`decmpfs`, and `RENAME_EXCL`, and keep attributes in `._` files. Disk asks once per destination, retries what a volume
refuses without it, and reports what fell short in `VolumeShortfalls` (hard links made as copies, items made without their
quarantine or flags) so a client can say so.
<!-- src: /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include/sys/attr.h (VOL_CAP_FMT_SPARSE_FILES 0x40, VOL_CAP_FMT_CASE_SENSITIVE 0x100, VOL_CAP_FMT_DECMPFS_COMPRESSION 0x10000, VOL_CAP_INT_EXTENDED_ATTR 0x4000); LESSONS.md "exFAT, FAT, and what a volume refuses (2026-11-27)" ("`link` and `mkfifo` are `ENOTSUP`; of the user flags only `UF_HIDDEN` and `UF_IMMUTABLE` stick ...; there's no `decmpfs` (`VOL_CAP_FMT_DECMPFS_COMPRESSION` off) ...; and `renameatx_np(RENAME_EXCL)` is `ENOTSUP`. Ask the volume (`fgetattrlist` capabilities) once per destination, and retry what a volume refuses without it."); Disk/Sources/Disk/VolumeShortfalls.swift -->

### 5. Transparent compression

APFS can store a file compressed and hand it to programs as if it were not. The program opens the file, reads it, and sees
its ordinary bytes and its ordinary size; the kernel decompresses behind the read. macOS's own system files are stored this
way (the OS installer compresses them), which is why `ls -lO /bin/ls` prints `compressed`. The feature is called
**decmpfs** (after `com.apple.decmpfs`, its attribute) and it was born in HFS+, then carried to APFS. It saves space, and
extraction tools that want a tree to look as Apple's tools would leave it must write the same forms. This section
explains the storage form exactly; the compression itself (the codecs) is BytesCompression's.
<!-- src: probe probes/decmpfs.c and `ls -lO` on /bin/ls, /usr/bin/true, Calculator (all `compressed`, type 8); sys/decmpfs.h in apple-oss-distributions/xnu (https://github.com/apple-oss-distributions/xnu/blob/main/bsd/sys/decmpfs.h, fetched 2026-12-12, copy at probes/ref.noindex/decmpfs.h) -->

#### 5.1 What a compressed file looks like to the file system

A compressed file differs from a plain one in four places, and no others:

1. Its **data fork is empty**: the file has no extents. `st_size` still says the uncompressed size (the number comes from
   the attribute below), so `ls -l` shows the logical size.
2. Its inode has the flag **`UF_COMPRESSED`** (0x20, 4.3). That bit is what tells the VFS to ask decmpfs for the bytes.
3. It has an extended attribute **`com.apple.decmpfs`** holding a header and, for small files, the compressed data.
4. For larger files it also has a **resource fork** (`com.apple.ResourceFork`, 4.1) holding the compressed chunks.

The attribute's header is 16 bytes, little-endian, from xnu's `decmpfs_disk_header`:

```text
offset  size  field
0       4     compression_magic   0x636d7066 ("fpmc" when read as bytes: the magic 'cmpf' stored little-endian)
4       4     compression_type    which codec, and whether the data is in the attribute or the fork (below)
8       8     uncompressed_size   the file's real length
16      ...   attr_bytes          for the inline types, the compressed data
```

The whole attribute may be at most 3,802 bytes (`MAX_DECMPFS_XATTR_SIZE`). Apple's tools stop sooner: they put data
inline only when the attribute, header included, is at most **3,584** bytes.
<!-- src: xnu bsd/sys/decmpfs.h (decmpfs_disk_header: compression_magic, compression_type, uncompressed_size (little-endian, packed); DECMPFS_MAGIC 0x636d7066 /* cmpf */; MAX_DECMPFS_XATTR_SIZE 3802; DECMPFS_XATTR_NAME "com.apple.decmpfs"); Disk/Sources/Disk/Decmpfs.swift (header comment: "fpmc" (the magic 'cmpf', little-endian) | type u32 | uncompressed size u64 | [inline data]"); NativeAEA/FORMAT.md section 3 ("Inline (type 13) when the attribute, header included, is at most 3,584 bytes: 88,006 files") -->

The executable of macOS's Calculator (a system file, flags `0x80020`) has a 16-byte attribute with magic `0x636d7066`,
type 8, and uncompressed size 3,464,848: no inline data, so the content is in a resource fork of 1,408,990 bytes, and
`st_blocks` says 2,752 512-byte blocks, 1,409,024 bytes: the fork's size rounded to 4 KiB blocks.
<!-- src: probe probes/decmpfs.c on /System/Applications/Calculator.app/Contents/MacOS/Calculator (st_size 3464848, st_blocks 2752, st_flags 0x80020, decmpfs attr 16 bytes, magic 0x636d7066 type 8 uncompressed_size 3464848, resource fork 1408990 bytes) -->

#### 5.2 Compression types

The type says which codec compressed the data and whether the compressed data is in the attribute (odd types) or the
resource fork (even types). Disk reads and writes these:

| Codec | Inline (attribute) | Resource fork | Notes |
|---|---|---|---|
| zlib (DEFLATE in a zlib wrapper) | 3 | 4 | The original codec, from Mac OS X 10.6; the fork in the Resource Manager's layout (5.3) |
| LZVN | 7 | 8 | Apple's fast LZ-family codec; what the OS installer and `xip --expand` write for system files (the system files we looked at are type 8) |
| LZFSE | 11 | 12 | Apple's entropy-coded codec, in the Compression framework |
| LZBITMAP | 13 | 14 | A newer, very fast codec; what `aa extract` writes for Xcode's archives (`AFT` field 14) |

<!-- src: Disk/Sources/Disk/Decmpfs.swift (`DiskCodec.types`: lzvn (7, 8), lzfse (11, 12), lzbitmap (13, 14), zlib (3, 4); "Types 13 and 14: what `aa extract` writes for Xcode's archives (`AFT` 14)"; "Types 7 and 8: what `xip --expand` writes (always the fork, 8)"); NativeAEA/FORMAT.md section 2 ("`AFT` ... is the file's on-disk compression, as a `decmpfs` type (14: LZBITMAP in the resource fork)"); probe: type 8 on /bin/ls, /usr/bin/true, Calculator, Notes; the codec descriptions in the last column are general background -->

Which macOS **writes** depends on the tool: the OS installer and `xip --expand` use LZVN (type 8), `aa extract` uses LZBITMAP
(types 13 and 14, with a small file inline as 13), and `ditto --hfsCompression` and third-party tools such as `afsctool`
choose theirs (the zlib type 4 layout Disk writes is afsctool's). Which macOS **reads**: the kernel's decmpfs reads all
four codecs, inline and fork, and our tests write every form and read it back through the kernel.
The xnu header leaves the type space open ("additional types defined in AppleFSCompression project": `CMP_MAX 255`) and
reserves 0x80000001 and 0x80000002 for **dataless** files, ones whose data is not local (iCloud, or a File Provider's
placeholders), where the header's size field also holds a count of children for a package.
<!-- src: xnu bsd/sys/decmpfs.h (enum CMP_Type1 = 1, "additional types defined in AppleFSCompression project", CMP_MAX = 255; DATALESS_CMPFS_TYPE 0x80000001, DATALESS_PKG_CMPFS_TYPE 0x80000002; DECMPFS_PKG_CHLD_COUNT); Disk/ARCHITECTURE.md "4. APFS compression" (policies and the codecs each matches); Disk/RESULTS.md "2026-11-20: the package" / "Kernel semantics checked first" (zlib type 4 "Yes, with afsctool's layout"); Disk/RESULTS.md "APFS compression" ("`DecmpfsTests.compressesAsAaExtractDoes`... `followsXipExpandsRules`"); LESSONS.md "The archive-coverage set (2026-11-24)" ("`ditto --hfsCompression` on one volume clones rather than compresses: make compressed fixtures with `aa extract -afsc CODEC -afsc-all`") -->

LZ4 is not among them: Apple's LZ4 is a very fast codec (1,026 to 1,284 MB/s a core as we measured it) with no decmpfs
type, so a file cannot be stored LZ4-compressed on the volume.
<!-- src: NativeAEA/RESULTS.md "What didn't work" ("LZFSE for the disk: ... (LZ4: 1,026-1,284, but no `decmpfs` type)") -->

#### 5.3 The resource fork: a table of chunks

A file's data is split into **chunks** of 64 KiB of *uncompressed* data; each chunk is compressed on its own, so the kernel
can decompress any chunk without reading the others (random access: a read near the end of a large file touches only
its chunk). The fork starts with a **chunk table**: for the Apple codecs (types 8, 12, 14), `chunks + 1` little-endian 32-bit
offsets from the start of the fork, the last being the end, then the chunks. Calculator's executable has 53 chunks
(3,464,848 / 65,536, rounded up): the first offset is 216 = 4 × (53 + 1), the table's own size, and chunk 0 runs from offset
216 to 21,704, a 21,488-byte result for 65,536 bytes.

<!-- viz: disk-a-decmpfs -->
A compressed file's layout (a text version of the figure; sizes are Calculator's executable, type 8):

```text
data fork            : empty (no extents)               st_size 3,464,848   UF_COMPRESSED set
com.apple.decmpfs    : "fpmc" | type 8 | size 3,464,848                      16 bytes, no inline data
com.apple.ResourceFork (1,408,990 bytes):
    offset 0     : table of 54 little-endian u32 offsets: 216, 21704, 50709, 78384, ... (end)
    offset 216   : chunk 0  (65,536 bytes uncompressed -> 21,488 compressed)
    offset 21704 : chunk 1  (65,536 -> 29,005)
    offset 50709 : chunk 2  (65,536 -> 27,675)
    ...
    chunk 52     : the last, shorter chunk (the file's remaining bytes)
```

A chunk that would not shrink is stored raw behind a one-byte marker (`0xFF`; `0x06` for LZVN), so a stored chunk is at
most one byte larger than the data. zlib's type 4 uses a different container (below).
<!-- /viz -->
<!-- src: probe probes/decmpfs.c on Calculator (resource fork 1,408,990 bytes; "first table entries (LE u32): 216 21704 50709 78384 (chunks = first/4-1 = 53)"; the chunk sizes 21,488 (21704-216), 29,005 (50709-21704), 27,675 (78384-50709) are differences of those offsets); Disk/Sources/Disk/Decmpfs.swift (`rawMarker`: "0x06 for LZVN, 0xFF for the others"; "chunks, each 64 KiB of the file compressed on its own, behind a table (ForkLayout)") -->

**zlib's fork (type 4)** is the old Resource Manager's container, as `afsctool` writes it: a 256-byte resource header
(big-endian: data offset 0x100, map offset M, data length M − 0x100, map length 50), the resource's length at offset
0x100, the chunk count and then little-endian (offset, size) pairs at 0x104, the chunks, and a 50-byte **resource map** at
M. The kernel refuses a fork without the map (`open` fails `EINVAL`), which is easy to mistake for type 4 being
unsupported.
<!-- src: Disk/ARCHITECTURE.md "4. APFS compression" ("zlib's (type 4) is the Resource Manager's, as afsctool writes it: a 256-byte resource header (big-endian: data offset 0x100, map offset M, data length M - 0x100, map length 50), the resource's length (M - 0x104) at 0x100, the chunk count and little-endian (offset, size) pairs at 0x104, the chunks, and a 50-byte resource map at M (the kernel refuses a fork without it: `EINVAL`)"); LESSONS.md "APFS compression's codecs, chosen (2026-12-05)" ("zlib's resource-fork form (type 4) works with afsctool's Resource Manager layout; the resource map at its end is required") -->

The fork's offsets are 32-bit, so a file can be stored compressed only while its fork fits: with the Apple codecs' table, at
most 65,531 chunks and about 4 GiB less 320 KiB. Larger files are written plain.
<!-- src: Disk/ARCHITECTURE.md "4. APFS compression" ("A fork's offsets ... are 32-bit: ... at most 65,531 chunks and 15 bytes, about 4 GiB less 320 KiB") -->

#### 5.4 How a compressed file is written

Writing a compressed file is not `write`. This is Disk's order, and the reason for each step:

1. `openat(O_CREAT | O_EXCL, mode | 0600)`: create an empty file, owner-writable (4.1: attributes check the mode).
2. `fsetxattr("com.apple.ResourceFork", chunks, position)`: the compressed chunks, written at their positions
   (`fsetxattr` calls of 16 chunks each in the measured configuration; the table's entries are written as each chunk's position is known, and the last writer completes it). Skipped for inline types.
3. `fsetxattr("com.apple.decmpfs", header [+ inline data])`: the 16-byte header (and the compressed bytes, for an inline file).
4. `fsetattrlist(... ATTR_CMN_FLAGS: UF_COMPRESSED ...)`: the flag, together with times and mode; **this** is what makes the
   file read back decompressed. Before this call the kernel treats the file as an empty plain file; after it, as the
   compressed one.
5. `close`.

Whether the pieces agree is only known when the kernel reads the file back, which is why Disk's tests read every
path's output through the kernel.
<!-- src: Disk/ARCHITECTURE.md "3. Metadata, in order" (the table: Create, Contents (`pwrite`, or `fsetxattr` of the fork and `com.apple.decmpfs`), Quarantine, one `fsetattrlist`, Close) and "4. APFS compression"; Disk/RESULTS.md "Calls per entry" ("APFS-compressed, fork: 5-6: `openat`, `fsetxattr` fork (one per 16 chunks), `fsetxattr` header, `fsetattrlist`, `close`"); LESSONS.md "Apple Encrypted Archives and the LZMA decoder (2026-11-18)" ("APFS compression (`decmpfs`) is three calls after `open`: the resource fork, `com.apple.decmpfs`, `fchflags(UF_COMPRESSED)`"); the statement about an empty file before the flag is the mechanism the order depends on, observed in these records ("the file reads back decompressed") but not separately probed -->

Each step has a constraint worth naming. Setting the **flag first** would make a file read as empty until the rest was in
place. Setting **`com.apple.ResourceFork` on a file already flagged compressed** makes the kernel decompress it (data
intact, `UF_COMPRESSED` cleared): Disk counts a file whose AppleDouble carries a resource fork as plain for this reason.
And **`fchflags(UF_COMPRESSED)` resets the modification time to now**, so the time must be set in the same call or after.

Whether to compress a file is a decision per file. Apple's `aa extract` stores a file compressed only when the result pays:
the fork must be under 93% of the raw bytes (so incompressible data stays plain), and `xip --expand` skips files of 16
KiB or less and PNGs and uses a rule on 4 KiB blocks (the fork's blocks at most four fifths of the file's), because a fork
that saves less than a block saves nothing on a volume that allocates in blocks. Disk reproduces both rules byte for byte
(tests compare against `aa` and Xcode's own `.xip`).
<!-- src: Disk/ARCHITECTURE.md "4. APFS compression" (the policy table: `.appleArchive`: "fork < 93% of the bytes"; `.xipExpand`: "fork's 4 KiB blocks <= 4/5 of the file's", "Skips <= 16 KiB, PNGs"); NativeAEA/RESULTS.md "Matching Apple's output" ("Apple's `aa extract` writes files as `decmpfs` type 13 when the attribute is at most 3,584 bytes, type 14 otherwise, and plain when the fork would be at least 93% of the raw size"); Disk/RESULTS.md "APFS compression" (byte-for-byte tests) -->

#### 5.5 The kernel decompresses on read

A program reads a compressed file with ordinary `read` or `mmap`. APFS sees `UF_COMPRESSED`, finds the `decmpfs` attribute,
and calls the decmpfs layer, which reads the chunk table, decompresses the chunks that cover the request into cache pages,
and returns them. The decompressed bytes are what the **page cache** (1.3) holds: a second read of the same range is a
cache hit like any other, and costs nothing extra. The decompression runs in the kernel, so a reader of compressed files spends system time on it, not user time (inferred
from where the code runs; we have not measured it).

Writing to a compressed file (or truncating it, or setting its resource fork) **decompresses it first**: the kernel
rewrites the file as plain data and clears the flag, and APFS does the rest. This is why a compressed file is
"mostly for files that do not change".
<!-- src: xnu bsd/sys/decmpfs.h (decmpfs_cnode, "decmpfs can only be used by thread-safe filesystems"); LESSONS.md "Disk as a whole, reviewed (2026-11-28, review 3)" ("setting `com.apple.ResourceFork` on an APFS-compressed file decompresses it"); the read path is described at the level of the decmpfs interface in xnu's bsd/kern/decmpfs.c (not read line by line for this document) -->

#### 5.6 What it saves, and what it costs

**Space.** Xcode 27.2's `.xip` holds 126,205 regular files. Apple stores 88,006 of them inline (type 13) and 37,881 in
resource forks (type 14), those 37,881 holding 9.45 GB of data in 3.12 GB of fork. Calculator's executable uses 1.41 MB
of its 3.46 MB. Small files gain most from being inline: they cost no extent, no block of their own beyond the
attribute, which rides in the fs-tree with the inode.

**Time to write.** A compressed extraction costs more calls (one or two more per file), CPU for the encoder, and the same
kernel contention as any create. On 2,000 files of 1 to 64 KB: plain 92 ms, LZBITMAP 125 ms, LZFSE 111 ms, LZVN 122 ms, zlib inline
104 ms; on an Xcode-like tree of 5,000 files, plain 239 ms and LZBITMAP 350 ms. The encoder is not the limit: LZBITMAP
compresses at 385 MB/s a core and LZFSE's 27% more CPU costs 0.2 s of Xcode's extraction, while zlib at level 9 (1.7x
zlib 6's CPU) costs 3 s for no space.

**Time to read.** Decoding is in the kernel and differs by codec: zlib decodes at about a quarter of LZBITMAP's speed
per core (reading Xcode back takes 5.1 s against 3.2 s), so Disk offers zlib as the smallest, not the default. LZVN and
LZBITMAP exist because a read of a system binary at every launch should be cheap.

Copying a compressed file keeps it compressed only if the copy carries the attribute, the fork, and the flag: `clonefile`
does, and so does `fcopyfile` with `COPYFILE_DATA | COPYFILE_XATTR` on APFS and HFS+ (onto exFAT it decompresses). A copy
that reads and rewrites the bytes writes a plain file.
<!-- src: NativeAEA/FORMAT.md section 3 (88,006 inline; 37,881 forks, 9.45 GB raw in 3.12 GB) and "Xcode's stream is 167,541 entries ... 126,205 files"; probe (Calculator 3,464,848 bytes, 1,408,990 fork); Disk/RESULTS.md "APFS compression (2,000 files of 1-64 KB, p50)" (plain 92 ms, LZBITMAP 125, LZFSE 111, LZVN 122, zlib inline 104; Xcode-like 5,000 files: plain 239 ms, LZBITMAP 350 ms, LZVN 440 ms; the heading of that section's run is the 2026-11-20 M1 Max baselines); LESSONS.md "APFS compression's codecs, chosen (2026-12-05)" ("LZFSE's 27% more CPU than LZBITMAP cost 0.2 s, and zlib 9's 1.7x zlib 6's CPU 3 s for no space"; "zlib decodes at a quarter of LZBITMAP's speed per core (reading Xcode back: 5.1 s against 3.2 s)"); NativeAEA/RESULTS.md (LZBITMAP 385 MB/s a core); LESSONS.md "Apple Encrypted Archives and the LZMA decoder (2026-11-18)" ("`clonefile` keeps all of it") -->

### 6. Space

#### 6.1 Three numbers for "free"

`df` prints one number, and it is the least useful. A volume's space has several definitions, because APFS holds back
space that is *occupied but reclaimable*:

- **Free** (`statfs`: what `df` shows): blocks no object uses right now, minus what the
  container reserves. The kernel's own view: an allocation can succeed only within this.
- **Purgeable**: space the system will give back on demand, which is in use now: caches that apps mark as purgeable,
  local Time Machine snapshots, iCloud files that can be evicted and re-downloaded, and so on.
- **Available** (Finder's "available", `NSURLVolumeAvailableCapacityForImportantUsage`): free plus purgeable, what the
  system can make available for something important to the user.
- **Opportunistic** (`...ForOpportunisticUsage`): what background work may take without causing purging. It is the one
  to check before a large background write.

On this machine: the Data volume's container is 1,995.2 GB; free now 372.4 GB; available 424.3 GB (so 51.9 GB is
purgeable); opportunistic 370.5 GB. `df -h` shows 347 GiB and 82% in use. The gap can be far wider: `df` once called
this volume 98% full (17.7 GB free) while Finder said 274.8 GB was available, most of the difference being purgeable.

<!-- viz: disk-a-space -->
The same machine's volume as bars (a text version of the figure; GB):

| Measure | GB | Counts |
|---|---|---|
| Total (container) | 1,995.2 | |
| Free now | 372.4 | what `statfs` and `df` show |
| Available (important usage) | 424.3 | free 372.4 plus purgeable 51.9 |
| Opportunistic | 370.5 | free, less what the system keeps for itself |
<!-- /viz -->
<!-- src: Tools/disk-space run on this M3 Ultra, 2026-12-12 ("/System/Volumes/Data total 1995.2 GB free now 372.4 GB available 424.3 GB opportunistic 370.5 GB read-only no"); df -h /System/Volumes/Data ("1.8Ti 1.5Ti 347Gi 82%"); Tools/README.md "Tools/disk-space" (free now (statfs, what df shows), available (free plus purgeable space the system frees on demand: Finder's figure), opportunistic (what background work may take without purging)); LESSONS.md "The second cleanup pass (2026-11-22, late)" ("on 2026-11-24 it said 98% full (17.7 GB) while Finder, and macOS's 'available for important use', said 274.8 GB. Judge whether a large write fits by the available figure"); 424.3 - 372.4 = 51.9 is arithmetic on those lines -->

So before a large write, check the **available** figure, not `df`, and check that the volume is writable: the sealed
system volume reports free space it will not give. Foundation gives the figures as the URL resource values
`volumeAvailableCapacityKey`, `volumeAvailableCapacityForImportantUsageKey`, and
`volumeAvailableCapacityForOpportunisticUsageKey`. Only APFS has purgeable space; on exFAT, FAT, and HFS+, available
equals free.
<!-- src: Tools/README.md "Tools/disk-space" ("`--check GB` exits 1 when less than GB is available or the volume is read-only ... Only APFS has purgeable space: on exFAT, FAT, and HFS+ volumes both 'available' figures are the free space") -->

#### 6.2 Why "free" is not exact in APFS

Several things make a number computed from file sizes different from the space used: clones share blocks (a gigabyte
cloned ten times uses a gigabyte, 2.7); sparse files use fewer blocks than their size (2.6); compressed files use the fork's
blocks, not their size (5.6); snapshots keep blocks of deleted files (2.8); and the volumes in a container share one pool
(2.1), so another volume's growth shrinks this one's free space with no change to anything on it. An extractor
that wants to "check there is room" has no exact answer in advance: the archive's uncompressed size is an upper bound, and
compression, clones, and sharing make the real number lower. Disk therefore refuses nothing in advance, as no reference
tool does, and reports the failure when the write fails.

#### 6.3 At `ENOSPC`

When an allocation fails, the call fails with **`ENOSPC`** (no space left on device), or `EDQUOT` when a user's quota is
what ran out. Three things are specific to APFS:

- **A clone can `ENOSPC` on overwrite** (2.7): `clonefile` allocates nothing, so a later write to a shared block needs a
  free block, which may not exist; the man page says so.
- **Deleting does not free instantly** (2.3): until the transaction commits and no snapshot refers to the blocks, they are
  not free. Space is freed in the background, and purgeable space is freed only when something asks.
- **exFAT and FAT answer `EINVAL`** where other volumes answer `ENOSPC` (a 256 KB exFAT image refused a write with
  32 KiB still shown free): Disk checks the volume's free space on an `EINVAL` and reports `ENOSPC` when that is the cause.

Disk's error type says a full volume plainly (`DiskError.isVolumeFull`: `ENOSPC` or `EDQUOT`, and the exFAT and FAT `EINVAL` case), so
a client's message can say "the volume is full" instead of naming the call that noticed. A cancelled or failed extraction
removes its staging directory (3.5).
<!-- src: man 2 clonefile (ENOSPC on overwrite); Disk/ARCHITECTURE.md "2. Paths and the destination" ("A full volume is `ENOSPC` or `EDQUOT` (`DiskError.isVolumeFull`), and on exFAT and FAT also `EINVAL` where the volume shows it full ... a 256 KB exFAT image answers `EINVAL` with 32 KiB shown free). Nothing is refused before writing: no reference tool does"); Disk/Sources/Disk/DiskError.swift (isVolumeFull, VolumeSpace) -->

#### 6.4 Why a nearly full volume slows kernel-heavy work

When free space is scarce, allocation takes more work: the space manager has fewer large free runs to choose from, finds
smaller ones, and the file system may purge or reclaim to make room. The same extraction takes more kernel time: at 98%
full, every 32 MB extraction runs **5% more instructions** (kernel allocation), and a parallel one runs **3 to 5 times
slower**, which looks like a regression in whatever change you are testing. Freeing 20 GB removes it. So check free
space before believing a file-system benchmark, and run old and new builds interleaved.
<!-- src: LESSONS.md "The second cleanup pass (2026-11-22, late)" ("A nearly full volume inflates kernel-heavy rows. At 98% full, every 32 MB extraction read +5% instructions (kernel allocation) and a parallel row ran 3-5x slower, ... freeing 20 GB removed it. Check `Tools/disk-space` before believing a file-system row, and remove scratch trees ... when they're merged"); the mechanism (fewer large free runs) is general background on allocators, not measured here -->

### 7. Seeing file-system work

A few tools show all of this. They share the rule that the cheapest evidence is a **count**: calls
and instructions are stable between runs, and wall times drift 5 to 10% (file-system rows 20 to 40%).

**`time -l`: system time and instructions.** `/usr/bin/time -l COMMAND` reports user and system CPU time, peak memory,
context switches, and (on Apple silicon) instructions retired and cycles. For file-system work the split is the signal: the
probe's four threads creating 40,000 files and removing them showed 0.04 s user and 4.39 s system, and 24 billion
instructions retired. A program that spends its time in system calls shows a system time as large as its wall time or larger
(it is a sum over threads), and instructions per file in the hundreds of thousands, not hundreds.
<!-- src: probe: `/usr/bin/time -l probes/creates ./trun.noindex 4 10000 0` -> "2.95 real 0.04 user 4.39 sys; 24075476632 instructions retired; 9450506504 cycles elapsed; 20319 involuntary context switches" (M3 Ultra, load 5 to 9); Tools/README.md (compare-runs: "wall, CPU, instructions, cycles, peak memory per process") -->

**System Trace: which calls, how long.** Instruments' System Trace records every system call of a process, **without
sudo**: `xcrun xctrace record --template 'System Trace' --output calls.trace --launch -- PROGRAM ARGS`, then open the
trace in Instruments or export it with `xcrun xctrace export`. It drops no calls, at about 28 µs of recording cost per
call, so a program making millions of calls runs tens of times longer: read the counts, not the total time. Summarized
by call name, the probe creating 1,500 files from one thread gives (excerpt):

```text
syscall     count   total µs   min µs   avg µs   max µs
sys_close    1514      9849.5      0.1      6.5     77.1
open         1507     49525.5      4.1     32.9    192.8
write        1500     10819.1      5.3      7.2     97.8
mkdir           3       124.6     32.0     41.5     58.3
```

The `open` row is the create (3.1). Disk also counts its own calls by kind, through the one wrapper they all go through,
which gives exact per-entry numbers (4 for a plain file, 5 or 6 for a compressed one). package-benchmark's `.syscalls`
counts the process's total instead, including the runtime's waits and allocator calls: 113,000 for 20,000 small files
against Disk's 80,000.
<!-- src: probe probes/creates.c under `Tools/syscalls --summary -- probes/creates ./srun.noindex 1 1500 0` (output above, first four rows verbatim); Tools/README.md "Tools/syscalls" ("package-benchmark's `.syscalls` counts them; this names them", "No events are dropped", "Recording costs about 28 µs of wall clock per call", `--summary` "Counts match the export exactly ... faster"); Disk/Sources/Disk/Syscalls.swift (SyscallKind and the DISK_SYSCALL_COUNTING trait: "These counters are exactly Disk's calls, by kind"); Disk/RESULTS.md "Calls per entry" ("113,000 for 20,000 small files against Disk's 80,000") -->


**Instruments' other templates.** System Trace also records thread scheduling and virtual-memory events; Time Profiler
shows where the *kernel* time goes when kernel frames are symbolicated; CPU Counters reads the hardware counters. Only
one such recording can run at a time (a second fails with "could not lock kperf").

**`fs_usage` and `dtrace`** also trace file-system calls, system-wide, but both need root. System Trace shows the calls
of one program without it.
<!-- src: AGENTS.md "macOS and Homebrew tools" ("DTrace, `fs_usage`, `powermetrics` need sudo: avoid.") and "Attaching needs `get-task-allow`, and prompts need the user" ("`sudo` (powermetrics, dtrace, `fs_usage`)... the user's call"); Tools/README.md "Tools/syscalls" ("Instruments' System Trace, no sudo, no `get-task-allow`"); AGENTS.md ("Sampling recordings (Time Profiler, CPU Counters, System Trace, Swift Concurrency) can't overlap, even across agents: the second records nothing ('could not lock kperf')") -->

**Keep the measurement honest.** A few habits, each with the number behind it:

- **Output in a `*.noindex` directory** (4.7), or Spotlight indexes what you write and loads the machine.
- **A cold start differs from a warm one.** A benchmark's second iteration reads from the page cache (1.5); a clone's cache pages
  are its own.
- **A nearly full volume distorts** (6.4).
- **Provenance and the quarantine add calls**: a session started from a quarantined terminal adds `com.apple.provenance` to
  everything it creates (4.6), changing the attributes a test sees.
- **Compare file-system rows within one interleaved run**: file-system rows vary 20 to 40% between runs, counts under about
  100 K instructions 10% between processes.

The next part, [Part II](#part-ii-how-disk-writes-a-tree), starts where these facts end: given a kernel whose creates stop scaling at a few
threads and whose every call has a cost, how Disk plans an extraction, schedules its writers and lanes, and keeps the tree it
makes safe.
<!-- src: AGENTS.md "Benchmarks" ("File-system rows vary 20-40%; counts under ~100 K instructions +-10% between processes"; "benchmark output goes in a `*.noindex` directory"); LESSONS.md sections cited in 4.6, 4.7, 6.4 -->

## Part II. How Disk writes a tree

Part I explains what the file system does with each call: a write lands in the page cache and reaches the drive later, a
file is a few records in a B-tree, creating one costs a transaction, and APFS gets slower, not faster, when too many
threads create files at once. Part II is the other side: what a program does about it. Disk is that program's library.
It takes a stream of entries from any archive reader (a name, a mode, some bytes, some metadata), and puts the tree on
an APFS volume as fast as the file system allows, without ever writing outside the folder it was given, without showing
a half-made result, and with the same bytes, attributes, and compression the system's own tools would have made.

Every section here is a design choice, why we make it, the code that carries it, and what it measures. Swift listings
are excerpts of Disk, trimmed with `…`, unless the text says otherwise.
<!-- src: Disk/RESULTS.md headers (M3 Ultra; 27.2.1 to 27.3.1 rows); "instruction, call, and allocation counts are the firm numbers" -->

### 1. The shape of an extraction

An extraction has a producer and consumers with very different costs. The producer reads an archive's headers, which is
cheap and serial. The consumers decode, compress, and write files, which is expensive and parallel, and most of the
expensive part is the file system, which Part I's ["3. Making many files"](#3-making-many-files) showed scales to only a handful of threads.
Disk's design is the arrangement of those parts so that no core waits for another and the file system sees exactly as
much concurrency as it can use.

#### 1.1 The parts

```mermaid
flowchart LR
    A["Archive reader<br/>(a client: NativeAEA, NativeZip, Native7z, ...)"] -->|"entries, in order"| P["Planner<br/>(the calling task)"]
    P -->|"mkdirat parents, claims names"| K1["kernel"]
    P -->|"push job + path"| Q["JobQueue<br/>(ring of jobs, ring of path bytes)"]
    Q -->|"pop"| W["Writers<br/>(one task per performance core)"]
    W <-->|"decode, then bytes"| S["ContentSource<br/>(the client's decoders)"]
    W -->|"compress (APFS decmpfs)"| W
    W -->|"file system calls"| L["FileSystemLanes<br/>(at most `width` threads)"]
    L --> K2["kernel: openat, pwrite,<br/>fsetxattr, fsetattrlist, close"]
    P -->|"queue closed, writers done"| X["Post passes<br/>(links, special files,<br/>deferred metadata, directories)"]
```

The parts, in the order a file meets them:

- The **planner** runs on the caller's own task. The client's walk of the archive calls it once per entry
  (`planner.file(…)`, `planner.directory(…)`, `planner.symbolicLink(…)`, `planner.hardLink(…)`). For a directory
  it makes the directory at once, since everything beneath depends on it. For a file it checks the path, claims the
  name, makes the file's parents, and queues a **job**. It never touches the file's contents.
- The **queue** (`JobQueue`) holds jobs and their path bytes in two rings. It is the back-pressure: when it is full the
  planner suspends, which stops the archive reader, which bounds memory.
- A **writer** is a child task, at most one per performance core by default, started as the files need it. It takes a
  job, asks the client's `ContentSource` for the bytes (decoding happens there, on the writer), compresses them if the
  file is to be APFS-compressed, and then hands the file system calls to a lane.
- A **file system lane** (`FileSystemLanes`) is a thread that does nothing but file system calls. There are at most
  `fileSystemWidth` of them, five on this machine, and each one holds a slot of its container's pool, which every
  extraction on the same volume shares. This is the limit Part I's measurements called for; section 5 explains how it
  is built and why five.
- After the planner has queued the last entry and the writers have drained the queue, the **post passes** run: hard
  links, special files, symbolic links, deferred metadata, and directories (section 6), on `passWidth` workers (six on
  this machine, one cluster of performance cores).

Two thread counts matter and they are different on purpose. Writers do CPU work (decoding, compressing) and file system
work is serialized through lanes; so there are many writers and few lanes. A writer waiting for a lane is an `await` on
a continuation, not a blocked thread.
<!-- src: Disk/ARCHITECTURE.md §5 "The scheduler" (planner, queue, writers, lanes, passes), §7 "Concurrency rules followed"; Disk/Sources/Disk/Progress.swift `DiskDefaults` (writers = performance cores; fileSystemWidth max(2, min(5, clusterCores, performanceCores / 2))) -->

<!-- viz: disk-b-pipeline -->
One extraction, stage by stage, with the thread each stage runs on. A file's path goes from the planner into the queue,
a writer pops it, decodes, and compresses it, awaits a lane for the system calls, then calls `release(contents)` and takes
the next job; when the queue is drained the passes run:

| Stage | Runs on | Waits for | Never does |
|---|---|---|---|
| Walk the archive, plan, queue jobs | the calling task (1 thread) | room in the queue | read file contents |
| Decode, then compress | a writer task (up to 24 here, on the cooperative pool) | a job; the source's decoder | a file system call |
| `openat`, `pwrite`, `fsetxattr`, `fsetattrlist`, `close` | a lane (at most 5 threads, dispatch's) | the kernel | decode or compress |
| Hard links, symbolic links, deferred metadata, directories | `passWidth` workers (6 here), each blocking in the kernel | the previous pass | start before the queue is drained |
<!-- /viz -->
<!-- src: Disk/ARCHITECTURE.md §5 (the sequence diagram and "File system lanes"); Disk/Sources/Disk/PostPasses.swift `finish()` and `inLanes` (`context.options.passWidth`); Disk/Sources/Disk/Progress.swift `DiskDefaults.passWidth` -->

#### 1.2 `Extraction.run`

Everything above is one function. Its body is short enough to quote, trimmed:

```swift
// Extraction.run (trimmed)
@concurrent
public static func run<Source: ContentSource, PlanFailure: Error>(
    into destination: Destination, source: Source, settings: ExtractionSettings = .init(),
    _ plan: (inout Planner<Source>) async throws(PlanFailure) -> Void
) async throws(ExtractionError<PlanFailure, Source.Failure>) -> ExtractionReport<Source.Failure> {
    …
    let settings = settings.scheduled(for: nil)        // the writers and lanes worth starting
    let context = ExtractionContext(destination: destination, source: source, options: settings)
    settings.progress?.setStage(.extracting)
    var planner = Planner(context)
    var planFailure: PlanFailure?
    let writerBody: ChildTaskBody = { await writerTask(context) }   // one closure for every writer
    context.writerBody = writerBody
    await withTaskCancellationHandler {
        try? await withThrowingDiscardingTaskGroup { group in
            group.addTask(operation: writerBody)       // the first writer, which starts the others
            do throws(PlanFailure) {
                try await plan(&planner)               // the client's walk, on the calling task
            } catch { … }
            …
            context.queue.close()
        }
        …
        context.lanes.close()
    } onCancel: {
        context.fail(.disk(.cancelled), path: "", tag: -1, stopping: true)
    }
    …
    settings.progress?.setStage(.finishing)
    do throws(DiskError) { try await planner.finish() }   // the post passes
    …
```

Four decisions are visible in it.

**The plan is a closure, run on the caller.** The client does not hand Disk a list of entries; it hands a closure that
receives the `Planner` and walks its own archive, calling it as it goes. No list of a hundred and sixty thousand entries
is ever built (Xcode's archives have about 167,000 items), the archive reader's own parsing overlaps the writers, and a
plan that throws its own error type gets it back untouched (`ExtractionError.plan`).

**The run is `@concurrent`, everything inside is `nonisolated(nonsending)`.** The entry point leaves whatever executor
the caller is on, once. Inside, every `await` stays on the thread it was on unless it genuinely suspends, so there are
no executor hops between a writer and its lane ([the concurrency guide](../Bytes/CONCURRENCY.md) explains
`nonisolated(nonsending)`).

**One cancellation handler.** A single `withTaskCancellationHandler` around the group is the operation's only handler.
It fails the shared context with `.cancelled`; the planner throws at its next call, and the writers keep taking jobs but
skip the work, so every job's contents are released exactly once and the planner's pending pushes land. A file being
written is removed; finished files stay.

**Writers start as files need them.** The group starts one writer. A writer that takes a job while no other is waiting
for the next one starts a writer for each job still queued, and at least one, up to `settings.writers`, before it works
on its own job. So a job never waits behind busy writers while another could start (a source's write may wait for a
later file's), and a stream of a few large pieces starts a few writers rather than 24. Starting several at once keeps
the tree of writers shallow: a chain, each starting the next, took 12.6 ms to start 24 writers on a busy pool against
0.5. All writers run one closure made before the first, because a closure written inside `addTask` is boxed, an
allocation, for every task. A client that knows its totals from the headers sets `settings.expectedWork`, which caps the
writers at one per expected entry and per MiB of expected bytes: one 32 KB file costs 50 allocations that way, against
233 with 24 writers started outright.
<!-- src: Disk/Sources/Disk/Extraction.swift `run`, `writerTask`, `runWriter`, `usefulWriters`; Disk/ARCHITECTURE.md §5 ("Writers start as files need them", "one cancellation handler"); Disk/RESULTS.md "2026-12-21: fewer allocations per writer" (12.6 against 0.5 ms; gzip 8 MiB 182 → 75 mallocs), "2026-12-22: one closure for every worker", "2026-12-11 malloc round" (233 → 50) -->
<!-- src: Disk/Sources/Disk/Extraction.swift `run` and `usefulWriters`; Disk/RESULTS.md "2026-12-11 malloc round …" ("Writers by the work": "one 32 KB file no longer starts 24 writers: 233 → 50 mallocs"; table row "One file: 32 KB | 233 | 50"); Disk/ARCHITECTURE.md §5 ("Cancellation", "one cancellation handler") ; Unwrap/RESULTS.md ("167,526 items" for the Xcode RC `.xip`) -->

#### 1.3 `ExtractionSettings`

The knobs are in one struct, and the format extractors embed it rather than copying its fields. Its initializer,
`ExtractionSettings(resources:)`, takes a description of the machine (`SystemResources`: cores by level, memory), by
default this one's, and the defaults that depend on the machine come from it; what you set by hand wins.

| Setting | Default | What it controls |
|---|---|---|
| `writers` | performance cores (24 here) | Writer tasks: CPU parallelism for decoding and compressing |
| `fileSystemWidth` | `max(2, min(5, cluster, P/2))` (5 here) | Lanes: threads in file system calls at once beside the writers |
| `passWidth` | the cores of one L2 cluster (6 here), at least 2 | Workers of the post passes (links, metadata, directories), which run with the machine to themselves |
| `expectedWork` | `nil` (all writers) | Entries and bytes the headers announce, to cap the writers |
| `stopsOnFirstFailure` | `true` | Stop at the first failing entry, or record failures and go on |
| `duplicates` | `.keepLast` | What to do when two entries are one item on the volume (section 2) |
| `strippedComponents` | 0 | Leading path components to drop, as `tar --strip-components` does |
| `progress` | `nil` | An `ExtractionProgress` the client polls |
| `collectsTimings` | `false` | Time each kind of writer work, for the report |
| `queueCapacity`, `queuePathBytes` | 16,384 jobs, 4 MiB | Back-pressure |
| `preparedFiles`, `preparedBytes` | 16 files, 512 KiB | Small files made together in one lane job (section 5) |
| `stagingCapacity` | 1 MiB | The largest file gathered from several writes before it is written |

The last three rows are `package`, not `public`: no client sets them.

Only `writers`, `fileSystemWidth`, `passWidth`, `expectedWork`, `stopsOnFirstFailure`, `duplicates`, and `progress` are
`public`. The rest are `package`: no client sets them, and the access rule here follows usage, not stability.
<!-- src: Disk/Sources/Disk/Extraction.swift `ExtractionSettings` (defaults, access levels, `init(resources:)`, `strippedComponents`); Disk/Sources/Disk/Progress.swift `DiskDefaults`; Disk/RESULTS.md "2026-12-18: the passes' claims spread, and a width of their own" -->

#### 1.4 How a format plugs in

A format adds two things: the planning walk and a `ContentSource`. The source is the interface between Disk, which owns
the file system, and the client, which owns the bytes:

```swift
// ContentSource (trimmed)
public protocol ContentSource: Sendable {
    associatedtype Contents: Sendable        // a small value the queue carries: buffer index, range, an entry
    associatedtype Failure: Error = Never
    /// Gives a writer the file's bytes: one `output.write(_:)` (most files), or several (decoded a chunk at a time).
    /// Runs on the writer, outside the file system limit: decoding here is CPU work like compressing.
    func write(_ contents: Contents, to output: inout FileOutput) async throws(EntryError<Failure>)
    /// The writer is done with `contents`. Called exactly once per scheduled file, whatever happened.
    func release(_ contents: Contents)
    …
}
```

Three properties make this cheap. The job carries a small `Contents` value (an index and a range, not a closure or an
array), so queueing a file allocates nothing. The source's `write` runs on the writer's task, so decoding is CPU work on
a writer and never holds a lane. And `release` is called exactly once per file whatever happened (written, skipped,
failed, cancelled), so a client's buffer pool never leaks a buffer on the error path: the tests check that count.

When the bytes are already in memory (a mapped archive, a decoded buffer), `FileOutput.write(_:)` writes them from where
they are: no copy. `FileOutput.writeResourceFork(_:)` does the same for a classic Mac file's second fork. When a source
produces a file in several pieces, the writer gathers them in its own 1 MiB staging buffer (files up to
`stagingCapacity`) or streams each piece as it comes (larger or unknown sizes).

A source that decodes needs a decoder and a buffer per writer, and it needs them without locks. `WriterLocal<Value>` is
that: a fixed table of one slot per writer, each made on its writer's first use and reached through the output's
`writerIndex`. A writer's jobs run one at a time, so a slot is never used by two jobs at once, and each writer writes
only its own index, so making a slot takes no lock.

Two more helpers cover the two shapes compressed archives come in. In formats whose entries are compressed **each on its
own** (LHA, for one), a source keeps a `PayloadPump` per writer and describes each entry as a **payload** (`Payload`): a range of the
mapped archive, its compression format (`nil` if stored), and its stated size. The pump decodes it a piece at a time,
checksums each piece, and hands it to a closure, and it decodes contents of 4 MiB and over in a child task, so that
decoding overlaps the writing. The stated size is never believed for memory: it must simply match at the end.

```swift
// A source's write(_:to:), with a pump per writer
let pump = pumps.slot(for: output).value
let crc = try await pump.pump(payload, of: file, checksum: CRC16ARC.self, failure: { .source(.payload($0)) }) { piece in
    try await EntryError.fromDisk { () throws(DiskError) in try await output.write(piece) }
}
guard crc == expected else { throw … }     // after the last write: a throw removes the file
```

In a format with a **solid stream** (one compressed stream holding many files), one task decodes the stream into
BytesAsync's `SolidStreamTable`, and each writer takes its file's chunks from the table with `output.write(file, of:
table, checking: …)`, which waits for each chunk, writes it, and gives it back.
<!-- src: Disk/Sources/Disk/PayloadPump.swift (doc comments and `pump` signature; `defaultOverlapThreshold` 4 << 20); Disk/Sources/Disk/SolidStreams.swift `write(_:of:checking:)`; Disk/Sources/Disk/ExtractionHelpers.swift `WriterLocal`; Disk/ARCHITECTURE.md §5 "Entries compressed one by one" -->

The rest of the shared shape is deliberately small, so a new format changes nothing else:

- `Extraction.run(into:source:settings:mappingDisk:_:)` is the form for a format whose plan and source fail with one
  error type: Disk's errors are mapped into the format's (`ZipError.init`, `RarError.init`, `SevenZipError.init`), and
  the destination is closed on every path.
- `ExpectedWork` sums a header walk's entries and file bytes with saturation (`addEntry(fileBytes:)`), for both the
  writers' sizing and the progress totals.
- The settings the format takes embed `disk: ExtractionSettings` instead of re-declaring its fields; the driver sets
  `fileSystemWidth = min(disk.fileSystemWidth, writers)` so there are never more lanes than writers to fill them.
- Extracting part of an archive takes no special plan: an `EntrySubset` (a bitmap, two bits an entry: selected, or a
  source that a selected hard link or copy needs, written under a hidden name) names the entries of a format with a
  catalog, and an `EntryFilter` (asked once per entry, in archive order, on the walk's task) decides for the stream
  formats (tar, cpio, Apple Archive). What isn't selected is skipped before Disk sees it; folders above a selected entry
  are made as the planner makes any missing folder.
- Above the formats, NativeArchives reaches each one through a `package` adapter (`ArchiveReading`, one file per
  format); `ArchiveOptions.disk` wins over the format's own. A new format adds an adapter and one `Archive.Reader` case,
  and then our `nunzip` and `unwrap` tools and the Unwrap app need nothing of their own.

**What else a client uses.** The rest of the public surface is what an entry and its destination can say:

| You want to | Reach for |
|---|---|
| Describe an entry | `EntryMetadata` (mode, `Owner`, `EntryTimes`, flags), passed to `planner.file`, `directory`, `symbolicLink`, `specialFile` |
| Plan links and copies | `planner.hardLink`, `fileCopy`, `reserveSymbolicLink` with `fillSymbolicLink` (a target known only later) |
| Plan a large file in pieces | `planner.beginLargeFile`, `beginStreamedFile`, `piece`, with a `PieceSource` |
| Carry Mac metadata | `ExtendedAttributeBlob`, `AccessControlListBlob`, `AppleDouble`, `FinderInfo` |
| Choose how the destination behaves | `DestinationOptions`: `existingItems`, `permissions`, `symbolicLinks`, `quarantine`, `directoryResolution` |
| Read the outcome | `ExtractionReport` (counts, `failures`, `shortfalls`, timings), `ExtractionError`, `DiskError` |
| Ask about a volume | `VolumeTraits` (case sensitivity, compression, extended attributes), `Destination.existingItem(at:)` |
<!-- src: Disk/Sources/Disk/Planner.swift (public functions), Metadata.swift, Destination.swift (`DestinationOptions`), Extraction.swift (`ExtractionReport`, `ExtractionError`), VolumeTraits.swift -->
<!-- src: Disk/Sources/Disk/EntrySubset.swift and EntryFilter.swift (doc comments); Disk/Sources/Disk/Sources.swift `ContentSource`; Disk/Sources/Disk/ExtractionHelpers.swift (`WriterLocal`, `ExpectedWork`, `Extraction.run(…mappingDisk:)`); NativeZipArchive/Sources/NativeZip/ZipArchive+Extraction.swift lines 375–386 (`settings.fileSystemWidth = max(1, min(disk.fileSystemWidth, settings.writers))`, `Extraction.run(… mappingDisk: ZipError.init)`); Native7z/Sources/Native7z/Extraction.swift line 582; NativeRar/Sources/NativeRar/Planning.swift line 67; AGENTS.md "Shared designs" ("Extractors share one shape") -->

#### 1.5 Progress as polled counters

A progress bar needs to know, a few times a second, how much is done. The obvious designs push: each completed file
calls a callback or posts an update. Disk does the opposite. **`ExtractionProgress`** holds counters that writers
increment and a client reads whenever it wants:

```swift
// ExtractionProgress: one worker's counters (trimmed)
struct Counters: ~Copyable {
    let entries = Atomic<Int>(0)
    let bytes = Atomic<Int>(0)
    let finished = Atomic<Int>(0)             // finished files' sizes
    let storedLessFinished = Atomic<Int>(0)   // stored bytes less size: 0 for a plain file
    let codecBits = Atomic<Int>(0)            // a bit per codec used
    private let padding = InlineArray<11, Int>(repeating: 0)   // up to the line's 128 bytes
}
```

There are 64 such slots, and writer `i` uses slot `i` modulo 64, each padded to 128 bytes, the cache line size on Apple
silicon ([Swift to Silicon](../Bytes/FOUNDATIONS.md) explains why two counters on one line make two cores fight
over it). A writer adds to its own slot with a relaxed atomic add, one `ldadd` instruction per entry; a checked `add`
would compile to a compare-and-swap loop. The client's reader sums the slots. Nothing is published, so nothing is
queued, locked, or delivered to a thread that must be woken.

The cost is not measurable: for 2,000 small files on one writer, the instruction counts were 1.912 G and 1.966 G without
progress and 1.939 G and 1.907 G with it, in two interleaved rounds, which is the spread between identical runs.

Two details shape what a client reads. First, a bar by bytes is full before the work is done: Xcode's `.xip` spends
about a third of its time on hard links and directories, which write no bytes. So `ExtractionProgress.read()` counts
each entry as 64 KiB beside the bytes, gives a fraction that never goes back, and keeps the bar moving through the
links; `readings(every:)` delivers those readings as an `AsyncStream`, and `ExtractionProgress.Rate` turns successive
byte counts into bytes a second. Second, a reading also reports what compression saves as it goes (`storedBytes`,
`codecs`), counted once per file when its stored form is final. We poll counters rather than use Foundation's
`Progress`, which is why progress costs nothing measurable. The same object carries a **stage** (`preparing`, `waiting`,
`extracting`, `finishing`, `publishing`, `discarding`, `done`), set with one store: `waiting` is an expansion held back
while other expansions take what the machine or the destination's volume has (section 5.7).
<!-- src: Disk/Sources/Disk/Progress.swift `ExtractionProgress.Counters` (the five atomics, `InlineArray<11, Int>` padding to 128 bytes); Disk/RESULTS.md "2026-11-20: the package" §"Progress (`ExtractionProgress`)" ("without 1.912 G / 1.966 G instructions … with 1.939 G / 1.907 G"); Disk/ARCHITECTURE.md §5 "Progress" ("one wrapping add per entry (one `ldadd`; a checked `add` is a compare-and-swap loop)"); LESSONS.md "Matching Archive Utility (2026-11-21, later)" ("A progress bar by bytes is full before the work is (a `.xip`'s hard links and directory passes: 3.4 s of Xcode's 10.2 …) each entry counts as 64 KiB beside the bytes"); NativeAEA/XIP-REPORT.md ("Later hard-link names: 2.59 s") -->

#### 1.6 Failures, and what a stop leaves behind

`stopsOnFirstFailure` (the default) makes the first failure stop everything: writers skip what is left, the planner's
next call throws it, and `run` throws `.disk(error)`. Turned off, each failing entry is recorded in
`ExtractionReport.failures` with the client's `tag`, and the rest goes on. A file that fails partway is removed; a file
is finished (its attributes set, `close` called) only after the source's `write(_:to:)` returns, so a source can still
fail a file after its last write (NativeZip checks an entry's CRC-32 then), and the file is removed or, if it was only
prepared and not yet made, forgotten. A source that needs memory it cannot take while other files are being written
can throw `DiskError.deferred`: nothing is recorded as a failure, and the planner queues the file again later
(`requeueDeferred`).
<!-- src: Disk/ARCHITECTURE.md §5 "The client's side", "Failures" -->

### 2. Paths that can't escape

An archive is data from someone else, and a path inside it is a string the archive's author chose. The old attack is
`../../.ssh/authorized_keys`, or a symbolic link `a -> /` followed by a file named `a/etc/passwd`. A tool that extracts
by joining strings and calling `open` is as safe as its string checks are complete, and those checks have been
incomplete in nearly every extractor ever written. Disk makes the **kernel** enforce containment, and treats its own
string checks as a first filter.

#### 2.1 The destination is a descriptor

`Destination(path, options:)` makes the folder if needed and opens it, once. From then on every entry is made *relative
to that descriptor*, with `openat`, `mkdirat`, `linkat`, `fstatat`, and `setattrlistat`. A descriptor is a reference to
a vnode, not a path: if someone renames the destination folder or any of its ancestors, the descriptor still names the
same directory (Part I, ["1. From `write` to the drive"](#1-from-write-to-the-drive), explains descriptors and the vnode behind them). No path through
the destination's parents is ever resolved again, so there is nothing to race.

The flags are the rest of the defence. macOS 27's kernel gives most path-taking calls a pair:

| Flag | What it refuses | Error |
|---|---|---|
| `O_NOFOLLOW_ANY` (`AT_SYMLINK_NOFOLLOW_ANY`, `FSOPT_NOFOLLOW_ANY`) | A symbolic link anywhere in the path, not only as the last component | `ELOOP` |
| `O_RESOLVE_BENEATH` (`AT_RESOLVE_BENEATH`, `FSOPT_RESOLVE_BENEATH`, `RENAME_RESOLVE_BENEATH`) | Any resolution that leaves the directory the call is relative to, by `..` or an absolute link | `ENOTCAPABLE` |
| `O_EXCL` with `O_CREAT` | Creating through an existing name, so nothing is ever written through an existing link | `EEXIST` |

A file is therefore created like this:

```swift
// Destination: createFile (trimmed)
let flags = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | openBeneath
var descriptor = unsafe Sys.openat(directory, name, flags, mode)
```

Both flags are needed. `O_NOFOLLOW_ANY` alone refuses links but says nothing about `..`, so `a/../../x` could leave the
destination through real directories; `O_RESOLVE_BENEATH` alone lets a link that stays inside resolve, which is harmless
to read and surprising to write through. Together a path either names an item inside the destination or fails, and the
failure is a specific error code: `ELOOP` and `ENOTCAPABLE` become `DiskError.escapesDestination`, so a caller can tell
an attack from a failure.

The man pages do not say all of this, so we check these semantics with small C programs:

| Question | Answer on macOS 27.2 |
|---|---|
| Is there a resolve-beneath flag for `openat`? | Yes, and for `linkat`, `unlinkat`, `fstatat`, `fchmodat`, `fchownat`, `utimensat`, `setattrlistat`, `renameatx_np`, `clonefileat` |
| A path through an absolute link out of the destination | `ENOTCAPABLE` |
| A path through a link that stays inside | Resolves, which is why it is paired with `O_NOFOLLOW_ANY` (`ELOOP`) |
| `openat(O_CREAT \| O_DIRECTORY)` to make a directory and open it | `EINVAL`: not possible |
| Does `mkdirat(root, "a/b")` follow a link named `a`? | **Yes**: `mkdirat` takes no flags |
| `linkat(…, AT_SYMLINK_NOFOLLOW_ANY)` through a link in either path | `ELOOP`, both ways |
<!-- src: Disk/RESULTS.md "2026-11-20: the package" §"Kernel semantics checked first (C probes, scratch)" (every row); Disk/ARCHITECTURE.md §2 "Paths and the destination" -->

The `mkdirat` row is why directories need more care.

#### 2.2 Directories: the one call with no flags

`mkdirat` follows a symbolic link in the parent part of its path and has no flag to stop it. If the planner made
`mkdirat(root, "a/b")` and `a` had been swapped for a link to `/tmp` by another process with write access to the
destination, it would make `/tmp/b`. Nothing would be written into it (file creation refuses links), but an empty
directory in the wrong place is still a leak.

The planner therefore never calls `mkdirat` on a parent it has not made or checked itself. It remembers every directory
it created in a `DirectoryTable`, and checks any directory it did not make (already there, or a user's folder) with
`fstatat(AT_SYMLINK_NOFOLLOW_ANY)`. A directory is made only under a parent this destination made or checked. A link
where a directory should go is an error, or, with `.replace`, is unlinked and replaced: replaced, never followed.

For the strict case, `DirectoryResolution.descriptors` opens each directory and makes its contents relative to it, one
component per call, which closes the window completely at the price of an `open` and a descriptor per directory. The
default `.paths` relies on the table. Measured on 20,000 small files in 200 directories the two were indistinguishable
(512 and 479 ms against 508 and 486 ms in two interleaved rounds); on Xcode's 30,000 directories the strict case costs
3%.

Making the parents is itself tuned. The planner tries `mkdirat` of the whole path first and recurses to the parent only
on `ENOENT`. Where everything but the leaf exists (nearly every file of nearly every extraction), that is one call where
a component-at-a-time walk made one per level.
<!-- src: Disk/ARCHITECTURE.md §2 ("Directories have no flag-taking `mkdirat`", "`DirectoryResolution.descriptors` … `.paths`"); Disk/RESULTS.md "2026-11-20: the package" §"Options, interleaved" (table: default 508 / 486 ms, `.descriptors` 512 / 479, without `O_RESOLVE_BENEATH` 489 / 489); "2026-11-28, allocations and system calls" bullet "A destination's directories … 6 calls fewer"; LESSONS.md "Allocations and system calls in Disk and the parallel sources" ("Make a path's directories from the full path down") -->

<!-- viz: disk-b-containment -->
Six entry names an archive might carry, and what stops each (default options, macOS 27.2):

| Entry | Planner's string check | Kernel's check | Outcome |
|---|---|---|---|
| `../evil` | rejected: a `..` component | would give `ENOTCAPABLE` | refused |
| `/etc/passwd` | rejected: a leading `/` | would give `ENOTCAPABLE` | refused (lenient formats: `sanitize` drops the `/` first, and says so) |
| `a/b.txt`, where `a` is a link to `/tmp` made earlier | accepted | `ELOOP` (`O_NOFOLLOW_ANY`) | refused |
| `a/../../x` | rejected | `ENOTCAPABLE` | refused |
| `d/f` where `d` was a directory but was swapped for a link by another process | accepted; `d` was made by this extraction | `ELOOP` at `openat` | refused, nothing written |
| `ok/file.txt` | accepted | resolves beneath the root | written |
<!-- /viz -->
<!-- src: Disk/ARCHITECTURE.md §2 (`EntryPath.sanitize`, `O_NOFOLLOW_ANY`, `O_RESOLVE_BENEATH`, `ELOOP`, `ENOTCAPABLE`); the table is an illustration of those rules, not a measurement -->

#### 2.3 Names are raw bytes

A path in an archive is bytes, not text. ZIP names are in whichever code page the creator used, tar names are whatever
the shell produced, Apple Archive names are UTF-8 but not necessarily normalized. Converting to `String` early costs an
allocation and a validation per entry and can change the bytes (Foundation's file APIs decompose names; Part I's "2.
Inside APFS" explains what the file system does with normalization itself). Disk keeps names as bytes from the archive
to the system call:

- `EntryPath(validating:)` is a `~Escapable` view of the caller's bytes: it cannot outlive them and copies nothing. It
  accepts the empty path (the destination itself) or `component(/component)*` with no empty, `.`, or `..` component, no
  NUL, under `PATH_MAX`.
- The check is a vector screen (`ByteLanes`, 16 bytes a test: no NUL, no `/` or `.` first, no `/` last, no `/` followed
  by `/` or `.`) that sends anything suspicious (dot files, for example) to an exact scalar check. A test places every
  unsafe pattern at every offset of paths of 1 to 48 bytes, and the screen must agree with the exact check.
- The planner copies the path into the queue's path ring as bytes; the writer copies it out into its own NUL-terminated
  buffer. Names become strings only in an error message.
- `EntryPath.sanitize` cleans a name the way Info-ZIP does (drops a leading `/` and `..` components, and says so), so
  lenient formats arrive at the same place a strict one does.
<!-- src: Disk/ARCHITECTURE.md §2 first paragraph and §5 "The queue"; Disk/RESULTS.md "2026-11-20: the package" §"Path checks" ("`PathTests.screenAgreesWithTheExactCheck` places every unsafe pattern at every offset of paths of 1–48 bytes"); LESSONS.md "Mallocs and system calls toward zero" ("Names as byte ranges into the mapping (ZIP) … Parse 2,290 → 3 mallocs"; "names and owners stay raw bytes until shown" is AGENTS.md "Same answers across formats") -->

#### 2.4 Two entries, one item

The hardest part of containment is not hostility but identity. Two entries can be one item on the destination's volume:
`Readme.txt` and `README.txt` where case folds, or `é` composed and decomposed (on every Mac volume), or the same path
named twice. If the planner treated them as two files, two writers would race to create one name. APFS folds case in
ways `lowercased()` does not (σ and ς, ß and ss), HFS+ keeps the Kelvin sign apart from K, exFAT keeps combining
marks in different orders apart, and FAT folds no non-ASCII case, so there is no function in the process that matches
every volume. Disk's rule is that **the planner finds candidates and the volume decides**.

*Claims.* Every planned path is claimed in a `ClaimTable` (open addressing, about 48 bytes a claim, in the planner's
arena) under a deliberately generous fold (`NameFold`). An ASCII name folds eight bytes at a time and allocates nothing;
a non-ASCII name goes through Core Foundation (a reused `CFMutableString` pointed at the caller's UTF-16 buffer, folding
in place). The hash is keyed per process. A claim with the same hash is a *candidate*, not a verdict.

*Confirming.* The volume confirms with a private **probe directory** (`.probe.partial-…`): it creates the first name
there with `O_CREAT | O_EXCL`, then the second; `EEXIST` means the volume sees one name. Both are unlinked through the
spelling that made each. That is exact on every volume type, unknown ones included, at a few calls per candidate and
none otherwise. Names whose parent is on another volume (a mount point inside the destination) are probed on that
volume.

*The rule.* `ExtractionSettings.duplicates` says what happens to a confirmed pair: `.keepFirst` drops the later (what
Archive Utility does), `.keepLast` replaces the earlier (what `unzip -o` and `tar` do, and the default), `.fail` fails
the later one without stopping. Directories merge under every rule. A queued file that is superseded is skipped by its
writer; one under way is waited for, then set aside by its own spelling and unlinked.

The wait is the subtle part. `JobStates` keeps one byte per file job (queued, started, made, unmade, superseded, plus a
"waited" bit) in chunks of 16,384, changed only by compare-and-exchange. A waiter sets the waited bit and parks a
continuation; the writer that ends the job sees the bit and resumes the waiters. Waits are on the planner or a writer,
never on a lane, and jobs are popped in push order, so the job waited for was popped earlier and someone has it. A stop
resumes every waiter, so a replacement never outlives its extraction.
<!-- src: Disk/ARCHITECTURE.md §6 "Entries that are one item" (Claims, Confirming, The rule, Replacing, "Job states"); Disk/RESULTS.md "2026-11-28, allocations and system calls" bullet "The duplicate-name fold" (reused `CFMutableString`, `CFStringSetExternalCharactersNoCopy`); LESSONS.md "Allocations and system calls in Disk and the parallel sources" ("CoreFoundation can fold without allocating") -->

#### 2.5 What a later pass may reopen

The writers hold descriptors for the files they made. The passes after the writers (deferred metadata, attachments given
by path, a refused hard link's copy) reopen files by path, and a path can be replaced in between: `O_NOFOLLOW_ANY` stops
links but not a hard link to someone else's file, put at the path by another user who can write the directory. So each
file whose pass will reopen it has its device and inode recorded when it is made (the writer's `fstat` on the new
descriptor, only for such files) and checked at the reopen, with its link count. A mismatch is refused ("replaced after
it was written"). Recording identity for every small file cost about 1% of instructions and 25% more system calls, which
is why it is done only where a later pass needs it, and only where the volume's inode numbers are stable (not on exFAT
or FAT, whose numbers changed after a file was written).

The same care applies to symbolic links the extraction itself makes. With `.withinDestination`, a target is followed as
the kernel follows it, a component at a time, replacing a component that is itself a link by that link's target (32 at
most, `MAXSYMLINKS`). A purely lexical check is bypassed by chains: `a/b -> ..` then `a/escape -> b/..` leaves the
destination without any `..` in either path. The planner checks every link, and every hard link to one, against the
whole plan before any is made, so the archive's order does not matter.

Containment, then, is four layers: the string check, the descriptor and kernel flags, the volume-confirmed identity of
names, and identity checks on reopen. What it costs is measured above: `O_RESOLVE_BENEATH` was free within noise (489
and 489 ms without it, 508 and 486 with), and the string check is one vector pass per path.
<!-- src: Disk/ARCHITECTURE.md §2 bullets "What the passes reopen is what was made" and "Symbolic links within the destination"; LESSONS.md "Disk as a whole, reviewed (2026-11-28, review 3)" ("A re-open by path can land on a file swapped in … One `fstat` per small file costs about 1% of instructions and 25% more syscalls"; "Lexical symbolic-link checks are bypassed by chains (`a/b -> ..`, then `a/escape -> b/..`)"; "exFAT and FAT inode numbers change after a file is written"); Disk/RESULTS.md "Options, interleaved" -->

### 3. Staging, publishing, and cleaning up

The user-visible contract of an extraction is all or nothing: after it, either the folder is there, complete, or nothing
is. No half-made folder to delete by hand, no window of a Finder showing a growing tree that the user opens too early.
Disk gets that from one APFS property and one discipline.

The property, from Part I's ["2. Inside APFS"](#2-inside-apfs): renaming a directory is one metadata transaction, however large the tree
inside it. The rename changes a directory entry in the parent and nothing beneath it. The discipline is that nothing is
extracted where the user can see it.

#### 3.1 The staging directory

`Destination.staging(for: final)` makes a hidden directory *beside* where the result will go, and extraction happens in
it:

```text
/path/to/folder/
    Archive.zip
    .Archive.partial-1a2b3c.4821.5f3a9c1d2e7b40.a91f2c     <- staging: hidden by the leading dot, mode 0700
```

The name is `.NAME.partial-HOST.PID.START.RANDOM`, and every part has a job:

| Part | Content | Why |
|---|---|---|
| leading `.` | hidden from Finder | nothing half-made is shown |
| `NAME` | the final name, truncated at a character boundary to 126 bytes | the whole name must fit the file system's limit (HFS+ counts 255 UTF-16 units after decomposition, and a UTF-8 byte can become 1.5 units) |
| `HOST` | the first three bytes of this Mac's hardware UUID, in hex | on a shared volume another Mac's work in progress is never touched |
| `PID`, `START` | this process, and its start time in microseconds (hex) | a live process's directory is never swept; a reused PID is told apart by its start time |
| `RANDOM` | 24 random bits | two extractions of one name in one process do not collide (`mkdirat` retries on `EEXIST`, up to 64 times) |

The staging directory is made beside the final name, not in a temporary directory, for the same reason `rename` is
atomic: it must be on the same volume, in the same parent, for a rename to be a rename and not a copy.
<!-- src: Disk/Sources/Disk/Staging.swift `StagingName` (marker, `maximumBaseByteCount = 126`, the name's parts) and Disk/Sources/Disk/Destination.swift `staging(for:options:)` (`mkdirat(parent, name, 0o700)`, 64 attempts); Disk/ARCHITECTURE.md §2 last paragraphs on `staging(for:)` -->

#### 3.2 Publishing: the atomic rename

When the last pass finishes, `publish(as:)` renames the staging directory to its final name with `renameatx_np(…,
RENAME_EXCL)`. The flag means "fail if the target exists", which makes the check and the rename one atomic step, with no
gap for another process to create the name in between. If the name is taken, the loop tries `NAME 2`, `NAME 3`, and so
on, the way Finder and Archive Utility name them. A volume without `RENAME_EXCL` (exFAT and FAT answer `ENOTSUP`) gets
the same guarantee from a placeholder directory made exclusively and then replaced.

<!-- viz: disk-b-staging -->
The steps of one extraction of `Project.zip` into a folder that already has a `Project` in it. Each row is a state of
the parent directory:

| Step | Parent directory holds | Visible to the user |
|---|---|---|
| 0. Before | `Project.zip`, `Project` | `Project.zip`, `Project` |
| 1. `mkdirat` the staging directory | `Project.zip`, `Project`, `.Project.partial-…` (empty, 0700) | unchanged: the new name is hidden |
| 2. Writers and passes run in it | the same, the hidden directory filling | unchanged |
| 3. `renameatx_np(staging, "Project", RENAME_EXCL)` | fails with `EEXIST` | unchanged |
| 4. Same call, `"Project 2"` | `Project.zip`, `Project`, `Project 2` (the whole tree at once) | `Project 2` appears, complete |
| Failure at step 2 instead: `discard()` | `.Project.discarded-…` renamed aside, then removed in the background | unchanged, at once |
<!-- /viz -->
<!-- src: Disk/Sources/Disk/Destination.swift `publish(as:uniquing:)` (`renameExclusively`, "NAME 2"), `renameExclusively` (RENAME_EXCL; exFAT/FAT placeholder); Disk/ARCHITECTURE.md §2 last paragraph before "`TreeRemoval`" and "`publishUnwrapped`"; the table is an illustration of those steps -->

Two refinements keep the rename honest.

- It happens only beside itself: a `final` whose parent is another directory (by device and inode) is refused, since
  that would be a move across directories, which can change what is writable and what `..` means.
- A folder whose root entry carries locking flags (`uchg`, `uappnd`) is not renameable (`EPERM`), so `publish` lifts the
  flags through its descriptor for the rename and puts them back after.

#### 3.3 Archive Utility's rules

What Finder shows after double-clicking an archive is a convention, and Disk copies it exactly, because users compare.
We take the rules from running Archive Utility on a test tree and comparing the result item by item through one manifest
(path, type, mode, flags, owner, size, mtime to the nanosecond, link target, SHA-256, every extended attribute raw, the
ACL as text):

- **One top-level item is moved out** under its own name; several (or a `__MACOSX` beside one) go in a folder named
  after the archive without its extension. Taken names get ` 2`, ` 3` before the extension.
- **The folder is 0700** with the time it was made, unless the archive has an entry for its root (`aa archive -d DIR`):
  then it has that entry's mode and time.
- **Everything is quarantined** with the archive's own quarantine value, folder included, except a `.xip`'s contents.
- **AppleDouble entries are merged** into their items (extended attributes, Finder info, resource fork, ACL), and no
  `__MACOSX` or `._` file is left.
- **Symbolic links get their archived times**; ZIP names are written decomposed; setuid is dropped from a ZIP's files.

`publishUnwrapped(as:)` is the first rule on top of `publish`: a staging directory holding exactly one item has that
item renamed out beside it under its own name (a read-only directory is lent its owner's write bit for the rename, since
its `..` changes) and the staging directory is removed; anything else is published as the folder. Given the extraction's
`TopLevelNames`, the archive's own names decide first, as Archive Utility counts them: several top-level names publish
the folder even when only one item came out (a dropped duplicate, a failed entry).

One deliberate difference: Archive Utility restores a `.xip`'s directory times *before* it writes the files, so only
directories holding nothing but directories keep them (1,877 of Xcode's 30,068). Disk restores all of them and says so.
A tool's output can be an accident of its pass order, and each such case is a decision about whether to copy it.
<!-- src: Disk/RESULTS.md "2026-11-21 (later): publishing as Archive Utility does, measured against it" §"The comparison" (manifest fields; "What Archive Utility does, as measured" bullets; "28,191 directory times differ, on purpose") and §"`Destination.publishUnwrapped(as:)`"; Disk/ARCHITECTURE.md §2 `publishUnwrapped` paragraph; LESSONS.md "Matching Archive Utility (2026-11-21, later)" ("A tool's output can be an accident of its pass order: decide whether to copy it") -->

#### 3.4 Discarding a failed tree

A failure, a cancellation, or a quit must leave nothing visible and must not make the user wait for a removal: a large
tree takes a noticeable time to delete. `discard()` does the two things separately:

1. **Rename the tree aside**, instantly: `.NAME.partial-…` becomes `.NAME.discarded-…` in the same parent. The
   staging name is free and nothing the user can see remains when the call returns.
2. **Remove it in the background**, on a serial `.utility` dispatch queue, through a `Removal` that holds the
   directory's own descriptor. It empties *that directory*, whatever has been renamed since, and removes the name only
   if it is still that directory.

Why a dispatch queue and not a task: the removal is a long run of blocking file system calls, and blocking calls do not
belong on Swift concurrency's cooperative threads (the same reason lanes exist; section 5).

`TreeRemoval` is where the real engineering is. A recursive `removeItem` fails on this input for three reasons:

- **Depth.** A hostile archive's paths can be 512 directories deep. Removals run on a dispatch queue's 512 KB stacks,
  and a frame per level overflowed at about 380 levels. `TreeRemoval` is iterative, with its levels on the heap.
- **Descriptors.** An app's soft limit is 256 descriptors; one open per level left the whole tree there. It keeps at
  most 32 directories open (`defaultDescriptorBudget`), closing the shallowest open level when it goes deeper. Coming
  back up, a closed parent is reopened through its child's `..` (checked to be the same directory by device and inode:
  one call) or, failing that, one name at a time from the nearest open ancestor, resuming its listing after the entries
  it kept. The reopen through `..` is the choice that mattered: walking down from an open ancestor is quadratic.
- **Names.** `d_name` is read in place. `withUnsafePointer(to: entry.pointee.d_name)` copies the 1 KB name of every
  entry; the address is taken with `MemoryLayout<dirent>.offset(of: \.d_name)` instead.

It also clears what stops a delete on the way: locking flags and read-only modes.

A removal is priority-sensitive. It runs at `.utility`, behind anything queued, which is right in the background and
wrong when a person is waiting for it, as when the volume is full (section 7). `Removal.wait()` therefore queues an
empty block at the *waiter's* quality of service with `.enforceQoS`, which raises the queue and the removal already
running on it: measured, thread priority 20 to 31.
<!-- src: Disk/Sources/Disk/Staging.swift `Removal` (serial `.utility` queue; `wait()` with `.enforceQoS`; held descriptors) and Destination.swift `discard()`; Disk/ARCHITECTURE.md §2 paragraphs on `discard()` and `TreeRemoval` ("a path can be 512 directories deep … a frame per level overflowed at about 380", "at most 32 directories open (`defaultDescriptorBudget`: an app's soft limit is 256 descriptors", "reopened through its child's `..`", "`d_name` is read in place"); LESSONS.md "Disk as a whole, reviewed (2026-11-28, review 3)" (recursion overflow; `withUnsafePointer(to: entry.pointee.d_name)` copies the 1 KB name; "one call where walking down from an open ancestor is quadratic"); LESSONS.md "A child task can't be raised above its parent, and other priority traps" ("Disk's `Removal.wait()` does this", 20 → 31) -->

#### 3.5 Sweeping what a crash left

A process can end mid-extraction: a crash, a forced quit, a quit before a removal finishes. Its staging directory is
then orphaned, hidden, and as large as the work done. `Destination.sweepAbandoned(in: directory)` removes those, and its
rules are a list of things not to delete:

- Only names this file system's staging scheme made (`StagingName.parse`; the *rightmost* marker decides, since an
  archive's own name may contain `.partial-`).
- Only this Mac's (`HOST` matches), and only on a local volume (`MNT_LOCAL`): another Mac's work in progress on a shared
  volume is never touched.
- Only directories whose maker is gone: `sysctl(KERN_PROC_PID)` reports no such process, or a process that started at a
  different time (a reused PID). A live maker, this process included, or an unknown state keeps it.
- Only this user's, checked on the directory opened without following links: what was checked is what is removed.

The app calls it before staging in a directory, and for the folders its journal names at launch.
<!-- src: Disk/Sources/Disk/Staging.swift `sweepAbandoned(in:)` (doc comment and body); NativeArchives/Sources/NativeArchives/ArchiveExpansion.swift lines 60–62 (`Destination.sweepAbandoned(in: archive.removingLastComponent())`) and `keep`/`waitForRemovals`; Unwrap's launch sweep per the doc comment of `ArchiveExpansion.keep` ("the app's sweep at launch of folders its journal names") -->

### 4. Writing one file

Sections 1 to 3 arranged *which* thread does what. This section is what one thread does to one file.

#### 4.1 The files Disk reads and writes outside a destination

A few types handle the files a client names itself (the path is the caller's, links are followed as `open` follows them,
and the containment rules of section 2 do not apply):

- **`InputFile`** reads an archive's headers and blocks with positioned reads (`pread`): no file position is kept, so
  several tasks can read one file at once. It can also read a small file whole (keys, passwords), or map itself.
- **`MappedFile`** is a read-only `mmap` of an archive (`MAP_PRIVATE`), its bytes at a stable address for the object's
  life. `bytes` is a `RawSpan` borrowing the mapping; `buffer(_:)` is a checked range for work that outlives a borrow (a
  decode loop across `await`s).
- **`OutputFile`** is one file created at a path (`O_EXCL`, or truncated when replacing), written with positioned writes
  and closed with `close()`, which reports `close`'s error.
- **`PortableExecutable`** reads a Windows program's section table and resources, to find the archive inside a
  self-extractor: `overlayStart` (what follows the last section) and `rawDataResource(named:)`.

**Split archives.** `NumberedParts` is the naming rule for `NAME.001`, `NAME.002`, and so on: it finds the set, one
`stat` a part, and reports a part that cannot be asked about rather than stopping short in silence. `MappedParts` then
reads several mappings as one range, in place where a range lies in one part and copied only where it crosses, for the
readers of mappings; `InputFile(parts:)` does the same for readers that use `pread`, opening parts as they are read so
that a set of thousands fits under the descriptor limit. A single file pays one `nil` check.
<!-- src: Disk/Sources/Disk/InputFile.swift, Files.swift, PortableExecutable.swift, NumberedParts.swift, MappedParts.swift; Disk/ARCHITECTURE.md §2 "Outside a destination" and §10 "Split files" -->

Mapping an archive is where the volume matters. On APFS and HFS+ a mapped file that someone else truncates keeps its
bytes, cold pages too. On FAT and exFAT a read past the new end raises `SIGBUS` (675 of 676 pages, on an exFAT image).
So `MappedFile.init(path:)` maps the file itself on APFS and HFS+ and, elsewhere, maps a private copy made with
`fcopyfile` into an unlinked temporary file on the internal volume. From a cold exFAT image the copy and its first pass
take 94 ms for 256 MB against 137 ms of page faults on the file; cached, 131 against 12. A clone would cost nothing to
make but has its own page cache (1.5 s against 46 ms for a cached gigabyte), and FAT has none. A reader that can use
positioned reads instead asks `InputFile.mappingCanFault`, which is stricter: it also counts external disks and disk
images, where removing the media under a mapping faults.

**Read-ahead.** A reader of a cold mapping stalls on page faults as it goes: about 500 MB/s, whatever the drive gives.
`MappedFile.willNeed` asks the kernel to read a range in, with `fcntl(F_RDADVISE)` on the file's descriptor, which
starts the reads and returns (5 ms for 146 MB), rather than `madvise(MADV_WILLNEED)`, which on macOS returns only once
they are nearly done (53 ms). All readers of a mapping share one read-ahead (`readAhead(at:within:)`, or a `ReadAhead`
value for a sequential reader): the file is cut into stretches of 16 MiB, and a reader entering one asks for it, the
next, and three more, unless another reader already has. So 16 to 80 MiB are on the way wherever anyone reads, at one
call for each 64 MiB of archive, however many readers there are. The rule is a pure function, tested apart from the
advice. Expanding a stored ZIP of one 146 MB entry from a cold cache takes 0.04 s with it and 0.26 s without; warm runs
are unchanged.
<!-- src: Disk/ARCHITECTURE.md §2 "Outside a destination" (SIGBUS, 94/137, 131/12, 1.5 s/46 ms, mappingCanFault, stretches of 16 MiB); Disk/Sources/Disk/Files.swift `willNeed`, `readAhead(at:within:)`; Disk/RESULTS.md "2026-12-22: cold archives"; Unwrap/COMPARISONS.md "2026-12-22" (stored ZIP, one 146 MB entry: 0.263 → 0.040 s) -->

#### 4.2 How bytes are written

A file's data takes one of three routes, chosen by how the source delivers it:

| The source gives | Route | Copies |
|---|---|---|
| The whole file in one `output.write(span)` (the usual case) | `pwrite` straight from the source's memory | none |
| Several writes of a file up to 1 MiB | gathered in the writer's staging buffer, written as one | one |
| A larger file, or one of unknown size | streamed: each write goes out as it comes, or compressed a chunk at a time into the fork, 16 chunks per call | none |

Every write is a loop that retries short writes and `EINTR`:

```swift
// FileIO.writeFully
static func writeFully(_ descriptor: Int32, _ bytes: UnsafeRawPointer, count: Int, at offset: Int, path: PathRef) throws(DiskError) {
    var done = 0
    while done < count {
        let written = unsafe Sys.pwrite(descriptor, bytes + done, count - done, offset + done)
        if written < 0 {
            if errno == EINTR { continue }
            throw .system("write", path: path, code: VolumeSpace.code(errno, descriptor: descriptor, needed: count - done))
        }
        done += written
    }
}
```

It is `pwrite`, with an offset, not `write`: the file position is never used, so a file's pieces can be written from
different threads in any order without a shared cursor.

**Which write size?** We measure a 1 GB file written from memory by every method that might be faster:

| Method | Wall (ms), best / median | Instructions | Process syscalls |
|---|---|---|---|
| One `pwrite` | 118 / 156 | 520 M | 5 |
| 8 MiB `pwrite`s | 124 / 156 | 538 M | 132 |
| 8 MiB, `F_PREALLOCATE` | 128 / 156 | 526 M | 133 |
| 8 MiB, `F_NOCACHE` | 145 / 156 | 332 M | 133 |
| DispatchIO, 8 MiB | 122 / 156 | 551 M | 1,194 (1,702 mallocs) |
| `mmap` and copy | 210 / 280 | 3,032 M | 7 |

All the `pwrite` variants are bound by the same rate, about 6.9 GB/s into the page cache. `pwrite` is therefore the
choice (whole, or as the source streams it). `F_NOCACHE` saves 38% of the CPU at no gain in time but leaves the file out
of the page cache, so whoever opens the file next pays the read, and Disk does not use it. `F_PREALLOCATE`, DispatchIO,
and mapping gain nothing either. `fsync` is never called: extraction needs no durability barrier, and
`F_BARRIERFSYNC` orders writes for durability rather than making them faster. (Part I's ["1. From `write` to the drive"](#1-from-write-to-the-drive)
explains where a `write` that returned has put its data.)
<!-- src: Disk/RESULTS.md "2026-11-20: the package" §"macOS APIs for large files (probes: one 1 GB file from memory, p0 / p50 of 3)" (table and the two paragraphs after it: "About 6.9 GB/s at p50", "`F_NOCACHE` saves 38% of the CPU", "extraction needs no `fsync`"); Disk/ARCHITECTURE.md §5 "The client's side" (the three routes; "a batch of 16 chunks per call") -->

**One file's writes are serial.** APFS serializes writes to one file: two threads writing different ranges of one file
queue at its lock, and when they extend it out of order the cost is worse. A 1 GiB file in 1 MiB `pwrite`s takes 236 ms
on one thread, 323 on four, and 331 on eight when the pieces are written in any order; with the pieces taking turns in
order, 235, 246, and 253. Large files are therefore written in pieces that take turns (`PieceSource`,
`Planner.beginLargeFile`): plain pieces are `pwrite`s in order, a `Mutex` plus continuations passing the turn, while
*compression* of the pieces, which does not touch the file, runs in parallel on every writer. Through our extraction
tool on an M1 Max, a 1.06 GB output from a 716 MB `.zst` takes 197 ± 7.5 ms with the pieces in turn against 275 ± 40 ms
with them racing (`pzstd -dc > file`: 242 ± 5), and a 1 GB file in a tar 162 ± 5 against 266 ± 69 (one writer: 160 ± 4).
Different files still write in parallel; only one file's pieces take turns.
<!-- src: Disk/RESULTS.md "2026-11-27, later: a large file's plain pieces in order (M1 Max, idle)" (probe table 236/234/234/235, 323/270/377/246, 331/264/321/253; "Through `nunarchive -d`" table: 275 ± 40 → 197 ± 7.5, `pzstd` 242 ± 5; 266 ± 69 → 162 ± 5; "APFS serializes one file's writes … cost 40%"); Disk/ARCHITECTURE.md §5 "Large files in pieces". The probe and table are M1 Max, idle -->

#### 4.3 Explicit `close()`

A descriptor is closed where the code decides its use ends, never whenever its owner happens to be destroyed. Swift's
`deinit` makes it tempting to wrap a descriptor in a class and let ARC close it, and Disk does not, for three reasons.

- `close` can fail, and the failure matters. It is the last sign that data did not reach the disk (a full volume, a
  network volume's delayed write). A `deinit` cannot report it.
- A `deinit` runs when the last reference drops, which in a concurrent program is whenever, on whichever thread. A
  descriptor number reused by the kernel between a premature close and a late use is a bug that writes to the wrong
  file.
- It cannot be audited. If closing is a decision, then a missed close is a detectable bug.

The types that follow from that: `OwnedDescriptor` is `~Copyable` with a `consuming close()`, so closing twice or using
it after closing does not compile; a writer's file is an `OwnedDescriptor?` that is *taken* when closed.
`DescriptorSlot` holds a descriptor several threads read (the destination's): `close()` swaps in -1 atomically and
closes once, so a late reader gets `EBADF` and never a number the kernel has given another file. And `deinit` is an
audit: a descriptor still open when its owner goes was never closed on purpose, so `DescriptorAudit` counts it, names it
on standard error in debug builds, and closes it so that a shipped build does not leak.

The checks run with every test: a `.diskLifetimes` trait fails a test that drops a descriptor or leaves anything open
under its temporary directory when it is removed (`proc_pidinfo` lists what is open). The cost is 13 to 17 instructions
per file on the writers' paths (a load, a tag test, and a store for taking the `Optional`), with no calls.
<!-- src: Disk/ARCHITECTURE.md §9 "Descriptor lifetimes" (all of it, including "13–17 instructions per file on the writers' paths, no calls (RESULTS.md, 2026-11-23)"); AGENTS.md "Tests" ("Every suite that touches Disk carries `.diskLifetimes`") -->

#### 4.4 Compression written by Disk itself

Part I's ["5. Transparent compression"](#5-transparent-compression) explained what APFS does: a compressed file has `UF_COMPRESSED` set and its
content stored in the `com.apple.decmpfs` attribute (small files, inline) or in the resource fork (chunked, behind a
table). The kernel decompresses on read. What it does not do is compress on write to a file you create with `open`: a
program that wants a compressed file must write the *stored form* itself and set the flag. Apple's `aa extract`, `xip
--expand`, and `ditto --hfsCompression` do this; so does Disk, byte for byte.

The forms, as `Storage.compressed(StoragePolicy)` writes them:

| Form | Where | Chunks | When it pays |
|---|---|---|---|
| Inline | the `com.apple.decmpfs` attribute: a 16-byte header, then one 64 KiB chunk | one, if the attribute fits 3,584 bytes | stored bytes under 93% of the file's |
| Fork | `com.apple.ResourceFork`: a table of `chunks + 1` little-endian offsets, then each chunk compressed alone (or a raw marker and the bytes) | 64 KiB each | the fork under 93% (or, for `xip`, its 4 KiB blocks at most 4/5 of the file's) |

Whether a fork pays counts all of it: table, chunks, and, for zlib's Resource Manager layout (type 4), its 256-byte
header and 50-byte resource map (the kernel refuses a fork without the map: `EINVAL`). Whether to compress is decided on
the whole file; a file in memory that does not pay is written plain from memory, and a streamed one that does not is
read back from its fork and rewritten plain. The offsets are 32-bit, so a file is compressed only while its fork fits
(about 4 GiB less 320 KiB), on every path; larger files are written plain.

**Compressing in parallel.** The work is chunk-independent: each 64 KiB chunk compresses alone. Disk exploits that at
two levels. A *whole file* is compressed by its writer, on the writer's own thread (a CPU task on the cooperative pool),
*before* it takes a lane; the lane then sees only `openat`, an `fsetxattr` of the finished fork, an `fsetattrlist`, and
`close`. A *large file* is cut into pieces, and each piece's chunks compress in parallel across writers, in place over
the piece's own consumed input, and then take their turn at the fork. A large compressed file written whole is
compressed by one writer: a 1 GB LZBITMAP file takes 2.6 s (16,384 chunks at about 400 MB/s), so plan a large file you
hold in memory in pieces, as NativeAEA does.

**Which codec, and why.** Disk can write four: LZBITMAP, LZFSE, LZVN, and zlib, all of them BytesCompression's own
encoders in Swift (LZBITMAP, LZFSE, and LZVN byte for byte as Apple's Compression framework writes them). The choice is
not "the best ratio". We rank codecs by the *whole extraction*, because on 24 cores the extraction is bound by the file
system, and CPU saved on the encoder is not necessarily time saved. The first four columns are encoders on a 1/16 sample
of Xcode's files (8,000 files, 692 MB), each 64 KiB chunk alone; the last two are the whole archive:

| Setting | Saved | Encode CPU | Decode per core | Xcode 27.3 beta 2 `.aea`: extract | Space |
|---|---:|---:|---:|---:|---:|
| none | 0% | | | 5.03 s | 10.73 GB |
| LZBITMAP | 67.0% | 1.64 s | 4,535 MB/s | 7.39 s | 4.22 GB |
| LZFSE | 70.2% | 3.07 s | 1,718 MB/s | 7.60 s | 3.94 GB |
| zlib 6 | 71.1% | 4.94 s | 1,089 MB/s | 8.50 s | 3.86 GB |
| zlib 9 | 71.3% | 11.45 s | 1,096 MB/s | 11.54 s | 3.86 GB |
| LZVN | 63.6% | 4.79 s | 1,820 MB/s | 8.50 s | 4.25 GB |

LZVN is beaten on both counts by LZFSE, and zlib 2 to 4 by LZFSE; zlib 7 to 9 save 0.1 to 0.2 points more than 6 for 1.2
to 2.3 times its CPU. On 24 cores LZFSE's extra CPU costs 0.2 to 0.5 s for 0.26 to 0.28 GB; zlib 6 saves another 0.05 to
0.08 GB for 0.9 s and reads back 40% slower than LZFSE (reading Xcode back: 5.2 s against 3.7 s). So the choices offered
are `none`, `lzbitmap`, `lzfse`, `zlib`, fastest to smallest, and the default for Apple archives is `archived`: what `aa
extract` and `xip --expand` would have written, so that results match. On the `.xip`, LZBITMAP also extracts faster and
smaller than the archive's own LZVN forks (9.30 against 9.57 s, 3.90 against 4.04 GB).

The rules `aa` and `xip` follow are encoded as `StoragePolicy` values: `.appleArchive` (LZBITMAP, inline allowed, fork
under 93%), `.xipExpand` (LZVN forks only, skipping files of 16 KiB or less and PNGs, a fork whose 4 KiB blocks are at
most 4/5 of the file's), and so on. They are tested byte for byte: a test writes 60-odd files (20 B to 300 KB, text and
random, short last chunks) with `aa extract` and with Disk, and every LZBITMAP file's stored attribute and fork equal
`aa`'s.
<!-- src: Disk/ARCHITECTURE.md §4 "APFS compression" (forms, 93% and 4/5 rules, 32-bit limit "about 4 GiB less 320 KiB", `StoragePolicy` table) and §5 "Large files in pieces"; Disk/RESULTS.md "2026-11-20: the package" §"macOS APIs for large files" ("A large compressed file written whole is compressed by one writer: 1 GB of LZBITMAP 2.6 s (16,384 chunks at about 400 MB/s)") and §"APFS compression" (`compressesAsAaExtractDoes`); NativeAEA/RESULTS.md "2026-12-05 (later still): choosing how extracted files are stored" (both tables; "LZVN is beaten on both counts"; "zlib 7–9 save 0.1–0.2 points more than 6 for 1.2–2.3x its CPU"; "On 24 cores the extraction is bound by the file system, so LZFSE's extra CPU costs 0.2–0.5 s for 0.26–0.28 GB; zlib 6 saves another 0.05–0.08 GB for 0.9 s and reads back 40% slower than LZFSE"; "9.30 against 9.57 s, 3.90 against 4.04 GB"); LESSONS.md "APFS compression's codecs, chosen (2026-12-05)" ("Rank codecs by the whole extraction, not the encoder") -->

Disk's decoders also run the other way: `ForkUnpacker` reads a fork back through its table when a streamed file turns
out not to pay, and one more trap deserves a line. A resource fork set on an already-compressed file by a *later* pass
(an AppleDouble `._` file from a ZIP carries one) makes the kernel decompress the file (data intact, `UF_COMPRESSED`
gone), so the report counts such a file plain, and the flags put back do not claim compression.
<!-- src: Disk/ARCHITECTURE.md §3 (end: "A resource fork among a compressed file's attributes … makes the kernel decompress the file") and §4 (`ForkUnpacker`); LESSONS.md "Disk as a whole, reviewed" ("setting `com.apple.ResourceFork` on an APFS-compressed file decompresses it") -->

### 5. Lanes: how many threads touch the file system

Part I's ["3. Making many files"](#3-making-many-files) measured that APFS creation scales to a handful of threads and then gets *slower*: past
the peak, the extra threads only add contention inside the file system. Disk's design response is to separate the thread
count that is good for the CPU (many) from the one that is good for the file system (few), and to make sure neither
starves the other.

#### 5.1 Why a limit on a thread pool isn't enough

The obvious design keeps writers as tasks on Swift's cooperative pool and lets a counting permit limit how many are
inside a file system call at once. It works, but leaves the file system idle for stretches while the cores are busy. The
cause is how the cooperative pool works ([the concurrency guide](../Bytes/CONCURRENCY.md) covers it): the pool has one
thread per core, and the *decoders* are tasks on that same pool. A writer handed a permit is resumed, which means it
needs a pool thread, and with every core busy decoding there is none to give. The permit sits in a suspended writer and
the file system waits for a decoder to finish.

The fix is to take the file system calls off the pool altogether. File system calls block their thread in the kernel
(they are not `async`); they belong on threads that nothing else needs. **`FileSystemLanes`** runs a writer's calls as
jobs on global dispatch queues' threads, at most `fileSystemWidth` at once, while the writer `await`s the result. A
**lane** is a drain of the lanes' job queue: submitting work starts a lane while fewer than `width` are running, at the
quality of service of the task that submitted it, and a lane ends when the queue is empty. Dispatch's pool of threads
grows while its threads block in the kernel and reuses them afterward.

<!-- viz: disk-b-lanes -->
Four writers and two lanes (width 2). A writer's time is decoding and compressing (CPU, on the pool), waiting for a
lane, or in a lane (system calls). In the table, "lane" is a writer's job running on a lane. The point is that decode
and compress overlap other files' system calls, and the file system never sees more than two threads. The figure walks
the same idea with four writers and a gate in front of two lanes: A and B take the lanes, C and then D wait for one
(awaiting a continuation, no thread blocked) while others decode:

| Time → | t1 | t2 | t3 | t4 | t5 | t6 | t7 | t8 |
|---|---|---|---|---|---|---|---|---|
| Writer A | compress | lane | decode | decode | compress | lane | decode | decode |
| Writer B | compress | lane | decode | compress | lane | decode | decode | compress |
| Writer C | compress | wait | lane | decode | decode | compress | lane | decode |
| Writer D | decode | decode | compress | lane | decode | compress | lane | decode |
| Lanes busy | 0 | 2 | 1 | 1 | 1 | 1 | 2 | 0 |
<!-- /viz -->
<!-- src: schematic of the design in Disk/ARCHITECTURE.md §5 "File system lanes" (the pool-starvation problem and the lanes' fix); the cells are an illustration, not a trace -->

What lanes buy over permits, on Xcode 27.3 beta 2's `.aea`, interleaved, medians of 5 rounds, M3 Ultra:

| Extraction | With permits | Lanes, width 6 | Lanes, width 5 (the default) |
|---|---|---|---|
| APFS-compressed, no quarantine | 7.97 s, 33.8 s system | 7.57 s, 31.1 s | **7.50 s**, 26.8 s |
| Plain | 5.30 s, 20.9 s | 5.15 s, 21.1 s | **5.03 s**, 18.1 s |
| Quarantined | 9.22 s, 40.8 s | 8.61 s, 37.5 s | **8.50 s**, 31.9 s |

System calls are 0.68 million against 1.04 million (0.88 against 1.30 million quarantined), and the extracted trees are
byte-identical. Against xaea, another extractor for `.aea`, the compressed extraction takes 7.50 s against 9.87 s, and
the plain one 5.03 s against 5.21 s.
<!-- src: Disk/RESULTS.md "2026-12-05: file system lanes, prepared files, quarantine at creation (M3 Ultra, idle)" (first table; "System calls 1.04 M → 0.68 M (1.30 M → 0.88 M quarantined). Manifests byte-identical"); NativeAEA/RESULTS.md "2026-12-05 (later): faster than xaea everywhere" table (xaea 9.87 s / 5.21 s; now 7.50 s / 5.03 s; "24% faster", "3% faster") -->

#### 5.2 A lane costs nothing to start, and no allocation per job

Two measurements shaped the implementation.

*Threads of the extraction's own are too slow to start.* Dedicated lane threads (each blocked on a semaphore between
jobs) are 2% faster on large compressed extractions (7.44 against 7.60 s, 8.34 against 8.52 s quarantined; plain equal),
but cost a one-file extraction 40% (141 to 145 µs against 100 to 104), because making a thread is dear next to making
one file. So lanes use Dispatch's threads, which are reused, and the first four jobs of an extraction run on the
*calling* thread: a one-file extraction then costs 101 to 107 µs, the same as with no lanes at all.

*A closure per job allocates.* A job queued as an escaping closure costs its context, the wrapper that resumes the
submitter, a reabstraction box in a generic queue, and a `_Block_copy` per `DispatchQueue.async`: 2,004 allocations per
1,000 jobs. `withoutActuallyEscaping` with an async body is worse (3,015). Disk's lane jobs carry their values in a
reused `LaneJob` node (224 bytes: 160 for the call, 64 for the result) from a free list under the lanes' `Mutex`, call
through a capture-free body (`any LaneCallable.Type`), and the submitter waits on an `UnsafeContinuation`. A lane is
started with `dispatch_async_f`, which Swift marks unavailable and the code declares with `@_extern(c, "dispatch_async_f")`
(a direct C call, no symbol lookup), so no block is copied either. (On Linux, where a `DispatchQueue` is a Swift object
and not the C queue, a lane start is a block of two allocations; a job still allocates nothing.)
That is about 5 allocations per thousand jobs instead of 2,004, and a disassembly of the functions that run, submit,
drain, and perform a job shows no call to `swift_allocObject`, `_Block_copy`, or `swift_task_create` (`xcrun objdump -d`
on the binary is enough to check). Dispatch's four system calls per job remain; persistent parked lanes would trade them
for semaphore traps.

With this and the writer sizing in section 1, extracting 20,000 small files takes about 100 to 600 allocations in all,
against 4,300 to 6,400 with a closure per job and writers started outright.
<!-- src: Disk/RESULTS.md "2026-12-05" bullet "`FileSystemLanes`" ("Dedicated threads … 2% faster … 7.44 against 7.60 s, 8.34 against 8.52 s … cost a one-file extraction 40% (141–145 against 100–104 µs); dispatch lanes with the first 4 jobs run on the caller: 101–107 µs. Kept: dispatch") and "2026-12-11 malloc round" bullet "Lane jobs without allocations" (224 bytes: 160 + 64; `dispatch_async_f` was found with `dlsym` then, and is declared with `@_extern(c)` now: Disk/Sources/Disk/Lanes.swift `dispatchAsyncF`; "Persistent parked lanes not adopted (they trade Dispatch's 4 syscalls per job for semaphore traps)"); LESSONS.md "Mallocs and system calls toward zero" ("per 1,000 jobs 2,004 mallocs; `withoutActuallyEscaping` with an async body 3,015 …; ~5 … ~2"; "Disk's 20,000-file rows went ~4,300–6,400 → ~100–600 mallocs"); Disk/Sources/Disk/Lanes.swift (doc comment of `FileSystemLanes`) -->

A lane job's rules follow from where it runs: it never waits for anything but the file system, and nothing is submitted
once the writers are done. In debug builds a job carries its submitter's injected faults and descriptor audit, which are
task-locals a lane's thread does not have.

#### 5.3 The width, and the measurements behind it

The width is `min(5, max(2, P/4))` where P is the performance-core count: 5 on the M3 Ultra's 24, 2 on an M1 Max's 8.
Two sets of measurements show where it comes from, and lanes change the answer.

With a permit around each call instead of lanes, on 20,000 files of 1 to 8 KB, 24 writers, M3 Ultra:

| Width | 1 | 2 | 4 | 6 | 8 | 12 | 16 |
|---|---|---|---|---|---|---|---|
| Wall (ms) | 1,491 | 848 | 526 | **499** | 522 | 618 | 612 |
| CPU (s) | 1.55 | 1.76 | 2.07 | 2.83 | 3.57 | 4.62 | 5.47 |

and for an Xcode-like tree (5,000 files, 510 MB, LZBITMAP: compression is the CPU work): 518, 372, **337**, 362, 375 ms
at widths 2, 4, 6, 8, 12, against 2.24, 2.59, 2.95, 3.53, 4.19 s of CPU. The real Xcode takes 11.2 s at width 4, 9.9 at
6, 10.5 at 8, and 11.3 at 12. In every case the same shape: wall time falls to a peak, and past the peak CPU
time grows faster than wall time falls, which is contention inside APFS.

With lanes, the best width is lower. System time grows with every lane, and the lanes' threads do nothing else:

<!-- viz: disk-b-width -->
Xcode 27.3 beta 2 `.aea`, M3 Ultra, idle, interleaved. Wall seconds, with system CPU seconds in parentheses:

| Width | Plain | Compressed | Quarantined |
|---:|---|---|---|
| 2 | 6.33 (12.6) | 9.80 (18.3) | |
| 3 | 5.37 (14.2) | 8.38 (20.8) | 9.44 (24.5) |
| 4 | 4.95 to 5.03 (15.8) | 7.62 (23.5) | 8.31 (27.7) |
| **5** | **4.99 (18.0)** | **7.36 to 7.41 (26.8)** | **8.17 (31.5)** |
| 6 | 5.22 (21.1) | 7.51 (31.1) | 8.16 (37.2) |
| 8 | 5.52 (26.5) | 7.97 (39.1) | |
| 10 | 6.04 (31.3) | 8.69 (47.1) | |
| 12 | 6.52 (36.1) | | |
<!-- /viz -->
<!-- src: Disk/RESULTS.md "2026-12-05: file system lanes, prepared files, quarantine at creation (M3 Ultra, idle)" bullet "**Width**" (the table, exactly) -->

Five is fastest or equal to it plain, compressed, and quarantined, and each lane past it spends roughly 3 to 4 more
seconds of system time (plain 18.0 s at 5, 21.1 at 6, 26.5 at 8; compressed 26.8, 31.1, 39.1). The default is one
cluster's performance cores, at most half of them all, clamped to 2 through 5: 5 here, and 4 on an M1 Max, where an SDK's
6,649 entries take 4 to 23% less time than at 2 (`Disk/RESULTS.md`, 2026-12-26). Other machines aren't measured, so
`fileSystemWidth` is a setting.

The permit tables show the other half: writers are not limited by the width. With the width at 6, writers of 1, 2,
4, 8, 16, 24, 32 took 1,555, 890, 479, 520, 485, 499, and 493 ms for 20,000 small files: small files need no more than
four writers in the kernel, and "more writers than the width only help when there is CPU work" (decoding, compressing).
That is the point of the separation.

The post passes have a width of their own, because they run with the machine to themselves and have no decoders to
leave cores for. Threads of their own (no Disk code) doing `linkat`, file creation, and `mkdirat` all peak at **6**, the
performance cores of one L2 cluster on the M3 Ultra, and fall at 7 (links 12.7 to 13.0 K a second at 6 against 8.6 to
8.8 K at 7; creation 111 to 114 K against 97 to 101 K). The Xcode RC `.xip`'s hard-link pass took 3.0 to 3.1 s at 5
workers and 2.8 s at 6, then 3.3 to 3.7 s at 7. The writers' lanes stay at 5, where decoders compete for the cores (an
SDK tarball took 163 to 181 ms at 5 lanes and 179 to 206 ms at 6). So `passWidth` defaults to the cores of one cluster
(`hw.perflevel0.cpusperl2`, at least 2); that a cluster is the limit is inferred from this one machine.
<!-- src: Disk/RESULTS.md "2026-12-18: the passes' claims spread, and a width of their own" (the thread table; "The `.xip`'s pass, spread: width 3 4.5–4.8 s, 4 3.6 s, 5 3.0–3.1 s, **6 2.8 s**, 7 3.3–3.7 s"; "SDK tar.gz 163–181 ms at 5, 179–206 at 6"); Disk/Sources/Disk/Progress.swift `DiskDefaults.passWidth` doc comment -->
<!-- src: Disk/RESULTS.md "2026-11-20: the package" §"Writers and the file-system width (`syscalls` baseline, p50 of 3, under load)" (both tables; "Writers at width min(6, writers): 1: 1,555 ms; 2: 890; 4: 479; 8: 520; 16: 485; 24: 499; 32: 493"; "more writers than the width only help when there's CPU work"; "Both agree with NativeAEA on Xcode (width 4: 11.2 s, 6: 9.9 s, 8: 10.5 s, 12: 11.3 s)"); Disk/Sources/Disk/Progress.swift `DiskDefaults.fileSystemWidth` doc comment (5 "the fastest or equal to it plain, compressed, and quarantined"; "Other machines aren't measured"); NativeAEA/XIP-REPORT.md (width table for xip) -->

#### 5.4 Prepared files: one lane job for sixteen small files

A lane job has a fixed cost: the submit, the wake, the continuation, and Dispatch's four system calls. For a 2 KB file
that overhead exceeds the file's own four system calls. **Prepared files** amortize it. A whole file of up to a batch (1
MiB) is compressed *on the writer* and copied, with its path, into the writer's arena. Up to 16 files or 512 KiB are
then made together in one lane job (create, write, attributes, close each). The writer makes them when it holds as many
as it keeps, when the queue has no job ready, and before any job that isn't prepared (which might wait).

Bigger batches don't pay: batches of 64 files save about 3,000 of 84,000 system calls on 20,000 files, but make
single-writer extraction 8 to 10% slower. So the defaults are 16 files and 512 KiB.

Batching has a trap: **whoever batches work must let a waiter take the batch.** A writer holds a
prepared file while its source writes another (which may wait for anything). If the *planner* is waiting for that held
file (a replacement of the same name) while the writer's source is waiting on the planner, nothing can run: with one
writer, a certain deadlock. So, while a prepared file's source writes, the files held are *offered*
(`PreparedOffers`): a waiter sets the waited bit on the job (section 2.4), then looks at the offers, and takes the batch
and makes it on a lane itself. A writer offers only if none of its files has the bit set, under the offers' lock, so one
of the two always sees the other.
<!-- src: Disk/ARCHITECTURE.md §5 "Prepared files" (16 files or 512 KiB; "while a prepared file's source writes … the files held are offered"); Disk/RESULTS.md "2026-12-05" bullet "Small files in batches" ("a deadlock the review found: 12 of 12 with one writer") and "2026-12-11 malloc round" ("Prepared batches of 64 files saved ~3,000 of 84,000 syscalls … single-writer extraction was 8–10% slower in two loaded runs: defaults kept at 16 files / 512 KiB"); LESSONS.md "Against xaea, second pass" ("Whoever batches work must let a waiter take the batch") -->

#### 5.5 The queue between the planner and the writers

`JobQueue` is two rings: a ring of jobs and a ring of path bytes. The planner's path is copied in by `push` and out by
`pop`, into the writer's NUL-terminated buffer. Jobs leave in order, so the path ring's tail is always the oldest path,
and nothing is allocated per job; the job ring itself is allocated uninitialized so its pages are touched only as far as
jobs fill it (16,384 slots initialized cost 8 M instructions).

The part that matters is the wake-up. A planner waiting for room is not woken by every `pop`; it is woken at a
**low-water mark**, once the queue is down to half its jobs and half its path bytes (an empty queue always is), and it
then refills the queue in one run. For 20,000 small files that is 1 wait instead of about 2,000 (1,990 to 1 in the
24-writer row), and a 64-job queue behaves like the default one.
<!-- src: Disk/ARCHITECTURE.md §5 "The queue (`JobQueue`)" ("a ring of jobs plus a ring of path bytes … woken at a low-water mark … 1 wait instead of about 2,000"); Disk/RESULTS.md "2026-11-20 (follow-ups)" §4 (initializing 16,384 slots "was the 8 M instructions") and §5 (table "24 writers (default queue, 16,384 jobs) | 1,990 → 1") as cited by Bytes/OPTIMIZATION.md lines 8093–8099 -->

#### 5.6 Priority

Everything here assumes the threads run at the priority the user expects. A GUI app doing work with no frontmost window
runs it at background QoS (App Nap): every thread at priority 4 on the efficiency cores. An app that does nothing about
it takes more than 83 s for Xcode's `.xip` against the command-line tool's 11. The app therefore starts the work at
`.userInitiated` and holds `ProcessInfo.beginActivity` while it runs. Lanes inherit it: each starts at the quality of
service of the task that submitted the job. A task group's child cannot be raised above its parent, so `withPriority`
escalates the *calling* task instead (SE-0462), which is worth about 0.3 s on Xcode's `.aea`.
<!-- src: LESSONS.md "The Disk package and the Nunarchiver app (2026-11-20)" (first bullet: "Xcode's xip in Nunarchiver was past 83 s against the CLI's 11 … `ProcessInfo.beginActivity`") and "A child task can't be raised above its parent, and other priority traps" (SE-0462 escalation; "Raising the priority was worth ~0.3 s of the tool's ~1.6 s gap"); Disk/Sources/Disk/Lanes.swift doc comment ("at the quality of service of the task that started it") -->

#### 5.7 One pool of slots per container

Everything above is one extraction. Unwrap expands several archives at once, and lanes alone don't cover that: each
extraction's five lanes are the file system's best width, so two extractions on one volume are ten threads creating
files. Nothing in the process shows the contention, because it is inside APFS. A lone Xcode archive leaves two thirds of
the cores and most of its lanes idle and its lane queue barely backs up, yet a second one beside it on the same volume
gains nothing (two together take as long as two in turn), and four together take 1.65 times as long as in turn.

Disk's answer is **`VolumeSlots`**: every running lane holds one slot of a process-wide pool, one pool per APFS
container (`/` and the Data volume share a container; other file systems are keyed by `fsid`), `max(fileSystemWidth + 1,
passWidth)` wide (the extra one leaves a small archive a slot beside a large one). A lone extraction runs as before,
because its own width is below the pool's. Several share the slots, and the pool is fair by age: a released slot goes to
the oldest waiting extraction, and a lane that has run 64 jobs hands its slot over only to an *older* extraction that
waits (queuing its own lanes behind it first), never a younger one, so an extraction started later runs in the slots
earlier ones leave and does not slow them. The pool's lock nests inside the lanes' lock, and a failed acquire and
joining the queue are one step, so a release cannot slip between them. It also keeps **backlog time**, how long jobs on
the container waited for a lane, which the layer above reads to decide whether another archive can start; that policy is
NativeArchives', and Disk only reports the time.

On the M3 Ultra, four Xcode archives together take 44.7 s with the pool against 64.3 s without it, and 38.9 s in turn. A
lone extraction pays for the pool with one `fstatfs` and 2.5% more instructions on a one-file extraction (162 to 174 µs,
inside that measurement's 10% noise), and 20,000 small files go from 508 to 464 ms.
<!-- src: Disk/Sources/Disk/VolumeSlots.swift (type doc comment; `shared(for:)`); Disk/Sources/Disk/Lanes.swift `submit`, `drain`; Disk/ARCHITECTURE.md "Slots shared across extractions (`VolumeSlots`)" (width `max(fileSystemWidth + 1, passWidth)`); Disk/RESULTS.md "2026-12-19, later: `VolumeSlots`"; LESSONS.md "Many expansions at once: what the process can and can't see (2026-12-19)" -->

The slot pool is only part of the answer. Running many-file archives in turn costs about the same in total (40.1 s
against 38.9 s) and delivers the first result at a quarter of the time, so the app admits archives by what they hold
(their entry counts) and by their stage, and lets archives of a few large files run together.

The pool also learns how fast its container is, from the writes extractions make anyway: it times the writes of 1 MiB
and more, takes bytes over the time at least one was in flight for each GiB, and keeps the better of the last two rates.
`Destination.storage` offers the figure to whoever chooses how many decoders to run, since the useful number is the rate
of the disk over one core's decoding rate. Nothing is written just to measure, so a process's first GiB to a volume goes
without.
<!-- src: Disk/Sources/Disk/WriteRate.swift (`WriteRateMeter`, `Destination.storage`); Disk/ARCHITECTURE.md §7 ("A container's speed is found from the writes extractions make"); LESSONS.md "Decoder counts from what takes the output (2026-12-21)" -->

### 6. Metadata after the data

A file is not finished when its bytes are written. It needs a mode, times, owner, BSD flags, extended attributes, an
ACL, and a quarantine. Part I's ["4. Metadata"](#4-metadata) is the reference for what each is and where APFS keeps it. This section is
the *order* and the *call count*, which is where the cost is.

#### 6.1 One call for the common case

For one file, the sequence is:

| Step | Call | Why here |
|---|---|---|
| Create | `openat(…, (mode & 0777) \| 0600)` | Owner-writable: `fsetxattr` checks the file's mode, not the descriptor's |
| Contents | `pwrite`, or `fsetxattr` of the fork and `com.apple.decmpfs` | |
| Quarantine | `fsetxattr(com.apple.quarantine)` | |
| Everything else | one `fsetattrlist`: creation, modification, and access times, owner, group, mode, flags | One call instead of up to four |
| Close | `close` | |

The one `fsetattrlist` exists because of a trap in the flags. `fchflags(UF_COMPRESSED)` sets the modification time to
now, and locking flags (`UF_IMMUTABLE`) stop later calls, so with separate calls the order would have to be flags, then
times, then locking flags. A single `fsetattrlist` with `ATTR_CMN_MODTIME | ATTR_CMN_ACCESSMASK | ATTR_CMN_FLAGS` keeps
the times given, with `UF_COMPRESSED` and with `UF_IMMUTABLE`. A compressed file with times therefore costs `openat`,
fork, header, attributes, `close`; a plain file with times, `openat`, `pwrite`, attributes, `close`. The call is skipped
when nothing differs from what `open` made.

One special case: when flags are all there is to set (every file of Xcode's `.aea`: compressed, no times, mode change,
or owner), `fchflags` is used instead: 62,000 kernel instructions less than `fsetattrlist` with only `ATTR_CMN_FLAGS`,
and with no times to keep, the new modification time is the one `open` gave anyway.

The raw-call probe (one thread, 2,000 files, mode, flags, and times set): `fchmod` + `fchflags` + `fsetattrlist` took
173 ms, 12,000 process system calls, 2.48 G instructions; one `fsetattrlist`, 159 ms (-8%), 8,005 calls, 2.14 G (-14%).

<!-- viz: disk-b-syscalls -->
The system calls of one file, by design, counted through Disk's own wrapper:

| File | Calls | Which |
|---|---:|---|
| Plain, with times and mode | 4 | `openat`, `pwrite`, `fsetattrlist`, `close` |
| Plain, nothing to change | 3 | `openat`, `pwrite`, `close` |
| Compressed, inline | 4 to 5 | `openat`, `fsetxattr` (decmpfs), `fsetattrlist`, `close` |
| Compressed, fork | 5 to 6 | `openat`, `fsetxattr` fork (one per 16 chunks), `fsetxattr` header, `fsetattrlist`, `close` |
| + quarantine | +1 | `fsetxattr` |
| Three extended attributes | 10 | writer: `openat`, `pwrite`, `close`; after: `openat`, 3 `fsetxattr`, `fstat`, `fsetattrlist`, `close` |
| Hard link | 1 | `linkat` |
| A writer with separate calls, compressed | 6 to 8 | `open`, fork, header, [quarantine], `fchflags`, `fsetattrlist`, [`fchmod`], `close` |
<!-- /viz -->
<!-- src: Disk/RESULTS.md "2026-11-20: the package" §"Calls per entry (`Disk syscalls`, exact, from the `syscalls` baseline)" (table; "Against NativeAEA's writer … 6–8"; "raw-call probe … 173 ms (p0), 12,000 process syscalls, 2.48 G instructions; one `fsetattrlist` 159 ms (−8%), 8,005 syscalls, 2.14 G (−14%)") ; Disk/ARCHITECTURE.md §3 "Metadata, in order" (the table, `fchflags` "62,000 kernel instructions less", "keeps the times given") ; counts of calls, not times -->

The per-file counts are the right metric for this work: a small file costs about a million instructions, almost all of
them the kernel's (the next section's tables say so), and Part I's ["7. Seeing file-system work"](#7-seeing-file-system-work) shows how to count them
(a System Trace).

#### 6.2 Deferred metadata

Some metadata cannot be set while the writer holds the file, and some must not be. Files with extended attributes or an
ACL (`attachments: true`) and hard-link targets with locking flags are written owner-writable with only `UF_COMPRESSED`
set. A pass after the writers applies the blobs, then the rest in one call, so their times are set *after* the flags and
the xattrs that would otherwise change them. That pass reopens each file by path and checks it is the file its writer
made (section 2.5). Three details matter:

- `fsetxattr` on a file whose mode denies the owner write fails, so files are created owner-writable and given their
  archive mode in the final call. A mode-0200 file still takes `fsetxattr` through an `O_WRONLY` descriptor; mode 0000
  needs read lent by path.
- A resource fork among a compressed file's attributes makes the kernel decompress the file, as section 4.4 said.
- `com.apple.decmpfs` is invisible to `fgetxattr` unless `XATTR_SHOWCOMPRESSION` is set, and an inline file's value is
  longer than its 16-byte header: reading the header into 16 bytes works from the kernel's cache and fails with `ERANGE`
  about once in 300 runs, so Disk reads the whole value on `ERANGE`.

Owners are set only as root and when asked, `SF_` flags only as root, setuid, setgid, and sticky stripped unless kept,
and devices refused unless allowed: a tool run by a user never makes a file that user could not have made.
<!-- src: Disk/ARCHITECTURE.md §3 (paragraphs after the table: "Files with extended attributes or an ACL … are left owner-writable with only `UF_COMPRESSED` set"; "Policies (`DestinationOptions`)"; "A resource fork among a compressed file's attributes"); LESSONS.md "Disk as a whole, reviewed (2026-11-28, review 3)" ("A mode-0200 file still takes `fsetxattr` through an `O_WRONLY` descriptor; mode 0000 needs read lent by path", "`com.apple.decmpfs` is invisible to `fgetxattr` without `XATTR_SHOWCOMPRESSION`") and "Allocations and system calls in Disk and the parallel sources" ("`fgetxattr` into a buffer smaller than the value may work, until it doesn't … once in 300"); Disk/RESULTS.md "2026-11-28, allocations and system calls" last paragraph (the 1-in-300 flake) -->

#### 6.3 Quarantine, copied from the archive

When Gatekeeper sees an item with `com.apple.quarantine`, it checks it before the first open. Archive Utility copies the
archive's own quarantine value to everything it extracts, so a file from a downloaded zip is checked when opened. Disk
does the same: `Quarantine(copyingFrom: archivePath)` reads the archive's value (`getxattr`, up to 1,024 bytes), and
each file gets it with one `fsetxattr` on the open descriptor. The extraction's value wins over one the archive itself
carries.

What matters is *where* it is written. In the writers it is one call on a file already open. In a separate walk
afterwards it doubles an 8,060-entry archive's time in the app. And for directories, which the planner makes, a call by
name would have to be resolved through a path that something could have renamed. So a directory the planner makes is
quarantined right away with one `setxattr` on `/.vol/DEVICE/INODE/relative/path` and `XATTR_NOFOLLOW_ANY`: the
destination is named by its device and inode (taken with `fstat` when the planner starts), the rest by the entry's
checked path, so no link is followed and a rename of the destination changes nothing. 4.3 million attempts to redirect
it with a concurrent rename landed none elsewhere. The first such call that fails (a volume without `/.vol`, a refused
attribute) turns it off, and the directories' own pass is the fallback.

What it costs: the quarantine is one more call per entry, and measured 13 to 17% (NativeAEA: 15% on Xcode): 568 and 576
ms against 508 and 486 ms for 20,000 small files, and 8.50 against 7.50 s on Xcode's compressed `.aea`. It is on only
when the source has a quarantine to give.
<!-- src: Disk/Sources/Disk/Metadata.swift `Quarantine` (`init?(copyingFrom:)` getxattr 1,024 bytes; `apply(_:)` fsetxattr; `apply(path:)` setxattr with `XATTR_NOFOLLOW_ANY`); Disk/ARCHITECTURE.md §2 bullet "Metadata by path" (`/.vol/DEV/INO/RELATIVE`) and §3 policies; Disk/RESULTS.md "2026-12-05" bullet "Directories quarantined at creation" ("4.3 million attempts to redirect it with a concurrent rename landed none elsewhere") and "2026-11-20: the package" §"Options, interleaved" (568 / 576 ms against 508 / 486; "The quarantine costs 13–17%"); LESSONS.md "The Disk package and the Nunarchiver app" ("A quarantine belongs in the writers, not in a walk afterwards … doubled an 8,060-entry archive's time in the app"); NativeAEA/RESULTS.md (8.50 s quarantined vs 7.50 s) -->

#### 6.4 The post passes, in order

After the queue drains, `Planner.finish()` runs the work that depends on files existing, in an order that is a
dependency order, each timed as an `ExtractionPhase`:

1. Links that leave the destination are struck first (checked against the whole plan, section 2.5), and attachments recorded
   before their file was planned (a tar's `._NAME` ahead of `NAME`, or the `._l` of a hard link `l`) are matched to the
   file planned there since.
2. **File copies** (RAR's), before the hard links so a link to a copy links the copy.
3. **Hard links**, one `linkat` each, only to a file the plan wrote. A link the volume refuses (`ENOTSUP` on exFAT and
   FAT, `EMLINK`) becomes a copy, made after the deferred pass.
4. **Special files** (FIFOs and devices), then **symbolic links**, then hard links *to* symbolic links.
5. The **deferred pass**: attachments, then the final metadata call (section 6.2).
6. **Refused links' copies**, after the deferred pass so their targets are finished.
7. **Directories**: mode, times, flags, and attachments last of all, **deepest first, each depth in parallel**.

Why directories last and deepest first: creating, removing, or renaming an entry changes its parent's modification time,
so a directory's time set before its children are made is overwritten by the first child. Setting them after the
content, from the leaves upward, means no later call disturbs a directory already done. A directory made earlier as a
file's parent, or one that was there already, has the mode its `mkdir` gave it, so a directory the archive lists later
(or lists at all) gets the entry's mode whoever made it. A read-only directory the user already had is lent its owner's
read, write, and search bits (0700) for the entries that go in it, and gets its own mode back at the end, after a
failure too.

A directory that needs only attributes costs one `setattrlistat(root, "path/", FSOPT_NOFOLLOW | FSOPT_NOFOLLOW_ANY |
…)` instead of `openat`, `fsetattrlist`, and `close`. The trailing `/` matters: `FSOPT_NOFOLLOW_ANY |
FSOPT_RESOLVE_BENEATH` accept any non-link, including a hard link to a file outside the destination swapped in at a
directory's name, and the slash makes the call resolve only a directory.

Each pass runs on `passWidth` workers (six here) that **claim** items, checking for cancellation and a stop before each
(`forEachClaimed`, so a slow call, a copy, holds up no one), and the claims are **spread**: claim `k` is item
`(k % workers) * stride + k / workers`, so the workers start `stride` items apart and stay apart. Claimed in plain
order they all work on neighbouring items, and neighbours share files and folders. The Xcode `.xip`'s 26,164 links are
in archive order, not path order: 65.7% name the same file as the link before (up to 116 links to one file, from sibling
SDKs) and the next file's links go into the same folders. Claimed in order, the pass took 5.9 to 6.3 s; spread, 3.2 s;
spread over six workers, 2.8 s. Grouping each file's links on one worker gained nothing more, so the pass claims items,
not runs: no scan, no array. A new test runs widths 1 to 7 over 13 links and 7 timed folders, because a miscounted slot
count (items silently skipped) passed every existing test.

Hard links are the longest serial phase on Xcode, and `linkat` is slow on APFS whatever its arguments: 267 to 301 µs a
link on one thread, with or without `AT_RESOLVE_BENEATH`, deep or shallow paths, any target size (a System Trace of one
worker's `.xip`: 26,163 `linkat`s at 412 µs on average, against 35 µs a `mkdirat` and 44 µs a `symlinkat`). The
earlier measurement, 26,062 `linkat`s in 2.59 s on 6 threads, was about 280 µs of kernel CPU a link. Making them during
the writes (`--hard-link-threads 4`) was 11% slower and used 30% more system time.
<!-- src: Disk/Sources/Disk/PostPasses.swift `inLanes` doc comment and body; Disk/RESULTS.md "2026-12-18: the passes' claims spread, and a width of their own" ("65.7% name the same file as the link before (6,007 files, up to 116 links each)"; "claimed in order (3169fe2) 6,153 / 5,875 ms … spread claims 3,177 / 3,263 ms"; "`linkat` is slow on APFS, whatever the arguments … 267–301 µs … 26,163 `linkat`, 412 µs average … 35 µs a `mkdirat` and 44 µs a `symlinkat`"; "passesReachEveryItem … widths 1–7 over 13 links and 7 timed folders"); LESSONS.md "Claim order in file system passes, and a width per phase (2026-12-18)"; earlier: NativeAEA/XIP-REPORT.md "Where the time goes now" ("26,062 `linkat`s on 6 threads … about 280 µs of kernel CPU on every link"; table row "`--hard-link-threads 4` | 10.9–11.2 s | +11% time, +30% system time") -->
<!-- src: Disk/Sources/Disk/PostPasses.swift `Planner.finish()` (the call order, in `phase(…)`) and `inLanes`/`directoryPass` (sorted by depth, each level in lanes); Disk/ARCHITECTURE.md §2 (hard links; file copies; "Directories … lent them (0700)") and §3 last sentence ("Directories get their mode, times, flags, and attachments last of all, deepest first, each depth in parallel"); Disk/RESULTS.md "2026-12-11 malloc round" bullet "Directories by name" (`setattrlistat(root, "path/", …)`; "1 syscall instead of 3"); LESSONS.md "Mallocs and system calls toward zero" (the trailing `/`); NativeAEA/XIP-REPORT.md "Where the time goes now" ("Later hard-link names: 2.59 s, 26,062 `linkat`s on 6 threads. APFS spends about 280 µs of kernel CPU on every link"; table row "`--hard-link-threads 4` | 10.9–11.2 s | +11% time, +30% system time"). The mtime-of-parent explanation is general POSIX behaviour (Part I "4. Metadata"), not a repository measurement -->

### 7. When the volume runs out

Two different things can be wrong with a destination, and Disk keeps them apart: the volume can be unable to *hold* what
the archive contains, or unable to hold *any more*. The first is `VolumeShortfalls`; the second is a full volume.

#### 7.1 What the volume can't hold

APFS holds everything an archive can carry. A USB drive formatted exFAT or FAT does not: no hard links, no FIFOs (FAT),
only two BSD flags (`UF_HIDDEN` and `UF_IMMUTABLE`), and extended attributes kept in AppleDouble `._` files. Some
network volumes refuse extended attributes outright. None of that is a failure of the extraction; it is a fact about the
destination that the user should be told, and no more. **`VolumeShortfalls`** is a small struct of counters kept on the
destination and returned in the report:

| Counter | What happened | What the extraction did |
|---|---|---|
| `unquarantinedItems` | `setxattr` failed with `ENOTSUP` | made without the quarantine, as the volume could not keep the archive's |
| `copiedHardLinks` | `ENOTSUP` (exFAT, FAT) or `EMLINK` | made as a copy: data, xattrs, ACL, mode, times, flags |
| `unsupportedItems` | a symbolic link, FIFO, or device the volume can't hold | not made |
| `itemsWithoutFlags` | flags refused (`EINVAL`, `ENOTSUP`) | made without them |

The destination reads the volume's capabilities once: files are written plain where it has no `decmpfs`, and `._NAME`
beside `NAME` is ignored where extended attributes live in AppleDouble files.

What the user is *told* is a policy of the client, and it is selective: the Unwrap app warns for the two that change
what the user relies on (items not quarantined, "macOS won't check them for malware when they're opened", and items not
made); hard links made as copies and dropped flags change nothing the user depends on, since Archive Utility fails the
links outright, so a command-line tool logs those and the app does not. `VolumeShortfalls.notes` gives a sentence for
each nonzero count, no period, for a tool to prefix.
<!-- src: Disk/Sources/Disk/VolumeShortfalls.swift (doc comments and counters); NativeArchives/Sources/NativeArchives/ArchiveExpansion.swift `warning(for:)` (doc comment "Hard links made as copies and flags dropped change nothing the user relies on (Archive Utility fails the links): a tool logs those"; the sentence "macOS won’t check them for malware when they’re opened."); NativeArchives/Sources/ArchiveCommandLine/CommandLine.swift `ShortfallNotes`; Disk/ARCHITECTURE.md §2 bullet "What the volume can't hold isn't a failure" -->

#### 7.2 A full volume

A full volume is `ENOSPC`, or `EDQUOT` when the user's quota is exhausted (`DiskError.isVolumeFull`). On exFAT and FAT
it is also `EINVAL`, which on those volumes also means "a name I can't hold". `VolumeSpace` tells them apart, only on a
failure: a write's `EINVAL` is a full volume when the free bytes are below what the call needed, and a create's when the
name is valid UTF-8 and less than a cluster is free. This was measured on `hdiutil` images: a 256 KB exFAT volume
refused the next write with 32 KiB still shown free, and an 8 MB one answered `ENOSPC`. An overfilled exFAT volume even
reports `f_bavail` 0xFFFFFFFD (a count past the volume's size), which `VolumeSpace` reads as no space.

**Why Disk does not check first.** The tempting design is to compare the archive's total size to the free space and
refuse up front. Disk does not, for two reasons.

*The numbers lie in both directions.* Part I's ["6. Space"](#6-space) explains purgeable space and APFS's accounting. `df` and
`statfs`'s `f_bavail` count only blocks free *now*, not the purgeable space the system frees on demand: one volume here
read 98% full (17.7 GB free) by `df` while Finder, and the "available for important usage" capacity, said 274.8 GB.
Judge whether a large write fits by the *available* figure; "free now" is what the kernel sees at once. And on
disk images, "important usage" capacity reads 0. No reference tool checks first, either.

*The stored size is unknowable in advance.* With APFS compression the bytes written are not the bytes in the archive;
and the archive's claimed sizes are not trustworthy (we believe a header's size only as far as the input can expand).
The only honest answer is to try, and to fail well.

So the extraction runs, and when a call returns `ENOSPC` the file that failed is removed, every writer stops (the first
failure stops everything), and the error reads `isVolumeFull` through every format's own error type
(`ArchiveError.isVolumeFull` finds Disk's error whichever package noticed it), described as "the volume is full": the
same words for a ZIP, a 7z, and an Apple archive. A failure in a *large file's pieces* is reported as itself, once,
rather than as "an earlier piece failed" by the pieces waiting behind it.

#### 7.3 What is removed, and who waits

What is removed depends on the destination.

- In a **staging directory** (the app, and `unwrap` by default), nothing was published, so everything made is thrown
  away: `discard()` renames the tree aside and removes it in the background (section 3.4). The user sees nothing.
- In a **plain destination** (`unwrap -d .`), finished files stay, and so do the directories made, with their temporary
  owner-writable mode (documented): there is no all-or-nothing there, and removing a user's folder is not Disk's call.

And on a full volume, the removal matters twice. The extraction freed nothing until the removal runs, so the app, before
it reports the failure and lets the user try again, *waits* for it:

```swift
// ArchiveExpansion, in NativeArchives (trimmed)
if let removal = staging.discard() {
    keep(removal)
    if error.isVolumeFull { await removal.wait() }
}
```

and `Removal.wait()` is the call that raises the queue to the waiter's priority (section 3.4), because a removal that a
person waits for at thread priority 20 behind an earlier sweep would feel like a hang. Other failures do not wait: the
tree is renamed aside and the caller reports at once.
<!-- src: Disk/Sources/Disk/DiskError.swift `isVolumeFull`, `VolumeSpace` (doc comments: "measured on `hdiutil` images: a 256 KB exFAT volume refused the next write with 32 KiB still shown free, an 8 MB one answered `ENOSPC`"; "`f_bavail` 0xFFFFFFFD"); Disk/ARCHITECTURE.md §2 bullet "A full volume" ("Nothing is refused before writing: no reference tool does, and "important usage" capacity reads 0 on disk images") and §5 "Cancellation"; LESSONS.md (2026-11-24 entry in the 2026-11-24 section: "A nearly full volume inflates kernel-heavy rows … `df` … said 98% full (17.7 GB) while Finder, and macOS's "available for important use", said 274.8 GB. Judge whether a large write fits by the available figure"); NativeArchives/Sources/NativeArchives/ArchiveError.swift (`isVolumeFull`, description "the volume is full") and ArchiveExpansion.swift lines ~98–108 (the `if error.isVolumeFull { await removal.wait() }` excerpt); Disk/RESULTS.md "2026-12-05" bullet "Fixed in passing" ("a large file's failing piece is reported as itself, once … a full volume was named in 1 of 150 runs") -->

A nearly full volume also confuses *measurements*, as Part I's 6.4 shows: at 98% full, a parallel extraction runs 3 to 5
times slower, which looks like a regression in whatever you are testing.
<!-- src: LESSONS.md "A nearly full volume inflates kernel-heavy rows" (the bullet in the 2026-11-24 section, line ~844); AGENTS.md "File systems" ("A nearly full volume inflates kernel-heavy rows (`Tools/disk-space`)") -->

### 8. What it measured

Every design above stands or falls on a number. This section collects the numbers that say how well the whole works: per
file, as the tree grows, against the tools it replaces, and on a very large tree, Xcode.

#### 8.1 Per file: system calls and allocations

The per-file floor is the system calls of section 6.1: three or four for a plain file, five or six for a compressed one,
one for a hard link. Disk makes them all through one wrapper, which a test build counts by kind, so a regression per
entry shows at once. What the calls cost is the kernel's: for 2,000 small files, a file is about 960,000 instructions,
almost all of them the kernel's, which is why an `ldadd` per file for progress was lost in the noise and why every
change here is judged by call counts and allocation counts, with time measured only on a quiet machine.

Allocations are the other floor. The scheduler should allocate per extraction, not per file, and writing one file again
and again (1,000 rewrites) allocates nothing. The table shows the whole extraction with the naive forms (a closure per
lane job, every writer started) and without them:

| Extraction | Mallocs, naive | Mallocs, as built |
|---|---:|---:|
| One file, 32 KB | 233 | 50 |
| Single writer, 2,000 small files | 696 | 68 |
| Single writer, 20,000 small files | 6,343 | 85 |
| 24 writers, 20,000 small files | 4,339 | 499 |
| Xcode-like, 5,000 files, plain | 2,413 | 577 |
| Xcode-like, 5,000 files, LZBITMAP | 4,029 | 702 |
| Large file, 1 GB, LZBITMAP | 6,383 | 217 |

The single-writer 20,000-file row allocates 85 times for 20,000 files: 0.004 per file, and its allocations are the
extraction's own setup (the context, the queue rings, the writer's scratch, the task group). The changes that get there
are each small and each found by tracing: lane jobs in reused nodes (section 5.2), writers sized by the work (section
1.2), an index loop instead of `contains(where:)` on a key path (unspecialized across a module, that is a malloc per
entry: 4,195 for 2,000 hard links), a name fold that reuses one `CFString` rather than copying every name into a new
one, and the planner woken at a low-water mark. System calls stay the same, except that one file takes 17 calls rather
than 31.

A writer also has a fixed cost, and it matters when there are 24 of them. Its async frames take memory in slabs of
1 KiB; reserving them in one go (8 KiB, once) makes that 2 allocations instead of 7 or 8, a lane's job nodes share one
block, and prepared files reuse one arena.
<!-- src: Disk/RESULTS.md "2026-12-21: fewer allocations per writer" (table: slabs 7–8 → 2, arenas 4 → 2, job nodes 2 → 1) -->
<!-- src: Disk/RESULTS.md "2026-12-11 malloc round …" (table "sweep-after mallocs | round-after mallocs", rows as listed; "Syscalls didn't change (Dispatch's 4 per job remain) except One file 31 → 17"); "2026-11-28, allocations and system calls" (the `contains(where: \.toLink)` finding, "4,195 → 177", the name fold); "2026-11-20: the package" §"Allocations" (FileWriter 0 mallocs) and §"Path checks" ("per-entry instructions here are dominated by the kernel's ~1 M") and §"Progress" ("~960,000 instructions a file, almost all the kernel's"); 85/20,000 = 0.00425 is arithmetic on the table row -->

#### 8.2 As the tree grows: creation scaling

Part I's ["3. Making many files"](#3-making-many-files) shows the file system's curve. Disk's curve on the same
hardware, 20,000 files of 1 to 8 KB with 24 writers, goes from 1,491 ms at width 1 to 499 ms at width 6, a factor of 3.0
(about 40,000 files a second), and then rises again (618 ms at 12, 612 at 16) as the extra threads contend. Writers do
not show the same curve: with the width fixed, 4 writers took 479 ms and 32 took 493, because small files need nothing
from the cores. The Xcode-like tree (5,000 files, 510 MB, LZBITMAP) runs in 337 ms at width 6.

Put the two sweeps side by side and the design is visible: the *width* has a peak, which the lanes hold the file system
at; the *writers* have none, so CPU work scales to the cores. On the real Xcode, the width decides how long the file
system works, and everything else overlaps it.

<!-- viz: disk-b-scaling -->
Two sweeps of the same 20,000-file extraction, M3 Ultra, wall ms (lower is better):

| Width at 24 writers | 1 | 2 | 4 | 6 | 8 | 12 | 16 |
|---|---:|---:|---:|---:|---:|---:|---:|
| Wall (ms) | 1,491 | 848 | 526 | 499 | 522 | 618 | 612 |

| Writers at width 6 | 1 | 2 | 4 | 8 | 16 | 24 | 32 |
|---|---:|---:|---:|---:|---:|---:|---:|
| Wall (ms) | 1,555 | 890 | 479 | 520 | 485 | 499 | 493 |
<!-- /viz -->
<!-- src: Disk/RESULTS.md "2026-11-20: the package" §"Writers and the file-system width" (both rows; 1,491/499 = 2.99 and 20,000/0.499 s ≈ 40,000 are arithmetic on them; Xcode-like 337 ms at width 6); measured with permits before the lanes, under load, p50 of 3 -->

#### 8.3 Against the system's own tools

The comparison that matters to you is against what ships with the Mac and the usual tool for each format. Each row is
the same archive expanded into a fresh folder, mean of 10 runs (hyperfine; 3 for the Xcode archive), M3 Ultra, macOS
27.3.1, on a quiet machine. The SDK tree is 6,649 items and 91 MB. `unwrap` is our command-line tool, run as the app
runs it (`unwrap ARCHIVE`: beside the archive, through a staging folder renamed into place). The times are Unwrap
1.4.0's.

| Archive | `unwrap` | Others |
|---|---:|---|
| SDK tree, zip | 0.18 s | `ditto -x -k` 1.64 s, `unzip` 1.07 s |
| SDK, 7z (LZMA2) | 0.25 s | `7zz x` 0.78 s |
| SDK, aar | 0.17 s | `aa extract` 1.03 s |
| SDK, tar.gz / tar.bz2 / tar.xz | 0.17 / 0.18 / 0.22 s | `bsdtar -xf` 1.64 / 2.66 / 1.96 s |
| big.7z (4.8 GB out) | 0.95 s | `7zz` 1.27 s |
| VTK RAR5, solid (1.78 GB out) | 1.00 s | `unrar x` 1.29 s, `unar` 4.01 s |
| sg2 RAR5, 7 volumes (2.66 GB out) | 0.46 s | `unrar x` 7.56 s, `unar` 12.12 s |
| Xcode 27.3 RC `.xip` | 10.99 s | `xip --expand` 49.64 s |
<!-- src: Unwrap/COMPARISONS.md "2026-12-22: 1.4.0, against 1.3.2 and every other tool" (the two tables: SDK zip `zip -ry` 0.176, `ditto` 1.639, `unzip` 1.072; 7z 0.251/0.775; aar 0.167/1.032; tar.gz/bz2/xz 0.174/0.176/0.224 vs 1.641/2.660/1.962; big.7z 0.950/1.274; VTK 1.000/1.288/4.006; sg2 0.455/7.559/12.120; `.xip` 10.990/49.638) -->

The speed is parallelism and faster decoders, not less work: in an earlier measurement of CPU time, zip took 1.03 s
against `ditto`'s 1.54, and 7z 1.02 s against `7zz`'s 0.75. Staging costs something on small trees: against extracting
in place (`-d`), the SDK rows take up to 0.08 s longer, the price of a staging directory and a rename.
<!-- src: ~/Scratch/unwrap-readme.noindex/final-sdk-big.txt (compare-runs' CPU column: unwrap 1.030 s, ditto 1.540 s; unwrap 1.020 s, 7zz 0.750 s); Unwrap/RESULTS.md "2026-12-11, final" ("Against the `-d .` tables: the SDK rows take 0–0.08 s longer") -->

**Archive Utility on Xcode's RC archives**, interleaved, each run on its own clone, macOS 27.2.1, with the app set to
every default:

| Archive | Archive Utility | Unwrap (`open -W`) | Unwrap's own log | Ratio |
|---|---:|---:|---:|---:|
| `.xip` (167,526 items, 9.57 GB) | 53.76 to 53.98 s | 11.49 to 11.63 s | 9.84 s | 4.7x |
| `.aea` (167,552 items, 10.43 GB) | 72.16 to 73.05 s | 9.42 to 9.82 s | 8.11 s | 7.7x |

Unwrap's gain is that it uses the cores.
<!-- src: Unwrap/RESULTS.md "2026-12-13: 1.2.0 against 1.1.2", "Archive Utility on the RC archives" (53.76–53.98, 72.16–73.05; `open -W` 11.49–11.63, 9.42–9.82; log 9.84, 8.11; 4.7×, 7.7×) -->

**Against `xip --expand` and unxip** (Xcode 27.2 RC `.xip`, 2.05 GB in and 10.35 GB out, 167,193 items, M3 Ultra, idle,
three rounds, with a permit per file system call at width 6 rather than lanes):

| Tool | Wall | User + system CPU | Cores busy | Peak memory | Output |
|---|---:|---:|---:|---:|---|
| `xip --expand` (Apple) | 47.79 s | 148 + 38 s | 3.9 | 1.44 GB | LZVN forks, 3.67 GiB |
| `unxip` | 21.59 s | 126 + 73 s | 9.2 | 5.05 GB | LZFSE forks, 3.38 GiB, no file times |
| `unxip -c` | 18.67 s | 58 + 67 s | 6.7 | 4.02 GB | plain, 9.08 GiB |
| Disk (`unwrap -d`) | **9.92 s** | 111 + 36 s | 14.9 | 1.45 GB | identical to Apple's |
| Disk, LZFSE | 9.31 s | 91 + 37 s | 13.7 | 1.46 GB | LZFSE forks, Apple's choice of files |
| Disk, no compression | 8.03 s | 46 + 34 s | 9.9 | 1.43 GB | plain |

The comparison explains the design. Apple's tool keeps 3.9 cores busy for 47.8 s; its *user* time (148 s) is higher than
Disk's (111 s) for the same output, so the difference is parallelism, not efficiency. `unxip` is well parallelized (9.2
cores) but has no limit on concurrent file system calls, and its system time is 73 s against Disk's 36 s: the contention
measured in section 5.3, paid in CPU. It copies each file into arrays and peaks at 5.05 GB against 1.45 GB, where Disk
writes from the decoded blocks in place. Compared like for like (the same codec, or none), Disk is 2.3 times faster than
`unxip` either way, while verifying the signature and the checksums and setting file times, which `unxip` does not.
<!-- src: NativeAEA/XIP-REPORT.md "Results" table (every row) and "Why it's faster" ("`xip --expand` keeps about 3.9 cores busy … its user time (148 s) is higher than nunarchiver's (111 s)"; "No limit on concurrent file system calls. Its system time is 73 s against nunarchiver's 36 s"; "peaks at 5.05 GB against 1.45 GB"; "2.3x faster … either way") -->

**Against xaea** (Apple's `.aea` extractor), Xcode 27.3 beta 2 `.aea`, interleaved, medians of 5 rounds, M3 Ultra idle:

| Extraction | xaea | Disk (width 5) |
|---|---|---|
| APFS-compressed | 9.87 s, 81.9 + 39.9 s CPU, 4.02 GB | **7.50 s**, 79.5 + 26.8 s, 1.44 GB |
| Plain | 5.21 s, 57.2 + 21.6 s, 4.45 GB | **5.03 s**, 54.0 + 18.1 s, 1.55 GB |
| Quarantined | does not write it | 8.50 s, 79.4 + 31.9 s |

Lanes change no output: every extraction's manifest (every attribute, data hashes) is byte-identical without them.
<!-- src: NativeAEA/RESULTS.md "2026-12-05 (later): faster than xaea everywhere; lanes, the tail, MAC-only verification" (table rows Extract APFS-compressed / plain / quarantined; "Every extraction's manifest … is byte-identical") -->

#### 8.4 Xcode, end to end

Xcode's archives are the stress case: about 167,000 items (about 30,000 of them directories), 10 GB written, about
26,000 hard links, and 27,035 files that compress under Apple's rules. The numbers below are for the release candidate
of Xcode 27.3 on the M3 Ultra: `unwrap` and `xip --expand` from one run on macOS 27.3.1 (whole process, mean of 3), the
app by its own log (minimum of 3, archive not in the page cache) on the same system, and Archive Utility from an earlier
run on macOS 27.2.1.

<!-- viz: disk-b-xcode -->
Xcode 27.3 RC, seconds (lower is better):

| Archive | Archive Utility | `xip --expand` | `unwrap` | Unwrap app |
|---|---:|---:|---:|---:|
| `.xip` (167,526 items, 9.57 GB) | 53.76 to 53.98 | 49.64 | 10.99 | 9.87 |
| `.aea` (167,552 items, 10.43 GB) | 72.16 to 73.05 | | 8.55 | 8.05 |
<!-- /viz -->
<!-- src: Unwrap/COMPARISONS.md "2026-12-22" (`unwrap` 1.4.0: `.xip` 10.990 ± 1.008, `.aea` 8.546 ± 0.772; `xip --expand` 49.638); Unwrap/RESULTS.md "2026-12-22: 1.4.0's app" (notarized 1.4.0, `mise run bench --rounds 3`, cold, minimum of three: `.xip` 9.87 (`open -W` 11.31), `.aea` 8.05 (9.34)); "2026-12-13: 1.2.0 against 1.1.2" (Archive Utility table, 27.2.1, `open -W` launch to quit) -->

From launch to quit, which is how Archive Utility is timed, the app takes 11.31 s for the `.xip` and 9.34 s for the
`.aea`.

Where does a 10 second extraction spend its time? A verbose run on the 27.2 RC `.xip`, 9.87 s, with a permit per call at
width 6 rather than lanes:

- **The walk: 6.58 s.** 5.36 s of it waiting for decoded blocks. Decoding alone takes 2.1 s; the blocks are held by
  writers until their files are written, so the writers, at the file system's best width, are the bound.
- **Later hard-link names: 2.59 s**, 26,062 `linkat`s on 6 threads, about 280 µs of kernel CPU each: the largest serial
  phase.
- **Last writers and symbolic links: 0.42 s and 0.28 s.**
- **Writer time, summed over threads: 33.8 s waiting for admission to the file system**, 14.9 s compressing, 9.2 s in
  `open`, 3.9 s writing data, 3.3 s writing forks, 3.1 s setting times and flags, 1.6 s in `close`.

That last line is the section's one-sentence summary: **the writers spend more time waiting for the file system than
doing everything else together**, which is the design working. The file system is the bottleneck, it runs at its best
width, and everything else (decoding, compressing, the next file's path check) hides behind it. With compression off,
the extraction takes 8.0 s, so encoding Apple's LZVN forks adds 1.9 s of wall time over the file system work.

No alternative does better than that configuration:

| Change | Xcode 27.2 wall | Notes |
|---|---:|---|
| File system width 4 | 11.2 s | writers starve |
| **Width 6** | **9.8 to 10.1 s** | |
| Width 8 | 10.45 s | APFS contention |
| Width 12 | 11.2 to 11.4 s | |
| 32 or 64 extra decoded blocks | 9.8 to 10.0 s | shorter walk wait, same total |
| Hard links made during the writes, on 4 threads | 10.9 to 11.2 s | +11% time, +30% system time |

What is left is APFS itself: creation, its per-link cost, and compressed-file metadata.
<!-- src: NativeAEA/XIP-REPORT.md "Where the time goes now, and what didn't help" (from `nunarchiver -v` 9.87 s: every bullet and the alternatives table; "With compression off, nunarchiver takes 8.0 s, so encoding Apple's LZVN forks adds 1.9 s"); the 30,068 directories from Disk/RESULTS.md "2026-11-21 (later)" §"The comparison" -->

These timings and the lane timings of section 5 come from different configurations, so compare each table only within
itself: at section 5's measurement, lanes take the `.aea` from 7.97 to 7.50 s and the quarantined run from 9.22 to 8.50
s.
<!-- src: Unwrap/RESULTS.md "2026-12-11, final" §"What's left" ("the tool takes ~0.7 s longer on both archives, for the same CPU time … Unexplained; left"); Disk/RESULTS.md "2026-12-05" first table -->

#### 8.5 What the measurements add up to

Reading Part II back as a chain of numbers: the file system takes five threads (section 5), so the limit is five lanes;
it creates about 40,000 files a second there, so a 160,000-item archive is at best a few seconds of file system work;
each file's calls are as few as the semantics allow (section 6.1: four for a plain file, one `fsetattrlist` for all its
metadata), each call is kernel work that no design can shorten, and the rest of the machine's 24 performance cores
decode and compress behind it. The two archives of Xcode 27.3's release candidate expand in 9 to 11 seconds, launch to
quit, where Archive Utility takes 54 to 73. The design's claim is not that it is fast at file creation, which belongs to
APFS, but that nothing it does costs the file system a moment it could have been working, and that is checked, each
time, by counting calls and instructions instead of trusting the clock.
<!-- src: arithmetic on Disk/RESULTS.md "Writers and the file-system width" (499 ms for 20,000 files: about 40,000 a second) and Unwrap/RESULTS.md "2026-12-11, final" (167,526 items; 10 to 12 s for `unwrap` and the app, Archive Utility 55.56 to 74.38 s); "a few seconds" is 167,000 / 40,000 and counts every item as a file, so it is an order of magnitude, not a measurement -->

## Glossary

Each term is bold where the text first defines it; this list collects them alphabetically. Terms about the CPU are in
[FOUNDATIONS.md's glossary](../Bytes/FOUNDATIONS.md#glossary), and terms about tasks, executors, and the concurrency
primitives in [CONCURRENCY.md's glossary](../Bytes/CONCURRENCY.md#glossary).

- **access control list (ACL)**: an ordered list of allow or deny entries per user or group, beyond the mode bits; `ls -le`, `acl_set_fd`.
- **allocated blocks**: `st_blocks`, in 512-byte units, the space a file uses (what `du` shows), as against its size.
- **AppleDouble**: a `._NAME` file (or `__MACOSX/` entry) holding a file's Finder info, resource fork, and extended attributes.
- **atomicity (of rename)**: a reader sees the old name or the new, never neither or both; about visibility, not durability.
- **available (space)**: free plus purgeable space, what Finder shows (`NSURLVolumeAvailableCapacityForImportantUsage`).
- **B-tree**: a sorted tree whose nodes are blocks holding many keys, so a lookup reads a handful of blocks; APFS builds every structure from them.
- **birth time**: the inode's creation time (`st_birthtimespec`), settable with `fsetattrlist(ATTR_CMN_CRTIME)`.
- **change time (`ctime`)**: when the inode last changed; the kernel sets it to now on every change and nobody can set it.
- **checkpoint**: a committed state of the container, named by its superblock; the commit point of a transaction.
- **chunk**: 64 KiB of an uncompressed file, compressed on its own in a `decmpfs` resource fork.
- **chunk table**: the fork's list of chunk offsets (Apple codecs: `chunks + 1` little-endian u32s; zlib: the Resource Manager's pairs).
- **claim**: an entry in the planner's `ClaimTable` for a path under a generous name fold; a matching hash is a candidate that the volume then confirms.
- **clone**: a file whose extents share another's blocks (`clonefile`, `cp -c`); written blocks are copied on write.
- **container (APFS)**: a region of a drive holding volumes that share one pool of blocks.
- **`ContentSource`**: the client's interface to Disk: `write(_:to:)` runs on the writer and gives the bytes, `release(_:)` is called exactly once per file.
- **copy-on-write (COW)**: never overwrite a live block; write a changed copy elsewhere and switch the pointer.
- **dataless**: a file whose data is not local (`decmpfs` types 0x80000001 and 0x80000002, `SF_DATALESS`).
- **decmpfs**: APFS and HFS+ transparent compression: `UF_COMPRESSED`, the `com.apple.decmpfs` attribute, and a resource fork of chunks.
- **directory entry (dirent, drec)**: a record in a directory's records naming a child (file id and type), keyed by a hash of the name.
- **dirty (page)**: changed in memory since it was last written to the drive.
- **discard**: renaming a staging tree aside (`.NAME.discarded-…`) at once and removing it on a background queue (`Removal`).
- **extended attribute (xattr)**: a named blob attached to a file, stored as a record beside its inode.
- **extent**: a run of a file's bytes at a physical block; a file's data is a list of them.
- **`ExtractionProgress`**: per-writer padded atomic counters that clients poll; nothing is published or delivered.
- **F_FULLFSYNC**: `fcntl` that does `fsync` and asks the drive to flush its cache to persistent media.
- **file descriptor (fd)**: the small integer `open` returns, an index into the process's table of open files.
- **file id (inode number)**: a file's number on the volume (`ls -i`); every record about it is keyed by it.
- **file system lane (`FileSystemLanes`)**: a drain of the lanes' job queue on a dispatch thread, at most `fileSystemWidth` running at once, that does a writer's file system calls while the writer awaits the result.
- **file system width**: how many lanes (and how many tasks in each post pass) touch the file system at once: `max(2, min(5, C, P/2))` for P performance cores, C to a cluster.
- **file-system tree (fs-tree)**: the volume's one B-tree of file records (inodes, directory entries, attributes, extents), sorted by file id and type.
- **flags (BSD)**: an inode's flag word (`UF_` owner-settable, `SF_` root only): `UF_COMPRESSED`, `UF_IMMUTABLE`, `UF_HIDDEN`, and so on.
- **fsync**: hands a file's dirty data to the drive; on macOS the drive may still hold it in a volatile cache.
- **hard link**: a second directory entry for the same file id; the inode counts its links.
- **hole**: a range of a file with no extent; it reads as zeros (a sparse file).
- **inode**: a file's record: parent, times, mode, owner, flags, size, link count.
- **job**: what the planner queues for one file: a small `Contents` value naming the bytes, and the path bytes in a separate ring; no closure, no allocation.
- **journal**: a log of intended changes replayed after a crash; APFS has none, relying on copy-on-write.
- **kernel**: the privileged core of the OS (xnu); programs reach it by system calls.
- **mode**: the nine permission bits plus setuid, setgid, and the sticky bit.
- **mount**: attaching a file system's volume to a directory of the tree.
- **name cache**: the kernel's cache of recent path-component lookups.
- **normalization (NFC, NFD)**: composed and decomposed spellings of the same characters; APFS treats them as one name and preserves the one given.
- **`O_NOFOLLOW_ANY`**: a flag refusing a symbolic link anywhere in the path, not only the last component (`ELOOP`).
- **`O_RESOLVE_BENEATH`**: an `openat` flag (and its `AT_`, `FSOPT_`, `RENAME_` forms) making the kernel refuse any resolution that leaves the directory the call is relative to (`ENOTCAPABLE`).
- **object (APFS)**: a block or blocks with a header naming type, id, transaction, and a checksum.
- **object map (omap)**: a B-tree from (virtual object id, transaction) to a physical block, so rewriting a node does not rewrite its parent.
- **opportunistic (space)**: what background work may take without causing purging.
- **payload (`Payload`, `PayloadPump`)**: one entry's compressed (or stored) run of a mapped archive, decoded a piece at
  a time on its own.
- **page cache (unified buffer cache, UBC)**: file data held in memory as virtual-memory pages, shared by `read`, `write`, and `mmap`.
- **planner**: the part of an extraction that runs on the caller's task: it checks each entry's path, claims its name, makes parents, and queues a job per file, never touching contents.
- **post passes**: the work after the writers drain the queue, in dependency order: file copies, hard links, special files, symbolic links, deferred metadata, directories deepest first.
- **prepared files**: whole files up to a batch, compressed on the writer and made 16 (or 512 KiB) at a time in one lane job to amortize the lane's fixed cost.
- **probe directory**: a private hidden directory in which two names are created exclusively to learn whether the volume treats them as one item.
- **provenance (`com.apple.provenance`)**: a kernel-owned attribute on files made by processes descended from a quarantined app.
- **publish**: renaming a staging directory to its final name with `RENAME_EXCL` (` 2`, ` 3` when taken), making the whole tree appear at once.
- **purgeable (space)**: space in use now that the system will release on demand (caches, local snapshots, evictable iCloud files).
- **quarantine (`com.apple.quarantine`)**: the attribute marking a file as downloaded, which Gatekeeper checks.
- **queue (`JobQueue`)**: two rings, one of jobs and one of path bytes, between the planner and the writers; it is the back-pressure that bounds memory, and wakes a waiting planner at a low-water mark.
- **read-ahead**: fetching the next part of a file before it is asked for: the kernel does it for sequential `read`s,
  and Disk asks for it on a mapping.
- **reference count (extents)**: how many files own a shared block; a block is freed at zero.
- **resource fork**: a file's second fork, on APFS the large extended attribute `com.apple.ResourceFork`, written at a position.
- **resource map**: the 50-byte trailer of a zlib (type 4) `decmpfs` fork that the kernel requires.
- **solid stream**: one compressed stream holding many files, decoded once and shared out to writers through a
  `SolidStreamTable`.
- **snapshot**: a read-only, frozen view of a volume made by keeping a reference to its tree; it holds the blocks it uses.
- **sparse file**: a file with holes: its size exceeds its allocated blocks.
- **staging directory**: a hidden `.NAME.partial-HOST.PID.START.RANDOM` directory beside the final name in which an extraction happens, renamed into place when complete.
- **superblock**: the fixed-place block that names a container's (or a volume's) current state.
- **syscall (system call)**: a trap into the kernel (`svc` on ARM64) to do what a program cannot; about 80 ns for one that does nothing.
- **timestamps (four)**: birth, modification, change, access, each to the nanosecond on APFS.
- **transaction (APFS)**: a batch of copy-on-write changes that become visible together when its checkpoint is written.
- **umask**: the process's mask of permission bits cleared from a new file's requested mode.
- **user space**: where programs run, unable to touch the drive or other processes' memory except through the kernel.
- **virtual file system (VFS)**: the kernel layer that resolves paths and calls a file system's operations.
- **virtual object id**: how tree nodes name one another; resolved to a block through the object map.
- **vnode**: the kernel's in-memory object for one file, directory, or link, whatever volume holds it.
- **volume (APFS)**: a file system inside a container, taking and returning blocks from the container's shared pool.
- **volume capabilities**: what a volume can hold (`VOL_CAP_FMT_*`, `VOL_CAP_INT_*`: sparse files, `decmpfs`, extended attributes, case sensitivity).
- **volume slots (`VolumeSlots`)**: one pool per APFS container of the lanes that may run at once, shared by every
  extraction writing to it, oldest first.
- **`VolumeShortfalls`**: counters of what the destination volume could not hold (quarantine, hard links, special files, flags): facts to report, not failures.
- **write-back**: the kernel's later, background writing of dirty pages to the drive.
- **writer**: a child task (at most one per performance core by default, started as files need it) that takes jobs,
  decodes through the client's `ContentSource`, compresses, and hands file system calls to a lane.
- **`WriterLocal`**: a fixed table of one slot per writer, made on that writer's first use, for decoders and buffers needing no lock.
