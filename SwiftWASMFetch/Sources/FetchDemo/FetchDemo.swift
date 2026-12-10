import JavaScriptEventLoop
import JavaScriptKit
import SwiftWASMFetch

/// Installs `globalThis.swiftFetch(url)`, which fetches `url` from Swift and resolves to
/// `{ status, ok, contentType, body }`; `run.mjs` drives it against the local Firewalk server.
@main
struct FetchDemo {
    static func main() {
        JavaScriptEventLoop.installGlobalExecutor()

        let swiftFetch = JSClosure.async { (arguments: sending [JSValue]) async throws(JSException) -> JSValue in
            guard let url = arguments.first?.string else {
                throw JSException(message: "swiftFetch(url): url must be a string")
            }
            do throws(FetchError) {
                let response = try await fetch(url)
                let body = try await response.text()
                let result = JSObject()
                result.status = .number(Double(response.status))
                result.ok = .boolean(response.ok)
                result.contentType = response.header("Content-Type").map(JSValue.string) ?? .null
                result.body = .string(body)
                return result.jsValue
            } catch {
                throw JSException(message: "fetch failed: \(error)")
            }
        }
        JSObject.global.swiftFetch = swiftFetch.jsValue
    }
}
