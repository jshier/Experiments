// The neutral side of the comparison: a load generator for echo servers, with frames made beforehand, and a sampler of processes.
//
//   ws-load load PORT PID SIZE IN-FLIGHT CONNECTIONS MILLISECONDS   messages/s, and what each cost the server PID
//   ws-load idle PORT PID CONNECTIONS                               memory of a connection that says nothing
//   ws-load sample PID COUNTER WARM MILLISECONDS                    messages/s by a counter file, and what each cost the client PID
//   ws-load ceiling PORT SIZE                                       a server that doesn't look at what it gets: this program's own limit
//
// A line of tab-separated values: messages/s, CPU ns, instructions, system calls (BSD's) a message, peak memory in KB, this program's CPU in percent of a core.
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <netinet/tcp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

typedef struct { double cpu, instructions, calls, peak, now; } Usage;

static void die(const char *what) { perror(what); exit(1); }
static double seconds(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

static Usage usage(pid_t pid) {
    struct rusage_info_v4 info;
    struct proc_taskinfo task;
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&info)) die("rusage");
    if (proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, sizeof task) <= 0) die("taskinfo");
    mach_timebase_info_data_t base;
    mach_timebase_info(&base);
    return (Usage){(double)(info.ri_user_time + info.ri_system_time) * base.numer / base.denom, (double)info.ri_instructions, (double)(unsigned)task.pti_syscalls_unix,
                   (double)info.ri_lifetime_max_phys_footprint / 1024, (double)info.ri_phys_footprint / 1024};
}

static void report(double messages, double elapsed, Usage a, Usage b, double own) {
    printf("%.0f\t%.0f\t%.0f\t%.3f\t%.0f\t%.0f\n", messages / elapsed, (b.cpu - a.cpu) / messages, (b.instructions - a.instructions) / messages,
           (b.calls - a.calls) / messages, b.peak, own / elapsed / 1e7);
}

static int connected(int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0), one = 1;
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    if (fd < 0) die("socket");
    for (int tries = 0; connect(fd, (struct sockaddr *)&address, sizeof address); tries++) {
        if (tries > 200) die("connect");
        close(fd);
        usleep(10000);
        fd = socket(AF_INET, SOCK_STREAM, 0);
    }
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    return fd;
}

