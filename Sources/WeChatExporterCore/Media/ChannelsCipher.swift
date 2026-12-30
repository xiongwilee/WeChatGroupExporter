import Foundation

/// Channels videos are ordinary MP4 files whose first 128 KB are XORed with an ISAAC-64 key stream
/// (Bob Jenkins' public domain generator) seeded with the video's own key.
public enum ChannelsCipher {
    public static let encryptedLength = 131_072

    /// Encrypts or decrypts the start of a video; both are the same operation.
    public static func apply(to head: inout Data, key: UInt64) {
        var generator = ISAAC64(seed: key)
        let count = min(head.count, encryptedLength)
        head.withUnsafeMutableBytes { bytes in
            var offset = 0
            while offset < count {
                let word = generator.next()
                for i in 0..<min(8, count - offset) { bytes[offset + i] ^= UInt8(truncatingIfNeeded: word >> UInt64(56 - 8 * i)) }
                offset += 8
            }
        }
    }
}

struct ISAAC64 {
    private var results = [UInt64](repeating: 0, count: 256)
    private var memory = [UInt64](repeating: 0, count: 256)
    private var a: UInt64 = 0, b: UInt64 = 0, c: UInt64 = 0
    private var remaining = 0

    init(seed: UInt64) {
        results[0] = seed
        var s = [UInt64](repeating: 0x9e37_79b9_7f4a_7c13, count: 8)
        for _ in 0..<4 { Self.mix(&s) }
        for source in 0..<2 {
            for i in stride(from: 0, to: 256, by: 8) {
                for j in 0..<8 { s[j] &+= source == 0 ? results[i + j] : memory[i + j] }
                Self.mix(&s)
                for j in 0..<8 { memory[i + j] = s[j] }
            }
        }
    }

    mutating func next() -> UInt64 {
        if remaining == 0 {
            refill()
            remaining = 256
        }
        remaining -= 1
        return results[remaining]
    }

    private mutating func refill() {
        c &+= 1
        b &+= c
        for i in 0..<256 {
            switch i % 4 {
            case 0: a = ~(a ^ (a << 21))
            case 1: a ^= a >> 5
            case 2: a ^= a << 12
            default: a ^= a >> 33
            }
            a &+= memory[(i + 128) % 256]
            let x = memory[i]
            let y = memory[Int((x >> 3) % 256)] &+ a &+ b
            memory[i] = y
            b = memory[Int((y >> 11) % 256)] &+ x
            results[i] = b
        }
    }

    private static func mix(_ s: inout [UInt64]) {
        s[0] &-= s[4]; s[5] ^= s[7] >> 9; s[7] &+= s[0]
        s[1] &-= s[5]; s[6] ^= s[0] << 9; s[0] &+= s[1]
        s[2] &-= s[6]; s[7] ^= s[1] >> 23; s[1] &+= s[2]
        s[3] &-= s[7]; s[0] ^= s[2] << 15; s[2] &+= s[3]
        s[4] &-= s[0]; s[1] ^= s[3] >> 14; s[3] &+= s[4]
        s[5] &-= s[1]; s[2] ^= s[4] << 20; s[4] &+= s[5]
        s[6] &-= s[2]; s[3] ^= s[5] >> 17; s[5] &+= s[6]
        s[7] &-= s[3]; s[4] ^= s[6] << 14; s[6] &+= s[7]
    }
}
