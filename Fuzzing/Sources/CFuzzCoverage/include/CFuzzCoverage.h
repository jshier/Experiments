// What a fuzzer needs from C: the callbacks that `-sanitize-coverage=edge,trace-pc-guard` calls, a page of numbers that a worker shares
// with its parent, and a handler that prints where a signal came from. No algorithm is here: the loop is Swift (FuzzCore).
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/// The start of the file that a worker and its parent both map; the input being run is behind it. The worker writes, but for `stop`.
typedef struct {
    uint64_t runs;
    /// When the run began (`CLOCK_UPTIME_RAW`, ns); 0 between runs.
    uint64_t runStart;
    /// Of the input being run.
    uint64_t inputByteCount;
    uint64_t edges;
    uint64_t corpusCount;
    /// Set once a worker has run its seeds.
    uint64_t isReady;
    /// Set by the parent: end after this run.
    uint64_t stop;
} FuzzShared;

/// How many edges the program has.
uint32_t fuzz_edge_count(void);
/// Notes edges from now on (`true`) or not.
void fuzz_record(bool on);
/// Goes over the edges noted since the last call and forgets them. Returns whether one of them was new, or was passed a new number of times (by powers of 2).
bool fuzz_take_new(void);
/// How many edges have been passed so far.
uint32_t fuzz_edges_seen(void);

/// Prints the stack of a trap, an abort, or a bad access to stderr, and ends the process with 128 and the signal's number.
void fuzz_catch_signals(void);

/// The process's memory now, and the most of it since the last `fuzz_reset_peak`.
uint64_t fuzz_footprint(int pid);
uint64_t fuzz_peak_footprint(void);
void fuzz_reset_peak(void);

/// Where the program was loaded, for `atos`.
uint64_t fuzz_load_address(void);

/// The Swift runtime's; the caller frees what it returns.
char *swift_demangle(const char *name, size_t length, char *output, size_t *outputLength, uint32_t flags);
