#include "CxxReferences.h"
#include "glaze/glaze.hpp"

extern "C" uint64_t glaze_reference_validate(const uint8_t *text, size_t count) {
    return glz::validate_json(std::string_view((const char *)text, count)) ? 0 : 1;
}

static void digest(const glz::generic &value, json_digest &all) {
    std::visit([&](const auto &held) {
        using Held = std::decay_t<decltype(held)>;
        if constexpr (std::is_same_v<Held, std::string>) {
            json_digest_text(&all, held.data(), held.size());
        } else if constexpr (std::is_same_v<Held, double>) {
            json_digest_number(&all, held);
        } else if constexpr (std::is_same_v<Held, bool>) {
            json_digest_other(&all, held);
        } else {
            json_digest_other(&all, 0);
            if constexpr (std::is_same_v<Held, glz::generic::array_t>) {
                for (auto &element : held) digest(element, all);
            } else if constexpr (std::is_same_v<Held, glz::generic::object_t>) {
                for (auto &[name, member] : held) {
                    json_digest_text(&all, name.data(), name.size());
                    digest(member, all);
                }
            }
        }
    }, value.data);
}

extern "C" uint64_t glaze_reference_value_digest(const uint8_t *text, size_t count, json_digest *all) {
    glz::generic value;
    if (glz::read_json(value, std::string_view((const char *)text, count))) return 0;
    digest(value, *all);
    return 1;
}

extern "C" uint64_t glaze_reference_value(const uint8_t *text, size_t count) {
    glz::generic value;
    if (glz::read_json(value, std::string_view((const char *)text, count))) return 0;
    return value.data.index() + 1;
}
