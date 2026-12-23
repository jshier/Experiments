#include "ccurl.h"
#include <curl/curl.h>
#include <dlfcn.h>
#include <stdlib.h>

struct ccurl {
    CURL *curl;
    __typeof__(&curl_easy_perform) perform;
    __typeof__(&curl_easy_getinfo) getinfo;
    long received;
};

static size_t receive(char *bytes, size_t size, size_t count, void *context) {
    (void)bytes;
    ((ccurl *)context)->received += (long)(size * count);
    return size * count;
}

ccurl *ccurl_make(const ccurl_options *options) {
    __typeof__(&curl_easy_init) init = curl_easy_init;
    __typeof__(&(curl_easy_setopt)) setopt = (curl_easy_setopt);
    ccurl *handle = calloc(1, sizeof *handle);
    handle->perform = curl_easy_perform;
    handle->getinfo = (curl_easy_getinfo);
    if (options->library) {
        void *library = dlopen(options->library, RTLD_NOW | RTLD_LOCAL);
        if (!library) return NULL;
        init = (__typeof__(init))dlsym(library, "curl_easy_init");
        setopt = (__typeof__(setopt))dlsym(library, "curl_easy_setopt");
        handle->perform = (__typeof__(handle->perform))dlsym(library, "curl_easy_perform");
        handle->getinfo = (__typeof__(handle->getinfo))dlsym(library, "curl_easy_getinfo");
    }
    CURL *curl = handle->curl = init();
    setopt(curl, CURLOPT_WRITEFUNCTION, receive);
    setopt(curl, CURLOPT_WRITEDATA, handle);
    // The tool's receive buffer.
    setopt(curl, CURLOPT_BUFFERSIZE, 102400L);
    setopt(curl, CURLOPT_NOPROXY, "*");
    setopt(curl, CURLOPT_NOSIGNAL, 1L);
    setopt(curl, CURLOPT_URL, options->url);
    setopt(curl, CURLOPT_HTTP_VERSION, options->version);
    if (options->roots) setopt(curl, CURLOPT_CAINFO, options->roots);
    if (options->accepts) setopt(curl, CURLOPT_ACCEPT_ENCODING, "");
    if (options->body) {
        setopt(curl, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)options->body_size);
        setopt(curl, CURLOPT_POSTFIELDS, options->body);
    }
    return handle;
}

long ccurl_run(ccurl *handle) {
    handle->received = 0;
    return handle->perform(handle->curl) == CURLE_OK ? handle->received : -1;
}

static long info(ccurl *handle, CURLINFO which) {
    long value = 0;
    handle->getinfo(handle->curl, which, &value);
    return value;
}

long ccurl_status(ccurl *handle) { return info(handle, CURLINFO_RESPONSE_CODE); }
long ccurl_http_version(ccurl *handle) { return info(handle, CURLINFO_HTTP_VERSION); }
