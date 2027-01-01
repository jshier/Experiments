// DelayRelay: a network path between two ports of this Mac, for what a loopback interface can't show: `../../../choices`.
//
// usage: DelayRelay DELAY-MS LOSS-PERCENT MBIT/S SEED LISTEN:TARGET...      (0 for no loss, and for no limit)
// On SIGUSR1 the connections there are fall silent, and nothing the clients send on them is acknowledged any more.
// With a loss below 0 every datagram is lost, and nothing of TCP: a network that blocks UDP.
//
// With DELAY_RELAY_MAXIMUM_DATAGRAM in the environment, larger datagrams are lost, as on a path whose links take no more: both ends find out what it carries.
//
// Carries TCP and UDP between 127.0.0.1's ports, each way DELAY-MS later. Prints "ready" once it listens, and runs until its input ends.
//
// UDP loses datagrams at random, others with each SEED, a number: one alone says little, as what is lost early may decide a whole run. TCP's segments can't be lost here, as each end
// of the relay is the kernel's own connection, so what a loss does to its reader is imitated: that part, and all that follows it on the connection, comes a round trip later. (How the
// sender slows down after it isn't.) The kernel accepts a connection at once, too, so its first bytes wait for the round trip that a SYN would have taken. Slow start is imitated
// likewise: ten segments in the first round trip, then twice as many in each that filled its window, and half after a loss. What waits at the narrowest place is 50 ms of its rate at
// most: more is lost, or for TCP held back.
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

enum { LISTENER = 1, DATAGRAMS, END, DATAGRAM_END };
enum { CHUNK = 4 * 1400, SEGMENT = 1400, FIRST_WINDOW = 10 * SEGMENT };

// A socket that's watched. For a TCP connection two that name each other; for UDP one for each client, which names its listener.
typedef struct Socket {
    int descriptor, kind, target, isPaused, isGone, isClosed;
    int silences;              // How many silences there had been when it came.
    unsigned stuckTurn;  // The last turn in which there was no room for its bytes: none after them may go first.
    struct Socket *other;
    struct Socket *previousClient;  // Another accepted before it.
    struct sockaddr_in client;
    uint64_t last, readyFrom;  // When the last bytes from here are due, and before which none are.
    uint64_t roundStart;        // The current round trip, what was sent in it, and what may be.
    size_t sentInRound, window;
    size_t inFlight;           // Bytes from here that haven't been passed on.
    int pieces;                // Pieces that name it: it's freed after them.
} Socket;

typedef struct Piece {
    struct Piece *next, *previous;
    uint64_t due;
    Socket *from;
    size_t count, sent;
    int isEnd;
    uint8_t bytes[];
} Piece;

static Piece *first, *last;
static int queue;
static uint64_t delay, freeAt[2], state;
static double loss, perByte;
static int blocksDatagrams;
static ssize_t largestDatagram = 65536;
static size_t mostInFlight = 16 << 20;
// Whether what there is has gone silent (SIGUSR1): nothing of it is passed on any more, nor refused, while what's new gets through, as after a change of networks.
static volatile sig_atomic_t silences;
static void silence(int signal) { (void)signal; silences++; }
static Socket *lastClient;
static const uint64_t longestQueue = 50000000;
static Socket *clients[4096];
static int clientCount;

static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static double chance(void) { state ^= state << 13; state ^= state >> 7; state ^= state << 17; return (state >> 11) * 0x1p-53; }
static struct sockaddr_in local(int port) { return (struct sockaddr_in){.sin_len = sizeof(struct sockaddr_in), .sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)}; }
static void fail(const char *call) { perror(call); exit(1); }

static void watch(Socket *s, int filter, int flags) {
    struct kevent change;
    EV_SET(&change, s->descriptor, filter, flags, 0, 0, s);
    kevent(queue, &change, 1, NULL, 0, NULL);
}

// What this end's kernel has is acknowledged, whether it's passed on or not: a client would take that for a server that thinks. So its acknowledgements go where nothing gets
// through, an interface that's down.
static void silenceClients(void) {
    static int seen;
    if (seen == silences) return;
    seen = silences;
    unsigned nowhere = if_nametoindex("gif0");
    for (Socket *s = lastClient; s; s = s->previousClient)
        // (One that the client has reset, which will be heard next, has no interface any more.)
        if (!s->isClosed && s->silences != seen && setsockopt(s->descriptor, IPPROTO_IP, IP_BOUND_IF, &nowhere, sizeof nowhere) && errno != EINVAL) fail("IP_BOUND_IF");
}

// A datagram: by chance, or as there is no room left at the narrowest place.
static int isLost(int direction) { return (loss > 0 && chance() < loss) || (perByte > 0 && freeAt[direction] > now() + longestQueue); }

