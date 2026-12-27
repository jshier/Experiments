#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// ada's `url_aggregator` (one string and offsets into it) of each URL: value i is `bytes[starts[i] ..< ends[i]]`. The lengths of the host, path, and
/// query (with its `?`), and the port, folded; 0 if one is refused.
uint64_t ada_urls(const uint8_t *bytes, const size_t *starts, const size_t *ends, size_t count);

#ifdef __cplusplus
}
#endif
