//! HTTP/1: httparse and verilith-http, each head from everything after its start, into arrays kept (or left uninitialized, as httparse has it).

use crate::fold;
use std::mem::MaybeUninit;
use std::slice::from_raw_parts;

const FIELDS: usize = 256;

#[inline(always)]
fn fold_field(hash: u64, offset: usize, name: usize, value: usize) -> u64 {
    fold(hash, offset as u64 ^ (name as u64) << 24 ^ (value as u64) << 40)
}

#[no_mangle]
pub unsafe extern "C" fn httparse_requests(bytes: *const u8, count: usize, offsets: *const usize, heads: usize) -> u64 {
    let (bytes, offsets) = (from_raw_parts(bytes, count), from_raw_parts(offsets, heads));
    let mut hash = 0;
    for &offset in offsets {
        let head = &bytes[offset..];
        let mut fields: [MaybeUninit<httparse::Header>; FIELDS] = [const { MaybeUninit::uninit() }; FIELDS];
        let mut request = httparse::Request::new(&mut []);
        let Ok(httparse::Status::Complete(length)) = request.parse_with_uninit_headers(head, &mut fields) else { return 0 };
        let start = head.as_ptr() as usize;
        for field in request.headers.iter() {
            hash = fold_field(hash, field.name.as_ptr() as usize - start, field.name.len(), field.value.len());
        }
        hash = fold(fold(hash, request.path.map_or(0, str::len) as u64), length as u64);
    }
    hash
}

#[no_mangle]
pub unsafe extern "C" fn httparse_responses(bytes: *const u8, count: usize, offsets: *const usize, heads: usize) -> u64 {
    let (bytes, offsets) = (from_raw_parts(bytes, count), from_raw_parts(offsets, heads));
    let config = httparse::ParserConfig::default();
    let mut hash = 0;
    for &offset in offsets {
        let head = &bytes[offset..];
        let mut fields: [MaybeUninit<httparse::Header>; FIELDS] = [const { MaybeUninit::uninit() }; FIELDS];
        let mut response = httparse::Response::new(&mut []);
        let Ok(httparse::Status::Complete(length)) = config.parse_response_with_uninit_headers(&mut response, head, &mut fields) else { return 0 };
        let start = head.as_ptr() as usize;
        for field in response.headers.iter() {
            hash = fold_field(hash, field.name.as_ptr() as usize - start, field.name.len(), field.value.len());
        }
        let line = response.code.unwrap_or(0) as u64 ^ (response.reason.map_or(0, str::len) as u64) << 16;
        hash = fold(fold(hash, line), length as u64);
    }
    hash
}

/// httparse has no decoder of bodies: a loop over its `parse_chunk_size`, as its users write.
#[no_mangle]
pub unsafe extern "C" fn httparse_chunked(bytes: *const u8, count: usize, slices: *mut u64) -> u64 {
    let bytes = from_raw_parts(bytes, count);
    let (mut at, mut total, mut hash) = (0, 0, 0);
    loop {
        let Ok(httparse::Status::Complete((used, size))) = httparse::parse_chunk_size(&bytes[at..]) else { return 0 };
        at += used;
        if size == 0 {
            // (The trailer section's end.)
            if bytes.get(at..at + 2) != Some(b"\r\n") { return 0 }
            break;
        }
        let end = at + size as usize;
        if bytes.get(end..end + 2) != Some(b"\r\n") { return 0 }
        hash = fold(hash, at as u64 ^ size << 32);
        total += size;
        at = end + 2;
    }
    *slices = hash;
    total
}

/// verilith-http's own interface, which also decides how the body is framed, and so refuses requests without `Host`.
#[no_mangle]
pub unsafe extern "C" fn verilith_requests(bytes: *const u8, count: usize, offsets: *const usize, heads: usize) -> u64 {
    let (bytes, offsets) = (from_raw_parts(bytes, count), from_raw_parts(offsets, heads));
    let mut fields = Vec::with_capacity(FIELDS);
    let mut hash = 0;
    for &offset in offsets {
        let head = &bytes[offset..];
        let Ok(verilith_http::Status::Complete(request)) = verilith_http::parse_request_with(head, 0, FIELDS, &mut fields) else { return 0 };
        for field in &fields {
            hash = fold_field(hash, field.name.start, field.name.end - field.name.start, field.value.end - field.value.start);
        }
        hash = fold(fold(hash, request.target().len() as u64), request.head_len as u64);
    }
    hash
}

