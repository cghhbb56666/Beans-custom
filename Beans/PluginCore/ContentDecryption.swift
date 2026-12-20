import Foundation

/// 插件宿主的歌词解密入口（源自 Coda ContentDecryption 的歌词部分）；
/// 音频解密走 Beans 原生取流，不在此重复。
enum ContentDecryption {
    enum LyricScheme: String, CaseIterable, Sendable {
        case qrc
        case krc
    }

    enum Failure: LocalizedError, Equatable {
        case unsupportedScheme(String)
        case invalidPayload(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedScheme(let scheme): return String(localized: "不支持的解密方案：\(scheme)")
            case .invalidPayload(let scheme): return String(localized: "无法解密的内容（\(scheme)）")
            }
        }
    }

    static func lyrics(_ scheme: LyricScheme, _ payload: String) throws -> String {
        let text: String?
        switch scheme {
        case .qrc: text = QQMusicLyricDecoder.decode(payload)
        case .krc: text = KRCDecryptor.decrypt(payload)
        }
        guard let text else { throw Failure.invalidPayload(scheme.rawValue) }
        return text
    }

    static func lyrics(scheme name: String, _ payload: String) throws -> String {
        guard let scheme = LyricScheme(rawValue: name) else { throw Failure.unsupportedScheme(name) }
        return try lyrics(scheme, payload)
    }

    static func lrcxFactors(in content: String) -> Int { LRCXTiming.factors(in: content) }

    static func lrcxWordTiming(_ a: Int, _ b: Int, factors: Int) -> (start: Int, duration: Int)? {
        LRCXTiming.decode(a, b, factors: factors)
    }

    static var schemes: [String: [String]] {
        ["audio": [], "lyrics": LyricScheme.allCases.map(\.rawValue) + ["lrcx"]]
    }
}
