// hparse (Tools/test-data fetch hparse) with C's calling convention: ../Sources/ZigReferences/include/ZigReferences.h.

const hparse = @import("hparse");

const field_count = 256;

inline fn fold(hash: u64, value: u64) u64 {
    return (hash << 13 | hash >> 51) ^ value;
}

inline fn foldFields(start: u64, head: [*]const u8, fields: []const hparse.Header) u64 {
    var hash = start;
    for (fields) |field| {
        hash = fold(hash, (@intFromPtr(field.key.ptr) - @intFromPtr(head)) ^ field.key.len << 24 ^ field.value.len << 40);
    }
    return hash;
}

export fn hparse_requests(bytes: [*]const u8, count: usize, offsets: [*]const usize, heads: usize) u64 {
    var hash: u64 = 0;
    for (offsets[0..heads]) |offset| {
        const head = bytes[offset..count];
        var method: hparse.Method = .unknown;
        var path: ?[]const u8 = null;
        var version: hparse.Version = .@"1.0";
        var fields: [field_count]hparse.Header = undefined;
        var n: usize = 0;
        const length = hparse.parseRequest(head, &method, &path, &version, &fields, &n) catch return 0;
        hash = fold(fold(foldFields(hash, head.ptr, fields[0..n]), path.?.len), length);
    }
    return hash;
}

export fn hparse_responses(bytes: [*]const u8, count: usize, offsets: [*]const usize, heads: usize) u64 {
    var hash: u64 = 0;
    for (offsets[0..heads]) |offset| {
        const head = bytes[offset..count];
        var version: hparse.Version = .@"1.0";
        var status: u16 = 0;
        var reason: ?[]const u8 = null;
        var fields: [field_count]hparse.Header = undefined;
        var n: usize = 0;
        const length = hparse.parseResponse(head, &version, &status, &reason, &fields, &n) catch return 0;
        hash = fold(fold(foldFields(hash, head.ptr, fields[0..n]), status ^ reason.?.len << 16), length);
    }
    return hash;
}
