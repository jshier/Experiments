// What a run costs: the kernel's counts for this process, and allocations.

#include <libproc.h>
#include <stdatomic.h>
#include <sys/resource.h>
#include <unistd.h>
#include "CReferences.h"

void process_counts(uint64_t *instructions, uint64_t *cycles) {
    struct rusage_info_v4 info;
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&info) != 0) { *instructions = *cycles = 0; return; }
    *instructions = info.ri_instructions;
    *cycles = info.ri_cycles;
}

// libmalloc calls this, if it's set, for every allocation and release of every zone (how malloc stack logging works).
typedef void (malloc_logger_t)(uint32_t type, uintptr_t arg1, uintptr_t arg2, uintptr_t arg3, uintptr_t result, uint32_t frames_to_skip);
extern malloc_logger_t *malloc_logger;

static _Atomic uint64_t mallocs;

static void count(uint32_t type, uintptr_t arg1, uintptr_t arg2, uintptr_t arg3, uintptr_t result, uint32_t frames_to_skip) {
    (void)arg1, (void)arg2, (void)arg3, (void)result, (void)frames_to_skip;
    if (type & 2) atomic_fetch_add_explicit(&mallocs, 1, memory_order_relaxed);
}

void count_mallocs(int is_on) {
    atomic_store(&mallocs, 0);
    malloc_logger = is_on ? count : 0;
}

uint64_t malloc_count(void) { return atomic_load(&mallocs); }
