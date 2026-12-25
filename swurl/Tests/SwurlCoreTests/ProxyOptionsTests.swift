import Bytes
import BytesCrypto
import HTTPBytes
import SwurlCore
import Testing

@Suite struct ProxyOptionsTests {
    /// A proxy's options live as long as its client's: the password in its URL isn't in them, but in the credentials that clear themselves.
    @Test func urlKeepsNoPassword() throws {
        let text = Array("http://user:pass%77ord@127.0.0.1:3128".utf8)
        let url = try HTTPURL(parsing: text.span.bytes)
        let credentials = try #require(Credentials(in: url))
        #expect(credentials.user == Array("user".utf8) && credentials.password == SecretBytes(copying: Array("password".utf8).span.bytes))
        let proxy = ProxyOptions(url: url, credentials: credentials)
        #expect(!String(decoding: [UInt8](copying: proxy.url.bytes), as: UTF8.self).contains("ord"))
        #expect(try proxy.url == HTTPURL(parsing: Array("http://127.0.0.1:3128".utf8).span.bytes))
    }
}
