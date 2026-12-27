// ada (Tools/test-data fetch ada), as one unit.
#include "../../../TestData/ada/src/ada.cpp"
#include "CxxReferences.h"

extern "C" uint64_t ada_urls(const uint8_t *bytes, const size_t *starts, const size_t *ends, size_t count) {
    uint64_t hash = 0;
    for (size_t i = 0; i < count; i++) {
        auto url = ada::parse<ada::url_aggregator>(std::string_view(reinterpret_cast<const char *>(bytes) + starts[i], ends[i] - starts[i]));
        if (!url) return 0;
        auto port = url->get_components().port;
        uint64_t number = port != ada::url_components::omitted ? port : url->scheme_default_port();
        uint64_t value = url->get_hostname().size() | url->get_pathname().size() << 16 | url->get_search().size() << 32 | number << 48;
        hash = (hash << 13 | hash >> 51) ^ value;
    }
    return hash;
}
