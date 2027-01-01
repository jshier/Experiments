//! All that a contestant read, added up: CReferences.h's `json_digest`, and what its functions do.

use crate::typed::*;
use std::collections::HashMap;

#[repr(C)]
pub struct Digest {
    values: u64,
    text: u64,
    numbers: u64,
}

impl Digest {
    pub fn text(&mut self, bytes: &[u8]) {
        let hash = bytes.iter().fold(0xCBF2_9CE4_8422_2325u64, |hash, byte| (hash ^ *byte as u64).wrapping_mul(0x100_0000_01B3));
        self.values += 1;
        self.text = self.text.wrapping_add(hash);
    }
    pub fn number(&mut self, number: f64) {
        self.values += 1;
        self.numbers = self.numbers.wrapping_add(number.to_bits());
    }
    pub fn other(&mut self, is_true: bool) {
        self.values += 1;
        self.text = self.text.wrapping_add(is_true as u64);
    }
}

pub trait Digested {
    fn add(&self, digest: &mut Digest);
}

impl Digested for String {
    fn add(&self, digest: &mut Digest) {
        digest.text(self.as_bytes());
    }
}
impl Digested for f64 {
    fn add(&self, digest: &mut Digest) {
        digest.number(*self);
    }
}
impl Digested for i64 {
    fn add(&self, digest: &mut Digest) {
        digest.values += 1;
        digest.numbers = digest.numbers.wrapping_add(*self as u64);
    }
}
impl Digested for bool {
    fn add(&self, digest: &mut Digest) {
        digest.other(*self);
    }
}
impl<T: Digested> Digested for Option<T> {
    fn add(&self, digest: &mut Digest) {
        self.iter().for_each(|value| value.add(digest));
    }
}
impl<T: Digested> Digested for Vec<T> {
    fn add(&self, digest: &mut Digest) {
        digest.other(false);
        self.iter().for_each(|element| element.add(digest));
    }
}
impl<T: Digested> Digested for HashMap<String, T> {
    fn add(&self, digest: &mut Digest) {
        digest.other(false);
        for (name, member) in self {
            name.add(digest);
            member.add(digest);
        }
    }
}

impl Digested for serde_json::Value {
    fn add(&self, digest: &mut Digest) {
        match self {
            serde_json::Value::String(text) => text.add(digest),
            serde_json::Value::Number(number) => digest.number(number.as_f64().unwrap()),
            serde_json::Value::Bool(value) => value.add(digest),
            serde_json::Value::Null => digest.other(false),
            serde_json::Value::Array(array) => array.add(digest),
            serde_json::Value::Object(object) => {
                digest.other(false);
                for (name, member) in object {
                    name.add(digest);
                    member.add(digest);
                }
            }
        }
    }
}

macro_rules! digested {
    ($($type:ident { $($member:ident),* })*) => {
        $(impl Digested for $type {
            fn add(&self, digest: &mut Digest) {
                $(self.$member.add(digest);)*
            }
        })*
    };
}

digested! {
    Timeline { statuses }
    Status { created_at, id, text, in_reply_to_status_id, in_reply_to_screen_name, user, retweet_count, favorite_count, favorited, retweeted, lang }
    User { id, name, screen_name, location, description, url, followers_count, friends_count, created_at, verified, statuses_count, profile_image_url }
    FeatureCollection { r#type, features }
    Feature { r#type, geometry }
    Geometry { r#type, coordinates }
    Catalog { area_names, events, performances }
    Event { id, logo, name, sub_topic_ids, topic_ids }
    Performance { event_id, id, logo, prices, seat_categories, start, venue_code }
    Price { amount, audience_sub_category_id, seat_category_id }
    SeatCategory { areas, seat_category_id }
    Area { area_id, block_ids }
    Commit { id, branch, author, additions, deletions, is_signed, seconds }
}

macro_rules! digested_feed {
    ($type:ident, $commit:pat => [$($member:ident),*], $ping:pat) => {
        impl Digested for $type {
            fn add(&self, digest: &mut Digest) {
                match self {
                    $commit => { $($member.add(digest);)* }
                    $type::Comment { id, author, lines } => {
                        id.add(digest);
                        author.add(digest);
                        lines.add(digest);
                    }
                    $type::Deleted { id } => id.add(digest),
                    $ping => {}
                }
            }
        }
    };
}

digested_feed!(FeedEvent, FeedEvent::Commit(commit) => [commit], FeedEvent::Ping);
digested_feed!(FeedMessage, FeedMessage::Commit(commit) => [commit], FeedMessage::Ping);
digested_feed!(FeedItem, FeedItem::Commit { id, branch, author, additions, deletions, is_signed, seconds } => [id, branch, author, additions, deletions, is_signed, seconds], FeedItem::Ping {});
