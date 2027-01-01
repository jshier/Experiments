#pragma once
#include <stddef.h>
#include <stdint.h>

// MARK: - What every contestant computes

// All languages fold what they read the same way, so that equal results mean equal slices. `fold` is one rotate and one
// exclusive or.

static inline uint64_t http_fold(uint64_t hash, uint64_t value) { return (hash << 13 | hash >> 51) ^ value; }
/// A field of an HTTP/1 head: where its name begins (from the head's start), and both lengths.
static inline uint64_t http_fold_field(uint64_t hash, uint64_t name_offset, uint64_t name_length, uint64_t value_length) {
    return http_fold(hash, name_offset ^ name_length << 24 ^ value_length << 40);
}
/// A decoded field: its lengths, and its name's first byte.
static inline uint64_t http_fold_decoded(uint64_t hash, const uint8_t *name, uint64_t name_length, uint64_t value_length) {
    return http_fold(hash, name[0] ^ name_length << 8 ^ value_length << 32);
}

/// Instructions and cycles this process has retired.
void process_counts(uint64_t *instructions, uint64_t *cycles);
/// Counts allocations (of any zone, by any language) while on.
void count_mallocs(int is_on);
uint64_t malloc_count(void);

// MARK: - HTTP/1

// `heads` heads, head i starting at `bytes + offsets[i]`, each parsed from everything up to `count`, as in a connection's
// buffer: for each, its fields folded, then its target's length (or status, and reason's length), then its own length.
// 0 if one is refused.

uint64_t pico_requests(const char *bytes, size_t count, const size_t *offsets, size_t heads);
uint64_t pico_responses(const char *bytes, size_t count, const size_t *offsets, size_t heads);
uint64_t llhttp_requests(const char *bytes, size_t count, const size_t *offsets, size_t heads);
uint64_t llhttp_responses(const char *bytes, size_t count, const size_t *offsets, size_t heads);
/// These read up to 64 bytes past `bytes + count`.
uint64_t cursed_requests(const char *bytes, size_t count, const size_t *offsets, size_t heads);
uint64_t cursed_responses(const char *bytes, size_t count, const size_t *offsets, size_t heads);

/// A chunked body of `count` bytes: how many bytes of data it has, each slice's place and length folded into `slices`.
uint64_t llhttp_chunked(const char *bytes, size_t count, uint64_t *slices);
/// The same in place, in `copy`, which it fills first (it moves the data down over the chunks' sizes).
uint64_t pico_chunked(const char *bytes, size_t count, char *copy);
/// The same from `bytes` straight into `copy`: one pass, which is this decoder's faster way.
uint64_t cursed_chunked(const char *bytes, size_t count, char *copy);

// MARK: - HPACK and QPACK

// `count` field blocks decoded by one new decoder: block i is `bytes[ends[i - 1] ..< ends[i]]`. Every field folded, or 0.

uint64_t lshpack_decode(const uint8_t *bytes, const size_t *ends, size_t count);
uint64_t nghttp2_decode(const uint8_t *bytes, const size_t *ends, size_t count);
uint64_t cursed_decode(const uint8_t *bytes, const size_t *ends, size_t count);

// `count` field sets encoded by one new encoder: field j's name is `text[offsets[3j] ..< offsets[3j] + offsets[3j + 1]]` and its
// value the `offsets[3j + 2]` bytes after it; set i ends before field `set_ends[i]`. Block i ends at `out[ends[i]]`. How many
// bytes, or 0.

uint64_t lshpack_encode(const char *text, const uint32_t *offsets, const size_t *set_ends, size_t count, uint8_t *out, size_t capacity, size_t *ends);
uint64_t cursed_encode(const char *text, const uint32_t *offsets, const size_t *set_ends, size_t count, uint8_t *out, size_t capacity, size_t *ends);
/// nghttp2 takes an array of its own, made once by `nghttp2_fields`.
void *nghttp2_fields(const char *text, const uint32_t *offsets, size_t field_count);
uint64_t nghttp2_encode(const void *fields, const size_t *set_ends, size_t count, uint8_t *out, size_t capacity, size_t *ends);

// QPACK sections as a connection carries them: section i's instructions are `bytes[section_ends[i - 1] ..< instruction_ends[i]]`,
// the section `bytes[instruction_ends[i] ..< section_ends[i]]`, on stream 4i, acknowledged at once. `capacity` 0: static only.

uint64_t lsqpack_decode(const uint8_t *bytes, const size_t *instruction_ends, const size_t *section_ends, size_t count, unsigned capacity);
uint64_t nghttp3_decode(const uint8_t *bytes, const size_t *instruction_ends, const size_t *section_ends, size_t count, unsigned capacity);
uint64_t cursed_qpack_decode(const uint8_t *bytes, const size_t *instruction_ends, const size_t *section_ends, size_t count, unsigned capacity);

uint64_t lsqpack_encode(const char *text, const uint32_t *offsets, const size_t *set_ends, size_t count, unsigned capacity, uint8_t *out,
                        size_t out_capacity, size_t *instruction_ends, size_t *section_ends);
uint64_t cursed_qpack_encode(const char *text, const uint32_t *offsets, const size_t *set_ends, size_t count, unsigned capacity, uint8_t *out,
                             size_t out_capacity, size_t *instruction_ends, size_t *section_ends);
void *nghttp3_fields(const char *text, const uint32_t *offsets, size_t field_count);
uint64_t nghttp3_encode(const void *fields, const size_t *set_ends, size_t count, unsigned capacity, uint8_t *out, size_t out_capacity,
                        size_t *instruction_ends, size_t *section_ends);

// MARK: - Connections

/// A server's frames, their stream identifiers written before each use: `stream_offsets` says where.
typedef struct {
    uint8_t *bytes;
    size_t count;
    const size_t *stream_offsets;
    size_t stream_count;
} server_frames;

typedef struct {
    server_frames settings, response, head, data, last_data, windows;
} http2_script;

/// A client session past its opening, kept. What each run returns: the bytes of field values and data received, with the status; or
/// the body's bytes sent; 0 if anything failed.
void *nghttp2_client_new(const http2_script *script);
uint64_t nghttp2_client_exchanges(void *client, size_t count);
uint64_t nghttp2_client_download(void *client);
uint64_t nghttp2_client_upload(void *client);

/// cursed-http's h2.h, the same.
void *cursed_h2_client_new(const http2_script *script);
uint64_t cursed_h2_client_exchanges(void *client, size_t count);
uint64_t cursed_h2_client_download(void *client);
uint64_t cursed_h2_client_upload(void *client);

typedef struct {
    const uint8_t *control, *instructions, *response, *table_response, *head, *data;
    size_t control_count, instructions_count, response_count, table_response_count, head_count, data_count;
} http3_script;

void *nghttp3_client_new(const http3_script *script);
uint64_t nghttp3_client_exchanges(void *client, size_t count, int uses_table);
uint64_t nghttp3_client_download(void *client);
uint64_t nghttp3_client_upload(void *client);
