import Bytes

/// One field section of a response, a head or its trailers, as an HTTP/2 or HTTP/3 client goes through it: the fields' rules
/// (``HTTPFieldSectionValidator``), and what the client needs to know of them, the status and `content-length`.
package struct HTTPResponseSection: Sendable {
    /// What a field is.
    package enum Verdict: Sendable {
        /// `:status`: the head begins.
        case status(HTTPStatus)
        /// A field to hand on.
        case field
        case malformedFields(HTTPFieldSectionError)
        /// A 101, which neither version has (RFC 9113 §8.6, RFC 9114 §4.5), or a `content-length` that's invalid or another
        /// than the first.
        case malformedMessage
    }

    @usableFromInline package var validator: HTTPFieldSectionValidator
    /// Whether the section's first event (a head's status, trailers' beginning) is due no more.
    @usableFromInline package var hasBegun = false
    @usableFromInline package var status = HTTPStatus.ok
    @usableFromInline package var contentLength: Int?

    package init(isTrailers: Bool) { validator = HTTPFieldSectionValidator(isTrailers ? .trailers : .response) }

    @inlinable package var isTrailers: Bool { validator.section == .trailers }

    /// Takes a field whose characters are valid if there's nothing else to ask of it: the section has begun, and the field isn't a
    /// pseudo-header field, `content-length`, `te`, or one of a connection's. Most aren't, and the rest are for
    /// ``judge(name:value:knownName:charactersChecked:)``.
    ///
    /// - Parameter knownName: Its ``HTTPFieldName/index``, or 0xFF.
    @inlinable @inline(always)
    package mutating func takesPlainly(_ knownName: UInt8) -> Bool {
        guard hasBegun, Self.isPlain(knownName) else { return false }
        validator.sawRegularField = true
        return true
    }

    @inlinable @inline(always)
    static func isPlain(_ knownName: UInt8) -> Bool {
        switch knownName {
        case HTTPFieldName.connection.index, HTTPFieldName.keepAlive.index, HTTPFieldName.proxyConnection.index,
             HTTPFieldName.transferEncoding.index, HTTPFieldName.upgrade.index, HTTPFieldName.te.index, HTTPFieldName.contentLength.index: false
        default: knownName > HTTPFieldName.pseudoProtocol.index
        }
    }

    /// Judges the next field: its characters too, unless they're known to be valid (``HTTPFieldSectionValidator``).
    package mutating func judge(name: RawSpan, value: RawSpan, knownName: HTTPFieldName?, charactersChecked: Bool) -> Verdict {
        do throws(HTTPFieldSectionError) {
            try validator.check(name: name, value: value, knownName: knownName, charactersChecked: charactersChecked)
        } catch {
            return .malformedFields(error)
        }
        if knownName == .pseudoStatus {
            // The validator accepted it: three digits, the first not 0.
            status = HTTPStatus(uncheckedCode: validator.pseudoHeaders.status)
            hasBegun = true
            return status == .switchingProtocols ? .malformedMessage : .status(status)
        }
        guard !isTrailers else { return .field }
        guard hasBegun else { return .malformedFields(.missingPseudoHeader) }
        if knownName == .contentLength, status.code >= 200 {
            guard let length = HTTPToken.contentLength(value), contentLength == nil || contentLength == length else { return .malformedMessage }
            contentLength = length
        }
        return .field
    }

    /// The length a final head gives the response's body: `nil` if it doesn't, 0 for a response without one whatever the
    /// field says (to HEAD, 204, 304).
    package func bodyLength(isHead: Bool, isConnect: Bool) -> Int? {
        // A tunnel, whatever the success (RFC 9110 §9.3.6, §8.6: a client ignores the field).
        if isConnect, status.code < 300 { return nil }
        return isHead || status == .noContent || status == .notModified ? 0 : contentLength
    }
}
