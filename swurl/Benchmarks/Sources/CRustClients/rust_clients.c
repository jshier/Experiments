#include "rust_clients.h"
#include <dlfcn.h>

static rust_client *(*make)(const char *, const rust_client_options *);
static int64_t (*run)(rust_client *, size_t);
static bool (*is_asked)(rust_client *);

bool rust_clients_load(const char *library) {
    void *handle = dlopen(library, RTLD_NOW | RTLD_LOCAL);
    if (!handle) return false;
    make = dlsym(handle, "client_make");
    run = dlsym(handle, "client_run");
    is_asked = dlsym(handle, "client_is_asked");
    return make && run && is_asked;
}

rust_client *rust_client_make(const char *name, const rust_client_options *options) { return make(name, options); }
int64_t rust_client_run(rust_client *client, size_t count) { return run(client, count); }
bool rust_client_is_asked(rust_client *client) { return is_asked(client); }
