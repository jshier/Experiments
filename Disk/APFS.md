# From archive to disk: how files reach APFS, and how Disk writes them fast

Expanding an archive of a hundred thousand files is mostly file-system work: every file costs a handful of system calls,
and decoding its bytes is often the cheap part. This explains what APFS does with each call, from a name to the blocks
on the drive, how we arrange the calls so that the file system is never left waiting and never asked for more than it
can give, and how Swift adds next to nothing to them. Arranged that way, Unwrap expands Xcode in 10 to 11 seconds, where
Archive Utility takes 54 to 73.
<!-- src: Unwrap/RESULTS.md "2026-12-31: 1.6.0's app" (until the app quits: `.xip` 11.3, `.aea` 9.9, M3 Ultra, macOS 27.3.1); "2026-12-13: 1.2.0 against 1.1.2" (Archive Utility 53.76–73.05 s, macOS 27.2.1) -->

**What Disk is.** Disk is our Swift package that writes an extracted tree to a volume: path containment, staging,
writers, APFS compression, metadata, and progress. The archive formats built on it (NativeAEA for Apple's archives, the
ZIP, 7z, RAR, StuffIt, cabinet, and LHA readers) and Unwrap, our macOS archive app with its `unwrap` command-line tool,
supply the entries and the bytes.

