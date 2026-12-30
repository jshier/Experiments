@_exported public import BytesJSON

// The `BytesJSONMacros` product: `@JSONRecord`, kept out of BytesJSON so that needs no swift-syntax. What it generates can be written by hand with `JSONReadable` and `JSONWritable`.

/// A struct that reads itself from a JSON object and writes itself as one, or an enum that does so as its raw value, or as the one of its cases that it is and its values.
///
/// ```swift
/// @JSONRecord
/// struct Status {
///     var id: Int
///     @JSONName("created_at") var createdAt: String
///     var inReplyTo: Int?                 // may be missing or null
///     var tags: [String] = []             // may be missing
///     var user: User                      // another record
/// }
///
/// @JSONRecord enum Kind: String { case user, page }
///
/// let status = try Status(json: bytes)
/// ```
///
/// Generates a ``BytesJSON/JSONReadable`` conformance: one pass over the text, each member read straight into its type. Every stored property is a member, and needs a type annotation. Names are
/// told apart by one number made of their first bytes, for which the macro finds a way that gives each its own, and then compared with one. And a ``BytesJSON/JSONWritable`` one: members in the order they're declared, `nil` left out, unless
/// the property has another value where it's missing: then it's `null`.
///
/// ## Enums whose cases have values
///
/// Their text has one of three shapes:
///
/// ```swift
/// @JSONRecord enum Shape { case circle(radius: Double), line(Double, Double), empty }
/// // {"circle":{"radius":1}}, {"line":{"_0":1,"_1":2}}, {"empty":{}}
///
/// @JSONRecord(tag: "type") enum Event { case push(Push), moved(x: Int, y: Int), ping }
/// // {"type":"push","branch":"main"}, {"type":"moved","x":1,"y":2}, {"type":"ping"}
///
/// @JSONRecord(tag: "type", content: "data") enum Reply { case push(Push), count(Int), moved(x: Int, y: Int), done }
/// // {"type":"push","data":{"branch":"main"}}, {"type":"count","data":3}, {"type":"moved","data":{"x":1,"y":2}}, {"type":"done"}
/// ```
///
/// - **Without a tag** it's what the compiler's own `Codable` reads and writes: an object with one member that's called as a case is. Others beside it are unknown members; two cases, or none, are refused.
///   One thing is otherwise: a value that's missing and has a default (`case page(limit: Int = 20)`) gets that, as a struct's member does. So one that's `nil` and has another default is written as
///   `null`.
/// - **With a tag** the case's values are members beside it. They need labels, except for a value that's alone: that has to be a `@JSONRecord` struct (a ``BytesJSON/JSONObjectValue``; another type is an
///   error of the compiler's), whose members they are. If that struct has a member with the tag's name itself, it reads the tag, and the name is written twice.
/// - **With a tag and a content** a value that's alone and has no label is the content, of any type. Others are the content's members. A case without values has no content, and goes past one.
///
/// The tag can be anywhere, but reading is fastest if it's first, which is where it's written. Otherwise the members before it are gone past, and then read. So values inside each other that all have their
/// tag last are gone past once for each that they're in: the time grows with the text's length times its depth, which `maximumDepth` limits.
///
/// `@JSONName` gives a case another name; a value's is its label. A case that's `@JSONUnknown` takes tags that no other has.
///
/// - Parameters:
///   - tag: For an enum: the name of the member that says which case it is.
///   - content: For an enum with a tag: the name of the member that has the case's values. Without it they're beside the tag.
///   - names: What members, and an enum's cases and their values, are called in the text if they have no `@JSONName`. (Raw values are what they are.)
///   - unknownMembers: What happens to members that the type doesn't have, in an enum's case beside the case's own too. They're checked as any other part of the text either way. For a struct beside its
///     enum's tag, the struct's own says it.
///   - uses: Whether the type is read, written, or both: its members' types have to be the same.
@attached(extension, conformances: JSONReadable, JSONWritable, JSONObjectValue, names: named(read(from:)), named(init(_json:)), named(_readJSON(_:from:into:)), named(_missingJSON(in:)), named(_JSONMembers), named(write(to:)))
public macro JSONRecord(
    tag: StaticString? = nil, content: StaticString? = nil, names: JSONNameStyle = .asWritten, unknownMembers: JSONUnknownMembers = .ignored, uses: JSONRecordUses = .readingAndWriting
) =
    #externalMacro(module: "BytesMacrosPlugin", type: "JSONRecordMacro")

/// What a `@JSONRecord` is for.
public enum JSONRecordUses: Sendable {
    case readingAndWriting, reading, writing
}

/// What a member of a `@JSONRecord` struct, or a case of an enum whose cases have values or a tag, is called in the text.
@attached(peer)
public macro JSONName(_ name: String) = #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// The case of a `@JSONRecord` enum with a tag that takes every tag that no other case has. Without one they're refused.
///
/// ```swift
/// @JSONRecord(tag: "type") enum Event {
///     case ping
///     @JSONUnknown case other(String)      // {"type":"pong","at":5} is `.other("pong")`
/// }
/// ```
///
/// Its one value keeps the tag, and nothing keeps what's beside it. Without a value it doesn't know the tag either, so that it can't be written: that's for enums that are only read (`uses: .reading`).
@attached(peer)
public macro JSONUnknown() = #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// What a `@JSONRecord`'s members are called in the text.
public enum JSONNameStyle: Sendable {
    /// As the properties are.
    case asWritten
    /// `createdAt` as `created_at`, as Foundation's `JSONEncoder.KeyEncodingStrategy.convertToSnakeCase` does for nearly all names: `imageURL` is `image_url`. Not for one that begins with several capitals: `URLString` is
    /// `url_string` here, and `u_rl_string` there.
    case snakeCase
}

/// What a `@JSONRecord` does with members it doesn't have.
public enum JSONUnknownMembers: Sendable {
    /// Goes past them.
    case ignored
    /// Refuses the text.
    case refused
}
