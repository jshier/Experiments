#!/usr/bin/perl
# Generates core.c (to stdout): how wide one core is, how many instructions it keeps in flight, and what a
# mispredicted branch costs, each measurement a loop entirely in inline asm. Tools/probe compiles the result with
# `-mcpu=apple-m1` (the floor ISA) into its cache; run it through `Tools/probe core`, not by hand.
#
# Method (Tools/probes/README.md, "core", has the reasoning):
# - units: a 360-instruction loop body of one instruction kind, or a repeating mix of kinds, every instruction
#   independent of the others of its kind but the chains long enough not to limit; instructions per cycle. A
#   single kind's rate is how many of its units the core has (or the issue limit, if lower); the best mix's rate is
#   the dispatch width, when no single kind is saturated.
# - window: two pointer chases through 512 MB (every load a DRAM miss), each iteration `ldr x1,[x1]`, N fillers,
#   `ldr x2,[x2]`, N fillers. While N fillers and a load fit in the structure the filler occupies, the two misses
#   overlap and an iteration takes one miss; past it they serialize and it takes two. The N where the time crosses
#   1.5 misses is that structure's size: nops measure the reorder window, adds the integer registers the renamer
#   can hand out, add.16b the vector registers, L1 loads and stores the load and store queues.
# - mispredict: a branch on a byte from 4 MB of random bytes (half zero) against all-zero bytes; the extra cycles
#   divided by the mispredicts (half the branches) are the penalty.
# - Cycles come from a dependent scalar `add` chain (1 cycle each), timed next to every measurement.
use strict; use warnings;

my $unroll = 360;                                  # a multiple of every mix length below
my @xadd = (9 .. 15, 19 .. 23);                    # 12 chains of adds (not x0-x8, x16-x18, x24-x30)
my @xld = (24 .. 28, 6 .. 8);                      # load destinations and store sources
my @vreg = (8 .. 31);                              # 24 vector chains

# Kinds: template with D for the register, and a byte offset step for memory operands (O).
my %kind = (
  add  => ['add xD, xD, #1', \@xadd, 0],
  vadd => ['add vD.16b, vD.16b, v1.16b', \@vreg, 0],
  nop  => ['nop', [0], 0],
  addi => ['add xD, x3, #1', \@xadd, 0],
  mov  => ['mov xD, x3', \@xadd, 0],
  eor  => ['eor xD, x3, x4', \@xadd, 0],
  ldr  => ['ldr xD, [x5, #O]', \@xld, 8],
  ldrq => ['ldr qD, [x5, #O]', \@vreg, 16],
  str  => ['str xD, [x5, #O]', \@xld, 8],
);
# name, pattern of kinds (repeated to fill the body)
my @units = (
  ['add x', ['add']],
  ['add x (no chain)', ['addi']],
  ['eor x (no chain)', ['eor']],
  ['mov x (register)', ['mov']],
  ['add.16b', ['vadd']],
  ['ldr x (L1)', ['ldr']],
  ['ldr q (L1)', ['ldrq']],
  ['str x (L1)', ['str']],
  ['ldr x + str x', ['ldr', 'str']],
  ['nop', ['nop']],
  ['mix add x, add.16b 1:1', ['add', 'vadd']],
  ['mix add x, add.16b 2:1', ['add', 'add', 'vadd']],
  ['mix add x, add.16b, ldr x 1:1:1', ['add', 'vadd', 'ldr']],
  ['mix add x, add.16b, ldr x 2:2:1', ['add', 'add', 'vadd', 'vadd', 'ldr']],
  ['mix add x, add.16b, ldr x 4:3:2', ['add', 'add', 'add', 'add', 'vadd', 'vadd', 'vadd', 'ldr', 'ldr']],
  ['mix add x, add.16b, ldr x 4:4:2', ['add', 'add', 'add', 'add', 'vadd', 'vadd', 'vadd', 'vadd', 'ldr', 'ldr']],
  ['mix add x, add.16b, ldr x, str x 3:3:2:1', ['add', 'add', 'add', 'vadd', 'vadd', 'vadd', 'ldr', 'ldr', 'str']],
);

sub body {
  my ($pattern) = @_;
  my (%next, @lines);
  for my $i (0 .. $unroll - 1) {
    my $k = $pattern->[$i % @$pattern];
    my ($tmpl, $regs, $step) = @{$kind{$k}};
    my $n = $next{$k}++;
    (my $l = $tmpl) =~ s/D/$regs->[$n % @$regs]/g;
    my $off = ($n % 32) * $step;
    $l =~ s/O/$off/g;
    push @lines, $l;
  }
  return join('\n\t', @lines);
}

