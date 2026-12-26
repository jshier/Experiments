#pragma once
#include <stddef.h>
#include <stdint.h>

/// Reads a text into yyjson's document and frees it; 0 if it isn't JSON.
uint64_t yyjson_reference_document(const uint8_t *text, size_t count);
/// The same into memory that's kept: `yyjson_alc_pool` over a buffer as large as the text needs.
uint64_t yyjson_reference_document_reused(const uint8_t *text, size_t count);
/// Reads a document once, and writes it `repetitions` times; the bytes written.
void *yyjson_reference_open(const uint8_t *text, size_t count);
uint64_t yyjson_reference_write(void *document);
void yyjson_reference_close(void *document);
/// A document (memory kept), and every name, string, and number in it read.
uint64_t yyjson_reference_walk(const uint8_t *text, size_t count);
