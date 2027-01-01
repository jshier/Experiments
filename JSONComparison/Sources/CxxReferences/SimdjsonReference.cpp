#include "CxxReferences.h"
#include "simdjson.h"
#include "simdjson.cpp"
#include "Typed.hpp"

#ifndef SIMDJSON_THREADS_ENABLED
#error "simdjson's second thread is off: this needs -pthread"
#endif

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

extern "C" uint64_t simdjson_reference_lines(const uint8_t *text, size_t count, bool uses_thread) {
    static dom::parser parsers[2];
    dom::parser &parser = parsers[uses_thread];
    parser.threaded = uses_thread;
    dom::document_stream stream;
    if (parser.parse_many((const char *)text, count, dom::DEFAULT_BATCH_SIZE).get(stream)) return 0;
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

static void digest(dom::element element, json_digest &all) {
    switch (element.type()) {
    case dom::element_type::ARRAY:
        json_digest_other(&all, 0);
        for (dom::element child : dom::array(element)) digest(child, all);
        break;
    case dom::element_type::OBJECT:
        json_digest_other(&all, 0);
        for (dom::key_value_pair member : dom::object(element)) {
            json_digest_text(&all, member.key.data(), member.key.size());
            digest(member.value, all);
        }
        break;
    case dom::element_type::STRING: {
        std::string_view text(element);
        json_digest_text(&all, text.data(), text.size());
        break;
    }
    case dom::element_type::INT64:
    case dom::element_type::UINT64:
    case dom::element_type::DOUBLE: json_digest_number(&all, double(element)); break;
    case dom::element_type::BOOL: json_digest_other(&all, bool(element)); break;
    default: json_digest_other(&all, 0);
    }
}

extern "C" uint64_t simdjson_reference_digest(const uint8_t *text, size_t count, json_digest *all) {
    dom::element element;
    if (shared().parse(text, count, false).get(element)) return 0;
    digest(element, *all);
    return 1;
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

template <class Value> static void digest_lazily(Value &&value, json_digest &all) {
    switch (value.type()) {
    case ondemand::json_type::array:
        json_digest_other(&all, 0);
        for (auto child : value.get_array()) digest_lazily(child.value(), all);
        break;
    case ondemand::json_type::object:
        json_digest_other(&all, 0);
        for (auto member : value.get_object()) {
            std::string_view name = member.unescaped_key();
            json_digest_text(&all, name.data(), name.size());
            digest_lazily(member.value().value(), all);
        }
        break;
    case ondemand::json_type::string: {
        std::string_view text = value.get_string();
        json_digest_text(&all, text.data(), text.size());
        break;
    }
    case ondemand::json_type::number: json_digest_number(&all, double(value.get_double())); break;
    case ondemand::json_type::boolean: json_digest_other(&all, bool(value.get_bool())); break;
    default:
        (void)value.is_null();
        json_digest_other(&all, 0);
    }
}

extern "C" uint64_t simdjson_reference_digest_lazily(const uint8_t *text, size_t count, json_digest *all) {
    static ondemand::parser parser;
    ondemand::document document;
    if (parser.iterate(text, count, count + SIMDJSON_PADDING).get(document)) return 0;
    digest_lazily(document, *all);
    return 1;
}

// MARK: - Types

// Members are looked up in the order of the type, which is the text's: each search begins where the last one ended, so nothing is gone past twice. (In a text whose
// members are in another order the searches go around, as they would in any program that is written this way.) Errors are exceptions, as in simdjson's own examples.

static std::string string(simdjson_result<ondemand::value> value) { return std::string(std::string_view(value.get_string())); }

static std::optional<std::string> optionalString(simdjson_result<ondemand::value> value) {
    if (value.is_null()) return std::nullopt;
    return string(value);
}

static std::vector<int64_t> integers(simdjson_result<ondemand::value> value) {
    std::vector<int64_t> all;
    for (auto element : value.get_array()) all.push_back(int64_t(element.get_int64()));
    return all;
}

static typed::User user(ondemand::object object) {
    typed::User user;
    user.id = object["id"].get_int64();
    user.name = string(object["name"]);
    user.screen_name = string(object["screen_name"]);
    user.location = string(object["location"]);
    user.description = string(object["description"]);
    user.url = optionalString(object["url"]);
    user.followers_count = object["followers_count"].get_int64();
    user.friends_count = object["friends_count"].get_int64();
    user.created_at = string(object["created_at"]);
    user.verified = object["verified"].get_bool();
    user.statuses_count = object["statuses_count"].get_int64();
    user.profile_image_url = string(object["profile_image_url"]);
    return user;
}

static void read(ondemand::document &document, typed::Timeline &timeline) {
    for (ondemand::object object : document["statuses"].get_array()) {
        typed::Status &status = timeline.statuses.emplace_back();
        status.created_at = string(object["created_at"]);
        status.id = object["id"].get_int64();
        status.text = string(object["text"]);
        ondemand::value reply = object["in_reply_to_status_id"];
        if (!reply.is_null()) status.in_reply_to_status_id = int64_t(reply.get_int64());
        status.in_reply_to_screen_name = optionalString(object["in_reply_to_screen_name"]);
        status.user = user(object["user"].get_object());
        status.retweet_count = object["retweet_count"].get_int64();
        status.favorite_count = object["favorite_count"].get_int64();
        status.favorited = object["favorited"].get_bool();
        status.retweeted = object["retweeted"].get_bool();
        status.lang = string(object["lang"]);
    }
}

static void read(ondemand::document &document, typed::FeatureCollection &collection) {
    collection.type = std::string(std::string_view(document["type"].get_string()));
    for (ondemand::object object : document["features"].get_array()) {
        typed::Feature &feature = collection.features.emplace_back();
        feature.type = string(object["type"]);
        ondemand::object geometry = object["geometry"].get_object();
        feature.geometry.type = string(geometry["type"]);
        for (auto ring : geometry["coordinates"].get_array()) {
            auto &points = feature.geometry.coordinates.emplace_back();
            for (auto point : ring.get_array()) {
                auto &numbers = points.emplace_back();
                for (auto number : point.get_array()) numbers.push_back(double(number.get_double()));
            }
        }
    }
}

static void read(ondemand::document &document, typed::Catalog &catalog) {
    for (auto member : document["areaNames"].get_object()) {
        std::string name(std::string_view(member.unescaped_key()));
        catalog.areaNames.insert_or_assign(std::move(name), string(member.value()));
    }
    for (auto member : document["events"].get_object()) {
        std::string name(std::string_view(member.unescaped_key()));
        ondemand::object object = member.value().get_object();
        typed::Event event;
        event.id = object["id"].get_int64();
        event.logo = optionalString(object["logo"]);
        event.name = string(object["name"]);
        event.subTopicIds = integers(object["subTopicIds"]);
        event.topicIds = integers(object["topicIds"]);
        catalog.events.insert_or_assign(std::move(name), std::move(event));
    }
    for (ondemand::object object : document["performances"].get_array()) {
        typed::Performance &performance = catalog.performances.emplace_back();
        performance.eventId = object["eventId"].get_int64();
        performance.id = object["id"].get_int64();
        performance.logo = optionalString(object["logo"]);
        for (ondemand::object price : object["prices"].get_array()) {
            typed::Price &made = performance.prices.emplace_back();
            made.amount = price["amount"].get_int64();
            made.audienceSubCategoryId = price["audienceSubCategoryId"].get_int64();
            made.seatCategoryId = price["seatCategoryId"].get_int64();
        }
        for (ondemand::object category : object["seatCategories"].get_array()) {
            typed::SeatCategory &made = performance.seatCategories.emplace_back();
            for (ondemand::object area : category["areas"].get_array()) {
                typed::Area &place = made.areas.emplace_back();
                place.areaId = area["areaId"].get_int64();
                place.blockIds = integers(area["blockIds"]);
            }
            made.seatCategoryId = category["seatCategoryId"].get_int64();
        }
        performance.start = object["start"].get_int64();
        performance.venueCode = string(object["venueCode"]);
    }
}

template <class T> static uint64_t typedCount(const uint8_t *text, size_t count, json_digest *all) {
    static ondemand::parser parser;
    try {
        ondemand::document document = parser.iterate(text, count, count + SIMDJSON_PADDING);
        T value;
        read(document, value);
        if (all) typed::digest(value, *all);
        return typed::count(value);
    } catch (const simdjson_error &) { return 0; }
}

static uint64_t typedCount(const uint8_t *text, size_t count, int32_t kind, json_digest *all) {
    switch (kind) {
    case 0: return typedCount<typed::Timeline>(text, count, all);
    case 1: return typedCount<typed::FeatureCollection>(text, count, all);
    default: return typedCount<typed::Catalog>(text, count, all);
    }
}

extern "C" uint64_t simdjson_reference_typed(const uint8_t *text, size_t count, int32_t kind) { return typedCount(text, count, kind, nullptr); }
extern "C" uint64_t simdjson_reference_typed_digest(const uint8_t *text, size_t count, int32_t kind, json_digest *all) { return typedCount(text, count, kind, all); }
