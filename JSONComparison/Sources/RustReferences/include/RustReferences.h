#pragma once
#include <stddef.h>
#include <stdint.h>
#include "CReferences.h"

/// ../../Rust/src/lib.rs, which `compare` builds.

/// A text checked, nothing kept (`serde::de::IgnoredAny`).
uint64_t sonic_reference_validate(const uint8_t *text, size_t count);
/// sonic-rs' document, its own memory each time.
uint64_t sonic_reference_document(const uint8_t *text, size_t count);
uint64_t serde_reference_validate(const uint8_t *text, size_t count);
/// A value with memory of its own for every string, array, and object.
uint64_t serde_reference_value(const uint8_t *text, size_t count);
/// Everything in those two; 0 if it's refused.
uint64_t sonic_reference_document_digest(const uint8_t *text, size_t count, json_digest *digest);
uint64_t serde_reference_value_digest(const uint8_t *text, size_t count, json_digest *digest);
/// A text as the type for it (`kind`: 0 Twitter's, 1 canada, 2 citm_catalog); how many statuses, features, or performances it has, 0 if it's refused.
uint64_t sonic_reference_typed(const uint8_t *text, size_t count, int32_t kind);
uint64_t serde_reference_typed(const uint8_t *text, size_t count, int32_t kind);
uint64_t sonic_reference_typed_digest(const uint8_t *text, size_t count, int32_t kind, json_digest *digest);
uint64_t serde_reference_typed_digest(const uint8_t *text, size_t count, int32_t kind, json_digest *digest);

/// A feed as an array of an enum: `shape` is 0 for a tag among the members, 1 for a tag and a content, and 2 for neither. How many there are; 0 if it's refused.
uint64_t sonic_reference_enums(const uint8_t *text, size_t count, int32_t shape);
uint64_t serde_reference_enums(const uint8_t *text, size_t count, int32_t shape);
uint64_t sonic_reference_enums_digest(const uint8_t *text, size_t count, int32_t shape, json_digest *digest);
uint64_t serde_reference_enums_digest(const uint8_t *text, size_t count, int32_t shape, json_digest *digest);

/// A text read, to be written: `kind` as above, -1 for serde_json's value, and -2 for sonic-rs' document. (Never freed. All by sonic-rs, which reads each number as the nearest double:
/// serde_json by itself is often one beside it, which takes more digits to write.)
void *rust_reference_open(const uint8_t *text, size_t count, int32_t kind);
/// Writes it into memory that's kept; how many bytes.
uint64_t serde_reference_write(const void *value);
uint64_t sonic_reference_write(const void *value);
/// What the last call of either wrote.
const uint8_t *rust_reference_output(void);