#[no_mangle]
pub unsafe extern "C" fn verilith_responses(bytes: *const u8, count: usize, offsets: *const usize, heads: usize) -> u64 {
    let (bytes, offsets) = (from_raw_parts(bytes, count), from_raw_parts(offsets, heads));
    let mut fields = Vec::with_capacity(FIELDS);
    let mut hash = 0;
    for &offset in offsets {
        let head = &bytes[offset..];
        let Ok(verilith_http::Status::Complete(response)) = verilith_http::parse_response(head, false, false, &mut fields) else { return 0 };
        for field in &fields {
            hash = fold_field(hash, field.name.start, field.name.end - field.name.start, field.value.end - field.value.start);
        }
        hash = fold(fold(hash, response.status() as u64 ^ (response.reason().len() as u64) << 16), response.head_len as u64);
    }
    hash
}

/// verilith-http through its copy of httparse's interface: `Host` isn't asked for.
#[no_mangle]
pub unsafe extern "C" fn verilith_httparse_requests(bytes: *const u8, count: usize, offsets: *const usize, heads: usize) -> u64 {
    use verilith_http::httparse as parse;
    let (bytes, offsets) = (from_raw_parts(bytes, count), from_raw_parts(offsets, heads));
    let mut hash = 0;
    for &offset in offsets {
        let head = &bytes[offset..];
        let mut fields: [MaybeUninit<parse::Header>; FIELDS] = [const { MaybeUninit::uninit() }; FIELDS];
        let mut request = parse::Request::new(&mut []);
        let Ok(parse::Status::Complete(length)) = request.parse_with_uninit_headers(head, &mut fields) else { return 0 };
        let start = head.as_ptr() as usize;
        for field in request.headers.iter() {
            hash = fold_field(hash, field.name.as_ptr() as usize - start, field.name.len(), field.value.len());
        }
        hash = fold(fold(hash, request.path.map_or(0, str::len) as u64), length as u64);
    }
    hash
}

#[no_mangle]
pub unsafe extern "C" fn verilith_httparse_responses(bytes: *const u8, count: usize, offsets: *const usize, heads: usize) -> u64 {
    use verilith_http::httparse as parse;
    let (bytes, offsets) = (from_raw_parts(bytes, count), from_raw_parts(offsets, heads));
    let config = parse::ParserConfig::default();
    let mut hash = 0;
    for &offset in offsets {
        let head = &bytes[offset..];
        let mut fields: [MaybeUninit<parse::Header>; FIELDS] = [const { MaybeUninit::uninit() }; FIELDS];
        let mut response = parse::Response::new(&mut []);
        let Ok(parse::Status::Complete(length)) = config.parse_response_with_uninit_headers(&mut response, head, &mut fields) else { return 0 };
        let start = head.as_ptr() as usize;
        for field in response.headers.iter() {
            hash = fold_field(hash, field.name.as_ptr() as usize - start, field.name.len(), field.value.len());
        }
        let line = response.code.unwrap_or(0) as u64 ^ (response.reason.map_or(0, str::len) as u64) << 16;
        hash = fold(fold(hash, line), length as u64);
    }
    hash
}

/// verilith-http's decoder works in place, so the body is copied into `copy` first.
#[no_mangle]
pub unsafe extern "C" fn verilith_chunked(bytes: *const u8, count: usize, copy: *mut u8) -> u64 {
    std::ptr::copy_nonoverlapping(bytes, copy, count);
    match verilith_http::ChunkedDecoder::new().decode(std::slice::from_raw_parts_mut(copy, count)) {
        Ok(verilith_http::Chunked::Done { out, rest: 0 }) => out as u64,
        _ => 0,
    }
}
