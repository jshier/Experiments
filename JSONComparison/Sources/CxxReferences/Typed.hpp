#pragma once
#include "CReferences.h"
#include <optional>
#include <string>
#include <unordered_map>
#include <vector>

// Typed/Sources/json-typed/Models.swift's types, which glaze reads by reflection, and simdjson member by member.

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

inline uint64_t count(const Timeline &value) { return value.statuses.size(); }
inline uint64_t count(const FeatureCollection &value) { return value.features.size(); }
inline uint64_t count(const Catalog &value) { return value.performances.size(); }

// Everything a type holds, as Typed's `Digest(everythingIn:)` adds it up: strings, numbers, and booleans, each array and dictionary itself, and nothing for what's missing.
inline void digest(int64_t value, json_digest &all) { json_digest_integer(&all, value); }
inline void digest(double value, json_digest &all) { json_digest_number(&all, value); }
inline void digest(bool value, json_digest &all) { json_digest_other(&all, value); }
inline void digest(const std::string &value, json_digest &all) { json_digest_text(&all, value.data(), value.size()); }
template <class T> void digest(const std::optional<T> &value, json_digest &all);
template <class T> void digest(const std::vector<T> &value, json_digest &all);
template <class T> void digest(const std::unordered_map<std::string, T> &value, json_digest &all);
template <class... T> void digestEach(json_digest &all, const T &...values);

inline void digest(const User &v, json_digest &all) {
    digestEach(all, v.id, v.name, v.screen_name, v.location, v.description, v.url, v.followers_count, v.friends_count, v.created_at, v.verified, v.statuses_count, v.profile_image_url);
}
inline void digest(const Status &v, json_digest &all) {
    digestEach(all, v.created_at, v.id, v.text, v.in_reply_to_status_id, v.in_reply_to_screen_name, v.user, v.retweet_count, v.favorite_count, v.favorited, v.retweeted, v.lang);
}
inline void digest(const Timeline &v, json_digest &all) { digestEach(all, v.statuses); }
inline void digest(const Geometry &v, json_digest &all) { digestEach(all, v.type, v.coordinates); }
inline void digest(const Feature &v, json_digest &all) { digestEach(all, v.type, v.geometry); }
inline void digest(const FeatureCollection &v, json_digest &all) { digestEach(all, v.type, v.features); }
inline void digest(const Event &v, json_digest &all) { digestEach(all, v.id, v.logo, v.name, v.subTopicIds, v.topicIds); }
inline void digest(const Price &v, json_digest &all) { digestEach(all, v.amount, v.audienceSubCategoryId, v.seatCategoryId); }
inline void digest(const Area &v, json_digest &all) { digestEach(all, v.areaId, v.blockIds); }
inline void digest(const SeatCategory &v, json_digest &all) { digestEach(all, v.areas, v.seatCategoryId); }
inline void digest(const Performance &v, json_digest &all) { digestEach(all, v.eventId, v.id, v.logo, v.prices, v.seatCategories, v.start, v.venueCode); }
inline void digest(const Catalog &v, json_digest &all) { digestEach(all, v.areaNames, v.events, v.performances); }

template <class T> void digest(const std::optional<T> &value, json_digest &all) {
    if (value) digest(*value, all);
}
template <class T> void digest(const std::vector<T> &value, json_digest &all) {
    json_digest_other(&all, 0);
    for (auto &element : value) digest(element, all);
}
template <class T> void digest(const std::unordered_map<std::string, T> &value, json_digest &all) {
    json_digest_other(&all, 0);
    for (auto &[name, member] : value) digestEach(all, name, member);
}
template <class... T> void digestEach(json_digest &all, const T &...values) { (digest(values, all), ...); }
}
