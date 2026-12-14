# `unwrap` on Linux: plan (2026-12-13)

Goal: the `unwrap` command-line tool (NativeArchives' `UnwrapCommand`) builds and runs on Linux arm64 (glibc, swift.org's
6.4.3 `resolute` image through `Tools/linux`), extracting every format it does on macOS with the same contents, modes,
times, and links, and the same containment guarantees. macOS behavior and codegen are unchanged: every Linux path is
behind `#if`, and the Darwin side compiles to what it does today.

Out of scope now: the packages' test targets on Linux (DiskTestSupport reads xattrs, ACLs, and `decmpfs` through
Foundation), musl/static SDK builds, the Unwrap app, benchmarks on Linux.

## What blocks it (measured)

A debug Linux build of `unwrap` stops at:

1. BytesCompression: `sched_yield` (Dispatch re-exports Darwin, not Glibc). Fixed: a conditional `import Glibc`.
2. Every package's unconditional `import Darwin` / `import System` (89 lines in 8 packages). Linux's toolchain has no
   `System` module: swift-system's `SystemPackage` has the same API (`FilePath`, `FileDescriptor`, `Errno`).
3. Disk (14,300 lines) is written against Darwin: `attrlist`/`fsetattrlist`/`setattrlistat`, `fchflags` and `st_flags`,
   xattrs with a position argument, ACLs (`acl_*`, `mbr_*`), `fcopyfile`, `renameatx_np`, `O_NOFOLLOW_ANY`,
   `O_RESOLVE_BENEATH`, `AT_SYMLINK_NOFOLLOW_ANY`, `AT_RESOLVE_BENEATH`, `O_SYMLINK`, `fgetattrlist` volume
   capabilities, `statfs`'s `f_fstypename`/`MNT_LOCAL`, `sysctlbyname`, `sysctl(KERN_PROC_PID)`, `gethostuuid`,
   Core Foundation (`NameFold`), `DIR` (a struct on Darwin, opaque on Glibc), `stat`'s `st_*timespec`/`st_birthtimespec`,
   `dev_t`/`ino_t` widths.
