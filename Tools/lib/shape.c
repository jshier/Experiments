// shape PERIOD_MS PROGRAM ARGS…: the program's output goes where this one's does; a line a period on descriptor 3:
// milliseconds, cores busy in user code and in the kernel, memory footprint and bytes written (logical) in MiB.
// Exits with the program's status (128 + signal); 127 if it can't be started.
#include <errno.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
extern char **environ;
static pid_t child;
static void forward(int signal) { if (child > 0) kill(child, signal); }
int main(int count, char **arguments) {
    if (count < 3) return 2;
    unsigned period = (unsigned)atoi(arguments[1]) * 1000;
    FILE *out = fdopen(3, "w");
    if (!out) { fprintf(stderr, "shape: descriptor 3 isn't open\n"); return 2; }
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addclose(&actions, 3);
    int error = posix_spawnp(&child, arguments[2], &actions, NULL, arguments + 2, environ);
    if (error) { fprintf(stderr, "shape: %s: %s\n", arguments[2], strerror(error)); return 127; }
    signal(SIGINT, forward); signal(SIGTERM, forward);
    mach_timebase_info_data_t base; mach_timebase_info(&base);
    double tick = (double)base.numer / base.denom / 1e9, user = 0, system = 0;
    uint64_t start = mach_absolute_time(), last = start; unsigned long long written = 0;
    for (;;) {
        usleep(period);
        // Asked before the program is waited for: a program that has ended keeps its counts until then.
        struct rusage_info_v4 usage; int known = proc_pid_rusage(child, RUSAGE_INFO_V4, (rusage_info_t *)&usage) == 0;
        uint64_t now = mach_absolute_time(); int status; pid_t ended = waitpid(child, &status, WNOHANG);
        double seconds = (now - last) * tick;
        if (known && seconds > 0) {
            double u = usage.ri_user_time * tick, s = usage.ri_system_time * tick;
            fprintf(out, "%.0f\t%.2f\t%.2f\t%llu\t%llu\n", (now - start) * tick * 1000, (u - user) / seconds, (s - system) / seconds,
                    (unsigned long long)usage.ri_phys_footprint >> 20, (unsigned long long)(usage.ri_logical_writes - written) >> 20);
            user = u; system = s; written = usage.ri_logical_writes; last = now;
        }
        if (ended == child) { fclose(out); return WIFSIGNALED(status) ? 128 + WTERMSIG(status) : WEXITSTATUS(status); }
        if (ended < 0 && errno != EINTR) { fclose(out); return 2; }
    }
}
