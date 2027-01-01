#include "CxxReferences.h"
#include "glaze/glaze.hpp"
#include "Typed.hpp"

/// glaze's own options leave the grammar of what's passed over unchecked; these check it, as BytesJSON, serde_json, and JSONDecoder do.
struct CheckedOptions : glz::opts { bool validate_skipped = true; };

/// Unknown members passed over, and missing ones an error, as in the others.
template <bool isChecked, class T> static bool read(T &value, const uint8_t *text, size_t count) {
    std::string_view view((const char *)text, count);
    if constexpr (isChecked) {
        constexpr CheckedOptions options{{.error_on_unknown_keys = false, .error_on_missing_keys = true}};
        return !glz::read<options>(value, view);
    } else {
        constexpr glz::opts options{.error_on_unknown_keys = false, .error_on_missing_keys = true};
        return !glz::read<options>(value, view);
    }
}

template <bool isChecked> static uint64_t typedCount(const uint8_t *text, size_t count, int32_t kind) {
    switch (kind) {
    case 0: { typed::Timeline value; return read<isChecked>(value, text, count) ? value.statuses.size() : 0; }
    case 1: { typed::FeatureCollection value; return read<isChecked>(value, text, count) ? value.features.size() : 0; }
    default: { typed::Catalog value; return read<isChecked>(value, text, count) ? value.performances.size() : 0; }
    }
}

template <bool isChecked, class T> static uint64_t typedDigest(const uint8_t *text, size_t count, json_digest *all) {
    T value;
    if (!read<isChecked>(value, text, count)) return 0;
    typed::digest(value, *all);
    return 1;
}

extern "C" uint64_t glaze_reference_typed_digest(const uint8_t *text, size_t count, int32_t kind, bool isChecked, json_digest *all) {
    switch (kind) {
    case 0: return isChecked ? typedDigest<true, typed::Timeline>(text, count, all) : typedDigest<false, typed::Timeline>(text, count, all);
    case 1: return isChecked ? typedDigest<true, typed::FeatureCollection>(text, count, all) : typedDigest<false, typed::FeatureCollection>(text, count, all);
    default: return isChecked ? typedDigest<true, typed::Catalog>(text, count, all) : typedDigest<false, typed::Catalog>(text, count, all);
    }
}

extern "C" uint64_t glaze_reference_typed(const uint8_t *text, size_t count, int32_t kind) { return typedCount<false>(text, count, kind); }
extern "C" uint64_t glaze_reference_typed_checked(const uint8_t *text, size_t count, int32_t kind) { return typedCount<true>(text, count, kind); }

// MARK: Writing

/// A text read as a type, to be written (`kind` as above), or as glaze's value (-1). Never freed.
struct Written { int32_t kind; typed::Timeline timeline; typed::FeatureCollection features; typed::Catalog catalog; glz::generic value; };

extern "C" void *glaze_reference_open(const uint8_t *text, size_t count, int32_t kind) {
    auto *written = new Written{kind};
    bool isRead = false;
    switch (kind) {
    case -1: isRead = !glz::read_json(written->value, std::string_view((const char *)text, count)); break;
    case 0: isRead = read<false>(written->timeline, text, count); break;
    case 1: isRead = read<false>(written->features, text, count); break;
    default: isRead = read<false>(written->catalog, text, count);
    }
    return isRead ? written : nullptr;
}

// What was written last. (Its memory is kept.)
static std::string output;
extern "C" const uint8_t *glaze_reference_output(void) { return (const uint8_t *)output.data(); }

/// By default glaze writes control characters as they are, which isn't JSON (`gsoc-2018` and `semanticscholar-corpus` have some). These escape them, as all the others do,
/// which costs glaze 3 to 10%.
struct WritingOptions : glz::opts { bool escape_control_characters = true; };

template <class T> static bool write(const T &value) { return !glz::write<WritingOptions{}>(value, output); }

extern "C" uint64_t glaze_reference_write(const void *value) {
    auto *written = (const Written *)value;
    bool isWritten = false;
    switch (written->kind) {
    case -1: isWritten = write(written->value); break;
    case 0: isWritten = write(written->timeline); break;
    case 1: isWritten = write(written->features); break;
    default: isWritten = write(written->catalog);
    }
    return isWritten ? output.size() : 0;
}
