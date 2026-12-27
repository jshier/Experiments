import BytesJSONMacros
import Serialization
import SerializationJSON
#if DIRECT_JSON
import DirectJSON
#endif

// The same types for every library, as a program would declare them: some of a text's members, the others passed over. (Rust/src/typed.rs and TypedReference.cpp have them too.)

// MARK: Twitter

#if DIRECT_JSON
@DirectJSONDecodable
@DirectJSONEncodable
#endif
@JSONDeserializable
@JSONSerializable
@JSONRecord
struct Timeline: Codable, Equatable {
    let statuses: [Status]
}

#if DIRECT_JSON
@DirectJSONDecodable
@DirectJSONEncodable
#endif
@JSONDeserializable
@JSONSerializable
@JSONRecord
struct Status: Codable, Equatable {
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
@DirectJSONEncodable
#endif
@JSONDeserializable
@JSONSerializable
@JSONRecord
struct User: Codable, Equatable {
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
@DirectJSONEncodable
#endif
@JSONDeserializable
@JSONSerializable
@JSONRecord
struct FeatureCollection: Codable, Equatable {
    let type: String
    let features: [Feature]
}

#if DIRECT_JSON
@DirectJSONDecodable
@DirectJSONEncodable
#endif
@JSONDeserializable
@JSONSerializable
@JSONRecord
struct Feature: Codable, Equatable {
    let type: String
    let geometry: Geometry
}

#if DIRECT_JSON
@DirectJSONDecodable
@DirectJSONEncodable
#endif
@JSONDeserializable
@JSONSerializable
@JSONRecord
struct Geometry: Codable, Equatable {
    let type: String
    let coordinates: [[[Double]]]
}

// MARK: Citm

#if DIRECT_JSON
@DirectJSONDecodable
@DirectJSONEncodable
#endif
@JSONDeserializable
@JSONSerializable
@JSONRecord
struct Catalog: Codable, Equatable {
    let areaNames: [String: String]
    let events: [String: Event]
    let performances: [Performance]
}

#if DIRECT_JSON
@DirectJSONDecodable
@DirectJSONEncodable
#endif
@JSONDeserializable
@JSONSerializable
@JSONRecord
struct Event: Codable, Equatable {
    let id: Int
    let logo: String?
    let name: String
    let subTopicIds: [Int]
    let topicIds: [Int]
}

#if DIRECT_JSON
@DirectJSONDecodable
@DirectJSONEncodable
#endif
@JSONDeserializable
@JSONSerializable
@JSONRecord
struct Performance: Codable, Equatable {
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
@DirectJSONEncodable
#endif
@JSONDeserializable
@JSONSerializable
@JSONRecord
struct Price: Codable, Equatable {
    let amount: Int
    let audienceSubCategoryId: Int
    let seatCategoryId: Int
}

#if DIRECT_JSON
@DirectJSONDecodable
@DirectJSONEncodable
#endif
@JSONDeserializable
@JSONSerializable
@JSONRecord
struct SeatCategory: Codable, Equatable {
    let areas: [Area]
    let seatCategoryId: Int
}

#if DIRECT_JSON
@DirectJSONDecodable
@DirectJSONEncodable
#endif
@JSONDeserializable
@JSONSerializable
@JSONRecord
struct Area: Codable, Equatable {
    let areaId: Int
    let blockIds: [Int]
}