static Socket *make(int descriptor, int kind, int target) {
    int buffer = 4 << 20, one = 1;
    if (descriptor < 0) fail("socket");
    fcntl(descriptor, F_SETFL, O_NONBLOCK);
    if (kind == DATAGRAMS || kind == DATAGRAM_END) setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &buffer, sizeof buffer);
    if (kind == END) setsockopt(descriptor, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    Socket *s = calloc(1, sizeof *s);
    *s = (Socket){.descriptor = descriptor, .kind = kind, .target = target, .window = FIRST_WINDOW, .silences = silences};
    watch(s, EVFILT_READ, EV_ADD);
    return s;
}

// Puts a piece where its time says: nearly always last.
static void add(Socket *from, const uint8_t *bytes, size_t count, uint64_t due, int isEnd) {
    Piece *p = malloc(sizeof *p + count);
    *p = (Piece){.due = due, .from = from, .count = count, .isEnd = isEnd};
    if (count) memcpy(p->bytes, bytes, count);
    from->pieces++;
    from->inFlight += count;
    Piece *before = last;
    while (before && before->due > due) before = before->previous;
    p->previous = before;
    p->next = before ? before->next : first;
    if (p->next) p->next->previous = p; else last = p;
    if (before) before->next = p; else first = p;
}

// When bytes that come now from one side are through: after those before them at the narrowest place, and the way.
static uint64_t dueTime(int direction, size_t count, uint64_t time) {
    if (perByte > 0) {
        if (freeAt[direction] < time) freeAt[direction] = time;
        freeAt[direction] += (uint64_t)(count * perByte);
        time = freeAt[direction];
    }
    return time + delay;
}

static void receive(Socket *s) {
    static uint8_t buffer[65536];
    if (s->kind == LISTENER) {
        int descriptor = accept(s->descriptor, NULL, NULL);
        if (descriptor < 0) return;
        Socket *client = make(descriptor, END, 0);
        int out = socket(AF_INET, SOCK_STREAM, 0);
        struct sockaddr_in name = local(s->target);
        if (connect(out, (struct sockaddr *)&name, sizeof name)) fail("connect");
        Socket *server = make(out, END, 1);
        client->other = server;
        client->previousClient = lastClient;
        lastClient = client;
        server->other = client;
        client->readyFrom = server->readyFrom = now() + 3 * delay;
        return;
    }
    if (s->kind == DATAGRAMS) {
        for (;;) {
            struct sockaddr_in from;
            socklen_t size = sizeof from;
            ssize_t count = recvfrom(s->descriptor, buffer, sizeof buffer, 0, (struct sockaddr *)&from, &size);
            if (count < 0) return;
            if (blocksDatagrams || count > largestDatagram) continue;
            Socket *client = NULL;
            for (int i = clientCount; i-- > 0 && !client;) if (clients[i]->client.sin_port == from.sin_port && clients[i]->other == s) client = clients[i];
            if (!client) {
                if (clientCount == 4096) fail("too many clients");
                int out = socket(AF_INET, SOCK_DGRAM, 0);
                struct sockaddr_in name = local(s->target);
                if (connect(out, (struct sockaddr *)&name, sizeof name)) fail("connect");
                client = clients[clientCount++] = make(out, DATAGRAM_END, 1);
                client->client = from;
                client->other = s;
            }
            if (isLost(0)) continue;
            // (Pieces from the listener's side are told by the client they're for: its `isEnd` is 2.)
            add(client, buffer, count, dueTime(0, count, now()), 2);
        }
    }
    if (s->kind == DATAGRAM_END) {
        for (;;) {
            ssize_t count = recv(s->descriptor, buffer, sizeof buffer, 0);
            if (count < 0) return;
            if (count > largestDatagram || isLost(1)) continue;
            add(s, buffer, count, dueTime(1, count, now()), 0);
        }
    }
    ssize_t count = read(s->descriptor, buffer, CHUNK);
    if (count < 0 && errno == EAGAIN) return;
    uint64_t time = now(), leaves = time;
    if (delay > 0) {
        // (A round trip that's over, and what it allows the next.)
        if (time >= s->roundStart + 2 * delay) {
            if (s->sentInRound >= s->window) s->window *= 2;
            s->roundStart = time; s->sentInRound = 0;
        }
        if (s->sentInRound >= s->window) {
            s->roundStart += 2 * delay; s->sentInRound = 0; s->window *= 2;
        }
        if (s->window > mostInFlight) s->window = mostInFlight;
        if (s->roundStart > leaves) leaves = s->roundStart;
        s->sentInRound += count > 0 ? count : 0;
    }
    uint64_t due = dueTime(s->target, count > 0 ? count : 0, leaves);
    if (due < s->readyFrom) due = s->readyFrom;
    if (due < s->last) due = s->last;
    for (ssize_t at = 0; loss > 0 && at < count; at += SEGMENT) if (chance() < loss) { due += 2 * delay; s->window = s->window / 2 > 2 * SEGMENT ? s->window / 2 : 2 * SEGMENT; break; }
    s->last = due;
    if (count <= 0) {
        watch(s, EVFILT_READ, EV_DELETE);
        return add(s, NULL, 0, due, 1);
    }
    add(s, buffer, count, due, 0);
    if (s->inFlight >= mostInFlight) { s->isPaused = 1; watch(s, EVFILT_READ, EV_DELETE); }
}

