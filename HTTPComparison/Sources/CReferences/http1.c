// The C parsers of HTTP/1, each by its fast path: heads into an array of fields on the stack, then folded; llhttp's callbacks fold
// as they're called, with nothing recorded.

#include <string.h>
#include "../../../TestData/cursed-http/include/fbresp.h"
#include "CReferences.h"
#include "llhttp.h"
#include "picohttpparser.h"

#define FIELDS 256

// MARK: - picohttpparser

uint64_t pico_requests(const char *bytes, size_t count, const size_t *offsets, size_t heads) {
    uint64_t hash = 0;
    for (size_t i = 0; i < heads; i++) {
        const char *head = bytes + offsets[i], *method, *path;
        size_t method_length, path_length, n = FIELDS;
        int minor;
        struct phr_header fields[FIELDS];
        int length = phr_parse_request(head, count - offsets[i], &method, &method_length, &path, &path_length, &minor, fields, &n, 0);
        if (length <= 0) return 0;
        for (size_t j = 0; j < n; j++) hash = http_fold_field(hash, (uint64_t)(fields[j].name - head), fields[j].name_len, fields[j].value_len);
        hash = http_fold(http_fold(hash, path_length), (uint64_t)length);
    }
    return hash;
}

uint64_t pico_responses(const char *bytes, size_t count, const size_t *offsets, size_t heads) {
    uint64_t hash = 0;
    for (size_t i = 0; i < heads; i++) {
        const char *head = bytes + offsets[i], *reason;
        size_t reason_length, n = FIELDS;
        int minor, status;
        struct phr_header fields[FIELDS];
        int length = phr_parse_response(head, count - offsets[i], &minor, &status, &reason, &reason_length, fields, &n, 0);
        if (length <= 0) return 0;
        for (size_t j = 0; j < n; j++) hash = http_fold_field(hash, (uint64_t)(fields[j].name - head), fields[j].name_len, fields[j].value_len);
        hash = http_fold(http_fold(hash, (uint64_t)status ^ reason_length << 16), (uint64_t)length);
    }
    return hash;
}

uint64_t pico_chunked(const char *bytes, size_t count, char *copy) {
    struct phr_chunked_decoder decoder = { 0 };
    decoder.consume_trailer = 1;
    size_t size = count;
    memcpy(copy, bytes, count);
    return phr_decode_chunked(&decoder, copy, &size) < 0 ? 0 : size;
}

// MARK: - cursed-http

uint64_t cursed_requests(const char *bytes, size_t count, const size_t *offsets, size_t heads) {
    uint64_t hash = 0;
    for (size_t i = 0; i < heads; i++) {
        const char *head = bytes + offsets[i], *method, *path;
        size_t method_length, path_length, n = FIELDS;
        int minor;
        struct fb_header fields[FIELDS];
        int length = fb_parse_request(head, count - offsets[i], &method, &method_length, &path, &path_length, &minor, fields, &n, 0);
        if (length <= 0) return 0;
        for (size_t j = 0; j < n; j++) hash = http_fold_field(hash, (uint64_t)(fields[j].name - head), fields[j].name_len, fields[j].value_len);
        hash = http_fold(http_fold(hash, path_length), (uint64_t)length);
    }
    return hash;
}

uint64_t cursed_responses(const char *bytes, size_t count, const size_t *offsets, size_t heads) {
    uint64_t hash = 0;
    for (size_t i = 0; i < heads; i++) {
        const char *head = bytes + offsets[i], *reason;
        size_t reason_length, n = FIELDS;
        int minor, status;
        struct fb_header fields[FIELDS];
        int length = fb_parse_response(head, count - offsets[i], &minor, &status, &reason, &reason_length, fields, &n, 0);
        if (length <= 0) return 0;
        for (size_t j = 0; j < n; j++) hash = http_fold_field(hash, (uint64_t)(fields[j].name - head), fields[j].name_len, fields[j].value_len);
        hash = http_fold(http_fold(hash, (uint64_t)status ^ reason_length << 16), (uint64_t)length);
    }
    return hash;
}

