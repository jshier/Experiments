// udp-ceiling: what loopback UDP does by itself, without QUIC, on two sockets with 7 MB of buffers and two threads: lines as the clients print them.
#include <arpa/inet.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

enum { trips = 5000, burst = 50000, size = 1452 };
static int s[2];
static struct sockaddr_in a[2];
static long received;
static uint64_t last;

static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static struct rusage_info_v4 usage(void) { struct rusage_info_v4 r = {0}; proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&r); return r; }
static int ascending(const void *x, const void *y) { double d = *(const double *)x - *(const double *)y; return (d > 0) - (d < 0); }

static bool named;
static void say(int from, const char *b, size_t n) { if (named) sendto(s[from], b, n, 0, (void *)&a[!from], sizeof a[0]); else send(s[from], b, n, 0); }

static void *echo(void *unused) {
    char b[2048];
    for (int i = 0; i < trips; i++) { ssize_t n = recv(s[1], b, sizeof b, 0); say(1, b, (size_t)n); }
    return unused;
}
static void *sink(void *unused) {
    char b[2048];
    struct timeval quiet = {0, 200000};
    setsockopt(s[1], SOL_SOCKET, SO_RCVTIMEO, &quiet, sizeof quiet);
    while (recv(s[1], b, sizeof b, 0) > 0) { received++; last = now(); }
    return unused;
}
static void line(const char *name, long count, uint64_t start, uint64_t end, struct rusage_info_v4 r, const char *rest) {
    struct rusage_info_v4 q = usage();
    mach_timebase_info_data_t t;
    mach_timebase_info(&t);
    double cpu = (double)(q.ri_user_time + q.ri_system_time - r.ri_user_time - r.ri_system_time) * t.numer / t.denom / 1e9;
    printf("(UDP alone)\t%s\t%ld\t%.6f\t%.6f\t%llu\t%llu\t%llu\t%s\n", name, count, (double)(end - start) / 1e9, cpu, q.ri_instructions - r.ri_instructions, q.ri_cycles - r.ri_cycles, q.ri_lifetime_max_phys_footprint, rest);
}

static void run(bool connected) {
    received = 0;
    named = !connected;
    for (int i = 0; i < 2; i++) {
        int buffer = 7 << 20;
        socklen_t length = sizeof a[i];
        s[i] = socket(AF_INET, SOCK_DGRAM, 0);
        a[i] = (struct sockaddr_in){.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
        if (setsockopt(s[i], SOL_SOCKET, SO_RCVBUF, &buffer, sizeof buffer) || bind(s[i], (void *)&a[i], length) || getsockname(s[i], (void *)&a[i], &length)) { perror("udp-ceiling"); exit(2); }
    }
    for (int i = 0; connected && i < 2; i++) if (connect(s[i], (void *)&a[!i], sizeof a[i])) { perror("connect"); exit(2); }
    static double each[trips];
    static char b[2048];
    char rest[64];
    pthread_t thread;
    pthread_create(&thread, NULL, echo, NULL);
    struct rusage_info_v4 r = usage();
    uint64_t start = now();
    for (int i = 0; i < trips; i++) {
        uint64_t since = now();
        say(0, b, 64);
        recv(s[0], b, sizeof b, 0);
        each[i] = (double)(now() - since) / 1000;
    }
    uint64_t end = now();
    pthread_join(thread, NULL);
    qsort(each, trips, sizeof *each, ascending);
    snprintf(rest, sizeof rest, "%.1f\t%.1f\t-", each[trips / 2], each[trips * 99 / 100]);
    line(connected ? "trips, connected" : "trips, unconnected", trips, start, end, r, rest);

    pthread_create(&thread, NULL, sink, NULL);
    r = usage();
    start = now();
    for (int i = 0; i < burst; i++) say(0, b, size);
    pthread_join(thread, NULL);
    snprintf(rest, sizeof rest, "-\t-\t%ld", burst - received);
    line(connected ? "datagrams, connected" : "datagrams, unconnected", received, start, last, r, rest);
    close(s[0]);
    close(s[1]);
}

// macOS 27.3.1 is slower with a socket that is not connected, whatever its buffers, by a tenth to a quarter for a trip and a third for a flood: every server, quinn, and quic-go have that kind. (Ten times slower: the kernel is out of sorts, see README.md.)
int main(void) { run(true); run(false); }
