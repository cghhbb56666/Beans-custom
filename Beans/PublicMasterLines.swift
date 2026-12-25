import Foundation

/// 公开母带线（build34，参考 Soda line-config v8）：
/// - QQ：api.vkeys.cn 公开接口 quality=14（RS01 母带档），无登录也能拿，
///   与官方登录态 vkey 并行探测，官方 RS01 优先、公开线兜底母带。
/// - 网易云：haitangw 解析线 level=jymaster，双 host 并行，
///   校验 quality 含「母带」且码率达标才认，防试听片段冒充。
/// 只取母带档，拿不到就返回 nil 交回原链路，绝不降音质凑数。
/// 2026-12-20 用户要求 Soda 其余线都搬：酷狗/酷我解析线（封顶无损）、
/// 咪咕官方 listen-url（SQ 封顶）、汽水 seo_track（high 封顶）只作
/// 官方与第三方音源都拿不到时的最后兜底，绝不顶掉更高档。
/// 网易 gdstudio 320 镜像线不搬（真降音质）。
enum PublicMasterLines {

    // MARK: - QQ 公开线

    static func qqMasterURL(songmid: String, numericID: Int) async -> String? {
        // vkeys 的 id 接受 songmid，也接受数字 id。build68：两个 id
        // 并行试、先到先得（此前串行，每个超时 9 秒，切歌能等
        // 十几秒）；单请求超时降到 5 秒。
        var ids = [songmid]
        if numericID > 0 { ids.append(String(numericID)) }
        return await withTaskGroup(of: String?.self) { group in
            for id in ids {
                group.addTask {
                    guard let url = await qqPublicLink(id: id, quality: 14) else { return nil }
                    BeansLogger.shared.log("QQ 公开线命中母带档(14)：id=\(id)", level: .info)
                    return url
                }
            }
            var found: String?
            for await value in group {
                if let value { found = value; group.cancelAll(); break }
            }
            return found
        }
    }

    private static func qqPublicLink(id: String, quality: Int) async -> String? {
        var components = URLComponents(string: "https://api.vkeys.cn/music/tencent/song/link")
        components?.queryItems = [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "quality", value: String(quality)),
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 5)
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
        var request = URLRequest(url: url, timeoutInterval: 4)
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

    // MARK: - 酷狗 / 酷我解析线（封顶无损，最后兜底）

    /// 酷狗：haitangw kg_song_kw 按 hash 取无损；只认标明无损/FLAC 的结果。
    static func kugouLosslessURL(hash: String) async -> String? {
        let result = await parserRace(path: "/music/kg_song_kw.php", id: hash, level: "lossless") { payload, address in
            let quality = payload["quality"] as? String ?? ""
            return quality.contains("无损") || quality.uppercased().contains("FLAC")
                || address.lowercased().contains(".flac")
        }
        if result != nil {
            BeansLogger.shared.log("酷狗解析线兜底无损：hash=\(hash)", level: .info)
        }
        return result
    }

    /// 酷我：haitangw kw.php 按 rid 取 lossless 档（实测可能回 aac，
    /// 故只在别无选择时兜底，不与更高档竞争）。
    static func kuwoLosslessURL(id: Int) async -> String? {
        let result = await parserRace(path: "/music/kw.php", id: String(id), level: "lossless") { _, _ in true }
        if result != nil {
            BeansLogger.shared.log("酷我解析线兜底：id=\(id)", level: .info)
        }
        return result
    }

    private static func parserRace(
        path: String,
        id: String,
        level: String,
        accept: @escaping ([String: Any], String) -> Bool
    ) async -> String? {
        let hosts = ["music.haitangw.cc", "musicapi.haitangw.net"]
        return await withTaskGroup(of: String?.self) { group in
            for host in hosts {
                group.addTask {
                    var components = URLComponents(string: "https://\(host)\(path)")
                    components?.queryItems = [
                        URLQueryItem(name: "type", value: "json"),
                        URLQueryItem(name: "id", value: id),
                        URLQueryItem(name: "level", value: level),
                    ]
                    guard let url = components?.url else { return nil }
                    var request = URLRequest(url: url, timeoutInterval: 4)
                    request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
                    guard let (data, _) = try? await URLSession.shared.data(for: request),
                          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          (json["code"] as? Int) == 200,
                          let payload = json["data"] as? [String: Any],
                          let address = payload["url"] as? String,
                          address.hasPrefix("http"),
                          accept(payload, address) else {
                        return nil
                    }
                    return address
                }
            }
            var found: String?
            for await value in group {
                if let value { found = value; group.cancelAll(); break }
            }
            return found
        }
    }

