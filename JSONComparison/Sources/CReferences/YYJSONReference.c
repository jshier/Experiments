#include "CReferences.h"
// (The library's one source, from TestData.)
#include "yyjson.c"

uint64_t yyjson_reference_document(const uint8_t *text, size_t count) {
    yyjson_doc *document = yyjson_read((const char *)text, count, 0);
    if (!document) return 0;
    uint64_t values = yyjson_doc_get_val_count(document);
    yyjson_doc_free(document);
    return values;
}

static yyjson_doc *read_reused(const uint8_t *text, size_t count) {
    static void *memory = NULL;
    static size_t capacity = 0;
    size_t needed = yyjson_read_max_memory_usage(count, 0);
    if (needed > capacity) {
        free(memory);
        memory = malloc(needed);
        capacity = needed;
    }
    yyjson_alc allocator;
    yyjson_alc_pool_init(&allocator, memory, capacity);
    return yyjson_read_opts((char *)text, count, 0, &allocator, NULL);
}

uint64_t yyjson_reference_document_reused(const uint8_t *text, size_t count) {
    yyjson_doc *document = read_reused(text, count);
    return document ? yyjson_doc_get_val_count(document) : 0;
}

void *yyjson_reference_open(const uint8_t *text, size_t count) { return yyjson_read((const char *)text, count, 0); }

uint64_t yyjson_reference_write(void *document) {
    // (Into memory that is kept, and more than yyjson asks for: 40 bytes for a number, 6 for a character.)
    static char *output = NULL;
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
    yyjson_doc *document = read_reused(text, count);
    return document ? walk(yyjson_doc_get_root(document)) : 0;
}
