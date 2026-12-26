#pragma once
#include <stddef.h>
#include <stdint.h>

/// ../../Rust/src/lib.rs, which `compare` builds.

/// A text checked, nothing kept (`serde::de::IgnoredAny`).
uint64_t sonic_reference_validate(const uint8_t *text, size_t count);
/// sonic-rs' document, its own memory each time.
uint64_t sonic_reference_document(const uint8_t *text, size_t count);
uint64_t serde_reference_validate(const uint8_t *text, size_t count);
/// A value with memory of its own for every string, array, and object.
uint64_t serde_reference_value(const uint8_t *text, size_t count);
/// A text as the type for it (`kind`: 0 Twitter's, 1 canada, 2 citm_catalog); how many statuses, features, or performances it has, 0 if it's refused.
uint64_t sonic_reference_typed(const uint8_t *text, size_t count, int32_t kind);
uint64_t serde_reference_typed(const uint8_t *text, size_t count, int32_t kind);
