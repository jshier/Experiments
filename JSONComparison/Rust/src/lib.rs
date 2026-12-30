//! sonic-rs and serde_json as C functions for `json-compare`.

use serde::de::IgnoredAny;
use sonic_rs::JsonValueTrait;

unsafe fn slice<'a>(text: *const u8, count: usize) -> &'a [u8] {
    std::slice::from_raw_parts(text, count)
}

#[no_mangle]
pub unsafe extern "C" fn sonic_reference_validate(text: *const u8, count: usize) -> u64 {
    sonic_rs::from_slice::<IgnoredAny>(slice(text, count)).is_ok() as u64
}

#[no_mangle]
pub unsafe extern "C" fn sonic_reference_document(text: *const u8, count: usize) -> u64 {
    match sonic_rs::from_slice::<sonic_rs::Value>(slice(text, count)) {
        Ok(value) => value.get_type() as u64 + 1,
        Err(_) => 0,
    }
}

#[no_mangle]
pub unsafe extern "C" fn serde_reference_validate(text: *const u8, count: usize) -> u64 {
    serde_json::from_slice::<IgnoredAny>(slice(text, count)).is_ok() as u64
}

#[no_mangle]
pub unsafe extern "C" fn serde_reference_value(text: *const u8, count: usize) -> u64 {
    match serde_json::from_slice::<serde_json::Value>(slice(text, count)) {
        Ok(value) => value.is_object() as u64 + 1,
        Err(_) => 0,
    }
}

mod typed;

/// A text as the type for it (`kind`: 0 Twitter's, 1 canada, 2 citm_catalog); how many statuses, features, or performances it has, 0 if it's refused.
#[no_mangle]
pub unsafe extern "C" fn sonic_reference_typed(text: *const u8, count: usize, kind: i32) -> u64 {
    let text = slice(text, count);
    match kind {
        0 => sonic_rs::from_slice::<typed::Timeline>(text).map_or(0, |value| value.statuses.len() as u64),
        1 => sonic_rs::from_slice::<typed::FeatureCollection>(text).map_or(0, |value| value.features.len() as u64),
        _ => sonic_rs::from_slice::<typed::Catalog>(text).map_or(0, |value| value.performances.len() as u64),
    }
}

/// The same.
#[no_mangle]
pub unsafe extern "C" fn serde_reference_typed(text: *const u8, count: usize, kind: i32) -> u64 {
    let text = slice(text, count);
    match kind {
        0 => serde_json::from_slice::<typed::Timeline>(text).map_or(0, |value| value.statuses.len() as u64),
        1 => serde_json::from_slice::<typed::FeatureCollection>(text).map_or(0, |value| value.features.len() as u64),
        _ => serde_json::from_slice::<typed::Catalog>(text).map_or(0, |value| value.performances.len() as u64),
    }
}

/// A feed as an array of an enum (`shape`: 0 with its tag among the members, 1 with a tag and a content, 2 without a tag); how many there are, 0 if it's refused.
#[no_mangle]
pub unsafe extern "C" fn sonic_reference_enums(text: *const u8, count: usize, shape: i32) -> u64 {
    let text = slice(text, count);
    match shape {
        0 => sonic_rs::from_slice::<Vec<typed::FeedEvent>>(text).map_or(0, |value| value.len() as u64),
        1 => sonic_rs::from_slice::<Vec<typed::FeedMessage>>(text).map_or(0, |value| value.len() as u64),
        _ => sonic_rs::from_slice::<Vec<typed::FeedItem>>(text).map_or(0, |value| value.len() as u64),
    }
}

/// The same.
#[no_mangle]
pub unsafe extern "C" fn serde_reference_enums(text: *const u8, count: usize, shape: i32) -> u64 {
    let text = slice(text, count);
    match shape {
        0 => serde_json::from_slice::<Vec<typed::FeedEvent>>(text).map_or(0, |value| value.len() as u64),
        1 => serde_json::from_slice::<Vec<typed::FeedMessage>>(text).map_or(0, |value| value.len() as u64),
        _ => serde_json::from_slice::<Vec<typed::FeedItem>>(text).map_or(0, |value| value.len() as u64),
    }
}

// MARK: Writing

/// A text read as a value or as a type, to be written.
pub enum Written {
    Value(serde_json::Value),
    Document(sonic_rs::Value),
    Timeline(typed::Timeline),
    FeatureCollection(typed::FeatureCollection),
    Catalog(typed::Catalog),
}

/// `kind` as above, -1 for serde_json's value, and -2 for sonic-rs' document.
#[no_mangle]
pub unsafe extern "C" fn rust_reference_open(text: *const u8, count: usize, kind: i32) -> *mut Written {
    let text = slice(text, count);
    let value = match kind {
        -1 => Written::Value(serde_json::from_slice(text).unwrap()),
        -2 => Written::Document(sonic_rs::from_slice(text).unwrap()),
        0 => Written::Timeline(serde_json::from_slice(text).unwrap()),
        1 => Written::FeatureCollection(serde_json::from_slice(text).unwrap()),
        _ => Written::Catalog(serde_json::from_slice(text).unwrap()),
    };
    Box::into_raw(Box::new(value))
}

static mut OUTPUT: Vec<u8> = Vec::new();

/// Writes it into memory that's kept; how many bytes.
#[no_mangle]
#[allow(static_mut_refs)]
pub unsafe extern "C" fn serde_reference_write(value: *const Written) -> u64 {
    OUTPUT.clear();
    match &*value {
        Written::Value(value) => serde_json::to_writer(&mut OUTPUT, value).unwrap(),
        Written::Document(value) => serde_json::to_writer(&mut OUTPUT, value).unwrap(),
        Written::Timeline(value) => serde_json::to_writer(&mut OUTPUT, value).unwrap(),
        Written::FeatureCollection(value) => serde_json::to_writer(&mut OUTPUT, value).unwrap(),
        Written::Catalog(value) => serde_json::to_writer(&mut OUTPUT, value).unwrap(),
    }
    OUTPUT.len() as u64
}

/// The same.
#[no_mangle]
#[allow(static_mut_refs)]
pub unsafe extern "C" fn sonic_reference_write(value: *const Written) -> u64 {
    OUTPUT.clear();
    match &*value {
        Written::Value(value) => sonic_rs::to_writer(&mut OUTPUT, value).unwrap(),
        Written::Document(value) => sonic_rs::to_writer(&mut OUTPUT, value).unwrap(),
        Written::Timeline(value) => sonic_rs::to_writer(&mut OUTPUT, value).unwrap(),
        Written::FeatureCollection(value) => sonic_rs::to_writer(&mut OUTPUT, value).unwrap(),
        Written::Catalog(value) => sonic_rs::to_writer(&mut OUTPUT, value).unwrap(),
    }
    OUTPUT.len() as u64
}
