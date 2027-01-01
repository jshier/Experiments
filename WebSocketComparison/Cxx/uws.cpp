// uWebSockets:
//   ws-uws echo PORT [COUNTER [CERT KEY]]    its echo server, which counts messages in a file others can read
//                                            (with TLS it takes TLS_AES_128_GCM_SHA256 and X25519 only, which every client has, and says what the first connection got)
//   ws-uws memory                            its parser and its formatter, driven alone
#include "App.h"

#include <chrono>
#include <fcntl.h>
#include <libproc.h>
#include <openssl/ssl.h>
#include <string>
#include <sys/mman.h>
#include <unistd.h>
#include <vector>

struct PerSocket {};
static volatile uint64_t none, *counter = &none;

template <bool SSL> static void echo(int port, uWS::SocketContextOptions options) {
    uWS::TemplatedApp<SSL> app(options);
    if constexpr (SSL) {
        // One cipher and one key exchange for all: else rustls and OpenSSL ask for AES-256-GCM, others for AES-128-GCM.
        auto *context = (SSL_CTX *)app.getNativeHandle();
        if (!context || !SSL_CTX_set_ciphersuites(context, "TLS_AES_128_GCM_SHA256") || !SSL_CTX_set1_groups_list(context, "X25519")) exit(1);
        SSL_CTX_set_num_tickets(context, 0);
    }
    app.template ws<PerSocket>("/*", {
        .compression = uWS::DISABLED,
        .maxPayloadLength = 64 << 20,
        .idleTimeout = 0,
        .maxBackpressure = 0,
        .open = [](auto *ws) {
            static bool isTold = !SSL;
            if (isTold) return;
            isTold = true;
            auto *ssl = (struct ssl_st *)ws->getNativeHandle();
            printf("%s %s %s\n", SSL_get_version(ssl), SSL_get_cipher_name(ssl), SSL_get0_group_name(ssl));
            fflush(stdout);
        },
        .message = [](auto *ws, std::string_view message, uWS::OpCode code) { ws->send(message, code, false); *counter = *counter + 1; },
    }).listen("127.0.0.1", port, [](auto *listener) {
        if (!listener) exit(1);
        puts("ready");
        fflush(stdout);
    }).run();
}

// MARK: In memory

static size_t received;
struct Counting {
    static bool refusePayloadLength(uint64_t, uWS::WebSocketState<true> *, void *) { return false; }
    static bool refusePayloadLength(uint64_t, uWS::WebSocketState<false> *, void *) { return false; }
    template <bool S> static bool setCompressed(uWS::WebSocketState<S> *, void *) { return false; }
    template <bool S> static void forceClose(uWS::WebSocketState<S> *, void *, std::string_view) { abort(); }
    template <bool S> static bool handleFragment(char *data, size_t length, unsigned int, int code, bool, uWS::WebSocketState<S> *, void *) {
        // (As its context does for a whole message.)
        if (code == uWS::TEXT && !uWS::protocol::isValidUtf8((unsigned char *)data, length)) abort();
        received += length;
        return false;
    }
};

static uint64_t instructions() {
    rusage_info_v4 info;
    proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&info);
    return info.ri_instructions;
}

template <typename Setup, typename Work> static void measure(const char *job, const char *role, const char *kind, size_t size, size_t messages, Setup setup, Work work) {
    double ns = 1e300, count = 1e300;
    for (int round = 0; round < 4; round++) {
        setup();
        uint64_t i = instructions();
        auto start = std::chrono::steady_clock::now();
        work();
        ns = std::min(ns, std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now() - start).count() / messages);
        count = std::min(count, double(instructions() - i) / messages);
    }
    printf("uWebSockets\t%s\t%s\t%s\t%zu\t%.1f\t%.0f\n", job, role, kind, size, ns, count);
}

template <bool isServer> static void memory(size_t size, bool isText) {
    size_t batch = std::max<size_t>(1, (256 << 10) / (size + 14)), repeat = std::clamp<size_t>((16 << 20) / (size * batch), 4, 20), messages = batch * repeat;
    std::string payload, input;
    uint64_t x = 0x9E3779B97F4A7C15;
    for (size_t i = 0; i < size; i++) {
        x ^= x << 13; x ^= x >> 7; x ^= x << 17;
        payload += isText ? "the quick brown fox jumps over it; "[i % 35] : (char)x;
    }
    const char *kind = isText ? "text" : "binary", *role = isServer ? "server" : "client";
    auto code = isText ? uWS::TEXT : uWS::BINARY;
    std::vector<char> frame(size + 32);
    size_t length = uWS::protocol::formatMessage<!isServer>(frame.data(), payload.data(), size, code, size, false, true);
    for (size_t i = 0; i < batch; i++) input.append(frame.data(), length);
    // (It writes a little past both ends.)
    std::vector<std::vector<char>> copies(repeat, std::vector<char>(input.size() + 64));
    uWS::WebSocketState<isServer> state;
    measure("receive", role, kind, size, messages, [&] { for (auto &copy : copies) memcpy(copy.data() + 32, input.data(), input.size()); received = 0; }, [&] {
        for (auto &copy : copies) uWS::WebSocketProtocol<isServer, Counting>::consume(copy.data() + 32, (unsigned)input.size(), &state, nullptr);
        if (received != size * messages) abort();
    });
    std::vector<char> output((size + 14) * batch + 32);
    measure("send", role, kind, size, messages, [] {}, [&] {
        for (size_t r = 0; r < repeat; r++) {
            size_t at = 0;
            for (size_t i = 0; i < batch; i++) at += uWS::protocol::formatMessage<isServer>(output.data() + at, payload.data(), size, code, size, false, true);
            asm volatile("" : : "r"(output.data()) : "memory");
        }
    });
}

int main(int count, char **a) {
    if (count >= 2 && !strcmp(a[1], "memory")) {
        for (size_t size : {16, 125, 1024, 16384, 1 << 20})
            for (bool isText : {false, true}) { memory<false>(size, isText); memory<true>(size, isText); }
        return 0;
    }
    if (count < 3) return 2;
    if (count > 3) {
        int fd = open(a[3], O_RDWR | O_CREAT, 0600);
        if (fd < 0 || ftruncate(fd, 8)) return 1;
        counter = (volatile uint64_t *)mmap(nullptr, 8, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        *counter = 0;
    }
    if (count > 5) echo<true>(atoi(a[2]), {.key_file_name = a[5], .cert_file_name = a[4]});
    else echo<false>(atoi(a[2]), {});
}
