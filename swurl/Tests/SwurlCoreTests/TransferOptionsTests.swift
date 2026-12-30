import SwurlCore
import Testing

struct TransferOptionsTests {
    /// What an app has ready made; what could do harm isn't among it.
    @Test(arguments: [false, true]) func api(http3: Bool) {
        let options = TransferOptions.api(http3: http3)
        #expect(options.tls.offersHTTP2 && options.tls.verifies && options.request.acceptsCompression && !options.wantsHeadText)
        #expect(options.http3 == (http3 ? .preferred : .never))
        #expect(options.connection.connectTimeout == .seconds(10) && options.connection.transferTimeout == nil)
        #expect(options.pacing.minimumRate == 1 && options.pacing.slowSeconds == 60 && options.pacing.maximumDownloadRate == 0 && options.pacing.maximumUploadRate == 0)
        #expect(!options.sendsEarlyData && !options.redirects.follows)
    }
}
