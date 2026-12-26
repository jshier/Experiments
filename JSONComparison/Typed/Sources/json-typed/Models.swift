import Serialization
import SerializationJSON
#if DIRECT_JSON
import DirectJSON
#endif

// The same types for every library, as a program would declare them: some of a text's members, the others passed over. (Rust/src/typed.rs and TypedReference.cpp have them too.)

// MARK: Twitter

#if DIRECT_JSON
@DirectJSONDecodable
#endif
@JSONDeserializable
struct Timeline: Decodable, Equatable {
    let statuses: [Status]
}

#if DIRECT_JSON
@DirectJSONDecodable
#endif
@JSONDeserializable
struct Status: Decodable, Equatable {
    let created_at: String
    let id: Int
    let text: String
    let in_reply_to_status_id: Int?
    let in_reply_to_screen_name: String?
    let user: User
    let retweet_count: Int
    let favorite_count: Int
    let favorited: Bool
    let retweeted: Bool
    let lang: String
}

#if DIRECT_JSON
@DirectJSONDecodable
#endif
@JSONDeserializable
struct User: Decodable, Equatable {
    let id: Int
    let name: String
    let screen_name: String
    let location: String
    let description: String
    let url: String?
    let followers_count: Int
    let friends_count: Int
    let created_at: String
    let verified: Bool
    let statuses_count: Int
    let profile_image_url: String
}

// MARK: Canada

#if DIRECT_JSON
@DirectJSONDecodable
#endif
@JSONDeserializable
struct FeatureCollection: Decodable, Equatable {
    let type: String
    let features: [Feature]
}

#if DIRECT_JSON
@DirectJSONDecodable
#endif
@JSONDeserializable
struct Feature: Decodable, Equatable {
    let type: String
    let geometry: Geometry
}

#if DIRECT_JSON
@DirectJSONDecodable
#endif
@JSONDeserializable
struct Geometry: Decodable, Equatable {
    let type: String
    let coordinates: [[[Double]]]
}

// MARK: Citm

#if DIRECT_JSON
@DirectJSONDecodable
#endif
@JSONDeserializable
struct Catalog: Decodable, Equatable {
    let areaNames: [String: String]
    let events: [String: Event]
    let performances: [Performance]
}

#if DIRECT_JSON
@DirectJSONDecodable
#endif
@JSONDeserializable
struct Event: Decodable, Equatable {
    let id: Int
    let logo: String?
    let name: String
    let subTopicIds: [Int]
    let topicIds: [Int]
}

#if DIRECT_JSON
@DirectJSONDecodable
#endif
@JSONDeserializable
struct Performance: Decodable, Equatable {
    let eventId: Int
    let id: Int
    let logo: String?
    let prices: [Price]
    let seatCategories: [SeatCategory]
    let start: Int
    let venueCode: String
}

#if DIRECT_JSON
@DirectJSONDecodable
#endif
@JSONDeserializable
struct Price: Decodable, Equatable {
    let amount: Int
    let audienceSubCategoryId: Int
    let seatCategoryId: Int
}

#if DIRECT_JSON
@DirectJSONDecodable
#endif
@JSONDeserializable
struct SeatCategory: Decodable, Equatable {
    let areas: [Area]
    let seatCategoryId: Int
}

#if DIRECT_JSON
@DirectJSONDecodable
#endif
@JSONDeserializable
struct Area: Decodable, Equatable {
    let areaId: Int
    let blockIds: [Int]
}