// Passes on what's due. Returns whether something is, for which there was no room.
static int deliver(void) {
    static unsigned turn = 0;
    turn++;
    int isStuck = 0;
    uint64_t time = now();
    for (Piece *p = first, *next; p && p->due <= time; p = next) {
        next = p->next;
        Socket *s = p->from;
        if (s->stuckTurn == turn) continue;
        if (s->silences != silences) {
            if (p->previous) p->previous->next = p->next; else first = p->next;
            if (p->next) p->next->previous = p->previous; else last = p->previous;
            free(p);
            continue;
        }
        if (s->kind == DATAGRAM_END) {
            if (p->isEnd == 2) send(s->descriptor, p->bytes, p->count, 0);
            else sendto(s->other->descriptor, p->bytes, p->count, 0, (struct sockaddr *)&s->client, sizeof s->client);
        } else if (p->isEnd) {
            // The end of one side's bytes; with both, the connection's.
            shutdown(s->other->descriptor, SHUT_WR);
            s->isGone = 1;
            if (s->other->isGone) { close(s->descriptor); close(s->other->descriptor); s->isClosed = s->other->isClosed = 1; }
        } else {
            ssize_t count = write(s->other->descriptor, p->bytes + p->sent, p->count - p->sent);
            if (count < 0 && errno == EAGAIN) count = 0;
            if (count >= 0) p->sent += count;
            if (count >= 0 && p->sent < p->count) { s->stuckTurn = turn; isStuck = 1; continue; }
        }
        s->inFlight -= p->count;
        s->pieces--;
        if (s->isPaused && s->inFlight < mostInFlight / 2) { s->isPaused = 0; watch(s, EVFILT_READ, EV_ADD); }
        if (p->previous) p->previous->next = p->next; else first = p->next;
        if (p->next) p->next->previous = p->previous; else last = p->previous;
        free(p);
    }
    return isStuck;
}

int main(int count, char **arguments) {
    if (count < 6) { fprintf(stderr, "usage: DelayRelay DELAY-MS LOSS-PERCENT MBIT/S SEED LISTEN:TARGET...\n"); return 2; }
    signal(SIGPIPE, SIG_IGN);
    signal(SIGUSR1, silence);
    delay = (uint64_t)(atof(arguments[1]) * 1e6);
    loss = atof(arguments[2]) / 100;
    if (loss < 0) { blocksDatagrams = 1; loss = 0; }
    if (getenv("DELAY_RELAY_MAXIMUM_DATAGRAM")) largestDatagram = atoi(getenv("DELAY_RELAY_MAXIMUM_DATAGRAM"));
    perByte = atof(arguments[3]) > 0 ? 8e3 / atof(arguments[3]) : 0;
    // (Neighbouring numbers are spread out, and none of them is 0, which would stay so.)
    state = (strtoull(arguments[4], NULL, 10) + 1) * 0x9E3779B97F4A7C15ull;
    for (int i = 0; i < 16; i++) chance();
    if (perByte > 0) mostInFlight = (size_t)((2 * delay + longestQueue) / perByte);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    if ((queue = kqueue()) < 0) fail("kqueue");
    for (int i = 5; i < count; i++) {
        int from, to, one = 1;
        if (sscanf(arguments[i], "%d:%d", &from, &to) != 2) { fprintf(stderr, "not LISTEN:TARGET: %s\n", arguments[i]); return 2; }
        struct sockaddr_in name = local(from);
        for (int isTCP = 0; isTCP < 2; isTCP++) {
            int s = socket(AF_INET, isTCP ? SOCK_STREAM : SOCK_DGRAM, 0);
            if (isTCP) setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
            if (bind(s, (struct sockaddr *)&name, sizeof name)) fail("bind");
            if (isTCP && listen(s, 1024)) fail("listen");
            make(s, isTCP ? LISTENER : DATAGRAMS, to);
        }
    }
    struct kevent input;
    EV_SET(&input, 0, EVFILT_READ, EV_ADD, 0, 0, NULL);
    kevent(queue, &input, 1, NULL, 0, NULL);
    puts("ready");
    fflush(stdout);
    for (;;) {
        silenceClients();
        int isStuck = deliver();
        struct kevent events[64];
        struct kevent timer;
        if (first) {
            uint64_t time = now(), left = first->due > time ? first->due - time : 1;
            // (Without room it's tried again in a while.)
            if (isStuck && left < 200000) left = 200000;
            // (Critical: others may be late by a tenth of their time.)
            EV_SET(&timer, 1, EVFILT_TIMER, EV_ADD | EV_ONESHOT, NOTE_NSECONDS | NOTE_CRITICAL, left, NULL);
        }
        int n = kevent(queue, &timer, first ? 1 : 0, events, 64, NULL);
        for (int i = 0; i < n; i++) {
            if (events[i].filter == EVFILT_TIMER || events[i].flags & EV_ERROR) continue;
            if (!events[i].udata) { char byte; if (read(0, &byte, 1) <= 0) return 0; continue; }
            receive(events[i].udata);
        }
    }
}
