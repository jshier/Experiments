// System probe for Tools/probe (run it through `Tools/probe sys`): what the kernel's part of common work costs, to
// compare Macs and versions of macOS. Two measurements, each printed as a TSV table:
//
//   calls      ns for one system call (or a named few), alone on one thread: entering the kernel, files on the
//              temporary directory's volume, memory, UDP, TCP and Unix sockets, kqueue, threads, processes.
//              Every round times a batch of each, so that what drifts drifts for all; the medians of the rounds.
//   loopback   two threads and blocking sockets on 127.0.0.1: trips of 32 B a second, one after another, and
//              bytes a second in one direction, over UDP (connected and not), TCP, and a Unix socket pair.
//
// usage: sys calls|loopback [-q]
//   -q quick (fewer rounds).
//
// A call that fails ends its row with "-" and a note on stderr; the others go on.
#include <errno.h>
#include <dirent.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/event.h>
#include <sys/mman.h>
#include <sys/qos.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>

// Many datagrams in one call: in libsystem_kernel, but not in the SDK's headers.
struct msghdr_x {
    void *msg_name; socklen_t msg_namelen;
    struct iovec *msg_iov; int msg_iovlen;
    void *msg_control; socklen_t msg_controllen;
    int msg_flags; size_t msg_datalen;
};
extern ssize_t sendmsg_x(int, const struct msghdr_x *, u_int, int);
extern ssize_t recvmsg_x(int, const struct msghdr_x *, u_int, int);
#ifndef SO_NUMRCVPKT
#define SO_NUMRCVPKT 0x1112  // datagrams in the receive buffer (xnu's private header)
#endif

static int quick;
static inline uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

// --- Rows ---------------------------------------------------------------------------------------------------------

enum { MAX_ROWS = 80, MAX_ROUNDS = 64 };
static struct { const char *name; double sample[MAX_ROUNDS]; int count, failed; } rows[MAX_ROWS];
static int row_count;

static int row(const char *name) {
    for (int i = 0; i < row_count; i++) if (!strcmp(rows[i].name, name)) return i;
    if (row_count == MAX_ROWS) { fprintf(stderr, "error: too many rows\n"); exit(1); }
    rows[row_count].name = name;
    return row_count++;
}
static void add(const char *name, uint64_t ns, long count) {
    int r = row(name);
    if (rows[r].count < MAX_ROUNDS) rows[r].sample[rows[r].count++] = (double)ns / count;
}
// Whether a call worked; if not its row says so.
static int worked(const char *name, int ok) {
    if (ok) return 1;
    int r = row(name);
    if (!rows[r].failed) fprintf(stderr, "note: %s: %s\n", name, strerror(errno));
    rows[r].failed = 1;
    return 0;
}
static int ascending(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return (x > y) - (x < y); }
static double median(double *v, int n) { qsort(v, n, sizeof *v, ascending); return n % 2 ? v[n / 2] : (v[n / 2 - 1] + v[n / 2]) / 2; }

// `count` times BODY, which says whether it worked, as one sample of NAME.
#define TIMED(NAME, COUNT, BODY) do { \
        long count_ = (COUNT); int ok_ = 1; \
        uint64_t start_ = now(); \
        for (long i = 0; i < count_; i++) ok_ &= (BODY); \
        uint64_t end_ = now(); \
        if (worked(NAME, ok_)) add(NAME, end_ - start_, count_); \
    } while (0)

// --- The kernel, files, memory ------------------------------------------------------------------------------------

static char directory[1024];
static const char *in_directory(const char *format, ...) {
    static char path[4][1200]; static int next;
    char *p = path[next++ % 4];
    int n = snprintf(p, sizeof path[0], "%s/", directory);
    va_list a; va_start(a, format); vsnprintf(p + n, sizeof path[0] - n, format, a); va_end(a);
    return p;
}
enum { FILES = 100, NAME_SIZE = 1200 };
static char names[2][FILES][NAME_SIZE];
static char block[256 << 10];

