import Bytes
import BytesJSON
import BytesTestSupport
import SwerfCore
import Testing

/// The parameters a client sends, and a server believes no more of than it must.
struct TestSettingsTests {
    private static func failure(_ message: JSONValue, hasFile: Bool = false) -> TestFailure? {
        do throws(TestFailure) {
            _ = try TestSettings(message: message, hasFile: hasFile)
            return nil
        } catch { return error }
    }

    private static func parameters(_ name: String, _ value: JSONValue, isDatagrams: Bool = false) -> JSONValue {
        var object = TestSettings().message.object!
        if isDatagrams {
            object["tcp"] = nil
            object["udp"] = true
            object["len"] = 1460
        }
        object[name] = value
        return .object(object)
    }

    @Test func `the least there is`() throws {
        let settings = try TestSettings(message: ["tcp": true])
        #expect(settings == TestSettings())
        #expect(settings.blockByteCount == 128 << 10 && settings.duration == 10 && settings.streamCount == 1)
        #expect(Self.failure([:]) == nil)
        #expect(Self.failure(["udp": true, "len": 0])?.code == .datagramSize)
        for message in [[], "x", 5, true, .null] as [JSONValue] { #expect(Self.failure(message)?.code == .receivingParameters) }
    }

    /// Every setting on its own, and all together at random: what a server reads is what the client meant.
    @Test func `there and back`() throws {
        var random = SplitMix64(seed: 1)
        for index in 0..<200 {
            var settings = TestSettings()
            func some(_ range: ClosedRange<Int>) -> Int { Bool.random(using: &random) ? Int.random(in: range, using: &random) : 0 }
            settings.isDatagrams = index % 2 == 1
            settings.omission = some(0...600)
            settings.duration = some(0...86400)
            settings.byteCount = some(0...(1 << 50))
            settings.blockCount = some(0...(1 << 40))
            settings.segmentByteCount = some(0...32767)
            settings.hasNoDelay = Bool.random(using: &random)
            settings.streamCount = Int.random(in: 1...128, using: &random)
            settings.direction = [.forward, .reverse, .bidirectional].randomElement(using: &random)!
            settings.windowByteCount = some(0...(512 << 20))
            settings.blockByteCount = settings.isDatagrams ? Int.random(in: 16...65507, using: &random) : Int.random(in: 1...(1 << 20), using: &random)
            settings.rate = UInt64(some(0...(1 << 60)))
            settings.pacingRate = UInt64(some(0...(1 << 60)))
            settings.pacingTimer = Int.random(in: 1...10000, using: &random)
            settings.burst = some(1...1000)
            settings.usesSegmentationOffload = settings.isDatagrams && Bool.random(using: &random)
            settings.trafficClass = some(0...255)
            settings.title = Bool.random(using: &random) ? "a \"title\"\n\u{1F600}" : nil
            settings.extraData = Bool.random(using: &random) ? "" : nil
            settings.getsServerOutput = Bool.random(using: &random)
            settings.uses64BitCounters = Bool.random(using: &random)
            settings.repeatsPayload = Bool.random(using: &random)
            settings.isZeroCopy = Bool.random(using: &random)
            settings.doesNotFragment = Bool.random(using: &random)
            settings.skipsReceiveCopy = settings.direction == .forward && Bool.random(using: &random)
            settings.authorizationToken = Bool.random(using: &random) ? "abc=" : nil
            let text = settings.message.text(.compact)
            #expect(try TestSettings(message: JSONValue(parsing: text.span.bytes)) == settings)
        }
    }

    private static let limits: [(name: String, isDatagrams: Bool, accepted: [Int64], refused: [Int64], TestFailure.Code)] = [
        ("omit", false, [0, 600], [-1, 601, .max, .min], .omission),
        ("time", false, [0, 86400], [-1, 86401, .max], .duration),
        ("num", false, [0, .max], [-1, .min], .receivingParameters),
        ("blockcount", false, [0, .max], [-1], .receivingParameters),
        ("MSS", false, [0, 32767], [-1, 32768], .segmentSize),
        ("parallel", false, [1, 128], [-1, 0, 129, .max], .streamCount),
        ("window", false, [0, 512 << 20], [-1, 512 << 20 + 1], .bufferSize),
        ("len", false, [1, 1 << 20], [-1, 1 << 20 + 1], .blockSize),
        ("len", false, [], [0], .blockSize),
        ("len", true, [16, 65507], [0, 15, 65508, 1 << 20 + 1, -1], .datagramSize),
        ("gso_bf_size", true, [0, 65507], [-1, 65508], .receivingParameters),
        ("gro", true, [0, 1], [-1, 2], .receivingParameters),
        ("gro_bf_size", true, [65507], [65508], .receivingParameters),
        ("bandwidth", false, [0, .max], [-1], .receivingParameters),
        ("fqrate", false, [0, .max], [-1], .receivingParameters),
        ("pacing_timer", false, [0, 1 << 31 - 1], [-1, 1 << 31], .receivingParameters),
        ("burst", false, [1, 1000], [-1, 0, 1001], .burst),
        ("TOS", false, [0, 255], [-1, 256], .trafficClass),
        ("server_affinity", false, [], [0, 1], .affinity),
    ]

    @Test(arguments: limits.indices) func `each limit`(index: Int) {
        let (name, isDatagrams, accepted, refused, code) = Self.limits[index]
        for value in accepted { #expect(Self.failure(Self.parameters(name, .integer(value), isDatagrams: isDatagrams)) == nil, "\(name) \(value)") }
        for value in refused {
            let failure = Self.failure(Self.parameters(name, .integer(value), isDatagrams: isDatagrams))
            // (A length that's none of a datagram's is said in datagrams' words, whatever else is wrong with it.)
            #expect(failure?.code == code, "\(name) \(value)")
        }
    }

    /// What isn't the type it should be is as if it weren't there; numbers that no integer holds are the nearest one.
    @Test func `wrong types, and numbers past any`() throws {
        for name in ["omit", "time", "num", "blockcount", "MSS", "parallel", "window", "len", "bandwidth", "burst", "TOS", "title", "nodelay", "reverse", "authtoken"] {
            for value in ["7", [1], ["a": 1], .null] as [JSONValue] where !(["title", "authtoken"].contains(name) && value.string != nil) {
                let settings = try? TestSettings(message: Self.parameters(name, value))
                #expect(settings == TestSettings(), "\(name)")
            }
        }
        #expect(Self.failure(Self.parameters("time", 1e300))?.code == .duration)
        #expect(Self.failure(Self.parameters("num", -1e300))?.code == .receivingParameters)
        #expect(try TestSettings(message: Self.parameters("num", 1e300)).byteCount == .max)
        #expect(try TestSettings(message: Self.parameters("time", 5.9)).duration == 5)
        #expect(try TestSettings(message: Self.parameters("time", .double(.nan))).duration == 0)
    }

    @Test func `what doesn't go together`() {
        #expect(Self.failure(Self.parameters("omit", 0, isDatagrams: true), hasFile: true)?.code == .datagramsAndFile)
        #expect(Self.failure(Self.parameters("sctp", true))?.code == .noSCTP)
        #expect(Self.failure(["tcp": true, "skip_rx_copy": 1]) == nil)
        // (macOS has `MSG_TRUNC`, so iperf3 takes it in every direction here.)
        for direction in ["reverse", "bidirectional"] { #expect(Self.failure(.object(["tcp": true, "skip_rx_copy": 1, direction: true])) == nil) }
        // The last of several.
        #expect(Self.failure(["tcp": true, "omit": 9999, "TOS": 999])?.code == .trafficClass)
    }

    @Test func `a server's own limits`() {
        func check(_ change: (inout TestSettings) -> Void, duration: Int = 0, rate: UInt64 = 0) -> TestFailure.Code? {
            var settings = TestSettings()
            change(&settings)
            do throws(TestFailure) {
                try settings.check(maximumDuration: duration, maximumRate: rate)
                return nil
            } catch { return error.code }
        }
        #expect(check { $0.duration = 86400 } == nil)
        #expect(check({ $0.duration = 5 }, duration: 5) == nil)
        #expect(check({ $0.duration = 5; $0.omission = 1 }, duration: 5) == .durationExceedsServers)
        // One without an end by time could go on for as long as it likes.
        #expect(check({ $0.duration = 0; $0.byteCount = 1 }, duration: 5) == .durationExceedsServers)
        #expect(check({ $0.rate = 500; $0.streamCount = 2 }, rate: 1000) == nil)
        #expect(check({ $0.rate = 501; $0.streamCount = 2 }, rate: 1000) == .totalRate)
        #expect(check({ $0.rate = 500; $0.streamCount = 2; $0.direction = .bidirectional }, rate: 1000) == .totalRate)
        #expect(check({ $0.pacingRate = 1001 }, rate: 1000) == .totalRate)
        #expect(check({ $0.rate = .max / 2; $0.streamCount = 128 }, rate: 1000) == .totalRate)
    }
}
