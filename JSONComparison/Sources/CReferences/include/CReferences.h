#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// MARK: - What contestants are compared by

/// All that was read or written, by adding, so that members may be in any order: every contestant of a job has to have the same, before any is timed.
typedef struct {
    /// How many values and names.
    uint64_t values;
    /// A hash of each string and name.
    uint64_t text;
    /// Each number's bits, as a double (a type's integers as they are).
    uint64_t numbers;
} json_digest;

static inline void json_digest_text(json_digest *digest, const void *bytes, size_t count) {
    uint64_t hash = 0xCBF29CE484222325; // FNV-1a
    for (size_t i = 0; i < count; i++) hash = (hash ^ ((const uint8_t *)bytes)[i]) * 0x100000001B3;
    digest->values += 1;
    digest->text += hash;
}
static inline void json_digest_number(json_digest *digest, double number) {
    union { double number; uint64_t bits; } value = { number };
    digest->values += 1;
    digest->numbers += value.bits;
}
/// A type's integer, which isn't made a double: those past 2^53 would lose digits.
static inline void json_digest_integer(json_digest *digest, int64_t number) {
    digest->values += 1;
    digest->numbers += (uint64_t)number;
}
/// Any other value: an array or an object itself, `null`, `true` (which counts as a text of 1 too), or `false`.
static inline void json_digest_other(json_digest *digest, int is_true) {
    digest->values += 1;
    digest->text += is_true != 0;
}

// MARK: - yyjson

/// Everything in a text, by yyjson; 0 if it isn't JSON.
uint64_t yyjson_reference_digest(const uint8_t *text, size_t count, json_digest *digest);
/// The same by way of numbers as text (below), converted by `strtod`.
uint64_t yyjson_reference_digest_raw(const uint8_t *text, size_t count, json_digest *digest);
/// The same for what a writer wrote; members that are `null` aren't counted with `omits_nulls`.
uint64_t yyjson_reference_digest_written(const uint8_t *text, size_t count, bool omits_nulls, json_digest *digest);

/// Reads a text into yyjson's document and frees it; 0 if it isn't JSON.
uint64_t yyjson_reference_document(const uint8_t *text, size_t count);
/// The same into memory that's kept: `yyjson_alc_pool` over a buffer as large as the text needs.
uint64_t yyjson_reference_document_reused(const uint8_t *text, size_t count);
/// Both with numbers checked but not converted, as BytesJSON leaves them (`YYJSON_READ_NUMBER_AS_RAW`). Strings' escapes are still replaced.
uint64_t yyjson_reference_document_raw(const uint8_t *text, size_t count);
uint64_t yyjson_reference_document_raw_reused(const uint8_t *text, size_t count);
/// Reads a document once, and writes it `repetitions` times; the bytes written.
void *yyjson_reference_open(const uint8_t *text, size_t count);
uint64_t yyjson_reference_write(void *document);
/// What the last call of it wrote.
const uint8_t *yyjson_reference_output(void);
void yyjson_reference_close(void *document);
/// A document (memory kept), and every name, string, and number in it read.
uint64_t yyjson_reference_walk(const uint8_t *text, size_t count);

#ifdef __cplusplus
}
#endif
