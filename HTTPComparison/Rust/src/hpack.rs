//! HPACK: loona-hpack and httlib-hpack, one coder for a sequence of blocks (CReferences.h has the layout of what's passed).

use crate::fold;
use std::slice::{from_raw_parts, from_raw_parts_mut};

#[inline(always)]
fn fold_decoded(hash: u64, name: &[u8], value: &[u8]) -> u64 {
    fold(hash, name[0] as u64 ^ (name.len() as u64) << 8 ^ (value.len() as u64) << 32)
}

#[no_mangle]
pub unsafe extern "C" fn loona_decode(bytes: *const u8, ends: *const usize, count: usize) -> u64 {
    let ends = from_raw_parts(ends, count);
    let bytes = from_raw_parts(bytes, ends[count - 1]);
    let mut decoder = loona_hpack::Decoder::new();
    let (mut hash, mut start) = (0, 0);
    for &end in ends {
        if decoder.decode_with_cb(&bytes[start..end], |name, value| hash = fold_decoded(hash, &name, &value)).is_err() { return 0 }
        start = end;
    }
    hash
}

/// httlib-hpack takes a vector, which it empties, and gives vectors: both kept where it can.
#[no_mangle]
pub unsafe extern "C" fn httlib_decode(bytes: *const u8, ends: *const usize, count: usize) -> u64 {
    let ends = from_raw_parts(ends, count);
    let bytes = from_raw_parts(bytes, ends[count - 1]);
    let mut decoder = httlib_hpack::Decoder::with_dynamic_size(4096);
    let (mut input, mut fields) = (Vec::with_capacity(1 << 16), Vec::with_capacity(256));
    let (mut hash, mut start) = (0, 0);
    for &end in ends {
        input.clear();
        input.extend_from_slice(&bytes[start..end]);
        fields.clear();
        if decoder.decode(&mut input, &mut fields).is_err() { return 0 }
        for (name, value, _) in &fields { hash = fold_decoded(hash, name, value) }
        start = end;
    }
    hash
}

/// Field j of `text`, by `offsets[3j..]`.
#[inline(always)]
unsafe fn field<'a>(text: *const u8, offsets: *const u32, index: usize) -> (&'a [u8], &'a [u8]) {
    let at = offsets.add(3 * index);
    let (offset, name, value) = (*at as usize, *at.add(1) as usize, *at.add(2) as usize);
    (from_raw_parts(text.add(offset), name), from_raw_parts(text.add(offset + name), value))
}

/// (It doesn't use Huffman's code.)
#[no_mangle]
pub unsafe extern "C" fn loona_encode(text: *const u8, offsets: *const u32, set_ends: *const usize, count: usize, out: *mut u8, capacity: usize, ends: *mut usize) -> u64 {
    let set_ends = from_raw_parts(set_ends, count);
    let mut encoder = loona_hpack::Encoder::new();
    let mut to = &mut from_raw_parts_mut(out, capacity)[..];
    let mut start = 0;
    for (index, &end) in set_ends.iter().enumerate() {
        if encoder.encode_into((start..end).map(|index| field(text, offsets, index)), &mut to).is_err() { return 0 }
        *ends.add(index) = capacity - to.len();
        start = end;
    }
    (capacity - to.len()) as u64
}

/// httlib-hpack takes each field in vectors of its own: making them is part of using it.
#[no_mangle]
pub unsafe extern "C" fn httlib_encode(text: *const u8, offsets: *const u32, set_ends: *const usize, count: usize, out: *mut u8, capacity: usize, ends: *mut usize) -> u64 {
    use httlib_hpack::Encoder;
    let set_ends = from_raw_parts(set_ends, count);
    let mut encoder = Encoder::with_dynamic_size(4096);
    let flags = Encoder::HUFFMAN_NAME | Encoder::HUFFMAN_VALUE | Encoder::WITH_INDEXING | Encoder::BEST_FORMAT;
    let mut to = Vec::from_raw_parts(out, 0, capacity);
    let mut start = 0;
    let mut is_good = true;
    for (index, &end) in set_ends.iter().enumerate() {
        for index in start..end {
            let (name, value) = field(text, offsets, index);
            is_good &= encoder.encode((name.to_vec(), value.to_vec(), flags), &mut to).is_ok();
        }
        *ends.add(index) = to.len();
        start = end;
    }
    let written = to.len();
    // (The memory is the caller's: `out` had room, so it never moved.)
    assert!(to.capacity() == capacity);
    std::mem::forget(to);
    if is_good { written as u64 } else { 0 }
}

/// Field sections without instructions. It gives vectors.
#[no_mangle]
pub unsafe extern "C" fn quiche_decode(bytes: *const u8, section_ends: *const usize, count: usize) -> u64 {
    use crate::h3::NameValue;
    let ends = from_raw_parts(section_ends, count);
    let bytes = from_raw_parts(bytes, ends[count - 1]);
    let mut decoder = crate::h3::qpack::Decoder::new();
    let (mut hash, mut start) = (0, 0);
    for &end in ends {
        let Ok(fields) = decoder.decode(&bytes[start..end], u64::MAX) else { return 0 };
        for field in &fields { hash = fold_decoded(hash, field.name(), field.value()) }
        start = end;
    }
    hash
}

#[no_mangle]
pub unsafe extern "C" fn quiche_encode(text: *const u8, offsets: *const u32, set_ends: *const usize, count: usize, out: *mut u8, capacity: usize, ends: *mut usize) -> u64 {
    let set_ends = from_raw_parts(set_ends, count);
    let out = from_raw_parts_mut(out, capacity);
    let mut encoder = crate::h3::qpack::Encoder::new();
    let mut fields = Vec::with_capacity(256);
    let (mut start, mut written) = (0, 0);
    for (index, &end) in set_ends.iter().enumerate() {
        fields.clear();
        fields.extend((start..end).map(|index| field(text, offsets, index)));
        let Ok(count) = encoder.encode(&fields, &mut out[written..]) else { return 0 };
        written += count;
        *ends.add(index) = written;
        start = end;
    }
    written as u64
}
