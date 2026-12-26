#include "CxxReferences.h"
#include "simdjson.h"
#include "simdjson.cpp"

using namespace simdjson;

static dom::parser &shared() {
    static dom::parser parser;
    return parser;
}

extern "C" uint64_t simdjson_reference_index(const uint8_t *text, size_t count) {
    dom::parser &parser = shared();
    if (parser.capacity() < count && parser.allocate(count)) return 0;
    if (parser.implementation->stage1(text, count, stage1_mode::regular)) return 0;
    return parser.implementation->n_structural_indexes;
}

extern "C" uint64_t simdjson_reference_document_reused(const uint8_t *text, size_t count) {
    dom::element element;
    if (shared().parse(text, count, false).get(element)) return 0;
    return uint64_t(element.type());
}

extern "C" uint64_t simdjson_reference_lines(const uint8_t *text, size_t count) {
    dom::document_stream stream;
    if (shared().parse_many((const char *)text, count, dom::DEFAULT_BATCH_SIZE).get(stream)) return 0;
    uint64_t lines = 0;
    for (auto document : stream) {
        dom::element element;
        if (document.get(element)) return 0;
        lines += element.type() == dom::element_type::OBJECT;
    }
    return lines;
}

extern "C" uint64_t simdjson_reference_document(const uint8_t *text, size_t count) {
    dom::parser parser;
    dom::element element;
    if (parser.parse(text, count, false).get(element)) return 0;
    return uint64_t(element.type());
}

extern "C" uint64_t simdjson_reference_minify(const uint8_t *text, size_t count, uint8_t *output) {
    size_t written = 0;
    if (minify((const char *)text, count, (char *)output, written)) return 0;
    return written;
}

// Every name, string, and number read: their bytes counted, and the numbers' bits added up as doubles.
static uint64_t bits(double number) {
    uint64_t result;
    memcpy(&result, &number, 8);
    return result;
}

static uint64_t walk(dom::element element) {
    uint64_t total = 1;
    switch (element.type()) {
    case dom::element_type::ARRAY:
        for (dom::element child : dom::array(element)) total += walk(child);
        break;
    case dom::element_type::OBJECT:
        for (dom::key_value_pair member : dom::object(element)) total += member.key.size() + walk(member.value);
        break;
    case dom::element_type::STRING: total += std::string_view(element).size(); break;
    case dom::element_type::INT64:
    case dom::element_type::UINT64:
    case dom::element_type::DOUBLE: total += bits(double(element)); break;
    default: break;
    }
    return total;
}

extern "C" uint64_t simdjson_reference_walk(const uint8_t *text, size_t count) {
    dom::element element;
    if (shared().parse(text, count, false).get(element)) return 0;
    return walk(element);
}

// On-Demand: nothing is made before it's asked for, and nothing is checked that isn't.
template <class Value> static uint64_t walk_lazily(Value &&value) {
    uint64_t total = 1;
    switch (value.type()) {
    case ondemand::json_type::array:
        for (auto child : value.get_array()) total += walk_lazily(child.value());
        break;
    case ondemand::json_type::object:
        for (auto member : value.get_object()) {
            std::string_view name = member.unescaped_key();
            total += name.size();
            total += walk_lazily(member.value().value());
        }
        break;
    case ondemand::json_type::string: total += std::string_view(value.get_string()).size(); break;
    case ondemand::json_type::number: total += bits(double(value.get_double())); break;
    default: (void)value.is_null(); break;
    }
    return total;
}

extern "C" uint64_t simdjson_reference_walk_lazily(const uint8_t *text, size_t count) {
    static ondemand::parser parser;
    ondemand::document document;
    if (parser.iterate(text, count, count + SIMDJSON_PADDING).get(document)) return 0;
    return walk_lazily(document);
}
