// RAR 2.0's audio blocks: each channel's byte predicted from its last bytes and deltas and the previous channel's
// delta, with weights that adapt every 32 bytes toward the smallest error (unrar's `DecodeAudio`).
//
// Scalar (`Tools/loops`): each byte's prediction needs the previous one's output, and the eleven error sums aren't
// vectorized as the 2.9 audio filter's are, since no corpus here runs 2.0 audio blocks (the zenodo-rar20 archives'
// profiles show none) to measure a change by.
//
// Derived from unrar's `unpack20.cpp`. The unRAR licence: "UnRAR source code may be used in any software to handle RAR
// archives without limitations free of charge, but cannot be used to develop RAR (WinRAR) compatible archiver and to
// re-create RAR compression algorithm, which is proprietary. Distribution of modified UnRAR source code in separate
// form or as a part of other software is permitted, provided that full text of this paragraph, starting from "UnRAR
// source code" words, is included in license, or in documentation if license is not available, and in source code
// comments of resulting package."

extension RAR4Decoder {
    /// The predictor's fields in `RAR4LegacyState.audio`, per channel (C `int`s; the values stay far from overflow).
    private enum Audio {
        static let k = 0, d = 5, lastDelta = 9, dif = 10, byteCount = 21, lastChar = 22, stride = 24
    }

    /// unrar's `DecodeAudio`: the byte for `delta` on the current channel.
    mutating func decodeAudio20(_ delta: Int) -> UInt8 {
        let v = legacy.channel &* Audio.stride
        legacy.audio[v &+ Audio.byteCount] = Int(UInt32(truncatingIfNeeded: legacy.audio[v &+ Audio.byteCount] &+ 1))
        // D4 = D3, D3 = D2, D2 = LastDelta - D1, D1 = LastDelta.
        let lastDelta = legacy.audio[v &+ Audio.lastDelta]
        legacy.audio[v &+ Audio.d &+ 3] = legacy.audio[v &+ Audio.d &+ 2]
        legacy.audio[v &+ Audio.d &+ 2] = legacy.audio[v &+ Audio.d &+ 1]
        legacy.audio[v &+ Audio.d &+ 1] = lastDelta &- legacy.audio[v &+ Audio.d]
        legacy.audio[v &+ Audio.d] = lastDelta
        let d1 = legacy.audio[v &+ Audio.d], d2 = legacy.audio[v &+ Audio.d &+ 1]
        let d3 = legacy.audio[v &+ Audio.d &+ 2], d4 = legacy.audio[v &+ Audio.d &+ 3]
        let k1 = legacy.audio[v &+ Audio.k], k2 = legacy.audio[v &+ Audio.k &+ 1], k3 = legacy.audio[v &+ Audio.k &+ 2]
        let k4 = legacy.audio[v &+ Audio.k &+ 3], k5 = legacy.audio[v &+ Audio.k &+ 4]
        let channelDelta = legacy.channelDelta
        let lastChar = legacy.audio[v &+ Audio.lastChar]
        var predicted = 8 &* lastChar &+ k1 &* d1 &+ k2 &* d2 &+ k3 &* d3 &+ k4 &* d4 &+ k5 &* channelDelta
        predicted = (predicted >> 3) & 0xFF
        // unrar's `uint Ch = PCh - Delta`, kept whole (as `LastChar`, an `int`).
        let character = Int(Int32(truncatingIfNeeded: predicted &- delta))
        let scaled = Int(Int8(truncatingIfNeeded: delta)) &* 8
        // unrar's `Dif`, the errors of eleven predictors (`unsigned int`s).
        let errors: InlineArray<11, Int> = [
            abs(scaled), abs(scaled &- d1), abs(scaled &+ d1), abs(scaled &- d2), abs(scaled &+ d2), abs(scaled &- d3),
            abs(scaled &+ d3), abs(scaled &- d4), abs(scaled &+ d4), abs(scaled &- channelDelta), abs(scaled &+ channelDelta),
        ]
        for index in 0..<11 {
            let dif = v &+ Audio.dif &+ index
            legacy.audio[dif] = Int(UInt32(truncatingIfNeeded: legacy.audio[dif] &+ errors[index]))
        }
        let newDelta = Int(Int8(truncatingIfNeeded: character &- lastChar))
        legacy.audio[v &+ Audio.lastDelta] = newDelta
        legacy.channelDelta = newDelta
        legacy.audio[v &+ Audio.lastChar] = character
        if legacy.audio[v &+ Audio.byteCount] & 0x1F == 0 {
            var minimum = legacy.audio[v &+ Audio.dif], which = 0
            legacy.audio[v &+ Audio.dif] = 0
            for index in 1..<11 {
                if legacy.audio[v &+ Audio.dif &+ index] < minimum {
                    minimum = legacy.audio[v &+ Audio.dif &+ index]
                    which = index
                }
                legacy.audio[v &+ Audio.dif &+ index] = 0
            }
            if which > 0 {
                // Odd: the weight down (to -17 at least), even: up (to 16 at most).
                let weight = v &+ Audio.k &+ (which &- 1) / 2
                if which & 1 == 1 {
                    if legacy.audio[weight] >= -16 { legacy.audio[weight] &-= 1 }
                } else if legacy.audio[weight] < 16 {
                    legacy.audio[weight] &+= 1
                }
            }
        }
        return UInt8(truncatingIfNeeded: character)
    }
}
