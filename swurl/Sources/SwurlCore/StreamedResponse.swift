internal import Bytes
public import HTTPBytes

/// A response that comes as events, not as text: HTTP/2's and HTTP/3's, whose own framing says where fields and bodies end. It
/// goes through the same rules as an HTTP/1 one, and is shown the same way: its head is written out as curl writes it.
public extension ResponseReader {
    /// The status of a head that starts.
    mutating func beginHead(_ status: HTTPStatus, version: HTTPVersion, info: inout TransferInfo) {
        if !hasBegun { begin(&info) }
        resetHead()
        statusLine = (version, status)
        // `HTTP/2 200 `
        headTextByteCount = 13
        guard expectations.keepsHeadText else { return }
        headText.removeAll(keepingCapacity: true)
        headText.append(copying: version == .http3 ? ("HTTP/3 " as StaticString).bytes : ("HTTP/2 " as StaticString).bytes)
        headText.append(asciiDecimal: status.code)
        headText.append(copying: (" \r\n" as StaticString).bytes)
    }

    /// One of its fields, or, after the body, a trailer.
    mutating func addField(_ field: HTTPFieldView, handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo) throws(TransferError) {
        guard !isReadingTrailers else { return try handler.receiveTrailer(field) }
        try receive(field, handler: &handler, info: &info)
        headTextByteCount &+= field.name.byteCount &+ field.value.byteCount &+ 4
        guard expectations.keepsHeadText else { return }
        headText.append(copying: field.name)
        headText.append(copying: (": " as StaticString).bytes)
        headText.append(copying: field.value)
        headText.append(copying: ("\r\n" as StaticString).bytes)
    }

    /// Its end. An interim head is followed by another; after a final one, the stream's end says that the response is whole, even when
    /// nothing comes in between (``endBody(handler:)``): it's then that a length announced and not sent shows.
    mutating func endHead(handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo) throws(TransferError) {
        headTextByteCount &+= 2
        if expectations.keepsHeadText {
            headText.append(copying: ("\r\n" as StaticString).bytes)
            var text: [UInt8] = []
            swap(&text, &headText)
            defer { swap(&text, &headText) }
            try endHead(text.span.bytes, byteCount: headTextByteCount, isStreamed: true, handler: &handler, info: &info)
        } else {
            try endHead(RawSpan(), byteCount: headTextByteCount, isStreamed: true, handler: &handler, info: &info)
        }
        try handler.flush()
    }

    /// Some of the body.
    mutating func addBody(_ bytes: RawSpan, handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo) throws(TransferError) {
        guard !isDone else { return }
        try deliver(bytes, handler: &handler, info: &info)
    }

    /// The stream's end.
    mutating func endBody(handler: inout some ResponseHandler & ~Copyable) throws(TransferError) {
        guard !isDone else { return }
        try finishBody(handler: &handler)
        phase = .done
    }
}
