#pragma once
#include "CReferences.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/// simdjson wants 64 readable bytes after the text (`SIMDJSON_PADDING`): every text here has them.

/// The first stage alone: UTF-8 checked and the tokens found.
uint64_t simdjson_reference_index(const uint8_t *text, size_t count);
/// A document with the parser's memory kept from one text to the next, as simdjson recommends.
uint64_t simdjson_reference_document_reused(const uint8_t *text, size_t count);
/// A document with memory of its own.
uint64_t simdjson_reference_document(const uint8_t *text, size_t count);
/// A document (memory kept), and every name, string, and number in it read. By simdjson's two ways: the document, and On-Demand.
uint64_t simdjson_reference_walk(const uint8_t *text, size_t count);
uint64_t simdjson_reference_walk_lazily(const uint8_t *text, size_t count);
/// Everything in a text, by those two ways; 0 if it's refused.
uint64_t simdjson_reference_digest(const uint8_t *text, size_t count, json_digest *digest);
uint64_t simdjson_reference_digest_lazily(const uint8_t *text, size_t count, json_digest *digest);
/// JSON Lines: every line a document, in the parser's memory; how many there are, 0 if one is refused. On this thread alone, or with simdjson's second one, which
/// finds the next batch's tokens while this one reads.
uint64_t simdjson_reference_lines(const uint8_t *text, size_t count, bool uses_thread);
/// A text as the type for it, as below, by On-Demand: members looked up by name, what the type doesn't have passed over, its grammar mostly unchecked.
uint64_t simdjson_reference_typed(const uint8_t *text, size_t count, int32_t kind);
uint64_t simdjson_reference_typed_digest(const uint8_t *text, size_t count, int32_t kind, json_digest *digest);
/// Blanks taken out.
uint64_t simdjson_reference_minify(const uint8_t *text, size_t count, uint8_t *output);
/// A text's grammar checked, nothing kept.
uint64_t glaze_reference_validate(const uint8_t *text, size_t count);
/// A value with memory of its own for every string, array, and object (`glz::generic`).
uint64_t glaze_reference_value(const uint8_t *text, size_t count);
uint64_t glaze_reference_value_digest(const uint8_t *text, size_t count, json_digest *digest);
/// A text as the type for it (`kind`: 0 Twitter's, 1 canada, 2 citm_catalog); how many statuses, features, or performances it has, 0 if it's refused.
uint64_t glaze_reference_typed(const uint8_t *text, size_t count, int32_t kind);
uint64_t glaze_reference_typed_checked(const uint8_t *text, size_t count, int32_t kind);
/// All of the type's strings, numbers, and so on.
uint64_t glaze_reference_typed_digest(const uint8_t *text, size_t count, int32_t kind, bool is_checked, json_digest *digest);
/// A text read, to be written: `kind` as above, or -1 for glaze's value. (Never freed.)
void *glaze_reference_open(const uint8_t *text, size_t count, int32_t kind);
/// Writes it into memory that's kept; how many bytes.
uint64_t glaze_reference_write(const void *value);
/// What the last call of it wrote.
const uint8_t *glaze_reference_output(void);
#ifdef __cplusplus
}
#endif
