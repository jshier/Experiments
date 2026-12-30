#include "CFuzzCoverage.h"
#include <execinfo.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <unistd.h>

// Not checked by the sanitizers themselves: several threads note edges at once, and a count that loses one of them is right enough.
#define UNCHECKED __attribute__((no_sanitize("address", "thread", "undefined")))

// (This program has 1.3 million.)
enum { edge_limit = 1 << 22 };
static uint32_t edge_count;
static bool is_recording;
/// How often each edge was passed in this run, and which counts (as bits, by powers of 2) it had in all runs.
static uint8_t hits[edge_limit], seen[edge_limit];
static uint32_t passed[edge_limit];
static _Atomic uint32_t passed_count;
static uint32_t seen_count;

UNCHECKED void __sanitizer_cov_trace_pc_guard_init(uint32_t *start, uint32_t *end) {
    if (start == end || *start) return;
    for (; start < end; start++) *start = edge_count + 1 < edge_limit ? ++edge_count : 0;
}

UNCHECKED void __sanitizer_cov_trace_pc_guard(uint32_t *guard) {
    uint32_t edge = *guard;
    if (!is_recording || !edge) return;
    uint8_t count = hits[edge];
    if (count == 0) {
        uint32_t place = atomic_fetch_add_explicit(&passed_count, 1, memory_order_relaxed);
        if (place < edge_limit) passed[place] = edge;
    }
    if (count < 255) hits[edge] = count + 1;
}

uint32_t fuzz_edge_count(void) { return edge_count; }
UNCHECKED void fuzz_record(bool on) { is_recording = on; }
uint32_t fuzz_edges_seen(void) { return seen_count; }

UNCHECKED bool fuzz_take_new(void) {
    bool is_new = false;
    uint32_t count = atomic_exchange_explicit(&passed_count, 0, memory_order_relaxed);
    if (count > edge_limit) count = edge_limit;
    for (uint32_t i = 0; i < count; i++) {
        uint32_t edge = passed[i];
        if (!hits[edge]) continue;
        uint8_t bit = (uint8_t)(1 << (31 - __builtin_clz(hits[edge])));
        hits[edge] = 0;
        if (seen[edge] & bit) continue;
        if (!seen[edge]) seen_count++;
        seen[edge] |= bit;
        is_new = true;
    }
    return is_new;
}

static void print_stack(int number) {
    void *frames[64];
    static const char title[] = "\nfuzz: stack of a signal\n";
    write(STDERR_FILENO, title, sizeof title - 1);
    backtrace_symbols_fd(frames, backtrace(frames, 64), STDERR_FILENO);
    // What a shell says of a signal, without the crash report that the system would write.
    _exit(128 + number);
}

void fuzz_catch_signals(void) {
    static char stack[256 << 10];
    stack_t alternate = {.ss_sp = stack, .ss_size = sizeof stack};
    sigaltstack(&alternate, NULL);
    // (Bad accesses are AddressSanitizer's own when it's there: it says more, and then aborts.)
    static const int numbers[] = {SIGTRAP, SIGILL, SIGABRT, SIGSEGV, SIGBUS, SIGFPE};
    for (size_t i = 0; i < sizeof numbers / sizeof *numbers; i++) {
        struct sigaction action, old;
        sigaction(numbers[i], NULL, &old);
        if (old.sa_handler != SIG_DFL && old.sa_handler != SIG_IGN) continue;
        action.sa_handler = print_stack;
        action.sa_flags = SA_ONSTACK | SA_NODEFER;
        sigemptyset(&action.sa_mask);
        sigaction(numbers[i], &action, NULL);
    }
}

// libproc's, which its header leaves out: the footprint's maximum starts again from here.
extern int proc_reset_footprint_interval(int pid);

uint64_t fuzz_footprint(int pid) {
    struct rusage_info_v4 info = {0};
    return proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&info) ? 0 : info.ri_phys_footprint;
}
uint64_t fuzz_peak_footprint(void) {
    struct rusage_info_v4 info = {0};
    return proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&info) ? 0 : info.ri_interval_max_phys_footprint;
}
void fuzz_reset_peak(void) { proc_reset_footprint_interval(getpid()); }

uint64_t fuzz_load_address(void) { return (uint64_t)_dyld_get_image_header(0); }

#if __has_feature(thread_sanitizer)
// In place of ThreadSanitizer's own. Swift calls this for an `inout` access to a class's property, with the object's address: that is where the object's type is,
// which every use of the object reads, so each of them was a race. The property's own memory is checked as any other.
UNCHECKED void __tsan_external_write(void *address, void *caller, void *tag) { (void)address; (void)caller; (void)tag; }
#endif