# Window fillers: .rept/.irp blocks (N a multiple of 8), so the source stays small.
my @fillers = (
  ['nop', '.rept N\n\tnop\n\t.endr'],
  ['add x', '.rept N/8\n\t.irp r,x9,x10,x11,x12,x13,x14,x15,x19\n\tadd \\\\r, x3, x4\n\t.endr\n\t.endr'],
  ['add.16b', '.rept N/8\n\t.irp r,v8.16b,v9.16b,v10.16b,v11.16b,v12.16b,v13.16b,v14.16b,v15.16b\n\tadd \\\\r, v1.16b, v2.16b\n\t.endr\n\t.endr'],
  ['mov x (register)', '.rept N/8\n\t.irp r,x9,x10,x11,x12,x13,x14,x15,x19\n\tmov \\\\r, x3\n\t.endr\n\t.endr'],
  ['add x + add.16b 1:1', '.rept N/8\n\t.irp r,x9,x10,x11,x12\n\tadd \\\\r, x3, x4\n\t.endr\n\t.irp r,v8.16b,v9.16b,v10.16b,v11.16b\n\tadd \\\\r, v1.16b, v2.16b\n\t.endr\n\t.endr'],
  ['ldr x (L1)', '.rept N/8\n\t.irp r,x9,x10,x11,x12,x13,x14,x15,x19\n\tldr \\\\r, [x5]\n\t.endr\n\t.endr'],
  ['str x (L1)', '.rept N/8\n\t.irp r,x9,x10,x11,x12,x13,x14,x15,x19\n\tstr \\\\r, [x5]\n\t.endr\n\t.endr'],
);
my @ns = ((map { $_ * 16 } 0 .. 64), (map { 1024 + $_ * 64 } 1 .. 16));   # 0 to 1,024 by 16, then to 2,048 by 64

my $clobbers = join(', ', (map { "\"x$_\"" } 1 .. 4, 6 .. 17, 19 .. 28), (map { "\"v$_\"" } 0 .. 31), '"cc"', '"memory"');
my $init = join('\n\t', 'movi v1.16b, #3', 'movi v2.16b, #5', 'mov x3, #7', 'mov x4, #9',
  (map { "movi v$_.16b, #1" } @vreg), (map { "mov x$_, #3" } @xadd, @xld));

print <<"C";
// Generated by Tools/probes/gen-core.pl: don't edit, edit the generator.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <time.h>
#include <pthread.h>
#include <sys/qos.h>
#define UNROLL $unroll
#define INIT "$init\\n\\t"
static inline uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static uint64_t l1buf[512] __attribute__((aligned(128)));
// Pointers in the chase are stored XORed with this, so the data memory-dependent prefetcher (M3 and later scan
// loaded lines for pointers and fetch their targets) cannot run the chase ahead of the core.
#define KEY 0x5A5A000000000000ull
C

my $cal = join('\n\t', ('add x2, x2, #1') x $unroll);
print "static double run_cal(long iters) { uint64_t t = now(); register long n __asm__(\"x0\") = iters; "
    . "__asm__ volatile(\"1:\\n\\t$cal\\n\\tsubs x0, x0, #1\\n\\tb.ne 1b\" : \"+r\"(n) :: \"x2\", \"cc\"); return (double)(now() - t); }\n";

my @urows;
my $n = 0;
for my $u (@units) {
  my ($name, $pattern) = @$u;
  my $b = body($pattern);
  print "static double u$n(long iters) { uint64_t t = now(); register long n __asm__(\"x0\") = iters; register uint64_t *m __asm__(\"x5\") = l1buf; "
      . "__asm__ volatile(INIT \"1:\\n\\t$b\\n\\tsubs x0, x0, #1\\n\\tb.ne 1b\" : \"+r\"(n) : \"r\"(m) : $clobbers); return (double)(now() - t); }\n";
  push @urows, "  {\"$name\", u$n},\n";
  $n++;
}
print "typedef double (*unit_fn)(long);\nstruct unit { const char *name; unit_fn fn; };\nstatic struct unit units[] = {\n", @urows, "};\n";