4. Format packages: NativeStuffIt `getxattr` (an archive's resource fork), NativeRar `umask`, NativeAEA `copyfile` and
   `open`, NativeMacEncodings `mmap`, ArchiveCommandLine signals (Dispatch sources: portable).

## Decisions

### 1. Imports and the package graph

- Each package that imports `System` gets `.package(url: "https://github.com/apple/swift-system", from: "1.6.0")` and its
  targets `.product(name: "SystemPackage", package: "swift-system", condition: .when(platforms: [.linux]))`. Every
  `import System` becomes `#if canImport(System) import System #else import SystemPackage #endif` (same access level).
  On macOS nothing changes (Apple's `System`; the dependency is resolved, not built). Public API keeps `FilePath`.
- `import Darwin` becomes `#if canImport(Darwin) import Darwin #elseif canImport(Glibc) import Glibc #endif`;
  `import CoreFoundation` and `Darwin.membership` are Darwin-only.

### 2. Disk's Linux layer: `Platform.swift` and `Sys`

All Linux code lives in Disk's existing wrapper layer (`Sys`, `Syscalls.swift`) and one new file, `Platform.swift`
(`#if os(Linux)` throughout), so call sites change as little as possible.

**Names Linux lacks**, defined in `Platform.swift` for Linux only:

- `O_NOFOLLOW_ANY`, `O_RESOLVE_BENEATH`: Disk-private bits above every Linux `O_` flag (checked at compile time against
  `O_PATH`, `O_TMPFILE`…: chosen from bits Linux leaves unused on arm64, asserted disjoint from the flags Disk passes).
  Never reach the kernel: `Sys.openat` strips them and asks `openat2`.
- `AT_SYMLINK_NOFOLLOW_ANY`, `AT_RESOLVE_BENEATH`: Disk-private bits, likewise stripped by the `Sys` wrappers taking `AT_`
  flags.
- `O_SYMLINK`: `O_PATH | O_NOFOLLOW` (open the link itself). Every use only `fchflags` or reads xattrs through it,
  which on Linux do nothing or refuse (below): `O_PATH` descriptors suffice and can't read or write data.
- `UF_*`, `SF_*` flags with Darwin's values (logic only; `st_flags` reads 0 on Linux, `fchflags` below).
- `ENOTCAPABLE`: Linux has none; `openat2`'s escape error is `EXDEV`. `DiskError`'s mapping adds `EXDEV` on Linux only
  for `open`-like operations (see risks).
- `stat` accessors with Darwin's names (`st_mtimespec`, `st_atimespec`, `st_ctimespec` from `st_mtim`…; `st_flags` 0;
  `st_birthtimespec` absent: the one use, copying a file's times, passes `nil` creation on Linux).
- `DirectoryStream`: `UnsafeMutablePointer<DIR>` on Darwin, `OpaquePointer` on Glibc, for `fdopendir`/`readdir`/`closedir`.
- `getumask()`: glibc has no declaration Swift sees; read `Umask:` from `/proc/self/status` once (fallback: `umask(0)`
  then restore is process-wide state, avoided; fallback 0o022).

**Containment** (the part that must be exactly as strong as macOS):

| macOS | Linux |
|---|---|
| `openat(…, O_NOFOLLOW_ANY [| O_RESOLVE_BENEATH])` | `openat2(…, open_how{flags, mode, resolve: RESOLVE_NO_SYMLINKS [| RESOLVE_BENEATH]})`. `RESOLVE_NO_SYMLINKS` refuses a link in any component, the last included (`ELOOP`), and implies `RESOLVE_NO_MAGICLINKS`. Kernel ≥ 5.6; `ENOSYS` → fail closed (no fallback to plain `openat`) |
| `fstatat(…, AT_SYMLINK_NOFOLLOW_ANY [| AT_RESOLVE_BENEATH])` | `openat2(path, O_PATH | O_NOFOLLOW | O_CLOEXEC, RESOLVE_NO_SYMLINKS [| BENEATH])` + `fstat` + `close`: a trailing link is opened as itself (documented for `O_PATH | O_NOFOLLOW`), any other link refused. One component with plain `AT_SYMLINK_NOFOLLOW`: `fstatat` as is |
| `linkat(root, a, root, b, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH)` | each path's parent opened with `openat2(O_PATH | O_DIRECTORY, RESOLVE_NO_SYMLINKS [| BENEATH])`, then `linkat(parentA, lastA, parentB, lastB, 0)` (0: a link source is linked, not followed) |
| `unlinkat`, `renameatx_np`, `setattrlistat` with paths | same parent resolution, the call on the last component; a one-component name needs no extra open |
| `renameatx_np(RENAME_EXCL)` | `renameat2(RENAME_NOREPLACE)` |

**Mac metadata on Linux** goes down the paths Disk already has for volumes that refuse it, counted in
`VolumeShortfalls` where a kind exists, never failing an entry:

- `fsetxattr`/`fgetxattr`/`fremovexattr`/`setxattr`: Linux's calls take no position and require a namespace; Mac names
  (`com.apple.*`) fail `EOPNOTSUPP` in the kernel anyway. Every xattr wrapper returns `ENOTSUP` on Linux without a
  call (resource forks, Finder info, quarantine, decmpfs: `withoutResourceFork`, `unsupported`, `unquarantined`).
  Archived `user.*` attributes from Linux tars are a later addition.
- `fchflags`: flags 0 succeed without a call; any other flags `ENOTSUP` (`withoutFlags`). `AttributeList` on Linux
  drops flags (counted) and creation time.
- `AttributeList` on Linux: owner (`fchown`, first: it clears set-ID bits), mode (`fchmod`), times (`futimens`, `UTIME_OMIT`
  for one not given); by path (`apply(directory, name)`) through the parent and `fchownat`/`utimensat` with
  `AT_SYMLINK_NOFOLLOW`, mode skipped for a link (Linux has no link modes).
- ACLs: `aclSet` and the ACL blob's parsing paths return `ENOTSUP` (`unsupported`); `mbr_*` compiled out.
- Volume capabilities on Linux: `compresses = false` (no `decmpfs`: files plain), `hasNativeExtendedAttributes = true`
  (so no AppleDouble `._` files are written beside entries; the xattrs themselves are refused, above),
  `identifiesFiles = false`. Never `nil` (macOS's "assume present" default would turn compression on).
- `fcopyfile(COPYFILE_DATA [| XATTR])`: `copy_file_range` in a loop, `read`/`pwrite` when it refuses (`EXDEV`,
  `EINVAL`, `ENOSYS`); xattrs not copied.
- `statfs`: `truncationFaults` true on Linux (no APFS); `sweepAbandoned`'s local-volume check by `f_type` against the
  network file systems' magic numbers (NFS, SMB/CIFS, FUSE…), local otherwise.
- `sysctlbyname("hw.perflevel0.physicalcpu")` → `sysconf(_SC_NPROCESSORS_ONLN)`; `kern.maxfilesperproc` → the rlimit.
- Staging tags: host tag from `/etc/machine-id`'s first six hex digits (`000000` if absent); a process's start time from
  `/proc/PID/stat` field 22 (clock ticks since boot), dead when the file is gone.
- `NameFold` (a hash for candidate duplicates; equal hashes are only candidates, probed on the volume): Linux folds with
  Foundation's `String` (`uppercased()`, `folding([.caseInsensitive, .diacriticInsensitive, .widthInsensitive])`,
  `decomposedStringWithCompatibilityMapping`, HFS+ ignorables removed as now). Generous, like macOS's, so a case-folding
  volume mounted on Linux (exFAT, ext4 `casefold` directories) still gets its pairs probed.

### 3. Format packages

- NativeStuffIt: the archive's resource fork by `getxattr` is Darwin-only; on Linux, absent.
- NativeRar: `umask` reads through Disk's `getumask` equivalent (one shared `package`/`public` helper, not a copy).
- NativeAEA, NativeMacEncodings: imports, and whatever the build finds.
- ArchiveCommandLine: signals through Dispatch sources work on Linux; Foundation in UnwrapCommand (`Date`, `URL`,
  `FileManager`) is swift-foundation.
- Mac-only `unwrap` behavior (quarantine of outputs, the app's helpers): off on Linux, not an error.

## Verification

1. macOS: `swift build --build-tests` clean in all eight packages; Disk's, NativeArchives', NativeZip's, NativeAEA's
   fast suites pass; Disk's syscall-count and malloc thresholds unchanged (the Darwin side is untouched).
2. Linux: `Tools/linux swift NativeArchives build --product unwrap` and `--product nunzip`, debug and release, no
   warnings in our code.
3. Linux run: `unwrap` on every archive of the `archive-coverage` and `nativezip-formats` TestData sets, the trees
   compared with the same extraction on macOS: paths, sizes, SHA-256, modes, symlink targets, hard links, mtimes.
4. Linux containment: hostile archives (`../` names, absolute names, a symlink entry then a file through it, a
   symlink to `/` then entries under it, hard links out) refused or contained exactly as on macOS.
5. An adversarial review of this plan before implementing, and of the containment layer after.

## Decisions after review

An adversarial review (2026-12-13) found three blockers and ten should-fixes; all accepted. A probe on the
`resolute` kernel (6.18) settled the primitives.

- **Swift's Glibc module has no `_GNU_SOURCE`**: no `O_PATH`, `openat2`, `renameat2`, `copy_file_range`, `getumask`.
  Disk gets a Linux-only C target, `CDiskLinux`, of one-call wrappers (`openat2` through `syscall`, glibc's own
  wrapper being recent); glibc's `getumask` exists only on Hurd, so the umask comes from `/proc/self/status`, falling
  back to 0o077 (never more permissive). A public `getumask()` on Linux serves NativeZip, Native7z, NativeRar.
- **An item by path** (`fstatat`, `fchmodat`, `setattrlistat` with `*_NOFOLLOW_ANY`): opened once with
  `openat2(O_PATH | O_NOFOLLOW | O_CLOEXEC, RESOLVE_NO_SYMLINKS [| RESOLVE_BENEATH])`, then `fstat`, or
  `fchownat`/`fchmodat`/`utimensat` with `AT_EMPTY_PATH`. Probed: a trailing link opens as itself; `link/` is `ELOOP`
  and `file/` `ENOTDIR` (the directory pass's trailing-slash guard holds); `fchmodat` refuses a link
  (`EOPNOTSUPP`: modes skipped for links); one inode for all three calls. Not by splitting at the parent (review B2:
  an empty leaf, and a trailing slash follows a link even with `AT_SYMLINK_NOFOLLOW`).
- **A name to create, link, unlink, or rename** (`linkat`, `unlinkat`, `renameat2` with the private flags): the
  parent resolved with `openat2(O_PATH | O_DIRECTORY)`, the call on the leaf (verbatim, trailing slash included);
  `.`/`..` leaves refused when resolving beneath. (`linkat(AT_EMPTY_PATH)` needs `CAP_DAC_READ_SEARCH`: not used.)
- Every raw `fchmodat` and `readlinkat` goes through `Sys` (review B3).
- **Escapes**: `EXDEV` from an `openat2` resolution becomes Disk's own `ENOTCAPABLE` (a value past Linux's errno
  range), mapped to `escapesDestination`; `EXDEV` from `linkat`/`renameat2` stays a cross-device error (S1).
- **Refusals Linux spells differently** (S2): `EPERM` from `linkat`/`symlinkat`/`mknodat`/`mkfifoat` on vfat and exFAT
  (by `f_type`), and `EINVAL` from `renameat2(RENAME_NOREPLACE)`, become `ENOTSUP` in the wrappers.
- **Attachments** (B1): on Linux, extended attributes and ACLs are dropped where they're applied, counted in two new
  shortfall kinds, `withoutExtendedAttributes` and `withoutAccessControlLists`; the entry keeps its mode and times.
  macOS is unchanged. A later `user.*` passthrough must never pass `security.*`, `trusted.*`, or `system.*`.
- **Staging tags** (S3): Linux's host tag is a hash of `/etc/machine-id` (not `boot_id`, as first planned: a tag that
  changed every boot would never sweep what a crash left) and the PID namespace's inode (containers sharing a volume
  don't judge each other's processes); unreadable, or a `/proc` that isn't this namespace's, no sweep. The start time
  is `/proc/PID/stat`'s field 22 (ticks since boot), parsed after the last `)`.
- **File identities** (S4): on for the local file systems `VolumeKind` lists by `f_type`; off on vfat, exFAT, and
  everything unlisted (network, FUSE, cluster).
- **Mapping archives** (S5): Linux maps directly (`truncationFaults` false), as Linux tools read in place; the
  explicit private copy uses `O_TMPFILE` in `$TMPDIR` (or `/tmp`), `mkstemp` and unlink where that's refused.
- **Devices** (S6): the walkers pack Darwin's `major << 24 | minor`; Linux's `mknodat` wrapper unpacks it and calls
  `makedev`. (Majors past 255 are already cut by the walkers: noted, not fixed.)
- **Passphrases** (S8): `readpassphrase` replaced on Linux by `/dev/tty` with echo off through `termios`, restored on
  return.
- **Case sensitivity** (S9): Linux: vfat and exFAT insensitive, everything else sensitive (ext4 `casefold` directories
  are a known gap).
- Flags on Linux: an `AttributeList` with flags returns `ENOTSUP` before any call, so the existing retry drops them
  and counts `withoutFlags` (M4). CPU count from `sched_getaffinity` (M5).

## Risks

- `EXDEV` also means "cross-device" for `linkat`/`renameat2`; mapped to an escape only where the call asked
  `RESOLVE_BENEATH`, so a real cross-device link keeps its own error.
- Private flag bits colliding with real ones: chosen above Linux's highest (`__O_TMPFILE` is bit 22, `AT_RECURSIVE`
  bit 15), stripped before every call; `openat2` refuses unknown bits, so a stray one fails loudly.
