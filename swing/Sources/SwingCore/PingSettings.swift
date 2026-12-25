/// What a run sends, and how it goes on: ping's options, checked.
public struct PingSettings: Sendable {
    package enum Request: UInt8, Sendable {
        case echo = 8, timestamp = 13, mask = 17

        /// The answer's type.
        var reply: UInt8 {
            switch self {
            case .echo: 0
            case .timestamp: 14
            case .mask: 18
            }
        }

        /// What's between the ICMP header and the data: three times, or a mask.
        package var fieldByteCount: Int {
            switch self {
            case .echo: 0
            case .timestamp: 12
            case .mask: 4
            }
        }
    }

    /// `-g`, `-G`, `-h`: a size more after each so many packets.
    package struct Sweep: Sendable {
        package var smallest: Int, largest: Int, step: Int

        package init(smallest: Int, largest: Int, step: Int) {
            self.smallest = smallest
            self.largest = largest
            self.step = step
        }
    }

    package var request = Request.echo
    /// The data's bytes. It can be negative, as ping takes it: the system refuses that.
    public var byteCount = 56
    package var sweep: Sweep?
    /// `-p`: up to 16 bytes, again and again from the data's ninth byte on.
    package var pattern: [UInt8]?
    /// `-c`: packets in all, or of each size of a sweep; 0 for no end.
    package var count = 0
    package var intervalMilliseconds: Int32 = 1000
    /// `-W`: how long to wait for an answer when there never was one, and after which one isn't shown.
    package var waitMilliseconds: Int32 = 10000
    package var hidesLate = false
    public var isFlood = false
    package var endsWithReply = false
    package var isQuiet = false
    /// `-Q`: nothing about errors that others report.
    package var hidesErrors = false
    /// `-v`, for root: all that comes, whomever it's for.
    package var showsEverything = false
    package var ringsForReplies = false
    package var ringsForLosses = false
    package var showsTime = false
    package var showsIdentifier = false
    package var showsRequests = false

    public init() {}
}