    // MARK: - 咪咕官方线（SQ 封顶，最后兜底）

    static func miguURL(copyrightID: String, contentID: String?) async -> String? {
        // Soda 档位阶梯：SQ:E -> HQ:2 -> PQ:2，高档拒绝才降。
        for (toneFlag, resourceType) in [("SQ", "E"), ("HQ", "2"), ("PQ", "2")] {
            var components = URLComponents(
                string: "https://app.c.nf.migu.cn/MIGUM2.0/v2.0/content/listen-url")
            var items = [
                URLQueryItem(name: "copyrightId", value: copyrightID),
                URLQueryItem(name: "resourceType", value: resourceType),
                URLQueryItem(name: "netType", value: "01"),
                URLQueryItem(name: "toneFlag", value: toneFlag),
            ]
            if let contentID, !contentID.isEmpty {
                items.append(URLQueryItem(name: "contentId", value: contentID))
            }
            components?.queryItems = items
            guard let url = components?.url else { continue }
            var request = URLRequest(url: url, timeoutInterval: 3)
            request.setValue("https://music.migu.cn/", forHTTPHeaderField: "Referer")
            request.setValue("0146921", forHTTPHeaderField: "channel")
            request.setValue(
                "Mozilla/5.0 (iPhone; CPU iPhone OS 9_1 like Mac OS X) AppleWebKit/601.1.46",
                forHTTPHeaderField: "User-Agent")
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let payload = json["data"] as? [String: Any],
                  let address = (payload["url"] as? String)
                      ?? (payload["playUrl"] as? String)
                      ?? (payload["listenUrl"] as? String)
                      ?? (json["url"] as? String),
                  address.hasPrefix("http") else {
                continue
            }
            BeansLogger.shared.log("咪咕官方线兜底 \(toneFlag)：copyrightId=\(copyrightID)", level: .info)
            return address
        }
        return nil
    }

    // MARK: - 汽水 seo 线（high 封顶，最后兜底）

    /// 匿名 seo_track 只认完整时长（试听片段拒绝），取最高码率 https 地址。
    static func qishuiSeoURL(trackID: String) async -> String? {
        var components = URLComponents(string: "https://beta-luna.douyin.com/luna/h5/seo_track")
        components?.queryItems = [
            URLQueryItem(name: "track_id", value: trackID),
            URLQueryItem(name: "device_platform", value: "web"),
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 4)
        request.setValue(
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let seo = json["seo_track"] as? [String: Any] ?? [:]
        let track = seo["track"] as? [String: Any] ?? [:]
        let fullMS = (track["duration"] as? NSNumber)?.doubleValue ?? 0
        let range = track["playable_range"] as? [String: Any] ?? [:]
        let playableMS = (range["duration"] as? NSNumber)?.doubleValue ?? 0
        let rangeStart = (range["start"] as? NSNumber)?.doubleValue ?? -1
        guard fullMS > 0, rangeStart == 0,
              playableMS == 0 || playableMS >= fullMS - 1000 else {
            return nil
        }
        var model: Any? = track["video_model"] ?? (json["track_player"] as? [String: Any])?["video_model"]
        for _ in 0..<3 {
            guard let text = model as? String,
                  let modelData = text.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: modelData) else { break }
            model = parsed
        }
        let list = (model as? [String: Any])?["video_list"] as? [[String: Any]] ?? []
        let sorted = list.sorted { lhs, rhs in
            let left = ((lhs["video_meta"] as? [String: Any])?["bitrate"] as? NSNumber)?.doubleValue ?? 0
            let right = ((rhs["video_meta"] as? [String: Any])?["bitrate"] as? NSNumber)?.doubleValue ?? 0
            return left > right
        }
        for entry in sorted {
            if let address = (entry["main_url"] as? String) ?? (entry["backup_url"] as? String),
               address.hasPrefix("https://") {
                BeansLogger.shared.log("汽水 seo 线兜底：track=\(trackID)", level: .info)
                return address
            }
        }
        return nil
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