my @wrows;
my $f = 0;
for my $fill (@fillers) {
  my ($name, $block) = @$fill;
  my @fns;
  for my $count (@ns) {
    (my $blk = $block) =~ s/\bN\b/$count/g;
    $blk = '' if $count == 0;
    print "static double w${f}_$count(long iters, uint64_t **a, uint64_t **b) { uint64_t t = now(); "
        . "register long n __asm__(\"x0\") = iters; register uint64_t *p __asm__(\"x1\") = *a; register uint64_t *q __asm__(\"x2\") = *b; "
        . "register uint64_t *m __asm__(\"x5\") = l1buf; register uint64_t k __asm__(\"x6\") = KEY; "
        . "__asm__ volatile(\"mov x3, #7\\n\\tmov x4, #9\\n\\t1:\\n\\tldr x1, [x1]\\n\\teor x1, x1, x6\\n\\t$blk\\n\\tldr x2, [x2]\\n\\teor x2, x2, x6\\n\\t$blk\\n\\tsubs x0, x0, #1\\n\\tb.ne 1b\" "
        . ": \"+r\"(n), \"+r\"(p), \"+r\"(q) : \"r\"(m), \"r\"(k) : \"x3\", \"x4\", \"x9\", \"x10\", \"x11\", \"x12\", \"x13\", \"x14\", \"x15\", \"x19\", "
        . "\"v8\", \"v9\", \"v10\", \"v11\", \"v12\", \"v13\", \"v14\", \"v15\", \"cc\", \"memory\"); t = now() - t; *a = p; *b = q; return (double)t; }\n";
    push @fns, "w${f}_$count";
  }
  push @wrows, "  {\"$name\", {" . join(', ', @fns) . "}},\n";
  $f++;
}
my $nns = scalar @ns;
print "#define NNS $nns\nstatic const int ns_list[NNS] = {" . join(', ', @ns) . "};\n";
print "typedef double (*win_fn)(long, uint64_t **, uint64_t **);\nstruct filler { const char *name; win_fn fn[NNS]; };\nstatic struct filler fillers[] = {\n", @wrows, "};\n";

print <<'C';
#define NUNITS (int)(sizeof units / sizeof units[0])
#define NFILLERS (int)(sizeof fillers / sizeof fillers[0])

// The branch loop: one load, one conditional branch on it, one add, the loop's own subs/b.ne.
static double run_branch(const uint8_t *bytes, long count) {
    uint64_t t = now();
    register const uint8_t *p __asm__("x1") = bytes; register long n __asm__("x0") = count;
    __asm__ volatile("mov x4, #0\n\t1:\n\tldrb w3, [x1], #1\n\tcbz w3, 2f\n\tadd x4, x4, #1\n\t2:\n\tsubs x0, x0, #1\n\tb.ne 1b"
                     : "+r"(n), "+r"(p) :: "x3", "x4", "cc", "memory");
    return (double)(now() - t);
}

static double best_unit(unit_fn f, long iters, int reps) { double b = 1e30; for (int i = 0; i < reps; i++) { double t = f(iters); if (t < b) b = t; } return b; }
static double ghz_of(long iters, int reps) { return (double)iters * UNROLL / best_unit(run_cal, iters, reps); }

static int compare_doubles(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return (x > y) - (x < y); }
static double median3(double a, double b, double c) { double v[3] = {a, b, c}; qsort(v, 3, sizeof *v, compare_doubles); return v[1]; }

static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint64_t next_random(void) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return rng; }

// A random cyclic pointer chase over `bytes`, one pointer per 128-byte line (every load a new line and, at 512 MB, a
// DRAM miss and mostly a TLB miss). Returns two starting points half a cycle apart.
static uint64_t *chase(size_t bytes, uint64_t **second) {
    size_t lines = bytes / 128, stride = 128 / sizeof(uint64_t);
    uint64_t *mem = 0;
    if (posix_memalign((void **)&mem, 16384, bytes)) { perror("posix_memalign"); exit(1); }
    size_t *order = malloc(lines * sizeof *order);
    if (!order) { perror("malloc"); exit(1); }
    for (size_t i = 0; i < lines; i++) order[i] = i;
    for (size_t i = lines - 1; i > 0; i--) { size_t j = next_random() % (i + 1); size_t s = order[i]; order[i] = order[j]; order[j] = s; }
    for (size_t i = 0; i < lines; i++) mem[order[i] * stride] = (uint64_t)&mem[order[(i + 1) % lines] * stride] ^ KEY;
    *second = &mem[order[lines / 2] * stride];
    uint64_t *first = &mem[order[0] * stride];
    free(order);
    return first;
}

static void usage(void) {
    fprintf(stderr, "usage: core [units|mispredict|window|sweep] [-q]\n"
                    "  units: instructions per cycle of one kind or a mix; mispredict: a mispredicted branch's cost;\n"
                    "  window: how many of each filler fit in flight while two DRAM misses overlap; sweep: the cycles per\n"
                    "  iteration behind window, by filler and count. No part: units, mispredict, window, separated by a\n"
                    "  blank line. -q: shorter, noisier.\n");
    exit(2);
}

static void do_units(int quick) {
    long iters = (quick ? 4000000 : 16000000) / UNROLL;
    printf("row\tper_cycle\tper_cycle_with_loop\tspread_pct\n");
    for (int i = 0; i < NUNITS; i++) {
        double rate[3];
        for (int r = 0; r < 3; r++) {
            double ghz = ghz_of(iters / 4, 3);
            double cycles = best_unit(units[i].fn, iters, quick ? 2 : 3) * ghz / iters;  // per iteration
            rate[r] = UNROLL / cycles;
        }
        double m = median3(rate[0], rate[1], rate[2]);
        double lo = rate[0], hi = rate[0];
        for (int r = 1; r < 3; r++) { if (rate[r] < lo) lo = rate[r]; if (rate[r] > hi) hi = rate[r]; }
        printf("%s\t%.2f\t%.2f\t%.1f\n", units[i].name, m, m * (UNROLL + 2) / UNROLL, (hi - lo) / m * 100);
    }
}

