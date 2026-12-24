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
    if (options->fresh) {
        setopt(curl, CURLOPT_FORBID_REUSE, 1L);
        setopt(curl, CURLOPT_FRESH_CONNECT, 1L);
        setopt(curl, CURLOPT_SSL_SESSIONID_CACHE, 0L);
    }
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

struct ccurl_batch {
    CURLM *multi;
    __typeof__(&curl_multi_add_handle) add;
    __typeof__(&curl_multi_remove_handle) remove;
    __typeof__(&curl_multi_perform) perform;
    __typeof__(&curl_multi_poll) poll;
    __typeof__(&curl_multi_info_read) read;
    __typeof__(&(curl_easy_setopt)) setopt;
    int count;
    ccurl *handles[];
};

ccurl_batch *ccurl_batch_make(ccurl *any, int width) {
    ccurl_batch *batch = calloc(1, sizeof *batch + (size_t)width * sizeof(ccurl *));
    // The library the handles are from.
    Dl_info info;
    if (!dladdr((void *)any->perform, &info)) return NULL;
    void *library = dlopen(info.dli_fname, RTLD_NOW | RTLD_LOCAL);
    if (!library) return NULL;
    batch->multi = ((__typeof__(&curl_multi_init))dlsym(library, "curl_multi_init"))();
    batch->add = (__typeof__(batch->add))dlsym(library, "curl_multi_add_handle");
    batch->remove = (__typeof__(batch->remove))dlsym(library, "curl_multi_remove_handle");
    batch->perform = (__typeof__(batch->perform))dlsym(library, "curl_multi_perform");
    batch->poll = (__typeof__(batch->poll))dlsym(library, "curl_multi_poll");
    batch->read = (__typeof__(batch->read))dlsym(library, "curl_multi_info_read");
    batch->setopt = (__typeof__(batch->setopt))dlsym(library, "curl_easy_setopt");
    __typeof__(&(curl_multi_setopt)) setopt = (__typeof__(setopt))dlsym(library, "curl_multi_setopt");
    setopt(batch->multi, CURLMOPT_PIPELINING, (long)CURLPIPE_MULTIPLEX);
    return batch;
}

void ccurl_batch_add(ccurl_batch *batch, ccurl *handle) {
    batch->setopt(handle->curl, CURLOPT_PIPEWAIT, 1L);
    batch->setopt(handle->curl, CURLOPT_PRIVATE, handle);
    batch->handles[batch->count++] = handle;
}

long ccurl_batch_run(ccurl_batch *batch, long count) {
    long left = count, sum = 0;
    int running = 0, open = 0;
    for (int index = 0; index < batch->count && left > 0; index++, left--, open++) {
        batch->handles[index]->received = 0;
        if (batch->add(batch->multi, batch->handles[index]->curl)) return -1;
    }
    while (open > 0) {
        if (batch->perform(batch->multi, &running)) return -1;
        int queued, again = 0;
        CURLMsg *message;
        while ((message = batch->read(batch->multi, &queued))) {
            if (message->msg != CURLMSG_DONE) continue;
            CURL *curl = message->easy_handle;
            if (message->data.result != CURLE_OK) return -1;
            for (int index = 0; index < batch->count; index++) {
                ccurl *handle = batch->handles[index];
                if (handle->curl != curl) continue;
                sum += handle->received;
                handle->received = 0;
                break;
            }
            batch->remove(batch->multi, curl);
            open--;
            if (left > 0) {
                left--;
                open++;
                again = 1;
                if (batch->add(batch->multi, curl)) return -1;
            }
        }
        if (open > 0 && !again && batch->poll(batch->multi, NULL, 0, 1000, NULL)) return -1;
    }
    return sum;
}