**How to read it.** [Part I](#part-i-how-a-file-reaches-the-disk) is about the system: what happens between a `write`
call and the drive, how APFS stores a file, and what creating files costs. [Part II](#part-ii-how-disk-writes-a-tree) is
about Disk, and [Part III](#part-iii-what-swift-adds-to-a-system-call) about the language: what a convenient Swift
program spends around each call, and how that becomes nothing. Sections are numbered within their part, so "2.3" means
the same part's unless another is named. Terms are in **bold** where defined and collected in the [Glossary](#glossary);
[Swift to Silicon](../Bytes/FOUNDATIONS.md) covers the CPU, [the Bytes guide](../Bytes/OPTIMIZATION.md) the codecs, and
[the concurrency guide](../Bytes/CONCURRENCY.md) the Swift concurrency that Disk's writers run on.

**The machine.** Unless a section says otherwise, numbers come from an Apple M3 Ultra (24 performance and 8 efficiency
cores) running macOS 27.2 to 27.3.1, with Xcode 27.3 (Swift 6.4.4) and release builds. A few come from an Apple M1 Max
(8 performance and 2 efficiency cores), and those say so. File-system timings vary 20 to 40% between runs, so counts of
system calls, instructions, and allocations are the firm numbers. Where a section says "the probe", it means a small C
program that measures one effect, run on an internal SSD with an 82% full APFS volume and other work going on: it shows
the shape of the effect, not a benchmark's precision.

**The results in brief.** Our command-line tool against what comes with macOS, on the M3 Ultra (Part II, section 8 has
the rest, and where others are faster):

| Expanding | Our tool | What macOS has |
|---|---:|---:|
| An SDK, 6,649 files and folders, zip | 0.19 s | `ditto` 1.69 s |
| The same, tar.gz | 0.20 s | `bsdtar` 0.64 s |
| The same, Apple Archive | 0.19 s | `aa extract` 1.05 s |
| Xcode 27.3, `.xip`, 167,526 files and folders | 11.1 s | `xip --expand` 50.0 s |
| Xcode 27.3, `.aea`, 167,552 files and folders | 8.8 s | `aa extract` 42.9 s |
<!-- src: Unwrap/COMPARISONS.md "2026-12-31: 1.6.0, against 1.5.0 and every other tool" (SDK zip (ditto -c -k) 0.186, `ditto` 1.690; tar.gz 0.202, `bsdtar (macOS)` 0.644; aar 0.186, `aa` 1.053; `.xip` 11.140, 50.049; `.aea` 8.814, 42.923) -->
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
- [Part III. What Swift adds to a system call](#part-iii-what-swift-adds-to-a-system-call)
  - [1. The size of the problem](#1-the-size-of-the-problem)
  - [2. Names are bytes](#2-names-are-bytes)
  - [3. A descriptor with one owner](#3-a-descriptor-with-one-owner)
  - [4. Memory that is already there](#4-memory-that-is-already-there)
  - [5. Errors without a box](#5-errors-without-a-box)
  - [6. A job without a closure](#6-a-job-without-a-closure)
  - [7. Calls that block, and threads that must not](#7-calls-that-block-and-threads-that-must-not)
  - [8. State that nobody shares](#8-state-that-nobody-shares)
  - [9. No Foundation](#9-no-foundation)
  - [10. The calls themselves](#10-the-calls-themselves)
  - [11. What it comes to](#11-what-it-comes-to)
- [Glossary](#glossary)
- [Further reading](#further-reading)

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
afterwards may have lost some cache and predictor state. A call that does nothing (`getppid`, which returns a number the
kernel knows) takes 72 ns, which at this core's 3.9 GHz is about 280 cycles: room for two thousand simple instructions
(the pipeline of [FOUNDATIONS.md, "1.1 Instructions, pipelines, and issue
width"](../Bytes/FOUNDATIONS.md#11-instructions-pipelines-and-issue-width) can start about 8 a cycle). A file-system
call does its work on top of that. In this table, look at the jump between the calls that only read what is in memory
and those that change a folder:

| Call (one thread, everything cached) | Time |
|---|---:|
| `getppid` (does nothing) | 72 ns |
| `fstat` of an open file | 259 ns |
| `pread` of 4 KB | 413 ns |
| `pwrite` of 4 KB over what is there | 823 ns |
| `stat` of a path | 1,124 ns |
| `open` and `close` of a file that exists | 9,218 ns |
| `setxattr` of 32 bytes | 18,589 ns |
| `unlink` | 37,622 ns |
| `mkdir` | 51,452 ns |
| `open(O_CREAT)` and `close`: a new, empty file | 53,136 ns |
| `rename` | 75,263 ns |
| `clonefile` of a 256 KB file | 124,221 ns |

<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/sys-calls.tsv (ns: medians of the rounds; macOS 27.3.1; spreads: getppid 9.8%, create 24.7%, unlink 69.5%, setxattr 85.9%) and summary.tsv (clock 3.92 GHz; integer adds 8.0 a cycle); 0.0717 µs x 3.92 GHz = 281 cycles -->

The calls up to `stat` take about a microsecond or less, since the answer is in the kernel's memory. From `setxattr` on,
a call changes the trees of section 2, and costs tens of microseconds. (Those rows also vary more: the middle half of
the rounds for `unlink` and `setxattr` spans 70 to 86% of the median.)

So the cost of file work is in the calls, and the useful way to count it is calls per file. Disk needs four for an
ordinary file with its date and permissions: `openat` makes it, `pwrite` fills it, `fsetattrlist` sets the attributes,
and `close` ends it. Every extra (section 4 has them: a quarantine, an extended attribute, a compressed form) is one or
two calls more. The instruction counts tell the same story from the other side: making a small file takes roughly a
million instructions, almost all of them the kernel's.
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
system holds it. The VFS keeps no copy of file-system-specific details; it holds a vnode and a table of operations (look
this name up, create a file, read these pages, set these attributes) that the file system, here APFS, fills in. The same
layering is why one `write` call works on APFS, on an exFAT USB stick, and on an SMB share: the VFS calls the volume's
`write` operation, and the volume does what it can. What it cannot do surfaces as an error, and Disk asks the volume
once what it supports (section 4.7 describes the **volume capabilities** it asks for) instead of failing file by file.
<!-- src: general background (xnu's VFS: bsd/vfs/vfs_lookup.c, vnode operations vector); Disk/ARCHITECTURE.md "2. Paths and the destination" and LESSONS.md "exFAT, FAT, and what a volume refuses (2026-11-27)" (fgetattrlist capabilities asked once per destination) -->

A **mount** attaches a file system's volume to a directory of the tree. On this machine `/` is a sealed, read-only
system volume, and your files live on a separate Data volume mounted at `/System/Volumes/Data`, both in one APFS
container (2.1). Paths under your home directory lead into the Data volume through a **firmlink**, a link from a folder
of the one volume to a folder of the other that programs don't notice. Every `statfs`, free-space, and flag question
below is asked of the volume the path is on.
<!-- src: mount | grep " / " (/dev/disk3s1s1 on / (apfs, sealed, local, read-only, journaled)); diskutil info / (APFS Container: disk3); Tools/disk-space output (path default /System/Volumes/Data) -->

#### 1.3 What `write` does: the unified buffer cache

`write(fd, buf, n)` copies `n` bytes from the program's buffer into the kernel and returns. It does **not**, in the
usual case, put them on the drive. The kernel holds recently read and written file data in memory, in the **unified
buffer cache** (**UBC**): "unified" because file data lives in the same virtual-memory pages the system uses for
everything else, which is also why a file that was just written and a file mapped with `mmap` are the same pages. A
`write` finds (or creates) the cache page for each 16 KiB range of the file (the page size on Apple silicon), copies the
bytes in, marks the page **dirty** (changed since it was last on the drive), and returns. A later `read` of the same
range hits the cache and never goes near the drive.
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
- **`F_FULLFSYNC` returned**: the drive has been told to flush its volatile cache to persistent media, and has. This is
  the one that survives a power cut. It costs real drive time: 25 to 42 ms for the 512 MiB file above, and for small
  files about 4.7 ms each (200 files, each `write` then `F_FULLFSYNC`), against 56 to 61 µs each with plain `fsync` and
  44 to 48 µs with neither.

<!-- src: man 2 fsync (quoted: "the drive itself may not physically write the data to the platters for quite some time and it may be written in an out-of-order sequence"); probe probes/wpath.c, M3 Ultra (2,000 x 4 KiB: no sync 44 and 48 µs a file; fsync each 56 and 61 µs; 200 with F_FULLFSYNC each 4,650 and 4,745 µs) -->

There is a middle option, `fcntl(fd, F_BARRIERFSYNC)`: as `fsync`, and then a **barrier**. The drive may still hold the
data in its cache when the call returns, but it promises to make it permanent before anything that is written after the
barrier. That is the guarantee a database's log needs (never the later record without the earlier one), and Apple
recommends it to most apps that need any, with `F_FULLFSYNC` only where data must survive from that moment on.

| You need | Call | What a power cut can take |
|---|---|---|
| The data to survive your own crash | `write` | All that isn't written back yet |
| Earlier writes never lost when later ones are there | `F_BARRIERFSYNC` | The last writes, never a middle one |
| This write to be there from now on | `F_FULLFSYNC` | Nothing before the call |

An extractor needs none of them: if the machine loses power halfway through unpacking an archive, you unpack it again,
and a complete tree appears only by being **renamed** into place (3.4), which is atomic with respect to what a reader
can see, not durable. So Disk never calls `fsync`, and a tool that does pays for it with every file.
<!-- src: man 2 fcntl (F_BARRIERFSYNC: "These operations are guaranteed to be persisted before any other I/O that would follow the barrier, although no assumption should be made on what has been persisted or not when this call returns ... typically useful to guarantee valid state on disk when ordering is a concern but durability is not"; F_FULLFSYNC: "data that had been fsync'd on the same device before is guaranteed to be persisted when this call returns"); https://developer.apple.com/documentation/xcode/reducing-disk-writes ("Most apps can use the fcntl(_:_:) F_BARRIERFSYNC for this. Only use F_FULLFSYNC when your app requires a strong expectation of data persistence") -->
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

An APFS **clone** is the exception to the "a read after write hits the cache" rule that surprises people: the clone
shares the original's blocks on the drive, but not its cache pages. Reading a cached gigabyte through a fresh clone took
1.5 s on an M1 Max, against 46 ms through the original, because the clone's pages are its own and are read from the
drive again.
<!-- src: LESSONS.md "The survey's bugs (2026-11-23)" ("A truncated mapping faults on FAT and exFAT" (an APFS clone is no cheap private copy to read: its page cache is its own, a cached gigabyte through a fresh clone, 1.5 s against 46 ms); machine per that section's records -->

When the answer to "how long did that take?" matters, say which of the three moments you mean. Disk's benchmarks measure
step 2 to 3 of the figure (the calls returning), plus the kernel's work done on the program's behalf in those calls,
which is what `time -l` and a System Trace see (section 7).

#### 1.6 Reading, in short

Reads mirror writes. `read` copies from cache pages; a miss makes the kernel ask APFS where the bytes are (an extent,
2.6) and read them from the drive, usually a bigger range than asked for (**read-ahead**: the kernel notices sequential
access and fetches in advance). `mmap` maps cache pages directly into the program's address space, so reading a mapped
file is a memory load that faults when the page is not resident, with no `read` syscall at all; Disk reads archives
through a mapping (`MappedFile`) and asks for cold files' pages ahead of itself (`F_RDADVISE`: `MappedFile.willNeed`).
The one sharp edge of mapping is that a file shrinking under a mapping makes the access fault (`SIGBUS`): exFAT and FAT
do it, APFS and HFS+ return the original bytes, which is why Disk's `MappedFile` maps a private copy of a file on other
volumes (Part II, 4.1).
<!-- src: Disk/RESULTS.md "2026-12-22: cold archives"; LESSONS.md "A truncated mapping faults on FAT and exFAT, not on APFS or HFS+" (SIGBUS on 675 of 676 pages of an exFAT image; original bytes on APFS, cold pages too) -->

### 2. Inside APFS

APFS arrived in 2017. It replaced HFS+, the file system of the Mac since 1998, and is what every Mac, iPhone, iPad,
Apple TV, and Apple Watch boots from. Its design goals, from Apple's introduction at WWDC 2016, are the ones this
section explains: copy-on-write metadata (no journal), space sharing between volumes, snapshots and clones, and a
file-system structure whose operations scale to millions of files on flash. The authority on the format is Apple's
[Apple File System Reference](https://developer.apple.com/support/downloads/Apple-File-System-Reference.pdf). It
describes what is on the drive, and leaves out how the kernel works with it: when it commits, how it chooses free
blocks, and what it locks. What follows is the format at the level a program needs, and where the reference is silent,
what we measured.

Here is the section in short. A **file system** turns a drive, which is a long row of numbered blocks, into names that
lead to files. That takes three kinds of bookkeeping: which blocks are free, which names and attributes exist, and which
blocks hold each file's bytes. All three have to change together when a file is made, and a power cut may come at any
moment between. APFS keeps its bookkeeping in sorted trees, never overwrites a block that is in use, and makes each
batch of changes valid with one last write. Most of its abilities, and most of its costs, follow from that.
<!-- src: Apple, "Apple File System Reference" (https://developer.apple.com/support/downloads/Apple-File-System-Reference.pdf), the structure names below (nx_superblock_phys_t, omap_phys_t, j_inode_val_t, j_drec_hashed_key_t, j_file_extent_val_t, j_xattr_val_t, and the object types); WWDC 2016 session 701 "Introducing Apple File System" -->

#### 2.1 Containers and volumes

An APFS **container** is a region of a drive (a partition) that holds one or more **volumes**. The container owns the
blocks; the volumes do not have a fixed size. Each volume takes space from the container's pool as files are created
and gives it back when they are deleted, so two volumes in a container share free space and neither needs resizing. On
the M3 Ultra the container holds the System volume (13.8 GB), Preboot, Recovery, VM, and the large Data volume, together
using 1.6 TB of the 2.0 TB container, with 371.8 GB not allocated to any volume.
<!-- src: diskutil apfs list on this M3 Ultra, 2026-12-12 (Capacity Ceiling 1995218165760 B; Capacity In Use By Volumes 1623444271104 B (81.4% used); Capacity Not Allocated 371773894656 B (371.8 GB); System volume disk3s1 Capacity Consumed 13761527808 B) -->

The container is organized in blocks, 4,096 bytes by default (`diskutil info` reports "Allocation Block Size: 4096
Bytes"). Every on-disk structure is an **object**: a block (or several) beginning with a 32-byte header that names its
type and carries a checksum, an **object identifier**, and the identifier of the **transaction** that wrote it. A
transaction is a batch of changes that become valid together; they are numbered, and a higher number is newer. The
checksum is what lets APFS tell a block that was written completely from one that a power cut tore.
<!-- src: Apple File System Reference, 2020-06-22 ("Objects": obj_phys_t has o_cksum (8 bytes), o_oid, o_xid, o_type, o_subtype: 32 bytes; "oid_t", "xid_t": "Transactions are uniquely identified by a monotonically increasing number"; NX_DEFAULT_BLOCK_SIZE 4096); https://developer.apple.com/library/archive/documentation/FileManagement/Conceptual/APFS_Guide/FAQ/FAQ.html (Fletcher's checksum for metadata); diskutil info / (Allocation Block Size: 4096 Bytes) -->

How an object is found depends on where it is kept, and there are three ways:

| Kind | Where it is | Its identifier is | Used for |
|---|---|---|---|
| **Physical** | At a block | The block's own number, so a changed copy has another identifier | The object maps |
| **Virtual** | At a block that a table gives | A number that stays when the object moves; the table (an **object map**, 2.2) has the current block | Volumes, and the nodes of their file trees |
| **Ephemeral** | In memory while the container is mounted, changed in place there | A number | What changes all the time: the **space manager**, which knows the free blocks (2.9) |

<!-- src: Apple File System Reference ("Objects": "Ephemeral objects are stored in memory for a mounted container, and are persisted across unmounts in a checkpoint ... because of the performance benefits of in-place, in-memory changes"; "Physical objects ... the modified copy has a different object identifier"; "Virtual objects ... both the original and the modified copy have the same object identifier"; nx_spaceman_oid is ephemeral, nx_omap_oid physical, nx_fs_oid virtual) -->

Everything starts at the container's **superblock**, a block that says where the rest is. Block zero has a copy of it,
which is used only to find the **checkpoint areas**: two stretches of blocks that are used in rotation, one for
superblocks and their lists, one for the ephemeral objects as they were in memory at that moment. A superblock with
what belongs to it is a **checkpoint**, a complete state of the container. Mounting reads the superblocks, takes the
one with the highest transaction whose checksum is right, and goes on from there.

From that superblock a name leads to its bytes in a fixed number of hops. The figure follows one: opening `a.txt` in the
folder with the file identifier 20 (file id, 2.4).

<!-- viz: disk-a-structures -->
From the superblock to a file's bytes (a text version of the figure; the numbers of blocks and files are made up):

| Hop | Read | What it gives |
|---|---|---|
| 1 | Block zero, a copy of the container's superblock | Where the checkpoint areas are |
| 2 | The checkpoint area's superblocks | The newest one whose checksum is right: transaction 102. It names the container's object map and the volumes, by identifier |
| 3 | The container's object map, a tree | The block of the volume's superblock: 7,100 |
| 4 | The volume's superblock | The volume's own object map, and the identifier of the root of its file-system tree |
| 5 | The volume's object map, a tree | The block of that root, and, one after another, of each node below it |
| 6 | The file-system tree, sorted by file id | At (20, name `a.txt`): file 42. At (42, inode): its size, times, and mode. At (42, extent at 0): block 1,234,567 |
| 7 | Block 1,234,567 | The file's first bytes |

Hops 1 to 4 happen once, when the volume is mounted. Hops 5 and 6 happen for every name that the kernel doesn't
remember, and nodes that were read before come from memory.
<!-- /viz -->
<!-- src: Apple File System Reference, "Mounting an Apple File System Partition" (steps 1-10), nx_superblock_t (nx_xp_desc_base, nx_xp_data_base, nx_omap_oid, nx_fs_oid), apfs_superblock_t (apfs_omap_oid, apfs_root_tree_oid), "File-System Objects" (sorting); ids and block numbers are an illustration -->

A volume holds, in outline: its superblock, its object map, its **file-system tree** (all the metadata of its files), a
tree of the blocks that files use with how many users each has (for clones, 2.7), and one of its snapshots (2.8). The
next subsections take them in turn.
<!-- src: Apple File System Reference, apfs_superblock_t (apfs_omap_oid, apfs_root_tree_oid, apfs_extentref_tree_oid, apfs_snap_meta_tree_oid) -->

#### 2.2 B-trees, and the object map

A **B-tree** is a sorted tree whose nodes are blocks, each holding many keys, so that finding one key among millions
takes a handful of block reads. Interior nodes hold keys and say which child covers the keys from there on; leaves hold
the records, and only leaves do (which makes them B+ trees, in the books). Insert and lookup both walk one path from the
root to a leaf, and a leaf that fills up splits in two, adding an entry to its parent.

How shallow such a tree is can be worked out from the format. An entry of an object map is a 16-byte key, a 16-byte
value, and 4 bytes that say where in the node they are. A node of 4,096 bytes has 56 bytes of header, so it holds 4,040
/ 36 = 112 entries. Two levels reach 112 × 112 = 12,544 objects, and three levels 1.4 million. Records of files are
larger and of different lengths, so their tree holds fewer to a node and is deeper, but the shape is the same: a few
reads for any record, however large the volume.

Within a node, keys grow from one end and values from the other, with the free space between them, and a table of
contents at the front lists them in order. That is why inserting a record into a node with room is cheap: the record
goes into the free space, and only the table, small numbers, moves over. APFS builds nearly everything out of such
trees: the object maps, the file-system tree, the tree of used blocks, the snapshots' tree, and the lists of blocks that
are about to be free.
<!-- src: Apple File System Reference ("B-Trees": "All values are stored in leaf nodes, which makes these B+ trees"; keys and values "stored starting at opposite ends"; "Table of Contents"; BTREE_NODE_SIZE_DEFAULT 4096; btree_node_phys_t 56 bytes before btn_data; omap_key_t 16 bytes, omap_val_t 16, kvoff_t 4); 112, 12,544, and 1,404,928 are arithmetic on these (the root has 40 bytes less, for btree_info_t: 110 entries); general background (Bayer and McCreight 1972; Cormen et al., "Introduction to Algorithms" ch. 18) -->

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

**What a crash finds.** A transaction collects changes in memory: new directory entries, new inodes, blocks taken and
given back. Many `open`s and `write`s, from any program, join the same one. When the kernel closes it, the changed nodes
go to free blocks, the object maps' changed nodes go to free blocks, the ephemeral objects go to the checkpoint's data
area, and last of all the new superblock goes to the next place in the ring of superblocks. The order is what matters:
until the last write is complete, the newest superblock with a good checksum is still the one before, and everything it
names is still where it was, because nothing was overwritten.

<!-- web -->The figure lets you cut the power at either side of that last write.<!-- /web -->

<!-- viz: disk-a-crash -->
A crash between two checkpoints (a text version; transaction 101 is on the drive, 102 is being written):

| Step | In memory | On the drive | If the power fails now |
|---|---|---|---|
| 1. Three files are made | 102 has three new entries and inodes | Superblocks 100 and 101 | The three files never existed: mounting finds 101 |
| 2. The changed nodes are written | The same | New nodes in free blocks, which nothing names yet | The same: 101 is the newest, and its nodes are untouched. The new blocks count as free |
| 3. Superblock 102 is being written | The same | A torn block in the ring | Its checksum is wrong, so it's passed over. The same again: 101 |
| 4. Superblock 102 is complete | 103 begins | 100, 101, 102 | Mounting finds 102, and all three files are there |

There is no moment at which one of the three files is there without the others.
<!-- /viz -->
<!-- src: Apple File System Reference ("Within a container, the checkpoint mechanism and the copy-on-write approach ... enable crash protection ... If the process of writing a checkpoint is interrupted, that checkpoint is invalid and therefore is ignored the next time the device is mounted, rolling the file system back to the last valid state"; "Mounting", step 4, the ring buffer; "At the end of each transaction, new state is saved by writing a checkpoint"). The steps are a model of that description, not a trace -->

When does the kernel close a transaction? The reference doesn't say, and we haven't measured it. What a program can rely
on is the other direction: a change is not safe from a power cut before the program has asked for that (`F_FULLFSYNC`,
1.4). The format says what asking has to involve: a new file is only found after a crash if the checkpoint that has its
records is complete, so there is more to write than the file. In our probe, a full sync after each small file takes 4.7
ms, where making the file takes about 50 µs.
<!-- src: the two times: section 1.4's and 1.1's sources. That a new file's records are durable only with their checkpoint follows from the format ("Mounting an Apple File System Partition"); which writes a full sync makes isn't traced -->

Some work is too large for one transaction. Deleting a file of many gigabytes means giving back every one of its blocks,
so APFS has a **reaper**: it notes the object as being deleted and how far it has got, and continues over as many
transactions as it takes. A crash in between leaves a note, not a leak.
<!-- src: Apple File System Reference ("The reaper manages the deletion of objects that are too large to be deleted in the time between transactions. It keeps track of the deletion state so these objects can be deleted across multiple transactions") -->

Three consequences matter to everything that follows.

- **Writes are not in place, so a "write to the same place" still allocates.** Changing bytes in the middle of a file
  takes new blocks for them, and the old ones become free later. Finding blocks (2.9) is part of every create, every
  append, and every overwrite.
- **Snapshots and clones are almost free to make** (2.7, 2.8): they are an extra reference to blocks that are never
  modified anyway.
- **Space is released late**: old blocks are free only after the checkpoint that stopped using them commits, and not
  at all while a snapshot still uses them (6.3). Deleting a big tree does not give the space back instantly.
<!-- src: https://developer.apple.com/library/archive/documentation/FileManagement/Conceptual/APFS_Guide/FAQ/FAQ.html ("uses copy-on-write to avoid in-place changes to file data"; TRIM "only after metadata changes are persisted to stable storage") -->

#### 2.4 What the file-system tree holds: records, keyed by file id

Every file, directory, and link has an **inode number** (also called its **file id**: `ls -i`, `stat -f %i`). The
**file-system tree** (**fs-tree**) is one B-tree for the whole volume, sorted by a key made of the file id and a record
type, so that every record about one file sits together. A file's records, in key order:

| Record | Key | What it holds |
|---|---|---|
| **Inode** | (file id, inode) | Parent id, the four **timestamps**, mode, owner, group, BSD flags, link count (or children count for a directory), and, for a file with data, its size and the space allocated for it |
| **Extended attribute** | (file id, xattr, name) | One record per attribute: the value inline (up to about 3.8 KB), or the id of a separate data stream |
| **Sibling link** | (file id, link id) | Only for a file with several names (hard links): one record for each, with its parent and name |
| **Data stream** | (file id, stream) | How many files use this stream of bytes |
| **File extent** | (file id, extent, logical offset) | A run of the file's bytes: logical offset, length, the physical block where it starts |
| **Directory entry** | (parent id, drec, hashed name) | In the *parent's* records, one per name: the child's file id, its type, and when it was added |

The key is as plain as the table makes it look. Its first 8 bytes are one number: the record's type in the top 4 bits
and the file id in the other 60. For file 42, whose inode is type 3, that number is `0x300000000000002A`, and its first
extent, type 8, begins with `0x800000000000002A`. Records are compared by file id first and by type second, so that all
records of file 42 are neighbors, mostly in one leaf: reading the inode brings the attributes and the extents into
memory with it.
<!-- src: Apple File System Reference (j_key_t: OBJ_ID_MASK 0x0fffffffffffffff, OBJ_TYPE_SHIFT 60; j_obj_types: APFS_TYPE_INODE 3, XATTR 4, SIBLING_LINK 5, DSTREAM_ID 6, FILE_EXTENT 8, DIR_REC 9; "File-System Objects", the sorting rules: by identifier, then type, "all of the records that make up a single object are sorted next to each other"; j_dstream_id_val_t has only refcnt; an inode's size is in its INO_EXT_TYPE_DSTREAM extended field, j_dstream_t; j_drec_val_t: file_id, date_added, flags; "Siblings") -->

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

- **A name is not part of the file.** The **directory entry** (also **dirent**, or *drec*) lives in the parent's records
  and says "this name in this directory is file id 42". The inode knows only its parent id. Two names for one file (a
  **hard link**) are two directory entries with the same file id and a link count of 2 in the inode. Each name also gets
  a number of its own and records that lead from the file to its names and back (the **sibling** records), so a second
  name is several records and not one. Deleting a name removes its entry and decrements the count, and the inode and
  data go when the count reaches zero and nothing holds the file open. Hard links are dear: `linkat` takes 267 to 301 µs
  on one thread whatever the path or the size of the file, where making an empty file takes about 53.
- **Extended attributes are records, not file contents.** A quarantine attribute lives in the fs-tree next to the inode,
  and a large one, such as a resource fork, has its record there and its bytes in a data stream: setting one is a
  metadata insert (a file-system call and a tree update), not a write to the file. That is why each extra attribute
  costs a syscall (section 4) and why the same file can have a hundred bytes of data and four attributes.
- **The data is not in the fs-tree.** Records name extents; the bytes live in blocks elsewhere on the container, found
  through those extents (2.6). APFS does not store a file's data inline in its inode, even for a one-byte file: a small
  file costs an inode, a directory entry, one extent record, and one block.
<!-- src: Disk/RESULTS.md "2026-12-18: the passes' claims spread" ("`linkat` is slow on APFS, whatever the arguments": 267–301 µs, one thread, M3 Ultra); Tools/probes/results/M3-Ultra-2026-12-30/sys-calls.tsv (create a file + close: 53,136 ns, median); Apple File System Reference ("Siblings": j_sibling_val_t, j_sibling_map_val_t; APFS stores no file data in the inode: "j_file_extent_val_t") -->

#### 2.5 Names: hashed, and insensitive to normalization

Directory entries are keyed by the parent's id and a **hash of the name**, ahead of the name's bytes. Looking up one
name in a directory of a million is a B-tree search that compares the parent's id and then a 32-bit field packing a
10-bit length and a 22-bit hash, and reads the name itself only when those match. The reference specifies the hash: the
name is converted to Unicode **normalization form D** (NFD, fully decomposed), then to UTF-32; then a CRC-32C is taken,
complemented, and its low 22 bits kept. (A volume that ignores case must fold the case first, or `README` and `readme`
would be looked for in different places; the reference leaves that step out.) Entries with the same hash (rare) are told
apart by comparing the full name.

The hash is also why listing a folder gives its files in no order that a person would recognize: `readdir` walks the
records, and they lie in the order of their hashes. HFS+ gave them by name, and programs that relied on it had to
learn to sort.
<!-- src: Apple File System Reference (j_drec_hashed_key_t: name_len_and_hash with J_DREC_LEN_MASK and J_DREC_HASH_MASK, and the hash's six steps: NFD, UTF-32, CRC-32C, complement, low 22 bits); https://developer.apple.com/library/archive/documentation/FileManagement/Conceptual/APFS_Guide/FAQ/FAQ.html ("Calling readdir(2) on a directory in APFS returns filenames in hash order, whereas HFS+ returns filenames in lexicographical order"); case folding before the hash is inferred from the probe below -->

Hashing the normalized form gives APFS its naming behavior, which a program that makes files must know:

- **Normalization-insensitive, and normalization-preserving.** `é` can be one code point (U+00E9, **NFC**, composed) or
  two (`e` and U+0301, **NFD**, decomposed). To a human they are one character. On APFS they are one *name*: create
  `nf_é` in NFC, and opening it in NFD works, and so does creating the NFD spelling with `O_EXCL` (it fails with
  `EEXIST`). But the file keeps the spelling it was created with: `readdir` returned the 5 bytes `6e 66 5f c3 a9`, the
  NFC form, though both spellings were used.
- **Case-insensitive by default, and case-preserving.** The default format of a Mac's volume ignores case: opening
  `NF_É` found the same file (`_PC_CASE_SENSITIVE` is 0). A volume can be formatted case-sensitive, and the volume
  decides: Disk asks `fpathconf`.
- **Folding is more than `lowercased()`.** APFS folds *full* case (the Greek final sigma with the ordinary sigma, `ß`
  with `ss`) and composes; HFS+ keeps the Kelvin sign and K apart and ignores some invisible characters; exFAT folds
  case but no diacritics; FAT folds no non-ASCII case. No folding function matches every volume, so Disk finds name
  collisions by letting the volume decide (two `O_EXCL` creates in a probe directory), and treats NFC and NFD as one
  name everywhere, as all five volume types it tested do.

<!-- src: probe ~/Scratch/docs-conc-disk.noindex/disk-a/probes/names.c (macOS 27.2.1, APFS Data volume: NFD access found; upper-case access found; NFD O_EXCL create EEXIST; readdir 5 bytes 6e 66 5f c3 a9; _PC_CASE_SENSITIVE=0); LESSONS.md "Names an archive repeats, full and read-only volumes (2026-11-28)" ("No folding function matches every volume" (APFS folds full case (σ/ς, ß/ss) and composes; HFS+ keeps Kelvin and K apart; exFAT folds case but no diacritics; FAT folds no non-ASCII case; NFC/NFD are one name on all five volume types) -->

A trap for Swift programmers: Foundation's file APIs (`Data.write(to:)`, `FileManager.moveItem`) pass paths through
`fileSystemRepresentation`, which **decomposes** the name: a test that meant to create an NFC name created an NFD one.
Swift's `String ==` also treats NFC and NFD as equal, so comparing names that way hides the difference. Code whose
names' bytes matter makes files with `open` and `rename` (a Swift `String` passed as a C string keeps its bytes), and
compares paths by their `utf8`.
<!-- src: LESSONS.md "The archive-coverage set (2026-11-24)" ("Foundation's file APIs decompose names" (Data.write(to:), FileManager.moveItem, createFile(atPath:) pass paths through fileSystemRepresentation; compare paths by utf8: Swift's == treats NFC and NFD as equal) -->

#### 2.6 Extents, blocks, and sparse files

A file's data is a list of **extents**: each says "logical bytes `[offset, offset+length)` of the file are in physical
blocks starting at block `p`". A file written in one go on a quiet volume can be one extent however large; one grown by
many small appends is as many extents as the allocator could not extend. Reading a file means looking up its extents
(the file's range of fs-tree records) and reading those blocks. One extent record covers as much as there is in a row,
so what a file costs in metadata is the number of its pieces, not its size: a 1 GB file in one piece has one record, and
the same file in pieces of 64 KiB has 16,384.

**Blocks are given when data goes out, not when it comes in.** A `write` only fills pages of memory (1.3), and the file
system looks for blocks when those pages are written back. By then it mostly knows how much there is, and can take it in
a row. Three measurements show the habit, and where it ends:

- A file's allocated size, asked before an `fsync`, says nothing: five pieces of 16 KiB with gaps of anything from 4 KiB
  to 16 MiB between them all report 80 KB until then.
- A file that grows slowly gets more than it needs: 100,000 bytes written in 512-byte pieces over about 1.5 seconds took
  128 KiB, and never gave the rest back. Written within 0.1 s, or with the size set by `ftruncate` first, it took 100
  KiB every time.
- A program can ask for space in advance with `fcntl(F_PREALLOCATE)`, in one piece if possible. Writing 1 GB into the
  page cache takes the same 156 ms with it and without (Part II, 4.2), so an extractor gains nothing by asking.
<!-- src: Disk/RESULTS.md "2026-12-22: holes that stay holes" ("before it, every row says 80 KB"; M3 Ultra); LESSONS.md "A file that grows slowly keeps space it doesn't use (2026-12-22)"; Disk/RESULTS.md "2026-11-20: the package", "macOS APIs for large files" (8 MiB pwrites 124 / 156 ms, with F_PREALLOCATE 128 / 156); man 2 fcntl (F_PREALLOCATE, F_ALLOCATECONTIG); 16,384 = 1 GiB / 64 KiB. That blocks are chosen at write-back is inferred from the first measurement -->

An offset range of the file that has **no extent** is a **hole**, and reads as zeros: the file is **sparse**. The probe
wrote 5 bytes at offset 512 MiB of a 1 GiB file whose size had been set with a seek. `stat` reported 1,073,741,824 bytes
of size and 32 blocks of 512 bytes allocated (16 KiB, one page of the file's data), so `du` shows 16K, not a gigabyte.
APFS makes sparse files by leaving extents out; `fcntl(F_PUNCHHOLE)` takes the blocks of a range of an existing file
away again.
<!-- src: probe: dd if=/dev/zero of=sparse bs=1 count=0 seek=1073741824; 5 bytes at offset 536870912; stat -f 'size=%z blocks512=%b' -> size 1073741824, blocks512 32; du -h -> 16K (commands in the session, reproduced in probes/f.noindex); man 2 fcntl (F_PUNCHHOLE "Deallocate a region and replace it with a hole") -->

Leaving a gap is not enough to keep it, though. Writing five pieces of 16 KiB with a gap after each, and asking after an
`fsync` what the file takes, gives this (ideal: 80 KB):

| How the gap is made | 4 KiB gaps | 64 KiB gaps | 1 MiB gaps | 16 MiB gaps |
|---|---:|---:|---:|---:|
| `pwrite` beyond it | 100 KB | 400 KB | 5,200 KB | 80 KB |
| `F_PUNCHHOLE` before the next piece is written | 100 KB | 400 KB | 5,200 KB | 80 KB |
| `F_PUNCHHOLE` after the next piece is written | 80 KB | 80 KB | 80 KB | 80 KB |

Gaps under 16 MiB are filled with zeros when the file is flushed, presumably because a few zeros cost less than another
extent. Only a hole punched after the bytes behind it stays. Tar archives can carry sparse files, and Disk keeps their
holes to the block: it writes the pieces and the small gaps between them as one run, the gaps as zeros, and punches the
holes some megabytes behind. A tree of such files takes our tool 67 ms this way, against 102 ms for libarchive's
`bsdtar`. 7-Zip takes 54 ms, and writes 88 MB to the drive where ours writes the 20 MB that aren't holes.
<!-- src: Disk/RESULTS.md "2026-12-22: holes that stay holes" (the table, M3 Ultra) and "2026-12-22, late: sparse files written in stretches"; Unwrap/COMPARISONS.md "2026-12-31: 1.6.0" (row "tar sparse gnu": 0.067; `7zz` 0.054; `bsdtar`, libarchive's current one, 0.102; "`7zz` writes 88 MB to the disk where ours writes the 20 that aren't holes") -->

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
then grew independently (`echo more >> big2` made it 100,000,005 bytes, the original unchanged). Cloning a file costs
one inode and its extent records, wherever its size, but it is not free to *create at scale*: an extractor that clones
the identical files of an archive (Xcode has 67,065 duplicates among 126,205 files) managed only 23,000 clones a second
on 4 threads against 44,000 files created, so cloning would save the duplicates' compression but not time. A clone keeps
`decmpfs` and `UF_COMPRESSED` (the compression is data and attributes cloned together). Disk does not clone: the
measured difference was +26% (190 ms against 151 ms for 2,000 files of 32 KB).
<!-- src: probe commands: head -c 100000000 /dev/urandom > big; cp -c big big2; stat -f '%i' (inodes 541801660, 541801663); echo more >> big2 -> ls -l 100000005 vs 100000000 (probes/f.noindex session); NativeAEA/RESULTS.md "What didn't work" ("`clonefile` for duplicate files: Xcode has 67,065 duplicates (59,140 distinct contents in 126,205 files...) ran at 23,000 clones a second on 4 threads against 44,000 files created"); Disk/RESULTS.md "macOS APIs for large files" ("**Identical files:** `clonefileat` from the first, 2,000 x 32 KB: 190 ms against 151 ms written (+26%)") -->

Cloning crosses volumes only within one container, and only on APFS: `clonefile` across volumes of different
containers, or onto exFAT, fails (`EXDEV`, `ENOTSUP`), and a tool that wants a clone falls back to copying
(`copyfile(3)` with `COPYFILE_CLONE`).

#### 2.8 Snapshots, in passing

A **snapshot** is a read-only, frozen view of a volume's file-system tree at a moment, made by keeping a reference to
that moment's tree instead of copying it. Because later changes copy blocks rather than overwrite them (2.3), the old
tree stays whole. Snapshots cost nearly nothing to make and then **hold space**: the blocks a snapshot refers to cannot
be freed even when the files that used them are deleted. Time Machine's local snapshots and macOS updates use them
(`tmutil listlocalsnapshots` lists the first), and they are why deleting a large tree may not raise the free-space
figure (section 6). Nothing in extraction creates or depends on snapshots.

The object map (2.2) shows how little a snapshot has to be. Its entries are sorted by object and then by transaction, so
one node of the file tree can have several: as of transaction 90, as of 102, as of 117. A reader of today's tree takes
the newest. A reader of a snapshot made at 102 asks for "the newest up to 102" and finds the old blocks, by the same
lookup. So a snapshot is a transaction's number with a name and a date, and the promise not to throw away what that
number can still reach.
<!-- src: Apple File System Reference ("Snapshot Metadata": j_snap_metadata_key_t's identifier is the snapshot's transaction identifier; j_snap_name_val_t's snap_xid, "the last transaction identifier included in the snapshot"; "Object map B-trees are sorted by object identifier and then by transaction identifier"); tmutil listlocalsnapshots /System/Volumes/Data (ran on this Mac; the list printed no snapshot names beyond its header in the probe: the claim about local snapshots is general background) -->

#### 2.9 The space manager: which blocks are free

A container of 2 TB has about 490 million blocks of 4 KiB, and every write needs some of them, quickly, preferably in a
row. The **space manager** keeps that book, one for the whole container:

- The blocks are divided into **chunks**, and each chunk has a **bitmap**: one bit for each block, set while it's in
  use. One 4 KiB bitmap covers 32,768 blocks, 128 MiB of the drive.
- For each chunk it also keeps a count of its free blocks and where the bitmap is, so that a full chunk is passed over
  without looking at its bitmap.
- Blocks that were given up go to a **free queue** first, a tree sorted by transaction. They can be used again only when
  the transaction that gave them up is safely on the drive. Otherwise a crash could bring back a tree that names blocks
  which have been overwritten in the meantime.

The bitmaps are metadata like all else: a changed one is written to a new place, in the same transaction. The space
manager's own state is an ephemeral object, kept in memory and written with each checkpoint, since every transaction
changes it.

Two things follow for a program that makes files. All volumes of the container, and all threads that write to any of
them, take their blocks from this one book. And what it costs depends on how much is free: near the end of the space
there are fewer long runs to find (6.4).
<!-- src: Apple File System Reference ("Space Manager": "allocates and frees blocks where objects and file data can be stored. There's exactly one instance of this structure in a container"; chunk_info_t: ci_block_count, ci_free_count, ci_bitmap_addr; spaceman_phys_t: sm_blocks_per_chunk, sm_fq; "Free queue B-trees are sorted by transaction identifier and then by physical address"; nx_spaceman_oid: ephemeral). 490 million: 1,995,218,165,760 B / 4,096 = 487 million; 4,096 bytes x 8 = 32,768 blocks x 4 KiB = 128 MiB (arithmetic for one bitmap block per chunk; the chunk's size is sm_blocks_per_chunk). Why freed blocks wait is the reason the format implies, not a quote -->

#### 2.10 How large is this folder?

Ask the Finder for the size of a folder with 100,000 files and it takes a while, because the usual answer is a walk:
every inode below the folder, added up. APFS has a faster one, **fast directory sizing**, or **directory statistics**. A
folder that has it gets one more record, with the number of its items and the total size of everything below, kept up to
date with every change. Reading the size is then one lookup.

The price is paid by every change instead: a write to a file deep below must also correct the record of each folder with
statistics above it. Apple recommends it for folders with many files that change little, such as a user's Documents, and
against it for the likes of `/tmp`. It can only be turned on for an empty folder, which it then goes down from. An
extraction is the worst case, a tree where everything is a change, and Disk never asks for it. To show sizes while it
works, it counts what it writes itself (Part II, 1.5).
<!-- src: Apple File System Reference (j_dir_stats_val_t: num_children, total_size "of all the files stored in this directory and all of this directory's descendants", gen_count; INODE_MAINTAIN_DIR_STATS "must also be set on the directory's subdirectories"); https://developer.apple.com/library/archive/documentation/FileManagement/Conceptual/APFS_Guide/Features/Features.html ("Fast Directory Sizing": Documents, /tmp, only on empty directories); "Disk never asks": no use in Disk/Sources -->

#### 2.11 Encryption, and the sealed system volume

Both belong to the format, and neither needs anything from a program.

**Encryption.** A volume is encrypted with a **volume key**, or, on devices that have the hardware for it, with a key
for each file. The key itself is stored on the drive, encrypted with a second key, and that one is stored several times,
each copy locked with one thing that may open it: your password, or a recovery key. So changing a password rewrites a
few bytes and not two terabytes, and erasing a volume can be done by destroying the record that holds its keys. On a Mac
with Apple silicon, hardware encrypts what goes to the internal drive. What the page cache holds, and what a `write`
copies, is plain.

**The system volume** is mounted read-only, from a snapshot, and it is **sealed**: every node of its file tree carries
the SHA-256 hashes of its children, and the files' contents are hashed too. The root's hash, the **seal**, therefore
stands for every byte of the volume, and Apple signs it. The boot loader checks the seal before the kernel starts, and
the kernel checks data against the hashes as it is read. That's why your files are on another volume, joined to this one
by firmlinks (1.2), and why the system volume's free space is not yours to use (6.1).
<!-- src: Apple File System Reference ("Encryption": VEK, KEK, user password, recovery keys, keybags, "makes it possible to quickly and securely destroy the contents of an encrypted volume"; "Hardware encryption is used for internal storage on devices that support it"; "Sealed Volumes": btn_index_node_val_t holds the child's hash, "similar to Merkle trees"); https://support.apple.com/guide/security/signed-system-volume-security-secd698747c9/web ("the root node's hash value, called a seal, encompasses every byte of data in the SSV"; "On a Mac with Apple silicon, the bootloader verifies the seal before transferring control to the kernel"; "a kernel mechanism that verifies the integrity of the system content at runtime"); mount on this Mac (/dev/disk3s1s1 on / (apfs, sealed, local, read-only)). Per-file keys: reference, "Volumes that use per-file encryption require hardware encryption" -->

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

Measurements of whole extractions say the same at scale. Across all writers of an Xcode extraction (167,000 entries,
30,000 directories), the file-system calls took 33 s of thread time (summed across threads): `open` 11 to 20 s, the
three steps that store a file compressed (section 5: an attribute 10 to 18 s, a resource fork 6 to 10 s, and a flag 4 to
6 s), against 11 s of actually compressing the data. The kernel, not the codec, is where the time goes.
<!-- src: NativeAEA/RESULTS.md "The file system is the limit" ("Writers spent 33 s in file system calls in total (`open` 11-20 s, the `decmpfs` attribute 10-18 s, resource forks 6-10 s, `fchflags` 4-6 s; sums across threads, from the extractor's own timers), against 11 s compressing") -->

#### 3.2 How creation scales with threads, and why it peaks around 4 to 8

If one thread creates 20,000 files a second, eight threads should create eight times as many. They don't. A small
program whose threads do nothing but make files (or folders, or hard links) counts how many of each are done in a
second. The tables below have its numbers, and those of two older experiments; in each, look for the row where the rate
is highest.

<!-- viz: disk-a-create-scaling -->
Items made per second by threads that do nothing else, M3 Ultra (a text version of the figure; higher is better; two
rounds):

| Threads | New files | New folders | Hard links |
|---:|---:|---:|---:|
| 4 | 85,000–86,000 | 91,000–93,000 | 9,500–9,900 |
| 5 | 93,000–102,000 | 106,000–113,000 | 11,000–11,200 |
| **6** | **111,000–114,000** | **109,000–122,000** | **12,700–13,000** |
| 7 | 97,000–101,000 | 108,000–109,000 | 8,600–8,800 |
| 8 | 97,000–99,000 | 100,000 | 8,400–8,600 |
| 12 | 72,000–84,000 | 79,000–81,000 | |
| 16 | | | 2,900 |

The same with a 100-byte `write` into each file, 40,000 files, on a busier machine:

| Threads | One folder per thread | One folder for all |
|---:|---:|---:|
| 1 | 19,802 | 20,799 |
| 2 | 36,535 | not run |
| **4** | **51,042** | **54,232** |
| 8 | 38,013 | not run |
| 16 | 15,803 | 31,381 |

Disk's extraction of 20,000 small files with 24 writers, by how many may be in the file system at once:
1,491 ms (1), 848 (2), 526 (4), **499 (6)**, 522 (8), 618 (12), 612 (16).
<!-- /viz -->
<!-- src: Disk/RESULTS.md "2026-12-18: the passes' claims spread, and a width of their own", "The width" (M3 Ultra, macOS 27.3); probe probes/creates.c, M3 Ultra, load about 5 (40,000 files, one directory per thread: 1 thread 19,802/s, 2 36,535, 4 51,042, 8 38,013, 16 15,803; shared directory: 1 20,799, 4 54,232, 16 31,381); Disk/RESULTS.md "2026-11-20: the package" / "Writers and the file-system width" (20,000 files of 1-8 KB, 24 writers) -->

The shape is the same everywhere: the rate rises to a peak at 4 to 6 threads, and then it falls. It doesn't level off,
as it would if the extra threads had nothing to do: sixteen threads make hard links at less than a quarter of the rate
of six. The CPU time says what they do instead. Disk's 20,000 files take 1.55 s of it with one writer in the file
system, 2.83 s with six, and 5.47 s with sixteen, for the same files. Past the peak, threads wait for one another inside
the kernel, and much of that waiting is spinning, which burns CPU time.
<!-- src: Disk/RESULTS.md "2026-12-18" (`linkat`: 12.7–13.0 K at 6, 2.9 K at 16) and "Writers and the file-system width" (CPU (s) 1.55, 1.76, 2.07, 2.83, 3.57, 4.62, 5.47 at widths 1, 2, 4, 6, 8, 12, 16) -->

Section 2 says what there is to wait for. Each create changes these, and each presumably has its lock:

- **the folder**, which must not get one name twice;
- **the volume's file tree**, one for all folders: an inode and a directory entry go into its leaves, and a split
  changes the nodes above;
- **the open transaction**, one for the container, which has to know every block that changed;
- **the space manager**, one for the container, as soon as there is data.

Experiments rule two explanations out:

- **It is not the folder.** With a folder for each thread the peak is at the same four threads, and at sixteen the rate
  is lower than in one shared folder. A lock for each folder would no longer matter there, so what's contended belongs
  to the volume or the container.
- **It is not the number of cores.** The M3 Ultra has 24 performance cores and peaks at 6 threads. Six is the number of
  its cores that share a level 2 cache, which would fit a lock whose cache line travels between cores: cheap
  within a group of six, expensive between groups. That is a guess from one machine.
<!-- src: as above; Disk/Sources/Disk/Progress.swift (`DiskDefaults.passWidth`: "That a cluster is the limit is inferred from one machine"); Tools/probes/results/M3-Ultra-2026-12-30/machine.tsv (hw.perflevel0.cpusperl2 6); which structures a create changes: Apple File System Reference ("File-System Objects", "Space Manager", "Container"); that each has a lock is an inference, not read in code -->

APFS isn't open source, and we haven't identified the locks. The consequence doesn't depend on them: **a program that
writes many files must keep the number of threads inside file-system calls small, and do its CPU work (decompressing,
hashing, compressing) outside that limit.** Disk does this with **lanes**: a few threads that make all the calls that
touch the file system, while up to 24 writers decode and compress beside them. [Part
II](#part-ii-how-disk-writes-a-tree) describes them. Apple's `aa extract` shows what the other way costs: with 32
threads in file-system calls, it spent 347 s of system time on one Xcode archive.
<!-- src: https://developer.apple.com/library/archive/documentation/FileManagement/Conceptual/APFS_Guide/FAQ/FAQ.html ("An open source implementation is not available at this time"); LESSONS.md "Apple Encrypted Archives and the LZMA decoder (2026-11-18)" ("Apple's `aa extract`, 32 threads in the kernel: 47 s, 347 s of system time"; M3 Ultra) -->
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
- **Hard links are expensive** (267 to 301 µs each on one thread, 2.4): the largest serial phase of extracting Xcode.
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
`.NAME.partial-HOST.PID.START.RANDOM`, and when everything is written, `rename` it to its final name. A reader that
opens `NAME` sees either nothing (before) or the finished tree (after); a crash leaves only a staging directory, which a
later run recognizes by its name (this Mac, a process that has ended) and removes. The call is `renameatx_np` with
`RENAME_EXCL`, which fails with `EEXIST` rather than replacing an existing item, so publishing never overwrites
something you already have there (the Finder's `NAME 2` behavior: Disk tries `NAME 2`, `NAME 3`, and so on).
<!-- src: Disk/ARCHITECTURE.md "2. Paths and the destination" ("`Destination.staging(for:)` makes `.NAME.partial-HOST.PID.START.RANDOM` beside the final name ... `sweepAbandoned(in:)` takes only what an ended process of this Mac left; `publish(as:uniquing:)` renames it into place with `RENAME_EXCL` (`NAME 2`, `NAME 3` when taken, as the Finder names them"); Disk/Sources/Disk/Destination.swift ("Renames ... without replacing anything: `renameatx_np` with RENAME_EXCL"); Apple File System Reference (rename as a transaction) -->

Three limits: `rename` works only **within one volume** (`EXDEV` across volumes: a move across volumes is a copy then a
delete, and not atomic); a volume that lacks `RENAME_EXCL` (exFAT and FAT: `ENOTSUP`) needs a workaround (Disk makes a
placeholder exclusively and renames over it); and a rename of a directory to a **different parent** changes its `..`, so
the kernel needs write permission on the directory itself, not only on its old and new parents. Disk lends a read-only
directory its owner's write bit for the move.
<!-- src: LESSONS.md "exFAT, FAT, and what a volume refuses (2026-11-27)" ("`renameatx_np(RENAME_EXCL)` is `ENOTSUP`, so publishing a staging directory failed whatever the archive held"); Disk/ARCHITECTURE.md "2." ("`publishUnwrapped(as:)`... a read-only directory is lent its owner's write bit for the rename, since its `..` changes"); rename(2) (EXDEV) -->

#### 3.5 Why removing a big tree is expensive

Deleting is creation in reverse and costs about as much. Each file is a separate `unlink`: delete its directory entry,
decrement its link count, and (when no one else holds it open, and the count is zero) free its inode, extents, and
extended attributes, return its blocks to the space manager, and update the parent. Each directory is a separate
`rmdir`, and only an empty one can go, so a tree is removed from the leaves up. In the probe, removing 40,000 small
files took 1.8 s on one thread (22,000 a second, the same rate at which one thread created them: 20,000 a second), and
1.8 to 2.3 s however many threads had made them, as the removal was one `rm -r`.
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
- **Flags that refuse removal.** A file with `uchg` (`UF_IMMUTABLE`) or an immutable directory cannot be unlinked;
  extracted trees carry such flags, so `TreeRemoval` clears them on the way (4.3).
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
icons, menus, code). On APFS it is an extended attribute, named `com.apple.ResourceFork`, which may be large
(stream-based) and is addressed with a **position** (`fsetxattr`'s position argument writes into the middle of it). Disk
uses that position to write a compressed file's resource fork in pieces (section 5). Three behaviors are not obvious:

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
**AppleDouble** files (`._NAME` beside `NAME`, or under `__MACOSX/`): a small container of the Finder info, the resource
fork, and the extended attributes, which an extractor merges into the real file. On a volume that cannot hold extended
attributes (exFAT and FAT; some network shares) the kernel does the reverse itself: it stores each item's attributes in
a `._NAME` file next to it, so every item has a sibling, and `readdir` shows both.
<!-- src: Disk/Sources/Disk/AppleDouble.swift; LESSONS.md "exFAT, FAT, and what a volume refuses (2026-11-27)" ("Every item on such a volume has a `._NAME` file (the kernel's `com.apple.provenance` alone makes one), listed by `readdir`; a rename of `NAME` takes it along"); Disk/Sources/Disk/VolumeShortfalls.swift ("extended attributes and the quarantine are kept (in AppleDouble `._` files)") -->

#### 4.2 ACLs

Beyond the owner, group, and other bits of the mode, a file can carry an **access control list** (**ACL**): an ordered
list of entries, each allowing or denying specific rights (read, write, delete, add a subdirectory) to a user or group.
`ls -le` prints them; `acl_get_fd` and `acl_set_fd` read and write them. They are stored with the file, and extractors
apply them with a call per file, so a file with an ACL is more expensive (an ACL-bearing file in Disk's counts makes the
ACL calls and an extra reopen). A **deny-delete** entry on a hidden item can stop its own removal, which is why a
remover that clears flags must also expect ACLs.
<!-- src: acl(3); Disk/Sources/Disk/Metadata.swift (`Sys.aclSet(descriptor, acl!)`, "acl_set_fd"); Disk/RESULTS.md "Allocations" ("Extended attributes: 5,095 for 2,000 files (... and `acl_*` for ACLs only)"); Disk/RESULTS.md (suspicions list: "a deny-delete ACL on a hidden item stopped its removal (probed: the owner can't ...)") -->

#### 4.3 BSD flags

The **flags** word of an inode (`st_flags`; `chflags`, `ls -lO`) holds bits that modify how the file behaves. Two
groups: **user flags** (`UF_`), which the owner may set, and **system flags** (`SF_`), which only root may. The ones
that matter here, from `<sys/stat.h>`:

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

The change time is the one that surprises. It cannot be set, so an extracted file's change time is always the moment it
was extracted, and `ctime` after `touch -t` is now. It also means any later change to a file (a mode, a quarantine
attribute, a flag) moves `ctime` but not `mtime`. The creation time is rarely preserved by archive formats, but Disk's
`AttributeList` sets it when the entry has one (`ATTR_CMN_CRTIME`). Because setting times moves `ctime`, and some calls
set `mtime` as a side effect (`fchflags(UF_COMPRESSED)`), the **order** of the calls decides what the file ends up with:
Disk's order is create, contents, quarantine, then one `fsetattrlist` for the rest.
<!-- src: Disk/Sources/Disk/Metadata.swift (AttributeList.init(times:owner:mode:flags:): ATTR_CMN_CRTIME, ATTR_CMN_MODTIME, ATTR_CMN_ACCTIME, ATTR_CMN_OWNERID, ATTR_CMN_GRPID, ATTR_CMN_ACCESSMASK, ATTR_CMN_FLAGS in bit order); Disk/ARCHITECTURE.md "3. Metadata, in order" (the call order table); stat(2) (st_birthtimespec, st_ctimespec); the statement that ctime cannot be set is general POSIX background -->

Directories' times need care too: adding an entry to a directory changes its modification time, so a directory's time
must be set **after** everything in it is made (Disk's directory pass is the last of all: Part II, 6.4). Archive Utility
itself restores a `.xip`'s directory times before it writes the files, so only directories holding nothing but
directories keep them (1,877 of Xcode's 30,068); Disk restores them all and says so.
<!-- src: Disk/ARCHITECTURE.md "3. Metadata, in order" ("Directories get their mode, times, flags, and attachments last of all, deepest first, each depth in parallel"); LESSONS.md "Matching Archive Utility (2026-11-21, later)" ("Archive Utility restores a `.xip`'s directory times before it writes the files, so only directories holding nothing but directories keep them (1,877 of Xcode's 30,068, found by classifying every directory by what it holds). Nunarchiver restores all of them and says so.") -->

#### 4.5 Ownership and permissions

The **mode** is nine permission bits (owner, group, other times read, write, execute) plus **setuid**, **setgid**, and
the **sticky bit**. A new file's mode is the requested mode with the process's **umask** bits cleared; a tool that wants
the archived mode exactly sets it with `fchmod` afterwards. Ownership (`chown`) changes only as root. Disk's policy,
from `DestinationOptions`: apply the umask (read once with `getumask()`, never set: setting it is process-wide state) or
the archived mode exact; strip setuid, setgid, and sticky unless asked to keep them (a downloaded archive should not
create a setuid-root program); set owners only as root and only when asked.
<!-- src: Disk/ARCHITECTURE.md "3. Metadata, in order" ("Policies (`DestinationOptions`): the umask applied (read once with `getumask()`, never set) or the archived mode exact; setuid, setgid, and sticky stripped unless kept; owners only as root and when asked; `SF_` flags only as root; devices refused unless allowed"); open(2) (umask) -->

A directory's mode governs what can be done in it, not to it: without write permission on a directory you cannot create
or remove entries; without search (execute) permission you cannot look anything up. An archive may contain a read-only
directory with files inside it; the extractor needs to write there first. Disk lends such a directory `0700` while it
works and restores the archived mode at the end.
<!-- src: Disk/ARCHITECTURE.md "2. Paths and the destination" ("A directory that was there without its owner's read, write, or search ... is lent them (0700) for the entries that go in it and gets its own mode back at the end") -->

#### 4.6 Quarantine and provenance

When Safari, Mail, or any quarantine-aware app downloads a file, it sets the extended attribute
**`com.apple.quarantine`** on it. The value is four semicolon-separated fields: a hexadecimal flags word, a hexadecimal
timestamp, the name of the downloading app, and a UUID that Launch Services uses to find the origin (as commonly
documented: for example `0083;5f8d3c1a;Safari;8F3A…`). **Gatekeeper**, macOS's check of software that comes from elsewhere, reads it when a program, a document with active
content, or an installer is opened, and asks the user's permission ("downloaded from the Internet") for the first
launch. When an archive is quarantined, its contents should be: extracted files inherit the archive's quarantine, which
is what Archive Utility does, and what `Quarantine(copyingFrom:)` reads. (A `.xip`'s contents are the exception: Apple's
tool does not quarantine them.) Quarantining is one more `fsetxattr` per file, so it costs 13 to 17% of an extraction's
time; Disk does it in the writer, right after the contents, on the open file, rather than in a second pass over the tree
(which doubled the time of an 8,060-entry archive in the app).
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
supports `decmpfs` compression (`VOL_CAP_FMT_DECMPFS_COMPRESSION`), has extended attributes
(`VOL_CAP_INT_EXTENDED_ATTR`), hard links, `renamex_np` exclusion. exFAT and FAT lack hard links, FIFOs, most flags
(only `UF_HIDDEN` and `UF_IMMUTABLE` stick), `decmpfs`, and `RENAME_EXCL`, and keep attributes in `._` files. Disk asks
once per destination, retries what a volume refuses without it, and reports what fell short in `VolumeShortfalls` (hard
links made as copies, items made without their quarantine or flags) so a client can say so.
<!-- src: /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include/sys/attr.h (VOL_CAP_FMT_SPARSE_FILES 0x40, VOL_CAP_FMT_CASE_SENSITIVE 0x100, VOL_CAP_FMT_DECMPFS_COMPRESSION 0x10000, VOL_CAP_INT_EXTENDED_ATTR 0x4000); LESSONS.md "exFAT, FAT, and what a volume refuses (2026-11-27)" ("`link` and `mkfifo` are `ENOTSUP`; of the user flags only `UF_HIDDEN` and `UF_IMMUTABLE` stick ...; there's no `decmpfs` (`VOL_CAP_FMT_DECMPFS_COMPRESSION` off) ...; and `renameatx_np(RENAME_EXCL)` is `ENOTSUP`. Ask the volume (`fgetattrlist` capabilities) once per destination, and retry what a volume refuses without it."); Disk/Sources/Disk/VolumeShortfalls.swift -->

### 5. Transparent compression

APFS can store a file compressed and hand it to programs as if it were not. The program opens the file, reads it, and
sees its ordinary bytes and its ordinary size; the kernel decompresses behind the read. macOS's own system files are
stored this way (the OS installer compresses them), which is why `ls -lO /bin/ls` prints `compressed`. The feature is
called **decmpfs** (after `com.apple.decmpfs`, its attribute) and it was born in HFS+, then carried to APFS. It saves
space, and extraction tools that want a tree to look as Apple's tools would leave it must write the same forms. This
section explains the storage form exactly; the compression itself (the codecs) is BytesCompression's.
<!-- src: probe probes/decmpfs.c and `ls -lO` on /bin/ls, /usr/bin/true, Calculator (all `compressed`, type 8); sys/decmpfs.h in apple-oss-distributions/xnu (https://github.com/apple-oss-distributions/xnu/blob/main/bsd/sys/decmpfs.h, fetched 2026-12-12, copy at probes/ref.noindex/decmpfs.h) -->

#### 5.1 What a compressed file looks like to the file system

A compressed file differs from a plain one in four places, and no others:

1. Its **data fork is empty**: the file has no extents. `st_size` still says the uncompressed size (the number comes
   from the attribute below), so `ls -l` shows the logical size.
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

The whole attribute may be at most **3,802** bytes (`MAX_DECMPFS_XATTR_SIZE`): one of 3,803 can be set, without an error,
and the file then reads as nonsense. Apple's tools stop sooner: they put data inline only when the attribute, header
included, is at most 3,584 bytes.

An inline file isn't always smaller on the disk. APFS keeps an extended attribute in the file's own record only up to
128 bytes; a longer one takes blocks of its own. So a file of one block (4 KiB) whose attribute is longer than that takes
as much space as it would plain.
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

Which macOS **writes** depends on the tool: the OS installer and `xip --expand` use LZVN (type 8), `aa extract` uses
LZBITMAP (types 13 and 14, with a small file inline as 13), and `ditto --hfsCompression` and third-party tools such as
`afsctool` choose theirs (the zlib type 4 layout Disk writes is afsctool's). Which macOS **reads**: the kernel's decmpfs
reads all four codecs, inline and fork, and our tests write every form and read it back through the kernel. The xnu
header leaves the type space open ("additional types defined in AppleFSCompression project": `CMP_MAX 255`) and reserves
0x80000001 and 0x80000002 for **dataless** files, ones whose data is not local (iCloud, or a File Provider's
placeholders), where the header's size field also holds a count of children for a package.
<!-- src: xnu bsd/sys/decmpfs.h (enum CMP_Type1 = 1, "additional types defined in AppleFSCompression project", CMP_MAX = 255; DATALESS_CMPFS_TYPE 0x80000001, DATALESS_PKG_CMPFS_TYPE 0x80000002; DECMPFS_PKG_CHLD_COUNT); Disk/ARCHITECTURE.md "4. APFS compression" (policies and the codecs each matches); Disk/RESULTS.md "2026-11-20: the package" / "Kernel semantics checked first" (zlib type 4 "Yes, with afsctool's layout"); Disk/RESULTS.md "APFS compression" ("`DecmpfsTests.compressesAsAaExtractDoes`... `followsXipExpandsRules`"); LESSONS.md "The archive-coverage set (2026-11-24)" ("`ditto --hfsCompression` on one volume clones rather than compresses: make compressed fixtures with `aa extract -afsc CODEC -afsc-all`") -->

LZ4 is not among them: Apple's LZ4 is a very fast codec (1,026 to 1,284 MB/s a core as we measured it) with no decmpfs
type, so a file cannot be stored LZ4-compressed on the volume.
<!-- src: NativeAEA/RESULTS.md "What didn't work" ("LZFSE for the disk: ... (LZ4: 1,026-1,284, but no `decmpfs` type)") -->

#### 5.3 The resource fork: a table of chunks

A file's data is split into **chunks** of 64 KiB of *uncompressed* data; each chunk is compressed on its own, so the
kernel can decompress any chunk without reading the others (random access: a read near the end of a large file touches
only its chunk). The fork starts with a **chunk table**: for the Apple codecs (types 8, 12, 14), `chunks + 1`
little-endian 32-bit offsets from the start of the fork, the last being the end, then the chunks. Calculator's
executable has 53 chunks (3,464,848 / 65,536, rounded up): the first offset is 216 = 4 × (53 + 1), the table's own size,
and chunk 0 runs from offset 216 to 21,704, a 21,488-byte result for 65,536 bytes.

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
0x100, the chunk count and then little-endian (offset, size) pairs at 0x104, the chunks, and a 50-byte **resource map**
at M. The kernel refuses a fork without the map (`open` fails `EINVAL`), which is easy to mistake for type 4 being
unsupported.
<!-- src: Disk/ARCHITECTURE.md "4. APFS compression" ("zlib's (type 4) is the Resource Manager's, as afsctool writes it: a 256-byte resource header (big-endian: data offset 0x100, map offset M, data length M - 0x100, map length 50), the resource's length (M - 0x104) at 0x100, the chunk count and little-endian (offset, size) pairs at 0x104, the chunks, and a 50-byte resource map at M (the kernel refuses a fork without it: `EINVAL`)"); LESSONS.md "APFS compression's codecs, chosen (2026-12-05)" ("zlib's resource-fork form (type 4) works with afsctool's Resource Manager layout; the resource map at its end is required") -->

The fork's offsets are 32-bit, so a file can be stored compressed only while its fork fits: with the Apple codecs'
table, at most 65,531 chunks and about 4 GiB less 320 KiB. Larger files are written plain.
<!-- src: Disk/ARCHITECTURE.md "4. APFS compression" ("A fork's offsets ... are 32-bit: ... at most 65,531 chunks and 15 bytes, about 4 GiB less 320 KiB") -->

#### 5.4 How a compressed file is written

Writing a compressed file is not `write`. This is Disk's order, and the reason for each step:

1. `openat(O_CREAT | O_EXCL, mode | 0600)`: create an empty file, owner-writable (4.1: attributes check the mode).
2. `fsetxattr("com.apple.ResourceFork", chunks, position)`: the compressed chunks, written at their positions
   (`fsetxattr` calls of 16 chunks each in the measured configuration; the table's entries are written as each chunk's
   position is known, and the last writer completes it). Skipped for inline types.
3. `fsetxattr("com.apple.decmpfs", header [+ inline data])`: the 16-byte header (and the compressed bytes, for an inline
   file).
4. `fsetattrlist(... ATTR_CMN_FLAGS: UF_COMPRESSED ...)`: the flag, together with times and mode; **this** is what makes
   the file read back decompressed. Before this call the kernel treats the file as an empty plain file; after it, as the
   compressed one.
5. `close`.

Whether the pieces agree is only known when the kernel reads the file back, which is why Disk's tests read every
path's output through the kernel.
<!-- src: Disk/ARCHITECTURE.md "3. Metadata, in order" (the table: Create, Contents (`pwrite`, or `fsetxattr` of the fork and `com.apple.decmpfs`), Quarantine, one `fsetattrlist`, Close) and "4. APFS compression"; Disk/RESULTS.md "Calls per entry" ("APFS-compressed, fork: 5-6: `openat`, `fsetxattr` fork (one per 16 chunks), `fsetxattr` header, `fsetattrlist`, `close`"); LESSONS.md "Apple Encrypted Archives and the LZMA decoder (2026-11-18)" ("APFS compression (`decmpfs`) is three calls after `open`: the resource fork, `com.apple.decmpfs`, `fchflags(UF_COMPRESSED)`"); the statement about an empty file before the flag is the mechanism the order depends on, observed in these records ("the file reads back decompressed") but not separately probed -->

Each step has a constraint worth naming. Setting the **flag first** would make a file read as empty until the rest was
in place. Setting **`com.apple.ResourceFork` on a file already flagged compressed** makes the kernel decompress it (data
intact, `UF_COMPRESSED` cleared): Disk counts a file whose AppleDouble carries a resource fork as plain for this reason.
And **`fchflags(UF_COMPRESSED)` resets the modification time to now**, so the time must be set in the same call or
after.

Whether to compress a file is a decision per file. Apple's `aa extract` stores a file compressed only when the result
pays: the fork must be under 93% of the raw bytes (so incompressible data stays plain), and `xip --expand` skips files
of 16 KiB or less and PNGs and uses a rule on 4 KiB blocks (the fork's blocks at most four fifths of the file's),
because a fork that saves less than a block saves nothing on a volume that allocates in blocks. Disk reproduces both
rules byte for byte (tests compare against `aa` and Xcode's own `.xip`).
<!-- src: Disk/ARCHITECTURE.md "4. APFS compression" (the policy table: `.appleArchive`: "fork < 93% of the bytes"; `.xipExpand`: "fork's 4 KiB blocks <= 4/5 of the file's", "Skips <= 16 KiB, PNGs"); NativeAEA/RESULTS.md "Matching Apple's output" ("Apple's `aa extract` writes files as `decmpfs` type 13 when the attribute is at most 3,584 bytes, type 14 otherwise, and plain when the fork would be at least 93% of the raw size"); Disk/RESULTS.md "APFS compression" (byte-for-byte tests) -->

#### 5.5 The kernel decompresses on read

A program reads a compressed file with ordinary `read` or `mmap`. APFS sees `UF_COMPRESSED`, finds the `decmpfs`
attribute, and calls the decmpfs layer, which reads the chunk table, decompresses the chunks that cover the request into
cache pages, and returns them. The decompressed bytes are what the **page cache** (1.3) holds: a second read of the same
range is a cache hit like any other, and costs nothing extra. The decompression runs in the kernel, so a reader of
compressed files spends system time on it, not user time (inferred from where the code runs; we have not measured it).

Writing to a compressed file (or truncating it, or setting its resource fork) **decompresses it first**: the kernel
rewrites the file as plain data and clears the flag, and APFS does the rest. This is why a compressed file is
"mostly for files that do not change".
<!-- src: xnu bsd/sys/decmpfs.h (decmpfs_cnode, "decmpfs can only be used by thread-safe filesystems"); LESSONS.md "Disk as a whole, reviewed (2026-11-28, review 3)" ("setting `com.apple.ResourceFork` on an APFS-compressed file decompresses it"); the read path is described at the level of the decmpfs interface in xnu's bsd/kern/decmpfs.c (not read line by line for this document) -->

#### 5.6 What it saves, and what it costs

**Space.** Xcode 27.2's `.xip` holds 126,205 regular files. Apple stores 88,006 of them inline (type 13) and 37,881 in
resource forks (type 14), those 37,881 holding 9.45 GB of data in 3.12 GB of fork. Calculator's executable uses 1.41 MB
of its 3.46 MB. Small files gain most from being inline: they cost no extent, no block of their own beyond the
attribute, which rides in the fs-tree with the inode.

**Time to write.** A compressed extraction costs more calls (one or two more per file), CPU for the encoder, and the
same kernel contention as any create. On 2,000 files of 1 to 64 KB: plain 92 ms, LZBITMAP 125 ms, LZFSE 111 ms, LZVN 122
ms, zlib inline 104 ms; on an Xcode-like tree of 5,000 files, plain 239 ms and LZBITMAP 350 ms. The encoder is not the
limit: LZBITMAP compresses at 385 MB/s a core and LZFSE's 27% more CPU costs 0.2 s of Xcode's extraction, while zlib at
level 9 (1.7x zlib 6's CPU) costs 3 s for no space.

**Time to read.** Decoding is in the kernel and differs by codec: zlib decodes at about a quarter of LZBITMAP's speed
per core (reading Xcode back takes 5.1 s against 3.2 s), so Disk offers zlib as the smallest, not the default. LZVN and
LZBITMAP exist because a read of a system binary at every launch should be cheap.

Copying a compressed file keeps it compressed only if the copy carries the attribute, the fork, and the flag:
`clonefile` does, and so does `fcopyfile` with `COPYFILE_DATA | COPYFILE_XATTR` on APFS and HFS+ (onto exFAT it
decompresses). A copy that reads and rewrites the bytes writes a plain file.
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
purgeable); opportunistic 370.5 GB. `df -h` shows 347 GiB and 82% in use. The gap can be far wider: on another Mac, `df`
called the volume 98% full (17.7 GB free) while Finder said 274.8 GB was available, most of the difference being
purgeable.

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
cloned ten times uses a gigabyte, 2.7); sparse files use fewer blocks than their size (2.6); compressed files use the
fork's blocks, not their size (5.6); snapshots keep blocks of deleted files (2.8); and the volumes in a container share
one pool (2.1), so another volume's growth shrinks this one's free space with no change to anything on it. An extractor
that wants to "check there is room" has no exact answer in advance: the archive's uncompressed size is an upper bound,
and compression, clones, and sharing make the real number lower. Disk therefore refuses nothing in advance, as no
reference tool does, and reports the failure when the write fails.

#### 6.3 At `ENOSPC`

When an allocation fails, the call fails with **`ENOSPC`** (no space left on device), or `EDQUOT` when a user's quota is
what ran out. Three things are specific to APFS:

- **A clone can `ENOSPC` on overwrite** (2.7): `clonefile` allocates nothing, so a later write to a shared block needs a
  free block, which may not exist; the man page says so.
- **Deleting does not free instantly** (2.3): until the transaction commits and no snapshot refers to the blocks, they
  are not free. Space is freed in the background, and purgeable space is freed only when something asks.
- **exFAT and FAT answer `EINVAL`** where other volumes answer `ENOSPC` (a 256 KB exFAT image refused a write with 32
  KiB still shown free): Disk checks the volume's free space on an `EINVAL` and reports `ENOSPC` when that is the cause.

Disk's error type says a full volume plainly (`DiskError.isVolumeFull`: `ENOSPC` or `EDQUOT`, and the exFAT and FAT
`EINVAL` case), so a client's message can say "the volume is full" instead of naming the call that noticed. A cancelled
or failed extraction removes its staging directory (3.5).
<!-- src: man 2 clonefile (ENOSPC on overwrite); Disk/ARCHITECTURE.md "2. Paths and the destination" ("A full volume is `ENOSPC` or `EDQUOT` (`DiskError.isVolumeFull`), and on exFAT and FAT also `EINVAL` where the volume shows it full ... a 256 KB exFAT image answers `EINVAL` with 32 KiB shown free). Nothing is refused before writing: no reference tool does"); Disk/Sources/Disk/DiskError.swift (isVolumeFull, VolumeSpace) -->

#### 6.4 Why a nearly full volume slows kernel-heavy work

When free space is scarce, allocation takes more work: the space manager has fewer large free runs to choose from, finds
smaller ones, and the file system may purge or reclaim to make room. The same extraction takes more kernel time. On an
M1 Max whose volume was 98% full, every 32 MB extraction ran **5% more instructions** (kernel allocation), and a
parallel one **3 to 5 times slower**, which looks like a regression in whatever change you are testing. Freeing 20 GB
removed it. So check free space before believing a file-system benchmark, and run old and new builds interleaved.
<!-- src: LESSONS.md "The second cleanup pass (2026-11-22, late)" ("A nearly full volume inflates kernel-heavy rows. At 98% full, every 32 MB extraction read +5% instructions (kernel allocation) and a parallel row ran 3-5x slower, ... freeing 20 GB removed it. Check `Tools/disk-space` before believing a file-system row, and remove scratch trees ... when they're merged"); the mechanism (fewer large free runs) is general background on allocators, not measured here -->

### 7. Seeing file-system work

A few tools show all of this. They share the rule that the cheapest evidence is a **count**: calls
and instructions are stable between runs, and wall times drift 5 to 10% (file-system rows 20 to 40%).

**`time -l`: system time and instructions.** `/usr/bin/time -l COMMAND` reports user and system CPU time, peak memory,
context switches, and (on Apple silicon) instructions retired and cycles. For file-system work the split is the signal:
the probe's four threads creating 40,000 files and removing them showed 0.04 s user and 4.39 s system, and 24 billion
instructions retired. A program that spends its time in system calls shows a system time as large as its wall time or
larger (it is a sum over threads), and instructions per file in the hundreds of thousands, not hundreds.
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
- **A cold start differs from a warm one.** A benchmark's second iteration reads from the page cache (1.5); a clone's
  cache pages are its own.
- **A nearly full volume distorts** (6.4).
- **Provenance and the quarantine add calls**: a session started from a quarantined terminal adds `com.apple.provenance`
  to everything it creates (4.6), changing the attributes a test sees.
- **Compare file-system rows within one interleaved run**: file-system rows vary 20 to 40% between runs, counts under
  about 100 K instructions 10% between processes.

The next part, [Part II](#part-ii-how-disk-writes-a-tree), starts where these facts end: given a kernel whose creates
stop scaling at a few threads and whose every call has a cost, how Disk plans an extraction, schedules its writers and
lanes, and keeps the tree it makes safe.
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
expensive part is the file system, which Part I's ["3. Making many files"](#3-making-many-files) showed scales to only a
handful of threads. Disk's design is the arrangement of those parts so that no core waits for another and the file
system sees exactly as much concurrency as it can use.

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
  this machine, the performance cores that share one level 2 cache: a **cluster**).

Two thread counts matter and they are different on purpose. Writers do CPU work (decoding, compressing) and file system
work is serialized through lanes; so there are many writers and few lanes. A writer waiting for a lane is a suspended task, not a blocked thread: what the lane gets is a **continuation**, a handle with which whoever has it can wake the task again.
<!-- src: Disk/ARCHITECTURE.md §5 "The scheduler" (planner, queue, writers, lanes, passes), §7 "Concurrency rules followed"; Disk/Sources/Disk/Progress.swift `DiskDefaults` (writers = performance cores; fileSystemWidth max(2, min(5, clusterCores, performanceCores / 2))) -->

<!-- viz: disk-b-pipeline -->
One extraction, stage by stage, with the thread each stage runs on. A file's path goes from the planner into the queue,
a writer pops it, decodes, and compresses it, awaits a lane for the system calls, then calls `release(contents)` and
takes the next job; when the queue is drained the passes run:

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
| `waitingBytes` | a 64th of the memory, 64 MiB to 1 GiB | Finished files that may wait for the file system (section 5) |
| `restoresTimestamps` | `true` | Give everything the times its archive has for it, or the time it's made at |
| `stagingCapacity` | 1 MiB | The largest file gathered from several writes before it is written |

The path bytes of the queue can't be set from outside the package: no client needs to.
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
own** (LHA, for one), a source keeps a `PayloadPump` per writer and describes each entry as a **payload** (`Payload`): a
range of the mapped archive, its compression format (`nil` if stored), and its stated size. The pump decodes it a piece
at a time, checksums each piece, and hands it to a closure, and it decodes contents of 4 MiB and over in a child task,
so that decoding overlaps the writing. The stated size is never believed for memory: it must match at the end.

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
same directory (Part I, ["1. From `write` to the drive"](#1-from-write-to-the-drive), explains descriptors and the vnode
behind them). No path through the destination's parents is ever resolved again, so there is nothing to race.

The flags are the rest of the defense. macOS 27's kernel gives most path-taking calls a pair:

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

The property, from Part I's ["2. Inside APFS"](#2-inside-apfs): renaming a directory is one metadata transaction,
however large the tree inside it. The rename changes a directory entry in the parent and nothing beneath it. The
discipline is that nothing is extracted where the user can see it.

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
`fcopyfile` into an unlinked temporary file on the internal volume. On an M1 Max, from a cold exFAT image, the copy and
its first pass take 94 ms for 256 MB against 137 ms of page faults on the file; cached, 131 against 12. A clone would
cost nothing to make but has its own page cache (1.5 s against 46 ms for a cached gigabyte), and FAT has no clones. A
reader that can use positioned reads instead asks `InputFile.mappingCanFault`, which is stricter: it also counts
external disks and disk images, where removing the media under a mapping faults.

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

A file's data takes one of four routes, chosen by how the source delivers it:

| The source gives | Route | Copies |
|---|---|---|
| The whole file in one `output.write(span)` (the usual case) | `pwrite` straight from the source's memory | none |
| Several writes of a file up to 1 MiB | gathered in the writer's staging buffer, written as one | one |
| A larger file, or one of unknown size | streamed: each write goes out as it comes, or compressed a chunk at a time into the fork, 16 chunks per call | none |
| A large file whose parts are finished in no order | each part at its own offset, as it's ready (below) | none |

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
and mapping gain nothing either. `fsync` is never called: extraction needs no durability barrier, and `F_BARRIERFSYNC`
orders writes for durability rather than making them faster. (Part I's ["1. From `write` to the
drive"](#1-from-write-to-the-drive) explains where a `write` that returned has put its data.)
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

**Parts that come in any order.** Turns are right while the parts come nearly in order. Some archives can't give them
that way. A 2 GB file in a 7z archive, packed with 7-Zip's own settings, is compressed in blocks of 128 MB that don't
depend on one another, so 16 decoders can work on its 16 blocks at once. What they produce goes into **chunks** of 4 MiB
from a pool with a fixed number of them, so that memory stays bounded, and the file's one writer empties them.

Now let the writer insist on the file's order. It needs block 1's 32 chunks before any of block 2's. The decoder of
block 2 fills the six chunks it may hold and stops, as do the decoders of blocks 3 to 16. All wait for the writer, the
writer waits for decoder 1, and the blocks are decoded one after another on a machine with 32 cores. The archive took
6.59 s, where 7-Zip needs 1.16.

The file system doesn't ask for that order: `pwrite` takes an offset, and a file whose end is written before its
middle has a hole for a moment (Part I, 2.6). So the writer takes whichever chunk is ready and writes it where it
belongs:

```swift
// Native7z: writeInAnyOrder (trimmed)
for _ in chunks {
    let (index, chunk) = await table.takeAny(file: substream)        // the first that is there
    switch chunk {
    case let .failed(error): throw .source(error)
    case let .buffer(buffer):
        …
        checksums[index - chunks.lowerBound] = CRC32.checksum(bytes)
        …
            try await output.write(bytes, at: part.lowerBound - start)
        …
        table.giveBack(index, file: substream)                       // a decoder waits for this buffer
    }
}
var crc: UInt32 = 0
for index in chunks {
    crc = CRC32.combine(crc, checksums[index - chunks.lowerBound], secondLength: part(index).count)
}
```

The checksum of the whole file has to be computed in order too, or so it seems. But the CRC-32 of two pieces can be
joined from the CRC-32 of each and the second one's length, so each chunk is summed as it comes, and the sums are joined
at the end.

<!-- viz: disk-b-any-order -->
Three decoders, a pool of six chunks, and a file of 12 chunks (a text version; a model with small numbers: each decoder
has a block of four chunks, and may hold two):

| Step | The writer wants the file's order | The writer takes what is there |
|---|---|---|
| 1 | Each decoder fills its two chunks: 1, 2 · 5, 6 · 9, 10 | The same |
| 2 | The writer takes 1 and 2. Decoders 2 and 3 stand still: their chunks are full | The writer takes all six, each to its place in the file; the file has holes at 3, 4, 7, 8, 11, 12 |
| 3 | Decoder 1 makes 3 and 4, alone; the writer takes them | All three decoders go on: 3, 4 · 7, 8 · 11, 12 |
| 4 | Only now are 5 and 6 taken, and decoder 2 goes on, with decoder 3 still waiting | The last six are written, and the holes are filled: done |
| 5 to 6 | 7 and 8, alone; then 9 and 10, and at last 11 and 12 | |

In the file's order, decoding is done by one decoder at a time after the first step. In any order, by all three
throughout.
<!-- /viz -->
<!-- src: Native7z/Sources/Native7z/ContentSource.swift `writeInAnyOrder`; Segments.swift `takeAny(file:)`, `giveBack(_:file:)`; Native7z/RESULTS.md "2026-12-31: one large file, written in any order" ("every run reserves at most `capacity / decoders` chunks (6 of 4 MiB here, 16 at most)", "A run of 32 chunks stood still after its first 6"; 6.59 s before); the figure is a model -->

The results, in turn with 7-Zip, medians of 3 to 5 runs. Compare the two columns in the middle:

| Archive | In the file's order | In any order | `7zz x` |
|---|---:|---:|---:|
| One 2 GB file, blocks of 128 MB | 6.59 s, 775 MiB | **1.06 s**, 638 MiB | 1.16 s, 2,638 MiB |
| One 4 GB file, blocks of 128 MB | 12.34 s, 1,363 MiB | **1.61 s**, 1,167 MiB | 1.77 s, 4,458 MiB |

That is 6.2 and 7.7 times as fast, with less memory. It isn't free, though, and where nobody waits it costs: 4.8 GB in
blocks of 16 MB, which fit in what a decoder may hold, took a median of 0.88 to 1.15 s in any order, and 0.76 to 0.93 s
in the file's. APFS has more to do for pieces that don't follow each other. So a file is written this way only if all of
this holds:

- one of its blocks is longer than what a decoder may hold, so that order would make it wait;
- it is large (32 MiB or more), its size is known, and it isn't stored compressed (a fork's offsets depend on all chunks
  before);
- the volume leaves holes empty. exFAT and FAT don't: a write of 4 MB at position 400 MB first wrote the 400 MB before
  it as zeros, and took 177 ms. `FileOutput.takesAnyOrder()` asks the volume, and says no there.
<!-- src: Native7z/RESULTS.md "2026-12-31: one large file, written in any order" (the table; "Later the same day: only where a run is long": in order 0.76 to 0.93 s, in any order 0.88 to 1.15; `hasLongRun(file:)`; files of 32 MiB or more); Disk/RESULTS.md "2026-12-31: files written in any order" (exFAT: "4 MB at 400 MB: 177 ms, 408 MB written"); Disk/Sources/Disk/Writer.swift `takesAnyOrder()`; the README's rerun and COMPARISONS' full run have 1.060 and 1.267 s for the same archive -->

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

Part I's ["5. Transparent compression"](#5-transparent-compression) explained what APFS does: a compressed file has
`UF_COMPRESSED` set and its content stored in the `com.apple.decmpfs` attribute (small files, inline) or in the resource
fork (chunked, behind a table). The kernel decompresses on read. What it does not do is compress on write to a file you
create with `open`: a program that wants a compressed file must write the *stored form* itself and set the flag. Apple's
`aa extract`, `xip --expand`, and `ditto --hfsCompression` do this; so does Disk, byte for byte.

The forms, as `Storage.compressed(StoragePolicy)` writes them:

| Form | Where | Chunks | When it pays |
|---|---|---|---|
| Inline | the `com.apple.decmpfs` attribute: a 16-byte header, then one 64 KiB chunk | one, if the attribute fits: 128 bytes for a file of one block, 3,802 for a larger one | it always does then: a block or more is saved |
| Fork | `com.apple.ResourceFork`: a table of `chunks + 1` little-endian offsets, then each chunk compressed alone (or a raw marker and the bytes) | 64 KiB each | the fork under 93% of the file's bytes, and at least a block less (or, for `xip`, its 4 KiB blocks at most 4/5 of the file's) |

Apple's `aa extract` counts bytes, not blocks, and stores every file inline whose bytes get fewer. Of Xcode's 126,000
compressed files that's half for nothing: they take the block they would take plain, two system calls more to write, and a
decompression to read. Counting blocks leaves 61,000 compressed, takes 2% less of the disk, and saves a sixth of the
extraction's time.
<!-- src: Disk/RESULTS.md "2026-12-05" and "2027-01-01: files and decoding at once" point 1 (60,687 files for 125,890, 4,147.8 MB of blocks for 4,246.9, 1.3 s less of 8.5 to 9.1) -->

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
compressed by one writer: a 1 GB LZBITMAP file takes 2.6 s (16,384 chunks at about 400 MB/s). So a large file that is in
memory whole is better given to the planner in pieces.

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

Part I's ["3. Making many files"](#3-making-many-files) measured that APFS creation scales to a handful of threads and
then gets *slower*: past the peak, the extra threads only add contention inside the file system. Disk's design response
is to separate the thread count that is good for the CPU (many) from the one that is good for the file system (few), and
to make sure neither starves the other.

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
**lane** is a drain of the lanes' job queue: submitting work starts a lane while fewer than `width` are running, at the **quality of service** (the priority class) of the task that submitted it, and a lane ends when the queue is empty. Dispatch's pool of threads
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

*A closure per job allocates.* A job queued as a closure that outlives its function costs memory for what it captures, for the wrapper that resumes the submitter, for a second wrapper that fits the closure to a generic queue's way of calling it, and for the copy that `DispatchQueue.async` makes: 2,004 allocations per
1,000 jobs. `withoutActuallyEscaping` with an async body is worse (3,015). Disk's lane jobs carry their values in a
reused `LaneJob` node (224 bytes: 160 for the call, 64 for the result) from a free list under the lanes' `Mutex`, call
through a capture-free body (`any LaneCallable.Type`), and the submitter waits on an `UnsafeContinuation`. A lane is
started with `dispatch_async_f`, which Swift marks unavailable and the code declares with `@_extern(c,
"dispatch_async_f")` (a direct C call, no symbol lookup), so no block is copied either. (On Linux, where a
`DispatchQueue` is a Swift object and not the C queue, a lane start is a block of two allocations; a job still allocates
nothing.) That is about 5 allocations per thousand jobs instead of 2,004, and a disassembly of the functions that run,
submit, drain, and perform a job shows no call to `swift_allocObject`, `_Block_copy`, or `swift_task_create` (`xcrun
objdump -d` on the binary is enough to check). Dispatch's four system calls per job remain; persistent parked lanes
would trade them for semaphore traps.

With this and the writer sizing in section 1, extracting 20,000 small files takes about 100 to 600 allocations in all,
against 4,300 to 6,400 with a closure per job and writers started outright.
<!-- src: Disk/RESULTS.md "2026-12-05" bullet "`FileSystemLanes`" ("Dedicated threads … 2% faster … 7.44 against 7.60 s, 8.34 against 8.52 s … cost a one-file extraction 40% (141–145 against 100–104 µs); dispatch lanes with the first 4 jobs run on the caller: 101–107 µs. Kept: dispatch") and "2026-12-11 malloc round" bullet "Lane jobs without allocations" (224 bytes: 160 + 64; `dispatch_async_f` was found with `dlsym` then, and is declared with `@_extern(c)` now: Disk/Sources/Disk/Lanes.swift `dispatchAsyncF`; "Persistent parked lanes not adopted (they trade Dispatch's 4 syscalls per job for semaphore traps)"); LESSONS.md "Mallocs and system calls toward zero" ("per 1,000 jobs 2,004 mallocs; `withoutActuallyEscaping` with an async body 3,015 …; ~5 … ~2"; "Disk's 20,000-file rows went ~4,300–6,400 → ~100–600 mallocs"); Disk/Sources/Disk/Lanes.swift (doc comment of `FileSystemLanes`) -->

A lane job's rules follow from where it runs: it never waits for anything but the file system, and nothing is submitted
once the writers are done. In debug builds a job carries its submitter's injected faults and descriptor audit, which are
task-locals a lane's thread does not have.

#### 5.3 The width, and the measurements behind it

The width is `max(2, min(5, C, P/2))`, where P is the number of performance cores and C how many of them share a level 2
cache: 5 on the M3 Ultra (24 and 6), 4 on an M1 Max (8 and 4). Three sets of measurements show where it comes from. In
each, look for the fastest column or row, and at how little it wins by: a width that is one off costs a few percent, one
that is twice too large 10 to 20%.

The newest compares whole programs on macOS 27.3.1, extracting an SDK's 6,649 items from three formats, and 296,195
items from a 7z archive:

| Archive | 4 lanes | **5** | 6 | 8 |
|---|---:|---:|---:|---:|
| SDK, zip | 159 ms | **154 ms** | 162 ms | 165 ms |
| SDK, aar | 167 ms | **160 ms** | 172 ms | 173 ms |
| SDK, tar.gz | 169 ms | **160 ms** | 172 ms | 170 ms |
| 7z, 296,195 items | 10.88 s | **10.34 s** | 10.49 s | 10.49 s |

Five wins everywhere, by 1 to 8%. The two older sets have more widths, and show why.
<!-- src: Disk/RESULTS.md "2026-12-30: five lanes and six passes, again" (M3 Ultra, load 4 to 8); the percentages: 10.49/10.34 = 1.4%, 173/160 = 8.1%; Disk/Sources/Disk/Progress.swift `DiskDefaults.fileSystemWidth`; 4 for an M1 Max: Disk/RESULTS.md "2026-12-26: four file system lanes on the M1 Max"; "10 to 20%": the width table below, plain 4.99 to 6.04 s at 10 lanes (21%), compressed 7.36 to 8.69 (18%) -->

The second has a permit around each call instead of lanes, 20,000 files of 1 to 8 KB, and 24 writers:

| Width | 1 | 2 | 4 | 6 | 8 | 12 | 16 |
|---|---|---|---|---|---|---|---|
| Wall (ms) | 1,491 | 848 | 526 | **499** | 522 | 618 | 612 |
| CPU (s) | 1.55 | 1.76 | 2.07 | 2.83 | 3.57 | 4.62 | 5.47 |

and for an Xcode-like tree (5,000 files, 510 MB, LZBITMAP: compression is the CPU work): 518, 372, **337**, 362, 375 ms
at widths 2, 4, 6, 8, 12, against 2.24, 2.59, 2.95, 3.53, 4.19 s of CPU. The real Xcode takes 11.2 s at width 4, 9.9 at
6, 10.5 at 8, and 11.3 at 12. In every case the same shape: wall time falls to a peak, and past the peak CPU
time grows faster than wall time falls, which is contention inside APFS.

The third is Xcode's `.aea` with lanes. The best width is lower, since the lanes' threads do nothing but make calls.
Look at how system time grows with every one of them:

<!-- viz: disk-b-width -->
Four archives by the number of lanes, 4, 5, 6, and 8, as in the table above: an SDK as zip 159, **154**, 162, and 165
ms, as aar 167, **160**, 172, and 173 ms, as tar.gz 169, **160**, 172, and 170 ms; a 7z archive of 296,195 items 10.88,
**10.34**, 10.49, and 10.49 s.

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
cluster's performance cores, at most half of them all, clamped to 2 through 5: 5 here, and 4 on an M1 Max, where
archives of small files take 7 to 22% less time than with 2. Other machines aren't measured, so `fileSystemWidth` is a
setting.
<!-- src: Disk/RESULTS.md "2026-12-26: four file system lanes on the M1 Max" (least of nine alternated runs: ZIP −22%, ZIP with attributes −7%, tar.gz −7%, 7z −20%) -->

The permit tables show the other half: writers are not limited by the width. With the width at 6, writers of 1, 2,
4, 8, 16, 24, 32 took 1,555, 890, 479, 520, 485, 499, and 493 ms for 20,000 small files: small files need no more than
four writers in the kernel, and "more writers than the width only help when there is CPU work" (decoding, compressing).
That is the point of the separation.

The post passes have a width of their own, because they run with the machine to themselves and have no decoders to leave
cores for. Threads of their own (no Disk code) doing `linkat`, file creation, and `mkdirat` all peak at **6**, the
performance cores of one L2 cluster on the M3 Ultra, and fall at 7 (links 12.7 to 13.0 K a second at 6 against 8.6 to
8.8 K at 7; creation 111 to 114 K against 97 to 101 K). The Xcode RC `.xip`'s hard-link pass took 3.0 to 3.1 s at 5
workers and 2.8 s at 6, then 3.3 to 3.7 s at 7. The writers' lanes stay at 5, where decoders compete for the cores (an
SDK tarball took 163 to 181 ms at 5 lanes and 179 to 206 ms at 6). So `passWidth` defaults to the cores of one cluster
(`hw.perflevel0.cpusperl2`, at least 2); that a cluster is the limit is inferred from this one machine. Over folders
alone the number matters little: passes of 4, 6, and 8 workers took 160, 158, and 159 ms.
<!-- src: Disk/RESULTS.md "2026-12-30: five lanes and six passes, again" (passes over directories, 4, 6, 8: 160, 158, 159 ms); "2026-12-18: the passes' claims spread, and a width of their own" (the thread table; "The `.xip`'s pass, spread: width 3 4.5–4.8 s, 4 3.6 s, 5 3.0–3.1 s, **6 2.8 s**, 7 3.3–3.7 s"; "SDK tar.gz 163–181 ms at 5, 179–206 at 6"); Disk/Sources/Disk/Progress.swift `DiskDefaults.passWidth` doc comment -->
<!-- src: Disk/RESULTS.md "2026-11-20: the package" §"Writers and the file-system width (`syscalls` baseline, p50 of 3, under load)" (both tables; "Writers at width min(6, writers): 1: 1,555 ms; 2: 890; 4: 479; 8: 520; 16: 485; 24: 499; 32: 493"; "more writers than the width only help when there's CPU work"; "Both agree with NativeAEA on Xcode (width 4: 11.2 s, 6: 9.9 s, 8: 10.5 s, 12: 11.3 s)"); Disk/Sources/Disk/Progress.swift `DiskDefaults.fileSystemWidth` doc comment (5 "the fastest or equal to it plain, compressed, and quarantined"; "Other machines aren't measured"); NativeAEA/XIP-REPORT.md (width table for xip) -->

#### 5.4 Prepared files: writers that don't wait for the file system

Think of an archive like Xcode's: a hundred thousand small files, then a few thousand large ones. The small files cost
the cores little and the file system a lot; the large ones are the other way around. If a writer waits until its file is
on the disk before it decompresses the next one, each half of the extraction waits for the other: first the cores are idle
because every writer waits for a lane, then the lanes are idle because no writer has finished anything. An M3 Ultra used
less than a quarter of its cores for two thirds of Xcode's extraction that way.

So a writer doesn't wait. A whole file of up to 1 MiB is compressed *on the writer* and copied, with its path and all that
making it needs, into the writer's **block** of memory, as a record. The writer publishes the record and goes on with the
next job; a lane takes it and makes the file, with nobody waiting. These are **prepared files**. The cores run ahead of
the file system through the small files, and the file system catches up while the cores work on the large ones.

What runs ahead has to end somewhere. Blocks are 1 MiB, and there are as many as a 64th of the memory holds (1 GiB at
most); a writer that finds none free waits for one. That wait always ends, by two rules: a writer gives up its full block
before it waits for another, and a lane waits for nothing but the file system. When the extraction stops, because a file
failed or the person cancelled it, the records nobody has taken are dropped at once, which frees the blocks without a
single system call.

Two details decide what this gains:

- **Who sleeps has to be woken, for about 5 µs.** A small file takes 18. If a lane slept whenever it had caught up, each
  file would wake it again. So the last lane, and the first writer without a job, look again for about 30 µs before they
  sleep, and a lane takes up to eight records at a time when many wait.
- **Somebody may wait for one particular file**: an entry that replaces an earlier one of the same name has to know that
  the earlier one is finished. While anyone does, lanes take records and the large files' writes in turns, so neither
  kind can hold up the other.

A folder's quarantine mark is a record too. The planner makes each folder itself, since what goes in it needs it, but
leaves the mark to the lanes, before all files: 30,000 marks set by the one planner were more than a second for which
everybody waited.
<!-- src: Disk/ARCHITECTURE.md §5 "Prepared files"; Disk/RESULTS.md "2027-01-01: files and decoding at once, and no block spent on nothing" (points 2 and 3; prices: plain up to 4 KiB 18 µs; the waking paragraph); Disk/Sources/Disk/PreparedFiles.swift, Lanes.swift -->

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
files. Nothing in the process shows the contention, because it is inside APFS: a second Xcode archive beside the first on
the same volume gains nothing (two together take as long as two in turn), and four together take longer than in turn.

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
of the disk over one core's decoding rate. Nothing is written only to measure, so a process's first GiB to a volume goes
without.
<!-- src: Disk/Sources/Disk/WriteRate.swift (`WriteRateMeter`, `Destination.storage`); Disk/ARCHITECTURE.md §7 ("A container's speed is found from the writes extractions make"); LESSONS.md "Decoder counts from what takes the output (2026-12-21)" -->

### 6. Metadata after the data

A file is not finished when its bytes are written. It needs a mode, times, owner, BSD flags, extended attributes, an
ACL, and a quarantine. Part I's ["4. Metadata"](#4-metadata) is the reference for what each is and where APFS keeps it.
This section is the *order* and the *call count*, which is where the cost is.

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
| Three extended attributes | 7 | `openat`, `pwrite`, 3 `fsetxattr`, `fsetattrlist`, `close` |
| The same, set in a pass of its own | 11 | `openat`, `pwrite`, `fstat`, `close`; later `openat`, `fstat`, 3 `fsetxattr`, `fsetattrlist`, `close` |
| Hard link | 1 | `linkat` |
| A writer with separate calls, compressed | 6 to 8 | `open`, fork, header, [quarantine], `fchflags`, `fsetattrlist`, [`fchmod`], `close` |
<!-- /viz -->
<!-- src: Disk/RESULTS.md "2026-12-26, evening: extended attributes set by the writers" (2,000 files x 3 attributes: 22,000 → 14,000 calls, 11 → 7 a file: "the writer's `fstat`, for the pass to know the file by, and the pass's `openat`, `fstat`, `close`"; counts, the same on every Mac); "2026-11-20: the package" §"Calls per entry (`Disk syscalls`, exact, from the `syscalls` baseline)" (table; "Against NativeAEA's writer … 6–8"; "raw-call probe … 173 ms (p0), 12,000 process syscalls, 2.48 G instructions; one `fsetattrlist` 159 ms (−8%), 8,005 syscalls, 2.14 G (−14%)") ; Disk/ARCHITECTURE.md §3 "Metadata, in order" (the table, `fchflags` "62,000 kernel instructions less", "keeps the times given") ; counts of calls, not times -->

The per-file counts are the right metric for this work: a small file costs about a million instructions, almost all of
them the kernel's (the next section's tables say so), and Part I's ["7. Seeing file-system
work"](#7-seeing-file-system-work) shows how to count them (a System Trace).

#### 6.2 Deferred metadata

Extended attributes that are known when a file is planned are set by its writer, on the descriptor it already has. That
matters more than the number of attributes: reopening 2,000 files for it took four more calls a file and, on an M1 Max,
11% more time.

Some metadata cannot be set while the writer holds the file, though, and some must not be. Files with an ACL, with
attributes that the archive gives only later or that hold a resource fork (`attachments: true`), and hard-link targets
with locking flags are written owner-writable with only `UF_COMPRESSED` set.
<!-- src: Disk/RESULTS.md "2026-12-26, evening: extended attributes set by the writers" (M1 Max: wall 131 → 116 ms least, −11% by both; 22,000 → 14,000 calls); Disk/ARCHITECTURE.md §3 "Extended attributes known when a file is planned" --> A pass after the writers applies the blobs, then the rest in one call, so their times are set *after* the flags and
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

What it costs: the quarantine is one more call per entry, and measured 13 to 17%: 568 and 576
ms against 508 and 486 ms for 20,000 small files, and 8.50 against 7.50 s on Xcode's compressed `.aea`. It is on only
when the source has a quarantine to give.
<!-- src: Disk/Sources/Disk/Metadata.swift `Quarantine` (`init?(copyingFrom:)` getxattr 1,024 bytes; `apply(_:)` fsetxattr; `apply(path:)` setxattr with `XATTR_NOFOLLOW_ANY`); Disk/ARCHITECTURE.md §2 bullet "Metadata by path" (`/.vol/DEV/INO/RELATIVE`) and §3 policies; Disk/RESULTS.md "2026-12-05" bullet "Directories quarantined at creation" ("4.3 million attempts to redirect it with a concurrent rename landed none elsewhere") and "2026-11-20: the package" §"Options, interleaved" (568 / 576 ms against 508 / 486; "The quarantine costs 13–17%"); LESSONS.md "The Disk package and the Nunarchiver app" ("A quarantine belongs in the writers, not in a walk afterwards … doubled an 8,060-entry archive's time in the app"); NativeAEA/RESULTS.md (8.50 s quarantined vs 7.50 s) -->

#### 6.4 The post passes, in order

After the queue drains, `Planner.finish()` runs the work that depends on files existing, in an order that is a
dependency order, each timed as an `ExtractionPhase`:

1. Links that leave the destination are struck first (checked against the whole plan, section 2.5), and attachments
   recorded before their file was planned (a tar's `._NAME` ahead of `NAME`, or the `._l` of a hard link `l`) are
   matched to the file planned there since.
2. **File copies** (RAR's), before the hard links so a link to a copy links the copy.
3. **Hard links**, one `linkat` each, only to a file the plan wrote. A link the volume refuses (`ENOTSUP` on exFAT and
   FAT, `EMLINK`) becomes a copy, made after the deferred pass.
4. **Special files** (FIFOs and devices), then **symbolic links**, then hard links *to* symbolic links.
5. The **deferred pass**: attachments, then the final metadata call (section 6.2).
6. **Refused links' copies**, after the deferred pass so their targets are finished.
7. **Directories**: mode, times, flags, and attachments, last of all.

Why directories last: creating, removing, or renaming an entry changes its parent's modification time, so a directory's
time set before its children are made is overwritten by the first child. Once everything is made, setting the times and
mode of one folder doesn't touch the folder it's in, so nearly all of them can be finished in any order, in parallel.
Only those whose mode may lock their owner out have to wait for the rest, and go deepest first: once such a folder is
closed, nothing inside it can be reached by path. A directory made earlier as a file's parent, or one that was there
already, has the mode its `mkdir` gave it, so a directory the archive lists later (or lists at all) gets the entry's
mode whoever made it. A read-only directory the user already had is lent its owner's read, write, and search bits (0700)
for the entries that go in it, and gets its own mode back at the end, after a failure too.

A directory that needs only attributes costs one `setattrlistat(root, "path/", FSOPT_NOFOLLOW | FSOPT_NOFOLLOW_ANY |
…)` instead of `openat`, `fsetattrlist`, and `close`. The trailing `/` matters: `FSOPT_NOFOLLOW_ANY |
FSOPT_RESOLVE_BENEATH` accept any non-link, including a hard link to a file outside the destination swapped in at a
directory's name, and the slash makes the call resolve only a directory.

Each pass runs on `passWidth` workers (six here) that **claim** items, checking for cancellation and a stop before each
(`forEachClaimed`, so a slow call, a copy, holds up no one), and the claims are **spread**: claim `k` is item `(k %
workers) * stride + k / workers`, so the workers start `stride` items apart and stay apart. Claimed in plain order they
all work on neighboring items, and neighbors share files and folders. The Xcode `.xip`'s 26,164 links are in archive
order, not path order: 65.7% name the same file as the link before (up to 116 links to one file, from sibling SDKs) and
the next file's links go into the same folders. Claimed in order, the pass took 5.9 to 6.3 s; spread, 3.2 s; spread over
six workers, 2.8 s. Grouping each file's links on one worker gained nothing more, so the pass claims items, not runs: no
scan, no array. The arithmetic has to leave nothing out: a test runs widths 1 to 7 over 13 links and 7 folders, whose
remainders a wrong count of slots would skip.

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

*The numbers lie in both directions.* Part I's ["6. Space"](#6-space) explains purgeable space and APFS's accounting.
`df` and `statfs`'s `f_bavail` count only blocks free *now*, not the purgeable space the system frees on demand: one
Mac's volume read 98% full (17.7 GB free) by `df` while Finder, and the "available for important usage" capacity, said
274.8 GB. Judge whether a large write fits by the *available* figure; "free now" is what the kernel sees at once. And on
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

A nearly full volume also confuses *measurements*, as Part I's 6.4 shows: at 98% full, a parallel extraction ran 3 to 5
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
block, and prepared files reuse the writer's.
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
Two sweeps of the same 20,000-file extraction, M3 Ultra, wall ms (lower is better), with a permit for each call, not
lanes:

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
the same archive expanded into a fresh folder, the mean of several runs in turn, M3 Ultra, macOS 27.3.1, archives in the
page cache. The SDK tree is 6,649 items and 91 MB. `unwrap` is our command-line tool, run as the app runs it (`unwrap
ARCHIVE`: beside the archive, through a staging folder renamed into place), version 1.6.0. Beside its time with every
core is its time with one decoder and one writer, to compare with tools that use one thread. The others are fastest
first.

| Archive | `unwrap` | One decoder | Others |
|---|---:|---:|---|
| SDK tree, zip | 0.186 s | 0.480 s | `ripunzip` 0.466 s, `bsdtar` 0.774 s, `7zz` 0.790 s, `unzip` 1.091 s, `ditto` 1.690 s |
| SDK, 7z (LZMA2) | 0.245 s | 0.461 s | `7zz` 0.785 s |
| SDK, aar | 0.186 s | 0.446 s | `aa` 1.053 s |
| SDK, tar | 0.203 s | 0.464 s | `gtar` 0.503 s, macOS's `bsdtar` 0.647 s |
| SDK, tar.gz | 0.202 s | 0.462 s | `gtar` 0.543 s, macOS's `bsdtar` 0.644 s |
| SDK, tar.bz2 | 0.216 s | 0.511 s | `lbzip2` with `gtar` 0.575 s, macOS's `bsdtar` 1.620 s |
| SDK, tar.xz | 0.253 s | 0.479 s | `gtar` 0.570 s, macOS's `bsdtar` 0.953 s |
| 7z of large files, 4.8 GB out | 0.766 s | 7.590 s | `7zz` 1.192 s |
| One 2 GB file, 7z | 1.060 s | 7.896 s | `7zz` 1.267 s |
| One 2 GB file, `xz -9` | 2.303 s | 8.373 s | `7zz` 1.575 s, `xz` 2.685 s |
| RAR5, solid, 1.78 GB out | 0.936 s | 0.931 s | `unrar` 1.244 s, `unar` 3.767 s |
| RAR5, 7 volumes, 2.66 GB out | 0.424 s | 3.799 s | `unrar` 7.505 s, `unar` 11.805 s |

<!-- src: Unwrap/COMPARISONS.md "2026-12-31: 1.6.0, against 1.5.0 and every other tool", second table (rows SDK zip (ditto -c -k), SDK 7z, SDK aar, SDK tar, tar.gz, tar.bz2, tar.xz, big.7z, one 2 GB file.7z, one 2 GB file, xz -9, VTK RAR5 solid, sg2 RAR5); output sizes from the 2026-12-22 table of this document (Unwrap/COMPARISONS.md) -->

Read the SDK rows together: seven formats, from no compression at all to LZMA2 and bzip2, and nearly one time, 0.19 to
0.25 s. That is the file system's time for 6,649 items. With one decoder and one writer it's 0.45 to 0.51 s, again
whatever the format, and still ahead of the tools that use one thread, `gtar` by the least (0.464 against 0.503 s for
the plain tar). Where one file is large, decoding decides instead. There 7-Zip is ahead of us on the `xz -9` file: its
decoders took 2.6 GB of memory, ours may take 2.
<!-- src: as above ("one 2 GB file, xz -9": new 1,958 MiB, `7zz` 2,635 MiB; "the 2 GiB it may take for blocks is what holds it back") -->

Small archives are another case where others win: for a file of a few kilobytes ours takes about 5 ms, `unzip` and
`gtar` 2 to 3. Nearly all of ours is the launch: listing an archive with one file, with nothing to write, takes 4.9 ms
(Part III, 9).
<!-- src: as above, "Where it's behind" ("ours needs about 5 ms for the smallest, `unzip`, `tnef`, `gtar` and `unrar` 2 to 3") -->

**Xcode's archives**, the same run. The columns to compare are the time and the cores that were busy; the last one says
what a tool leaves out:

| Xcode 27.3 RC `.xip` | Time | Cores busy | Memory | Does less |
|---|---:|---:|---:|---|
| `unwrap` | **11.1 s** | 12.7 | 1,257 MiB | |
| `unxip -c` | 20.6 s | 6.1 | 2,755 MiB | doesn't compress; checks nothing, sets no dates |
| `unxip` | 22.7 s | 8.7 | 2,854 MiB | checks nothing, sets no dates |
| `xip --expand` (Apple) | 50.0 s | 3.8 | not measured | |

| Xcode 27.3 RC `.aea` | Time | Cores busy | Memory | Does less |
|---|---:|---:|---:|---|
| `xaea` | **7.3 s** | 13.6 | 4,932 MiB | may store files as LZ4, sets no dates |
| `xaea`, LZBITMAP | 7.4 s | 13.8 | 4,854 MiB | sets no dates |
| `unwrap` | 8.8 s | 12.6 | 1,237 MiB | |
| `aa extract` (Apple) | 42.9 s | 9.7 | 1,277 MiB | |

<!-- src: Unwrap/COMPARISONS.md "2026-12-31: 1.6.0" (rows Xcode_27.3_Release_Candidate.xip: 11.140 (12.7), 1257 MiB; `unxip -c (nor compresses)` 20.572 (6.1), 2755; `unxip (checks nothing, no dates)` 22.725 (8.7), 2854; `xip` 50.049 (3.8); .aea: 8.814 (12.6), 1237; `xaea (LZ4 too, no dates)` 7.262 (13.6), 4932; `xaea, LZBITMAP (no dates)` 7.401 (13.8), 4854; `aa` 42.923 (9.7), 1277) -->

The `.xip` is 4.5 times as fast as with Apple's tool, and the difference is parallelism: `xip` has 3.8 cores busy, ours
12.7. `unxip` has many cores busy too, but doesn't limit how many threads are in the file system. In an earlier run its
system time was 73 s, and ours 36 s: that is the contention of section 5.3, paid in CPU time. On the `.aea`, `xaea` is
1.2 times as fast as we are, with four times the memory and without setting the files' dates.
<!-- src: NativeAEA/XIP-REPORT.md "Results" and "Why it's faster" (unxip 126 + 73 s, nunarchiver 111 + 36 s; "No limit on concurrent file system calls"; Xcode 27.2 RC, M3 Ultra, with permits at width 6); 50.049 / 11.140 = 4.49, 8.814 / 7.262 = 1.21, 4932 / 1237 = 3.99 -->

**Archive Utility on Xcode's archives**, each run on its own copy. Its time is from launch to quit,
and so is the app's in the middle column. It was measured on macOS 27.2.1, the app on 27.3.1:

| Archive | Archive Utility | Unwrap, launch to quit | Unwrap's own log |
|---|---:|---:|---:|
| `.xip` (167,526 items, 9.57 GB) | 53.76 to 53.98 s | 11.3 s | 9.9 s |
| `.aea` (167,552 items, 10.43 GB) | 72.16 to 73.05 s | 9.9 s | 8.5 s |

<!-- src: Unwrap/RESULTS.md "2026-12-13: 1.2.0 against 1.1.2", "Archive Utility on the RC archives" (M3 Ultra, 27.2.1); "2026-12-31: 1.6.0's app" (`.xip` 9.9 (11.3), `.aea` 8.5 (9.9), fastest of three or more, read from the disk) -->

Lanes change no output: every extraction's tree (every attribute, and the contents' hashes) is the same with them and
without.
<!-- src: NativeAEA/RESULTS.md "2026-12-05 (later): faster than xaea everywhere; lanes, the tail, MAC-only verification" ("Every extraction's manifest … is byte-identical") -->

#### 8.4 Xcode, end to end

Xcode's archives are the stress case: about 167,000 items (about 30,000 of them directories), 10 GB written, about
26,000 hard links, and 27,035 files that compress under Apple's rules. The figure puts the four ways to expand them side
by side, all on the M3 Ultra: the command-line tools from one run on macOS 27.3.1 (the whole process, archives in the
page cache), the app by its own log (the fastest of three, archives read from the drive), and Archive Utility on macOS
27.2.1.

<!-- viz: disk-b-xcode -->
Xcode 27.3 release candidate, seconds (lower is better):

| Archive | Archive Utility | Apple's command-line tool | `unwrap` | Unwrap app |
|---|---:|---:|---:|---:|
| `.xip` (167,526 items, 9.57 GB) | 53.76 to 53.98 | 50.05 (`xip --expand`) | 11.14 | 9.9 |
| `.aea` (167,552 items, 10.43 GB) | 72.16 to 73.05 | 42.92 (`aa extract`) | 8.81 | 8.5 |
<!-- /viz -->
<!-- src: Unwrap/COMPARISONS.md "2026-12-31: 1.6.0" (`unwrap` 11.140 ± 0.643 and 8.814 ± 0.479; `xip` 50.049; `aa` 42.923); Unwrap/RESULTS.md "2026-12-31: 1.6.0's app" (9.9, 8.5) and "2026-12-13" (Archive Utility, 27.2.1, `open -W`, launch to quit) -->

Where does a 10 second extraction spend its time? The tool can say how long each stage took. This is from an earlier
run, of Xcode 27.2's `.xip` in 9.87 s, with a permit for each call and at most six at a time, not lanes. Look at the
last item:

- **The walk: 6.58 s.** 5.36 s of it waiting for decoded blocks. Decoding alone takes 2.1 s; the blocks are held by
  writers until their files are written, so the writers, at the file system's best width, are the bound.
- **Later hard-link names: 2.59 s**, 26,062 `linkat`s on 6 threads, about 280 µs of kernel CPU each: the largest serial
  phase.
- **Last writers and symbolic links: 0.42 s and 0.28 s.**
- **Writer time, summed over threads: 33.8 s waiting for admission to the file system**, 14.9 s compressing, 9.2 s in
  `open`, 3.9 s writing data, 3.3 s writing forks, 3.1 s setting times and flags, 1.6 s in `close`.

That last line is the section's one-sentence summary: **the writers spend nearly as much time waiting for the file
system (33.8 s) as with everything else together (36.0 s)**, which is the design working. The file system is the
bottleneck, it runs at its best width, and everything else (decoding, compressing, the next file's path check) hides
behind it. With compression off, the extraction takes 8.0 s, so encoding Apple's LZVN forks adds 1.9 s of wall time over
the file system work.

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
decode and compress behind it. The two archives of Xcode 27.3's release candidate expand in 9.9 and 11.3 seconds, launch
to quit, where Archive Utility takes 54 and 72. The design's claim is not that it is fast at file creation, which
belongs to APFS, but that nothing it does costs the file system a moment it could have been working, and that is
checked, each time, by counting calls and instructions instead of trusting the clock.
<!-- src: arithmetic on Disk/RESULTS.md "Writers and the file-system width" (499 ms for 20,000 files: about 40,000 a second), Unwrap/RESULTS.md "2026-12-31: 1.6.0's app" (until the app quits: 11.3, 9.9) and "2026-12-13" (Archive Utility 53.76–53.98, 72.16–73.05); "a few seconds" is 167,000 / 40,000 and counts every item as a file, so it is an order of magnitude, not a measurement -->

## Part III. What Swift adds to a system call

A system call costs the same from every language: the trap, and what the kernel does. What differs is what a program
does around it. In Swift, the convenient way to make a file turns a name into a `String`, the string into a `URL`, wraps
the work in a closure, and hands an error back in a box. Each of these may allocate memory, count references, or check
something twice, and each is small. Over 167,000 items they add up. This part goes through them one at a time: what the
cost is, which feature of Swift removes it, and what is measured afterwards. All of it is the M3 Ultra unless it says
otherwise.

### 1. The size of the problem

Making one small file costs about a million instructions, nearly all of them the kernel's. Against that, an
allocation or a reference count sounds like nothing. There are three reasons to care anyway.

- **Some of it happens where only one thread works.** The planner reads the archive's list alone, in order, while up to
  24 writers wait for what it finds. What it spends on each entry can't be spread over cores.
- **Some of it is shared.** A reference count that 24 threads change, or a lock that they all take, moves one cache line
  from core to core, and that costs more the more threads there are ([Swift to Silicon](../Bytes/FOUNDATIONS.md) has the
  measurements).
- **It grows with the number of files, and so it hides.** An allocation for each file looks like the price of files.
  Counting them tells it apart from the price of an extraction.

So the aim isn't fewer instructions for each file, but none that depend on the number of files: **everything Swift needs
is set up once for an extraction.** The count of allocations checks it. Two rows from section 8.1 of Part II say how far
it goes: one writer makes 2,000 files with 68 allocations in all, and 20,000 files with 85.
<!-- src: Disk/RESULTS.md "2026-12-11 malloc round" (Single writer: 2,000 small files 68, 20,000 small files 85; M3 Ultra); "2026-11-20: the package" ("±3% of ~960,000 instructions a file, almost all the kernel's") -->

Here are the costs and what removes each, as a map of the sections that follow:

| What a convenient version has | What Disk has | The allocations it saves |
|---|---|---|
| A `String` and a `URL` for each name | The name's bytes, borrowed from the archive (2) | One or more a file |
| A descriptor in a class, closed by `deinit` | A `~Copyable` struct with `close()` (3) | One a file |
| An array for each list of attributes, and a buffer for each read | `InlineArray`s on the stack; spans over mapped and reused memory (4) | One or more a file |
| `any Error` | Typed throws (5) | One an error |
| A closure for each job | Values in a reused node and a function (6) | Two a job |
| A lock around shared counters and decoders | A slot for each writer, atomics that nobody else writes (8) | None, but the waiting |

<!-- src: the sections below -->

### 2. Names are bytes

A name comes out of an archive as bytes and goes into `openat` as bytes. A `String` in between checks that they're valid
UTF-8 and copies them, beyond 15 bytes into memory of its own; a `URL` parses them again. Worse, it may change them:
Foundation's file calls decompose accented letters (Part I, 2.5), so that the file gets another spelling of its name
than the archive has.

Disk's type for a name is a view of bytes that somebody else owns:

```swift
public struct EntryPath: ~Escapable {
    /// The path's bytes: not NUL-terminated.
    public let bytes: RawSpan

    @_lifetime(copy bytes)
    public init(validating bytes: RawSpan) throws(DiskError) {
        guard Self.isValid(bytes) else { throw .unsafePath(Self.string(bytes)) }
        self.bytes = bytes
    }
    …
}
```

`RawSpan` is an address and a count, whose reads are checked against the count. `~Escapable` means that the compiler
doesn't let a value outlive what it was made from: an `EntryPath` over a mapped archive can't be stored in an array or
captured by a task that lives longer. That is what makes it safe not to copy. Nothing at run time keeps the archive
alive for it, so there is no reference count either.

The initializer also shows the other half of the pattern: the `String` is made in the `throw`, and nowhere else.
Messages for people need text, so every function that can fail takes along a **path reference**, an address and a count,
and makes a string of it when something has gone wrong.
<!-- src: Disk/Sources/Disk/EntryPath.swift (struct, `init(validating:)`); Disk/Sources/Disk/JobQueue.swift `PathRef` ("made into a string only when something fails (no allocation on the way that doesn't)"); LESSONS.md "The archive-coverage set" (Foundation decomposes names); a Swift string of up to 15 UTF-8 bytes is stored in place: general background -->

A name from a stranger also has to be checked: no `..`, no leading `/`, no NUL. The obvious way splits it at the slashes
into an array of parts. Disk looks for what may not be there, 16 bytes at a time:

<!-- viz: disk-c-path-screen -->
Sixteen bytes of a path and the 16 that start one byte later, tested at once (a text version; the path is
`docs/../evil/file`):

| Row | Bytes |
|---|---|
| the path | `d o c s / . . / e v i l / f i l` |
| one byte later | `o c s / . . / e v i l / f i l e` |
| a slash here? | only at positions 4, 7, and 12 |
| a slash or a dot next? | at positions 3, 4, 5, 6, and 11 |
| both | position 4: a slash with a dot after it |

One bit is set, so the path goes to the exact check, which reads it part by part and refuses the `..`. For a path
without such a place, and that is nearly every path, all rows end in zeros and nothing else is looked at.
<!-- /viz -->
<!-- src: Disk/Sources/Disk/EntryPath.swift `screen(_:)` (`lanes.matching(0) | (lanes.matching(0x2F) & (next.matching(0x2F) | next.matching(0x2E)))`) and `exactCheck(_:)`; the example is an illustration, worked out by the figure from the text -->

What the test forbids is a slash followed by a slash or by a dot. That refuses some good names (`src/.gitignore`), so a
hit means "look closely", not "no". One comparison for each of 16 bytes is one instruction, so a path of 60 bytes takes
four rounds.

Names that aren't ASCII are the exception that shows the rule. To find two spellings of one name, they have to be
folded, and that takes Core Foundation. Made the obvious way, with a string object for each name, that's an allocation
for each. Disk points one string object at each name in turn, and a whole extraction of 2,000 such files takes 75
allocations.
<!-- src: Disk/RESULTS.md "2026-12-11 malloc round" (row Non-ASCII-names-2000-small-files: 75 after); Disk/Sources/Disk/Claims.swift `NameFold.Scratch` ("`CFStringCreateWithBytesNoCopy` made a string object per name: 2,000 mallocs") -->

**Relative to one open folder.** Every call takes the destination's descriptor and the rest of the path:
`openat(destination, "docs/readme.txt", …)`. No path is ever put together from a base and a name, so nothing is copied
for that, and no folder above the destination is looked up again, or can be exchanged meanwhile. One might go further
and open every folder, to give the kernel shorter paths. It doesn't pay: the kernel remembers names it has seen, so that
opening each folder is one more call and saves nothing. On Xcode's 30,000 folders it costs 3%.
<!-- src: Disk/Sources/Disk/Destination.swift `createFile`; Disk/RESULTS.md "Options, interleaved" ("NativeAEA measured +3% on Xcode's 30,000"); LESSONS.md "Creating entries relative to an open parent wasn't faster" -->

### 3. A descriptor with one owner

A file descriptor is a number, and the kernel gives the same number out again as soon as it's closed. So two mistakes
are possible with it: never closing it, and closing it twice, which the second time closes a file that another thread
has just opened. Swift's older answer is a class that closes in its `deinit`. That works, and costs an allocation for
each file and a reference count for each time it's handed on. It also hides the one error that matters at the end of a
file, since a `deinit` can't throw.

A noncopyable struct has neither the cost nor the gap:

```swift
struct OwnedDescriptor: ~Copyable {
    let raw: Int32
    let kind: DescriptorKind
    …
    /// Closes the descriptor: the end of its use.
    consuming func close() {
        Sys.close(raw)
        discard self
    }

    deinit {
        DescriptorAudit.record(raw, kind)
        Sys.close(raw)
    }
}
```

`~Copyable` means there is always exactly one. `consuming` means that a call to `close()` uses it up: a second one
doesn't compile, nor does any use after it. `discard self` says that the `deinit` must not run, so that it's left for
the case that somebody forgot, which it reports. In memory this is an `Int32` and a byte. Passing it on is moving five
bytes. On the writers' path it costs 13 to 17 instructions a file, of a million (Part II, 4.3).
<!-- src: Disk/Sources/Disk/Descriptors.swift `OwnedDescriptor` (trimmed: `init(adopting:kind:)`, `release()`); Disk/ARCHITECTURE.md §9 (13–17 instructions per file); `DescriptorKind` is an enum without payload: one byte -->

### 4. Memory that is already there

Most calls want to be given memory: a list of attributes, a header, buffers to write. The convenient way is an array,
which is an allocation on the heap. Disk takes memory from three places that cost nothing for a file.

**The stack, for what is small and of a fixed size.** `fsetattrlist` sets times, owner, mode, and flags in one call
(Part II, 6.1). It wants a description of what follows, and then the values, packed without gaps. They are at most three
times of 16 bytes and four numbers of 4: 64 bytes.

```swift
struct AttributeList {
    var list = attrlist()
    /// Room for three `timespec`s, two IDs, the mode, and the flags.
    var values = InlineArray<64, UInt8>(repeating: 0)
    var count = 0
    …
    init(times: EntryTimes, owner: Owner?, mode: mode_t?, flags: UInt32?) {
        self.init()
        …
        if let modification = times.modification {
            list.commonattr |= attrgroup_t(ATTR_CMN_MODTIME)
            append(Self.timespec(modification))
        }
        …
```

`InlineArray<64, UInt8>` is 64 bytes that are part of the value, so that the whole list lives in the function's stack
frame, and is gone when it returns. The same type holds what a sparse file's write needs: 1,024 descriptions of pieces
and 16 KiB of zeros, handed to the kernel in one `pwritev`, which writes them all as one run. A file of 100,000 pieces
of one byte each used to take 106,000 system calls and 88 to 97 ms. In runs, it takes 1,400 calls and 10 ms.
<!-- src: Disk/Sources/Disk/Metadata.swift `AttributeList`; Disk/Sources/Disk/Writer.swift `writeStretches` (`InlineArray<1_024, iovec>`, `InlineArray<16_384, UInt8>`); Disk/RESULTS.md "2026-12-22, late: sparse files written in stretches" (SparseTar-extract-pieces: 1.26 G, 106 K calls, 88–97 ms → 156 M, 1.4 K calls, 10 ms) -->

There is a trap in it. In an `async` function, local values that live across an `await` aren't on the stack but in
memory that the task allocates. So the calls with such arrays are in plain functions, which an `async` one calls.
<!-- src: LESSONS.md "Mallocs and system calls toward zero" ("An `InlineArray` local stays on the stack at any size measured (64 KiB), but only in a synchronous frame: in an async frame it comes from the task allocator") -->

**The mapped archive.** A stored file is in the archive as it will be on the volume. The archive is mapped, so its bytes
have addresses, and `MappedFile.bytes` is a span over them. `pwrite` can read from there: the kernel copies from the
archive's pages to the new file's, and the program never touches the data. What it must do is ask for the pages ahead of
time, or each 16 KiB is a wait for the drive (Part II, 4.1).

**Buffers that go around.** What's decoded needs memory of its own. Each writer has one set for the whole extraction,
and a pool of chunks goes from decoder to writer and back. At no time does a file have memory that is allocated for it,
and the pool's size is the limit on all of it.
<!-- src: Disk/Sources/Disk/Files.swift `MappedFile.bytes`, `willNeed`; Disk/ARCHITECTURE.md §7 ("Memory is bounded by the queue …, the client's own buffers (released as written), and each writer's scratch") -->

### 5. Errors without a box

A function that `throws` can throw any error, so the error travels as an `any Error`: a box on the heap with the value
and its type. Where nothing fails, that costs nothing. In an extraction, though, some failures are answers: `openat`
says `EEXIST`, and the file that is there gets replaced; `mkdirat` says `ENOENT`, and the parents are made first.

With **typed throws**, `throws(DiskError)`, the error is returned like any other value. The type also says what a caller
has to expect, which is why all of Disk's calls have it:

```swift
do throws(DiskError) {
    outcome = try .success(call.body(call.values, &core))
} catch {
    outcome = .failure(error)          // `error` is a DiskError here, not an `any Error`
}
```

The annotation on the `do` is the easy thing to miss: without it, the block catches `any Error`, and boxes an error that
never had to be one. Compiled code shows it as a call of `swift_allocError`.
<!-- src: Disk/Sources/Disk/Lanes.swift `LaneCall.run`; LESSONS.md ("`do { } catch` around a typed-throws call boxes the error (`swift_allocError`) unless written `do throws(E)`"); Disk/ARCHITECTURE.md §2 (`mkdirat` of the whole path first, the parents on `ENOENT`; `EEXIST` with `.replace`) -->

### 6. A job without a closure

Handing work to another thread usually means handing over a closure. It has to live longer than the function it's
written in, so its captured values go to the heap. Then the code that resumes the caller is wrapped around it, and that
is another closure. Measured over 1,000 jobs on a dispatch queue, that's 2,004 allocations.

Disk's lanes take the values and the function apart. The body captures nothing, which makes it a plain function that
exists once in the program. The values go into a **node**, a piece of memory with room for the call and its result,
which the lanes keep and use again:

```swift
/// A job's values and its body, as a lane runs them.
struct LaneCall<Values: Sendable, R: Sendable>: LaneCallable {
    let values: Values
    let body: @Sendable (Values, inout WriterCore) throws(DiskError) -> R
    …
}

// A use: everything the body needs is in `values`
try await onLane((scratch, directory, leaf, finalMode, identities, identity)) { values, _ throws(DiskError) -> Int32 in
    let (scratch, directory, leaf, finalMode, identities, identity) = values
    let descriptor = try scratch.core.create(directory: directory, leaf: leaf, mode: finalMode)
    …
    return descriptor
}
```

It reads like a closure and is checked like one, with the list of values where a closure would capture them silently.
For 1,000 jobs it takes about 5 allocations, the nodes for as many jobs as wait at once.
<!-- src: Disk/Sources/Disk/Lanes.swift `LaneCall`; Writer.swift `create()`, `onLane`; LESSONS.md "Mallocs and system calls toward zero" ("per 1,000 jobs 2,004 mallocs … a capture-free body and its values in a reused node from a free list ~5") -->

The same holds for tasks. A closure written in a task group's `addTask` is boxed for every task, even if it captures
nothing, because a task's closure carries the actor it belongs to. Disk makes the writers' one closure before the first
writer and passes it 24 times.
<!-- src: Disk/RESULTS.md "2026-12-22: one closure for every worker" ("boxed for every task, whatever it captures: the operation is `@isolated(any)` and its context carries the isolation (40 bytes …)") -->

### 7. Calls that block, and threads that must not

Swift's tasks run on a **cooperative pool**: about one thread for each core, and no more, on the promise that none of
them ever blocks. A file-system call breaks that promise. While a thread waits in `openat` for one of APFS's locks, its
core has nothing to do, and the pool doesn't start another thread for it.

There are two easy answers, and both are slow. Calling the file system from the tasks anyway puts 32 threads into APFS
at once, far beyond its best number (Part I, 3.2). Letting only five tasks at a time make calls keeps to the number, but
a task that gets its turn first has to get a thread, and all of them are busy decoding. The file system waits for a
decoder.

Disk's answer is the lanes of Part II, section 5: threads of Dispatch, whose pool is made for blocking, at most five at
a time, and a writer that `await`s its job gives its own thread back to the decoders. Against five or six tasks with a
permit, this took the extraction of an Xcode archive from 7.97 to 7.50 s, and the process from 1.04 to 0.68 million
system calls, with the same files written. (Small files made sixteen to a job came with the same change, and have their
part in it.)
<!-- src: Disk/RESULTS.md "2026-12-05: file system lanes, prepared files, quarantine at creation" (7.97 → 7.50 s; 1.04 M → 0.68 M; batches of small files came with the same change); Disk/ARCHITECTURE.md §5 "File system lanes" -->

### 8. State that nobody shares

Two things in an extraction look shared and needn't be.

**Decoders.** Each writer needs one, with tables that take time to make. A pool with a lock would hand them out for each
file. But a writer does one file at a time, so it can keep its own: `WriterLocal<Value>` has one slot for each writer,
filled on first use, and the writer's number is the key. No lock is taken, since no two writers ever touch a slot, and
the value may be noncopyable, which decoders are.

```swift
public final class WriterLocal<Value: ~Copyable>: @unchecked Sendable {
    …
    /// One slot per writer, `nil` until its writer's first use.
    let slots: UnsafeMutablePointer<Slot?>
    …
}
```

**Progress.** A bar on the screen wants the number of bytes written so far, a few times a second. Writers produce such
numbers thousands of times a second. Foundation's `Progress` would send each of them on; Disk's writers add to a counter
that is theirs, one atomic instruction, and whoever shows the bar reads all of the counters when it draws. The counters
are 128 bytes apart, so that no two writers' are in one cache line. Measured with and without, the difference is less
than that between two identical runs (Part II, 1.5).
<!-- src: Disk/Sources/Disk/ExtractionHelpers.swift `WriterLocal` (the listing leaves out `@export(implementation)`); Disk/Sources/Disk/Progress.swift `Counters`; Disk/RESULTS.md "Progress (`ExtractionProgress`)" -->

### 9. No Foundation

Foundation is the usual way to the file system from Swift: `FileManager`, `Data`, `URL`. Disk doesn't import it, and
neither does anything else that our command-line tools link, for three reasons.

- **It changes names** (section 2).
- **Its calls are made for one file.** `FileManager` takes each path whole, as a `String`, and makes one file at a time.
  We haven't timed it against Disk file by file, so there is no number here.
- **It has to be loaded.** A Swift program that prints one letter takes 24.2 million instructions from start to end.
  Linked with Foundation, it takes 37.0 million, and with Core Foundation alone, 36.0.

That last one is what you feel in a small archive. Without the two libraries, listing an archive with one file went from
6.21 to 4.89 ms, and a launch loads 99 libraries and not 734. What Disk needs from Core Foundation, folding names that
aren't ASCII, it loads when the first such name comes, for 2 million instructions.
<!-- src: Unwrap/RESULTS.md "2026-12-30: the tools without Foundation, and one argument parser" (24.2 M, 36.0, 37.0; `unwrap list one.zip` 6.21 → 4.89 ms; 99 libraries, not 734; `unwrap test -q -i accent.zip` 70.6 → 72.6 M); Disk/Sources/Disk/UnicodeForms.swift (loads Core Foundation on first use). FileManager per file: not measured, listed in the notes -->

### 10. The calls themselves

What's left is the kernel, and there the choice of call is all there is. These are the ones that do more than their
plain relatives, which of them Disk uses, and what decided it:

| Call | What it does in one | Used | What we measured |
|---|---|---|---|
| `fsetattrlist` | Times, owner, mode, and flags | Yes | 8% less time and 14% fewer instructions than three calls |
| `setattrlistat` | The same, by name | Yes, for folders | One call, not three (open, set, close) |
| `pwritev` | Many buffers, one run of a file | Yes, for sparse files | 1,400 calls, not 106,000 |
| `fcntl(F_PUNCHHOLE)` | Gives a range's blocks back | Yes, for sparse files | About 8 µs each |
| `fcntl(F_RDADVISE)` | Starts reading, and returns | Yes, for archives | 146 MB from a cold cache in 30 ms, 257 without |
| `renameatx_np(RENAME_EXCL)` | Checks and renames at once | Yes, to publish | No gap for another program |
| `fcntl(F_PREALLOCATE)` | Reserves space ahead | No | The same 156 ms for 1 GB |
| `fcntl(F_NOCACHE)` | Writes around the page cache | No | 38% less CPU time, the same time, and the next reader pays |
| `clonefileat` | Copies a file without its data | No | 190 ms for 2,000 files of 32 KB, where writing them takes 151 |
| `getattrlistbulk` | Lists a folder with its files' attributes | No | Not measured: an extraction makes folders, and hardly reads any |

<!-- src: Disk/RESULTS.md "Calls per entry" (one `fsetattrlist` 159 ms (−8%), 2.14 G (−14%)), "2026-12-11 malloc round" (directories by name), "2026-12-22, late: sparse files" (5,000 punches at about 8 µs), "2026-12-22: cold archives" (30 and 257 ms), "macOS APIs for large files" (F_PREALLOCATE, F_NOCACHE, `clonefileat`); `getattrlistbulk` has no use in Disk/Sources; man 2 getattrlistbulk -->

The last rows are worth as much as the first. Cloning in particular looks made for an archive with many equal files:
nothing is copied, so it must be faster. But making a clone is making a file, with an inode, a name, and its extents
(Part I, 2.7), and for a small one that is all the work there ever was.

### 11. What it comes to

Here is the whole path of one small file through Disk, with what Swift allocates on the way:

| Step | On | System calls | Allocations |
|---|---|---:|---:|
| Check the name, claim it, queue the job and the name's bytes | the planner | 0 | 0 |
| Take the job, decode into the writer's buffer | a writer | 0 | 0 |
| Create, write, set the attributes, close | a lane | 4 | 0 |
| Count it, give the buffer back | the writer | 0 | 0 |

The zeros are limits that our benchmarks enforce: the benchmark that writes 1,000 small files over and over has to end
with no allocation at all, or it fails. That's what makes them last. Each of these costs comes back easily, with one
convenient line in the wrong place, and no test of correctness would notice.
<!-- src: Disk/RESULTS.md "2026-11-20: the package" ("`FileWriter`, 1,000 files rewritten per iteration: 0 mallocs (threshold …, checked)"; "Calls per entry": 4); "2026-12-11 malloc round" ("Thresholds: `FileWriter-1000-small-files` 0"; 20,000 files with one writer: 85 mallocs in all). Zero per file by steps follows from these totals, it isn't counted step by step -->

None of this makes APFS faster. It means that when our tool waits, it waits for the file system, and that the five
threads which it has there never wait for Swift.

## Glossary

Each term is bold where the text first defines it; this list collects them alphabetically. Terms about the CPU are in
[FOUNDATIONS.md's glossary](../Bytes/FOUNDATIONS.md#glossary), and terms about tasks, executors, and the concurrency
primitives in [CONCURRENCY.md's glossary](../Bytes/CONCURRENCY.md#glossary).

- **access control list (ACL)**: an ordered list of allow or deny entries per user or group, beyond the mode bits; `ls
  -le`, `acl_set_fd`.
- **allocated blocks**: `st_blocks`, in 512-byte units, the space a file uses (what `du` shows), as against its size.
- **AppleDouble**: a `._NAME` file (or `__MACOSX/` entry) holding a file's Finder info, resource fork, and extended
  attributes.
- **atomicity (of rename)**: a reader sees the old name or the new, never neither or both; about visibility, not
  durability.
- **available (space)**: free plus purgeable space, what Finder shows (`NSURLVolumeAvailableCapacityForImportantUsage`).
- **B-tree**: a sorted tree whose nodes are blocks holding many keys, so a lookup reads a handful of blocks; APFS builds
  every structure from them.
- **barrier (`F_BARRIERFSYNC`)**: a promise of the drive to make what was written before it permanent before anything
  written after it; about order, not about now.
- **birth time**: the inode's creation time (`st_birthtimespec`), settable with `fsetattrlist(ATTR_CMN_CRTIME)`.
- **bitmap (space manager)**: one bit for each block of a stretch of the drive, set while the block is in use.
- **block zero**: the container's first block, with a copy of its superblock, used to find the checkpoint areas.
- **change time (`ctime`)**: when the inode last changed; the kernel sets it to now on every change and nobody can set
  it.
- **checkpoint**: a complete state of the container, valid once its superblock is written; the commit point of a
  transaction.
- **checkpoint areas**: two stretches of blocks, used in rotation, that hold the container's recent superblocks and the
  state that was in memory when each was written.
- **chunk**: 64 KiB of an uncompressed file, compressed on its own in a `decmpfs` resource fork.
- **chunk (decoded data)**: 4 MiB of a decoder's output, in a buffer from a pool with a fixed number of them.
- **chunk table**: the fork's list of chunk offsets (Apple codecs: `chunks + 1` little-endian u32s; zlib: the Resource
  Manager's pairs).
- **claim**: an entry in the planner's `ClaimTable` for a path under a generous name fold; a matching hash is a
  candidate that the volume then confirms.
- **clone**: a file whose extents share another's blocks (`clonefile`, `cp -c`); written blocks are copied on write.
- **cluster**: the performance cores that share one level 2 cache: six on an M3 Ultra, four on an M1 Max.
- **container (APFS)**: a region of a drive holding volumes that share one pool of blocks.
- **`ContentSource`**: the client's interface to Disk: `write(_:to:)` runs on the writer and gives the bytes,
  `release(_:)` is called exactly once per file.
- **cooperative pool**: the threads that run Swift's tasks, about one a core; a task that blocks one takes it from all
  others.
- **continuation**: a handle on a suspended task, with which whoever has it can wake the task once.
- **copy-on-write (COW)**: never overwrite a live block; write a changed copy elsewhere and switch the pointer.
- **`~Copyable`**: of a Swift type: each value has one owner, and is moved, not copied.
- **dataless**: a file whose data is not local (`decmpfs` types 0x80000001 and 0x80000002, `SF_DATALESS`).
- **decmpfs**: APFS and HFS+ transparent compression: `UF_COMPRESSED`, the `com.apple.decmpfs` attribute, and a resource
  fork of chunks.
- **directory entry (dirent, drec)**: a record in a directory's records naming a child (file id and type), keyed by a
  hash of the name.
- **directory statistics (fast directory sizing)**: a record with the number and total size of everything below a
  folder, kept up to date by every change below it.
- **dirty (page)**: changed in memory since it was last written to the drive.
- **discard**: renaming a staging tree aside (`.NAME.discarded-…`) at once and removing it on a background queue
  (`Removal`).
- **ephemeral object**: an APFS object that is changed in memory and written out with each checkpoint, such as the space
  manager's state.
- **`~Escapable`**: of a Swift type: its values can't outlive what they were made from, which the compiler checks.
- **extended attribute (xattr)**: a named blob attached to a file, stored as a record beside its inode.
- **extent**: a run of a file's bytes at a physical block; a file's data is a list of them.
- **extent reference tree**: a volume's tree of the blocks in use by files, with how many users each run of blocks has.
- **`ExtractionProgress`**: per-writer padded atomic counters that clients poll; nothing is published or delivered.
- **F_FULLFSYNC**: `fcntl` that does `fsync` and asks the drive to flush its cache to persistent media.
- **file descriptor (fd)**: the small integer `open` returns, an index into the process's table of open files.
- **file id (inode number)**: a file's number on the volume (`ls -i`); every record about it is keyed by it.
- **file system lane (`FileSystemLanes`)**: a drain of the lanes' job queue on a dispatch thread, at most
  `fileSystemWidth` running at once, that does a writer's file system calls while the writer awaits the result.
- **file system width**: how many lanes (and how many tasks in each post pass) touch the file system at once: `max(2,
  min(5, C, P/2))` for P performance cores, C of them to a cluster.
- **file-system tree (fs-tree)**: the volume's one B-tree of file records (inodes, directory entries, attributes,
  extents), sorted by file id and type.
- **flags (BSD)**: an inode's flag word (`UF_` owner-settable, `SF_` root only): `UF_COMPRESSED`, `UF_IMMUTABLE`,
  `UF_HIDDEN`, and so on.
- **free queue**: blocks given up by a transaction, waiting until it is safely on the drive before they're used again.
- **fsync**: hands a file's dirty data to the drive; on macOS the drive may still hold it in a volatile cache.
- **Gatekeeper**: macOS's check of software from elsewhere, before it's first opened.
- **hard link**: a second directory entry for the same file id; the inode counts its links.
- **hole**: a range of a file with no extent; it reads as zeros (a sparse file).
- **`InlineArray`**: a Swift array of fixed length stored in the value itself, so that a local one is on the stack.
- **inode**: a file's record: parent, times, mode, owner, flags, size, link count.
- **job**: what the planner queues for one file: a small `Contents` value naming the bytes, and the path bytes in a
  separate ring; no closure, no allocation.
- **journal**: a log of intended changes replayed after a crash; APFS has none, relying on copy-on-write.
- **kernel**: the privileged core of the OS (xnu); programs reach it by system calls.
- **mode**: the nine permission bits plus setuid, setgid, and the sticky bit.
- **mount**: attaching a file system's volume to a directory of the tree.
- **name cache**: the kernel's cache of recent path-component lookups.
- **normalization (NFC, NFD)**: composed and decomposed spellings of the same characters; APFS treats them as one name
  and preserves the one given.
- **object (APFS)**: a block or blocks with a header naming type, id, transaction, and a checksum.
- **object map (omap)**: a B-tree from (virtual object id, transaction) to a physical block, so rewriting a node does
  not rewrite its parent.
- **`O_NOFOLLOW_ANY`**: a flag refusing a symbolic link anywhere in the path, not only the last component (`ELOOP`).
- **opportunistic (space)**: what background work may take without causing purging.
- **`O_RESOLVE_BENEATH`**: an `openat` flag (and its `AT_`, `FSOPT_`, `RENAME_` forms) making the kernel refuse any
  resolution that leaves the directory the call is relative to (`ENOTCAPABLE`).
- **page cache (unified buffer cache, UBC)**: file data held in memory as virtual-memory pages, shared by `read`,
  `write`, and `mmap`.
- **payload (`Payload`, `PayloadPump`)**: one entry's compressed (or stored) run of a mapped archive, decoded a piece at
  a time on its own.
- **physical object**: an APFS object known by the number of its block, so that a changed copy has another identifier.
- **planner**: the part of an extraction that runs on the caller's task: it checks each entry's path, claims its name,
  makes parents, and queues a job per file, never touching contents.
- **post passes**: the work after the writers drain the queue, in dependency order: file copies, hard links, special
  files, symbolic links, deferred metadata, and directories last.
- **preallocation (`F_PREALLOCATE`)**: asking for a file's blocks before there is data for them.
- **prepared files**: whole files of up to 1 MiB, compressed on the writer and left in memory for a lane to make, while the
  writer goes on.
- **probe directory**: a private hidden directory in which two names are created exclusively to learn whether the volume
  treats them as one item.
- **provenance (`com.apple.provenance`)**: a kernel-owned attribute on files made by processes descended from a
  quarantined app.
- **publish**: renaming a staging directory to its final name with `RENAME_EXCL` (` 2`, ` 3` when taken), making the
  whole tree appear at once.
- **punching a hole (`F_PUNCHHOLE`)**: giving back the blocks of a range of a file, which then reads as zeros.
- **purgeable (space)**: space in use now that the system will release on demand (caches, local snapshots, evictable
  iCloud files).
- **quality of service**: the priority class of a thread or a task, from background to user-interactive.
- **quarantine (`com.apple.quarantine`)**: the attribute marking a file as downloaded, which Gatekeeper checks.
- **queue (`JobQueue`)**: two rings, one of jobs and one of path bytes, between the planner and the writers; it is the
  back-pressure that bounds memory, and wakes a waiting planner at a low-water mark.
- **read-ahead**: fetching the next part of a file before it is asked for: the kernel does it for sequential `read`s,
  and Disk asks for it on a mapping.
- **reaper**: the part of APFS that deletes objects too large for one transaction, a part at a time.
- **reference count (extents)**: how many files own a shared block; a block is freed at zero.
- **resource fork**: a file's second fork, on APFS the large extended attribute `com.apple.ResourceFork`, written at a
  position.
- **resource map**: the 50-byte trailer of a zlib (type 4) `decmpfs` fork that the kernel requires.
- **seal**: the hash at the root of the system volume's tree, which stands for every byte of it and is signed by Apple.
- **sibling link**: a record of one of the names of a file that has several.
- **snapshot**: a read-only, frozen view of a volume made by keeping a reference to its tree; it holds the blocks it
  uses.
- **solid stream**: one compressed stream holding many files, decoded once and shared out to writers through a
  `SolidStreamTable`.
- **space manager**: the container's book of free blocks, one for all of its volumes.
- **span (`RawSpan`)**: an address and a length whose reads are checked, over memory that somebody else owns.
- **sparse file**: a file with holes: its size exceeds its allocated blocks.
- **staging directory**: a hidden `.NAME.partial-HOST.PID.START.RANDOM` directory beside the final name in which an
  extraction happens, renamed into place when complete.
- **superblock**: the block that says where everything else of a container (or a volume) is; the container has one for
  each recent checkpoint.
- **syscall (system call)**: a trap into the kernel (`svc` on ARM64) to do what a program cannot; 72 ns for one that
  does nothing.
- **timestamps (four)**: birth, modification, change, access, each to the nanosecond on APFS.
- **transaction (APFS)**: a batch of copy-on-write changes that become visible together when its checkpoint is written.
- **typed throws**: `throws(E)`: a function that says which type of error it throws, and returns it without a box.
- **umask**: the process's mask of permission bits cleared from a new file's requested mode.
- **user space**: where programs run, unable to touch the drive or other processes' memory except through the kernel.
- **virtual file system (VFS)**: the kernel layer that resolves paths and calls a file system's operations.
- **virtual object id**: how tree nodes name one another; resolved to a block through the object map.
- **vnode**: the kernel's in-memory object for one file, directory, or link, whatever volume holds it.
- **volume (APFS)**: a file system inside a container, taking and returning blocks from the container's shared pool.
- **volume capabilities**: what a volume can hold (`VOL_CAP_FMT_*`, `VOL_CAP_INT_*`: sparse files, `decmpfs`, extended
  attributes, case sensitivity).
- **volume key**: the key that a volume's contents are encrypted with, stored encrypted itself, once for each way to
  unlock it.
- **volume slots (`VolumeSlots`)**: one pool per APFS container of the lanes that may run at once, shared by every
  extraction writing to it, oldest first.
- **`VolumeShortfalls`**: counters of what the destination volume could not hold (quarantine, hard links, special files,
  flags): facts to report, not failures.
- **write-back**: the kernel's later, background writing of dirty pages to the drive.
- **writer**: a child task (at most one per performance core by default, started as files need it) that takes jobs,
  decodes through the client's `ContentSource`, compresses, and hands file system calls to a lane.
- **`WriterLocal`**: a fixed table of one slot per writer, made on that writer's first use, for decoders and buffers
  needing no lock.

## Further reading

- [Apple File System Reference](https://developer.apple.com/support/downloads/Apple-File-System-Reference.pdf), Apple:
  the format on the drive, structure by structure. Sections 2.1 to 2.11 of Part I follow it; its "Mounting an Apple File
  System Partition" is a good place to start.
- [About Apple File System](https://developer.apple.com/documentation/foundation/about-apple-file-system), Apple:
  clones, shared space, and sparse files, from a program's side.
- [Reducing disk writes](https://developer.apple.com/documentation/xcode/reducing-disk-writes), Apple: what a write
  costs the drive, and which kind of sync to ask for.
- [Signed system volume
  security](https://support.apple.com/guide/security/signed-system-volume-security-secd698747c9/web), Apple: the seal,
  and who checks it when.
- `man 2 fcntl`, `man 2 clonefile`, `man 2 getattrlist`, and `man 2 rename` on a Mac: the calls beyond POSIX, with their
  flags.
- [Swift to Silicon](../Bytes/FOUNDATIONS.md) for cores and caches, and [the concurrency guide](../Bytes/CONCURRENCY.md)
  for tasks, executors, and the waiting that lanes are built on.
<!-- src: each URL opened on 2026-12-31 (the reference as PDF, the documentation pages as JSON, the support page through a fetch); man pages on macOS 27.3.1 -->
