import Foundation

// build57 优化包（2026-12-22 用户确认 6 项全做）：
// 1 提速（每日磁盘缓存 + 下一首预取在 PlayerManager/DiscoverView）
// 2 播不了自动换平台（PlayerManager 并行查找）
// 3 漫游不喜欢/换一批/英文过滤（本文件 RoamingFeedback）
// 4 歌词锁屏校准（PlayerManager 用 LyricTiming 偏移）+ 音质/来源徽标（已有）
// 5 收藏跨平台统一键（本文件 SongMatchKey + FavoritesStore）+ 搜索去重（SearchView）
// 6 下载/缓存管理（本文件 BeansCacheManager，歌单批量下载已有）

/// 跨平台同一首歌的统一匹配键：歌名+歌手归一化。
/// 去掉括号后缀（Live/Remix/DJ/伴奏等版本标记保留区分度时只去空白标点），
/// 让网易云/QQ/酷狗等平台同一首歌能互相认出来。
enum SongMatchKey {
    static func make(name: String, artists: String) -> String {
        normalize(name) + "|" + normalizeArtists(artists)
    }

    static func make(for song: Song) -> String {
        make(name: song.name, artists: song.artists)
    }

    static func normalize(_ value: String) -> String {
        var result = value.folding(
            options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive],
            locale: .current)
        // 去掉常见版本括号后缀，避免「歌名 (Live)」和「歌名」认不出同一首；
        // 但保留括号外的正文，不同歌曲不会因此撞键。
        for marker in ["(live)", "（live）", "[live]", "(remix)", "（remix）",
                       "(dj版)", "（dj版）", "(伴奏)", "（伴奏）",
                       "(instrumental)", "（instrumental）"] {
            result = result.replacingOccurrences(of: marker, with: "", options: .caseInsensitive)
        }
        return result.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }

    /// 歌手归一化：拆分多歌手后排序，平台间顺序不同也能对上。
    static func normalizeArtists(_ value: String) -> String {
        let parts = value
            .components(separatedBy: CharacterSet(charactersIn: "/&、,，;；\\"))
            .map(normalize)
            .filter { !$0.isEmpty }
            .sorted()
        return parts.joined(separator: "+")
    }
}

/// 漫游反馈：不喜欢的歌少推 + 英文歌过滤开关。
enum RoamingFeedback {
    static let dislikedKey = "beans.roaming.dislikedKeys.v1"
    static let filterEnglishKey = "beans.roaming.filterEnglish"

    static var filterEnglish: Bool {
        UserDefaults.standard.bool(forKey: filterEnglishKey)
    }

    static var dislikedKeys: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: dislikedKey) ?? [])
    }

    static var dislikedCount: Int { dislikedKeys.count }

    static func markDisliked(_ song: Song) {
        var keys = dislikedKeys
        keys.insert(SongMatchKey.make(for: song))
        // 上限 2000 条，避免无限增长；超了丢最旧的（Set 无序，直接截断）。
        UserDefaults.standard.set(Array(keys.prefix(2000)), forKey: dislikedKey)
    }

    static func clearDisliked() {
        UserDefaults.standard.removeObject(forKey: dislikedKey)
    }

    /// 歌名+歌手里没有任何中日韩文字、且有英文字母，视为英文歌。
    static func isEnglishSong(_ song: Song) -> Bool {
        let text = song.name + song.artists
        var hasLatin = false
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v)      // 汉字
                || (0x3400...0x4DBF).contains(v)  // 汉字扩展
                || (0x3040...0x30FF).contains(v)  // 日文假名
                || (0xAC00...0xD7AF).contains(v) { // 韩文
                return false
            }
            if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) {
                hasLatin = true
            }
        }
        return hasLatin
    }

    /// 漫游取歌后统一过滤：不喜欢的去掉；开了英文过滤再去掉英文歌。
    /// 过滤完一首不剩时回退到只去不喜欢的结果，避免点漫游没歌播。
    static func filterRoaming(_ songs: [Song]) -> [Song] {
        let disliked = dislikedKeys
        let kept = disliked.isEmpty
            ? songs
            : songs.filter { !disliked.contains(SongMatchKey.make(for: $0)) }
        guard filterEnglish else { return kept.isEmpty ? songs : kept }
        let chineseFirst = kept.filter { !isEnglishSong($0) }
        return chineseFirst.isEmpty ? (kept.isEmpty ? songs : kept) : chineseFirst
    }
}

/// 各平台每日推荐的磁盘缓存：当天拉到就存盘，下次冷启动进首页
/// 直接用缓存点开秒进列表，后台再刷新（build56 只有内存缓存，
/// 杀掉 App 重开又要等网络，用户反馈每日好卡、Coda 一点就开）。
enum PlatformDailyDiskCache {
    private struct Payload: Codable {
        let day: String
        let songsByPlatform: [String: [Song]]
    }

