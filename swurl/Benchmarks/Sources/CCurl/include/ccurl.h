#pragma once
#include <stddef.h>

// A libcurl easy handle that keeps its connection from one request to the next and counts the bytes it receives. The library is
// macOS's, or another given by its path: brew's has the same symbols, so only one of them can be linked.
typedef struct ccurl ccurl;

typedef struct {
    const char *library;    // NULL for macOS's
    const char *url;
    const char *roots;      // a PEM file, or NULL
    long version;           // CURL_HTTP_VERSION_…
    int accepts;            // asks for compression, and decompresses
    int fresh;              // a connection for each request, and a whole TLS handshake for each
    const void *body;       // to POST, or NULL; kept by the caller
    size_t body_size;
} ccurl_options;

// NULL if the library can't be loaded.
ccurl *ccurl_make(const ccurl_options *options);
// Makes the request: the size of the response's body, or -1 on failure.
long ccurl_run(ccurl *handle);
// The last response's: 200, and 2, 3, 30 (HTTP/3) and so on, as CURL_HTTP_VERSION_…
long ccurl_status(ccurl *handle);
long ccurl_http_version(ccurl *handle);

// Handles that take turns side by side: libcurl's multi interface.
typedef struct ccurl_batch ccurl_batch;

// By `any`'s library, with room for `width` handles.
ccurl_batch *ccurl_batch_make(ccurl *any, int width);
void ccurl_batch_add(ccurl_batch *batch, ccurl *handle);
// Makes so many requests, one at a time with each handle: the sum of the bodies' sizes, or -1 on failure.
long ccurl_batch_run(ccurl_batch *batch, long count);
