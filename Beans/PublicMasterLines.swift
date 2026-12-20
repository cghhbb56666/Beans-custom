import Foundation

/// 公开母带线（build34，参考 Soda line-config v8）：
/// - QQ：api.vkeys.cn 公开接口 quality=14（RS01 母带档），无登录也能拿，
///   与官方登录态 vkey 并行探测，官方 RS01 优先、公开线兜底母带。
/// - 网易云：haitangw 解析线 level=jymaster，双 host 并行，
///   校验 quality 含「母带」且码率达标才认，防试听片段冒充。
/// 只取母带档，拿不到就返回 nil 交回原链路，绝不降音质凑数。
enum PublicMasterLines {

    // MARK: - QQ 公开线

    static func qqMasterURL(songmid: String, numericID: Int) async -> String? {
        // vkeys 的 id 接受 songmid，也接受数字 id；两个都试，mid 优先。
        var ids = [songmid]
        if numericID > 0 { ids.append(String(numericID)) }
        for id in ids {
            if let url = await qqPublicLink(id: id, quality: 14) {
                BeansLogger.shared.log("QQ 公开线命中母带档(14)：id=\(id)", level: .info)
                return url
            }
        }
        return nil
    }

    private static func qqPublicLink(id: String, quality: Int) async -> String? {
        var components = URLComponents(string: "https://api.vkeys.cn/music/tencent/song/link")
        components?.queryItems = [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "quality", value: String(quality)),
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 9)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["code"] as? Int) == 0,
              let payload = json["data"] as? [String: Any],
              let address = payload["url"] as? String,
              address.hasPrefix("http") else {
            return nil
        }
        // kbps 近乎静音的是试听桩，不认。
        if let kbps = payload["kbps"] as? String,
           let value = Int(kbps.filter(\.isNumber)), value > 0, value < 48 {
            return nil
        }
        return address
    }

    // MARK: - 网易云 jymaster 解析线

    static func neteaseMasterURL(id: Int) async -> String? {
        let hosts = ["music.haitangw.cc", "musicapi.haitangw.net"]
        let result = await withTaskGroup(of: String?.self) { group in
            for host in hosts {
                group.addTask { await parserLink(host: host, id: id) }
            }
            var found: String?
            for await value in group {
                if let value { found = value; group.cancelAll(); break }
            }
            return found
        }
        if result != nil {
            BeansLogger.shared.log("网易解析线命中 jymaster：id=\(id)", level: .info)
        }
        return result
    }

    private static func parserLink(host: String, id: Int) async -> String? {
        var components = URLComponents(string: "https://\(host)/music/wy_song_kw.php")
        components?.queryItems = [
            URLQueryItem(name: "type", value: "json"),
            URLQueryItem(name: "id", value: String(id)),
            URLQueryItem(name: "level", value: "jymaster"),
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["code"] as? Int) == 200,
              let payload = json["data"] as? [String: Any],
              let address = payload["url"] as? String,
              address.hasPrefix("http") else {
            return nil
        }
        // 只认真母带：quality 必须写明母带；有大小/时长时码率须 >=400kbps。
        let quality = payload["quality"] as? String ?? ""
        guard quality.contains("母带") else { return nil }
        if let durationMS = parseDurationMS(payload["duration"] as? String),
           let bytes = parseByteCount(payload["size"] as? String),
           durationMS > 0 {
            let bitrate = bytes * 8 / (Double(durationMS) / 1000)
            guard bitrate >= 400_000 else { return nil }
        }
        return address
    }

    private static func parseDurationMS(_ text: String?) -> Int? {
        guard let text else { return nil }
        var seconds = 0
        var found = false
        let pattern = "(\\d+)\\s*(时|分|秒)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: range) {
            guard let valueRange = Range(match.range(at: 1), in: text),
                  let unitRange = Range(match.range(at: 2), in: text),
                  let value = Int(text[valueRange]) else { continue }
            switch text[unitRange] {
            case "时": seconds += value * 3600
            case "分": seconds += value * 60
            default: seconds += value
            }
            found = true
        }
        return found && seconds > 0 ? seconds * 1000 : nil
    }

    private static func parseByteCount(_ text: String?) -> Double? {
        guard let text else { return nil }
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: " ")
        guard let first = parts.first, let value = Double(first), value > 0 else { return nil }
        let unit = parts.count > 1 ? parts[1].uppercased() : "B"
        switch unit {
        case "KB": return value * 1024
        case "MB": return value * 1024 * 1024
        case "GB": return value * 1024 * 1024 * 1024
        default: return value
        }
    }
}
