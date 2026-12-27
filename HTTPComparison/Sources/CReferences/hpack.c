// HPACK by the C libraries, as a connection does it: one coder for a sequence of field blocks. Each hands out fields as it does:
// ls-hpack copies them into a buffer, nghttp2 and cursed-http give views.

#include <stdlib.h>
#include <string.h>
#include "../../../TestData/cursed-http/include/hpack.h"
#include "CReferences.h"
#include "lshpack.h"
#include "nghttp2/nghttp2.h"

#define TABLE 4096

// MARK: - ls-hpack

uint64_t lshpack_decode(const uint8_t *bytes, const size_t *ends, size_t count) {
    static char out[0x10000];
    struct lshpack_dec decoder;
    lshpack_dec_init(&decoder);
    uint64_t hash = 0;
    const unsigned char *at = bytes;
    for (size_t i = 0; i < count; i++) {
        const unsigned char *end = bytes + ends[i];
        while (at < end) {
            struct lsxpack_header field;
            lsxpack_header_prepare_decode(&field, out, 0, sizeof out);
            if (lshpack_dec_decode(&decoder, &at, end, &field) != 0) { lshpack_dec_cleanup(&decoder); return 0; }
            hash = http_fold_decoded(hash, (const uint8_t *)field.buf + field.name_offset, field.name_len, field.val_len);
        }
    }
    lshpack_dec_cleanup(&decoder);
    return hash;
}

uint64_t lshpack_encode(const char *text, const uint32_t *offsets, const size_t *set_ends, size_t count, uint8_t *out, size_t capacity, size_t *ends) {
    struct lshpack_enc encoder;
    if (lshpack_enc_init(&encoder) != 0) return 0;
    unsigned char *to = out, *end = out + capacity;
    size_t field = 0;
    for (size_t i = 0; i < count; i++) {
        for (; field < set_ends[i]; field++) {
            const uint32_t *o = offsets + 3 * field;
            struct lsxpack_header header;
            lsxpack_header_set_offset2(&header, text + o[0], 0, o[1], o[1], o[2]);
            unsigned char *next = lshpack_enc_encode(&encoder, to, end, &header);
            if (next == to) { lshpack_enc_cleanup(&encoder); return 0; }
            to = next;
        }
        ends[i] = (size_t)(to - out);
    }
    lshpack_enc_cleanup(&encoder);
    return (uint64_t)(to - out);
}

// MARK: - nghttp2

uint64_t nghttp2_decode(const uint8_t *bytes, const size_t *ends, size_t count) {
    nghttp2_hd_inflater *inflater;
    if (nghttp2_hd_inflate_new(&inflater) != 0) return 0;
    uint64_t hash = 0;
    const uint8_t *at = bytes;
    for (size_t i = 0; i < count; i++) {
        const uint8_t *end = bytes + ends[i];
        for (;;) {
            nghttp2_nv field;
            int flags = 0;
            nghttp2_ssize n = nghttp2_hd_inflate_hd3(inflater, &field, &flags, at, (size_t)(end - at), 1);
            if (n < 0) { nghttp2_hd_inflate_del(inflater); return 0; }
            at += n;
            if (flags & NGHTTP2_HD_INFLATE_EMIT) hash = http_fold_decoded(hash, field.name, field.namelen, field.valuelen);
            if (flags & NGHTTP2_HD_INFLATE_FINAL) break;
        }
        nghttp2_hd_inflate_end_headers(inflater);
    }
    nghttp2_hd_inflate_del(inflater);
    return hash;
}

void *nghttp2_fields(const char *text, const uint32_t *offsets, size_t field_count) {
    nghttp2_nv *fields = calloc(field_count, sizeof *fields);
    for (size_t i = 0; i < field_count; i++) {
        const uint32_t *o = offsets + 3 * i;
        fields[i] = (nghttp2_nv){ .name = (uint8_t *)text + o[0], .namelen = o[1], .value = (uint8_t *)text + o[0] + o[1], .valuelen = o[2] };
    }
    return fields;
}

uint64_t nghttp2_encode(const void *fields, const size_t *set_ends, size_t count, uint8_t *out, size_t capacity, size_t *ends) {
    nghttp2_hd_deflater *deflater;
    if (nghttp2_hd_deflate_new(&deflater, TABLE) != 0) return 0;
    const nghttp2_nv *all = fields;
    size_t at = 0, field = 0;
    for (size_t i = 0; i < count; i++) {
        nghttp2_ssize n = nghttp2_hd_deflate_hd2(deflater, out + at, capacity - at, all + field, set_ends[i] - field);
        if (n < 0) { nghttp2_hd_deflate_del(deflater); return 0; }
        at += (size_t)n;
        field = set_ends[i];
        ends[i] = at;
    }
    nghttp2_hd_deflate_del(deflater);
    return at;
}

// MARK: - cursed-http

uint64_t cursed_decode(const uint8_t *bytes, const size_t *ends, size_t count) {
    static hp_dec decoder;
    static hp_field out[512];
    static uint8_t arena[1 << 16];
    hp_dec_init(&decoder, TABLE);
    uint64_t hash = 0;
    size_t start = 0;
    for (size_t i = 0; i < count; i++) {
        int flags = 0;
        int n = hp_decode_block(&decoder, bytes + start, ends[i] - start, out, 512, arena, sizeof arena, 1u << 20, &flags);
        if (n < 0) return 0;
        for (int j = 0; j < n; j++) hash = http_fold_decoded(hash, out[j].name, out[j].nlen, out[j].vlen);
        start = ends[i];
    }
    return hash;
}

uint64_t cursed_encode(const char *text, const uint32_t *offsets, const size_t *set_ends, size_t count, uint8_t *out, size_t capacity, size_t *ends) {
    static hp_enc encoder;
    hp_enc_init(&encoder, TABLE);
    uint8_t *to = out, *end = out + capacity;
    size_t field = 0;
    for (size_t i = 0; i < count; i++) {
        if (end - to < 16) return 0;
        to += hp_enc_begin(&encoder, to);
        for (; field < set_ends[i]; field++) {
            const uint32_t *o = offsets + 3 * field;
            if ((size_t)(end - to) < hp_enc_bound(o[1], o[2])) return 0;
            const uint8_t *name = (const uint8_t *)text + o[0];
            to += hp_enc_ifield(&encoder, to, name, o[1], name + o[1], o[2], 0);
        }
        ends[i] = (size_t)(to - out);
    }
    return (uint64_t)(to - out);
}
