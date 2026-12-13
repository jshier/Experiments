public extension RAR4Decoder {
    /// The PPMd model a RAR 2.9 file's packed data starts by asking for, read without decoding: what a caller budgets
    /// before it decodes (a model takes up to 256 MiB beside the window).
    ///
    /// A file's first block starts at bit 0 of its packed data (after decryption). As the decoder reads it
    /// (`startPPMdBlock`): the first byte's top bit marks a PPMd block, its `0x20` bit a new model (then its low five
    /// bits are the order, and the next byte is `MaxMB`: the model is `MaxMB + 1` MiB). Only a stream's first file has
    /// to start one; a solid file after it continues the stream's model, and a later block may reset it to another
    /// size (the budget is the first block's).
    ///
    /// - Parameter bytes: The file's first packed bytes (at least two), decrypted.
    /// - Returns: The model's size in bytes, or `nil` when the data doesn't start a PPMd model (an LZ block, a PPMd
    ///   block continuing a model, order 1, or fewer than two bytes). For unpack version 29 (and 36–40) only.
    @inlinable
    static func ppmdMemory(firstPackedBytes bytes: RawSpan) -> Int? {
        guard bytes.byteCount >= 2 else { return nil }
        let flags = bytes.load(fromByteOffset: 0, as: UInt8.self)
        guard flags & 0x80 != 0, flags & 0x20 != 0 else { return nil }
        // unrar's `DecodeInit`: order 1 stops the model instead.
        guard flags & 0x1F != 0 else { return nil }
        return (Int(bytes.load(fromByteOffset: 1, as: UInt8.self)) + 1) << 20
    }
}
