// How every program here measures: each decoder decodes each image once without a clock, then over and over for a while and at least five times (once if there's no time at all, for the checksums), and the
// best time, and the instructions and cycles of a decoding, are told with a checksum of the pixels. (Ours and Rust's programs do the same: `leastRounds` and `least_rounds`.)
#ifndef MEASURE_H
#define MEASURE_H
#include <libproc.h>
#include <mach/mach_time.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>
#include <zlib.h>

/// An image's file, and what it's decoded to: `rgba` for 8-bit RGBA, not premultiplied, else the file's own channels and depth.
typedef struct { const uint8_t *bytes; size_t count; bool rgba; uint8_t *room; size_t roomCount; uint32_t width, height; size_t made; } Job;
/// Decodes into the job's room, or anywhere if it can't, and says how many bytes that made; 0 if it can't.
typedef size_t (*Decode)(Job *job, const uint8_t **made);

/// The best of one round against the best of many is luck: slow decoders had one until 2026-12-30.
static inline uint64_t leastRounds(uint64_t budget) { return budget == 0 ? 1 : 5; }

static uint64_t nanoseconds(void) {
    static mach_timebase_info_data_t base;
    if (base.denom == 0) mach_timebase_info(&base);
    return mach_absolute_time() * base.numer / base.denom;
}
static void counts(uint64_t *instructions, uint64_t *cycles) {
    struct rusage_info_v4 info;
    proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&info);
    *instructions = info.ri_instructions; *cycles = info.ri_cycles;
}
#endif
