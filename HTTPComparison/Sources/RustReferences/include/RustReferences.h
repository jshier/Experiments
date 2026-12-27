#pragma once
#include <stddef.h>
#include <stdint.h>
#include "CReferences.h"

/// ../../Rust/src, which `compare` builds. What's passed and returned is as CReferences.h says of the functions there.

uint64_t httparse_requests(const char *bytes, size_t count, const size_t *offsets, size_t heads);
uint64_t httparse_responses(const char *bytes, size_t count, const size_t *offsets, size_t heads);
uint64_t httparse_chunked(const char *bytes, size_t count, uint64_t *slices);
/// verilith-http's own interface; it refuses requests without `Host`.
uint64_t verilith_requests(const char *bytes, size_t count, const size_t *offsets, size_t heads);
uint64_t verilith_responses(const char *bytes, size_t count, const size_t *offsets, size_t heads);
/// verilith-http behind httparse's interface.
uint64_t verilith_httparse_requests(const char *bytes, size_t count, const size_t *offsets, size_t heads);
uint64_t verilith_httparse_responses(const char *bytes, size_t count, const size_t *offsets, size_t heads);
uint64_t verilith_chunked(const char *bytes, size_t count, char *copy);

uint64_t loona_decode(const uint8_t *bytes, const size_t *ends, size_t count);
uint64_t httlib_decode(const uint8_t *bytes, const size_t *ends, size_t count);
uint64_t loona_encode(const char *text, const uint32_t *offsets, const size_t *set_ends, size_t count, uint8_t *out, size_t capacity, size_t *ends);
uint64_t httlib_encode(const char *text, const uint32_t *offsets, const size_t *set_ends, size_t count, uint8_t *out, size_t capacity, size_t *ends);

// Value i is `bytes[starts[i] ..< ends[i]]`; what's read of each is folded. 0 if one is refused.
uint64_t httpdate_parse(const uint8_t *bytes, const size_t *starts, const size_t *ends, size_t count);
uint64_t httpdate_write(uint64_t first, uint64_t step, uint64_t count);
uint64_t url_parse(const uint8_t *bytes, const size_t *starts, const size_t *ends, size_t count);
uint64_t cookie_parse(const uint8_t *bytes, const size_t *starts, const size_t *ends, size_t count);
uint64_t sfv_dictionary(const uint8_t *bytes, size_t length, size_t count);
uint64_t sfv_list(const uint8_t *bytes, size_t length, size_t count);

void *h2_client_new(const http2_script *script);
uint64_t h2_client_exchanges(void *client, size_t count);
uint64_t h2_client_download(void *client);
uint64_t h2_client_upload(void *client);

/// quiche's QPACK, which has no dynamic table: sections alone.
uint64_t quiche_decode(const uint8_t *bytes, const size_t *section_ends, size_t count);
uint64_t quiche_encode(const char *text, const uint32_t *offsets, const size_t *set_ends, size_t count, uint8_t *out, size_t capacity, size_t *ends);
