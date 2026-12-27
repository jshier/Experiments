//! Field values and URLs: value i is `bytes[starts[i]..ends[i]]`. Each function folds what it reads of every value, or returns 0 when one is refused.

use crate::fold;
use sfv::visitor::{DictionaryVisitor, EntryVisitor, InnerListVisitor, ItemVisitor, ListVisitor, ParameterVisitor};
use sfv::{BareItemFromInput, GenericBareItem, KeyRef, Parser};
use std::cell::Cell;
use std::io::Write;
use std::slice::from_raw_parts;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

#[inline(always)]
unsafe fn each(bytes: *const u8, starts: *const usize, ends: *const usize, count: usize, read: impl Fn(&[u8]) -> Option<u64>) -> u64 {
    let mut hash = 0;
    for index in 0..count {
        let (start, end) = (*starts.add(index), *ends.add(index));
        match read(from_raw_parts(bytes.add(start), end - start)) {
            Some(value) => hash = fold(hash, value),
            None => return 0,
        }
    }
    hash
}

#[no_mangle]
pub unsafe extern "C" fn httpdate_parse(bytes: *const u8, starts: *const usize, ends: *const usize, count: usize) -> u64 {
    each(bytes, starts, ends, count, |value| {
        let date = httpdate::parse_http_date(std::str::from_utf8(value).ok()?).ok()?;
        Some(date.duration_since(UNIX_EPOCH).ok()?.as_secs())
    })
}

/// `count` dates, `step` seconds apart, each into the same 29 bytes; every one's last digits folded.
#[no_mangle]
pub extern "C" fn httpdate_write(first: u64, step: u64, count: u64) -> u64 {
    let (mut hash, mut out) = (0, [0u8; 29]);
    for index in 0..count {
        let date: SystemTime = UNIX_EPOCH + Duration::from_secs(first + index * step);
        if write!(&mut out[..], "{}", httpdate::HttpDate::from(date)).is_err() { return 0 }
        hash = fold(hash, u64::from_le_bytes(out[17..25].try_into().unwrap()) ^ u64::from_le_bytes(out[4..12].try_into().unwrap()));
    }
    hash
}

#[no_mangle]
pub unsafe extern "C" fn url_parse(bytes: *const u8, starts: *const usize, ends: *const usize, count: usize) -> u64 {
    each(bytes, starts, ends, count, |value| {
        let url = url::Url::parse(std::str::from_utf8(value).ok()?).ok()?;
        let query = url.query().map_or(0, |query| query.len() + 1);
        Some(url.host_str()?.len() as u64 | (url.path().len() as u64) << 16 | (query as u64) << 32 | (url.port_or_known_default()? as u64) << 48)
    })
}

#[no_mangle]
pub unsafe extern "C" fn cookie_parse(bytes: *const u8, starts: *const usize, ends: *const usize, count: usize) -> u64 {
    each(bytes, starts, ends, count, |value| {
        let mut hash = 1;
        for cookie in cookie::Cookie::split_parse(std::str::from_utf8(value).ok()?) {
            let cookie = cookie.ok()?;
            hash = fold(hash, cookie.name().len() as u64 | (cookie.value().len() as u64) << 32);
        }
        Some(hash)
    })
}

// Structured Fields, by visitors: nothing is collected. (A string with escapes, and a byte sequence, are decoded into memory of their own.)

struct Sum<'a>(&'a Cell<u64>);

impl Sum<'_> {
    #[inline(always)]
    fn add(&self, value: u64) { self.0.set(self.0.get().wrapping_add(value)) }

    #[inline(always)]
    fn add_item(&self, item: &BareItemFromInput) {
        self.add(match item {
            GenericBareItem::Integer(value) => i64::from(*value) as u64,
            GenericBareItem::Decimal(value) => i64::from(value.as_integer_scaled_1000()) as u64,
            GenericBareItem::String(value) => value.as_str().len() as u64,
            GenericBareItem::Token(value) => value.as_str().len() as u64,
            GenericBareItem::ByteSequence(_) => 1,
            GenericBareItem::Boolean(value) => *value as u64,
            GenericBareItem::Date(value) => i64::from(value.unix_seconds()) as u64,
            GenericBareItem::DisplayString(value) => value.len() as u64,
        });
    }
}

impl<'de> DictionaryVisitor<'de> for Sum<'_> {
    type Out = ();
    fn entry(&mut self, key: &'de KeyRef) -> impl EntryVisitor<'de> {
        self.add(key.as_str().len() as u64);
        Sum(self.0)
    }
    fn finish(self) {}
}

impl<'de> ListVisitor<'de> for Sum<'_> {
    type Out = ();
    fn entry(&mut self) -> impl EntryVisitor<'de> { Sum(self.0) }
    fn finish(self) {}
}

impl<'de> EntryVisitor<'de> for Sum<'_> {
    fn item(self) -> impl ItemVisitor<'de> { move |item: BareItemFromInput<'de>| { self.add_item(&item); self } }
    fn inner_list(self) -> impl InnerListVisitor<'de> { self }
}

/// (Parameters of inner lists and of the items in them aren't added: HTTPBytes' benchmark doesn't.)
struct Ignored;

impl<'de> ParameterVisitor<'de> for Ignored {
    type Out = ();
    fn parameter(&mut self, _: &'de KeyRef) -> impl sfv::visitor::BareItemVisitor<'de> { |_: BareItemFromInput<'de>| {} }
    fn finish(self) {}
}

impl<'de> InnerListVisitor<'de> for Sum<'_> {
    fn item(&mut self) -> impl ItemVisitor<'de> {
        let sum = Sum(self.0);
        move |item: BareItemFromInput<'de>| { sum.add_item(&item); Ignored }
    }
    fn finish(self) -> impl ParameterVisitor<'de> { Ignored }
}

impl<'de> ParameterVisitor<'de> for Sum<'_> {
    type Out = ();
    fn parameter(&mut self, key: &'de KeyRef) -> impl sfv::visitor::BareItemVisitor<'de> {
        self.add(key.as_str().len() as u64);
        |_: BareItemFromInput<'de>| {}
    }
    fn finish(self) {}
}

/// One field's value read `count` times.
#[no_mangle]
pub unsafe extern "C" fn sfv_dictionary(bytes: *const u8, length: usize, count: usize) -> u64 {
    let (bytes, sum) = (from_raw_parts(bytes, length), Cell::new(0));
    for _ in 0..count {
        if Parser::new(std::hint::black_box(bytes)).parse_dictionary_with_visitor(Sum(&sum)).is_err() { return 0 }
    }
    sum.get()
}

#[no_mangle]
pub unsafe extern "C" fn sfv_list(bytes: *const u8, length: usize, count: usize) -> u64 {
    let (bytes, sum) = (from_raw_parts(bytes, length), Cell::new(0));
    for _ in 0..count {
        if Parser::new(std::hint::black_box(bytes)).parse_list_with_visitor(Sum(&sum)).is_err() { return 0 }
    }
    sum.get()
}
