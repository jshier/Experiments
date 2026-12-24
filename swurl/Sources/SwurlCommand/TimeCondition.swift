import HTTPBytes

/// `-z`: a document is wanted only if it was changed after a time, or only if it wasn't.
struct TimeCondition: Sendable {
    /// Seconds since 1970.
    var time: Int
    /// `If-Unmodified-Since`: a dash before the date.
    var wantsOlder = false
    /// `Last-Modified`, of all things: curl's meaning of an equals sign before the date.
    var isExact = false

    /// The request's field's name.
    var name: StaticString { isExact ? "Last-Modified" : wantsOlder ? "If-Unmodified-Since" : "If-Modified-Since" }

    /// The request's field.
    var line: [UInt8] {
        [UInt8]("\(name): \(HTTPDate(secondsSince1970: Int64(time)).description)".utf8)
    }

    /// Whether a document last changed at `date` is wanted. A server needn't look at the condition.
    func holds(for date: HTTPDate) -> Bool {
        wantsOlder ? date.secondsSince1970 <= time : date.secondsSince1970 > time
    }
}