static int opened(int port) {
    int fd = connected(port);
    char text[256], answer[4096];
    int count = snprintf(text, sizeof text, "GET / HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                         "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n", port), have = 0;
    if (write(fd, text, count) != count) die("handshake");
    while (have < 4 || memcmp(answer + have - 4, "\r\n\r\n", 4)) {
        if (read(fd, answer + have, 1) != 1 || ++have == sizeof answer) die("handshake's answer");
    }
    if (memcmp(answer, "HTTP/1.1 101", 12)) { fprintf(stderr, "refused: %.60s\n", answer); exit(1); }
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    return fd;
}

/// A binary frame of `size` bytes, masked or not; its size.
static size_t frame(unsigned char *to, size_t size, int masked) {
    size_t head = 2;
    to[0] = 0x82;
    if (size < 126) to[1] = size;
    else if (size < 65536) { to[1] = 126; to[2] = size >> 8; to[3] = size; head = 4; }
    else { to[1] = 127; for (int i = 0; i < 8; i++) to[2 + i] = size >> (56 - 8 * i); head = 10; }
    unsigned char key[4] = {0x37, 0xFA, 0x21, 0x3D};
    if (masked) { to[1] |= 0x80; memcpy(to + head, key, 4); head += 4; }
    for (size_t i = 0; i < size; i++) to[head + i] = 'a' ^ (masked ? key[i & 3] : 0);
    return head + size;
}

typedef struct { int fd, writes; size_t owed, start, received; } Peer;
static unsigned char *stream;
static size_t streamSize, frameSize, answerSize;
static int queue;

static void push(Peer *peer) {
    while (peer->owed) {
        // From where it is in the repeated frames to their end, or as much as is owed.
        size_t count = streamSize - peer->start < peer->owed ? streamSize - peer->start : peer->owed;
        ssize_t sent = send(peer->fd, stream + peer->start, count, 0);
        if (sent < 0) {
            if (errno == EINTR) continue;
            if (errno != EAGAIN && errno != ENOBUFS) die("send");
            struct kevent change;
            EV_SET(&change, peer->fd, EVFILT_WRITE, EV_ADD | EV_ONESHOT, 0, 0, peer);
            if (!peer->writes) kevent(queue, &change, 1, 0, 0, 0);
            peer->writes = 1;
            return;
        }
        peer->owed -= sent;
        peer->start = (peer->start + sent) % streamSize;
    }
}

static void make(size_t size, int masked, int least) {
    size_t copies = (256 << 10) / (size + 14) + 1;
    if (copies < (size_t)least) copies = least;
    stream = malloc(copies * (size + 14));
    frameSize = frame(stream, size, masked);
    for (size_t i = 1; i < copies; i++) memcpy(stream + i * frameSize, stream, frameSize);
    streamSize = copies * frameSize;
}

static void load(int port, pid_t pid, size_t size, int inFlight, int count, int milliseconds) {
    make(size, 1, inFlight);
    unsigned char *head = malloc(size + 14), *buffer = malloc(1 << 20);
    answerSize = frame(head, size, 0);
    Peer *peers = calloc(count, sizeof *peers);
    queue = kqueue();
    for (int i = 0; i < count; i++) {
        peers[i].fd = opened(port);
        struct kevent change;
        EV_SET(&change, peers[i].fd, EVFILT_READ, EV_ADD, 0, 0, &peers[i]);
        kevent(queue, &change, 1, 0, 0, 0);
        peers[i].owed = (size_t)inFlight * frameSize;
    }
    for (int i = 0; i < count; i++) push(&peers[i]);
    struct kevent events[256];
    double start = seconds(), warm = start + milliseconds / 4000.0, end = 0;
    Usage before = {0}, own = {0};
    unsigned long long messages = 0;
    int checked = 0;
    while (1) {
        int ready = kevent(queue, 0, 0, events, 256, 0);
        for (int i = 0; i < ready; i++) {
            Peer *peer = events[i].udata;
            if (events[i].filter == EVFILT_WRITE) { peer->writes = 0; push(peer); continue; }
            ssize_t got = recv(peer->fd, buffer, 1 << 20, 0);
            if (got <= 0) { if (got < 0 && errno == EAGAIN) continue; die("the server went"); }
            if (!checked && peer->received == 0) {
                size_t compared = (size_t)got < answerSize ? (size_t)got : answerSize;
                if (memcmp(buffer, head, compared)) { fprintf(stderr, "another echo than expected\n"); exit(1); }
                checked = 1;
            }
            size_t all = peer->received + got, whole = all / answerSize;
            peer->received = all % answerSize;
            messages += whole;
            peer->owed += whole * frameSize;
            if (!peer->writes) push(peer);
        }
        double time = seconds();
        if (!end) { if (time >= warm) { before = usage(pid); own = usage(getpid()); messages = 0; start = seconds(); end = start + milliseconds / 1000.0; } }
        else if (time >= end) break;
    }
    double elapsed = seconds() - start;
    Usage after = usage(pid);
    report(messages, elapsed, before, after, usage(getpid()).cpu - own.cpu);
}

static void idle(int port, pid_t pid, int count) {
    make(16, 1, 1);
    int first = opened(port);
    usleep(200000);
    double before = usage(pid).now;
    int *fds = malloc(count * sizeof *fds);
    for (int i = 0; i < count; i++) fds[i] = opened(port);
    // (Each has said something once.)
    char echo[64];
    for (int i = 0; i < count; i++) send(fds[i], stream, frameSize, 0);
    for (int i = 0; i < count; i++) { while (recv(fds[i], echo, sizeof echo, 0) < 0 && errno == EAGAIN) usleep(100); }
    usleep(500000);
    printf("%.0f\t%.2f\n", usage(pid).now, (usage(pid).now - before) / count);
    close(first);
}

static void sample(pid_t pid, const char *path, int warm, int milliseconds) {
    int fd = open(path, O_RDWR | O_CREAT, 0600);
    if (fd < 0 || ftruncate(fd, 8)) die(path);
    volatile unsigned long long *counter = mmap(0, 8, PROT_READ, MAP_SHARED, fd, 0);
    double limit = seconds() + 20;
    while (!*counter) { if (seconds() > limit || kill(pid, 0)) { fprintf(stderr, "no messages\n"); exit(1); } usleep(1000); }
    // Until all connections are made: the count of messages a while doesn't change much any more.
    usleep(warm * 1000);
    double start = seconds();
    unsigned long long first = *counter;
    Usage before = usage(pid);
    usleep(milliseconds * 1000);
    unsigned long long last = *counter;
    Usage after = usage(pid);
    if (last == first) { fprintf(stderr, "it stopped\n"); exit(1); }
    report(last - first, seconds() - start, before, after, 0);
}

static void ceiling(int port, size_t size) {
    make(size, 0, 64);
    answerSize = frameSize + 4;
    int listener = socket(AF_INET, SOCK_STREAM, 0), one = 1;
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    if (bind(listener, (struct sockaddr *)&address, sizeof address) || listen(listener, 1024)) die("listen");
    queue = kqueue();
    struct kevent change, events[256];
    EV_SET(&change, listener, EVFILT_READ, EV_ADD, 0, 0, 0);
    kevent(queue, &change, 1, 0, 0, 0);
    puts("ready");
    fflush(stdout);
    unsigned char *buffer = malloc(1 << 20);
    while (1) {
        int ready = kevent(queue, 0, 0, events, 256, 0);
        for (int i = 0; i < ready; i++) {
            Peer *peer = events[i].udata;
            if (!peer) {
                peer = calloc(1, sizeof *peer);
                peer->fd = accept(listener, 0, 0);
                setsockopt(peer->fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
                setsockopt(peer->fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
                size_t have = 0;
                while (have < 4 || memcmp(buffer + have - 4, "\r\n\r\n", 4)) if (read(peer->fd, buffer + have++, 1) != 1) break;
                write(peer->fd, "HTTP/1.1 101 Switching Protocols\r\n\r\n", 36);
                fcntl(peer->fd, F_SETFL, fcntl(peer->fd, F_GETFL) | O_NONBLOCK);
                EV_SET(&change, peer->fd, EVFILT_READ, EV_ADD, 0, 0, peer);
                kevent(queue, &change, 1, 0, 0, 0);
                continue;
            }
            if (events[i].filter == EVFILT_WRITE) { peer->writes = 0; push(peer); continue; }
            ssize_t got = recv(peer->fd, buffer, 1 << 20, 0);
            if (got < 0 && errno == EAGAIN) continue;
            if (got <= 0) { close(peer->fd); free(peer); continue; }
            size_t all = peer->received + got;
            peer->received = all % answerSize;
            peer->owed += all / answerSize * frameSize;
            if (!peer->writes) push(peer);
        }
    }
}

int main(int count, char **a) {
    struct rlimit files = {8192, 8192};
    setrlimit(RLIMIT_NOFILE, &files);
    if (count == 8 && !strcmp(a[1], "load")) load(atoi(a[2]), atoi(a[3]), atol(a[4]), atoi(a[5]), atoi(a[6]), atoi(a[7]));
    else if (count == 5 && !strcmp(a[1], "idle")) idle(atoi(a[2]), atoi(a[3]), atoi(a[4]));
    else if (count == 6 && !strcmp(a[1], "sample")) sample(atoi(a[2]), a[3], atoi(a[4]), atoi(a[5]));
    else if (count == 4 && !strcmp(a[1], "ceiling")) ceiling(atoi(a[2]), atol(a[3]));
    else { fprintf(stderr, "see ws-load.c for the arguments\n"); return 2; }
}
