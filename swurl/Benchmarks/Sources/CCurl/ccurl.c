#include "ccurl.h"
#include <curl/curl.h>
#include <stdlib.h>

struct ccurl {
    CURL *curl;
    long received;
};

static size_t receive(char *bytes, size_t size, size_t count, void *context) {
    (void)bytes;
    ((ccurl *)context)->received += (long)(size * count);
    return size * count;
}

ccurl *ccurl_make(void) {
    ccurl *handle = calloc(1, sizeof *handle);
    handle->curl = curl_easy_init();
    curl_easy_setopt(handle->curl, CURLOPT_WRITEFUNCTION, receive);
    curl_easy_setopt(handle->curl, CURLOPT_WRITEDATA, handle);
    // The tool's receive buffer.
    curl_easy_setopt(handle->curl, CURLOPT_BUFFERSIZE, 102400L);
    curl_easy_setopt(handle->curl, CURLOPT_NOPROXY, "*");
    return handle;
}

void ccurl_free(ccurl *handle) {
    curl_easy_cleanup(handle->curl);
    free(handle);
}

long ccurl_get(ccurl *handle, const char *url, int accepts, const void *body, size_t body_size) {
    handle->received = 0;
    curl_easy_setopt(handle->curl, CURLOPT_URL, url);
    curl_easy_setopt(handle->curl, CURLOPT_ACCEPT_ENCODING, accepts ? "" : NULL);
    if (body) {
        curl_easy_setopt(handle->curl, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)body_size);
        curl_easy_setopt(handle->curl, CURLOPT_POSTFIELDS, body);
    } else {
        curl_easy_setopt(handle->curl, CURLOPT_HTTPGET, 1L);
    }
    return curl_easy_perform(handle->curl) == CURLE_OK ? handle->received : -1;
}

const char *ccurl_version(void) { return curl_version(); }
