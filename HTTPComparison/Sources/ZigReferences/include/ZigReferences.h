#pragma once
#include <stddef.h>
#include <stdint.h>

/// ../../Zig/hparse_references.zig, which `compare` builds: as CReferences.h's functions for HTTP/1 heads.
uint64_t hparse_requests(const char *bytes, size_t count, const size_t *offsets, size_t heads);
uint64_t hparse_responses(const char *bytes, size_t count, const size_t *offsets, size_t heads);
