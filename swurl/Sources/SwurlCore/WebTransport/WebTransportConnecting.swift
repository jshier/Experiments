internal import Bytes
internal import BytesQUIC
internal import BytesSockets
internal import Darwin
internal import HTTP3
internal import HTTPBytes
internal import WebTransport

/// A session that was asked for, on a connection of its own.
struct WebTransportOpened: ~Copyable {
    let connection: Connection
    let state: HTTP3State
    var session: WebTransportSession
    let datagramSendBuffer: Int
}

extension Client {
    /// Connects to an `https:` URL's server by HTTP/3, and asks it for a session.
    func openWebTransport(_ url: String, _ options: WebTransportClientOptions, until deadline: Deadline, abort: HandshakeAbort? = nil) throws(WebTransportFailure) -> WebTransportOpened {
        let bytes = Array(url.utf8), parsed: HTTPURL
        do { parsed = try HTTPURL(inAnyScript: bytes.span.bytes, defaultScheme: nil) } catch { throw .transfer(.rejectedURL(error)) }
        guard parsed.scheme == .https else { throw .transfer(TransferError(.unsupportedProtocol, "WebTransport needs an https URL")) }
        var transfer = options.transfer, info = TransferInfo(), record = ConnectionRecord()
        transfer.http3 = .only
        transfer.sendsEarlyData = false
        transfer.webTransport = WebTransportConnectionOptions(options)
        // (Nothing takes QUIC through a proxy yet: then there's no connection, rather than one that goes around it.)
        let hop = Hop(to: parsed, transfer, authentication: nil)
        info.started = now()
        self.abort = abort
        defer { self.abort = nil }
        let connection: Connection
        do { connection = try makeConnection(to: parsed, transfer, hop, deadline: deadline, handler: &record, info: &info) } catch {
            // (Which may look like time that's over.)
            if abort?.isAborted ?? false { throw .cancelled }
            throw WebTransportFailure(error)
        }
        guard let state = connection.http3 else { throw .cut }
        // (Whoever calls ends it, once the session is open.)
        guard abort?.begin(connection) ?? true else { throw .cancelled }
        do throws(SocketFailure) {
            try state.waitForSettings(until: deadline.earlier(Self.setupDeadline(.limit(transfer.connection.connectTimeout, from: now()))))
        } catch {
            connection.socketKeeper = nil
            throw WebTransportFailure(error)
        }
        let transport = WebTransportTransport(takesDatagrams: state.session.quic.maximumDatagramPayload != nil, hasReliableReset: state.session.quic.supportsReliableReset)
        guard let stream = state.session.quic.openStream() else { throw .cut }
        let authority = Self.authority(of: parsed), target = Self.target(of: parsed)
        guard let target else { throw .transfer(.rejectedURL()) }
        do throws(WebTransportOpenError) {
            let session = try WebTransportSession(opening: HTTP3StreamID(stream.rawValue), on: &state.connection, transport: transport, authority: authority.span.bytes,
                                                  path: target.span.bytes, fields: options.fields, options: options.session)
            return WebTransportOpened(connection: connection, state: state, session: session, datagramSendBuffer: options.datagramSendBuffer)
        } catch { throw .unavailable(error) }
    }
}
