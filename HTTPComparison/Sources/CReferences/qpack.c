// QPACK by the C libraries, as a connection does it: the encoder stream's instructions before each section, and each section that used
// the table acknowledged at once.

#include <stdlib.h>
#include <string.h>
#include "../../../TestData/cursed-http/include/qpack.h"
#include "CReferences.h"
#include "lsqpack.h"
#include "lsxpack_header.h"
#include "nghttp3/nghttp3.h"

/// A Section Acknowledgment (RFC 9204 §4.4.1) for `stream`.
static size_t acknowledgment(uint8_t *out, uint64_t stream) {
    if (stream < 127) { out[0] = (uint8_t)(0x80 | stream); return 1; }
    out[0] = 0xFF;
    uint64_t rest = stream - 127;
    size_t n = 1;
    while (rest >= 128) { out[n++] = (uint8_t)(rest | 0x80); rest >>= 7; }
    out[n++] = (uint8_t)rest;
    return n;
}

// MARK: - ls-qpack

typedef struct {
    struct lsxpack_header header;
    uint64_t hash;
    char buffer[0x10000];
} lsqpack_reading;

static void on_unblocked(void *context) { (void)context; }

static struct lsxpack_header *on_prepare(void *context, struct lsxpack_header *header, size_t space) {
    lsqpack_reading *r = context;
    if (space > sizeof r->buffer) return NULL;
    if (header) { header->val_len = (lsxpack_strlen_t)space; return header; }
    lsxpack_header_prepare_decode(&r->header, r->buffer, 0, space);
    return &r->header;
}

static int on_field(void *context, struct lsxpack_header *field) {
    lsqpack_reading *r = context;
    r->hash = http_fold_decoded(r->hash, (const uint8_t *)field->buf + field->name_offset, field->name_len, field->val_len);
    return 0;
}

static const struct lsqpack_dec_hset_if lsqpack_callbacks = {
    .dhi_unblocked = on_unblocked, .dhi_prepare_decode = on_prepare, .dhi_process_header = on_field,
};

uint64_t lsqpack_decode(const uint8_t *bytes, const size_t *instruction_ends, const size_t *section_ends, size_t count, unsigned capacity) {
    static lsqpack_reading reading;
    struct lsqpack_dec decoder;
    lsqpack_dec_init(&decoder, NULL, capacity, 100, &lsqpack_callbacks, 0);
    reading.hash = 0;
    size_t start = 0;
    int is_good = 1;
    for (size_t i = 0; i < count && is_good; i++) {
        if (instruction_ends[i] > start) is_good = lsqpack_dec_enc_in(&decoder, bytes + start, instruction_ends[i] - start) == 0;
        const unsigned char *at = bytes + instruction_ends[i];
        size_t size = section_ends[i] - instruction_ends[i];
        unsigned char ack[LSQPACK_LONGEST_HEADER_ACK];
        size_t ack_size = sizeof ack;
        is_good = is_good && lsqpack_dec_header_in(&decoder, &reading, 4 * i, size, &at, size, ack, &ack_size) == LQRHS_DONE;
        start = section_ends[i];
    }
    lsqpack_dec_cleanup(&decoder);
    return is_good ? reading.hash : 0;
}

uint64_t lsqpack_encode(const char *text, const uint32_t *offsets, const size_t *set_ends, size_t count, unsigned capacity, uint8_t *out,
                        size_t out_capacity, size_t *instruction_ends, size_t *section_ends) {
    static unsigned char lines[0x10000];
    struct lsqpack_enc encoder;
    unsigned char capacity_instruction[LSQPACK_LONGEST_SDTC];
    size_t instruction_size = sizeof capacity_instruction;
    lsqpack_enc_preinit(&encoder, NULL);
    if (lsqpack_enc_init(&encoder, NULL, capacity, capacity, capacity ? 100 : 0, 0, capacity ? capacity_instruction : NULL,
                         capacity ? &instruction_size : NULL) != 0) return 0;
    uint8_t *to = out, *end = out + out_capacity;
    if (capacity) { memcpy(to, capacity_instruction, instruction_size); to += instruction_size; }
    size_t field = 0;
    for (size_t i = 0; i < count; i++) {
        uint64_t stream = 4 * i;
        if (lsqpack_enc_start_header(&encoder, stream, 0) != 0) goto fail;
        size_t line_count = 0;
        for (; field < set_ends[i]; field++) {
            const uint32_t *o = offsets + 3 * field;
            struct lsxpack_header header;
            lsxpack_header_set_offset2(&header, text + o[0], 0, o[1], o[1], o[2]);
            size_t instruction_count = (size_t)(end - to), added = sizeof lines - line_count;
            if (lsqpack_enc_encode(&encoder, to, &instruction_count, lines + line_count, &added, &header, 0) != LQES_OK) goto fail;
            to += instruction_count;
            line_count += added;
        }
        instruction_ends[i] = (size_t)(to - out);
        unsigned char prefix[32];
        ssize_t prefix_size = lsqpack_enc_end_header(&encoder, prefix, sizeof prefix, NULL);
        if (prefix_size <= 0 || (size_t)(end - to) < (size_t)prefix_size + line_count) goto fail;
        memcpy(to, prefix, (size_t)prefix_size);
        memcpy(to + prefix_size, lines, line_count);
        to += (size_t)prefix_size + line_count;
        section_ends[i] = (size_t)(to - out);
        if (prefix[0] != 0) {
            uint8_t ack[16];
            if (lsqpack_enc_decoder_in(&encoder, ack, acknowledgment(ack, stream)) != 0) goto fail;
        }
    }
    lsqpack_enc_cleanup(&encoder);
    return (uint64_t)(to - out);
fail:
    lsqpack_enc_cleanup(&encoder);
    return 0;
}

