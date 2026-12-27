// The request every client sends, and the runs' sizes: as HTTPBytes' HTTP/2 and HTTP/3 client benchmarks have them.

#pragma once
#include <stdlib.h>
#include <string.h>
#include "CReferences.h"

#define ROUNDS 63 // of 16 frames
#define FRAME 16384
#define BODY ((size_t)ROUNDS * 16 * FRAME)

#define FIELD(NAME, VALUE) { (uint8_t *)NAME, (uint8_t *)VALUE, sizeof NAME - 1, sizeof VALUE - 1, COPY_NOTHING }
#define REQUEST(METHOD)                                                                                                 \
    { FIELD(":method", METHOD), FIELD(":scheme", "https"), FIELD(":authority", "example.com"), FIELD(":path", "/index.html"), \
      FIELD("user-agent", "benchmark/1.0"), FIELD("accept", "*/*") }

static inline void address(const server_frames *frames, uint32_t stream) {
    uint32_t big = __builtin_bswap32(stream);
    for (size_t i = 0; i < frames->stream_count; i++) memcpy(frames->bytes + frames->stream_offsets[i], &big, 4);
}

/// `:status`'s number, or a field value's length: what a client's runs add up.
static inline uint64_t field_weight(const uint8_t *name, const uint8_t *value, size_t value_length) {
    if (name[0] != ':') return value_length;
    return (uint64_t)(value[0] - '0') * 100 + (uint64_t)(value[1] - '0') * 10 + (uint64_t)(value[2] - '0');
}