static void enter(void) {
    TIMED("clock (no system call)", 20000, now() != 0);
    TIMED("getppid", 5000, getppid() > 0);
}

static void files(void) {
    const char *data = in_directory("data");
    int fd = open(data, O_RDWR | O_CREAT, 0600);
    if (!worked("open + close", fd >= 0)) return;
    if (pwrite(fd, block, sizeof block, 0) != sizeof block) { worked("pread 4 KB, cached", 0); close(fd); return; }
    struct stat s;
    TIMED("fstat", 2000, fstat(fd, &s) == 0);
    TIMED("stat", 1000, stat(data, &s) == 0);
    TIMED("open + close", 500, close(open(data, O_RDONLY)) == 0);
    TIMED("pread 4 KB, cached", 1000, pread(fd, block, 4096, (i % 64) * 4096) == 4096);
    TIMED("pread 256 KB, cached", 100, pread(fd, block, sizeof block, 0) == sizeof block);
    TIMED("pwrite 4 KB, cached", 1000, pwrite(fd, block, 4096, (i % 64) * 4096) == 4096);
    close(fd);
    TIMED("create a file + close", FILES, close(open(names[0][i], O_WRONLY | O_CREAT | O_EXCL, 0600)) == 0);
    TIMED("utimes", FILES, utimes(names[0][i], NULL) == 0);
    TIMED("setxattr 32 B", FILES, setxattr(names[0][i], "probe", block, 32, 0, 0) == 0);
    uint64_t start = now();
    int seen = 0;
    for (int i = 0; i < 10; i++) {
        DIR *d = opendir(directory);
        if (!d) break;
        while (readdir(d)) seen++;
        closedir(d);
    }
    if (worked("list a directory of 100", seen >= 10 * FILES)) add("list a directory of 100", now() - start, 10);
    TIMED("rename", FILES, rename(names[0][i], names[1][i]) == 0);
    TIMED("clonefile 256 KB", FILES, clonefile(data, names[0][i], 0) == 0);
    for (int i = 0; i < FILES; i++) unlink(names[0][i]);
    TIMED("unlink", FILES, unlink(names[1][i]) == 0);
    TIMED("mkdir", FILES, mkdir(names[0][i], 0700) == 0);
    TIMED("rmdir", FILES, rmdir(names[0][i]) == 0);
    unlink(data);
}

