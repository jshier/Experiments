// libcurl's WebSockets (curl_ws_send, curl_ws_recv) by blocking calls on a connection of its own (CONNECT_ONLY 2), as its documentation has it:
//   ws-curl client PORT SIZE IN-FLIGHT 1 [CA]
#include <curl/curl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static CURL *curl;
static curl_socket_t fd;

static void check(CURLcode code) { if (code) { fprintf(stderr, "%s\n", curl_easy_strerror(code)); exit(1); } }
static void ready(short events) { struct pollfd p = {fd, events, 0}; poll(&p, 1, -1); }

static void sendAll(const char *payload, size_t size) {
    size_t done = 0;
    while (1) {
        size_t sent = 0;
        CURLcode code = curl_ws_send(curl, payload + done, size - done, &sent, 0, CURLWS_BINARY);
        done += sent;
        if (code == CURLE_OK) { if (done == size) return; continue; }
        if (code != CURLE_AGAIN) check(code);
        ready(POLLOUT);
    }
}

int main(int count, char **a) {
    if (count < 6 || atoi(a[5]) != 1) return 2;
    size_t size = atol(a[3]);
    char url[64], *payload = malloc(size), *buffer = malloc(256 << 10);
    memset(payload, 'a', size);
    curl_global_init(CURL_GLOBAL_DEFAULT);
    curl = curl_easy_init();
    snprintf(url, sizeof url, count > 6 ? "wss://localhost:%s/" : "ws://127.0.0.1:%s/", a[2]);
    curl_easy_setopt(curl, CURLOPT_URL, url);
    curl_easy_setopt(curl, CURLOPT_CONNECT_ONLY, 2L);
    if (count > 6) curl_easy_setopt(curl, CURLOPT_CAINFO, a[6]);
    check(curl_easy_perform(curl));
    curl_easy_getinfo(curl, CURLINFO_ACTIVESOCKET, &fd);
    for (int i = 0; i < atoi(a[4]); i++) sendAll(payload, size);
    while (1) {
        size_t got = 0, all = 0;
        const struct curl_ws_frame *meta;
        do {
            CURLcode code = curl_ws_recv(curl, buffer, 256 << 10, &got, &meta);
            if (code == CURLE_AGAIN) { ready(POLLIN); continue; }
            check(code);
            all += got;
            if (!meta->bytesleft) break;
        } while (1);
        if (all != size) { fprintf(stderr, "another size\n"); return 1; }
        sendAll(payload, size);
    }
}
