import Bytes
public import HTTPBytes

/// An extension offered or agreed to (RFC 6455 §9.1): a name, and parameters whose meaning is the extension's.
public struct WebSocketExtension: Sendable, Hashable {
    public struct Parameter: Sendable, Hashable {
        public var name: String
        /// Its value, out of its quotes, or `nil` for one that's only a name.
        public var value: String?

        public init(_ name: String, _ value: String? = nil) {
            self.name = name
            self.value = value
        }
    }

    public var name: String
    public var parameters: [Parameter]

    public init(_ name: String, _ parameters: [Parameter] = []) {
        self.name = name
        self.parameters = parameters
    }

    /// The extensions in a `Sec-WebSocket-Extensions` field's value, in order: the same one may be offered more than once, with other parameters, the one preferred
    /// first (RFC 7692 §5.1).
    ///
    /// - Throws: `HTTPFieldValueError` for a value that isn't such a list, one with a quoted value that isn't a token among them.
    public static func parse(_ value: RawSpan) throws(HTTPFieldValueError) -> [WebSocketExtension] {
        var result: [WebSocketExtension] = []
        var elements = HTTPListElements(value)
        while let element = try elements.next() {
            let nameEnd = element.firstByteOffset(where: HTTPCharacters.nonToken) ?? element.byteCount
            var parsed = try WebSocketExtension(token(element.extracting(..<nameEnd)))
            var parameters = HTTPParameters(allowingNamesAlone: element.extracting(droppingFirst: nameEnd))
            while let parameter = try parameters.next() {
                try parsed.parameters.append(Parameter(token(parameter.name), parameter.hasValue ? text(of: parameter.value) : nil))
            }
            result.append(parsed)
        }
        return result
    }

    static func isToken(_ bytes: RawSpan) -> Bool { bytes.byteCount > 0 && !bytes.containsByte(where: HTTPCharacters.nonToken) }

    private static func token(_ bytes: RawSpan) throws(HTTPFieldValueError) -> String {
        guard isToken(bytes) else { throw .invalidToken }
        return String(validUTF8PrefixOf: bytes)
    }

    /// A value out of its quotes, which must be a token there too (RFC 6455 §9.1).
    private static func text(of value: borrowing HTTPParameterValue) throws(HTTPFieldValueError) -> String {
        switch value {
        case let .token(token): return try Self.token(token)
        case let .quoted(string):
            guard string.hasEscapes else { return try token(string.escaped) }
            var bytes = [UInt8](repeating: 0, count: string.byteCount)
            var span = bytes.mutableSpan
            var writer = AlignedBytesWriter(&span)
            do throws(BytesError) { try string.write(to: &writer) } catch { throw .invalidParameter }
            return try token(bytes.span.bytes)
        }
    }

    /// As it's written in a field.
    var text: String {
        parameters.reduce(into: name) { text, parameter in
            text += "; " + parameter.name
            if let value = parameter.value { text += "=" + value }
        }
    }
}