static void memory(void) {
    size_t page = getpagesize(), size = 256 * page;
    TIMED("mmap + munmap a page", 500, ({ void *p = mmap(0, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0); p != MAP_FAILED && munmap(p, page) == 0; }));
    volatile char *p = mmap(0, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (!worked("first write to a page", p != MAP_FAILED)) return;
    TIMED("first write to a page", 256, (p[i * page] = 1) == 1);
    munmap((void *)p, size);
}

// --- Sockets ------------------------------------------------------------------------------------------------------

static struct sockaddr_in loopback(int port) {
    struct sockaddr_in a = { .sin_len = sizeof a, .sin_family = AF_INET, .sin_port = port, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    return a;
}
// A socket on loopback at a port of the system's choice, whose address is stored.
static int bound(int type, struct sockaddr_in *address) {
    int s = socket(AF_INET, type, 0);
    socklen_t length = sizeof *address;
    *address = loopback(0);
    if (s < 0 || bind(s, (void *)address, length) || getsockname(s, (void *)address, &length)) { if (s >= 0) close(s); return -1; }
    int size = 4 << 20;
    if (type == SOCK_DGRAM) setsockopt(s, SOL_SOCKET, SO_RCVBUF, &size, sizeof size);
    return s;
}

// (The kernel keeps a closed socket's record for some seconds, and looks through them when another connects: few a round.)
enum { SOCKETS = 20, OTHERS = 1000 };
// After all else, as what it leaves would slow the others' connections down.
static void making_beside(int rounds) {
    const char *name = "udp: socket + connect + close beside 1,000";
    int o[OTHERS], others = 0;
    struct sockaddr_in server;
    int peer = bound(SOCK_DGRAM, &server);
    if (!worked(name, peer >= 0)) return;
    while (others < OTHERS) {
        int one = socket(AF_INET, SOCK_DGRAM, 0);
        if (one < 0) break;
        o[others++] = one;
        if (connect(one, (void *)&server, sizeof server)) break;
    }
    if (worked(name, others == OTHERS))
        for (int round = 0; round < rounds; round++)
            TIMED(name, SOCKETS, ({ int one = socket(AF_INET, SOCK_DGRAM, 0); connect(one, (void *)&server, sizeof server) == 0 && close(one) == 0; }));
    while (others > 0) close(o[--others]);
    close(peer);
}
static void making(void) {
    int s[SOCKETS];
    struct sockaddr_in server;
    int peer = bound(SOCK_DGRAM, &server);
    if (!worked("udp: socket", peer >= 0)) return;
    TIMED("udp: socket", SOCKETS, (s[i] = socket(AF_INET, SOCK_DGRAM, 0)) >= 0);
    TIMED("udp: connect", SOCKETS, connect(s[i], (void *)&server, sizeof server) == 0);
    TIMED("udp: close, connected", SOCKETS, close(s[i]) == 0);
    for (int i = 0; i < SOCKETS; i++) s[i] = socket(AF_INET, SOCK_DGRAM, 0);
    TIMED("udp: bind, any port", SOCKETS, ({ struct sockaddr_in a = loopback(0); bind(s[i], (void *)&a, sizeof a) == 0; }));
    int size = 1 << 20; struct sockaddr_in a; socklen_t length = sizeof a;
    TIMED("setsockopt SO_RCVBUF", 1000, setsockopt(s[0], SOL_SOCKET, SO_RCVBUF, &size, sizeof size) == 0);
    TIMED("getsockname", 1000, getsockname(s[0], (void *)&a, &length) == 0);
    for (int i = 0; i < SOCKETS; i++) close(s[i]);

    close(peer);

    int listener = bound(SOCK_STREAM, &server), accepted[SOCKETS];
    if (!worked("tcp: connect + accept", listener >= 0 && listen(listener, 128) == 0)) { if (listener >= 0) close(listener); return; }
    TIMED("tcp: socket", SOCKETS, (s[i] = socket(AF_INET, SOCK_STREAM, 0)) >= 0);
    TIMED("tcp: connect + accept", SOCKETS, connect(s[i], (void *)&server, sizeof server) == 0 && (accepted[i] = accept(listener, 0, 0)) >= 0);
    // (Closed by a reset, which leaves nothing in TIME_WAIT for the next round.)
    struct linger none = { 1, 0 };
    for (int i = 0; i < SOCKETS; i++) setsockopt(s[i], SOL_SOCKET, SO_LINGER, &none, sizeof none);
    TIMED("tcp: close, with a reset", SOCKETS, close(s[i]) == 0);
    for (int i = 0; i < SOCKETS; i++) close(accepted[i]);
    close(listener);
    TIMED("unix: socketpair + close both", 200, ({ int p[2]; socketpair(AF_UNIX, SOCK_STREAM, 0, p) == 0 && close(p[0]) == 0 && close(p[1]) == 0; }));
}

enum { BATCH = 32, DATAGRAM = 1200, BATCHES = 20 };
// Until that many datagrams are there: loopback brings them on a thread of the kernel's.
static int arrived(int s, int count) {
    for (uint64_t end = now() + 20000000; now() < end;) {
        int n = 0; socklen_t length = sizeof n;
        if (getsockopt(s, SOL_SOCKET, SO_NUMRCVPKT, &n, &length)) return 0;
        if (n >= count) return 1;
    }
    errno = ETIMEDOUT;
    return 0;
}
static void datagrams(void) {
    static char room[BATCH][2048];
    struct iovec v[BATCH]; struct msghdr_x m[BATCH];
    struct sockaddr_in from, to;
    int a = bound(SOCK_DGRAM, &from), b = bound(SOCK_DGRAM, &to), u = socket(AF_INET, SOCK_DGRAM, 0);
    uint64_t sent = 0, received = 0, batch_sent = 0, batch_received = 0, unconnected = 0, t;
    int ok = a >= 0 && b >= 0 && u >= 0 && connect(a, (void *)&to, sizeof to) == 0 && connect(b, (void *)&from, sizeof from) == 0, batches = ok;
    for (int r = 0; ok && r < BATCHES; r++) {
        t = now();
        for (int i = 0; i < BATCH; i++) ok &= send(a, block, DATAGRAM, 0) == DATAGRAM;
        sent += now() - t;
        if (!(ok = ok && arrived(b, BATCH))) break;
        t = now();
        for (int i = 0; i < BATCH; i++) ok &= recv(b, room[0], sizeof room[0], 0) == DATAGRAM;
        received += now() - t;
    }
    long count = BATCHES * BATCH;
    if (worked("udp: send 1,200 B, connected", ok)) { add("udp: send 1,200 B, connected", sent, count); add("udp: recv 1,200 B", received, count); }
    for (int r = 0; batches && r < BATCHES; r++) {
        memset(m, 0, sizeof m);
        for (int i = 0; i < BATCH; i++) { v[i] = (struct iovec){ block, DATAGRAM }; m[i].msg_iov = &v[i]; m[i].msg_iovlen = 1; }
        t = now();
        batches = sendmsg_x(a, m, BATCH, 0) == BATCH;
        batch_sent += now() - t;
        if (!(batches = batches && arrived(b, BATCH))) break;
        memset(m, 0, sizeof m);
        for (int i = 0; i < BATCH; i++) { v[i] = (struct iovec){ room[i], sizeof room[i] }; m[i].msg_iov = &v[i]; m[i].msg_iovlen = 1; }
        t = now();
        batches = recvmsg_x(b, m, BATCH, 0) == BATCH;
        batch_received += now() - t;
    }
    if (worked("udp: sendmsg_x, each of 32 × 1,200 B", batches)) { add("udp: sendmsg_x, each of 32 × 1,200 B", batch_sent, count); add("udp: recvmsg_x, each of 32 × 1,200 B", batch_received, count); }
    // (To a third socket, as `b` takes only what `a` sends.)
    struct sockaddr_in open; int c = bound(SOCK_DGRAM, &open);
    ok = u >= 0 && c >= 0;
    for (int r = 0; ok && r < BATCHES; r++) {
        t = now();
        for (int i = 0; i < BATCH; i++) ok &= sendto(u, block, DATAGRAM, 0, (void *)&open, sizeof open) == DATAGRAM;
        unconnected += now() - t;
        ok = ok && arrived(c, BATCH);
        for (int i = 0; ok && i < BATCH; i++) ok = recv(c, room[0], sizeof room[0], 0) == DATAGRAM;
    }
    if (worked("udp: sendto 1,200 B, unconnected", ok)) add("udp: sendto 1,200 B, unconnected", unconnected, count);
    for (int i = 0; i < 4; i++) { int s = (int[]){ a, b, c, u }[i]; if (s >= 0) close(s); }
}

static void events(void) {
    int q = kqueue(), p[2] = { -1, -1 };
    if (!worked("kevent: nothing ready", q >= 0 && socketpair(AF_UNIX, SOCK_STREAM, 0, p) == 0)) { if (q >= 0) close(q); return; }
    struct timespec none = { 0, 0 }; struct kevent k, out;
    TIMED("kevent: nothing ready", 1000, kevent(q, 0, 0, &out, 1, &none) == 0);
    TIMED("kevent: watch + forget a socket", 500, ({ EV_SET(&k, p[0], EVFILT_READ, EV_ADD, 0, 0, 0); int ok = kevent(q, &k, 1, 0, 0, &none) == 0; k.flags = EV_DELETE; ok && kevent(q, &k, 1, 0, 0, &none) == 0; }));
    EV_SET(&k, p[0], EVFILT_READ, EV_ADD, 0, 0, 0);
    int ok = kevent(q, &k, 1, 0, 0, &none) == 0 && write(p[1], "x", 1) == 1;
    if (worked("kevent: a socket is ready", ok)) TIMED("kevent: a socket is ready", 1000, kevent(q, 0, 0, &out, 1, &none) == 1);
    struct pollfd f = { p[0], POLLIN, 0 };
    if (worked("poll: a socket is ready", ok)) TIMED("poll: a socket is ready", 1000, poll(&f, 1, 0) == 1);
    close(p[0]); close(p[1]); close(q);

    // The same questions with nothing to tell. (A queue takes kevent's changes or kevent64's, not both.)
    int q64 = kqueue(), quiet[2] = { -1, -1 }; struct kevent64_s k64, out64;
    if (worked("kevent64: nothing ready, told not to wait", q64 >= 0 && socketpair(AF_UNIX, SOCK_STREAM, 0, quiet) == 0)) {
        EV_SET64(&k64, quiet[0], EVFILT_READ, EV_ADD, 0, 0, 0, 0, 0);
        if (worked("kevent64: nothing ready, told not to wait", kevent64(q64, &k64, 1, 0, 0, 0, &none) == 0))
            TIMED("kevent64: nothing ready, told not to wait", 1000, kevent64(q64, 0, 0, &out64, 1, KEVENT_FLAG_IMMEDIATE, 0) == 0);
        f.fd = quiet[0];
        TIMED("poll: nothing ready", 1000, poll(&f, 1, 0) == 0);
        char byte;
        TIMED("recv: nothing there", 1000, recv(quiet[0], &byte, 1, MSG_DONTWAIT) < 0 && errno == EAGAIN);
        close(quiet[0]); close(quiet[1]);
    }
    if (q64 >= 0) close(q64);
}

// --- Threads and processes ----------------------------------------------------------------------------------------

static void *nothing(void *x) { return x; }
static struct { pthread_mutex_t lock; pthread_cond_t changed; int turn; } table = { PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, 0 };
static void take_turns(int me, int count) {
    pthread_mutex_lock(&table.lock);
    for (int i = 0; i < count; i++) {
        while (table.turn != me) pthread_cond_wait(&table.changed, &table.lock);
        table.turn = !me;
        pthread_cond_signal(&table.changed);
    }
    pthread_mutex_unlock(&table.lock);
}
enum { TURNS = 1000 };
static void *other_turns(void *x) { pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0); take_turns(1, TURNS); return x; }

extern char **environ;
static void threads(void) {
    pthread_t t;
    TIMED("thread: create + join", 50, pthread_create(&t, 0, nothing, 0) == 0 && pthread_join(t, 0) == 0);
    if (worked("thread: wake another, be woken", (errno = pthread_create(&t, 0, other_turns, 0)) == 0)) {
        uint64_t start = now();
        take_turns(0, TURNS);
        pthread_join(t, 0);
        add("thread: wake another, be woken", now() - start, TURNS);
    }
    char *arguments[] = { "/usr/bin/true", 0 };
    TIMED("process: posix_spawn + wait", quick ? 5 : 10, ({ pid_t pid; int status = 1; (errno = posix_spawn(&pid, arguments[0], 0, 0, arguments, environ)) == 0 && waitpid(pid, &status, 0) == pid && status == 0; }));
}

static void calls(void) {
    char base[900];
    const char *temporary = getenv("TMPDIR");
    snprintf(base, sizeof base, "%s/probe-sys.XXXXXX", temporary && *temporary ? temporary : "/tmp");
    if (!mkdtemp(base)) { perror("mkdtemp"); exit(1); }
    strlcpy(directory, base, sizeof directory);
    for (int i = 0; i < FILES; i++) {
        snprintf(names[0][i], NAME_SIZE, "%s/a%03d", directory, i);
        snprintf(names[1][i], NAME_SIZE, "%s/b%03d", directory, i);
    }
    memset(block, 7, sizeof block);
    void (*groups[])(void) = { enter, files, memory, events, threads, datagrams, making };
    int count = quick ? 7 : 31;
    // (The first round warms up: its samples are dropped.)
    for (int round = -1; round < count; round++) {
        for (size_t g = 0; g < sizeof groups / sizeof *groups; g++) groups[g]();
        if (round < 0) for (int i = 0; i < row_count; i++) rows[i].count = 0;
    }
    rmdir(directory);
    making_beside(count);
    printf("call\tns\tbest_ns\tspread_pct\n");
    for (int i = 0; i < row_count; i++) {
        if (rows[i].failed || !rows[i].count) { printf("%s\t-\t-\t-\n", rows[i].name); continue; }
        double *v = rows[i].sample; int n = rows[i].count;
        double m = median(v, n);
        // The middle half of the rounds: a burst of something else in one of them says nothing about the call.
        printf("%s\t%.*f\t%.*f\t%.1f\n", rows[i].name, m < 100 ? 1 : 0, m, m < 100 ? 1 : 0, v[0], (v[n * 3 / 4] - v[n / 4]) / m * 100);
    }
}

// --- Loopback -----------------------------------------------------------------------------------------------------

typedef struct { int fd, is_datagram; struct sockaddr_in to; int is_connected; long trips; atomic_long bytes; atomic_int done; } End;
static ssize_t say(End *e, const void *p, size_t n) { return e->is_datagram && !e->is_connected ? sendto(e->fd, p, n, 0, (void *)&e->to, sizeof e->to) : send(e->fd, p, n, 0); }
static void *echo(void *x) {
    End *e = x; char b[64];
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    for (long i = 0; i < e->trips; i++) { ssize_t n = recv(e->fd, b, 32, MSG_WAITALL); if (n <= 0 || say(e, b, n) != n) break; }
    return 0;
}
static void *drain(void *x) {
    End *e = x; char *b = malloc(256 << 10); ssize_t n;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    while (!e->done && (n = recv(e->fd, b, 256 << 10, 0)) > 0) e->bytes += n;
    free(b);
    return 0;
}
// Two ends that talk to each other: datagrams connected or not, TCP, or a Unix pair.
static int pair(const char *kind, End *a, End *b) {
    memset(a, 0, sizeof *a); memset(b, 0, sizeof *b);
    a->is_connected = b->is_connected = 1;
    if (!strncmp(kind, "unix", 4)) { int p[2]; if (socketpair(AF_UNIX, SOCK_STREAM, 0, p)) return 0; a->fd = p[0]; b->fd = p[1]; return 1; }
    if (!strncmp(kind, "udp", 3)) {
        a->is_datagram = b->is_datagram = 1;
        a->is_connected = b->is_connected = !strstr(kind, "unconnected");
        a->fd = bound(SOCK_DGRAM, &b->to); b->fd = bound(SOCK_DGRAM, &a->to);
        if (a->fd < 0 || b->fd < 0) return 0;
        return !a->is_connected || (connect(a->fd, (void *)&a->to, sizeof a->to) == 0 && connect(b->fd, (void *)&b->to, sizeof b->to) == 0);
    }
    struct sockaddr_in server; int listener = bound(SOCK_STREAM, &server), one = 1;
    if (listener < 0 || listen(listener, 1) || (a->fd = socket(AF_INET, SOCK_STREAM, 0)) < 0 || connect(a->fd, (void *)&server, sizeof server) || (b->fd = accept(listener, 0, 0)) < 0) return 0;
    close(listener);
    setsockopt(a->fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one); setsockopt(b->fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    return 1;
}
static int talk(const char *kind, double *trips, double *gigabytes) {
    End a, b; pthread_t t; char m[32] = { 0 };
    if (!pair(kind, &a, &b)) return 0;
    // A lost datagram would have both wait for ever.
    struct timeval limit = { 2, 0 };
    setsockopt(a.fd, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof limit); setsockopt(b.fd, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof limit);
    long count = quick ? 2000 : 5000, warm = count / 10;
    b.trips = count + warm;
    if (pthread_create(&t, 0, echo, &b)) return 0;
    uint64_t start = 0; int ok = 1;
    for (long i = 0; ok && i < count + warm; i++) {
        if (i == warm) start = now();
        ok = say(&a, m, sizeof m) == sizeof m && recv(a.fd, m, sizeof m, MSG_WAITALL) == sizeof m;
    }
    *trips = count / ((now() - start) / 1e9);
    pthread_join(t, 0);
    if (!ok) { close(a.fd); close(b.fd); return 0; }

    size_t size = a.is_datagram ? 1452 : sizeof block;
    if (pthread_create(&t, 0, drain, &b)) return 0;
    uint64_t length = quick ? 100000000 : 250000000, begin = now(), end = begin + length / 5;
    while (now() < end) (void)say(&a, block, size);
    long before = b.bytes; begin = now(); end = begin + length;
    while (now() < end) { if (say(&a, block, size) < 0 && errno != ENOBUFS) { ok = 0; break; } }
    *gigabytes = (b.bytes - before) / (double)(now() - begin);
    // Whoever waits is woken by the end of the stream, or by one more datagram (or its time limit, if that's lost).
    b.done = 1;
    if (a.is_datagram) (void)say(&a, m, 1); else shutdown(a.fd, SHUT_WR);
    pthread_join(t, 0);
    close(a.fd); close(b.fd);
    return ok;
}
static void loopback_rates(void) {
    const char *kinds[] = { "udp, connected", "udp, unconnected", "tcp", "unix stream" };
    enum { KINDS = 4 };
    double trips[KINDS][9], rates[KINDS][9]; int count = quick ? 3 : 5, failed[KINDS] = { 0 };
    // (Everybody in turn, round by round.)
    for (int r = 0; r < count; r++) for (int k = 0; k < KINDS; k++) {
        if (failed[k]) continue;
        errno = 0;
        if (!talk(kinds[k], &trips[k][r], &rates[k][r])) { failed[k] = 1; fprintf(stderr, "note: %s: %s\n", kinds[k], strerror(errno)); }
    }
    printf("kind\ttrips_per_s\ttrip_us\tGB_per_s\ttrips_spread_pct\tGB_spread_pct\n");
    for (int k = 0; k < KINDS; k++) {
        if (failed[k]) { printf("%s\t-\t-\t-\t-\t-\n", kinds[k]); continue; }
        double t = median(trips[k], count), g = median(rates[k], count);
        printf("%s\t%.0f\t%.1f\t%.3f\t%.1f\t%.1f\n", kinds[k], t, 1e6 / t, g, (trips[k][count - 1] - trips[k][0]) / t * 100, (rates[k][count - 1] - rates[k][0]) / g * 100);
    }
}

int main(int argc, char **argv) {
    const char *part = argc > 1 ? argv[1] : "";
    for (int i = 2; i < argc; i++) if (!strcmp(argv[i], "-q")) quick = 1;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    signal(SIGPIPE, SIG_IGN);
    struct rlimit limit;
    if (getrlimit(RLIMIT_NOFILE, &limit) == 0 && limit.rlim_cur < 4096) { limit.rlim_cur = limit.rlim_max < 4096 ? limit.rlim_max : 4096; setrlimit(RLIMIT_NOFILE, &limit); }
    if (!strcmp(part, "calls")) calls();
    else if (!strcmp(part, "loopback")) loopback_rates();
    else { fprintf(stderr, "usage: sys calls|loopback [-q]\n"); return 2; }
    return 0;
}
