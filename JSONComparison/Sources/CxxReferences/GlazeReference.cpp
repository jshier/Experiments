#include "CxxReferences.h"
#include "glaze/glaze.hpp"

extern "C" uint64_t glaze_reference_validate(const uint8_t *text, size_t count) {
    return glz::validate_json(std::string_view((const char *)text, count)) ? 0 : 1;
}

extern "C" uint64_t glaze_reference_value(const uint8_t *text, size_t count) {
    glz::generic value;
    if (glz::read_json(value, std::string_view((const char *)text, count))) return 0;
    return value.data.index() + 1;
}