uint64_t cursed_chunked(const char *bytes, size_t count, char *copy) {
    int body = 0;
    // (Into another buffer it takes one pass, and copies as it goes; in place it would take two, after the copy that this needs. The body may be as large as the text.)
    return fb_decode_chunked(bytes, (int)count, copy, (int)count, &body) == (int)count ? (uint64_t)body : 0;
}

// MARK: - llhttp

typedef struct {
    uint64_t hash;
    const char *start;
    uint64_t name_offset, name_length, line_length;
    uint64_t body;
    int is_done;
} reading;

static int on_name(llhttp_t *parser, const char *at, size_t length) {
    reading *r = parser->data;
    r->name_offset = (uint64_t)(at - r->start);
    r->name_length = length;
    return 0;
}

static int on_value(llhttp_t *parser, const char *at, size_t length) {
    (void)at;
    reading *r = parser->data;
    r->hash = http_fold_field(r->hash, r->name_offset, r->name_length, length);
    return 0;
}

static int on_line(llhttp_t *parser, const char *at, size_t length) {
    (void)at;
    ((reading *)parser->data)->line_length = length;
    return 0;
}

static int on_done(llhttp_t *parser) {
    ((reading *)parser->data)->is_done = 1;
    return HPE_PAUSED;
}

static int on_body(llhttp_t *parser, const char *at, size_t length) {
    reading *r = parser->data;
    r->body += length;
    r->hash = http_fold(r->hash, (uint64_t)(at - r->start) ^ length << 32);
    return 0;
}

static const llhttp_settings_t head_settings = {
    .on_url = on_line, .on_status = on_line, .on_header_field = on_name, .on_header_value = on_value, .on_headers_complete = on_done,
};
static const llhttp_settings_t body_settings = { .on_body = on_body, .on_message_complete = on_done };

static uint64_t llhttp_heads(llhttp_type_t type, const char *bytes, size_t count, const size_t *offsets, size_t heads) {
    reading r = { 0 };
    llhttp_t parser;
    llhttp_init(&parser, type, &head_settings);
    for (size_t i = 0; i < heads; i++) {
        llhttp_reset(&parser);
        parser.data = &r;
        r.start = bytes + offsets[i];
        r.line_length = 0;
        r.is_done = 0;
        if (llhttp_execute(&parser, r.start, count - offsets[i]) != HPE_PAUSED || !r.is_done) return 0;
        uint64_t line = type == HTTP_REQUEST ? r.line_length : parser.status_code ^ r.line_length << 16;
        r.hash = http_fold(http_fold(r.hash, line), (uint64_t)(llhttp_get_error_pos(&parser) - r.start));
    }
    return r.hash;
}

uint64_t llhttp_requests(const char *bytes, size_t count, const size_t *offsets, size_t heads) {
    return llhttp_heads(HTTP_REQUEST, bytes, count, offsets, heads);
}

uint64_t llhttp_responses(const char *bytes, size_t count, const size_t *offsets, size_t heads) {
    return llhttp_heads(HTTP_RESPONSE, bytes, count, offsets, heads);
}

uint64_t llhttp_chunked(const char *bytes, size_t count, uint64_t *slices) {
    // (It has no way in at a body: a head of 47 bytes comes first, 1 in 22,000 of the text.)
    static const char head[] = "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n";
    reading r = { 0 };
    llhttp_t parser;
    llhttp_init(&parser, HTTP_REQUEST, &body_settings);
    parser.data = &r;
    r.start = bytes;
    if (llhttp_execute(&parser, head, sizeof head - 1) != HPE_OK) return 0;
    if (llhttp_execute(&parser, bytes, count) != HPE_PAUSED || !r.is_done) return 0;
    *slices = r.hash;
    return r.body;
}
