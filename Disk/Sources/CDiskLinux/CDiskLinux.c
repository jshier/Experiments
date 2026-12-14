// The definitions `CDiskLinux.h` declares, with glibc's headers seen with `_GNU_SOURCE` (here only, never in the
// header Swift imports). Each function is one call.

#if defined(__linux__)
#define _GNU_SOURCE 1

#include <fcntl.h>
#include <malloc.h>
#include <sched.h>
#include <stdio.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <unistd.h>

#include "CDiskLinux.h"

/// `openat2(2)`'s `struct open_how` (the kernel's ABI: three 64-bit fields, 24 bytes).
struct disk_open_how {
    uint64_t flags;
    uint64_t mode;
    uint64_t resolve;
};

int disk_openat2(int directory, const char *path, uint64_t flags, uint64_t mode, uint64_t resolve) {
    struct disk_open_how how = { flags, mode, resolve };
    return (int)syscall(SYS_openat2, directory, path, &how, sizeof how);
}

int disk_renameat2(int fromDirectory, const char *from, int toDirectory, const char *to, unsigned int flags) {
    return renameat2(fromDirectory, from, toDirectory, to, flags);
}

long disk_copy_file_range(int source, int64_t *sourceOffset, int target, int64_t *targetOffset, size_t count) {
    return copy_file_range(source, (off_t *)sourceOffset, target, (off_t *)targetOffset, count, 0);
}

int disk_cpu_count(void) {
    cpu_set_t set;
    if (sched_getaffinity(0, sizeof set, &set) != 0) return 0;
    return CPU_COUNT(&set);
}

uint64_t disk_makedev(unsigned int major, unsigned int minor) {
    return makedev(major, minor);
}

long long disk_file_system_type(int descriptor) {
    struct statfs info;
    if (fstatfs(descriptor, &info) != 0) return -1;
    return (long long)(unsigned long)info.f_type;
}

size_t disk_heap_bytes_in_use(void) {
    struct mallinfo2 info = mallinfo2();
    return info.uordblks + info.hblkhd;
}

const long disk_UTIME_OMIT = UTIME_OMIT;

const int disk_O_PATH = O_PATH;
const int disk_O_TMPFILE = O_TMPFILE;
const int disk_AT_EMPTY_PATH = AT_EMPTY_PATH;
const unsigned int disk_RENAME_NOREPLACE = RENAME_NOREPLACE;
const uint64_t disk_RESOLVE_NO_MAGICLINKS = 0x02;
const uint64_t disk_RESOLVE_NO_SYMLINKS = 0x04;
const uint64_t disk_RESOLVE_BENEATH = 0x08;

#endif // __linux__
