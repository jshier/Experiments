//! Typed/Sources/json-typed/Models.swift's types.

use serde::{Deserialize, Serialize};
use std::collections::HashMap;

#[derive(Deserialize, Serialize)]
pub struct Timeline {
    pub statuses: Vec<Status>,
}

#[derive(Deserialize, Serialize)]
#[allow(dead_code)]
pub struct Status {
    created_at: String,
    id: i64,
    text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    in_reply_to_status_id: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    in_reply_to_screen_name: Option<String>,
    user: User,
    retweet_count: i64,
    favorite_count: i64,
    favorited: bool,
    retweeted: bool,
    lang: String,
}

#[derive(Deserialize, Serialize)]
#[allow(dead_code)]
pub struct User {
    id: i64,
    name: String,
    screen_name: String,
    location: String,
    description: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    url: Option<String>,
    followers_count: i64,
    friends_count: i64,
    created_at: String,
    verified: bool,
    statuses_count: i64,
    profile_image_url: String,
}

#[derive(Deserialize, Serialize)]
#[allow(dead_code)]
pub struct FeatureCollection {
    r#type: String,
    pub features: Vec<Feature>,
}

#[derive(Deserialize, Serialize)]
#[allow(dead_code)]
pub struct Feature {
    r#type: String,
    geometry: Geometry,
}

#[derive(Deserialize, Serialize)]
#[allow(dead_code)]
pub struct Geometry {
    r#type: String,
    coordinates: Vec<Vec<Vec<f64>>>,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
#[allow(dead_code)]
pub struct Catalog {
    area_names: HashMap<String, String>,
    events: HashMap<String, Event>,
    pub performances: Vec<Performance>,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
#[allow(dead_code)]
pub struct Event {
    id: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    logo: Option<String>,
    name: String,
    sub_topic_ids: Vec<i64>,
    topic_ids: Vec<i64>,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
#[allow(dead_code)]
pub struct Performance {
    event_id: i64,
    id: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    logo: Option<String>,
    prices: Vec<Price>,
    seat_categories: Vec<SeatCategory>,
    start: i64,
    venue_code: String,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
#[allow(dead_code)]
pub struct Price {
    amount: i64,
    audience_sub_category_id: i64,
    seat_category_id: i64,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
#[allow(dead_code)]
pub struct SeatCategory {
    areas: Vec<Area>,
    seat_category_id: i64,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
#[allow(dead_code)]
pub struct Area {
    area_id: i64,
    block_ids: Vec<i64>,
}

// MARK: Enums (Typed/Sources/json-typed/Enums.swift)

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
#[allow(dead_code)]
pub struct Commit {
    id: i64,
    branch: String,
    author: String,
    additions: i64,
    deletions: i64,
    is_signed: bool,
    seconds: f64,
}

#[derive(Deserialize, Serialize)]
#[serde(tag = "type", rename_all = "camelCase")]
#[allow(dead_code)]
pub enum FeedEvent {
    Commit(Commit),
    Comment { id: i64, author: String, lines: i64 },
    Deleted { id: i64 },
    Ping,
}

#[derive(Deserialize, Serialize)]
#[serde(tag = "type", content = "data", rename_all = "camelCase")]
#[allow(dead_code)]
pub enum FeedMessage {
    Commit(Commit),
    Comment { id: i64, author: String, lines: i64 },
    Deleted { id: i64 },
    Ping,
}

/// (`Ping {}`: as Swift's `Codable` has it, `{"ping":{}}`.)
#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
#[allow(dead_code)]
pub enum FeedItem {
    #[serde(rename_all = "camelCase")]
    Commit { id: i64, branch: String, author: String, additions: i64, deletions: i64, is_signed: bool, seconds: f64 },
    Comment { id: i64, author: String, lines: i64 },
    Deleted { id: i64 },
    Ping {},
}
