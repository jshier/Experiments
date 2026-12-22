import DiskTestSupport
import Foundation

// What only Darwin has, behind one function each, so test bodies stay plain and compile everywhere. Tests calling one
// carry the trait that says what they need (`.needs(.extendedAttributes)`): elsewhere they're skipped, and a call that
// gets through anyway throws.

/// `copyfile(COPYFILE_PACK | COPYFILE_XATTR)`: `source`'s extended attributes packed into an AppleDouble file at
/// `packed`, as `ditto -c` writes `._NAME`.
///
/// - Throws: `TestFailure` if `copyfile` fails, or on a platform without it.
func packAppleDouble(_ source: URL, into packed: URL) throws {
    #if canImport(Darwin)
    // Unsafe: `copyfile` with C strings from Swift strings. Safe: valid for the call; no state.
    guard unsafe copyfile(source.path(percentEncoded: false), packed.path(percentEncoded: false), nil, copyfile_flags_t(COPYFILE_PACK | COPYFILE_XATTR)) == 0 else {
        throw TestFailure(description: "copyfile pack: \(errno)")
    }
    #else
    throw TestFailure(description: "copyfile pack: only Darwin has copyfile")
    #endif
}

/// bsdtar (libarchive's `tar`), whose formats and options these tests use: a Mac's `tar`.
let bsdtar: String = {
    #if canImport(Darwin)
    "/usr/bin/tar"
    #else
    "/usr/bin/bsdtar"
    #endif
}()
