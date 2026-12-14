// Linux calls and constants that Swift's Glibc module doesn't export: it's imported without `_GNU_SOURCE`, so glibc's
// headers leave out `O_PATH`, `renameat2`, `copy_file_range`, and the rest of the GNU and Linux-specific API. Each
// function is one call; everything built from them (containment, the attribute calls, copying) is Swift, in
// Disk's `SyscallsLinux.swift`. Empty on other systems: Disk depends on this target only on Linux.
//
// This header includes no system header: a second copy of glibc's, seen with `_GNU_SOURCE`, would claim `struct stat`
// and the rest from Swift's Glibc module (then "not available due to missing import of defining module" wherever Disk
// uses them). The definitions are in `CDiskLinux.c`, which includes them with `_GNU_SOURCE`.

#ifndef C_DISK_LINUX_H
#define C_DISK_LINUX_H

#if defined(__linux__)
#include <stddef.h>
#include <stdint.h>

/// `openat2(directory, path, {flags, mode, resolve})`, by `syscall` (glibc's own wrapper is recent): the descriptor, or
/// -1 with `errno` set (`ENOSYS` before Linux 5.6).
int disk_openat2(int directory, const char *path, uint64_t flags, uint64_t mode, uint64_t resolve);

/// `renameat2(from, fromName, to, toName, flags)` (glibc 2.28): 0, or -1 with `errno` set.
int disk_renameat2(int fromDirectory, const char *from, int toDirectory, const char *to, unsigned int flags);

/// `copy_file_range(source, &sourceOffset, target, &targetOffset, count, 0)` (glibc 2.27): at the offsets given, which
/// it advances (the descriptors' own offsets are left alone); the bytes copied, 0 at the source's end, or -1 with
/// `errno` set.
long disk_copy_file_range(int source, int64_t *sourceOffset, int target, int64_t *targetOffset, size_t count);

/// The CPUs this process may run on (`sched_getaffinity`'s set, which a container's `cpuset` narrows), or 0 if it
/// can't be read.
int disk_cpu_count(void);

/// `makedev(major, minor)`: Linux's device number.
uint64_t disk_makedev(unsigned int major, unsigned int minor);

/// `fstatfs(descriptor).f_type`: the file system's magic number (`<linux/magic.h>`), or -1 with `errno` set.
long long disk_file_system_type(int descriptor);

/// The bytes glibc's malloc has handed out and not had back: `mallinfo2()`'s `uordblks + hblkhd` (arenas and blocks
/// mapped on their own).
size_t disk_heap_bytes_in_use(void);

/// `utimensat`'s `UTIME_OMIT`: a time left as it is.
extern const long disk_UTIME_OMIT;

/// `O_PATH`: a descriptor that names an item without opening it for reading or writing.
extern const int disk_O_PATH;
/// `O_TMPFILE`: an unnamed file in the directory given, gone with its last descriptor.
extern const int disk_O_TMPFILE;
/// `AT_EMPTY_PATH`: the `*at` call acts on the descriptor itself (`""` for the path).
extern const int disk_AT_EMPTY_PATH;
/// `renameat2`'s `RENAME_NOREPLACE`: fail with `EEXIST` rather than replace.
extern const unsigned int disk_RENAME_NOREPLACE;
/// `openat2`'s resolve flags (`<linux/openat2.h>`, the kernel's ABI).
extern const uint64_t disk_RESOLVE_NO_MAGICLINKS;
extern const uint64_t disk_RESOLVE_NO_SYMLINKS;
extern const uint64_t disk_RESOLVE_BENEATH;

#endif // __linux__
#endif // C_DISK_LINUX_H
