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
