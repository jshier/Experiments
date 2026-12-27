public import Bytes

/// What a request must be to be sent as HTTP/2 or HTTP/3 (RFC 9113 §8.2.1, §8.3.1; RFC 9114 §4.2, §4.3.1, §4.4: the same rules).
package enum HTTPRequestRules {
    package static func isValid(method: RawSpan, scheme: RawSpan, authority: RawSpan, path: RawSpan, isConnect: Bool) -> Bool {
        guard isToken(method), !authority.containsByte(where: invalidAuthorityByte) else { return false }
        if isConnect { return scheme.byteCount == 0 && path.byteCount == 0 && authority.byteCount > 0 }
        guard scheme.byteCount > 0, !scheme.containsByte(where: invalidByte), path.byteCount > 0, !path.containsByte(where: invalidByte) else {
            return false
        }
        return path.byte(at: 0) == 0x2F || path.byteCount == 1 && path.byte(at: 0) == 0x2A && method.bytesEqual(("OPTIONS" as StaticString).bytes)
    }

    /// Whether an extended CONNECT can be sent (RFC 8441 §4, RFC 9220 §3): a protocol's name, and a scheme, path, and authority as another request's.
    package static func isValid(protocolName: RawSpan, scheme: RawSpan, authority: RawSpan, path: RawSpan) -> Bool {
        isToken(protocolName) && authority.byteCount > 0
            && isValid(method: ("GET" as StaticString).bytes, scheme: scheme, authority: authority, path: path, isConnect: false)
    }

    /// The index of the first field that can't be sent, if there is one.
    package static func firstInvalidField(in fields: borrowing HTTPFieldStore) -> Int? {
        guard fields.needsRequestCheck else { return nil }
        for index in 0..<fields.count where !isValid(fields.field(at: index)) { return index }
        return nil
    }

    /// A field of a request, as given: HTTP/1's capitals are allowed (they go out lowercase).
    private static func isValid(_ field: HTTPFieldView) -> Bool {
        guard HTTPFieldSectionValidator.isValidValue(field.value) else { return false }
        if let name = field.knownName { return !name.isPseudoHeader && name != .host }
        return isToken(field.name)
    }

    private static func isToken(_ bytes: RawSpan) -> Bool { bytes.byteCount > 0 && !bytes.containsByte(where: HTTPCharacters.nonToken) }

    /// Controls and the space: what would end a target or a line once this reached HTTP/1.
    @inline(__always)
    private static func invalidByte(_ lanes: ByteLanes) -> ByteMatches { lanes.matching(in: 0...0x20) | lanes.matching(0x7F) }

    /// Those and `@`: an authority has no userinfo (RFC 9113 §8.3.1, RFC 9114 §4.3.1).
    @inline(__always)
    private static func invalidAuthorityByte(_ lanes: ByteLanes) -> ByteMatches { invalidByte(lanes) | lanes.matching(0x40) }
}

/// Whether HTTP/2 and HTTP/3 leave a field out: `connection`, `keep-alive`, `proxy-connection`, `transfer-encoding`,
/// `upgrade`, and `te` unless it says `trailers` (RFC 9113 §8.2.2, RFC 9114 §4.2).
@inlinable @inline(__always)
package func isConnectionSpecificField(_ name: HTTPFieldName, value: RawSpan) -> Bool {
    // By index: `HTTPFieldName`'s derived `==`, from another module, can be a call per comparison.
    switch name.index {
    case HTTPFieldName.connection.index, HTTPFieldName.keepAlive.index, HTTPFieldName.proxyConnection.index,
         HTTPFieldName.transferEncoding.index, HTTPFieldName.upgrade.index: true
    case HTTPFieldName.te.index: !value.equalsIgnoringASCIICase("trailers")
    default: false
    }
}
