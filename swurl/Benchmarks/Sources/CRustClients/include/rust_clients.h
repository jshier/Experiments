#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// `Rust/`'s clients, from the library `Rust/build` makes, loaded as it's asked for: the package builds without it.

typedef struct rust_client rust_client;

// `Options` in Rust/src/lib.rs.
typedef struct {
    const char *url, *roots;
    const uint8_t *body;
    size_t body_count;
    int32_t version;
    bool decodes, is_fresh;
    size_t width;
    bool has_threads;
} rust_client_options;

// Whether the library is there.
bool rust_clients_load(const char *library);
// Null if the client can't do it. Never freed.
rust_client *rust_client_make(const char *name, const rust_client_options *options);
int64_t rust_client_run(rust_client *client, size_t count);
bool rust_client_is_asked(rust_client *client);
