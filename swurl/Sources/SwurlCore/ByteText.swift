extension [UInt8] {
    /// Letters and digits, each as likely, from the system's generator.
    mutating func append(randomLettersAndDigits count: Int) {
        for _ in 0..<count {
            let number = UInt8.random(in: 0..<62)
            append(number < 26 ? UInt8(ascii: "A") &+ number : number < 52 ? UInt8(ascii: "a") &+ number &- 26 : UInt8(ascii: "0") &+ number &- 52)
        }
    }
}
