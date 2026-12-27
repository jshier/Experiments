//! The Rust crates HTTPBytes is compared with, for C: ../../Sources/RustReferences/include/RustReferences.h.

mod connections;
mod h3;
mod heads;
mod hpack;
mod values;

/// As CReferences.h's `http_fold`.
#[inline(always)]
pub(crate) fn fold(hash: u64, value: u64) -> u64 {
    hash.rotate_left(13) ^ value
}