// MARK: - nghttp3

uint64_t nghttp3_decode(const uint8_t *bytes, const size_t *instruction_ends, const size_t *section_ends, size_t count, unsigned capacity) {
    const nghttp3_mem *memory = nghttp3_mem_default();
    nghttp3_qpack_decoder *decoder;
    nghttp3_qpack_stream_context *context;
    if (nghttp3_qpack_decoder_new(&decoder, capacity, 100, memory) != 0) return 0;
    if (nghttp3_qpack_stream_context_new(&context, 0, memory) != 0) return 0;
    uint64_t hash = 0;
    size_t start = 0;
    int is_good = 1;
    for (size_t i = 0; i < count && is_good; i++) {
        size_t n = instruction_ends[i] - start;
        if (n && nghttp3_qpack_decoder_read_encoder(decoder, bytes + start, n) != (nghttp3_ssize)n) is_good = 0;
        nghttp3_qpack_stream_context_reset(context);
        const uint8_t *at = bytes + instruction_ends[i], *end = bytes + section_ends[i];
        while (is_good) {
            nghttp3_qpack_nv field;
            uint8_t flags = 0;
            nghttp3_ssize used = nghttp3_qpack_decoder_read_request(decoder, context, &field, &flags, at, (size_t)(end - at), 1);
            if (used < 0 || flags & NGHTTP3_QPACK_DECODE_FLAG_BLOCKED) { is_good = 0; break; }
            at += used;
            if (flags & NGHTTP3_QPACK_DECODE_FLAG_EMIT) {
                nghttp3_vec name = nghttp3_rcbuf_get_buf(field.name), value = nghttp3_rcbuf_get_buf(field.value);
                hash = http_fold_decoded(hash, name.base, name.len, value.len);
                nghttp3_rcbuf_decref(field.name);
                nghttp3_rcbuf_decref(field.value);
            }
            if (flags & NGHTTP3_QPACK_DECODE_FLAG_FINAL) break;
        }
        // (The decoder stream, written as it would be sent.)
        size_t size = nghttp3_qpack_decoder_get_decoder_streamlen2(decoder);
        if (size) {
            uint8_t feedback[256];
            nghttp3_buf buffer = { .begin = feedback, .end = feedback + sizeof feedback, .pos = feedback, .last = feedback };
            if (size > sizeof feedback) is_good = 0;
            else nghttp3_qpack_decoder_write_decoder(decoder, &buffer);
        }
        start = section_ends[i];
    }
    nghttp3_qpack_stream_context_del(context);
    nghttp3_qpack_decoder_del(decoder);
    return is_good ? hash : 0;
}

void *nghttp3_fields(const char *text, const uint32_t *offsets, size_t field_count) {
    nghttp3_nv *fields = calloc(field_count, sizeof *fields);
    for (size_t i = 0; i < field_count; i++) {
        const uint32_t *o = offsets + 3 * i;
        fields[i] = (nghttp3_nv){ .name = (uint8_t *)text + o[0], .namelen = o[1], .value = (uint8_t *)text + o[0] + o[1], .valuelen = o[2] };
    }
    return fields;
}