- An older kernel without `openat2` (< 5.6): extraction fails with a clear error ("Function not implemented") rather
  than weaker containment (probed). Kernels 5.6–6.5 work: see the outcome for the `AT_EMPTY_PATH` fallbacks.
- Linux's xattr refusal hides every Mac attribute; reported as shortfalls, as on a FAT volume.

## Outcome (2026-12-13)

`unwrap` and `nunzip` build on Linux (6.4.3-resolute; debug and release, no warnings in our code) and extract the
`archive-coverage` and `nativezip-formats` sets (54 archives) to the same trees as on macOS: paths, types, modes,
sizes, mtimes, SHA-256s, and link targets, row for row. The differences are the volume's, not the port's: the three
collision archives, which fail on the Mac's case-insensitive APFS, extract every distinct name on ext4, and
`duplicates.zip` keeps both `Case.txt` and `case.txt`. Times the archive doesn't give (extraction time) differ by
run, and DOS times are local: compared with `TZ=America/Detroit` in the container (swift-foundation's
`TimeZone.current` takes a zone name from `TZ`, not a POSIX rule like `EST5EDT,…`). The release build's trees match
the debug build's. Hostile tars (a link to an outside directory then a file through it, a link climbing out then a
file through it, `../../x`, `/tmp/outside/abs`) are refused or contained exactly as on the Mac; nothing appeared
outside. macOS: all eight packages build with tests and no warnings, and their fast suites pass.