    private static var fileURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("beans-platform-daily-cache.json")
    }

    private static var today: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: Date())
    }

    static func load() -> [String: [Song]] {
        guard let data = try? Data(contentsOf: fileURL),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.day == today else { return [:] }
        return payload.songsByPlatform.filter { !$0.value.isEmpty }
    }

    static func save(_ songsByPlatform: [String: [Song]]) {
        let payload = Payload(
            day: today,
            songsByPlatform: songsByPlatform.filter { !$0.value.isEmpty })
        guard !payload.songsByPlatform.isEmpty,
              let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

/// 首页大卡封面地址的磁盘缓存（build79）：此前大卡封面只存内存，
/// 每次冷开都要现拉 9 个平台的歌单才知道封面地址，拉到之前
/// 整排大卡纯色、图一张张慢慢出（用户反馈打开软件图片加载
/// 太慢）。封面只是卡面图，旧一天也无妨，不按天过期；冷开先用
/// 上次的地址上图（图片本体走封面磁盘缓存），后台再刷新。
enum PlatformCardCoverCache {
    private static var fileURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("beans-platform-card-covers.json")
    }

    static func load() -> [String: [URL]] {
        guard let data = try? Data(contentsOf: fileURL),
              let raw = try? JSONDecoder().decode(
                [String: [String]].self, from: data) else { return [:] }
        return raw.compactMapValues { strings in
            let urls = strings.compactMap(URL.init(string:))
            return urls.isEmpty ? nil : urls
        }
    }

    static func save(_ covers: [String: [URL]]) {
        // 大卡只取前两张，每平台存 4 张足够，文件保持小。
        let raw = covers.compactMapValues { urls -> [String]? in
            let strings = urls.prefix(4).map(\.absoluteString)
            return strings.isEmpty ? nil : Array(strings)
        }
        guard !raw.isEmpty,
              let data = try? JSONEncoder().encode(raw) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

/// 缓存管理：统计已知缓存目录大小，超上限时按最旧优先自动清理，
/// 也可以在设置里手动清理。不碰 Documents（下载的歌、插件本体）和
/// Application Support（登录态），只清可再生缓存。
enum BeansCacheManager {
    static let limitMBKey = "beans.cache.limitMB"
    /// 0 = 不限
    static let limitOptionsMB = [500, 1024, 2048, 5120, 0]

    static var limitMB: Int {
        let stored = UserDefaults.standard.integer(forKey: limitMBKey)
        return stored == 0 && UserDefaults.standard.object(forKey: limitMBKey) == nil
            ? 1024 : stored
    }

    static func limitTitle(_ mb: Int) -> String {
        mb == 0 ? "不限" : (mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB")
    }

    private static var cacheDirectories: [URL] {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return [
            caches.appendingPathComponent("BeansCoverImageFiles", isDirectory: true),
            caches.appendingPathComponent("BeansCoverImageCache", isDirectory: true),
            caches.appendingPathComponent("BeansLockScreenArtwork", isDirectory: true),
            caches.appendingPathComponent("BeansWebDAVAudio", isDirectory: true),
            caches.appendingPathComponent("com.beans.app", isDirectory: true),
            FileManager.default.temporaryDirectory
                .appendingPathComponent("Beans-Qishui-Audio", isDirectory: true),
        ]
    }

    private struct CacheFile {
        let url: URL
        let size: Int64
        let modified: Date
    }

    private static func allFiles() -> [CacheFile] {
        let fm = FileManager.default
        var result: [CacheFile] = []
        for directory in cacheDirectories {
            guard let enumerator = fm.enumerator(
                at: directory,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(
                        forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
                      values.isRegularFile == true else { continue }
                result.append(CacheFile(
                    url: url,
                    size: Int64(values.fileSize ?? 0),
                    modified: values.contentModificationDate ?? .distantPast))
            }
        }
        return result
    }

    static func totalSize() -> Int64 {
        allFiles().reduce(0) { $0 + $1.size }
    }

    static func formattedSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// 超过上限时删最旧的缓存文件（跳过 1 小时内改过的，避免删正在用的）。
    /// 返回清理后的总大小。后台线程调用。
    @discardableResult
    static func trimIfNeeded() -> Int64 {
        let limit = limitMB
        guard limit > 0 else { return totalSize() }
        let limitBytes = Int64(limit) * 1024 * 1024
        var files = allFiles()
        var total = files.reduce(0) { $0 + $1.size }
        guard total > limitBytes else { return total }
        let protectedAfter = Date().addingTimeInterval(-3600)
        files.sort { $0.modified < $1.modified }
        for file in files where total > limitBytes {
            if file.modified > protectedAfter { continue }
            if (try? FileManager.default.removeItem(at: file.url)) != nil {
                total -= file.size
            }
        }
        return total
    }

    /// 手动清理全部可再生缓存，返回清理后大小。
    @discardableResult
    static func clearAll() -> Int64 {
        for directory in cacheDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        return totalSize()
    }

    /// 启动时后台自动清理，不阻塞首帧。
    static func trimInBackground() {
        DispatchQueue.global(qos: .utility).async {
            trimIfNeeded()
        }
    }
}
