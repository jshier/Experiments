import JavaScriptEventLoop
import JavaScriptKit

/// A failed `fetch`: the promise rejected (network error, invalid URL, CORS), or a body couldn't be read.
public struct FetchError: Error, CustomStringConvertible {
    /// The JavaScript error's description, as `String(error)` gives it.
    public let description: String

    init(_ exception: JSException) {
        description = exception.thrownValue.description
    }

    init(_ description: String) {
        self.description = description
    }
}

/// A response from `fetch`, wrapping the JavaScript `Response`.
///
/// The body can be read once, by `text()`.
public struct Response {
    let object: JSObject

    /// The HTTP status code.
    public var status: Int { Int(object.status.number ?? 0) }

    /// The HTTP status message (empty over HTTP/2 and HTTP/3).
    public var statusText: String { object.statusText.string ?? "" }

    /// Whether `status` is in 200...299.
    public var ok: Bool { object.ok.boolean ?? false }

    /// The final URL, after redirects.
    public var url: String { object.url.string ?? "" }

    /// The value of the header named `name` (case-insensitive), with repeated headers joined by `, `.
    public func header(_ name: String) -> String? {
        object.headers.object?.get?(name).string
    }

    /// The body decoded as UTF-8.
    public func text() async throws(FetchError) -> String {
        let value = try await Self.await(object.text!())
        guard let text = value.string else { throw FetchError("text() resolved to \(value)") }
        return text
    }

    static func await(_ promise: JSValue) async throws(FetchError) -> JSValue {
        guard let object = promise.object, let promise = JSPromise(object) else {
            throw FetchError("expected a Promise, got \(promise)")
        }
        do throws(JSException) {
            return try await promise.value
        } catch {
            throw FetchError(error)
        }
    }
}

/// Fetches `url` with a GET request through the JavaScript environment's global `fetch`.
///
/// Resolves when the response's headers arrive; read the body with `Response.text()`.
/// HTTP error statuses aren't errors: check `Response.ok`.
public func fetch(_ url: String) async throws(FetchError) -> Response {
    guard let fetch = JSObject.global.fetch.function else {
        throw FetchError("this JavaScript environment has no global fetch")
    }
    let value = try await Response.await(fetch(url))
    guard let object = value.object else { throw FetchError("fetch resolved to \(value)") }
    return Response(object: object)
}
