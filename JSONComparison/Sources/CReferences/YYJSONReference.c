#include "CReferences.h"
// (The library's one source, from TestData.)
#include "yyjson.c"

static uint64_t read_document(const uint8_t *text, size_t count, yyjson_read_flag flags) {
    yyjson_doc *document = yyjson_read((const char *)text, count, flags);
    if (!document) return 0;
    uint64_t values = yyjson_doc_get_val_count(document);
    yyjson_doc_free(document);
    return values;
}

uint64_t yyjson_reference_document(const uint8_t *text, size_t count) { return read_document(text, count, 0); }
uint64_t yyjson_reference_document_raw(const uint8_t *text, size_t count) { return read_document(text, count, YYJSON_READ_NUMBER_AS_RAW); }

static yyjson_doc *read_reused(const uint8_t *text, size_t count, yyjson_read_flag flags) {
    static void *memory = NULL;
    static size_t capacity = 0;
    size_t needed = yyjson_read_max_memory_usage(count, flags);
    if (needed > capacity) {
        free(memory);
        memory = malloc(needed);
        capacity = needed;
    }
    yyjson_alc allocator;
    yyjson_alc_pool_init(&allocator, memory, capacity);
    return yyjson_read_opts((char *)text, count, flags, &allocator, NULL);
}

static uint64_t reused_count(const uint8_t *text, size_t count, yyjson_read_flag flags) {
    yyjson_doc *document = read_reused(text, count, flags);
    return document ? yyjson_doc_get_val_count(document) : 0;
}

uint64_t yyjson_reference_document_reused(const uint8_t *text, size_t count) { return reused_count(text, count, 0); }
uint64_t yyjson_reference_document_raw_reused(const uint8_t *text, size_t count) { return reused_count(text, count, YYJSON_READ_NUMBER_AS_RAW); }

void *yyjson_reference_open(const uint8_t *text, size_t count) { return yyjson_read((const char *)text, count, 0); }

// What was written last.
static char *output = NULL;
const uint8_t *yyjson_reference_output(void) { return (const uint8_t *)output; }

uint64_t yyjson_reference_write(void *document) {
    // (Into memory that is kept, and more than yyjson asks for: 40 bytes for a number, 6 for a character.)
    static size_t capacity = 0;
    size_t needed = yyjson_doc_get_val_count(document) * 64 + yyjson_doc_get_read_size(document) * 6 + 256;
    if (capacity < needed) {
        free(output);
        output = malloc(needed);
        capacity = needed;
    }
    return yyjson_write_buf(output, capacity, document, 0, NULL);
}

void yyjson_reference_close(void *document) { yyjson_doc_free(document); }

static uint64_t walk(yyjson_val *value) {
    uint64_t total = 1;
    if (yyjson_is_arr(value)) {
        yyjson_arr_iter elements = yyjson_arr_iter_with(value);
        for (yyjson_val *element; (element = yyjson_arr_iter_next(&elements));) total += walk(element);
    } else if (yyjson_is_obj(value)) {
        yyjson_obj_iter members = yyjson_obj_iter_with(value);
        for (yyjson_val *name; (name = yyjson_obj_iter_next(&members));) total += yyjson_get_len(name) + walk(yyjson_obj_iter_get_val(name));
    } else if (yyjson_is_str(value)) {
        total += yyjson_get_len(value);
    } else if (yyjson_is_num(value)) {
        double number = yyjson_get_num(value);
        uint64_t bits;
        memcpy(&bits, &number, 8);
        total += bits;
    }
    return total;
}

uint64_t yyjson_reference_walk(const uint8_t *text, size_t count) {
    yyjson_doc *document = read_reused(text, count, 0);
    return document ? walk(yyjson_doc_get_root(document)) : 0;
}

static void digest_value(yyjson_val *value, bool omits_nulls, json_digest *digest) {
    if (yyjson_is_arr(value)) {
        json_digest_other(digest, 0);
        yyjson_arr_iter elements = yyjson_arr_iter_with(value);
        for (yyjson_val *element; (element = yyjson_arr_iter_next(&elements));) digest_value(element, omits_nulls, digest);
    } else if (yyjson_is_obj(value)) {
        json_digest_other(digest, 0);
        yyjson_obj_iter members = yyjson_obj_iter_with(value);
        for (yyjson_val *name; (name = yyjson_obj_iter_next(&members));) {
            yyjson_val *member = yyjson_obj_iter_get_val(name);
            if (omits_nulls && yyjson_is_null(member)) continue;
            json_digest_text(digest, yyjson_get_str(name), yyjson_get_len(name));
            digest_value(member, omits_nulls, digest);
        }
    } else if (yyjson_is_str(value)) {
        json_digest_text(digest, yyjson_get_str(value), yyjson_get_len(value));
    } else if (yyjson_is_num(value)) {
        json_digest_number(digest, yyjson_get_num(value));
    } else if (yyjson_is_raw(value)) {
        json_digest_number(digest, strtod(yyjson_get_raw(value), NULL));
    } else {
        json_digest_other(digest, yyjson_is_true(value));
    }
}

static uint64_t digest_document(const uint8_t *text, size_t count, yyjson_read_flag flags, bool omits_nulls, json_digest *digest) {
    yyjson_doc *document = read_reused(text, count, flags);
    if (!document) return 0;
    digest_value(yyjson_doc_get_root(document), omits_nulls, digest);
    return 1;
}

uint64_t yyjson_reference_digest(const uint8_t *text, size_t count, json_digest *digest) { return digest_document(text, count, 0, false, digest); }
uint64_t yyjson_reference_digest_raw(const uint8_t *text, size_t count, json_digest *digest) { return digest_document(text, count, YYJSON_READ_NUMBER_AS_RAW, false, digest); }
uint64_t yyjson_reference_digest_written(const uint8_t *text, size_t count, bool omits_nulls, json_digest *digest) {
    return digest_document(text, count, YYJSON_READ_NUMBER_AS_RAW, omits_nulls, digest);
}