What the port needed beyond the plan:

- `CDiskLinux`'s header includes no system header, only declarations (definitions in its `.c`, which includes
  glibc's with `_GNU_SOURCE`): a header that included them claimed `struct stat` from Swift's Glibc module ("not
  available due to missing import of defining module 'CDiskLinux'" wherever Disk used `stat`). `fstatfs`, `UTIME_OMIT`,
  `mallinfo2` (not in Swift's Glibc module either) are reached through it.
- `dev_t`/`ino_t` for stored device and inode numbers (Darwin's `Int32`/`UInt64`, Linux's `UInt`); `MAXSYMLINKS`
  (Linux counts 40); `st_birthtimespec` (zero: Linux's `AttributeList` drops creation times).
- Dispatch on Linux: `DispatchQueue` is a Swift object wrapping the C queue, so the lanes start with `queue.async`
  instead of `dispatch_async_f`; `DispatchQoS.QoSClass.rawValue` is internal there (compared by case instead).
- NativeRar's heap measurement moved to Disk's public `HeapUsage.bytesInUse` (`malloc_zone_statistics` on Darwin,
  `mallinfo2` on Linux); NativeStuffIt reads no resource fork on Linux; NativeMacEncodings' split-file scan ends a
  `d_name` at its NUL (Linux's `dirent` has no `d_namlen`); `nunzip` defines glibc's `FNM_CASEFOLD` (GNU, hidden);
  `UnwrapCommand` imports `FoundationNetworking` for `URLSession`; the password prompt is `termios` on `/dev/tty`,
  raw, so Ctrl-C restores echo before ending the process.

The review after implementing found one real failure and several smaller ones; fixed:

- **Kernels before 6.6 failed every mode** (confirmed by making `fchmodat2`, syscall 452, return `ENOSYS` under
  seccomp): only `fchmodat2` takes `AT_EMPTY_PATH`, and glibc's fallback refuses the flag with `EINVAL`. Ubuntu 22.04
  (5.15), Debian 12 (6.1), RHEL 9 (5.14) would all have failed. Now an open descriptor takes `fchown`/`fchmod`/`futimens`
  (any kernel), and an item opened `O_PATH` falls back to `/proc/self/fd/N` (`chmod`, and `utimensat` before 5.8) when
  `AT_EMPTY_PATH` is refused, never for a link (whose times are left on such a kernel). Under the same seccomp filter
  the whole comparison set matches the Mac as above.
- The staging sweep listed network file systems to skip, missing cluster ones several machines share (Lustre, GPFS,
  OCFS2, GFS2, BeeGFS), where one host could judge another's live PID gone. `VolumeKind` now lists the local file
  systems to sweep on (ext2–4, XFS, Btrfs, tmpfs, overlayfs, F2FS, ZFS, bcachefs, JFS, ReiserFS, ntfs3, HFS+, ramfs;
  vfat and exFAT), as Darwin's `MNT_LOCAL`.
- A `/proc` that isn't this PID namespace's (`unshare -p` without `--mount-proc`) disables the sweep.
- `resolve` passed a mode to `openat2` for any `O_DIRECTORY` open (`O_TMPFILE` includes that bit): latent, fixed.
- `renameat2(RENAME_NOREPLACE)`'s `EINVAL` becomes `ENOTSUP` only off the local file systems (on ext4 it is the
  rename's own error).

Left as they are: `openat2` refuses `O_PATH` with an access mode or `O_NONBLOCK`, so `O_SYMLINK` doesn't combine
with the private flags (no caller does; noted at its definition); a hard link whose source has a trailing slash
fails (`EPERM`, a copy then refused by `ELOOP`), nothing escaping, and `EntryPath` gives no such source.
