# Every core, no waiting: Swift concurrency on a Mac, and how Bytes uses it

A Mac Studio has 32 cores, and unpacking Xcode is ten gigabytes of work. Starting more threads does not keep them all
busy: they must not wait on one another, their memory must stay bounded, results must come out in order, and the file
system must not be crowded. This document explains Swift's tools for that, from threads up to task priority, and how our
code uses them.

**What Bytes is.** Bytes is our Swift library for reading and writing binary data. Its `BytesAsync` module holds the
waiting, work-sharing, and budgeting primitives described here, and BytesCompression (the codecs), Disk (writing
extracted files), the archive readers, and the Unwrap app for macOS are built on them.

**How to read it.** You need threads and locks, and no experience of Swift's `async`. [Part
I](#part-i-how-concurrent-work-runs-on-a-mac) is about the system: how cores, threads, Dispatch, tasks, executors,
structured concurrency, and priority work, and how to see what they are doing. [Part
II](#part-ii-how-bytes-keeps-every-core-busy) is about the code: how BytesAsync waits without allocating, hands out
work, budgets memory, and keeps order, and how the codecs, Disk, and the archive readers build on it. Each term is in
**bold** where it is defined, and the [Glossary](#glossary) collects them. [FOUNDATIONS.md](FOUNDATIONS.md) explains the
CPU, [OPTIMIZATION.md](OPTIMIZATION.md) the Bytes APIs and codecs, and [APFS.md](../Disk/APFS.md) the file system.

**The machine.** Unless a section says otherwise, numbers come from an Apple M3 Ultra (24 performance and 8 efficiency
cores, 256 GB) running macOS 27.2 to 27.3.1, with Xcode 27.3 (Swift 6.4.4) and release builds. A few come from an Apple
M1 Max (8 performance and 2 efficiency cores), and those say so. Many timings were taken while other work ran; counts
of allocations, task switches, and instructions are the firm numbers.

<!-- src: sysctl on 2026-12-20: machdep.cpu.brand_string "Apple M3 Ultra", hw.perflevel0.physicalcpu 24, hw.perflevel1.physicalcpu 8, sw_vers 27.3 (rows from 2026-12-18 are macOS 27.3, older rows 27.2.1); Bytes/FOUNDATIONS.md "The machines"; AGENTS.md "Parallel agents" ("Timings aren't trustworthy while other agents build: judge by instruction and allocation counts") -->

## Contents

- [Part I. How concurrent work runs on a Mac](#part-i-how-concurrent-work-runs-on-a-mac)
  - [1. Cores, threads, and the scheduler](#1-cores-threads-and-the-scheduler)
  - [2. Dispatch and the kernel's thread pool](#2-dispatch-and-the-kernels-thread-pool)
  - [3. Tasks, jobs, and suspension](#3-tasks-jobs-and-suspension)
  - [4. Executors and isolation](#4-executors-and-isolation)
  - [5. Structured concurrency](#5-structured-concurrency)
  - [6. Priority, from a task to a thread](#6-priority-from-a-task-to-a-thread)
  - [7. What goes wrong, and how to see it](#7-what-goes-wrong-and-how-to-see-it)
- [Part II. How Bytes keeps every core busy](#part-ii-how-bytes-keeps-every-core-busy)
  - [1. The rules](#1-the-rules)
  - [2. Waiting without allocating](#2-waiting-without-allocating)
  - [3. Handing out work](#3-handing-out-work)
  - [4. Memory as the limit](#4-memory-as-the-limit)
  - [5. Off the cooperative pool](#5-off-the-cooperative-pool)
  - [6. Priority in practice](#6-priority-in-practice)
  - [7. Case studies](#7-case-studies)
  - [8. Testing concurrent code](#8-testing-concurrent-code)

- [Glossary](#glossary)
- [Further reading](#further-reading)

## Part I. How concurrent work runs on a Mac

[FOUNDATIONS.md](FOUNDATIONS.md) explained how one core runs one thread's instructions, and [OPTIMIZATION.md, Part
III](OPTIMIZATION.md#part-iii-concurrency) followed three programs through Swift's concurrency runtime and said what
each piece costs. This part starts lower and goes wider. It explains what a thread is to the kernel, how the scheduler
decides which of a Mac's cores runs it, what Dispatch and the kernel's thread pool do with queues of blocks, what a
Swift task is and how the runtime runs it on those threads, and how priority travels (and fails to travel) from a task
down to a core. It ends with what goes wrong and how to see it. Part II shows how BytesAsync and the archive packages
use all of this.

Where a mechanism has no benchmark behind it, a small probe program confirms it on the same M3 Ultra. The probes ran
while other work was using the machine (a load average of 4 to 40), so they show mechanisms and ratios, not
benchmark-quality times.

<!-- src: sysctl -n machdep.cpu.brand_string hw.perflevel0.physicalcpu hw.perflevel1.physicalcpu on 2026-12-12 (Apple M3 Ultra, 24, 8); sw_vers (27.2.1); Bytes/FOUNDATIONS.md "The machines" (Swift 6.4.4); probes: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/*.swift and out-*.txt -->

### 1. Cores, threads, and the scheduler

#### 1.1 Performance and efficiency cores

An Apple silicon chip has two kinds of core. **Performance cores** (P cores) are wide, fast, and power hungry;
**efficiency cores** (E cores) are narrower, run at a lower clock, and use a fraction of the energy for the same
instruction count. The M3 Ultra has 24 and 8, the M1 Max 8 and 2. [FOUNDATIONS.md, section
1.7](FOUNDATIONS.md#17-performance-cores-efficiency-cores-and-clocks) has the microarchitecture; what matters here is
that the operating system, not the program, decides which kind of core runs each thread, and that the decision follows
from a number the thread carries.
<!-- src: sysctl hw.perflevel0.physicalcpu hw.perflevel1.physicalcpu (24, 8) on the M3 Ultra, 2026-12-12; Bytes/FOUNDATIONS.md "The machines" (M1 Max 8P+2E) -->

The program sees one flat count: `ProcessInfo.processInfo.activeProcessorCount` and `hw.ncpu` both say 32 on the M3
Ultra. Code that sizes a pool "by cores" therefore sizes it for 24 fast and 8 slow cores at once, and a pool of 32 CPU
bound threads finishes when its slowest thread does. The next sections explain what lands on which kind of core.
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-pool.txt line 1 ("cores: 32"); sysctl -n hw.ncpu hw.logicalcpu (32, 32) -->

#### 1.2 Threads, Mach threads, and what the scheduler holds

A **thread** is the kernel's unit of scheduling: a saved set of registers, a stack, a priority, and some accounting. On
macOS the kernel (XNU) calls its threads **Mach threads**; a POSIX thread (`pthread`) is a Mach thread plus libc's
bookkeeping, and `Thread` in Foundation and the threads Dispatch creates are pthreads. A thread is in one of three
states that matter: **running** on a core, **runnable** (ready, waiting for a core), or **blocked** (waiting for
something: a lock, a file read, a semaphore, a timer, an empty workqueue). The **scheduler** is the kernel code that, on
each core, picks the next runnable thread when the current one blocks, uses up its time slice, or is preempted by a more
important one.
<!-- src: general background: XNU's thread and scheduler design (osfmk/kern/thread.c, sched_prim.c); Apple, "Kernel Programming Guide: Mach Overview" (archived) -->

Three properties of a thread explain most of the behaviour described here.

- **It has a stack that the kernel allocates.** Threads of the cooperative pool have 512 KiB stacks, which bounds what
  you can put on one (the main thread's is larger, 8 MiB by default).

  <!-- src: NativeAEA/ARCHITECTURE.md §9 "Stacks: cooperative threads have 512 KiB (the old threads had 1 MiB)"; ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-pool.txt line 3 (`stack=524 KiB` in `pthread_get_stacksize_np`, about 512 KiB as the kernel rounds it); the 8 MiB main stack is the default `ulimit -s` and is not measured here -->
- **It has a priority**, a number the scheduler compares (section 1.3).
- **A switch between threads costs something real** (section 1.5), so the cheapest concurrency is the kind that does not
  create, wake, or switch threads at all.

#### 1.3 Scheduling priority numbers

XNU gives every thread a **scheduling priority**, an integer from 0 to 127; a higher number wins a core when several
threads are runnable. Ordinary application threads live in a **timeshare band**, where the number is a base priority set
from the thread's quality-of-service class (below) minus a penalty that grows as the thread uses CPU and shrinks as it
waits, so that a thread that spins does not starve one that sleeps. `ps -M -p PID` prints the current priority of every
thread of a process (the `PRI` column; the `T` suffix means timeshare), and `thread_info(THREAD_EXTENDED_INFO)` returns
three numbers for the calling thread: `pth_priority` (the base), `pth_curpri` (the current, after the usage penalty),
and `pth_maxpriority`.
<!-- src: general background: XNU's timeshare scheduling with a usage-based priority penalty (osfmk/kern/sched_*.c); `ps(1)` "-M: Print the threads corresponding to the processes"; probe ~/Scratch/docs-conc-disk.noindex/conc-a/probes/pool.swift `schedPriority()` -->

The probe shows the penalty at work: a thread of the cooperative pool that had just run CPU-bound tasks reported a base
priority of 31 and a current priority of 23 to 29 in different runs, and 31 and 31 when it had been idle.
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-pool.txt line 3 (`sched=31/cur 29/max 63`; another run of the same probe, in the transcript this document was written from, read `cur 23`); line 8 (`sched=31/cur 31/max 63` on a fresh global-queue thread) -->

The base priority comes from the QoS class.

#### 1.4 QoS classes and the priorities they map to

A **quality-of-service class** (QoS class) is a label for how much the user cares about a piece of work. There are five
that a program normally uses, from most to least urgent: **user-interactive** (the main thread's, for drawing and
input), **user-initiated** (work the user is waiting for), **default**, **utility** (long-running work with a progress
bar), and **background** (work the user does not see). Dispatch's `DispatchQoS.QoSClass`,
`pthread_attr_set_qos_class_np`, and Swift's `TaskPriority` all name the same five.

The kernel maps each class to a base priority, and the mapping depends on how the process was started. This table is
what `ps -M` showed for one spinning thread per class, on the M3 Ultra: in a command-line process started from a shell
in iTerm2 (which starts its sessions through a helper process whose parent is launchd, not the app), in the same program
started as a launchd job, and in a regular GUI app (a Dock icon, no window):

<!-- viz: conc-a-qos -->
| QoS class | Command-line process (iTerm2 shell) | Same program as a launchd job | Regular GUI app |
|---|---|---|---|
| user-interactive | 31 | 20 | 46 |
| user-initiated | 31 | 20 | 37 |
| default | 31 | 20 | 31 |
| utility | 20 | 20 | 20 |
| background | 4 | 4 | 4 |

Cores a class may use, from the second probe: 32 CPU-bound threads at one class, 2 seconds, on the 24P+8E chip while
other work ran (a load average above 40 at the end of the run):

| QoS class | 32 threads: cores' worth of CPU time | iterations done (relative to user-initiated) | 8 threads: cores' worth | 2 threads: cores' worth |
|---|---:|---:|---:|---:|
| user-interactive | 23.5 | 97% | 8.0 | 2.0 |
| user-initiated | 24.3 | 100% | 8.0 | 2.0 |
| default | 23.5 | 97% | 8.0 | 2.0 |
| utility | 21.0 | 85% | 8.0 | 2.0 |
| background | 4.7 | 10% | 5.1 | 1.4 |
<!-- /viz -->
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-qos-ps-cli.txt and out-qos-ps-cli-self.txt (priorities 31, 31, 31, 20, 4 for a process started from an iTerm2 shell; the shell's ancestry is zsh, login, iTermServer, launchd), out-qos-ps-launchd.txt (20, 20, 20, 20, 4 for the same binary run through Tools/untracked, a launchd job) and out-qos-ps-app.txt (46, 37, 31, 20, 4 for `qos-app.swift`, an `NSApplication` with `.regular` policy, activated); ~/Scratch/docs-conc-disk.noindex/conc-a/probes/cores.swift, run as `./cores 32`, `./cores 8`, `./cores 2` (outputs in the session transcript: 32 threads: 23.5, 24.3, 23.5, 21.0, 4.7 cores' worth and 158.6, 163.7, 158.9, 139.7, 16.8 G iterations; 8 threads: 8.0 cores' worth except background 5.1 and 17.9 against 57.8 G; 2 threads: 2.0 except background 1.4 and 6.4 against 14.4 G); the load average was above 40 at the end (uptime) because other agents were building, so the 32-thread rows are depressed and only the ratios are meaningful -->

Three things stand out.

**A command-line tool does not get the app's numbers.** The classes above default separate only in the GUI app. A tool
started from this shell, running at user-initiated, still has its threads at priority 31 (the same as default), where
an app's user-initiated threads sit at 37; started by launchd, the same tool is held at 20, utility's priority, for
every class above utility. So the priority a class buys is capped by how the process was started, and the app's 37 is
not a tool's to have. The QoS class itself still changes for the tool, and with it everything else the class steers
(which cores, and how the work is weighed against other processes'). We don't know which policy applies
the cap; the table shows its effect in three launch contexts.

<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-qos-ps-cli.txt vs out-qos-ps-app.txt; LESSONS.md "A child task can't be raised above its parent…" (2026-12-11): "The priority a QoS class buys depends on how the process was started"; which policy applies the cap is not established -->

**Utility and above all use every core; background is confined.** With 8 threads, all classes but background got 8
cores' worth of CPU time at the same iteration rate, so they ran on P cores. Background got 5.1 cores' worth with a
third of the iterations: its threads ran on E cores (slower cores) and were throttled besides. With 2 threads the
picture is the same: 1.4 cores' worth, 44% of the iterations. This is why it matters: a GUI app doing its work with no
frontmost window runs every thread at priority 4 on the efficiency cores, and expanding Xcode's `.xip` then takes
minutes where the command-line tool takes 10 seconds.

<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/cores.swift outputs (see above); Bytes/OPTIMIZATION.md "The Disk package and the Nunarchiver app" bullet on App Nap ("every thread at priority 4, on the efficiency cores only: Xcode's `.xip` took minutes where `nunarchiver` took 10 s"); LESSONS.md "A GUI app working with no frontmost window runs at background QoS" ("Xcode's xip in Nunarchiver was past 83 s against the CLI's 11") -->

**QoS is advice to the scheduler about both priority and cores.** The class sets the base priority (which decides who
runs when cores are scarce), it limits which cores a thread may use (background: E cores only), and it also feeds the
system's power and thermal policy, which can slow a low class further. A thread cannot choose a core; it can only say
how important it is.
<!-- src: general background: Apple, "Energy Efficiency Guide for Mac Apps: Prioritize Work at the Task Level" (QoS classes and their use of efficiency cores); the throttling is observed in the table above (background 1.4 cores' worth of 2 threads), the thermal policy is not measured -->

#### 1.5 What a context switch costs

A **context switch** is the kernel taking a core away from one thread and giving it to another: save the first thread's
registers, pick the second, restore its registers, and (when the second belongs to another process) change the address
space. The saving and restoring is hundreds of cycles at most. The larger costs come after: the second thread finds the
caches, the branch predictor, and the TLB (the cache of address translations) holding the first one's data, so its first
instructions run cold; and waking a thread that sleeps on an idle core also has to wake the core.
<!-- src: general background: Hennessy and Patterson, "Computer Architecture: A Quantitative Approach" (caches and virtual memory); XNU context switch (osfmk/arm64/cswitch.s); FOUNDATIONS.md section 1.4 for the memory hierarchy -->

The probe measures the whole cost of handing work to a sleeping thread. Two threads pass a token back and forth, each
blocking until the other signals it, so a round trip is two wake-ups: a `DispatchSemaphore` round trip took 3.3 to 3.6
µs (about 1.7 µs per hand-off), and a pair of pipes 4.0 to 5.0 µs. A call of a function the compiler cannot inline took
0.83 ns in the same program, so a hand-off to another thread costs about two thousand function calls. Measured on
real code, a Dispatch queue hop around 64 KiB level-1 DEFLATE calls cost 7% more than running them in place. Thread
switches are not expensive in absolute terms; they are expensive against the work between them when that work is small.
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/pingpong.swift, out-pingpong.txt (this run: 5.01 µs pipe round trip, 3.57 µs semaphore, 0.83 ns call; the earlier run: 3.96, 3.25, 0.84; load average 4 to 40 while measured; "about two thousand" is 1.7 µs ÷ 0.83 ns); Bytes/OPTIMIZATION.md Part III §4.2 (+7% for a Dispatch queue hop around 64 KiB level-1 DEFLATE calls: LESSONS.md "Offload synchronous work with a `@concurrent` function") -->

That sets the design rule we keep meeting: move work between threads rarely, in units far larger than a hand-off, and
keep the number of runnable threads near the number of cores that can run them.

#### 1.6 A pool as wide as the machine is not as fast per job

Sizing a pool "one thread per core" has one more consequence that a probe shows. The probe runs equal CPU-bound jobs
(300 million dependent multiply-adds each) on the cooperative pool and times each job: with 8 jobs every job took 0.25
s; with 24 (the P-core count) 0.25 to 0.31 s; with 32 (every core, including the 8 efficiency cores) 0.29 to 0.39 s, the
median 0.35 s. The slowest of 32 equal jobs took about 50% longer than the same job on a mostly idle chip. Part of that
is the efficiency cores (slower per instruction), part is the clock and shared resources (every active core shares the
chip's power and memory system, and a core's frequency drops as more are busy), and the machine was shared with other
work at a load average of about 16 during the run, so the exact ratio is not a measurement of the chip alone. What
carries over: a batch of equal jobs ends when the slowest ends, so splitting work into 32 equal parts on a 24+8 chip
leaves the fast cores idle at the end, and work handed out in small pieces from a shared counter (what BytesAsync's
`forEachClaimed` does, Part II) lets the fast cores take more of the pieces.
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/stragglers.swift, out-stragglers.txt (3 rounds each: 8 jobs (0.24-0.25, median 0.25, slowest 0.25); 24 jobs (0.25-0.27 fastest, 0.28-0.29 median, 0.31 slowest); 32 jobs (0.29-0.32 fastest, 0.35 median, 0.38-0.39 slowest); load average 16 at the start of the run); the causes (efficiency cores, shared power and memory) are not separated by this probe; the claim about `forEachClaimed` is the design Part II describes: Bytes/Sources/BytesAsync/WorkerLoops.swift ("claimed") -->

The same reasoning is why Dispatch's `concurrentPerform` and a task group's workers are written to claim small units
until the work runs out, instead of splitting once into a fixed number of equal shares.

### 2. Dispatch and the kernel's thread pool

#### 2.1 Queues are lists, not threads

**Grand Central Dispatch** (GCD, `import Dispatch`, libdispatch) is the system's thread pool as an API. Its central
object is the **queue**: an ordered list of **blocks** (closures) waiting to run, plus rules for running them. A
**serial queue** runs one block at a time, in the order submitted (`DispatchQueue(label:)`). A **concurrent queue** may
run several at once. The system provides a **main queue** (serial, run by the main thread) and a family of **global
queues**, one per QoS class, which are concurrent: `DispatchQueue.global(qos: .userInitiated)`. A queue is not a thread.
Submitting a block (`async`) puts it on the list and, if nothing is already draining the list, asks the system for a
thread to drain it.
<!-- src: general background: libdispatch (swift-corelibs-libdispatch / Apple's open source libdispatch); Apple, "Dispatch" documentation -->

A running block tells you which queue it is on. The probe printed the queue label of the thread that ran each block:
the global queues are `com.apple.root.user-interactive-qos`, `com.apple.root.user-initiated-qos`,
`com.apple.root.default-qos`, `com.apple.root.utility-qos`, and `com.apple.root.background-qos`. These names appear in
`sample` and Instruments output and tell you what class a thread is working for (section 7.5).
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-pool.txt lines 8-12 ("queue=com.apple.root.…-qos"); LESSONS.md "A child task can't be raised…" ("`sample`'s per-thread queue names (`com.apple.root.user-initiated-qos.cooperative`)") -->

A serial queue is also how Dispatch protects state without a lock: everything that touches the state is submitted to the
same serial queue, so it runs one at a time. Swift actors are the same idea in the language (section 4.3).

#### 2.2 The workqueue: how many threads exist

Behind the queues is the **kernel workqueue** (the `pthread_workqueue` interface, implemented in XNU). libdispatch does
not create threads itself: it tells the kernel that work is waiting at a QoS, and the kernel's workqueue code decides
how many threads should run, wakes parked **workqueue threads** or asks for new ones, and starts each at the right
class. A thread with nothing to do parks in the kernel (`__workq_kernreturn`) instead of exiting, and keeps the QoS of
its last work until it gets a new one, which matters when reading `ps -M` (section 7.5). The number of threads the
kernel lets run at once for ordinary (not overcommit) work is about the number of cores; the rule that makes this
interesting is that a thread blocked in a system call is not running, so the kernel lets another start.
<!-- src: general background: Apple's open-source libpthread (`pthread_workqueue`, `__workq_kernreturn`) and XNU `bsd/pthread/pthread_workqueue.c`; LESSONS.md "A child task can't be raised…" ("parked workqueue threads (in `__workq_kernreturn`) keep the priority of their last work") -->

The probe makes this concrete with blocking work (`usleep`, a stand-in for a file or network wait):

| Submission | Blocks | Each blocks | Distinct threads used | Process threads while blocked |
|---|---:|---|---:|---:|
| `DispatchQueue.global(qos: .userInitiated).async` | 200 | 300 ms | 160 | 34 to 163 |
| 100 separate serial queues, `async` once each | 100 | 300 ms | 100 | 159 |
| `DispatchQueue.concurrentPerform(iterations:)` | 200 | 5 ms of CPU | 32 | |

The global queue did not run 200 blocks at once, and did not run 32: it ran about 160, because threads asleep in
`usleep` do not count against the core budget, so the kernel kept starting more until an internal ceiling. Each of those
threads has a stack, a kernel structure, and a place in the scheduler.
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/pool.swift items 4, 5, 6 and out-pool.txt lines 6-8 (160 distinct threads, 34 → 163 process threads; concurrentPerform 32; 100 serial queues 100 threads, 157-159 process threads in two runs); the 160 ceiling is this run's measurement, not a documented constant -->

#### 2.3 Overcommit and thread explosion

An **overcommit** queue is one the system may give more threads than cores: serial queues are always overcommit, because
a serial queue's block must run even if every core is busy (it may be the one that unblocks the others), and each queue
that has work and is not already running one gets its own thread. 100 serial queues each blocked in a slow call used 100
threads in the probe. This is **thread explosion**: blocking calls inside blocks on many queues, each of which the
system answers with another thread, until the process has hundreds of threads, each with a stack, all contending for 32
cores, with no limit but the kernel's. The usual advice (Apple's, and ours) is therefore not to block in

Dispatch blocks except on the few queues made for it, to give each independent serial queue a reason to exist, and to
keep CPU-bound parallel loops on a width the machine can run.
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-pool.txt line 8 (100 serial queues: 100 distinct threads); general background: Apple, WWDC 2015 "Building Responsive and Efficient Apps with GCD" and WWDC 2017 "Modernizing Grand Central Dispatch Usage" (thread explosion, serial queues as overcommit) -->

**`DispatchQueue.concurrentPerform(iterations:)`** is Dispatch's parallel `for`: it runs the iterations on up to as many
threads as there are cores, with the calling thread taking part, and returns when all are done. It is the right tool for
CPU-bound loops, because it does not oversubscribe: 200 iterations of 5 ms ran on 32 threads. It also blocks the calling
thread until it finishes, so a task calling it holds its pool thread for the duration (Part II's parallel codecs choose
between it and a task group for this reason).
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-pool.txt line 9 (concurrentPerform, 32 threads); Bytes/OPTIMIZATION.md Part III §4.2 ("a task group was up to 10% faster than `concurrentPerform` in the harness") -->

#### 2.4 QoS propagation

A block submitted to a queue runs at a QoS Dispatch computes from three things: the submitting thread's QoS, the queue's
own QoS (a global queue's is its name; a queue made with `DispatchQueue(label:qos:)` has the one given; a plain
`DispatchQueue(label:)` has none), and the `DispatchWorkItemFlags` on the submission. The probe tried every combination
from submitters at user-interactive, utility, and background, and saw these rules:

| Submitter's QoS | Target | The block ran at |
|---|---|---|
| user-interactive | a queue with no QoS of its own | user-initiated (the interactive class is not propagated) |
| utility | a queue with no QoS | utility |
| background | a queue with no QoS | background |
| any of the three | a serial queue created at `.utility` | utility (the queue's QoS wins, including over a higher submitter) |
| any of the three | `DispatchQueue.global(qos: .utility)` | utility |
| any of the three | `global(qos: .userInitiated).async(qos: .background, flags: .enforceQoS)` | user-initiated (a lower block QoS does not lower the queue) |

So a queue with no QoS of its own passes its submitter's class along, so QoS **propagates** through a chain of
`async` calls; a queue with a QoS of its own has that QoS whoever submitted to it; and the interactive class never
propagates beyond the main thread's own work.
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/hops.swift section C, out-hops.txt lines 11-22 (all twelve rows; the user-interactive submitter's `plainQueue` block ran at IN, the utility queue's blocks at UT for all three submitters, global utility at UT, the enforceQoS row at IN) -->

#### 2.5 Overrides: when a higher-QoS block waits

Propagation is decided when a block is submitted. A different mechanism handles a priority inversion that appears
later: a serial queue is running a block at a low class, and a block of a higher class is queued behind it. The
high-class block cannot run until the low-class one finishes, and the low-class one is at a priority that may not get a
core. Dispatch's answer is an **override**: when a higher-QoS block waits on (or is queued behind) a queue's running
block, the queue is raised to that higher QoS until the waiter has run, and the running block's thread gets the higher
priority for as long as the override lasts. A synchronous submission (`sync`) makes the same override on the caller's
behalf; an asynchronous one makes it only when the submitter asks, with `async(qos: …, flags: .enforceQoS)`, because the
submitter might not care when its block runs.
<!-- src: general background: libdispatch `dispatch_async` / `DISPATCH_BLOCK_ENFORCE_QOS_CLASS` and the QoS override of a queue by a waiter (WWDC 2015 "Building Responsive and Efficient Apps with GCD"); the async case measured in ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-review.txt lines "6" and "6b" -->

The probe measures it. A serial queue created at `.utility` runs a 30 ms block, and while it runs a user-initiated task
enqueues a no-op block behind it with `async(qos: .userInitiated, flags: .enforceQoS)`. The running block's thread was
at priority 20 (utility) without the no-op and at 31 with it; the thread's reported QoS class stayed utility, because
the class is what was requested, and the override changes the priority only. This is what Disk's `Removal.wait()` does
before it suspends: a task waiting for a tree's background removal lifts the removal queue to its own priority.

<!-- viz: conc-a-dispatch-override -->
```
t0  serial queue "removal" (.utility)   : block A starts            thread priority 20
t1  a user-initiated task wants A done  : it enqueues B = {} with qos .userInitiated, flags .enforceQoS
t2  libdispatch sees a higher-QoS block behind A : the queue is overridden      A's thread priority 31 (class still utility)
t3  A finishes                          : the override ends, B runs and returns
t4  the waiter's continuation is resumed
```
Without the block B (only a continuation waiting): A stays at priority 20 the whole time.
<!-- /viz -->
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-review.txt lines "6 .utility serial queue, async from a user-initiated thread: qos=UT sched=20" and "6b … with a user-initiated block queued behind it: qos=UT sched=31" (probe copied from ~/Scratch/unwrap-concurrency-review.noindex/probe.swift); Disk/Sources/Disk/Staging.swift `Removal.wait()` comments; LESSONS.md "A child task can't be raised…" ("A waiter can't lift a Dispatch queue through a continuation … 20 → 31") -->

The lesson is in what does not override. A task that awaits a continuation which a Dispatch block will resume is a
waiter Dispatch cannot see (no `sync`, no queued block), so a user-initiated task waiting on a utility queue gives the
queue nothing. The fix is the explicit `.enforceQoS` no-op above.

<!-- src: LESSONS.md "A child task can't be raised…": "A waiter can't lift a Dispatch queue through a continuation: work on a serial `.utility` queue that a user-initiated task awaits runs at thread priority 20" -->

#### 2.6 Dispatch as a way to leave the cooperative pool

Dispatch's global queues and the Swift cooperative pool (section 4.1) are different sets of threads with different
rules, and that is a tool: a job on a global queue starts at once even when every cooperative thread is busy, because
the kernel makes another thread for it. Disk's file system writes run on Dispatch's threads for this reason (on
NativeAEA, our `.aea` and `.xip` extractor, that took an extraction from 7.97 to 7.57 s). The probe in section 7.1
shows the contrast directly.

<!-- src: LESSONS.md "Against xaea, second pass: lanes off the pool…" ("Jobs on threads outside the pool … start at once: compressed extraction 7.97 → 7.57 s"); ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-blocked.txt -->

### 3. Tasks, jobs, and suspension

With threads, a function that has to wait (for a file, a lock, another thread's result) blocks its thread, and the
thread holds a stack and does nothing. A program with a thousand things in flight then needs a thousand threads. Swift's
`async` functions are the other way out. An `async` function may stop part way, at a point marked `await`, hand its
thread to other work, and continue later, possibly on a different thread:

```swift
func copy(from source: Source, to destination: Destination) async throws {
    let bytes = try await source.read()     // may wait here; the thread does other work meanwhile
    try await destination.write(bytes)      // and may continue on another thread
}
```

This section says what keeps such a function alive while it is not running, and what that costs.

#### 3.1 What a Swift task is

A **task** is the runtime's record of one asynchronous computation: a heap object holding the task's priority, its
status (running, suspended, cancelled, escalated), its place in a tree of parent and children, its task-local values,
and the frames of the `async` functions it is currently inside. A task is not a thread and does not own one. It is
something a thread runs for a while and then puts down. [OPTIMIZATION.md, section 1.1 of Part
III](OPTIMIZATION.md#11-tasks-executors-and-the-cooperative-pool) says the same in one line; this section opens it up.
<!-- src: Bytes/OPTIMIZATION.md Part III §1.1 ("A task is not a thread. It is a heap object that the runtime schedules onto threads in pieces"); general background: swift/docs/ABI (Task layout, the async calling convention) and SE-0304 -->

Three ideas carry the rest.

1. **Async frames live in the task, not on the thread's stack.** A synchronous function's locals live on the stack of
   the thread running it and vanish when it returns. An `async` function's locals that must survive a suspension live in
   an **async frame**, memory the runtime takes from the task's own **task allocator**, a bump allocator that works like
   a stack (frames are pushed in call order and popped in reverse) but is private to the task. A call from one async
   function to another pushes a new frame in the same allocator, with no `malloc` per call: the allocator takes memory
   in slabs ([Part II, section 3.8](#38-one-slab-for-a-tasks-async-frames)). This is why a task can leave a thread
   entirely, with its call stack intact, and be resumed on a different thread.
2. **An `await` that suspends cuts the function into pieces.** The compiler splits each `async` function at every
   suspension point into **partial functions**: the code before the `await`, and the code after it (the **resume
   function**). Running a task means running one partial function after another.
3. **A job is a unit of scheduling.** The piece of a task between two suspension points, ready to run, is a **job**: a
   small header (the task's priority and a link for the executor's list) plus the function to call. An executor's
   `enqueue` takes jobs; running a job means calling its function on whatever thread the executor owns. A task that
   never suspends is one job; a task with ten suspensions is eleven.
<!-- src: general background: swift/docs/ABI/CallingConvention (async context, partial functions) and swift/include/swift/ABI/Task.h (`Job`, `AsyncTask`, the task allocator "stack"); Bytes/OPTIMIZATION.md Part III §1.1 ("Each piece of a task between two suspension points is a **job**") -->

The task's cost is therefore an allocation at creation (the task object, with a first slab of frames), whatever its
closure captured, and a slab each time its calls first go deeper than the memory it holds. That is why we count
allocations in async code: an extra one per wait or per hop is the unit of waste (section 7.4).

<!-- src: general background (`swift_task_create` allocates the task and its initial frame); no allocation count is given because none was measured here; LESSONS.md "A CheckedContinuation allocates per wait" -->

#### 3.2 What happens at an `await`

An `await` marks a place where the task may give up its thread. It does not always do so. What follows depends on what
the awaited function does.

- **The callee does not suspend** (an `async` function that finds its answer ready and returns): the call is a normal
  call, in the same thread and frame chain, with a return. The cost is a few instructions and, if the callee's isolation
  differs from the caller's, a `swift_task_switch` check (section 4.4). No other thread is involved.
- **The callee suspends** (it waits for a socket, a lock, a continuation, a timer): it stores the task's state in the
  frame, marks the task suspended, and returns to the thread's executor loop without having finished. The call stack of
  the thread is *entirely unwound*: every async frame of the task is in the task allocator, nothing is on the thread's
  stack. The thread now runs whatever job is next, possibly another task's.
- **Later, something resumes the task**: whoever resumes it (another task, a Dispatch block, an I/O callback) does not
  run the task's code itself. It *enqueues the task's resume job on the task's executor*, and some thread of that
  executor eventually runs it.
<!-- src: Bytes/OPTIMIZATION.md Part III §1.1 ("The runtime then stores the task's state in its heap-allocated frame, the thread picks up another job, and when the awaited thing happens, some thread resumes the task. An `await` of something that is already ready does not suspend, and costs only a call."); SocketStream/RESULTS.md "Suspensions follow socket waits, not packets"; probe ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-hops.txt lines 7-8 (a continuation resumed by a Dispatch queue's thread: the task continued on the main thread and not on the resumer) -->

The last point is easy to miss and the probe shows it. A task on the main actor awaited a continuation that a block on a
private Dispatch queue resumed. The block ran on its own thread and called `resume`; the task then continued on the main
thread, not on the resumer's. `resume` is "make this task runnable", not "continue it here".

<!-- viz: conc-a-suspend -->
A task `T` runs `let data = await socket.read()` on a pool thread. Where its state lives at each step:

| Step | Thread A (a pool thread) | Task `T` (heap) | Who runs next |
|---|---|---|---|
| 1 | runs `T`'s job: the code before the `await` | running; frames F1 (caller), F2 (`read`) in `T`'s allocator | |
| 2 | `read` finds no data and suspends: returns through its frames to the executor loop | suspended; F1, F2 intact; a continuation holds `T` | thread A takes the next job in the queue |
| 3 | runs a different task's job | suspended | |
| 4 | | the kernel reports the socket readable; a callback calls `continuation.resume(returning: data)` on some thread B | B enqueues `T`'s resume job on `T`'s executor |
| 5 | (or another pool thread) picks the job | runs again, from the line after the `await`, on whichever thread took it | thread C, possibly not A |
<!-- /viz -->
<!-- src: schematic of the mechanism described in Bytes/OPTIMIZATION.md Part III §1.1 and swift/docs/ABI; step 4-5 behaviour confirmed by ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-hops.txt (continuation resumed by thread 92960861 on a Dispatch queue; the task continued on the main thread) -->

Because the continuation after the `await` may run on a different thread, nothing thread-bound (a thread-local, a lock
taken before and released after, a pointer into a stack frame) may be held across an `await`. Swift's rules about
isolation and `Sendable` exist to make that checkable.

#### 3.3 Continuations: the bridge from callbacks, and what each kind costs

A **continuation** is the object a task suspends on when what it waits for is not another `async` function: it captures
the task's resume job and gives a `resume` function that other code calls, exactly once, to make the task runnable.
There are three kinds, with different guarantees and costs:

| Continuation | Allocates per wait | Never resumed | Resumed twice |
|---|---|---|---|
| `withCheckedContinuation` | yes (a canary object) | logs, and the task never resumes | traps at run time |
| `withUnsafeContinuation` | no | the task hangs forever, silently | undefined behaviour |
| `Continuation`, noncopyable (SE-0528, Swift 6.4) | no | traps with a message when dropped | does not compile |

The checked kind checks in release builds too; the noncopyable kind's second `resume` is caught by the compiler.
<!-- src: Bytes/OPTIMIZATION.md Part III §1.6 (the three kinds, "a `CheckedContinuation` … an allocation per wait", "`Continuation` … allocates nothing and is the same type in debug and release builds"); LESSONS.md "Noncopyable continuations and buffer leases (2026-11-25)" and "A CheckedContinuation allocates per wait"; the "logs, leaks" for a lost checked resume is from the standard library's documented behaviour, not measured here -->

The cost matters because a wait happens once per file or once per buffer in code that handles a hundred thousand of
them: BytesAsync builds every wait on the noncopyable `Continuation` through one helper, `wait(in:_:)`, which decides
under a lock whether the task has to wait at all, stores the continuation where exactly one `resume` will find it, and
traps with a message if a path does neither. `AsyncLimiter.release`'s locked closure went from 54 to 25 instructions on
the change, and no `swift_allocObject` appears in the wait paths.
<!-- src: Bytes/Sources/BytesAsync/Waiting.swift header and `wait(in:_:)`; Bytes/OPTIMIZATION.md Part III §1.6 ("`AsyncLimiter.release`'s locked closure went from 54 to 25 instructions … no `swift_allocObject` appears in the wait paths") -->

A short excerpt of the pattern shows how little is in it: the check, the store, and the resume outside the lock.

```swift
// BytesAsync: the pattern every wait follows (trimmed)

await wait(in: state) { state, continuation in
    if state.available > 0 { state.available -= 1; return () }   // free after all: no suspension
    state.waiters.append(continuation.take()!)                    // stored under the same lock that checked
    return nil
}
```
<!-- src: Bytes/Sources/BytesAsync/Waiting.swift doc comment of `wait(in:_:)` (the ```swift block) -->

Part II covers the waiting primitives built on it.

#### 3.4 Where task creation costs show up

Creating a task is a runtime call that allocates the task, copies its closure's captures, and enqueues the first job.
The costs that show are about structure, not about any single number. Making a thread per extraction costs a one-file
extraction 40% (141 to 145 µs against 100 to 104 µs), so small extractions run their first jobs on the caller; and every
hop (section 4.4) is a pair of enqueues and a thread wake. A design that creates a task per small item, or hands each
item to another executor, pays these per item.
<!-- src: LESSONS.md "Against xaea, second pass" ("A thread per extraction costs a small extraction 40% (141–145 against 100–104 µs for one file): drain on dispatch's threads and run the first few jobs on the caller (101–107 µs)"); Bytes/OPTIMIZATION.md Part III §1.2 (a hop enqueues a job and the thread goes back to the pool) -->

### 4. Executors and isolation

#### 4.1 The global concurrent executor: the cooperative pool

An **executor** is whatever runs jobs: a **serial executor** runs one job at a time, in order; a concurrent one runs
several. When a task has no other executor, its jobs go to the **global concurrent executor**, which is the
**cooperative pool**: threads that the Swift runtime asks libdispatch for, through cooperative root queues, one thread
per core. Each of them is a Dispatch workqueue thread (section 2.2), but the pool differs from a global queue in the one
way that matters: **the pool never grows past the number of cores to cover blocked threads.**
<!-- src: Bytes/OPTIMIZATION.md Part III §1.1 ("The default concurrent executor is the cooperative pool: a fixed set of threads, one per core"); general background: swift/stdlib/public/Concurrency (the cooperative global executor over libdispatch: `com.apple.root.*.cooperative` queues) -->

The probes show both halves.

- **One thread per core.** 200 CPU-bound child tasks of 20 ms ran on exactly 32 distinct threads on the 32-core M3
  Ultra. Each thread's libdispatch queue is named `com.apple.root.default-qos.cooperative` (with the class of the task's
  priority in place of `default`).
- **One shared pool across priorities.** 200 tasks at `.utility` and 200 at `.userInitiated`, started together, used 32
  distinct threads in all, not 32 each. The threads change QoS as they take jobs of different priorities.
- **Not grown for blocked threads.** 64 child tasks that each `usleep` 300 ms used 32 threads, not 64: the second 32
  waited for the first 32 to finish (section 7.1 shows the consequence).
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-pool.txt lines 2-5 (200 tasks → 32 distinct threads; `queue=com.apple.root.default-qos.cooperative`; 64 blocking tasks → 32 distinct threads), ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-widths.txt ("utility tasks: 32 threads; user-initiated tasks: 32 threads; together 32"), ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-pool.txt line 3 -->

A pool of cooperative threads is also **FIFO within a priority**: a task that has started and then suspends resumes only
after the jobs queued before its resume. That is why a pool filled by synchronous work (a full debug test run's hundreds
of test bodies, or 32 decoders each holding a thread for 100 ms) delays every task that has to resume: the work it waits
for is done, but a pool thread must be free to run its continuation.
<!-- src: LESSONS.md "Async tests behind a full run's backlog (2026-12-11)" ("the pool is FIFO per priority: an async test that has started and then suspends resumes only after that backlog"); NativeAEA/ARCHITECTURE.md §9 ("decoding a 16 MiB xz block takes about 100 ms with no suspension: 32 decoders can hold every thread while the walker or a writer, just resumed, waits for one") -->

<!-- viz: conc-a-pool -->
A schematic pool of 4 threads (the real one has 32 on the M3 Ultra) and a queue of jobs. CPU-bound jobs return the
thread
when they finish; a blocking job (`usleep`, a synchronous file call) holds it. <!-- web -->The text version:<!-- /web --><!-- book: Step by step: -->

| Moment | Thread 1 | Thread 2 | Thread 3 | Thread 4 | Queue |
|---|---|---|---|---|---|
| 0, four CPU-bound jobs start | job a | job b | job c | job d | e, f, g, T's resume |
| 1, job b finishes | job a | job e | job c | job d | f, g, T's resume |
| 2, jobs a, c, d finish | job f | job e | job g | T's resume runs | |
| (blocking) 0, four blocking jobs start | blocked | blocked | blocked | blocked | e, f, g, T's resume |
| (blocking) 1, the sleeps are not over | blocked | blocked | blocked | blocked | T waits; nothing runs until a thread frees |
| (blocking) 2, the sleeps end | job e | job f | job g | T's resume runs | |
<!-- /viz -->
<!-- src: schematic; measured counterpart: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-blocked.txt (32 blockers on 32 cores delayed a 33rd task 0.310 s; 31 blockers delayed it 0.0002 s) -->

#### 4.2 The main actor and the main thread

The **main actor** (`@MainActor`) is a **global actor** whose executor is the main thread, through the main dispatch
queue (`com.apple.main-thread`). Code isolated to it runs there and nowhere else, one job at a time, interleaved with
the run loop's events. It is the only executor in the system tied to one particular thread. The probe's first line shows
the main actor's thread: user-interactive QoS, queue `com.apple.main-thread`, `pthread_main_np` true.
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-hops.txt line 1 ("A MainActor start: thread … main=true qos=UI queue=com.apple.main-thread") -->

A subtlety follows from section 1.4: the main *thread* is at user-interactive QoS, but a task running on it still has
the task priority it was created with. The `async main` of a command-line program is a task at priority 21 (`.medium`)
even while it runs on the main thread, which is why a tool that wants its work at user-initiated must say so (section
6).
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-hops.txt line 9 ("B main actor: currentPriority=21 qos=UI"); LESSONS.md "An async main task runs at priority 21, not user-initiated" -->

#### 4.3 Actors and serial executors

An **actor** is a type whose mutable state may only be touched by code running in its isolation, one job at a time. The
compiler enforces the isolation. The runtime implements it with a **default actor**: a small object containing a queue
of jobs and a flag saying whether the actor is **scheduled**. A call to an actor's method from outside is a job enqueued
on the actor. If the actor was idle, the enqueue makes it scheduled and puts it, as one job, on the global executor;
some pool thread then drains it, running the actor's jobs one after another until none is left, and marks it idle. So an
actor is not bound to a thread: it uses whatever pool thread drains it, which may differ from one drain to the next. The
probe confirms it: a call to an ordinary actor from the main actor ran on a pool thread
(`com.apple.root.default-qos.cooperative`), and the code after it returned to the main thread.
<!-- src: general background: swift/stdlib/public/Concurrency/Actor.cpp (`DefaultActorImpl`, `swift_task_enqueue`, "drain"); ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-hops.txt line 5 ("A await actor.bump(): thread … main=false qos=DEF queue=com.apple.root.default-qos.cooperative") -->

When an actor job reaches an `await` that suspends, the actor is released and other jobs may run on it before the first
resumes; this is **reentrancy**, and it is why an `await` inside an actor method is a place where the actor's state may
have changed. (When the switch is between the generic executor and an idle default actor, the runtime can take the actor
on the current thread and keep running, without a hop.)
<!-- src: Bytes/OPTIMIZATION.md Part III §1.2 ("When the switch is between the generic executor and an idle default actor, the runtime can instead take the actor on the current thread and keep going"); general: SE-0306 on reentrancy -->

A type can supply its own **serial executor** (`SerialExecutor`, with `enqueue(_ job: consuming ExecutorJob)`), and an
actor can use it through `unownedExecutor`, to run on a queue, a run loop, or a thread of its own. A serial executor
built over a Dispatch serial queue has the queue's QoS rules from section 2.4.

#### 4.4 `swift_task_switch`: the check, the hop, and the three spellings

Every `async` function begins with a call to `swift_task_switch` to make sure it runs on the executor its isolation
requires, and calls it again after calls that might have left that executor. It has two outcomes, which
[OPTIMIZATION.md, section 1.2](OPTIMIZATION.md#12-executor-checks-and-real-hops-swift_task_switch) names:

- the **check**: the task is already on the right executor, and the call returns after a comparison;
- the **hop**: it is not; the runtime enqueues a job on the right executor, the current thread goes back to its executor
  loop, and the task continues later on a thread that was woken for it, with cold caches.

A call to a `nonisolated async` function under the Swift 5.7 rules (SE-0338) always runs on the generic executor, so a
caller on an actor hops off on the way in and back on the way out. Swift 6.4 adds two explicit spellings (SE-0461):
**`nonisolated(nonsending)`** runs on the caller's executor (no switch on entry, and the function can take
non-`Sendable` and `inout` arguments because nothing crosses an isolation boundary), and **`@concurrent`** always runs
on the global executor (or the task's preferred executor, section 4.5). Bytes enables the upcoming feature
`NonisolatedNonsendingByDefault`, which makes a plain `nonisolated async` function mean `nonisolated(nonsending)`.
<!-- src: Bytes/OPTIMIZATION.md Part III §1.3 (SE-0338 behaviour, SE-0461 spellings, "Bytes enables the upcoming feature `NonisolatedNonsendingByDefault`"; Bytes/Package.swift line 17) -->

The probe ran all of them from one caller on the main actor and printed the thread each ran on:

<!-- viz: conc-a-hops -->
| Step | The call | Where its body ran | Queue | Moves |
|---|---|---|---|---|
| 1 | the caller, on the main actor | main thread | `com.apple.main-thread` | |
| 2 | `await plain()` (nonisolated, SE-0338 rules) | a pool thread | `com.apple.root.default-qos.cooperative` | hop off |
| 3 | `await offMain()` (`@concurrent`) | a pool thread | `…cooperative` | hop off |
| 4 | `await staysPut()` (`nonisolated(nonsending)`) | main thread | `com.apple.main-thread` | none |
| 5 | `await actor.bump()` (an ordinary actor) | a pool thread | `…cooperative` | hop off |
| 6 | back in the caller | main thread | `com.apple.main-thread` | hop on |
| 7 | `await withCheckedContinuation`: its closure submits a block to a private queue, which calls `resume` | the block, on that queue's thread | `probe.resumer` | the caller suspends |
| 8 | the caller, resumed | main thread | `com.apple.main-thread` | hop on |

<!-- /viz -->
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/hops.swift (`mainActorSteps`), out-hops.txt lines 1-8 (thread ids: main 92960761; the pool's 92960861; `plain`, `offMain`, and `actor.bump` on 92960861 with queue `com.apple.root.default-qos.cooperative`, `staysPut` on 92960761 `com.apple.main-thread`); the file does not enable `NonisolatedNonsendingByDefault`, so `plain()` has the SE-0338 behaviour -->

The check is cheap and the hop is not, and most `swift_task_switch` calls in well-structured code are checks. In
SocketStream (our MQTT transport over sockets), 85 `swift_task_switch` calls with plain `nonisolated async` functions
became 55 with `nonisolated(nonsending)` for 20,000 packets, with no hop in either. NativeAEA's extraction of a
1,001-file archive went from 21,374 `swift_task_switch` calls to 1,481 when its internal async functions were marked
`nonisolated(nonsending)` and its public ones `@concurrent`, about one check per real suspension instead of about four
per entry.
<!-- src: SocketStream/RESULTS.md "Concurrency: no hops, and no executor checks on the I/O path" (table 85 → 55 at 20,000 packets, 201 → 113 at 80,000); NativeAEA/ARCHITECTURE.md §9 and LESSONS.md "Threads to structured concurrency (2026-11-19)" ("21,374 → 1,481 for 1,001 files") -->

#### 4.5 Task executors and executor preference

A **task executor** (SE-0417) is an executor a task, and the child tasks it creates, can *prefer*: the task's
nonisolated async code and its `@concurrent` calls run there instead of on the cooperative pool.
`withTaskExecutorPreference(_:operation:)` scopes a preference to a block, and `group.addTask(executorPreference:)` or
`Task(executorPreference:)` sets one on a new task. It never overrides actor isolation: a main-actor function still runs
on the main thread.
<!-- src: Bytes/OPTIMIZATION.md Part III §1.7 (SE-0417; `group.addTask(executorPreference:)`); MacOSX.sdk _Concurrency.swiftinterface (`withTaskExecutorPreference`, `Task.immediate(…executorPreference:)`, `Task.detached(…executorPreference:)`) -->

Our test trait `.ownThreads` (section 8 of Part II) runs a test on threads of its own, and it shows three limits of the
preference:

- **Unstructured `Task { }` does not inherit it.** It needs `Task(executorPreference:)` spelled out.
- **`Task.sleep` wakes through the global pool whatever the preference.** Under a pool-filling test run, a 5 ms sleep on
  the test's own threads took 73.5 s; a continuation resumed from a private serial queue's `asyncAfter` took 6 ms.
- **A child task made with `addTask(priority:)`** or an unstructured `Task(priority:)` changes other things too (section
  6).
<!-- src: LESSONS.md "Async tests behind a full run's backlog (2026-12-11)" (".ownThreads … unstructured `Task {}` doesn't inherit the preference (`Task(executorPreference: OwnThreads.executor)`)"; "`Task.sleep` wakes through the global pool whatever the executor preference … under the hog, 5 ms took 73.5 s … a continuation resumed from a private serial queue's `asyncAfter` took 6 ms") and "A child task can't be raised…" ("An unstructured `Task(priority:)` does run at its priority, but drops the caller's task executor preference") -->

The reasons to want a task executor are the ones Part III of OPTIMIZATION.md lists: placement (a socket's loop, its
reader, and its buffers on one core), isolation from the pool (blocking there holds no cooperative thread), and fewer
wake-ups.

#### 4.6 Which executor runs what

The rules of sections 4.1 to 4.5 reduce to a lookup. Given a piece of code that is about to run, ask for its isolation
first and its caller second:

| The code | Runs on | A hop from the caller? |
|---|---|---|
| a `@MainActor` function or closure | the main thread | yes, unless the caller is already on the main actor |
| a method of an actor with the default executor | a pool thread, serialized with the actor's other jobs | yes, unless the caller is on the same actor |
| a method of an actor with a custom serial executor | that executor's thread or queue | yes |
| a `nonisolated(nonsending)` async function (or a plain `nonisolated async` with `NonisolatedNonsendingByDefault`) | the caller's executor | no |
| a `@concurrent` function (or a plain `nonisolated async` function without the feature) | the global executor, or the task's preferred task executor | yes, unless the caller is already on it |
| a synchronous function | the caller's thread | no |
| the closure of `Task { }` | the creator's actor if it has one (a pool thread otherwise) | enqueued: the creator goes on first |
| the closure of `Task.detached` or a group's `addTask` (nonisolated) | the global executor, or the task's preferred executor | enqueued |
| a block submitted to Dispatch | the queue's thread (outside the cooperative pool) | a thread handoff |
<!-- src: sections 4.1 to 4.5 and their sources (~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-hops.txt for the main actor, `@concurrent`, `nonisolated(nonsending)`, an ordinary actor, `Task{}`, `Task.detached`); Bytes/OPTIMIZATION.md Part III §1.3 and §1.7; the "unless the caller is already on it" cases are the `swift_task_switch` check of section 4.4; the group's `addTask` row follows the closure's own isolation (SE-0461) and was not isolated in a probe -->

Two rows deserve emphasis. A synchronous function never hops, however heavy it is: if it is called from the main actor
it runs on the main thread, and a long one blocks the interface. And "a hop" in the last column means a job enqueued and
a thread woken (section 1.5's cost), so a design that crosses executors per item pays that per item.

### 5. Structured concurrency

#### 5.1 Child tasks, groups, and `async let`

**Structured concurrency** (SE-0304) means the lifetime of a task nests inside the scope that made it: a child cannot
outlive its parent's scope, so the parent can wait for it, cancel it, and learn its failure. A **task group**
(`withTaskGroup`, `withThrowingTaskGroup`) makes a scope in which `addTask` starts child tasks and the parent collects
their results in completion order. A **discarding task group** (`withDiscardingTaskGroup`, SE-0381) does not keep
results, for children that do their work and return nothing, and so does not accumulate memory for a million children.
**`async let`** makes one child for one expression, awaited later. The children and the parent are all visible to the
runtime as a tree, which is what lets cancellation and priority escalation move through it.
<!-- src: Bytes/OPTIMIZATION.md Part III §1.5 (SE-0304, SE-0381; "The runtime knows the whole tree, so it propagates cancellation, and priority escalation, down it"); general: Swift Evolution SE-0304, SE-0381 -->

Child tasks do not mean parallelism by themselves. A child is a job on an executor: if the parent is on an actor and
the child inherits the actor's isolation, it runs there, serially with the parent. Parallelism comes from children that
run on the cooperative pool (a closure passed to `addTask` that is `nonisolated`, or that the compiler infers not to
inherit isolation), where up to one per core run at once. NativeAEA and NativeZipArchive use a group as a worker pool:
child tasks that each loop claiming indexes from an atomic counter until the work is gone, so the number of children is
the width.
<!-- src: Bytes/OPTIMIZATION.md Part III §4.1 (`forEachConcurrently`: "starts up to `maxConcurrency` child tasks of a `withThrowingDiscardingTaskGroup` … a `RelaxedCounter` hands out indexes"); Bytes/Sources/BytesAsync/WorkerLoops.swift `forEachClaimed`; probe ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-pool.txt line 2 (200 children, 32 threads) -->

#### 5.2 Task-locals and what a child inherits

A **task-local** (`@TaskLocal`) is a value bound for the dynamic extent of a block, readable by the task and by the
child tasks it creates inside it. The three ways to start work differ in what they carry, and the probe printed it:

| Started with | Parent's priority | Parent's actor | Task-locals | Task executor preference | Cancelled with parent |
|---|---|---|---|---|---|
| a child (`group.addTask`, `async let`) | inherits (cannot be raised: section 6) | not by default | yes (`bound`) | yes | yes |
| `Task { }` (unstructured) | inherits | inherits the caller's actor | yes (`bound`) | no | no |
| `Task.detached { }` | none (default) | none | no (`none`) | no | no |
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-immediate.txt (last line: "task-local: group child bound, unstructured Task bound, detached none") and ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-hops.txt lines 9-11 (an unstructured `Task{}` created on the main actor ran on the main thread with the caller's priority 21; `Task.detached` on a pool thread at 21); preference rows: LESSONS.md "Async tests behind a full run's backlog" and "A child task can't be raised…"; "not by default" for children is the closure's own isolation rule (SE-0461/SE-0420) and was not isolated in a probe -->

A task-local does not follow work that leaves the task, which is why a library's faults-injection or audit locals have
to be captured and re-bound by code that hands work to a Dispatch queue or a thread of its own.
<!-- src: LESSONS.md "Against xaea, second pass" ("Task-locals (injected faults, audits) don't follow work to another thread: capture and re-bind them in the job") -->

#### 5.3 Unstructured tasks and `Task.immediate`

An **unstructured task** (`Task { }`) is a new task with no scope: nothing waits for it, and cancelling its creator does
not cancel it. It is the way to start work from a synchronous context. By default its closure inherits the creator's
actor isolation, priority, and task-locals, and it is *enqueued*: the creator proceeds first.

**`Task.immediate`** (Swift 6.2) is the variant that starts running at once, synchronously, on the creating thread,
until its first suspension. The probe made one on the main actor: its first line ran on the main thread before
`Task.immediate` returned, and its code after a suspension continued later; the ordinary `Task { }`'s first line ran
only after the creator had continued.
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-immediate.txt (lines 2-6: "immediate: first line on thread 92965955 [the main actor's]", "creator continues after Task.immediate returned", "immediate: after a suspension…", "creator continues after Task{} returned", "Task{}: first line on thread 92965955"); MacOSX.sdk _Concurrency.swiftinterface line 6860 (`Task.immediate`) -->

`Task.immediate` removes the first enqueue-and-wake, so it suits code that usually finishes, or reaches its first real
wait, before it would have been scheduled. **`Task.detached`** is a task with no parent context: it takes no actor, no
priority from its creator (the default), no task-locals, and runs on the global executor. Its priority and QoS are the
default's.
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-hops.txt lines 10-11; MacOSX.sdk _Concurrency.swiftinterface (`Task.detached(name:priority:operation:)`) -->

#### 5.4 Cancellation and handlers

**Cancellation** is cooperative: cancelling a task sets a flag in it and in its children, and code has to look, with
`Task.isCancelled` or `try Task.checkCancellation()`, or be woken by a **cancellation handler**
(`withTaskCancellationHandler(operation:onCancel:)`). The `onCancel` closure runs synchronously, on the thread that
cancels, concurrently with the operation, so it may use only what is safe to touch from another thread (a lock, an
atomic). We install one handler per operation, around the whole task group, that closes the pools and
queues so that every waiter wakes, rather than one handler per `await`.
<!-- src: Bytes/OPTIMIZATION.md Part III §1.5 ("`withTaskCancellationHandler` runs a closure, synchronously, in whoever cancels. NativeAEA uses one handler per operation, around its whole task group"); NativeAEA/ARCHITECTURE.md §11 "Cancellation has one handler per operation" -->

A worker pool that keeps claiming after cancellation (BytesAsync's `forEachClaimed`) does so on purpose: a writer
waiting on a buffer is woken by the pool closing, not by checking the flag, and the claim loop's remaining iterations
release what the jobs hold.
<!-- src: Bytes/Sources/BytesAsync/WorkerLoops.swift `forEachClaimed` doc ("it keeps claiming after cancellation") via AGENTS.md "Shared primitives, not copies"; LESSONS.md "Threads to structured concurrency" ("workers still drain queued jobs after a failure, to release what the jobs hold") -->

#### 5.5 Choosing between a task group, `concurrentPerform`, and Dispatch

The three ways we run work in parallel differ in what they do to the pool and to the caller, and the choice follows
from those effects.

| | Task group workers | `DispatchQueue.concurrentPerform` | Dispatch global queue or own threads |
|---|---|---|---|
| Threads | cooperative pool (at most one per core, shared with every task) | Dispatch workqueue threads, one per core, plus the caller | any number the kernel allows (section 2.2) |
| The caller | suspends (an `await`); its thread is free | blocks until all iterations finish | continues or blocks as you choose |
| Waits inside the work | suspend the task and free the thread | hold the thread (blocking) | hold the thread; the system adds others |
| Priority | the task's (children can't be raised above it) | the caller's QoS | the queue's QoS |
| Allocation per call (codec harness, 8 and 24 lanes) | 34 and 98 mallocs (a task per worker) | 11 and 27 mallocs | a block per submission |
| Fits | async pipelines, work that waits on buffers or other tasks | pure CPU loops from synchronous code | blocking system calls, work that must not queue behind the pool |
<!-- src: Bytes/OPTIMIZATION.md Part III §4.2 ("a task group was up to 10% faster than `concurrentPerform` in the harness (dickens L1 2.01 against 2.19 ms) and 0–7% faster in the benchmarks, with more spread, but allocates more per call (34 and 98 mallocs at 8 and 24 lanes, against 11 and 27"):: the task group allocates more (34 and 98), `concurrentPerform` fewer (11 and 27)); ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-pool.txt (concurrentPerform used 32 threads; global queue 160); AGENTS.md "Shared primitives" (`forEachClaimed`) -->

The task group was also up to 10% faster than `concurrentPerform` in time in that harness, so allocations are not the
whole cost: the group's workers suspend instead of blocking, which is what lets them share the pool with other tasks.

#### 5.6 What an `AsyncSequence` chain pulls, and what its source is told

Cancellation (5.4) is one way a source learns that its consumer is gone. The other is the consumer simply returning,
and the two behave differently. A standalone experiment (no dependencies beyond the SDK, Xcode 27.3 on the M3 Ultra)
takes the chain from a common anecdote, `source.compactMap(\.property).first(where: { _ in true })`,
over nine kinds of source: custom sequences, `AsyncStream` and `AsyncThrowingStream` (prebuilt, produced by a task, and
`unfolding`), Combine's `.values`, and `FileHandle.bytes.lines` over a pipe.

**The chain pulls exactly as far as the first match.** `first(where:)` returns from inside its loop, so it never calls
`next()` again, and the iterator chain is released before the `await` returns. In all 34 scenarios, whatever the source
did (suspend, buffer, push from another task, never end, produce forever), the source was asked for the three items up
to and including the first non-`nil` one and no more. "It doesn't stop" is not about the pulling.

**What differs is what the source is told.** With five sources that never end on their own, three endings (the first
match, a `break` out of `for try await` on the main actor, and the consumer's task cancelled while it waits), and the
source held only by the chain or also elsewhere, 30 scenarios gave these rows:

| Source | Told at a match, chain only | Told at a match, held elsewhere | Told by cancellation |
|---|---|---|---|
| custom sequence | at return (its iterator's `deinit`) | at return | at return |
| `AsyncStream(unfolding:)` | never | never | at return (`onCancel`) |
| `AsyncStream`, `AsyncThrowingStream` | when the chain value is released | only when the last copy is released | at return |
| Combine `.values` | at return (the subscription cancels) | at return | at return |

`AsyncStream`'s `onTermination(.cancelled)` comes from the `deinit` of an internal context that the stream value and
every one of its iterators hold, so releasing one iterator does nothing: a property, a local, or another consumer that
still holds the stream keeps the producer from ever being told, and its `yield`s keep returning `.enqueued` into a
buffer nobody reads. Cancelling the consumer's task, in contrast, reaches every source at once, because a cancelled
`next()` runs the source's cancellation handler.

**A source can be ended on release, at a price.** `AsyncSequence` has no public way to say "stop", but a `next()` in a
cancelled task is taken as an end by the standard streams. The experiment's `.lazy` wrapper does that: when the last
copy of its iterator is released before the source ended, a `Task.immediate` cancels itself and calls `next()` once,
which runs synchronously on the releasing thread, so the source is told inside the `deinit`. With a plain `Task`
instead, 8 to 11 of 24 scenarios failed, depending on the run. Its costs: one more `next()` whose element is discarded,
an `AsyncStream` that ends for every consumer, and a run inline on the releasing thread (a source blocking 0.5 s an
element made a main-actor `break` take 0.505 s). Offered on every sequence, it would also race a source's shared state
with the consumer (ThreadSanitizer reports it, and updates are lost), so it is offered only where that last call is
safe: sequences with a `Sendable` iterator, and the two stream types.

The lesson is the one our own primitives follow: a producer that must stop when its consumer does needs the consumer's
*cancellation*, or an explicit `close()`, not the consumer's return.

<!-- src: AsyncSequenceLaziness/RESULTS.md ("1. The chain stops at the first match, whatever the source" (34 scenarios, 9 sources); "2. What the source is told when the consumer stops, and `.lazy`": "All 30 plain scenarios", the table, "Returning isn't terminating, for `AsyncStream`", "`Task.immediate` is what makes it synchronous" (8 to 11 of the 24 `.lazy` rows failed with a plain `Task`), "Review (2026-12-17)" (0.505 s against 0.0001 s; the race found and fixed)); the closing sentence is this document's conclusion, not a measurement -->

### 6. Priority, from a task to a thread

A task's priority is a field in a heap object; a thread's priority is a number in the kernel's scheduler. Getting from
one to the other passes through the runtime, libdispatch, and the kernel, and each step can fail to carry the number.
This section follows the path, with the measurements that show where it breaks.

#### 6.1 Three numbers

Three different numbers describe "how important is this work", and keeping them apart is most of understanding priority
bugs.

| Number | Where it lives | Values | Read with |
|---|---|---|---|
| **Task priority** | the task object | `TaskPriority` raw values: high and user-initiated 25, medium and default 21, low and utility 17, background 9 | `Task.currentPriority`, `Task.basePriority` |
| **Thread QoS class** | the thread, as Dispatch and the kernel see it | user-interactive, user-initiated, default, utility, background | `qos_class_self()`, the queue's name in `sample` |
| **Thread scheduling priority** | the thread, in the scheduler | 31, 20, 4, and the app's 46 and 37 (section 1.4), less a usage penalty, plus overrides | `ps -M`, `thread_info` |

`Task.currentPriority` is the priority the task is running at now, which can be raised by escalation (section 6.4);
`Task.basePriority` is the priority it was created with.

When a task's job runs on the cooperative pool, the pool thread takes the QoS class that matches the job's priority. The
probe made one task per priority and printed the thread that ran each:

| `Task(priority:)` | Raw value | Thread's QoS class | Thread's queue |
|---|---:|---|---|
| `.high` | 25 | user-initiated | `com.apple.root.user-initiated-qos.cooperative` |
| `.medium` | 21 | default | `com.apple.root.default-qos.cooperative` |
| `.low` | 17 | utility | `com.apple.root.utility-qos.cooperative` |
| `.background` | 9 | background | `com.apple.root.background-qos.cooperative` |
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-pool.txt lines 13-16 (the `8 Task(priority: …)` rows: raw=25 qos=IN, raw=21 DEF, raw=17 UT, raw=9 BG, with the queue names); MacOSX.sdk _Concurrency.swiftinterface `TaskPriority` (`medium` 0x15); AGENTS.md via Bytes/OPTIMIZATION.md Part III §1.5 ("priority 21 (`.medium`) … `.userInitiated` (25)"); the sched= column of the same lines read 31 for every row because `pth_priority` there is the base and the process is a command-line tool (section 1.4) -->

So the task priority chooses the cooperative root queue, and the root queue's name is the QoS of the thread that runs
it.

#### 6.2 Inheritance

A task's priority is set when it is created, from where it is created:

- A **child task** (`addTask`, `async let`) inherits its parent's *current* priority.
- An **unstructured `Task { }`** inherits the creating task's priority and, if it is made inside an actor's isolation,
  that actor.
- **`Task.detached`** inherits nothing: its priority is the default, medium, regardless of its creator.
- **`Task(priority:)`, `addTask(priority:)`, `Task.detached(priority:)`** set a priority explicitly.
- The `async main` of a command-line program is a task at medium, 21, on the main thread, whatever the thread's QoS.
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-hops.txt lines 9-11 (B: main actor currentPriority 21; unstructured Task{} 21; detached 21, with queue com.apple.root.default-qos.cooperative); Bytes/OPTIMIZATION.md Part III §1.5 ("A task has a priority, which a child task inherits from its parent. An `async` `main` task runs at priority 21 (`.medium`, the default)"); the detached case is the default priority (the probe was started from a medium task, so it cannot tell "default" from "inherits 21": see notes.md) -->

#### 6.3 A child task cannot run above its parent

The explicit form on a child sounds like it should raise the child. It does not, and the mistake is quiet: a helper
built on `group.addTask(priority: .userInitiated)`, called from a command-line tool's `.medium` main task, runs every
decoder and writer it starts at default QoS. The probe, with a `.medium` caller:

<!-- viz: conc-a-priority -->
| Form | `Task.currentPriority` | `Task.basePriority` | Thread QoS |
|---|---:|---:|---|
| `group.addTask(priority: .userInitiated)` under a `.medium` task | **21** | 25 | **default** (`…default-qos.cooperative`) |
| `Task(priority: .userInitiated)` (unstructured) under a `.medium` task | 25 | 25 | user-initiated |
| the caller escalated to `.userInitiated`, then a plain group child | 25 | 21 | user-initiated |
<!-- /viz -->
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-review.txt lines "1 old .userInitiated under .medium: cur=21 base=25 qos=DEF", "1 new … cur=25 base=25 qos=IN", "9 escalate the caller … group child: cur=25 base=21 qos=IN", "10 addTask(priority: .userInitiated) under .medium: cur=21 base=25 qos=DEF" (probe: ~/Scratch/unwrap-concurrency-review.noindex/probe.swift, copied to ~/Scratch/docs-conc-disk.noindex/conc-a/probes/review.swift); Unwrap/RESULTS.md "2026-12-11, final", item 1; LESSONS.md "A child task can't be raised above its parent, and other priority traps (2026-12-11)" -->

`basePriority` reports what was asked for; `currentPriority` and the thread tell what happened. The structured child is
part of its parent's work, so the runtime runs it at its parent's priority; the number it was given is recorded and not
acted on. (The runtime's rule is in its source; the measurement here is the behaviour.) The unstructured task does run
at the priority it names, because it is not part of the parent's work, but it pays for that: it drops the caller's task
executor preference, does not inherit its cancellation (forwarding the cancel is the caller's job), and is not a child
in the task tree.
<!-- src: LESSONS.md "A child task can't be raised…" first bullet ("An unstructured `Task(priority:)` does run at its priority, but drops the caller's task executor preference (`.ownThreads` tests left on the shared pool) and needs cancellation forwarded"); ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-review.txt line "5 operation on the caller's preferred task executor: new=false old=true" -->

#### 6.4 Escalation: by a waiter, and by the task itself

A task can be raised after it starts. Two mechanisms exist, and SE-0462 added the second.

**Escalation by a waiter.** When a higher-priority task `await`s a lower-priority task (its `.value`, or a group's
`next()` on a child), the runtime raises the awaited task to the waiter's priority, because the waiter's progress now
depends on it. A priority inversion that the runtime can see is corrected. The probe awaited a `.utility` task (`.low`, 17)
from a `.high` task: the awaited task reported `currentPriority` 25 and `basePriority` 17, and its thread's *scheduling
priority* read 31 although its *QoS class* still read utility, because the class is what was requested, and escalation
is an override on top of it.
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-review.txt lines "2 new .utility under .high: cur=25 base=17 qos=UT sched=31" and "8 detached .utility awaited by .high: cur=25 qos=UT sched=31" (`sched` is `pth_curpri`; a utility thread's base is 20, section 1.4); LESSONS.md "A child task can't be raised…" third bullet ("A task's thread QoS doesn't follow escalation by a waiter: a `.utility` task awaited by a `.medium` one reports `currentPriority` medium, but `qos_class_self()` stays utility (the class requested, not the override)") -->

**Escalation by the task itself** (SE-0462, macOS 26): `UnsafeCurrentTask.escalatePriority(to:)` raises the running
task, and `withTaskPriorityEscalationHandler(operation:onPriorityEscalated:)` lets code react when someone else raises
it (to pass the news to a non-Swift worker). Escalation is permanent for the task, never lowers one, and allocates
nothing. Its jobs after the next suspension, and the child tasks it creates, run at the new priority with the matching
thread QoS; its cancellation, task-locals, and executor preference stay the caller's. This is what the child-task trap
needed, and BytesAsync's `withPriority` is exactly that:

```swift
// BytesAsync (trimmed)

public nonisolated(nonsending) func withPriority<T, E: Error>(
    _ priority: TaskPriority, operation: nonisolated(nonsending) () async throws(E) -> T
) async throws(E) -> T {
    if Task.currentPriority < priority {
        // Unsafe: the current task's handle, used only inside the closure (never stored). …
        unsafe withUnsafeCurrentTask { task in unsafe task?.escalatePriority(to: priority) }
    }
    return try await operation()
}
```
<!-- src: Bytes/Sources/BytesAsync/Offloading.swift `withPriority` (lines 66-81); MacOSX.sdk _Concurrency.swiftinterface (`escalatePriority(to:)` line 3123, `withTaskPriorityEscalationHandler` line 3132); LESSONS.md "A child task can't be raised…" second bullet ("Its jobs after the next suspension, and the child tasks it starts, run at the new priority with the matching thread QoS; cancellation, task-locals, and the executor preference stay the caller's, and nothing is allocated. It's permanent for the task and never lowers one; `basePriority` keeps the old value, so test `currentPriority`") -->

The tools' own main task is the other half of the fix: a command-line tool that wants user-initiated work starts it in
`Task(priority: .userInitiated)` (or escalates the main task), since the default medium task would otherwise carry its
children's priority down.
<!-- src: LESSONS.md "A child task can't be raised…" second bullet ("A tool's main task can simply start its work in `Task(priority: .userInitiated)`") -->

#### 6.5 What the priority was worth, and the line it does not cross

Raising the priority was worth about 0.3 s of the `unwrap` tool's gap of about 1.6 s on Xcode's RC `.aea` (10.9 to 11.0
s after, against 11.2 to 11.7 s before), on 10.4 GB and 167,552 items. Most of the rest of that gap was the comparison,
not priority: the app's saved "don't add the quarantine" setting took 1.2 to 1.5 s off its run. And the table in section
1.4 shows a limit to the story "the tool ran at 31 and the app at 37": started from a shell, a command-line process
whose threads are at user-initiated QoS still shows priority 31 for them, so the 37 against 31 difference between app
and tool is the process, not the code's choice of class. What the 0.3 s came from (the class's other effects, or noise
in runs 0.5 s wide) is not established.
<!-- src: Unwrap/RESULTS.md "2026-12-11, final" (items 1-3: "11.2–11.7 s against 9.4–10.0 s"; "Worth ~0.3 s on the `.aea` (10.9–11.0 s)"; the quarantine setting "took 1.2–1.5 s off"); LESSONS.md "A child task can't be raised…" ("Raising the priority was worth ~0.3 s of the tool's ~1.6 s gap on the `.aea`"); section 1.4 of this document (~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-qos-ps-cli.txt vs out-qos-ps-app.txt) for the cap; this paragraph's inference ("most of the 37 versus 31 difference is the process") is mine and not measured on the tool itself -->

Two more places where priority fails to follow work are worth knowing.

- **Dispatch does not see awaiting tasks.** A task that waits on a continuation resumed by a block on a `.utility`
  serial queue cannot raise the queue (section 2.5); the fix is a no-op block at the waiter's QoS with `.enforceQoS`
  behind it.
- **A foreground GUI process that has no frontmost window is at background QoS** (App Nap): every thread at priority 4,
  on efficiency cores only. The fix is to start the work at user-initiated and to hold a `ProcessInfo.beginActivity` for
  `[.userInitiated, .idleSystemSleepDisabled]` while it runs. This one is about the process's state, not the task's
  priority: task priority cannot lift a process out of App Nap.
<!-- src: Bytes/OPTIMIZATION.md "The Disk package and the Nunarchiver app" (App Nap bullet) and LESSONS.md "A GUI app working with no frontmost window runs at background QoS" -->

#### 6.6 The whole path, from a task to a core

Putting sections 1 to 6 together, a unit of work passes these layers, and each can fail to carry the number the layer
above set:

```mermaid
flowchart TB
    T["Task: priority (21, 25, …), current and base"] --> J["Job: a piece between suspension points, with the task's priority"]
    J --> E["Executor: pool, main actor, actor, task executor, Dispatch queue"]
    E --> Q["Root queue: com.apple.root.QOS-qos.cooperative (or a Dispatch queue with its own QoS)"]
    Q --> W["Workqueue thread: the kernel starts or wakes one at the queue's QoS"]
    W --> S["Scheduler: base priority from QoS and process (31, 37, 20, 4), minus a usage penalty, plus overrides"]
    S --> C["Core: P or E, by QoS"]
    T -. "child can't exceed parent; escalation by waiters and escalatePriority" .-> J
    Q -. "Dispatch override by a queued waiter, `.enforceQoS`" .-> S
```

The dotted edges are where priority can change: at task creation (a child capped at its parent, section 6.3), by
escalation after the fact (section 6.4), and in Dispatch (section 2.5). Everything else on the path is a lookup: the
job's priority picks the queue, the queue's name is the thread's QoS, the QoS and the process decide the scheduling
priority, and the QoS decides the kind of core.
<!-- src: sections 1.4, 2.5, 6.1-6.4 and their sources; the diagram is a summary of ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-pool.txt (task priority → queue name → QoS), out-qos-ps-cli.txt / out-qos-ps-app.txt (QoS → scheduling priority), cores.swift output (QoS → cores) -->

### 7. What goes wrong, and how to see it

#### 7.1 Blocking the cooperative pool

The one-thread-per-core pool is cheap to schedule onto and unforgiving of blocking. A job that holds its thread (a
synchronous file read, a `usleep`, a lock held by a task that is itself waiting for a thread, a long CPU loop) takes one
of 32 slots away from every other task in the process. The probe holds `n` threads for 300 ms and asks when a 33rd child
task, which sleeps 50 ms, gets to start:

<!-- viz: conc-a-blocked -->
| Child tasks blocking their threads for 300 ms | The sleeping child started after | Its `Task.sleep(50 ms)` took | A Dispatch global-queue block ran after |
|---:|---:|---:|---:|
| 16 | 0.0002 s | 0.060 s | 0.000034 s |
| 31 | 0.0002 s | 0.060 s | 0.000004 s |
| 32 | **0.310 s** | 0.060 s | 0.000004 s |
| 64 | **0.620 s** | 0.051 s | 0.000016 s |
<!-- /viz -->
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/blocked.swift, out-blocked.txt (the four rows; M3 Ultra, 32 cores, load average about 5 at the run); the 33rd-task framing: with 32 blockers on 32 cores the sleeper is the 33rd runnable job -->

With 31 blockers the sleeper found the 32nd thread and ran at once. With 32 it waited for the first blockers to finish;
with 64 it waited two rounds. A Dispatch global-queue block started within microseconds in every row, because the
kernel's workqueue makes another thread for work outside the cooperative pool (section 2.6). Task.sleep's *wake-up* is
also a job for the pool, so a sleep started by a task that is not blocked still ends late when the pool is full: we
measured a 5 ms `Task.sleep` taking 73.5 s while a test run held every pool thread.

<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-blocked.txt; LESSONS.md "Async tests behind a full run's backlog (2026-12-11)" ("under the hog, 5 ms took 73.5 s on the test's own threads, and so did a `DispatchQueue.global()` `asyncAfter`; a continuation resumed from a private serial queue's `asyncAfter` took 6 ms") -->

Starvation also appears in production-shaped code. NativeAEA's 32 CPU-bound decoders hold every pool thread for about
100 ms per 16 MiB xz block, so a just-resumed writer can wait up to 250 ms for a thread (median 25 µs). Decoders that
yield, decoders one priority lower, and decoders left alone measure the same, because in the steady state they are
suspended on a full buffer pool and hold no thread. The cost is real in the file-system writers (blocking system calls
fed from the pool), and there the fix is to run them on threads outside the pool: extraction 7.97 to 7.57 s.

<!-- src: NativeAEA/ARCHITECTURE.md §9 ("the writers' first wakes waited up to 250 ms (median 25 µs)"; the three remedies); Bytes/OPTIMIZATION.md Part III §3.3; LESSONS.md "Against xaea, second pass" ("compressed extraction 7.97 → 7.57 s"); Disk/RESULTS.md "2026-12-05: file system lanes" -->

The checklist that follows: do not block pool threads on things that are not CPU work; put blocking work on Dispatch or
threads of your own; size parallel CPU work to the cores, no wider; and measure before adding an executor, since a
pool that is full of CPU-bound jobs often is not the bottleneck (the NativeAEA decoders yielded nothing).

#### 7.2 Thread explosion

The opposite failure belongs to Dispatch: it grows to cover blocked threads. 200 blocking blocks on a global queue
became about 160 threads, and 100 serial queues made 100. Each thread is a stack and a kernel structure, and the
scheduler now has to choose among all those that wake together. We bound file-system work by what the system does, not
by the core count: at most 5 lanes, because APFS creation peaks at about 4 to 8 threads, and system time grows with
every lane (15.9 s at 4, 36.1 s at 12 for the same extraction).

<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-pool.txt lines 6-8; Disk/RESULTS.md "2026-12-05: file system lanes" (width 6 → 5); LESSONS.md "Against xaea, second pass" ("system time grows with every lane: 15.9 s at 4, 36.1 s at 12, plain"); AGENTS.md "File systems: APFS creation peaks around 4–8 threads" -->

#### 7.3 Priority inversion

A **priority inversion** is a high-priority piece of work waiting for something a low-priority one holds, while the
low-priority one cannot run because medium-priority work has the cores. The cases met here:

- **A task awaiting a lower-priority task**: the runtime escalates the awaited task (section 6.4).
- **A task awaiting a Dispatch queue through a continuation**: nothing escalates (section 2.5); Disk's `Removal.wait()`
  adds the override by hand.

- **A lock held by a descheduled lower-priority thread**: `Mutex` (Synchronization) is built on the kernel's priority
  donating lock (`os_unfair_lock`), which lends the waiter's priority to the holder, so a waiter on a `Mutex` is a
  waiter the kernel can see, where a waiter on a continuation is not.
<!-- src: general background: Apple's `os_unfair_lock` documentation ("priority inheritance"), and the Synchronization framework's `Mutex` on top of it; not measured in this repository; the other two bullets: sections 6.4 and 2.5 -->

The practical consequence: prefer waits the system can see (`await` on a task, a lock) to hand-rolled signalling through
a continuation when the thing awaited runs at a lower priority, and where you must signal, give the worker the waiter's
priority yourself.

#### 7.4 Allocations per wait

Every suspension that waits on a continuation allocates, unless it is the noncopyable kind. A `CheckedContinuation`'s
canary costs an allocation per wait, and a hand-rolled completion handler or a `Task` per item adds its own. The way to
find them is an lldb breakpoint on `swift_allocObject` whose hit count you read at two workload sizes (to separate
per-item from fixed counts), Instruments' Allocations template for the callers, and statically the calls to
`swift_allocObject` in `xcrun objdump -d` output; a benchmark with a zero-malloc threshold keeps it from returning.
Section 3.3 gave the continuation kinds; Part II shows the primitives built to allocate nothing per wait.

<!-- src: Tools/README.md "Tools/runtime-count" and "Tools/allocations" entries; AGENTS.md "Hidden allocations" and "Allocations per item"; LESSONS.md "A CheckedContinuation allocates per wait" and "Allocations, concurrency, and codegen" -->

#### 7.5 How to see it

The tools, in the order a question usually needs them.

- **Did a task actually move between threads or actors?** Instruments' Swift Concurrency template
  (`xctrace record --template 'Swift Concurrency' --launch -- PROGRAM ARGS`) shows, per task, the threads it ran on,
  thread and actor switches (real hops), continuation waits, the wait from runnable to running, and the structured task
  tree.
- **How many `swift_task_switch` checks ran, and who made them?** An lldb breakpoint on `swift_task_switch` in
  `libswift_Concurrency.dylib` counts checks and hops alike, and its backtrace names the async function that made each.
  It perturbs timing; run two workload sizes.
- **Is the pool full, and is a thread waiting for work or for something else?** `sample PID` gives per-thread stacks
  with queue names: `com.apple.root.user-initiated-qos.cooperative` is a pool thread at that class; threads in
  `__workq_kernreturn` are parked; threads in `read`, `usleep`, or `psynch_mutexwait` hold their slot while blocked.
- **Where is the time going, with inlined frames?** Time Profiler, with the program's dSYM; Instruments also marks an
  app's main-thread hangs.
- **Which system calls, and who called them?** Instruments' System Trace shows every system call, with count and time,
  per thread.

- **What priority are my threads?** `ps -M -p PID` shows each thread's current scheduling priority; see the warning
  below.

**`ps -M` priorities mislead for parked workqueue threads.** A thread parked in `__workq_kernreturn` keeps the priority
of the last work it ran, so a pool full of idle threads can show 31 or 37 although nothing is running. A running
thread's number is right (the probe's spinning threads read 46, 37, 31, 20, 4 as requested). Use `ps -M` for threads
that are running now, and `sample`'s queue names for "what did this thread last work for".
<!-- src: Tools/README.md "Tools/tasks", "Tools/runtime-count", "Tools/syscalls", "Tools/profile" entries; LESSONS.md "A child task can't be raised…" ("`ps -M` priorities lie about pools: parked workqueue threads (in `__workq_kernreturn`) keep the priority of their last work. `sample`'s per-thread queue names say what ran where"); ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-qos-ps-app.txt (running threads read as requested) -->

Three habits:

1. **Count checks and moves separately.** A breakpoint count of `swift_task_switch` cannot tell a check (nothing moved)
   from a hop; the Swift Concurrency instrument can. SocketStream's 55 to 113 `swift_task_switch` calls per transfer
   were all checks.
   <!-- src: SocketStream/RESULTS.md "Measured with Instruments" -->

2. **To tell a hang from starvation, let the deadline pass without acting**, record whether the awaited signal still
   comes, and `sample` the process. Threads idle in waits with work queued elsewhere is starvation; threads idle with
   nothing queued is a lost wake-up. Where a wait must have an upper bound, add a hook or a gate, and let the time
   limit's cancellation be the rescue.
   <!-- src: LESSONS.md "Async tests behind a full run's backlog (2026-12-11)" (last bullet and the watchdog bullet) -->
3. **Reproduce starvation on purpose.** A temporary test that blocks more cooperative threads than the pool has
   (`usleep` in 48 child tasks) for longer than the time limit makes every async test in flight fail, every run. This
   separates pool occupancy from CPU load: 48 `yes` processes change nothing.

   <!-- src: LESSONS.md "Async tests behind a full run's backlog (2026-12-11)" second bullet -->

#### 7.6 A summary of the failure modes

| Symptom | Likely cause | First check |
|---|---|---|
| Tasks resume late though the awaited work finished | the pool is full of jobs that hold their threads | `sample`: pool threads inside synchronous work; Swift Concurrency instrument's runnable-to-running wait |
| Process has hundreds of threads | blocking work on Dispatch queues, many serial queues | `sample`/Activity Monitor thread count; section 2.3 |
| Work runs at priority 31 when 37 was expected (in an app) | a child task with an explicit priority under a medium parent | `Task.currentPriority` against `basePriority`; section 6.3 |
| A whole app is minutes slower than the tool | App Nap: background QoS on every thread | `ps -M -p PID` shows priority 4 |
| `swift_task_switch` counts are high | `nonisolated async` hopping through the generic executor, or many checks | an lldb breakpoint count, then the Swift Concurrency instrument for real hops |
| `swift_allocObject` per item | per-wait continuations, a task per item, closure contexts | an lldb breakpoint count, then the Allocations instrument |
| A `.userInitiated` waiter's work still runs slow | waiting through a continuation on a lower-QoS Dispatch queue | the `.enforceQoS` no-op (section 2.5) |

## Part II. How Bytes keeps every core busy

Part I explained how Swift concurrency runs: a pool of threads, tasks that suspend, executors, structured trees of
child tasks, priorities that become thread QoS. This part is about using that machinery well on one kind of job:
decoding, checking, and writing a great deal of data on 32 cores, where the interesting resources are not threads but
memory, the file system's kernel locks, and the order in which results must come out. The code is `BytesAsync` (the
waiting, handing-out, and budgeting primitives), `BytesCompressionAsync` (the parallel codecs and block engines), `Disk`
(the write side), the archive readers (NativeZip for ZIP, Native7z, NativeRar, NativeAEA for Apple's `.aea`, `.aar`,
and `.xip`, and others), and the Unwrap app and its `unwrap` command on top of them.

Nothing here is a general recommendation. Every rule rests on a measurement: a count of mallocs per thousand jobs, a
`swift_task_switch` count, seconds for Xcode's 10 GB archives. Where a rule has a cost (an `@unchecked Sendable`
class, a closure-free job node that is harder to read), we name the cost next to it.

**What the other part covers.** Part I's sections (["1. Cores, threads, and the
scheduler"](#1-cores-threads-and-the-scheduler), "2. Dispatch and the kernel's thread pool", ["3. Tasks, jobs, and
suspension"](#3-tasks-jobs-and-suspension), ["4. Executors and isolation"](#4-executors-and-isolation), ["5. Structured
concurrency"](#5-structured-concurrency), ["6. Priority, from a task to a thread"](#6-priority-from-a-task-to-a-thread),
["7. What goes wrong, and how to see it"](#7-what-goes-wrong-and-how-to-see-it)) explain the mechanisms this part uses;
they are referred to by title, not repeated. [OPTIMIZATION.md, "11. Async:
`BytesAsync`"](OPTIMIZATION.md#11-async-bytesasync) and its Part III cover the API surface; this part goes into why each
piece has the shape it has.

### 1. The rules

Six rules recur in every package. Each one is here with the measurement behind it, and the later sections show the code
that follows it.

| Rule | What it replaces | What it measures |
|---|---|---|
| Size workers by the work | `min(workers, count)` | one 32 KB file started 24 writers: 233 mallocs, 50 after; Native7z verify 113 to 36 |
| No closure per item | an escaping closure per job | 2,004 mallocs per 1,000 jobs, about 5 with a reused node |
| Values in reused nodes | a box and a wrapper per hand-off | Disk's 20,000-file rows 4,300–6,400 mallocs to 100–600 |
| Waits that don't allocate | `CheckedContinuation`, an array of waiters | a checker per wait; a writer waits about once per file |
| One cancellation handler per operation | a handler per `await` | every waiter wakes from one `close()` |
| Blocking calls off the cooperative pool | permits on pool threads | 7.97 s to 7.57 s, the best width 6 to 5 |

<!-- src: Disk/RESULTS.md "2026-12-11 malloc round …" ("one 32 KB file no longer starts 24 writers: 233 → 50 mallocs"); LESSONS.md "Mallocs and system calls toward zero" (Native7z Verify-copy 113 → 36, ZIP Verify 265 → 169; 2,004 mallocs per 1,000 jobs, ~5 with a node; Disk's 20,000-file rows ~4,300–6,400 → ~100–600; CheckedContinuation allocates per wait); Disk/RESULTS.md "2026-12-05: file system lanes …" (7.97 → 7.57 s, width 6 → 5) -->

#### 1.1 Size workers by the work

A worker is a child task. A child task is not free: the task itself is allocated, its async frames take more slabs
once they overflow the first (section 3.8), and it keeps whatever state it needs (a decoder's window, a writer's
buffers). So the number of workers follows the amount of work, not the number of cores.
<!-- src: LESSONS.md "One slab for a task's async frames (2026-12-21)" -->

The obvious version is `min(workers, count)`, a bound by items. It is too loose where items are many but each is small:
a verification of five megabytes still started 22 workers. The rule is a bound from the work itself, entries plus
mebibytes, and an extraction that knows its expected work (`ExtractionSettings.expectedWork`, set by every format's
driver) starts no more writers than that:

```swift
// Disk: usefulWriters (trimmed)

let writers = max(1, settings.writers)
guard let work = settings.expectedWork else { return writers }
return min(writers, max(1, work.entries.addingSaturating(work.bytes >> 20)))
```

Entries plus mebibytes: a thousand small files can keep a thousand tasks busy for microseconds each, and a 32 MB file
can keep several writers busy on its pieces, but a single 32 KB file cannot keep two. The same shape sizes ZIP's
verification: `min(maxConcurrency, entries with data, 1 + MiB decoded)`.
<!-- src: LESSONS.md "Mallocs and system calls toward zero" ("size workers by the work (`min(maximum, items with data, 1 + MiB)`), never `min(workers, count)`"); Disk/RESULTS.md "2026-12-11 malloc round" ("`Extraction.run` starts `min(writers, entries + bytes/1 MiB)`"); NativeZipArchive/Benchmarks/RESULTS.md "2026-12-11 malloc round, batch 2: verify by the work" (the formula). -->

The measurements: one 32 KB file went from 233 mallocs to 50 once it no longer started 24 writers; Native7z's
copy-verification went from 113 mallocs to 36 and ZIP's verification of 2,000 small files from 265 to 169 when their
worker counts followed the work.
<!-- src: Disk/RESULTS.md "2026-12-11 malloc round" (233 → 50); LESSONS.md "Mallocs and system calls toward zero" (Native7z Verify-copy 113 → 36, ZIP Verify 265 → 169); Native7z/RESULTS.md notes verify-copy 22 workers → 1 + MiB, about 6, for 5 MB -->

A second half of the rule is in `forEachClaimed` (section 3): it checks whether any item is left before it starts each
worker, and a worker makes its state at its first claim, so a worker that arrives after the items are gone allocates
nothing.

#### 1.2 No closure per item, and values in reused nodes

A job handed from one task to a thread, or queued in a bounded queue, is naturally an escaping closure. A closure that
captures values costs a heap context for the captures, and in practice more. Counting the mallocs for 1,000 jobs of
Disk's file system lanes (section 5) shows where they go:

| Way to hand over a job | Mallocs per 1,000 jobs |
|---|---:|
| escaping closure queued on a Dispatch queue | 2,004 |
| `withoutActuallyEscaping` with an async body | 3,015 |
| capture-free body, values in a reused node from a free list | about 5 |
| the same, started with `dispatch_async_f` | about 2 |

The closure costs three allocations a job: the submitter's captures, the wrapper that resumes the submitter, and (in a
generic queue) a reabstraction box. `DispatchQueue.async` adds a block copy. The node form allocates a `LaneJob` only
when the free list is empty, which happens once per task that waits on a lane at once.
<!-- src: LESSONS.md "Mallocs and system calls toward zero" (the 2,004 / 3,015 / ~5 / ~2 per 1,000 jobs; "Closures cost 3 allocations a job"); Disk/Sources/Disk/Lanes.swift FileSystemLanes doc comment ("Closures cost 3 allocations a job … and `DispatchQueue.async` 2 a lane start") -->

The shape that gets there is worth reading once, because it is the template for every hot hand-off here:

```swift
// Disk: FileSystemLanes.run (trimmed)

nonisolated(nonsending) func run<Values: Sendable, R: Sendable>(
    _ values: Values, _ body: @escaping @Sendable (Values, inout WriterCore) throws(DiskError) -> R
) async throws(DiskError) -> R {
    if let scratch = takeInline() { /* an extraction's first jobs run on the caller */ … }
    let job = state.withLock { state in /* pop a node from the free list */ } ?? makeJob()

    unsafe job.values.initializeMemory(as: LaneCall<Values, R>.self, to: LaneCall(values: values, body: body))
    await unsafe withUnsafeContinuation { continuation in
        unsafe job.continuation = continuation
        submit(job)
    }
    let result = unsafe job.result.assumingMemoryBound(to: Result<R, DiskError>.self).move()
    state.withLock { /* give the node back */ }
    return try result.get()
}
```

`body` must capture nothing: every input travels in `values`, which is copied into the node's 160 bytes (the result
gets 64 more). A closure literal that captures nothing is a plain function pointer, which needs no context. The node
is reused: the submitter takes it from a free list, a lane runs it and moves the call out, the submitter reads the
result and gives it back. Each step has exactly one owner, and the lanes' lock and the continuation order the
hand-overs, which is why the class can be `@unchecked Sendable` with that argument written beside it.
<!-- src: Disk/Sources/Disk/Lanes.swift run(_:_:), LaneJob (valueCapacity 160, resultCapacity 64), its ownership comment; Disk/RESULTS.md "2026-12-11 malloc round" ("224 bytes: 160 for the call, 64 for the result") -->

Measured over a whole extraction, reused nodes take Disk's 20,000-file rows from about 4,300–6,400 mallocs to about
100–600, and, with worker counts sized by the work, ZIP's 20,000-file extraction from 4,583 to 705.

<!-- src: LESSONS.md "Mallocs and system calls toward zero" ("Disk's 20,000-file rows went ~4,300–6,400 → ~100–600 mallocs"); NativeZipArchive/Benchmarks/RESULTS.md "2026-12-11 malloc round" table row "Extract 20,000 small files" (4,583 → 705) -->

A related trap lives in generic code: a closure literal in a generic context that names a generic type captures the
type's metadata, and so allocates even though it captures no values. Look for calls to `swift_allocObject` in the
disassembly of new hot code.

<!-- src: LESSONS.md "Mallocs and system calls toward zero" ("A closure literal in a generic context that names a generic type captures its metadata and allocates"); AGENTS.md "Hidden allocations" -->

#### 1.3 Waits that don't allocate

Every wait in this code is a task suspended on a continuation that another task resumes. A `CheckedContinuation`
allocates a checker per wait, and a writer waits about once per file, so the cost scales with the item count. The
alternative that allocates nothing, `UnsafeContinuation`, has no check that it is resumed exactly once: a lost resume is
a hung task. The standard library's noncopyable `Continuation` has neither problem: `resume` consumes it, so a second
resume does not compile, and one dropped without a resume traps, in every build. Section 2 shows how BytesAsync uses it.
The queue of waiters allocates nothing until two tasks wait at once. The waits that matter for throughput (a free
buffer, a job, a permit) take a synchronous fast path under a lock first, and suspend only when they must.
<!-- src: LESSONS.md "Threads to structured concurrency" ("A CheckedContinuation allocates per wait"); Bytes/Sources/BytesAsync/Waiting.swift header comment ("Nothing is allocated per wait") -->

#### 1.4 One cancellation handler per operation

A `withTaskCancellationHandler` around every `await` would be correct and slow, and it cannot do the one thing the
waits here need: wake every waiter at once, whatever it waits on. Each extraction or verification installs one handler
at its top, whose `onCancel` closes the pools, queues, and budgets the tasks wait on (`close()` resumes every waiter
with a "closed" answer). Section 2 explains why the waits themselves are not cancellable one at a time, and section 3
why the workers keep claiming after cancellation.
<!-- src: LESSONS.md "Threads to structured concurrency" ("One `withTaskCancellationHandler`
 per operation that closes the pools and queues (every waiter wakes) beats a handler per await"); Bytes/Sources/BytesAsync/AsyncQueue.swift doc comment ("call it from the operation's one cancellation handler") -->

#### 1.5 Internal async functions don't switch executors

A plain `nonisolated async` function checks on entry, and after each call it makes, that it is on the executor it
expects (Part I, ["4. Executors and isolation"](#4-executors-and-isolation)). Each check is a `swift_task_switch` call
that usually finds nothing to do. Marked `nonisolated(nonsending)`, a function runs on its caller's executor and makes
none. NativeAEA's walker made about four checks per entry before the change: a 1,001-file archive made 21,374 for an
extraction and 1,481 after (listing: 6,222 and 312), about one per real suspension. The public entry points are
`@concurrent`, so the operation leaves the caller's actor once, at the front door, and everything inside stays where it
is. SocketStream's I/O path counted 85 and 201 checks per transfer as plain functions (2.5 per socket operation) and 55
and 113 as `nonisolated(nonsending)` (0.9), with no executor hop in either: the checks were never moves.
<!-- src: LESSONS.md "Threads to structured concurrency" (21,374 → 1,481 for 1,001 files); NativeAEA/RESULTS.md "2026-11-19 (concurrency)" "What mattered"; NativeAEA/ARCHITECTURE.md §9 "Executors and priorities" (listing 312, was 6,222; extracting 1,467, was 21,374); SocketStream/RESULTS.md "Concurrency: no hops, and no executor checks on the I/O path" (85/201, 55/113, 2.5, 0.9) -->

A cost of the rule is that the function can run heavy synchronous work on its caller's thread. That is why the
CPU-heavy leaves are `@concurrent` or run on lanes (section 5).

#### 1.6 Blocking calls stay off the cooperative pool

A task that blocks a pool thread in a system call (a file creation, a long compression) takes that thread from every
other task. In the extraction pipeline the decoders keep every pool thread busy, and a writer resumed with a file system
permit then waited for a thread before it could use it: the file system idled while the cores decoded. The fix, Disk's
lanes (section 5), cut a 7.97 s extraction to 7.57 s, and a narrower file system width (5, not 6) to 7.50 s.
<!-- src: Disk/RESULTS.md "2026-12-05: file system lanes, prepared files, quarantine at creation" (table: 7.97 → 7.57 → 7.50 s; width 6 → 5); LESSONS.md "Against xaea, second pass" ("Blocking work fed from the cooperative pool waits for the pool") -->

The counter-rule is **measure before adding an executor**. The same pipeline has 32 CPU-bound decoder tasks on a pool of
one thread per core, and the fear was that the walker, a single task on the critical path, would starve. It did not:
yielding after each segment, or running the decoders one priority below the walker, measured no different from doing
nothing (Xcode's `.xip` extraction took 10.1–11.1 s across every variant, within run-to-run noise). The writers' first
wakes on the synthetic archive waited up to 250 ms, but in the steady state the decoders are suspended on a full pool,
not running.
<!-- src: LESSONS.md "Threads to structured concurrency" ("CPU-bound tasks filling the cooperative pool didn't starve the others … Measure before adding an executor"); NativeAEA/RESULTS.md "2026-11-19 (concurrency)" ("xip extraction 10.1–11.1 s across all variants"); NativeAEA/ARCHITECTURE.md §9 "Executors and priorities" (writers' first wakes waited up to 250 ms, median 25 µs) -->

What changed between the two observations is what the pool thread is asked to do. A decoder that is a few microseconds
from a suspension returns its thread to the pool; a writer in `open` does not return it for as long as the kernel takes.
The first is cooperative work, the second is blocking work, and only the second needs a thread of its own.

### 2. Waiting without allocating

A pipeline that keeps its memory bounded is full of waits. A decoder waits for a free buffer, a writer for a file to
write, a producer for room in a queue, and a task that wants to create a file for its turn in the file system. An
extraction of 100,000 files waits some 100,000 times. If each wait allocated an object, as the standard way to write one
does, that would be 100,000 allocations for nothing but waiting.

All these waits have the same shape, so BytesAsync writes it once. This section builds it up from the simplest version,
which is correct and wasteful.

#### 2.1 The protocol, and why each step is there

Part I (["3. Tasks, jobs, and suspension"](#3-tasks-jobs-and-suspension)) explained that a task suspends at an `await`
by handing its continuation to whoever will resume it. A **limiter** shows the whole problem in a few lines. It lets at
most *n* tasks into a section of code at a time, by giving out *n* permits. If a permit is free, the task takes it and
goes on. If not, it has to sleep until another task returns one. Several tasks touch the count of permits, so a lock
guards it, and the continuation has to be stored where the task that returns a permit will find it:

```swift
// The plain version: correct, and slower and sloppier than BytesAsync's
func acquire() async {
    await withCheckedContinuation { continuation in
        let resume = state.withLock { state -> Bool in
            if state.available > 0 { state.available -= 1; return true }
            state.waiters.append(continuation)       // an array of checked continuations
            return false
        }
        if resume { continuation.resume() }
    }
}
```

Three things are wrong with it for this code, and each gives a rule.

1. **A fast path that doesn't suspend.** This `acquire` suspends and allocates a continuation checker even when a
   permit is free, which is almost always. The version in BytesAsync takes the permit under the lock and returns
   without an `await` suspending, unless there is none.
2. **No lost wakeups.** Between "no permit is free" and "my continuation is stored", another task can release. The
   slow path therefore checks again in the same critical section that stores the continuation, and the releasing side
   looks for a waiter under the same lock. One of them is always second, and sees the other.
3. **Resume outside the lock, exactly once.** Resuming a continuation under a lock runs the waiter's code, or
   schedules it, while the lock is held. The releaser removes the waiter under the lock, leaves the lock, and then
   resumes it.
<!-- src: Bytes/Sources/BytesAsync/Waiting.swift header comment (the three rules); Bytes/OPTIMIZATION.md "11. Async: `BytesAsync`" ("Without them", PlainLimiter listing and the three rules; the listing above is that document's probe) -->

The slow path is one function, `wait(in:_:)`, and it is the only place in BytesAsync where a continuation goes into a
lock:

```swift
// BytesAsync (trimmed)

public nonisolated(nonsending) func wait<Value, State: ~Copyable>(
    in mutex: borrowing Mutex<State>, _ decide: (inout sending State, inout Continuation<Value, Never>?) -> Value?
) async -> Value {
    await withContinuation(of: Value.self) { continuation in
        var held = Optional(consume continuation)
        let now: Value? = mutex.withLock { state in decide(&state, &held) }
        if let continuation = held.take() {
            guard let now else { preconditionFailure("wait(in:): the continuation was neither kept nor answered") }
            continuation.resume(returning: now)
        } else {
            precondition(now == nil, "wait(in:): the continuation was kept and answered")
        }
    }
}
```

`decide` runs once, under the lock, and does exactly one of two things: it keeps the continuation (takes it out of the
optional and stores it where one resume will find it) and returns `nil`, or it leaves the continuation and returns the
value to resume with now. Both mistakes, doing neither and doing both, trap here with a message, instead of showing up
later as a hung task or a double resume. The limiter's slow path is then small:

```swift
// BytesAsync: AsyncLimiter (trimmed)

public nonisolated(nonsending) func acquire() async {
    let now = state.withLock { state in
        guard state.available > 0 else { return false }
        state.available -= 1
        return true
    }
    if now { return }                                    // the fast path: no suspension
    await wait(in: state) { state, continuation in
        if state.available > 0 { state.available -= 1; return () }   // checked again under the lock
        state.waiters.append(continuation.take()!)
        return nil
    }
}

public func release() {
    let waiter: Continuation<Void, Never>? = state.withLock { state in
        if let waiter = state.waiters.popFirst() { return waiter }   // the permit passes to it
        state.available += 1
        return nil
    }
    waiter?.resume()                                     // outside the lock
}
```

Notice that `release` hands the permit straight to the longest waiter without incrementing `available`: the waiter does
not have to win the race to take it. That is the property that makes the order first in, first out, and it is why a
permit released by a writer in a hurry cannot be taken by a task that arrived later.
<!-- src: Bytes/Sources/BytesAsync/Waiting.swift wait(in:_:); Bytes/Sources/BytesAsync/AsyncLimits.swift AsyncLimiter acquire() and release() -->

<!-- viz: conc-b-wait -->
A limiter with one permit and three tasks. Each step names who holds the lock, what the waiter queue holds, and where
a resume happens:

| Step | Event | Permits | Waiters (oldest first) | Resumes (outside the lock) |
|---|---|---:|---|---|
| 1 | A acquires: fast path under the lock | 0 | none | none |
| 2 | B acquires: none free; checks again under the lock, stores its continuation, suspends | 0 | B | none |
| 3 | C acquires: same; the queue has two waiters now, so its ring is made (once) | 0 | B, C | none |
| 4 | A releases: pops B under the lock; the permit passes to B | 0 | C | B, after the lock is released |
| 5 | B releases: the permit passes to C | 0 | none | C |
| 6 | C releases: nobody waits, so the permit is counted | 1 | none | none |
<!-- /viz -->
<!-- src: Bytes/Sources/BytesAsync/AsyncLimits.swift AsyncLimiter; Bytes/Sources/BytesAsync/Waiting.swift WaiterQueue ("a queue that never holds two allocates nothing") -->

#### 2.2 The continuation: exactly once, checked in every build

A continuation that is never resumed leaves its task asleep forever, and a program that hangs says nothing about why.
One that is resumed twice runs a task that has long moved on, and then anything can happen. Both mistakes are easy to
make in a rare path, where a queue is closed or an error is thrown. Until Swift 6.4 you had to choose between two kinds
of protection: `CheckedContinuation` finds both, and allocates an object for each wait; `UnsafeContinuation` allocates
nothing, and finds neither.

`Continuation<Value, Never>` does both. It is noncopyable, and `resume` uses it up, so a second resume doesn't compile.
One that is dropped without a resume stops the program with a message ("Continuation was deinitialized without being
resumed"). The checks are in release builds too, and nothing is allocated.

<!-- src: Bytes/Sources/BytesAsync/Waiting.swift header comment ("'Exactly once' is checked in every build …"); LESSONS.md "Threads to structured concurrency" ("`UnsafeContinuation` in release builds for waits that happen per file") records the earlier design; Bytes/OPTIMIZATION.md "11. Async: `BytesAsync`" ("Until 2026-11-25 BytesAsync had its own `Continuation<T>`") -->

The unchecked form keeps one use: where another thread, outside Swift's concurrency, runs a piece of work and then
resumes the task. The code that does that is a closure stored in a queue, and such a closure can't use up a noncopyable
value that it has captured. There the promise has to be kept by looking at it, which is possible because suspending,
working, and resuming stand in the same few lines (section 5.1).

<!-- src: Bytes/Sources/BytesAsync/Offloading.swift perform(on:_:) ("Unsafe: an unchecked continuation (a checked one allocates its checker per call). Safe: resumed exactly once, by the block, after `work` returns."); Disk/Sources/Disk/Lanes.swift run(_:_:) -->

If you write such code yourself, two compiler errors in Swift 6.4 cost time, because they look like mistakes of yours.
To resume a continuation that is in an optional, unwrap it first (`if let x = consume y { x.resume() }`). Calling
`resume` through the optional is reported as a "copy of noncopyable typed value". And an optional of an optional
continuation crashes the compiler in debug builds. A small noncopyable `enum` with a case for each outcome avoids both,
and is easier to read.
<!-- src: Bytes/Sources/BytesAsync/Waiting.swift header comment (bullet 4) -->

#### 2.3 The queue of waiters

The limiter keeps its waiting tasks in a list, the one that has waited longest in front. With an `Array` that costs more
than it seems. The array allocates when the first task is appended and again as it grows, and `removeFirst()` moves all
the others up by one place. And all of it happens while the lock is held, so everybody else waits too.

What the list holds in practice decides what it should be: usually nobody waits, sometimes one task does, and rarely
several. So `WaiterQueue` has a place for one waiter in itself, as an ordinary stored property. Only when two wait at
the same time does it make a **ring**, an array whose first and last positions move around in a circle, so that nothing
is ever shifted. Its size is chosen when the queue is made, and it grows only past that. A queue that never holds two
waiters allocates nothing in its life, and the others usually allocate once.

`removeAll()` hands over everybody at once, which is what `close()` needs: take all the waiters out under the lock,
leave it, and then resume them one after another.
<!-- src: Bytes/Sources/BytesAsync/Waiting.swift WaiterQueue doc comments and `init(capacity:)`, `append`, `grow`, `removeAll()`; LESSONS.md "Mallocs and system calls toward zero" ("A waiter queue needs storage only when two wait"; "Swift's `Array` never calls `realloc`") -->

#### 2.4 What is built on it

A limiter is the simplest thing to wait for. The others differ in what a task gets when it wakes: a place in a table, an
element, a buffer, or the news that something has happened. Each is the recipe of section 2.1 with another state behind
the lock. To choose one, read the middle column:

| Type | A task waits for | For example |
|---|---|---|
| `AsyncLimiter` | a permit: at most *n* tasks in a section | at most five tasks creating files |
| `AsyncIndexPool` | a free number from a fixed set; the one given back last goes out first, since its memory is still in the cache | the slots of a table |
| `AsyncBufferPool` | a free buffer from a fixed set, all in one allocation | the decoders of a compressed stream |
| `AsyncLatch` | a count to reach zero | the last of several writers to finish |
| `AsyncQueue<Element>` | room, if it adds; an element, if it takes | one task that reads blocks, many that decode them |
| `AsyncHandoff<Element>` | the other side to be done with the element before | two tasks that alternate between two buffers |
| `AsyncEvent<Value>` | a value that is set once; any number of tasks may wait | a folder that has been removed (section 6.5) |
| `AsyncByteBudget`, `AsyncOrderedByteBudget`, `AsyncSegmentBufferPool` | an amount of memory | section 4 |

One idea is in all of them: **whoever wakes a task also gives it what it waited for.** Take the queue. If a consumer
waits, a new element goes straight to it and never enters the queue. If a producer waits because the queue is full, the
consumer that takes an element moves the producer's element into the free place, and then wakes the producer. The
obvious alternative is to wake the task and let it look again. But then a third task may have been faster, and the woken
one goes back to sleep for nothing.

Waking has a price, though, and sometimes it pays to do it less often. The queue between the task that plans an
extraction and the tasks that write files holds thousands of small jobs. If every job taken woke the planner, it would
wake for each file, add one, and sleep again. So Disk's queue wakes it only when half of the queue is empty, and the
planner then fills that half in one go.
<!-- src: Bytes/Sources/BytesAsync/AsyncLimits.swift, AsyncQueue.swift doc comments; Disk/Sources/Disk/JobQueue.swift JobQueue doc comment ("A producer waiting for room is woken at a low-water mark …"); Bytes/Benchmarks/RESULTS.md "2026-11-21, the waiting primitives and `RawStorage`" ("Not moved: Disk's write queue") -->

Sharing these types costs the libraries that use them nothing. They are marked `@inlinable`, so each library compiles
its own copy, made for its own element types, as if it had written them itself. With them, the libraries make the same
number of allocations and system calls as with private versions.

<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-21, the waiting primitives and `RawStorage`, from Disk, NativeAEA, and NativeZip" ("How they stay free across modules"; "mallocs and file-system calls identical in every row") -->

#### 2.5 Cancellation: waits that aren't cancellable one at a time

You would expect that cancelling a task ends its wait. Here it doesn't: a task that waits for a permit goes on waiting
after it has been cancelled. That is a decision, for three reasons.

- **Nobody waits forever anyway.** Whoever holds a permit or a buffer gives it back, whatever happens, so every wait
  ends by itself.
- **A task that left would leave a gap.** Much of this work is done in order, and each task has its turn (section 4). If
  a cancelled task went away without taking its turn, all those behind it would wait for it.
- **It would cost something at every wait.** A cancellation handler has to be installed before the wait and removed
  after it, for an event that happens at most once.

What ends the waits is **closing**. The operation has one cancellation handler, and it closes every pool, queue, and
budget that the operation's tasks use. `close()` takes all waiters out and wakes each with the answer "closed", and
every later call gets the same answer at once. A woken task then gives back what it holds and ends. When the last has
ended, the caller gets `.cancelled`. Section 3.3 shows the other half: why the loop that hands out work has to go on
after that.
<!-- src: Bytes/Sources/BytesAsync/AsyncLimits.swift AsyncLimiter doc comment ("Waits aren't cancellable: a holder always releases"); AsyncByteBudgets.swift, AsyncSegmentBufferPool.swift doc comments ("Waits aren't cancellable … ``close()``"); AsyncQueue.swift `close()`; AGENTS.md "Shared designs" ("verification throws `.cancelled` …") -->

#### 2.6 Waiters that depend on each other

Sometimes a task doesn't wait for a thing but for other tasks. When you extract several archives into one folder at the
same time, two of them may contain the same path, and then the later one has to wait for the earlier. An archive that
shares no path with the others can start at once.

The obvious coordinator asks again whenever something changes: for each waiting archive and each earlier one, do their
sets of paths have a path in common? With eight archives that costs nothing. With 200 archives of 500 files each, which
have no path in common, it took two thirds of all the time. The run needed 6 to 14 s, where extracting one archive after
another takes 2.4 s. And no path in common is both the usual case and the slowest, since the search never finds anything
that would end it early.

The cure is to do the comparison once. When an archive announces its paths, each is looked up in one index of all paths
announced so far, and the archive gets a list of those that it has to wait for. When an archive ends, it is taken off
those lists. "May I start?" is then the question whether a list is empty. This check runs for every waiting task at
every event, so its cost is multiplied by both. Keep it constant, and measure with hundreds of participants, not with
the handful that a test has.
<!-- src: LESSONS.md "Coordinators that re-check every waiter against every peer (2026-12-19)" -->

### 3. Handing out work

The shape that repeats across NativeZip's decoders, Native7z's folders, NativeRar's streams, and BytesCompression's
block engines: items numbered `0..<count`, a handful of workers, each keeping state (a decoder with its window, a
buffer) across the items it takes. BytesAsync's `forEachClaimed` is that loop, written once.

#### 3.1 A shared counter

The mechanism is one atomic integer. A worker claims the next item by adding one and looking at the old value:

```swift
// BytesAsync: Atomic<Int>.claim

public func claim(below limit: Int) -> Int? {
    let index = wrappingAdd(1, ordering: .relaxed).oldValue
    return index < limit ? index : nil
}
```

Relaxed ordering is enough because the counter publishes nothing: a claimed index says nothing about memory another
worker wrote. Whatever the items refer to was made before the workers started, or is published through some other
structure with its own ordering. The effect is dynamic load balancing at the price of one atomic add per item: a worker
that finishes early takes the next item, with no queue, no lock, and no per-item allocation, which is exactly what
uneven items (a 4 GB file beside a hundred small ones) need. A static split would hand one worker the 4 GB file and
another worker the hundred files, and let the rest idle.

The same module has the counter as a type to share between tasks (`RelaxedCounter`, and `RelaxedCounters` for any
number of them in one allocation) and `MonotonicClock`, a nanosecond clock for timing intervals that does not jump with
the wall clock.
<!-- src: Bytes/Sources/BytesAsync/Counting.swift Atomic<Int>.claim(below:), RelaxedCounter, RelaxedCounters, MonotonicClock doc comments; Bytes/OPTIMIZATION.md "11. Async: `BytesAsync`" "Counting, time, and priority" -->

<!-- viz: conc-b-claims -->
Eight items of different sizes (in tenths of a second of work) and three workers claiming from one counter. The
counter's value after each claim, and which worker took which item:

| Item | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Work | 9 | 2 | 2 | 3 | 1 | 1 | 4 | 2 |
| Taken by (dynamic) | W1 | W2 | W3 | W2 | W3 | W3 | W3 | W2 |
| Taken by (static split 3, 3, 2) | W1 | W1 | W1 | W2 | W2 | W2 | W3 | W3 |

Dynamic: W1 works 0.9 s (item 0), W2 0.2 + 0.3 + 0.2 = 0.7 s, W3 0.2 + 0.1 + 0.1 + 0.4 = 0.8 s; the run takes 0.9 s.
Static split by count: W1 has items 0 to 2 = 1.3 s, W2 0.5 s, W3 0.6 s; the run takes 1.3 s.
<!-- /viz -->
<!-- src: illustrative arithmetic on made-up item sizes (not a measurement); the claim loop is Bytes/Sources/BytesAsync/Counting.swift -->

#### 3.2 `forEachClaimed`

The function starts up to `workers` child tasks, each looping `claim`, `body`, `claim`, … until the counter passes
`count`:

```swift
// BytesAsync: forEachClaimed (trimmed)
let claims = _Claims<Result>(collecting: collects ? width : 0)     // the counter and the results: one allocation
await withTaskCancellationHandler {
    try? await withThrowingDiscardingTaskGroup { group in
        let worker: ChildTaskBody = {                              // one closure for every worker
            guard var index = claims.next.claim(below: count) else { return }     // state only at the first claim
            var state = makeState()
            while true {
                await body(index, &state)
                guard let next = claims.next.claim(below: count) else { break }
                index = next
            }
            …
        }
        for _ in 0..<width {
            guard claims.next.load(ordering: .relaxed) < count else { break }     // no worker once all are claimed
            group.addTask(operation: worker)
        }
    }
} onCancel: { onCancel() }

```

Several details here are measured decisions.

- **One worker or one item runs inline**, in order, on the calling task: no child tasks and no shared counter. The
  common case for a small archive costs nothing.
- **The claim happens in the child, once it runs.** A claim made in the parent for a worker that has not started would
  let a task that does not yet run hold an early item while later items run on other workers. With ordered tickets
  (section 4), a later item's body waits for an earlier item's turn, and waiting on a worker that has not started
  would hang. Claiming only once running keeps the invariant "items start in the order they are claimed".
- **The loop checks before `addTask`** whether items remain: earlier workers often run through them faster than later
  tasks start, and a task-group child is three mallocs. A worker that starts just before the last claim makes no state
  and no result.
- **One closure for every worker.** A closure literal written inside `addTask` is allocated for every task, whatever it
  captures, because a task's operation carries its isolation. `ChildTaskBody` is the type of such an operation, so it
  can be made once before the loop; what differs between workers, each takes from a counter as it runs. That saves one
  malloc per worker after the first, in `forEachClaimed`, Disk's writers, and the block decoders.
  <!-- src: Disk/RESULTS.md "2026-12-22: one closure for every worker"; BytesCompression/RESULTS.md "2026-12-22: one closure for every decoder task"; Bytes/Sources/BytesAsync/WorkerLoops.swift ChildTaskBody doc comment -->

- **A throwing discarding group**, though nothing throws. The non-throwing `withDiscardingTaskGroup` boxes each child's
  closure once more, ten mallocs a call in NativeZip's "Verify 2,000 small files"; the throwing form's `any Error` is
  never made.

- **`body` is `@concurrent`**, so it runs on the global concurrent executor where the workers are, even from the inline
  path: the caller's actor is not held while a decoder runs.
<!-- src: Bytes/Sources/BytesAsync/WorkerLoops.swift doc comments and `_forEachClaimed` (the comments in the listing are the source's); LESSONS.md "Mallocs and system calls toward zero" ("Workers claim only once they run (`forEachClaimed`) …"); the 10-malloc measure is in WorkerLoops.swift's comment, citing NativeZipArchive's `Verify 2,000 small files`, 2026-11-23 -->

The second form, with `finish`, returns one result per worker that claimed an item: per-worker failures to merge, counts
to add. Workers append to a `Mutex`-guarded array that was reserved once, so collecting is one lock round per worker,
not per item.

Claiming in order is not always the right order to *work* in. Disk's post passes (hard links, symbolic links, metadata,
directories) run after the writers, and a `.xip` lists its hard links in archive order: two in three name the same file
as the link before, and the next file's links go into the same few folders. Workers claiming neighbouring items
therefore all contend for one file and one directory, and Xcode's hard-link pass takes 6.2 s. Disk keeps the shared
counter and permutes what it hands out: claim `k` of `workers × stride` slots is item `(k % workers) * stride + k /
workers`, so the workers start `stride` items apart and stay apart (slots past the last item do nothing, and every slot
is still claimed after cancellation). Spread this way the pass takes 3.2 s, and 2.8 s at six workers (the cores of one
cluster), with the same instructions and CPU time. The order of claims is part of a loop's performance, so time the
callers, not only the instruction counts.

<!-- src: Disk/Sources/Disk/PostPasses.swift `inLanes` doc comment and body; Disk/RESULTS.md "2026-12-18: the passes' claims spread, and a width of their own" ("claimed in order (3169fe2) 6,153 / 5,875 ms … spread claims 3,177 / 3,263 ms … width 6 2.8 s"); LESSONS.md "Claim order in file system passes, and a width per phase (2026-12-18)" ("3.2 → 6.2 s"; "CPU time and instructions were unchanged here; only the wall time moved") -->

#### 3.3 Cancellation doesn't stop the claims

This is the least obvious rule and the reason the function exists as a shared primitive. Cancelling the calling task
calls `onCancel` once, and the workers **go on claiming every item**: each `body` must notice `Task.isCancelled`, or a
pool or budget that `onCancel` closed, and return promptly.

Why not stop claiming? Because of who waits on what. In an extraction, each stream's decoded output goes to a table that
writers wait on, in waits that cancellation cannot reach (section 2.5): a pool's, a table's. The only thing that wakes
those writers is the stream's own worker failing the stream. If a cancelled loop stopped claiming, the items nobody
claimed would have no worker to fail them, and the writers waiting on those items would wait forever. So a worker that
claims an item after cancellation does the minimum: find the pool closed, fail the item's waiters, return. Claiming the
rest is a few microseconds per item and it is what makes cancellation terminate.
<!-- src: Bytes/Sources/BytesAsync/WorkerLoops.swift doc comment ("Cancellation doesn't stop the claims … A loop that stopped claiming would leave the unclaimed items' waiters waiting forever") -->

This is also why the in-flight shape of cancellation in this code is "close, then drain": `onCancel` closes the shared
structures (every blocked task wakes with a failure); the claims run out; every task returns what it holds; the group
ends; the caller sees `.cancelled`. Nothing is killed.

#### 3.4 Ordered work

Decoding is parallel, consuming is in order: the consumer takes block 0, then 1, then 2, whichever worker finished
first. Two mechanisms keep that live and bounded.

**Items start in claim order, and tickets are granted in item order** (section 4). A worker holding item 7 may need a
budget ticket 7, which is granted only after tickets 0 to 6 have been acquired or passed. If any of those items had
been claimed by a worker that never started, ticket 7 would wait on it forever. Claiming only at run time, as above,
makes that impossible.

**The tail is ordered by cost.** An ordered parallel decode ends, with the simple policy, on one long block: the last
block decodes while 31 cores idle. BytesCompressionAsync's `ParallelBlockDecoder` claims its last `decoders +
extraBuffers` segments (nothing after them can use a freed decoder) largest-stored-first, so the run does not end on the
longest one. Verification of Xcode's `.aea` went from 2.04 s to 1.87 s with that and a deeper window.
<!-- src: LESSONS.md "Against xaea, second pass" ("The end of an ordered parallel decode is one block long unless the tail is ordered by cost … verify 2.04 → 1.87 s with a deeper window"); NativeAEA/RESULTS.md "2026-12-05 (later): faster than xaea everywhere" ("The tail is claimed largest-stored-first"); NativeAEA/ARCHITECTURE.md line "`decoders + extraBuffers` blocks of any stream are claimed largest-stored-first" -->

#### 3.5 `withBackgroundWork`: work alongside the foreground

Planning an archive and decoding it overlap: the decoders start on the first blocks while the walker is still reading
headers. `withBackgroundWork` runs `work` as an `async let` beside `body`, and waits for it before returning:

```swift
try await withBackgroundWork {
    await StreamWorkers.run(tables, pool: pool)        // Decodes while planning goes on.
} stoppingWith: {
    pool.close()                                       // Planning failed: the workers' waits end.
    tables.forEach { $0.fail(.cancelled) }
} _: { () throws(ExtractionError) in
    try await plan(into: &planner)
}
```

If `body` throws, `stop` runs first (it makes `work` end early by closing what it waits on), then the function waits
for `work`, then rethrows. The structured shape matters: the background work never outlives the call, and the error type
passes through. If the calling task is cancelled, `work` is cancelled too, since it is a child; `stop` is for the throw
only, and work that waits where cancellation cannot reach installs its own handler.
<!-- src: Bytes/Sources/BytesAsync/WorkerLoops.swift withBackgroundWork doc comment and body -->

#### 3.6 How many workers

There is no single number, and the table shows why. The count is the smallest of several bounds: what the machine can
use, what the work can use, what memory allows, and what the file system takes.

| Bound | What sets it | Example |
|---|---|---|
| cores | the cooperative pool has one thread per core; the decoders are CPU-bound | at most one decoder per core |
| the consumer | decoders help only until together they outrun whatever takes their output in order | a checksum over a whole stream, or one file being written |
| the work | entries plus mebibytes; items with data | one file starts one writer (section 1.1) |
| memory | each decoder owns a window or a 16 MiB read buffer; the budgets of section 4 | a worker takes a ticket for its window before it decodes |
| the file system | APFS creation peaks at about 4 to 8 threads, and the kernel's per-lane cost grows | half the performance cores, at most one cluster's, from 2 to 5 lanes (section 5) |

The measurements behind the last row are in section 5. What the first row implies is a point Part I (["1. Cores,
threads, and the scheduler"](#1-cores-threads-and-the-scheduler)) makes in general: CPU-bound workers beyond the number
of cores add memory and scheduling cost, not speed, and efficiency cores take work from the same queue. Work that is
claimed from a shared counter benefits from the eight efficiency cores on the M3 Ultra; work divided statically loses to
the slow core that receives its share. The DEFLATE decoder with one even segment per lane lost 20–35% on the M1 Max for
exactly that reason, and gained 7–12% once it took segments from a queue.
<!-- src: LESSONS.md "A second machine (M1 Max, 2026-11-19)" ("Efficiency cores: queue-fed workers gain from them (the DEFLATE encoder 3–9%, the decoder 7–12% once it took segments from a queue); statically split work loses (… 20–35%)"); NativeAEA/ARCHITECTURE.md §9 (59 tasks in a xip extraction: 32 decoders, 24 writers, 1 producer, the walker, 1 content checker); Disk/RESULTS.md "2026-12-05: file system lanes …" (width sweep) -->

**The consumer's rate sets the decoder count.** When output is consumed in order, the useful number of decoders is the
consumer's rate over one core's decoding rate. LZ4 with a content checksum runs no faster past 4–6 decoders, and
Zstandard written to one file none past 6–8, while both use all 32 when nothing is in order. BytesAsync holds that rule
in one place, so no codec or archive reader counts cores for itself. `SystemResources` describes a machine: its **core
levels** (kind, count, cores per L2 cluster, and speed relative to the fastest), its memory, and, when known, the write
rate of the destination volume. `SystemResources.current` reads this Mac; a test or a benchmark can describe any other
(a `CoreLevel` for each kind of core, and `Storage` for the volume). It says what the machine is, never how busy it is.
A `DecodedOutput` says where the decoded bytes go:

```swift
// BytesAsync: how many decoders can keep busy
let decoders = resources.decoders(decodingAt: rate, into: .oneFile)   // .memory, .files, or .oneFile
let checked = resources.decoders(decodingAt: rate, consumedInOrderAt: checksumRate)
```

- **`.memory`** (verify, list): nothing is in order, so every core.
- **`.oneFile`**: writes go one at a time, so enough decoders to outrun one stream of writes, plus a fifth.
- **`.files`**: several files are written at once and small ones arrive in bursts, so twice what one write stream takes.
- A slow disk lowers the count further. An efficiency core counts as 0.4 of a performance core (on an M3 Ultra its 8
  add what 3.1 to 3.5 performance cores do), and a count is turned into cores, fastest first, with `cores(matching:)`.

Both rates in such a ratio scale with the core, so it carries from an M1 to an Ultra; a disk's rate does not, which is
why it is measured. [Section 3.9](#39-sizing-work-from-the-machines-description) collects the rest of what a
`SystemResources` decides.
<!-- src: Bytes/Sources/BytesAsync/SystemResources.swift and DecodingResources.swift; LESSONS.md "Decoder counts from what takes the output (2026-12-21)" -->

#### 3.7 `checkEach`: the verification loop

Verifying an archive is the same loop in every format: decode each item, compare its checksum, collect the failures.
`checkEach` writes it once. A format supplies an `ItemChecker`: how many items there are, each item's decoded size, the
state a worker keeps between items, and how to check one.

```swift
// BytesAsync (trimmed)
public protocol ItemChecker<Failure>: Sendable {
    associatedtype State: ~Copyable
    associatedtype Failure: Error
    var itemCount: Int { get }
    func size(of item: Int) -> UInt64?                    // orders the items and sizes the workers
    func makeState() -> State
    nonisolated(nonsending) func check(_ item: Int, with state: inout State) async -> ItemCheck<Failure>
}

@concurrent public func checkEach<Checker: ItemChecker>(
    _ checker: Checker, workers: Int
) async -> [ItemFailure<Checker.Failure>]?
```

It checks the largest items first, so a big one does not start last; starts no more workers than there are items with
bytes, plus one for each MiB; runs on the calling task when one worker is enough; and keeps going past a failed item.
`ItemCheck` is `intact`, `failed`, or `stopped`, and the whole call returns `nil` if the task was cancelled before every
item was checked, so that an item nobody looked at never reads as intact. It is a protocol rather than a set of closures
because each escaping closure is an allocation, and a failure is returned rather than thrown because a typed `throws`
requirement is called through the protocol's witness table. The ZIP, XAR, StuffIt, and LHA readers verify with it.

One cost is worth knowing when you write such a conformance. Reading `entries[item]` inside `check`, where `self` is a
large struct, can copy the entry and retain what it refers to. On 2,000 small files and 17 workers that was 17% more CPU
time for the same instructions, because every worker writes the same reference count. An `@inline(never)` method that
takes the array and the index avoids it.
<!-- src: Bytes/Sources/BytesAsync/WorkerLoops.swift ItemChecker, ItemCheck, ItemFailure, checkEach doc comments and body; LESSONS.md "A shared verification loop, and what a generic one costs its workers (2026-12-22)" -->

#### 3.8 One slab for a task's async frames

A task's async frames come from its own allocator: a first slab of a few hundred bytes inside the task, then further
slabs of 1 KiB, or of the frame's size where that is larger, each a `malloc`. A task a few calls deep in functions with
large frames takes five to ten of them. The allocator keeps a slab that empties and reuses it, so one large slab taken
before the first deep call is the only one. `await reserveTaskStack()`, called first in a child task, reserves 8 KiB:

```swift
group.addTask {
    await reserveTaskStack()          // one slab, before the first deep call
    await decodeUnits(…)              // the large frames fit in it
}
```

The parallel stream decoders and Disk's writers do this. On the parallel stream sources, reserving the slab, together
with shrinking one very large frame and merging a few allocations, took Zstandard's 8 MiB row from 117 mallocs per
decode to 92, with the same instructions. It is not free where the frames already fit: in the block decoders' tasks it
added a malloc each, so count before and after. Two related traps: an optional large struct held across an `await` costs
its full size even when it is `nil`, and a frame made before the reservation takes a slab anyway.
<!-- src: Bytes/Sources/BytesAsync/TaskStack.swift; BytesCompression/RESULTS.md "2026-12-21: parallel streams, one slab per task"; LESSONS.md "One slab for a task's async frames (2026-12-21)" -->

#### 3.9 Sizing work from the machine's description

How many workers, and how much memory? `activeProcessorCount` gives one number for two kinds of core and says nothing
about memory or the disk. So the caller passes a description of the machine down, and each format, which knows its own
work, chooses from it. The description is `SystemResources`, and it asks for three things:

| It asks | Which is | `SystemResources.current` reads it from |
|---|---|---|
| the cores, level by level | how many of each kind, how many share an L2 cache, each kind's speed | `sysctl`'s `hw.perflevel` settings |
| the memory | physical bytes | `sysctl` |
| the volume written to (optional) | how many bytes a second it takes in large writes | nothing: a caller adds it once it has seen it |

<!-- src: Bytes/Sources/BytesAsync/SystemResources.swift (`CoreLevel`, `Storage`, `current`) -->

It describes what the machine is, never how busy it is, so two calls on one machine answer alike. The rules that turn
it into numbers are short:

- **A core's speed** is 1 for the fastest level and 0.4 for an efficiency core. A slower level of performance cores,
  which some chips have, is taken as 0.7; that figure is an assumption, not a measurement.
- **Decoders** for output in no order: every core. For one file: enough to decode 1.2 times what one stream of writes
  takes. For many files: twice that. A slow volume lowers the count and a fast one never raises it.
- **Decoded chunks waiting for writers**: 32 MiB a performance core, at least 256 MiB, at most a sixteenth of memory.
- **Decoders' dictionaries and models**: 32 MiB a core, at least 1 GiB, at most a sixteenth of memory.
- **Whole blocks held at once**, where blocks are handed on in order: 64 MiB a core, at least 1 GiB, at most an eighth.
- **Tasks for one large item** among many: its share of the work not yet decoded, times the cores. Below two and a half
  cores' worth it gets one task, since two take half as much CPU time again to save a quarter of the time
  (`DecodingShares`).
<!-- src: Bytes/Sources/BytesAsync/SystemResources.swift (speeds), DecodingResources.swift (`decoders`, `decodedChunkMemory`, `dictionaryMemory`, `wholeUnitMemory`), DecodingShares.swift (`begin`) -->

The speeds and budgets were chosen from runs on the M1 Max and the M3 Ultra. Checked again on the M3 Ultra's 32 cores,
the defaults stand. The table shows how the time of one compressed stream changes with the number of tasks; the default
is in bold.

| Setting | Tried | Seconds |
|---|---|---|
| tasks for one DEFLATE stream (212 MB, `.gz`) | 4, **5**, 6, 7, 10 | 0.078, **0.071**, 0.070, 0.070, 0.070 |
| the same in a ZIP | 4, **5**, 6, 7 | 0.082, **0.073**, 0.071, 0.070 |
| bzip2 decoders | 8, 16, 24, 28, **32** | 0.114, 0.070, 0.058, 0.056, **0.055** |

A DEFLATE stream is no faster than the one task that joins its parts, so past five tasks each further core buys 1 to 4%.
A bzip2 file is independent blocks, and every core helps.
<!-- src: BytesCompression/RESULTS.md "2026-12-30: how many tasks one stream is worth on 32 cores" -->

Memory for decoded chunks has the same kind of check. Extracting 296,195 items from a 7z archive takes 17.2 s with
192 MB, 12.3 with 384, 10.8 with 768 (32 MiB a performance core), and 10.5 with 1,536.
<!-- src: Native7z/RESULTS.md "2026-12-30, evening: the same memory on 32 cores" -->

### 4. Memory as the limit

On 32 cores , the number of decoders is never what runs out first. Memory does. An LZMA2 or RAR5 decoder with a 64 MiB
window, 32 of them at once, is 2 GiB before any output exists; a 16 MiB read buffer per decoder is another 512 MiB. The
parallel engines therefore treat memory as the resource tasks wait for, and the question is not how many tasks to run
but how to grant memory so that the work always makes progress.

#### 4.1 The deadlock a plain semaphore invites

Suppose the budget is a plain counting semaphore of bytes: a decoder takes its window's bytes before it starts and gives
them back after. Work is consumed in order (item 0, then 1, then 2) and decoders claim items in order. The budget has
room for two windows, and the decoders hold items 3 and 4 while the consumer waits for item 2, whose decoder is still
asking. Nothing the consumer needs can proceed, and nothing it is waiting behind will release: a deadlock built from a
reasonable-looking semaphore.

The cure is to grant memory in the order the work is consumed.

#### 4.2 Tickets: `AsyncOrderedByteBudget`

`AsyncOrderedByteBudget` grants numbered requests, **tickets** 0, 1, 2, …, strictly in ticket order, each once there is
room: the earliest ticket not yet granted always goes first, so work that is consumed in ticket order always makes
progress however the requests arrive. A worker uses it for each stream it claims:

```swift
// A worker, for each stream it claims (in increasing order)

guard stream.needsWindow else { budget.pass(stream.index); continue }
guard await budget.acquire(stream.index, bytes: stream.window) else { return }   // closed
defer { budget.release(stream.window) }
```

Every ticket is used once, by `acquire` or by `pass` (for a stream that needs nothing, or gives up; a pass may come
before its turn). A request larger than the whole capacity is granted alone, when nothing else is held, so a huge
window is slow but never impossible. The state is a few integers, two sets (passed and queued tickets), and a
`WaiterQueue` of waiters, all under one `Mutex`:

```swift
// BytesAsync (trimmed): grants the ticket whose turn it is

static func wake(_ state: borrowing Mutex<Self>) {
    while true {
        let woken: Continuation<Bool, Never>? = state.withLock { state in
            let ticket = state.nextTicket
            guard let waiter = state.waiters.removeFirst(where: { $0.ticket == ticket }) else { return nil }
            guard state.fits(waiter.bytes) else { state.waiters.append(waiter); return nil }
            state.queued.remove(ticket)
            state.take(waiter.bytes)
            return waiter.continuation
        }
        guard let woken else { return }
        woken.resume(returning: true)                  // outside the lock
    }
}
```

A release or a pass calls `wake`, which resumes waiters in ticket order until the next one does not fit. The waiter
whose turn it is waits at the head even if later, smaller requests would fit: that is the point. A small request that
overtakes a large one can starve it for as long as small requests keep coming.

<!-- viz: conc-b-budget -->
A budget of 100 MiB and five tickets (windows 60, 50, 30, 20, 40 MiB), claimed by workers in order. What is granted,
what waits, and why:

| Step | Event | Held | Next ticket | Waiting |
|---|---|---:|---:|---|
| 1 | ticket 0 acquires 60 | 60 | 1 | none |
| 2 | ticket 2 acquires 30: fits (40 free), but it is not ticket 1's turn | 60 | 1 | 2 |
| 3 | ticket 1 acquires 50: only 40 free, so it waits at the head | 60 | 1 | 1, 2 |
| 4 | ticket 0 releases 60 | 0 | 1 | 1, 2 (wake) |
| 5 | wake: ticket 1 (50) is granted, then ticket 2 (30) | 80 | 3 | none |
| 6 | ticket 3 passes (it needs no window) | 80 | 4 | none |
| 7 | ticket 4 acquires 40: only 20 free, waits | 80 | 4 | 4 |
| 8 | ticket 1 releases 50; ticket 4 is granted | 70 | 5 | none |
<!-- /viz -->
<!-- src: Bytes/Sources/BytesAsync/AsyncByteBudgets.swift (the grant rules: nextTicket, fits, passed, queued); the capacity and window sizes are made up for the illustration -->

`AsyncByteBudget` is the same machinery with tickets issued in arrival order (`acquire(bytes:)` takes the next number
itself). It suits requests with no order of their own: the windows of independent streams.

Four design points are worth naming.

- **`close()` is the cancellation.** Waits are not cancellable one at a time (section 2.5): `close()` sets a flag, takes
  every waiter out of the lock, and resumes each with `false`; every later `acquire` returns `false` at once. Releases
  still count, so tasks that held bytes return them as they unwind.
- **Misuse traps instead of hanging.** Acquiring a ticket twice, after its turn, or while it waits would make a wait
  that never ends; `checkUnused` stops each with a precondition and a message that names the ticket and the next one.
- **Out of line.** The methods run once per stream or folder, not per byte, so they are ordinary non-inlined methods on
  a final class and the state is private: a call costs nanoseconds against milliseconds of decoding.
- **`largestHeld`** records the most bytes ever granted at once, for tests that need to show the bound held.
<!-- src: Bytes/Sources/BytesAsync/AsyncByteBudgets.swift doc comments, `checkUnused`, `close`, `largestHeld`, and the "Its methods run once per request" comment -->

#### 4.3 Buffers that cycle: `AsyncSegmentBufferPool`

A stream decoded into fixed-size buffers while another task writes those buffers out has a different shape: the output
is bigger than memory should be, and the decoder reuses buffers as the consumer finishes with them. NativeRar's solid
streams and Native7z's folders and LZMA2 blocks decode with an `AsyncSegmentBufferPool`: fixed-size buffers that
numbered segments, decoded in parallel and consumed in order, **reserve** in segment order and cycle, so memory is
bounded and the earliest segment not yet consumed always holds its buffers.

```swift
// A worker, for each segment it claims (in order)

guard await pool.reserve(segment, count: min(chunks, pool.maximumReservation)) else { return }   // closed
defer { pool.finish(segment) }
for chunk in 0..<chunks {
    guard let buffer = await pool.acquire(segment) else { return }   // closed
    decode(chunk, into: pool.storage(buffer))
    publish(chunk, buffer)                       // A consumer writes it, then calls `release(buffer, segment:)`.
}
```

Two layers. `reserve` is a ticket: segments reserve strictly in order (0, 1, 2, …), each once there is room for its
whole reservation, so a later segment waits for earlier ones to reserve first. `acquire` then hands a reserved segment
its buffers one at a time, at most its reservation in use at once, and a segment waits for one of its own to be
released past that. `finish` returns the buffers a segment reserved and is not using. The buffers are made on first use
and kept: at most `capacity` of `bufferSize` bytes, whatever the stream's size.

Three rules keep this free of the deadlock of 4.1:

- **A segment that needs nothing still takes its turn** (reserve 0, finish), or later segments wait forever.
- **A segment never reserves more than the whole pool** (`maximumReservation`), so a long segment cycles its own
  buffers instead of waiting for more than exist.
- **A buffer released while its segment is decoding goes back to that segment**, not to the pool: a decoder cannot be
  starved by a later segment taking the buffer it is about to need.

The buffer itself is made outside the lock (its pages are touched only as it is filled): the lock protects counts and
indexes, never a megabyte of memory.
<!-- src: Bytes/Sources/BytesAsync/AsyncSegmentBufferPool.swift doc comment and `reserve`, `acquire`, `release`, `finish` -->

#### 4.4 The AEA and xip pools

The `.aea` and `.xip` engine does not use a segment pool; its blocks have a different lifetime. A decoded block is read
by the walker in place, and writers hold pointers into it until their files are written, so a buffer's life is governed
by reference counts, not by a consumer's position. BytesCompressionAsync's `BlockBufferPool` holds `decoders +
extraBuffers + held + walk` buffers of 16 MiB (with `extraBuffers` 8 when writers hold buffers, and 2 or 3 times the
decoders when nothing does), and the references are a `RelaxedCounters` (one allocation for any number of counters). Its
sizing is the memory policy:

| Mode | Extra buffers | Peak footprint |
|---|---|---|
| extraction (writers hold buffers) | 8 | 1,237 MiB for the `.aea`, 1,257 MiB for the `.xip` |
| verify, list (nothing holds) | 3 × decoders for an `.aea`'s segments with more than 16 decoders, else 2 × | 2,075 MiB for the `.aea`, 1,567 MiB for the `.xip` |

The table below shows why the count depends on the format: `unwrap test` of Xcode's two archives, 32 decoders.

| Extra buffers | `.aea` | `.xip` |
|---:|---:|---:|
| 32 (1 a decoder) | 1.876 s | 1.636 s |
| 64 (2) | 1.90–1.93 s | 1.546 s |
| 96 (3) | 1.76–1.79 s | 1.535 s |
| 128 (4) | 1.85 s | 1.547 s |

Three a decoder is worth about 7% to an `.aea` on 32 cores and nothing to an `.xip`, which keeps two and 0.5 GiB less.
<!-- src: NativeAEA/RESULTS.md "2026-12-30, evening: segments waiting, by the width" -->

The deeper window for readers is worth its memory because nothing else holds buffers there: the decoders can run ahead.
Extraction keeps a short window because its writers hold the buffers it would run ahead into, and `cat` keeps 2 ×
decoders because it stops early. Where the archive is unencrypted and on an internal volume, the decoders read a mapping
of it (Disk's `InputFile.mappingCanFault` is one `fstatfs`), each segment asked for whole with `madvise(MADV_WILLNEED)`
first, so no decoder keeps a read buffer; that took 190 MiB off an extraction at the speed of positioned reads. The
memory is also given back: each decoder's 16 MiB read buffer stays resident at the largest segment it has seen unless it
calls `madvise(MADV_FREE_REUSABLE)` past a 2 MiB floor after each segment (and `MADV_FREE_REUSE` before): Xcode's xip
extraction went from 1,398 MB to 1,228 MB and the `.aea` from 1,597 MB to 1,363 MB, with system time unchanged.
<!-- src: Unwrap/COMPARISONS.md "2026-12-31" (footprint extracting: 1237 MiB aea, 1257 MiB xip); NativeAEA/RESULTS.md "2026-12-30, evening: segments waiting, by the width" (2,075 and 1,567 MiB); NativeAEA/RESULTS.md "2026-12-19 peak memory" (the `MADV_WILLNEED` paragraph); NativeAEA/ARCHITECTURE.md §5 lines "Count: `decoders + extraBuffers + held + walk`" and "`extraBuffers` by reader"; the earlier sizing, NativeAEA/RESULTS.md "2026-12-05 (later)" ("Readers get a deeper window and a budget by memory": peak 1.94 → 2.99 GB, extraction keeps 8 extra buffers and 1.4–1.5 GB; budget `min(memory / 8, 100 MiB a core)` (3.1 GiB here)); "2026-11-19 (concurrency)" ("Read buffers give their pages back": xip 1398 → 1228 MB, aea 1597 → 1363 MB); LESSONS.md "Threads to structured concurrency" (MADV_FREE_REUSABLE) -->

This memory budget is also what makes the tail-ordering of section 3.4 safe. The last blocks are claimed out of order,
so blocks published ahead of the one the consumer awaits can hold every buffer decoding has left; the consumer's
declared count of buffers it holds (`consumerBuffers`) and "release a block before waiting for another" are the contract
that keeps it live. Holding more than declared hangs an indexed stream.
<!-- src: BytesCompression/Sources/BytesCompressionAsync/ParallelBlockDecoder.swift DecodedBlock doc comment ("Release a block before waiting for another one … Holding more than declared hangs an indexed stream") -->

#### 4.5 Lending a buffer across an `await`

The buffers above are class-owned and reached by index. A parallel stage called with a caller's own span is different:
the span is borrowed from the caller, is not `Sendable`, and cannot cross to another executor. The bridge is
**lending**: the caller lends the span for exactly as long as the call, and awaits the work before returning:

```swift
// BytesAsync (trimmed)

public extension RawSpan {
    @export(implementation)
    nonisolated(nonsending) func withLentBytesAsync<R, E: Error>(
        _ body: nonisolated(nonsending) (LentBytes) async throws(E) -> R
    ) async throws(E) -> R {
        // Unsafe: the pointer outlives `withUnsafeBytes`' closure. Safe: the span is borrowed for this whole
        // call, so its memory stays put while `body` (and the work it awaits) uses it.
        let buffer = withUnsafeBytes { unsafe $0 }
        return try await unsafe body(LentBytes(buffer: buffer))
    }
}
```

`LentBytes` is a `Sendable` value: child tasks of a task group the body awaits can read it, a continuation the body
awaits can hand it to a Dispatch queue. The rule that makes the `unsafe` safe is structural: the work must finish before
`body` returns, and awaiting it ensures that. The output side, `withLentFreeCapacityAsync`, lends an `OutputRawSpan`'s
free capacity, then counts as initialized the prefix `body` reports writing (a precondition bounds it by the capacity).

This is how `concurrently()` and `offloaded(to:)` can run a heavy stage on another thread over the caller's memory with
no copy, and why the lending forms have names of their own: a closure that names its error type makes a synchronous
and an `async` method of one name ambiguous in Swift 6.4, even when the closure never suspends.
<!-- src: Bytes/Sources/BytesAsync/Lending.swift (listing and doc comments); Bytes/Sources/BytesAsync/AsyncByteTransform.swift header comment; Bytes/OPTIMIZATION.md "11. Async: `BytesAsync`" ("The stage and the buffers reach the other executor through lending") -->

#### 4.6 A stream of files: `SolidStreamTable`

A **solid stream** holds many files compressed together, so it can only be decoded from start to end: a cabinet's
folder is one. One worker can decode it while others write its files, if something records which decoded chunks exist
and which files still need each one. `SolidStreamTable` is that record, over an `AsyncSegmentBufferPool`. A file is a
byte range of the stream; the worker calls `decode`, and each file's writer waits for the chunks its range overlaps:

```swift
// The worker: its segment's turn, its buffers, its memory, then a chunk at a time
await table.decode(within: budget, bytes: window, stopped: .cancelled) { output throws(ArchiveError) in
    try decoder.read(into: &output)
}
// A file's writer, for each chunk its range overlaps
switch await table.wait(for: chunk, file: file) {
case let .buffer(buffer): write(table.bytes(of: file, in: chunk, buffer)); table.release(file, through: chunk)
case let .failed(error): throw error
}
// Whatever became of the file, once
table.releaseAll(file)
```

`wait` answers with a `SolidStreamTable.Chunk`: the buffer that holds the chunk, or why the stream broke.

A chunk's buffer goes back to the pool when the last file that overlaps it has released it, so memory is bounded by the
stream's reservation whatever its size. If the stream breaks partway, the files that end before the break are whole and
the rest get the error. Once every file is done, the worker stops decoding. Progress needs writers to take files in the
table's order and tables in their segments' order, so the first unfinished file never waits behind chunks held for
later ones. `passes(of:chunkSize:reservation:maximumPasses:)` handles archives that place files over one another: files
that fit in one reservation share a pass, and a larger overlapping file waits for another pass over the stream.
<!-- src: Bytes/Sources/BytesAsync/SolidStreamTable.swift doc comments and members; used by NativeCab/Sources/NativeCab/Extraction.swift and Disk/Sources/Disk/SolidStreams.swift -->

### 5. Off the cooperative pool

Part I (["2. Dispatch and the kernel's thread pool"](#2-dispatch-and-the-kernels-thread-pool) and ["4. Executors and
isolation"](#4-executors-and-isolation)) covers the two places work can run: the cooperative pool, one thread per core,
whose threads must not block; and Dispatch's pool, whose threads grow when they block in the kernel. This section is
about choosing between them, case by case, with the measurements.

#### 5.1 `perform(on:)` and `@concurrent`

BytesAsync has two ways to move synchronous work off the calling task's executor, and the choice between them is a
cost-versus-isolation trade.

```swift
// BytesAsync
@concurrent
func perform
<T: Sendable>(_ work: @Sendable () -> T) async -> T { work() }

public nonisolated(nonsending) func perform<T: Sendable>(on queue: DispatchQueue, _ work: @escaping @Sendable () -> T) async -> T {
    await unsafe withUnsafeContinuation { continuation in
        queue.async { unsafe continuation.resume(returning: work()) }
    }
}
```

| | `@concurrent perform(_:)` | `perform(on: queue)` |
|---|---|---|
| Runs on | Swift's global concurrent executor, in the calling task | a Dispatch queue |
| Priority, task-locals | inherited (structured) | the queue's QoS |
| Thread switches | none from a nonisolated task; off and back from an actor | two per call, whatever the caller |
| The closure | non-escaping: allocates nothing | escaping: a block |
| Cooperative pool thread | occupied while the work runs | freed |
| DEFLATE level 1 in 64 KiB calls | the same time as in place | +7% |

`@concurrent` is the default for CPU work that is short between suspensions. A queue is for work that must not occupy a
cooperative thread for long (a compressor at a high level that runs for seconds), or that wants a QoS of its own.
Neither can stop a synchronous stage midway: cancellation is seen between calls, by the caller's loop.
<!-- src: Bytes/Sources/BytesAsync/Offloading.swift header comment and listings; LESSONS.md "Bytes cleanup (2026-11-19, later)" ("Offload synchronous work with a `@concurrent` function taking a non-escaping `@Sendable` closure … DEFLATE level 1 in 64 KiB calls: same time as in place, a Dispatch queue hop +7%") -->

An example of where `@concurrent` matters, from the app. With `NonisolatedNonsendingByDefault`, a service method
written `nonisolated async` and called from the main actor runs on the main actor, so its bookkeeping stays on the main
thread while its child task does the work. At launch the main thread is busy, and each expansion's end then waits about
46 ms; the tell is several independent tasks all finishing within the same millisecond. Mark methods that should never
wait for the caller's actor `@concurrent`.

<!-- src: LESSONS.md "The app against its command-line tool: launch, the main actor, cold headers (2026-12-10)" ("`nonisolated async` runs on the main actor when called from it … each expansion's end waited ~46 ms … several independent tasks all finishing within the same millisecond … `@concurrent`") -->

**Pipeline stages** can make the same choice. `AsyncByteTransform` is Bytes' `ByteTransform` (a stage that
turns input bytes into output bytes, such as a compressor) with an `async` call, and three adapters make one from any
synchronous stage:

| Adapter | Type | Where each call runs |
|---|---|---|
| `synchronously()` | `SynchronousTransform` | in place, without suspending, to compose with `async` stages |
| `concurrently()` | `ConcurrentTransform` | in a `@concurrent` function: never on the caller's actor |
| `offloaded(to:)` | `OffloadedTransform` | on a Dispatch queue: no cooperative thread is held |

The requirement is `nonisolated(nonsending)`, since it borrows the caller's spans; the adapters that move the work lend
the memory (section 4.5) and await it. `transform(_:appending:flush:)` drives a stage over an array that grows as
needed.
<!-- src: Bytes/Sources/BytesAsync/AsyncByteTransform.swift -->

#### 5.2 The parallel codecs: `concurrentPerform`, queues, and task groups

A large input can be cut into chunks that are compressed at the same time on many cores. That is pure computing: no
chunk waits for a file or a socket. The question is only whose threads do it, and there are three answers, each right
for somebody. The library has all three:

| Entry point | Who computes | When it fits |
|---|---|---|
| `compressAll(_:into:)` | Dispatch's `concurrentPerform`: its threads, and the calling thread with them | A program without tasks. The caller waits, and works meanwhile |
| `compressAll(_:into:on: queue)` | The same, started from a queue; the calling task sleeps | A program with tasks, whose pool should stay free for others |
| `compressAllConcurrently` (used within our own packages) | Child tasks of a task group, on the cooperative pool | Work that should have the caller's priority and end with it |

The third is the fastest: 0 to 7% faster than the first in benchmarks. It isn't the one we offer to everybody, because
it takes every thread of the cooperative pool for as long as the call lasts, and the program's other tasks wait
meanwhile.

Small inputs need an exception. Starting `concurrentPerform` costs 5 allocations and about 3 system calls even when
there is only one chunk, which is what a program that compresses one message at a time has. A single chunk is therefore
compressed on the calling thread, like any other function call.

The workers take chunks from a shared counter (section 3.1) and may finish in any order, but the output has to be in
the order of the input. So a worker whose result can't be delivered yet has to wait. Should it go to sleep at once, or
look a few times more, since the wait may be short? We measured both with 32 workers. Sleeping at once takes 85 system
calls for a call of 2.6 ms. Offering the core to others and looking again takes 258, and the same time.
<!-- src: BytesCompression/RESULTS.md "2026-12-20: scheduler: signal after unlock, encoder copy, parking at once" (row "deflate 1 samba 32 lanes, sync": syscalls 258/85, wall 2.63/2.62 ms) -->
<!-- src: Bytes/OPTIMIZATION.md "11. Async: `BytesAsync`" ("The parallel codecs, asynchronously" table
 and "The task group was up to 10% faster than `concurrentPerform` in the harness and 0–7% faster in the benchmarks"); BytesCompression/Sources/BytesCompression/ParallelDeflate.swift comment near line 404 ("`concurrentPerform` for it cost 5 mallocs and about 3 system calls a round"); Bytes/Sources/BytesAsync/Counting.swift `claim` doc comment (the `concurrentPerform` example) -->

Cancelling works the same way in all of them. A flag is set, which each worker reads before it takes another chunk. The
chunks under way are finished, since there is no safe place to stop in the middle of one, and the call throws. Reading
the flag once for each chunk costs nothing that a count of instructions shows.
<!-- src: BytesCompression/Sources/BytesCompressionAsync/ParallelCodecs.swift header comment (Cancellation); Bytes/OPTIMIZATION.md "11. Async: `BytesAsync`" ("Cancellation") -->

#### 5.3 `ParallelBlockDecoder`

For streams of independent blocks (an `.aea`'s segments, an `.aar`'s `pbz` blocks, a `.xip`'s pbzx blocks of xz, a plain
stream read in slices) one engine does the work: decoder tasks take a free buffer, then the next block, decode it, and
publish it; one consumer takes blocks in order. What belongs to the client (reading its file, an AEA segment's MAC,
decryption, a checksum) is a `BlockStage`, a type parameter, and everything is `@inlinable` with `@usableFromInline`
state so that the client's `ParallelBlockDecoder<ItsStage>` is specialized in the client's module: no generic dispatch
per block. Its pieces are all from this part: `forEachClaimed`-shaped claiming of blocks, the buffer pool of 4.4 with
its reference counts, a consumer that waits in a wait cancellation cannot reach (so one handler closes the pool), and
the tail ordering of 3.4. In a `.xip` extraction on this machine there are 59 tasks: the walker (the calling task), 32
decoders, 1 block producer, 24 Disk writers, and 1 content checker (an `async let`).
<!-- src: BytesCompression/Sources/BytesCompressionAsync/ParallelBlockDecoder.swift header comment; NativeAEA/ARCHITECTURE.md §9 ("During a xip extraction on this machine there are 59 tasks: the calling task (the walker), 32 decoders, 1 block producer, 24 writers, and 1 content checker (an `async let`)") -->

#### 5.4 Disk's `FileSystemLanes`

The extraction's file system calls (create, write, set attributes) block in the kernel for tens of microseconds each,
and APFS creation contends beyond a handful of threads. The writers are tasks on the cooperative pool, which they share
with the decoders, and that sharing was the cost described in 1.6. A **lane** is the answer: a drain of the lanes' job
queue on a global Dispatch queue's thread, running at the QoS of the task that started it, holding one slot of its
container's shared `VolumeSlots` pool while it runs.

```mermaid
flowchart LR
    W1["writer task A (cooperative pool)"] -->|"lanes.run(values, body): job node, continuation"| Q["lane queue: LaneJob nodes, one Mutex"]
    W2["writer task B"] --> Q
    W3["writer task C"] --> Q
    Q --> L1["lane 1: a Dispatch thread draining jobs"]
    Q --> L2["lane 2"]
    L1 -->|"openat, pwrite, fsetattrlist, close"| K[("APFS")]
    L2 --> K
    L1 -.->|"resume the writer's continuation"| W1
```

A writer prepares (and, for APFS compression, compresses) outside the lanes, then submits the kernel-bound part and
waits for the result:

- **A lane starts while fewer than `fileSystemWidth` run and the container has a slot free**, and ends when the queue is
  empty. Every running lane holds one slot of a process-wide pool per APFS container (`VolumeSlots`), shared by every
  extraction on the volume: past 64 jobs a lane hands its slot to an older extraction that waits, never a younger one.
  An extraction makes no threads of its own: Dispatch's are reused. Dispatch's pool grows while its threads block in the
  kernel, which is exactly what lanes do.
- **The pool is why several expansions at once do not collapse.** A lone Xcode archive leaves two thirds of the cores
  and most of its lanes idle, yet a second beside it on the same volume gains nothing, because APFS contends inside the
  kernel where the process cannot see it. Four Xcode archives together took 64.3 s without a shared pool and 44.7 s with
  it (38.9 s one after another), so the app also runs archives with many files in turn, and only those with few large
  files together.
  <!-- src: LESSONS.md "Many expansions at once: what the process can and can't see (2026-12-19)" -->

- **Each lane has a `WriterCore`** (its path buffer, from which work names files), kept for the next lane when it ends.
- **The first few jobs run on the caller** (`inlineJobs`, 4): a one-file extraction costs no hop to a lane and back.
  A thread per extraction makes one file 40% slower (141–145 µs against 100–104 µs); lanes through Dispatch with the
  first four jobs inline take 101–107 µs (and 119–130 µs through a lane with no inline jobs).

- **Nothing is allocated per job** (section 1.2). A lane is started with `dispatch_async_f` (Swift's
  Dispatch marks it unavailable, so the code declares it with `@_extern(c, "dispatch_async_f")` and calls it directly,
  no symbol lookup), with the lanes object as its context, so no block is copied.
- **Priority follows the submitter.** The lane's queue is `DispatchQueue.global(qos:)` with the QoS made from the
  starting task's priority (`currentQualityOfService`), so lanes started under a user-initiated expansion run at
  user-initiated QoS (section 6).
<!-- src: Disk/Sources/Disk/Lanes.swift FileSystemLanes doc comment, `submit`, `drain`, `startLane`, `dispatchAsyncF`, `inlineJobs`, `currentQualityOfService`, `handOverJobs`; Disk/Sources/Disk/VolumeSlots.swift; Disk/RESULTS.md "2026-12-05: file system lanes …" ("a thread of the extraction's own made a one-file extraction 40% slower"; 141–145 against 100–104 µs; 101–107 µs); the 119–130 µs figure is Disk/Sources/Disk/Lanes.swift's `inlineJobs` comment ("3,000 one-file extractions, release") -->

Results, Xcode 27.3 beta 2's `.aea` through the `unwrap` command, medians of five interleaved rounds on this machine:

| Extraction | Permits on pool threads | Lanes, width 6 | Lanes, width 5 (default) |
|---|---|---|---|
| APFS-compressed | 7.97 s, 33.8 s system | 7.57 s, 31.1 s | **7.50 s**, 26.8 s |
| Plain | 5.30 s, 20.9 s | 5.15 s, 21.1 s | **5.03 s**, 18.1 s |
| Quarantined | 9.22 s, 40.8 s | 8.61 s, 37.5 s | **8.50 s**, 31.9 s |

System calls fell from 1.04 M to 0.68 M. The width at which the file system saturates moved down because the
kernel's work now happens in full parallel instead of waiting for a pool thread: system time grows with every lane
(plain extraction 12.6 s at width 2, 18.0 s at 5, 36.1 s at 12), while wall time bottoms out at 4 to 5 and rises again
from 6 (plain: 6.33, 5.37, 4.95–5.03, 4.99, 5.22, 5.52, 6.04, 6.52 s at widths 2, 3, 4, 5, 6, 8, 10, 12).

<!-- viz: conc-b-width -->
Whole extractions by the number of file system lanes (the default is 5):

| Archive | 4 | 5 | 6 | 8 |
|---|---:|---:|---:|---:|
| SDK ZIP | 159 ms | 154 ms | 162 ms | 165 ms |
| SDK Apple Archive | 167 ms | 160 ms | 172 ms | 173 ms |
| SDK tar.gz | 169 ms | 160 ms | 172 ms | 170 ms |
| 7z, 296,195 items | 10.88 s | 10.34 s | 10.49 s | 10.49 s |
<!-- /viz -->
<!-- src: Disk/RESULTS.md "2026-12-30: five lanes and six passes, again" -->

Five lanes is the fastest for all four. On the much larger Xcode archive, a sweep from 2 to 12 lanes found the same
minimum near 4 to 5, with system CPU time climbing with every lane, from 12.6 s at 2 to 36.1 s at 12: past the minimum
an extra lane only adds kernel work.
<!-- src: Disk/RESULTS.md "2026-12-05: file system lanes, prepared files, quarantine at creation" (width table, "Plain" column: wall and system seconds) -->

<!-- viz: conc-b-lanes -->
Where a writer waits, with permits on pool threads and with lanes. The same four writers and two cores' worth of
decoders (a schematic of the mechanism, not a measurement):

```
Permits on pool threads:
  pool thread 1: [decode][decode][decode][decode] ...        the writer, resumed with a permit, waits for a pool thread
  pool thread 2: [decode][decode][decode][decode] ...        ... which is busy decoding: the file system idles
  file system  :  ..........  [open][pwrite]                 the kernel call starts only once a thread is free

Lanes:
  pool thread 1: [decode][decode][decode][decode] ...
  pool thread 2: [decode][decode][decode][decode] ...
  lane 1       :  [open][pwrite][fsetattr][open][pwrite]     starts at once on a Dispatch thread
  lane 2       :  [open][pwrite][fsetattr][close][open]
```
<!-- /viz -->
<!-- src: Disk/RESULTS.md "2026-12-05: file system lanes, prepared files, quarantine at creation" (both tables and the System calls line); LESSONS.md "Against xaea, second pass" ("system time grows with every lane: 15.9 s at 4, 36.1 s at 12, plain" — a different run from the Disk table's 15.8 s at 4); the schematic is illustrative -->

A fair question is why not a dedicated thread per lane, blocked on a semaphore. It is 2% faster on the compressed rows
(7.44 s against 7.60 s; 8.34 against 8.52 s quarantined; plain equal) and 40% slower for a one-file extraction, so we
use Dispatch's threads. Persistent parked lanes would trade Dispatch's four system calls per job for semaphore traps,
which is no gain either.

<!-- src: Disk/RESULTS.md "2026-12-05: file system lanes …" ("Dedicated threads (blocked on a semaphore) measured 2% faster on the compressed rows (7.44 against 7.60 s, 8.34 against 8.52 s quarantined; plain equal) but cost a one-file extraction 40%"); Disk/RESULTS.md "2026-12-11 malloc round" ("Persistent parked lanes not adopted (they trade Dispatch's 4 syscalls per job for semaphore traps)") -->

#### 5.5 The write queue, and what stays on the pool

`JobQueue` is the bounded queue between the planner (the walker, which finds files) and the writers, and its concurrency
design is a different one from the lanes' on purpose. It runs on the cooperative pool: a push waits for room, a pop for
a job, and both are tasks that give their thread back when they wait. A job and its path go into rings the queue owns
(allocated once; the job ring is not initialized up front, since initializing 16,384 slots cost about 8 M instructions
per extraction), and `tryPop` skips the lock on an atomic count of zero. The producer is woken at the low-water mark of
section 2.4.

The division is the rule of 1.6 again: everything that may take long without a system call (decoding, compressing,
waiting for a turn) is a task, and everything that blocks in the kernel is a lane job. A writer is a task that spends
most of its time suspended; the kernel's time is spent by lanes.
<!-- src: Disk/Sources/Disk/JobQueue.swift JobQueue doc comment ("initializing 16,384 slots up front cost about 8 M instructions per extraction"); Disk/RESULTS.md "2026-12-11 malloc round" ("`JobQueue.tryPop` skips the lock on an atomic count of 0"); NativeAEA/ARCHITECTURE.md §9 ("A writer blocks its thread in file-system calls; at most `fileSystemWidth` do at once" is the pre-lanes statement; superseded by Disk's lanes) -->

### 6. Priority in practice

Part I (["6. Priority, from a task to a thread"](#6-priority-from-a-task-to-a-thread)) explains how a task's priority
becomes its thread's **quality of service** (QoS), the class by which the kernel decides who runs first and on which
kind of core. It also shows that a child task inherits its parent's priority. This section is about what follows from
that for a command-line tool and an app, when somebody sits in front of them and waits.

#### 6.1 What is wrong by default

A program that doesn't mention priority gets one anyway, and in two common situations it is the wrong one. Nothing
fails. The work is only slower than it should be.

- **A command-line tool** runs its `async` `main` at the default priority, 21 (`.medium`), although somebody has typed
  the command and waits for it. The priority for that is 25 (`.userInitiated`). Every child task inherits the 21.
- **An app in the background** runs everything at background QoS, and that is also the state of an app which has just
  been started to open a file and has no window yet. Its threads get the scheduler's priority 4, on the efficiency
  cores. Extracting Xcode's `.xip` then takes minutes instead of ten seconds.

<!-- src: LESSONS.md "Threads to structured concurrency" ("An async main task runs at priority 21, not user-initiated"); Bytes/Sources/BytesAsync/Offloading.swift `withPriority` doc comment ("a command-line tool's main task (which runs at the default priority, not user-initiated) or a GUI app that may be in the background (where its work would run at background QoS, on the efficiency cores)"); Unwrap/Unwrap/LiveArchiveExpander.swift comment ("every thread at priority 4 on the efficiency cores (Xcode's xip: minutes instead of 10 s)"); the priority numbers 21 and 25 are the raw values the probe printed (probes/priority-output.txt) -->

#### 6.2 `withPriority`: escalate the calling task

A library can't know who calls it, so it can't rely on the caller's priority. What it needs is a way to say "run this at
25, or higher if we are there already". The cheapest way is to raise the task that is running, which Swift calls
**escalation**. BytesAsync has a function for it:

```swift
// BytesAsync
public nonisolated(nonsending) func withPriority
<T, E: Error>(
    _ priority: TaskPriority, operation: nonisolated(nonsending) () async throws(E) -> T
) async throws(E) -> T {
    if Task.currentPriority < priority {
        // Unsafe: the current task's handle, used only inside the closure (never stored). Safe: escalating the task
        // running this code, which is alive for the call.
        unsafe withUnsafeCurrentTask { task in unsafe task?.escalatePriority(to: priority) }
    }
    return try await operation()
}
```

The function raises the task and then calls the operation, in the same task. Child tasks that the operation starts
inherit the new priority, and the task itself gets a thread of the matching QoS after its first suspension. Since it is
the same task, its cancellation, its task-local values, and its preferred executor stay as they were, and nothing is
allocated.

Two things to know: the task keeps the raised priority after the call, since Swift can't lower one. And there are two
properties to read. `currentPriority` has the new value, `basePriority` the one the task began with.
<!-- src: Bytes/Sources/BytesAsync/Offloading.swift `withPriority` (listing and doc comment); LESSONS.md "A child task can't be raised above its parent, and other priority traps" ("Escalate the calling task instead … It's permanent for the task and never lowers one; `basePriority` keeps the old value, so test `currentPriority`") -->

#### 6.3 Why not a child task, or an unstructured task

The obvious way to write `withPriority` is another: start a child task with the priority you want
(`addTask(priority: .userInitiated)`), and wait for it. It compiles, runs, and has no effect, because a child can't rise
above its parent. A small program shows it. A task at `.medium` stands for a tool's main task, and each kind of task
prints its priorities and the class of the thread it runs on. Compare the second row with the last:

| Task | `currentPriority` | `basePriority` | Thread QoS (`qos_class_self`) |
|---|---:|---:|---|
| the parent, `.medium` | 21 | 21 | the main thread (the probe's top-level code is on the main actor) |
| group child, `addTask(priority: .userInitiated)` | **21** | 25 | **default** |
| `async let` child | 21 | 21 | default |
| unstructured `Task(priority: .userInitiated)` | 25 | 25 | the main thread |
| the parent, after `escalatePriority(to: .userInitiated)` | 25 | 21 | the main thread |
| group child started after the escalation | **25** | 21 | **user-initiated** |

The child in the second row was asked to run at 25, says so in `basePriority`, and runs at 21 on a thread of the default
class. So does everything that it starts. The child in the last row got no priority at all, and runs at 25 because its
parent had been raised. To see this in a program of your own, take a `sample` of it: each thread of the pool is listed
with a queue's name, and for user-initiated work that is `com.apple.root.user-initiated-qos.cooperative`.

How much it changes depends on the program. An app's user-initiated threads get the scheduler's priority 37 instead of 31.
A tool started from a shell stays at 31 for every class above utility ([section 1.4 of Part
I](#14-qos-classes-and-the-priorities-they-map-to)).
<!-- src: ~/Scratch/docs-conc-disk.noindex/conc-b/probes/priority.swift and priority-output.txt (the table's rows are that program's output; the thread QoS of the parent and of the unstructured task is the main thread's userInteractive 33 because the task's first job ran there; raw values: TaskPriority.medium 21, .userInitiated 25); LESSONS.md "A child task can't be raised above its parent …" ("`group.addTask(priority: .userInitiated)` under a `.medium` task runs at `.medium` … threads run at default QoS (priority 31, not 37)") -->

An unstructured task, `Task(priority:)`, does run at its priority, as the fourth row shows. But it is a new task,
outside the tree. Cancelling the caller doesn't cancel it unless you pass that on by hand, and it forgets which executor
the caller preferred. Raising the calling task changes the priority and nothing else.

<!-- src: Unwrap/RESULTS.md "2026-12-11, final: the tool against the app, priority, and the Xcode 27.3 RC" ("The concurrency review" bullets; the new tests' names); LESSONS.md "A child task can't be raised …" ("An unstructured `Task(priority:)` does run at its priority, but drops the caller's task executor preference … and needs cancellation forwarded") -->

When you check priorities yourself, two sources mislead:

- **`qos_class_self()`** says which class was asked for, not which one applies. When a `.medium` task waits for a
  `.utility` task, Swift raises the second, and its `currentPriority` says so, while this function still says utility.
- **`ps -M`** lists sleeping threads of the pool with the priority of the work they did last.
<!-- src: LESSONS.md "A child task can't be raised …" (bullets "A task's thread QoS doesn't follow escalation by a waiter" and "`ps -M` priorities lie about pools") -->

#### 6.4 The tools' main task, and the app

A command-line tool is the one program that knows its caller: a person who typed a command. So it can set the priority
where the work begins, in a new task, and the two drawbacks of a new task don't matter there. There is one task to
cancel, and nobody has chosen an executor yet:

```swift
// The command-line tools' shared runner (trimmed)
let task = Task(priority: .userInitiated, operation: work)
onInterrupt { task.cancel() }                     // Ctrl-C cancels it; a second exits at once
let status = await task.value
await cleanup()
```

Everything that this task starts inherits its priority, and Ctrl-C cancels it. In the app, Unwrap, an extraction can
begin anywhere: with a click, when a file is opened from the Finder, or while the app is in the background. There the
work is wrapped in `withPriority(.userInitiated)`, which changes nothing in the first case and raises the task in the
last.

What is the priority worth? The figure compares the tool, with its work in a child task and in a task of its own, and
the app, on an archive of Xcode.
<!-- src: NativeArchives/Sources/ArchiveCommandLine/CommandLine.swift run(_:then:); Unwrap/Unwrap/LiveArchiveExpander.swift -->

<!-- viz: conc-b-priority -->
Xcode 27.3 RC's `.aea`, tool against app, on the M3 Ultra (load average 7–15, times good to about 5%):

| Build | Seconds | Thread priority of decoders and writers |
|---|---:|---|
| `unwrap`, work in a group child given a priority | 11.2–11.7 | 31 (default QoS) |
| `unwrap`, work in `Task(priority: .userInitiated)` | 10.9–11.0 | 31 (user-initiated QoS, from a shell) |
| the app, every setting at its defaults | 10.33–10.81 | 37 |
| the app, with its saved "don't quarantine" choice | 9.4–10.0 | 37 |
<!-- /viz -->
<!-- src: Unwrap/RESULTS.md "2026-12-11, final: the tool against the app, priority, and the Xcode 27.3 RC" (11.2–11.7 against 9.4–10.0 s; "Worth ~0.3 s on the `.aea` (10.9–11.0 s)"; "the app takes 1.2–1.5 s longer: 10.33–10.81 s" with every setting at its default; priority 31 against 37); LESSONS.md "A child task can't be raised …" -->

The priority is worth about 0.3 s of 11, on a machine that had other work to do. The largest step, in the last row, has
another cause: that app was set not to mark extracted files as downloaded (**quarantine**), which saves a system call
for each of 167,552 items. With equal settings the tool still takes about 0.7 s longer than the app for the same CPU
time, and we don't know why.

<!-- src: LESSONS.md "A child task can't be raised …" ("Raising the priority was worth ~0.3 s of the tool's ~1.6 s gap on the `.aea` … With both at their defaults the tool still takes ~0.7 s (6%) longer on both Xcode archives, for the same CPU time"); Unwrap/RESULTS.md "2026-12-11, final" ("What's left … Unexplained; left") -->

#### 6.5 A queue a waiter cannot lift

When an extraction fails, its half-written folder has to go, and removing 100,000 files takes a while. Nobody waits for
that, usually, so Disk does it on a Dispatch queue with the low class `.utility`, outside the cooperative pool, since it
blocks in the kernel. But sometimes somebody does wait: after Ctrl-C the tool must not end before the folder is gone.
Then the removal still runs at a low priority, 20, behind everything else.

If the removal were a task, waiting for it would raise it. A queue is different. The waiting task sleeps on a
continuation, and nothing tells the system which queue will resume that: **a waiter can't raise a Dispatch queue through
a continuation**. What does raise it is a block put into the same queue with a higher class and the flag `.enforceQoS`.
The queue runs its blocks in order, so the system raises everything before that block too, the running one included. The
block itself can be empty:

```swift
// Disk: Removal.wait() (trimmed)

let qos = DispatchQoS(qosClass: FileSystemLanes.currentQualityOfService, relativePriority: 0)
let aboveUtility = switch qos.qosClass { case .default, .userInitiated, .userInteractive: true; default: false }
if aboveUtility {
    Self.queue.async(qos: qos, flags: .enforceQoS) {}          // raises the queue until it has run
}
await finished.value                                           // an `AsyncEvent<Void>` set when the tree is gone
```

A removal that runs at priority 20 goes to 31 as soon as somebody waits for it. So its priority follows whoever waits,
not whoever started it, as it would with tasks.
<!-- src: Disk/Sources/Disk/Staging.swift `Removal.wait()` (comment: "a removal measured at thread priority 20 went to 31: Unwrap/RESULTS.md, 2026-12-11, \"priority\""); LESSONS.md "A child task can't be raised …" ("A waiter can't lift a Dispatch queue through a continuation … `queue.async(qos: waitersQoS, flags: .enforceQoS) {}` behind it raises the queue, the running block included (20 → 31)") -->

The first line of the listing is needed wherever tasks hand work to Dispatch: it translates the current task's priority
into a class for the queue. The lanes of section 5.4 begin with the same line, so that the threads which write files
have the priority of the extraction they write for.
<!-- src: Disk/Sources/Disk/Lanes.swift `currentQualityOfService` -->

### 7. Case studies

#### 7.1 Xcode's `.xip` and `.aea`, end to end

Xcode's releases are the stress test for everything above: a 2.05 GB `.xip` that expands to 10.35 GB in 167,193 items,
and a 10.43 GB `.aea` (Apple's encrypted archive) of 167,552 items. The pipeline, as the tasks of one extraction:

1. **Open** (the caller, synchronous, under 10 ms): header, table of contents, signature chain, keys.
2. **Decode** (up to 32 decoder tasks, plus a producer): blocks claimed in order, decoded into 16 MiB pool buffers,
   published for the consumer. Each decoder takes a free buffer first, then the next block.
3. **Walk** (the calling task): one walker parses the cpio or Apple Archive stream in place; each file's contents are
   pointers into decoded blocks, never copied. A job holds a reference to its blocks, released once the file is written.
4. **Write** (24 writer tasks, then at most 5 lanes): writers prepare and, for APFS compression, compress; the lanes run
   the kernel calls.
5. **Finish**: hard links, then symbolic links, then directory metadata, on `passWidth` workers (6 here: the cores of
   one cluster, where the lanes stay at 5) that claim items spread across the list, so neighbouring hard links to one
   file or folder don't land on different workers at once (section 3.2).
<!-- src: NativeAEA/XIP-REPORT.md "Results" (2.05 GB in, 10.35 GB out, 167,193 items) and "The pipeline"; Unwrap/RESULTS.md "2026-12-11, final" (167,552 items, 10.43 GB, `.aea`); NativeAEA/ARCHITECTURE.md §9 (tasks) and §2; Disk/RESULTS.md "2026-12-05: file system lanes" (width 5) -->

<!-- viz: conc-b-aea-pipeline -->
The stages over time for one Xcode extraction, as a schematic of who waits on whom (not to scale):

```
open      |#|
decoders  | ##########################################| (32 tasks; each waits for a free buffer when the pool is full)
walker    |   ----------- waits for the next decoded block, parses, queues jobs ------------|
writers   |      ########################### compress, then submit a lane job ###########|  (24 tasks)
lanes     |         ================ openat / pwrite / fsetattrlist / close ===============|  (at most 5)
links     |                                                                                  ###|
```

<!-- web -->In the figure, blocks flow from the archive<!-- /web --><!-- book: Blocks flow from the archive --> through the decoders into 16 MiB buffers, the walker parses them in place and
sends a job per file to the writers, the writers submit to the lanes (five at most), and buffers flow back to the pool
as writers finish their files; hard and symbolic links and directories come after the writers.

Who waits on whom: the walker waits for a decoded block; decoders wait for a free pool buffer; buffers return when
writers have finished their files; writers wait for the lanes. In a breakdown of a 9.87 s `.xip` extraction with
writers on pool threads, the walk took 6.58 s, 5.36 s of it waiting for decoded blocks held by writers, and the hard
links after it took 2.59 s. The bound is the file system.

<!-- /viz -->
<!-- src: NativeAEA/XIP-REPORT.md "Where the time goes now, and what didn't help" (9.87 s extraction; walk 6.58 s, 5.36 s waiting; hard links 2.59 s, 26,062 `linkat`s); that report predates the lanes; the diagram is a schematic -->

How much the lanes are worth shows best on the `.aea` when nothing else differs: the same code with writers holding a
permit on the pool's own threads, and with lanes. The runs alternate, with the archive in memory.

| Xcode 27.3 beta 2 `.aea` | Pool-thread writers | Lanes |
|---|---:|---:|
| Extract, APFS-compressed | 7.97 s | 7.50 s |
| Extract, plain | 5.30 s | 5.03 s |
| Verify, MACs and checksums | 2.04 s | 1.87 s |

<!-- src: NativeAEA/RESULTS.md "2026-12-05 (later): faster than xaea everywhere; lanes, the tail, MAC-only verification" (before 7.97, 5.30, 2.04; now 7.50, 5.03, 1.87) -->

Today's Unwrap and `unwrap` on the release candidate's archives:

| Xcode 27.3 RC | Unwrap (app), until it quits | `unwrap` | Apple's tool |
|---|---:|---:|---:|
| `.xip` | 11.3 s | 11.1 s | `xip --expand` 50.0 s |
| `.aea` | 9.9 s | 8.8 s | `aa extract` 42.9 s |
| `.aea`, verify only | | 1.76 s | |

Another `.aea` tool, `xaea`, extracts this `.aea` in 7.3 s, faster than `unwrap`, with 4.9 GB of memory against 1.2, and
without dates or attributes.
<!-- src: Unwrap/RESULTS.md "2026-12-31: 1.6.0's app" (.xip 9.9 (11.3), .aea 8.5 (9.9)); Unwrap/COMPARISONS.md "2026-12-31" (11.140, 8.814; xip 50.049; aa 42.923; xaea 7.262, 4932 MiB against 1237); ~/Code/Unwrap/README.md "Xcode"; NativeAEA/RESULTS.md "2026-12-30, evening" (`.aea` 1.760 s) -->

The pipeline's parts map to the sections of this part one to one: the decoders are section 3's claimed workers under
section 4's pool, the writers wait on section 2's queue and lanes, one handler closes it all, and priority is section 6.
What the pipeline does not use is as informative: no actor, no custom executor, no per-item task, and no thread of its
own.

#### 7.2 NativeAEA: from threads to structured concurrency

The alternative to NativeAEA's design is a pipeline of threads: `NSCondition`s, `DispatchGroup`s,
`DispatchSemaphore`s, `concurrentPerform` loops, and `Task.detached`. One task tree per operation does the same work.
The two, interleaved on an idle machine, three rounds, medians:

| Archive and mode | Wall, threads → tasks | Instructions (G) | Peak footprint (MB) |
|---|---|---|---|
| xip, verify | 2.11 → 2.11 s | 428.5 → 427.7 | 950 → 815 |
| xip, extract | 10.30 → 10.01 s | 1373.6 → 1373.7 | 1449 → 1213 |
| aea, verify | 2.67 → 2.74 s | 484.8 → 484.8 | 1095 → 1077 |
| aea, extract | 9.39 → 9.64 s | 1021.1 → 1023.2 | 1627 → 1359 |

The time and the instruction counts are the same. What moves is memory (190 to 270 MB less, from the read buffers
giving their pages back and encoders made on first use) and structure: every operation is one task tree with one
cancellation handler, and cancelling the caller throws `AEAError.cancelled` with every pool buffer released. Three
results are worth knowing:

- The pipeline runs as tasks with **no starvation** (32 CPU-bound decoders beside the walker): yielding and priorities
  measure no different (section 1.6).
- `nonisolated(nonsending)` on every internal function takes 21,374 `swift_task_switch` calls to 1,481 (section 1.5).
- Decoding segment 0 inline to look for a `pbz` stream costs 0.15 s on every `.aea` (31 decoders idle meanwhile), so
  the decoders start at once, and the consumer's `prepare()` looks at segment 0 when it is published.

Tasks do change one thing: stacks. Cooperative threads have 512 KiB where a thread of your own can have 1 MiB or more,
so the decoders' and writers' large state is in allocated storage (codecs, read buffers, scratch), and the largest
stack values are path buffers of `PATH_MAX`.

<!-- src: NativeAEA/RESULTS.md "2026-11-19 (concurrency): structured Swift concurrency, and 190–270 MB less memory" (table, bullets, "Decoding segment 0 inline to look for `pbz` cost 0.15 s"); NativeAEA/ARCHITECTURE.md §9 ("Stacks: cooperative threads have 512 KiB (the old threads had 1 MiB)") -->

#### 7.3 NativeZip, Native7z, NativeRar: worker pools of different shapes

The format packages use the same primitives, and each shows a different point of the design space.

**NativeZip: independent entries.** A ZIP's entries decode independently, so verification and extraction are claimed
workers with a decoder each. Verification of 2,000 small files runs at 4.8 ms against 15 ms serial in the benchmark,
and the lessons of section 1.1 came from it: worker counts that followed the work (`min(maxConcurrency, entries with
data, 1 + MiB decoded)`) cut its mallocs from 265 to 169, and a throwing discarding group saved ten more than the
non-throwing one.
<!-- src: NativeZipArchive/Benchmarks/RESULTS.md (the row "Verify 2,000 small files (parallel, 32 workers) | 4.8 ms (vs 15 ms serial)"; "2026-12-11 malloc round, batch 2: verify by the work"); LESSONS.md "Mallocs and system calls toward zero" (ZIP Verify 265 → 169); Bytes/Sources/BytesAsync/WorkerLoops.swift comment (ten more mallocs) -->

**Native7z: folders in parallel.** A 7z folder is a solid unit, so parallelism is across folders, plus LZMA2 blocks
within a folder, with the budgets of section 4 bounding the windows: `AsyncSegmentBufferPool` for the cycled buffers,
`AsyncOrderedByteBudget` for the decoder windows. The writers are Disk's. Verify of copy-coded folders sized its workers
by the work: 22 workers became `1 + MiB`, about 6, for 5 MB.
<!-- src: PACKAGES.md / AGENTS.md Repository table ("Native7z … folders in parallel through Disk"); Bytes/Sources/BytesAsync/AsyncSegmentBufferPool.swift doc comment ("Native7z's folders and LZMA2 blocks"); Native7z/RESULTS.md (line "Verify-copy and lzma2-nonsolid: 22 workers → 1 + their MiB, about 6, for 5 MB") -->

One large file in a 7z archive shows how ordering can undo parallelism. The file is cut into runs that decode in
parallel, but one writer takes their chunks in file order, and each run may hold only a few chunks. A run of 32 chunks
stopped after its first 6 until the writer reached it, so the runs decoded one after another. When a run does not fit,
the writer now takes whichever chunk is ready and writes it at its own offset, joining the chunks' CRC-32s at the end.
The table shows a 2 GB and a 4 GB file packed with 7-Zip's own settings.

| Archive | In file order | Any order | `7zz x` |
|---|---:|---:|---:|
| 2 GB file | 6.59 s, 775 MiB | 1.06 s, 638 MiB | 1.16 s, 2,638 MiB |
| 4 GB file | 12.34 s, 1,363 MiB | 1.61 s, 1,167 MiB | 1.77 s, 4,458 MiB |

Order costs nothing when runs fit in what a decoder may hold, and writing out of order then only makes APFS work harder
(a 4.8 GB file in short runs took a median of 0.88 to 1.15 s out of order, 0.76 to 0.93 in order), so a file is written
in any order only if one of its runs does not fit.
<!-- src: Native7z/RESULTS.md "2026-12-31: one large file, written in any order" (table and "Later the same day"); Disk/RESULTS.md "2026-12-31: files written in any order" -->

**NativeRar: one thread per stream.** RAR5 volumes' solid streams are serial, so the parallelism is across streams, each
claimed by a worker with its decoder, through the same budgets. Against unrar's own multithreaded test mode, on a solid
archive of VTK's sources unrar takes 1.11 s and NativeRar 0.86 s; on an archive of flac files 0.62 s against 0.42 s
(M3 Ultra).

<!-- src: LESSONS.md "RAR5 multithreading: measured, reviewed, and declined (2026-12-10)" ("unrar's multithreaded `t` took 1.11 s on VTK and 0.62 s on DEF CON flac; NativeRar took 0.86 s and 0.42 s (one thread per stream, streams in parallel)"); AGENTS.md Repository table (NativeRar) -->

#### 7.4 RAR5 multithreading, measured and declined

A single large solid RAR5 stream is the case where the structure above does not apply, and it is a short lesson in
measuring before designing. The idea is to split decoding into two phases: parse blocks into match sequences
(parallelizable), then apply them to the window (serial). A probe on the VTK archive's blocks measures the two:

| Phase | Time |
|---|---|
| decode blocks into sequences (parallelizable) | 0.76 s |
| apply the sequences (serial) | 0.56–0.6 s |
| the existing fused decoder, both at once | 0.86 s |

The serial part is slow because matches reach 1 to 32 MB back, and a window that size is cache misses that the fused
loop hides behind Huffman work. Counting what the second phase also does (copying out, border checks, filters), the
best case is about 1.3 times faster for about 55% more CPU, well short of the 1.6 to 2 times the two phases alone
suggest. And exact speculation is a second decoder: a token design must follow six exactness rules before it matches
the fused loop on crafted input. So NativeRar decodes one stream on one thread. What is worth overlapping for a single
large BLAKE2sp-hashed file is the hash (1.29 s for 1.7 GB, 4-lane NEON); the CRC-32 (hardware) takes 0.025 s.

<!-- src: LESSONS.md "RAR5 multithreading: measured, reviewed, and declined (2026-12-10)" (all numbers in the table and the paragraph: A 0.76 s, B 0.56–0.6 s, fused 0.86 s, ~1.3× for ~55% more CPU, six exactness rules, a real bug in the fused loop, CRC-32 0.025 s for 1.7 GB, BLAKE2sp 1.29 s); the table's third row is the same lesson's "Against the fused decoder's 0.86 s" -->

The rule it adds to section 1 is about measuring: split the work before designing, time each part, and compare with the
reference tool's own parallel mode before building one.

#### 7.5 SocketStream: a transport with no hops

SocketStream moves MQTT over sockets with an experimental toolchain's socket I/O, compressed and encrypted through Bytes
pipelines. It is the opposite end from the archive pipelines: few tasks, a lot of tiny suspensions. The question is
whether the I/O path hops between executors. Counted with lldb breakpoints and recorded with Instruments' Swift
Concurrency template, on one 64-byte-packet connection of 20,000 packets:

| What | Count |
|---|---|
| socket reads and writes | 22 |
| `swift_task_switch` as plain `nonisolated` async | 85 (2.5 per socket operation) |
| `swift_task_switch` as `nonisolated(nonsending)` | 55 (0.9 per operation) |
| jobs run by the executors | 14–16 |
| thread switches recorded by Instruments | 6 (all from `main` setting up) |

There are no hops to remove: each sender and receiver task runs on exactly one thread, and a suspended read or write is
resumed on the event loop's thread directly. What `nonisolated(nonsending)` removes are checks that find nothing to do.
Suspensions follow socket waits, not packets: continuation waits grow from 50 to 167 for four times the packets, each
one a socket that was not ready, with 4 to 8 µs from becoming runnable to running.

<!-- src: SocketStream/RESULTS.md "Concurrency: no hops, and no executor checks on the I/O path" (the table and bullets) and "Measured with Instruments (2026-11-09)" (table: 1 connection, 20,000 packets: tasks 5, runs 62, thread switches 6, continuation waits 50, wait before running median 7.9 µs, p90 12.2; 80,000: 167 waits; "From being made runnable to running takes a median of 4–8 µs"); "13.6 to 14.6 M packets/s" -->

### 8. Testing concurrent code

A test of concurrent code can pass a hundred times alone and fail when all tests run together. Then the code is blamed,
or the test is given more time, and neither helps, because the cause is how the test waits. This section has two
rules for such tests, and between them the mechanism that makes the second necessary.

#### 8.1 No real-time delays

Suppose a test has to check what happens when one job waits for another. It starts the first and holds it, starts the
second, and then needs to know that the second has begun to wait. The obvious test sleeps for 20 ms and assumes so. On
a busy machine 20 ms may be too short, and then the test checks something else without saying so. On an idle one it is
20 ms wasted, in every such test.

Our tests never sleep. The library tells them instead: the types that wait have a **hook**, a closure that is `nil` in
normal use and is called at the moment when a task has been put into the list of waiters. The test passes a hook that
opens a gate, and waits for the gate. Take the call of the hook out of the library, and such a test hangs, which
shows that it really waits for that moment.

<!-- src: LESSONS.md "Mallocs and system calls toward zero" ("Tests without delays": `onJobWait`, `observer`, "Removing the call made the gated test hang, proving the old 20 ms delays raced a wait"); AGENTS.md "Tests" -->

A test that waits for a signal hangs when a mistake keeps the signal from coming, so something has to end it. It is
tempting to give the test a timer of its own. But that is a guess about time again: a timer of 3 s in one of our tests
went off in full runs in which the work it watched got its turn 3.1 to 8.3 s late. Leave it to the test framework's time
limit, which is generous and cancels the test, and make sure that the test's own waits end when they are cancelled.

<!-- src: LESSONS.md "Async tests behind a full run's backlog (2026-12-11)" ("A watchdog with a wall-clock deadline is a timing assumption: Disk's 3 s "rescue" … fired when the replacement got its turn 3.1–8.3 s late in a full run, 20 s late under a 20 s hog"); "Mallocs and system calls toward zero" (a test-side wait must honour cancellation) -->

#### 8.2 Why a full run's backlog breaks time limits

A test that takes 2 s alone can fail in a full run with "Time limit was exceeded: 60 s". Nothing in it is slow. It waits
in the wrong queue.

Swift Testing runs tests as tasks on the cooperative pool, hundreds at the same time. Most tests are ordinary functions
that compute, and each holds its thread until it is done. In a full run of a debug build that fills every thread of the
pool for minutes. Now an `async` test starts, suspends for a moment, and is woken. Its job goes to the end of the pool's
queue, behind all the tests that were there before it. Meanwhile the clock of its time limit runs.

So what counts is whether the pool's *threads* are taken, not whether the machine is busy. We have tried both. 48
processes that do nothing but compute change nothing. 48 tasks that hold their threads (the small program of [section
7.5 in Part I](#75-how-to-see-it)) make the test fail every time.

<!-- src: LESSONS.md "Async tests behind a full run's backlog (2026-12-11)" (first and second bullets: "sample'd at 67 s", "2 s alone, "Time limit was exceeded: 60 s" in the run", "CPU load from other processes (48 `yes`) changed nothing; pool occupancy did", "a pool hog … `usleep` in 48 child tasks") -->

This is Part I's ["7. What goes wrong, and how to see it"](#7-what-goes-wrong-and-how-to-see-it) at the scale of a test
suite: the pool is starved. Before you blame the pool, make sure that it isn't a real hang. Take a `sample` of the
process while the test waits. If there is work in a queue that no thread gets to, the pool is starved. If every thread
sleeps and no queue holds anything, a wake-up was lost, and the mistake is in the code.
<!-- src: LESSONS.md "Async tests behind a full run's backlog" (last bullet: "To tell a hang from slowness: … threads idle in waits with work queued elsewhere is starvation; threads idle with nothing queued is a lost wake-up") -->

#### 8.3 The `.ownThreads` executor

If the trouble is the shared pool, the cure is not to share it. A task can prefer an executor of its own (a **task
executor**, [section 4.5 of Part I](#45-task-executors-and-executor-preference)), and its children inherit the
preference. Our test library has a trait that runs a test that way, on a few threads that no other test uses, and
watches its time limit there too:

```swift
// BytesTesting

@Test(.ownThreads(timeLimit: .minutes(1))) func stopWakesAWaitingConsumer() async throws { … }
```

Everything that the test does in its own tree of tasks stays on those threads: children of a task group, `async let`,
and continuations, whoever resumes them. Two things leave, and it is worth knowing them for any task executor:

- **An unstructured `Task { }`** doesn't inherit the preference. It has to name the executor itself.
- **`Task.sleep`** wakes up through the shared pool, whatever the task prefers. With the pool full, a sleep of 5 ms took
  73.5 s. A timer on a Dispatch queue of its own that resumes a continuation took 6 ms, so the trait measures its limit
  with that.

The limit has a weakness: its timer runs on the threads that it watches. A test that blocks all of them at once also
blocks the timer, so give such a test one thread more than it can block.

<!-- src: Bytes/Sources/BytesTesting/OwnThreads.swift header comment and `ownThreads(_:timeLimit: Duration)`; LESSONS.md "Async tests behind a full run's backlog" (Task.sleep bullet: "5 ms took 73.5 s … a continuation resumed from a private serial queue's `asyncAfter` took 6 ms … failed 22 tests") -->

The two rules belong together. A test that puts its thread to sleep (`usleep`) keeps the thread, so it never has to ask
for one. A test that waits for a signal gives its thread up, and then it is in that queue. So give a test threads of its
own in the same change in which you take out its sleeps.

<!-- src: LESSONS.md "Mallocs and system calls toward zero" ("Replacing sleeps with signals moves async tests into the full run's backlog: add `.ownThreads(timeLimit:)` in the same change … it ran 30 s under the backlog") ; AGENTS.md "Tests" -->

## Glossary

Each term is bold where the text first defines it; this list collects them alphabetically. Terms about the CPU are in
[FOUNDATIONS.md's glossary](FOUNDATIONS.md#glossary), the Bytes APIs and codecs in [OPTIMIZATION.md's
glossary](OPTIMIZATION.md#glossary), and the file system in [APFS.md's glossary](../Disk/APFS.md#glossary).

- **App Nap**: the system state in which a GUI app with no frontmost window runs its threads at background QoS.
- **async frame**: the memory holding an async function's locals across suspensions, taken from the task's allocator.
- **basePriority / currentPriority**: the priority a task was created with, and the one it runs at now (possibly
  escalated).
- **block**: a closure submitted to a Dispatch queue.
- **cancellation**: a cooperative flag on a task and its children that code must check or be woken by a handler.
- **check (executor)**: a `swift_task_switch` that finds the task already on the right executor and returns.
- **core level**: cores of one kind, as `SystemResources` describes them: how many, how many share an L2 cache, and how
  fast they are relative to the fastest.

- **concurrentPerform**: Dispatch's parallel `for`: runs iterations on up to one thread per core and blocks the caller
  until all finish.
- **async function**: a function that may stop at an `await`, give up its thread, and continue later.
- **context switch**: the kernel taking a core from one thread and giving it to another; its cost is the switch plus the
  cold caches the next thread finds.
- **continuation**: the object a task suspends on when what it waits for is not another async function; `resume` makes
  the task runnable.
- **cooperative pool**: the Swift runtime's fixed set of threads, one per core, that run tasks with no other executor;
  it never grows for blocked threads.
- **default actor**: the runtime's implementation of an actor: a job queue plus a scheduled flag, drained by whatever
  pool thread picks it up.
- **discarding task group**: a task group that keeps no results, for children that return nothing.
- **efficiency core (E core)**: a narrower, slower, much lower-power core; the M3 Ultra has 8, the M1 Max 2;
  background-QoS threads run only on these.
- **escalation**: raising a running task's priority, by a higher-priority waiter or by `escalatePriority(to:)`
  (SE-0462).
- **executor**: whatever runs jobs: a pool, the main thread, an actor's queue, a Dispatch queue, a task executor.
- **global concurrent executor**: the executor of tasks with no other: the cooperative pool.
- **global queue**: one of the system's concurrent Dispatch queues, one per QoS class (`com.apple.root.<qos>-qos`).
- **Grand Central Dispatch (GCD)**: the system's thread pool API (`Dispatch`, libdispatch): queues of blocks over the
  kernel's workqueue.
- **hop**: a `swift_task_switch` that enqueues a job on another executor and gives up the current thread.
- **job**: the unit an executor schedules: a task's piece between two suspension points, with the task's priority.
- **kernel workqueue**: the kernel mechanism (`pthread_workqueue`) that decides how many threads run for libdispatch's
  queues and starts them at the right QoS.
- **lane**: a drain of Disk's file system job queue on a global Dispatch queue's thread, running kernel-bound work
  (create, write, set attributes) outside Swift's cooperative pool, at the QoS of the task that started it, holding one
  slot of its container's shared `VolumeSlots` pool while it runs.
- **lend**: to give a task or queue a borrowed span as a `Sendable` value for exactly the length of an awaited call
  (`withLentBytesAsync`), so the work finishes before the borrow ends.
- **Mach thread**: XNU's own name for a thread; a POSIX thread (`pthread`) is a Mach thread plus libc bookkeeping.
- **main actor**: the global actor whose executor is the main thread; code isolated to it runs there.
- **measure before adding an executor**: the rule that CPU-bound tasks sharing the cooperative pool are left alone until
  a measurement shows starvation (32 decoders beside the walker measured none).
- **overcommit queue**: a queue the system may give more threads than there are cores (every serial queue); the root of
  thread explosion.
- **override**: a temporary raise of a queue's running block to a higher QoS because a higher-QoS block waits behind it.
- **partial function**: one of the pieces the compiler cuts an async function into at its suspension points.
- **performance core (P core)**: a wide, fast Apple silicon core; the M3 Ultra has 24, the M1 Max 8.
- **priority inversion**: high-priority work waiting for something a low-priority piece of work holds, while that work
  cannot get a core.
- **QoS propagation**: a block's QoS being derived from the submitting thread's, unless the queue has its own.
- **quality-of-service class (QoS class)**: one of user-interactive, user-initiated, default, utility, background; a
  thread's statement of how much the user cares, which sets its priority and the cores it may use.
- **queue**: an ordered list of blocks waiting to run, with rules for running them; not a thread.
- **reentrancy**: that an actor's state may change across an `await` in its own method, because other jobs run while it
  is suspended.
- **reserve**: to take a segment's turn and room for its whole set of buffers in an `AsyncSegmentBufferPool`, in segment
  order.
- **resume function**: the partial function that runs after an `await`.
- **scheduler**: the kernel code that picks, per core, which runnable thread runs next.
- **scheduling priority**: the integer (0 to 127) the scheduler compares; timeshare threads carry a QoS-derived base
  minus a usage penalty.
- **serial executor**: an executor that runs one job at a time, in order; an actor's executor.
- **serial queue**: a Dispatch queue that runs one block at a time, in submission order.
- **slab**: a piece of memory a task's allocator takes with `malloc` and carves async frames from.
- **solid stream**: many files compressed as one stream, which can only be decoded from start to end.

- **structured concurrency**: tasks whose lifetime nests in the scope that made them, so the parent can wait for,
  cancel, and hear from its children (SE-0304).
- **swift_task_switch**: the runtime call at an async function's entry and after calls that might change executor; a
  check when nothing moves, a hop when the task moves.
- **task**: the runtime's heap record of one asynchronous computation: priority, status, task-locals, and its async
  frames; not a thread.
- **task allocator**: a per-task bump allocator, stack-like, from which a task's async frames are taken.
- **task executor**: an executor a task and its child tasks may prefer for their nonisolated work (SE-0417).
- **task group**: a scope in which `addTask` starts child tasks whose results the parent collects.
- **task priority**: the priority field of a task (`TaskPriority`: 25, 21, 17, 9 for high, medium, low, background).
- **task-local**: a value bound for a block's dynamic extent that the task and its child tasks can read.
- **Task.immediate**: an unstructured task that starts running at once on the creating thread until its first
  suspension.
- **thread**: the kernel's unit of scheduling: saved registers, a stack, a priority, and accounting.
- **thread explosion**: blocking in blocks on many queues until the system has made hundreds of threads, all contending
  for the cores.
- **ticket**: a number granted a byte budget's room strictly in order (0, 1, 2, …), so work consumed in that order
  always makes progress; used once, by `acquire` or `pass`.
- **timeshare band**: the range of scheduling priorities where ordinary threads live and where usage lowers a thread's
  number.
- **unstructured task**: a task made with `Task { }`: no scope, not cancelled with its creator, inherits actor,
  priority, and task-locals.
- **workqueue thread**: a thread the kernel workqueue manages; it parks in `__workq_kernreturn` when idle and keeps the
  priority of its last work.

## Further reading

- [The Swift Programming Language:
  Concurrency](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/concurrency/).
- Swift Evolution: [SE-0296
  async/await](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0296-async-await.md), [SE-0304
  structured
  concurrency](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0304-structured-concurrency.md),
  [SE-0306 actors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0306-actors.md), [SE-0417 task
  executor
  preference](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0417-task-executor-preference.md).
- [Apple: Dispatch](https://developer.apple.com/documentation/dispatch).
- [Inside Unwrap](../Unwrap/UNWRAP.md), the app and tool built on all of this, and [APFS.md](../Disk/APFS.md), the file
  system underneath.
