@_exported public import BytesJSON

// The `BytesJSONMacros` product: `@JSONRecord`, kept out of BytesJSON so that needs no swift-syntax. What it generates can be written by hand with `JSONReadable` and `JSONWritable`.

/// A struct that reads itself from a JSON object and writes itself as one, or an enum that does so as its raw value.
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
/// - Parameters:
///   - names: What members are called in the text if they have no `@JSONName`.
///   - unknownMembers: What happens to members that the type doesn't have. They're checked as any other part of the text either way.
///   - uses: Whether the type is read, written, or both: its members' types have to be the same.
@attached(extension, conformances: JSONReadable, JSONWritable, names: named(read(from:)), named(init(_json:)), named(_readJSON(_:from:into:)), named(_missingJSON(in:)), named(_JSONMembers), named(write(to:)))
public macro JSONRecord(names: JSONNameStyle = .asWritten, unknownMembers: JSONUnknownMembers = .ignored, uses: JSONRecordUses = .readingAndWriting) =
    #externalMacro(module: "BytesMacrosPlugin", type: "JSONRecordMacro")

/// What a `@JSONRecord` is for.
public enum JSONRecordUses: Sendable {
    case readingAndWriting, reading, writing
}

/// What a member of a `@JSONRecord` struct is called in the text.
@attached(peer)
public macro JSONName(_ name: String) = #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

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
