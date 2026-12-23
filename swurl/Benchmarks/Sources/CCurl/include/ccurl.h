#pragma once
#include <stddef.h>

// A libcurl easy handle that keeps its connection from one request to the next and counts the bytes it receives.
typedef struct ccurl ccurl;
ccurl *ccurl_make(void);
void ccurl_free(ccurl *handle);
// Requests `url`; the body's size, or -1 on failure. With `accepts`, asks for compression and decompresses. With `body`,
// POSTs it.
long ccurl_get(ccurl *handle, const char *url, int accepts, const void *body, size_t body_size);
const char *ccurl_version(void);