uint64_t nghttp3_encode(const void *fields, const size_t *set_ends, size_t count, unsigned capacity, uint8_t *out, size_t out_capacity,
                        size_t *instruction_ends, size_t *section_ends) {
    const nghttp3_mem *memory = nghttp3_mem_default();
    static nghttp3_buf prefix, lines, instructions; // kept: they grow to what a section needs once
    nghttp3_qpack_encoder *encoder;
    if (nghttp3_qpack_encoder_new2(&encoder, capacity, 0x9E3779B97F4A7C15, memory) != 0) return 0;
    if (capacity) {
        nghttp3_qpack_encoder_set_max_dtable_capacity(encoder, capacity);
        nghttp3_qpack_encoder_set_max_blocked_streams(encoder, 100);
    }
    const nghttp3_nv *all = fields;
    uint8_t *to = out;
    size_t field = 0;
    int is_good = 1;
    for (size_t i = 0; i < count && is_good; i++) {
        int64_t stream = (int64_t)(4 * i);
        nghttp3_buf_reset(&prefix);
        nghttp3_buf_reset(&lines);
        nghttp3_buf_reset(&instructions);
        if (nghttp3_qpack_encoder_encode(encoder, &prefix, &lines, &instructions, stream, all + field, set_ends[i] - field) != 0) { is_good = 0; break; }
        field = set_ends[i];
        size_t sizes[3] = { nghttp3_buf_len(&instructions), nghttp3_buf_len(&prefix), nghttp3_buf_len(&lines) };
        if (out_capacity - (size_t)(to - out) < sizes[0] + sizes[1] + sizes[2]) { is_good = 0; break; }
        memcpy(to, instructions.pos, sizes[0]);
        instruction_ends[i] = (size_t)(to - out) + sizes[0];
        memcpy(to + sizes[0], prefix.pos, sizes[1]);
        memcpy(to + sizes[0] + sizes[1], lines.pos, sizes[2]);
        to += sizes[0] + sizes[1] + sizes[2];
        section_ends[i] = (size_t)(to - out);
        if (prefix.pos[0] != 0) {
            uint8_t ack[16];
            if (nghttp3_qpack_encoder_read_decoder(encoder, ack, acknowledgment(ack, (uint64_t)stream)) < 0) is_good = 0;
        }
    }
    nghttp3_qpack_encoder_del(encoder);
    return is_good ? (uint64_t)(to - out) : 0;
}

// MARK: - cursed-http

uint64_t cursed_qpack_decode(const uint8_t *bytes, const size_t *instruction_ends, const size_t *section_ends, size_t count, unsigned capacity) {
    static qp_dec decoder;
    static hp_field out[512];
    static uint8_t arena[1 << 16], feedback[256];
    qp_dec_init(&decoder, capacity);
    uint64_t hash = 0;
    size_t start = 0;
    for (size_t i = 0; i < count; i++) {
        if (instruction_ends[i] > start) {
            int used = qp_dec_encoder(&decoder, bytes + start, instruction_ends[i] - start);
            if (used < 0 || (size_t)used != instruction_ends[i] - start) return 0;
        }
        int flags = 0;
        int n = qp_decode_section(&decoder, 4 * i, bytes + instruction_ends[i], section_ends[i] - instruction_ends[i], out, 512, arena, sizeof arena,
                                  1u << 20, &flags);
        if (n < 0) return 0;
        for (int j = 0; j < n; j++) hash = http_fold_decoded(hash, out[j].name, out[j].nlen, out[j].vlen);
        qp_dec_feedback(&decoder, feedback, sizeof feedback);
        start = section_ends[i];
    }
    return hash;
}

uint64_t cursed_qpack_encode(const char *text, const uint32_t *offsets, const size_t *set_ends, size_t count, unsigned capacity, uint8_t *out,
                             size_t out_capacity, size_t *instruction_ends, size_t *section_ends) {
    static qp_enc encoder;
    static unsigned char lines[0x10000];
    uint8_t *to = out, *end = out + out_capacity;
    size_t field = 0;
    if (capacity) {
        qp_enc_init(&encoder);
        qp_enc_settings(&encoder, capacity, 100);
    }
    for (size_t i = 0; i < count; i++) {
        uint64_t stream = 4 * i;
        if (!capacity) {
            instruction_ends[i] = (size_t)(to - out);
            if (end - to < 16) return 0;
            to += qp_enc_prefix(to);
            for (; field < set_ends[i]; field++) {
                const uint32_t *o = offsets + 3 * field;
                if ((size_t)(end - to) < qp_enc_bound(o[1], o[2])) return 0;
                const uint8_t *name = (const uint8_t *)text + o[0];
                to += qp_enc_field(to, name, o[1], name + o[1], o[2], 0);
            }
            section_ends[i] = (size_t)(to - out);
            continue;
        }
        qp_esec section;
        qp_enc_begin(&encoder, &section, stream);
        unsigned char *line = lines;
        for (; field < set_ends[i]; field++) {
            const uint32_t *o = offsets + 3 * field;
            if ((size_t)(lines + sizeof lines - line) < qp_enc_bound(o[1], o[2])) return 0;
            const uint8_t *name = (const uint8_t *)text + o[0];
            line += qp_enc_ifield(&encoder, &section, line, name, o[1], name + o[1], o[2], 0);
        }
        to += qp_enc_take(&encoder, to, (size_t)(end - to));
        if (qp_enc_pending(&encoder)) return 0;
        instruction_ends[i] = (size_t)(to - out);
        if ((size_t)(end - to) < (size_t)(line - lines) + 16) return 0;
        to += qp_enc_end(&encoder, &section, lines, line, to);
        section_ends[i] = (size_t)(to - out);
        if (out[instruction_ends[i]] != 0) {
            uint8_t ack[16];
            size_t n = acknowledgment(ack, stream);
            if (qp_enc_feedback(&encoder, ack, n) != (int)n) return 0;
        }
    }
    return (uint64_t)(to - out);
}
