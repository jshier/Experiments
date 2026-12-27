public import Bytes

/// Why a text couldn't be read as a type, and where.
public struct JSONReadingError: Error, Equatable {
    /// What was wrong.
    public enum Reason: Equatable, Sendable {
        /// The text isn't JSON, or there's more of it than was allowed.
        case text(BytesError)
        /// There's something else where a value of a type should be.
        case mismatch(expected: String)
        /// A number that the type can't hold.
        case outOfRange(type: String)
        /// A member that has to be there isn't.
        case missing(name: String)
        /// A member that the type doesn't have, where that's refused.
        case unknown(name: String)
        /// Something the type itself refused.
        case refused(String)
    }

    public var reason: Reason

    /// Where in the text, in bytes: the value that's wrong, or the object that a member is missing from.
    ///
    /// For ``Reason/text(_:)`` it's the first byte that can't be there: the text's end if it's cut short, what follows its value if that's too much, the value that's one too many or too
    /// deep. (Of a character that isn't UTF-8, its first.)
    public var offset: Int

    /// The names and indices that lead there from the outermost value.
    public var path: [JSONPathComponent] = []

    public init(reason: Reason, offset: Int, path: [JSONPathComponent] = []) {
        self.reason = reason
        self.offset = offset
        self.path = path
    }
}

extension JSONReadingError: CustomStringConvertible {
    public var description: String {
        let place = path.isEmpty ? "" : " at " + path.jsonPathText
        return switch reason {
        case let .text(error): "not JSON (\(error))\(place) (byte \(offset))"
        case let .mismatch(expected): "no \(expected)\(place) (byte \(offset))"
        case let .outOfRange(type): "a number that \(type) can't hold\(place) (byte \(offset))"
        case let .missing(name): "no member \"\(name)\"\(place) (byte \(offset))"
        case let .unknown(name): "an unknown member \"\(name)\"\(place) (byte \(offset))"
        case let .refused(reason): "\(reason)\(place) (byte \(offset))"
        }
    }
}

/// A step from a value to one in it.
public enum JSONPathComponent: Hashable, Sendable {
    case name(String)
    case index(Int)
}

public extension [JSONPathComponent] {
    /// The path as it's mostly written: `users[2].name`.
    var jsonPathText: String {
        var text = ""
        for component in self {
            switch component {
            case let .name(name): text += text.isEmpty ? name : "." + name
            case let .index(index): text += "[\(index)]"
            }
        }
        return text
    }
}
