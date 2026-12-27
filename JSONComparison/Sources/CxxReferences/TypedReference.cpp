#include "CxxReferences.h"
#include "glaze/glaze.hpp"
#include <optional>
#include <string>
#include <unordered_map>
#include <vector>

// Typed/Sources/json-typed/Models.swift's types, which glaze reads by reflection.

namespace typed {
struct User {
    int64_t id;
    std::string name, screen_name, location, description;
    std::optional<std::string> url;
    int64_t followers_count, friends_count;
    std::string created_at;
    bool verified;
    int64_t statuses_count;
    std::string profile_image_url;
};
struct Status {
    std::string created_at;
    int64_t id;
    std::string text;
    std::optional<int64_t> in_reply_to_status_id;
    std::optional<std::string> in_reply_to_screen_name;
    User user;
    int64_t retweet_count, favorite_count;
    bool favorited, retweeted;
    std::string lang;
};
struct Timeline { std::vector<Status> statuses; };
struct Geometry { std::string type; std::vector<std::vector<std::vector<double>>> coordinates; };
struct Feature { std::string type; Geometry geometry; };
struct FeatureCollection { std::string type; std::vector<Feature> features; };
struct Event { int64_t id; std::optional<std::string> logo; std::string name; std::vector<int64_t> subTopicIds, topicIds; };
struct Price { int64_t amount, audienceSubCategoryId, seatCategoryId; };
struct Area { int64_t areaId; std::vector<int64_t> blockIds; };
struct SeatCategory { std::vector<Area> areas; int64_t seatCategoryId; };
struct Performance {
    int64_t eventId, id;
    std::optional<std::string> logo;
    std::vector<Price> prices;
    std::vector<SeatCategory> seatCategories;
    int64_t start;
    std::string venueCode;
};
struct Catalog { std::unordered_map<std::string, std::string> areaNames; std::unordered_map<std::string, Event> events; std::vector<Performance> performances; };
}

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

extern "C" uint64_t glaze_reference_write(const void *value) {
    // (Its memory is kept.)
    static std::string output;
    auto *written = (const Written *)value;
    bool hasFailed = false;
    switch (written->kind) {
    case -1: hasFailed = bool(glz::write_json(written->value, output)); break;
    case 0: hasFailed = bool(glz::write_json(written->timeline, output)); break;
    case 1: hasFailed = bool(glz::write_json(written->features, output)); break;
    default: hasFailed = bool(glz::write_json(written->catalog, output));
    }
    return hasFailed ? 0 : output.size();
}