static void do_window(int quick, int sweep) {
    size_t bytes = (size_t)512 << 20;
    uint64_t *b = 0, *a = chase(bytes, &b);
    long iters = quick ? 4000 : 12000;
    int reps = quick ? 2 : 3;
    static double cycles[NFILLERS][NNS];
    if (sweep) printf("filler\tn\tcycles_per_iteration\tmisses\n");
    for (int f = 0; f < NFILLERS; f++) {
        for (int k = 0; k < NNS; k++) {
            double best = 1e30;
            for (int r = 0; r < reps; r++) {
                double ghz = ghz_of(20000, 1);
                double t = fillers[f].fn[k](iters, &a, &b) * ghz / iters;
                if (t < best) best = t;
            }
            cycles[f][k] = best;
        }
        // One miss: the median of the three smallest N, where the two chases overlap.
        double base = median3(cycles[f][0], cycles[f][1], cycles[f][2]);
        if (sweep) for (int k = 0; k < NNS; k++) printf("%s\t%d\t%.0f\t%.2f\n", fillers[f].name, ns_list[k], cycles[f][k], cycles[f][k] / base);
    }
    if (sweep) return;
    printf("filler\tsize\tone_miss_cycles\n");
    for (int f = 0; f < NFILLERS; f++) {
        double base = median3(cycles[f][0], cycles[f][1], cycles[f][2]);
        int k = 0;
        while (k < NNS && cycles[f][k] < base * 1.5) k++;
        if (k == NNS) { printf("%s\t>%d\t%.0f\n", fillers[f].name, ns_list[NNS - 1], base); continue; }
        // Interpolate the crossing between the last N below 1.5 misses and the first above; + 1 for the load.
        double n0 = ns_list[k - 1], n1 = ns_list[k], c0 = cycles[f][k - 1], c1 = cycles[f][k];
        double cross = n0 + (base * 1.5 - c0) / (c1 - c0) * (n1 - n0);
        printf("%s\t%.0f\t%.0f\n", fillers[f].name, cross + 1, base);
    }
}

static void do_mispredict(int quick) {
    long count = (long)4 << 20;
    uint8_t *random_bytes = malloc(count), *zeros = calloc(count, 1);
    if (!random_bytes || !zeros) { perror("malloc"); exit(1); }
    long taken = 0;
    for (long i = 0; i < count; i++) { random_bytes[i] = next_random() & 1; taken += random_bytes[i] == 0; }
    int reps = quick ? 3 : 7;
    double r_best = 1e30, z_best = 1e30, ghz = 0;
    for (int r = 0; r < reps; r++) {
        ghz = ghz_of(20000, 3);
        double tr = run_branch(random_bytes, count) * ghz, tz = run_branch(zeros, count) * ghz;
        if (tr < r_best) r_best = tr;
        if (tz < z_best) z_best = tz;
    }
    // Random bytes: the predictor guesses right about half the time, so mispredicts are about count / 2.
    double mispredicts = count / 2.0;
    printf("row\tcycles_per_branch\tpenalty_cycles\n");
    printf("predictable (all zero)\t%.2f\t-\n", z_best / count);
    printf("random (half zero)\t%.2f\t%.1f\n", r_best / count, (r_best - z_best) / mispredicts);
    fprintf(stderr, "mispredict: %.3f GHz, %ld of %ld random bytes are zero\n", ghz, taken, count);
    free(random_bytes); free(zeros);
}

int main(int argc, char **argv) {
    const char *part = 0;
    int quick = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "-q")) quick = 1;
        else if (!strcmp(argv[i], "units") || !strcmp(argv[i], "window") || !strcmp(argv[i], "mispredict") || !strcmp(argv[i], "sweep")) part = argv[i];
        else usage();
    }
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    uint64_t until = now() + 400000000ull;  // warm up: let the clock ramp
    while (now() < until) run_cal(1000);
    fprintf(stderr, "clock: %.3f GHz\n", ghz_of(20000, 5));
    if (!part || !strcmp(part, "units")) { do_units(quick); if (!part) printf("\n"); }
    if (!part || !strcmp(part, "mispredict")) { do_mispredict(quick); if (!part) printf("\n"); }
    if (!part || !strcmp(part, "window")) do_window(quick, 0);
    if (part && !strcmp(part, "sweep")) do_window(quick, 1);
    return 0;
}
C
