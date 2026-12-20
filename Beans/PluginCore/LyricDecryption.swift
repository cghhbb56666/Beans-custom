import Foundation
import zlib

/// KuGou's KRC lyric container: base64 → `krc1` magic → fixed-key XOR → zlib.
enum KRCDecryptor {
    private static let magic: [UInt8] = [0x6b, 0x72, 0x63, 0x31]
    private static let key: [UInt8] = [0x40, 0x47, 0x61, 0x77, 0x5e, 0x32, 0x74, 0x47, 0x51, 0x36, 0x31, 0x2d, 0xce, 0xd2, 0x6e, 0x69]

    /// The KRC text, or nil when `base64` is not a KRC container.
    static func decrypt(_ base64: String) -> String? {
        guard let data = Data(base64Encoded: base64), data.starts(with: magic) else { return nil }
        let compressed = data.dropFirst(4).enumerated().map { $0.element ^ key[$0.offset % key.count] }
        var output = [UInt8](repeating: 0, count: 4 * 1024 * 1024)
        var size = uLongf(output.count)
        let status = compressed.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { out in
                uncompress(out.baseAddress!, &size, input.baseAddress!, uLong(compressed.count))
            }
        }
        guard status == Z_OK else { return nil }
        return String(bytes: output.prefix(Int(size)), encoding: .utf8)
    }
}

/// Kuwo / Bodian `lrcx` word timing: each word's `<a,b>` pair is obfuscated
/// with factors stored as an octal `[kuwo:NN]` tag:
/// start = |a+b|/(2·s), duration = |a−b|/(2·d).
enum LRCXTiming {
    /// The factors of a lyric, from its `[kuwo:NN]` tag (11 when absent).
    static func factors(in content: String) -> Int {
        content.firstMatch(of: #/\[kuwo:([0-7]+)\]/#).flatMap { Int($0.output.1, radix: 8) } ?? 11
    }

    static func decode(_ a: Int, _ b: Int, factors: Int) -> (start: Int, duration: Int)? {
        let startFactor = factors / 10, durationFactor = factors % 10
        guard startFactor != 0, durationFactor != 0 else { return nil }
        return (abs((a + b) / (2 * startFactor)), abs((a - b) / (2 * durationFactor)))
    }

}
