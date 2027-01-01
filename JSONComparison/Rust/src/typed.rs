//! Typed/Sources/json-typed/Models.swift's types.

use serde::{Deserialize, Serialize};
use std::collections::HashMap;

#[derive(Deserialize, Serialize)]
pub struct Timeline {
    pub statuses: Vec<Status>,
}

#[derive(Deserialize, Serialize)]
pub struct Status {
    pub(crate) created_at: String,
    pub(crate) id: i64,
    pub(crate) text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) in_reply_to_status_id: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) in_reply_to_screen_name: Option<String>,
    pub(crate) user: User,
    pub(crate) retweet_count: i64,
    pub(crate) favorite_count: i64,
    pub(crate) favorited: bool,
    pub(crate) retweeted: bool,
    pub(crate) lang: String,
}

#[derive(Deserialize, Serialize)]
pub struct User {
    pub(crate) id: i64,
    pub(crate) name: String,
    pub(crate) screen_name: String,
    pub(crate) location: String,
    pub(crate) description: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) url: Option<String>,
    pub(crate) followers_count: i64,
    pub(crate) friends_count: i64,
    pub(crate) created_at: String,
    pub(crate) verified: bool,
    pub(crate) statuses_count: i64,
    pub(crate) profile_image_url: String,
}

#[derive(Deserialize, Serialize)]
pub struct FeatureCollection {
    pub(crate) r#type: String,
    pub features: Vec<Feature>,
}

#[derive(Deserialize, Serialize)]
pub struct Feature {
    pub(crate) r#type: String,
    pub(crate) geometry: Geometry,
}

#[derive(Deserialize, Serialize)]
pub struct Geometry {
    pub(crate) r#type: String,
    pub(crate) coordinates: Vec<Vec<Vec<f64>>>,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Catalog {
    pub(crate) area_names: HashMap<String, String>,
    pub(crate) events: HashMap<String, Event>,
    pub performances: Vec<Performance>,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Event {
    pub(crate) id: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) logo: Option<String>,
    pub(crate) name: String,
    pub(crate) sub_topic_ids: Vec<i64>,
    pub(crate) topic_ids: Vec<i64>,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Performance {
    pub(crate) event_id: i64,
    pub(crate) id: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) logo: Option<String>,
    pub(crate) prices: Vec<Price>,
    pub(crate) seat_categories: Vec<SeatCategory>,
    pub(crate) start: i64,
    pub(crate) venue_code: String,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Price {
    pub(crate) amount: i64,
    pub(crate) audience_sub_category_id: i64,
    pub(crate) seat_category_id: i64,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SeatCategory {
    pub(crate) areas: Vec<Area>,
    pub(crate) seat_category_id: i64,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Area {
    pub(crate) area_id: i64,
    pub(crate) block_ids: Vec<i64>,
}

// MARK: Enums (Typed/Sources/json-typed/Enums.swift)

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Commit {
    pub(crate) id: i64,
    pub(crate) branch: String,
    pub(crate) author: String,
    pub(crate) additions: i64,
    pub(crate) deletions: i64,
    pub(crate) is_signed: bool,
    pub(crate) seconds: f64,
}

#[derive(Deserialize, Serialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum FeedEvent {
    Commit(Commit),
    Comment { id: i64, author: String, lines: i64 },
    Deleted { id: i64 },
    Ping,
}

#[derive(Deserialize, Serialize)]
#[serde(tag = "type", content = "data", rename_all = "camelCase")]
pub enum FeedMessage {
    Commit(Commit),
    Comment { id: i64, author: String, lines: i64 },
    Deleted { id: i64 },
    Ping,
}

/// (`Ping {}`: as Swift's `Codable` has it, `{"ping":{}}`.)
#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum FeedItem {
    #[serde(rename_all = "camelCase")]
    Commit { id: i64, branch: String, author: String, additions: i64, deletions: i64, is_signed: bool, seconds: f64 },
    Comment { id: i64, author: String, lines: i64 },
    Deleted { id: i64 },
    Ping {},
}
