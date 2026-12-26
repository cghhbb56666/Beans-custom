import Foundation

/// 本平台没歌词时，去别的平台找同名同歌手的歌词兜底（2026-12-19 用户反馈
/// 播放页“暂无歌词”）。只借歌词，不动播放取流，音质不受影响。
/// 匹配要严：歌名规范化后相等（或互为包含）、歌手有交集、时长接近，
/// 找不到像样的就不硬塞，避免把别人的歌词安到这首歌上。
enum CrossPlatformLyricFallback {
static func lyric(for song: Song) async -> String? {
// build70：搜索词去掉（DJ钓鱼佬版）这类版本后缀，别家平台按原名
// 才搜得到；匹配时仍按规范化歌名+歌手+时长挑最像的。
let keyword = "\(strippedVersionName(song.name)) \(song.artists)"
.trimmingCharacters(in:.whitespacesAndNewlines)
guard !song.name.trimmingCharacters(in:.whitespaces).isEmpty else { return nil}

// 依次试网易云 / QQ / 酷狗（跳过歌曲本身所在的平台）。
// build81：Apple 等负 id 歌 source 是占位 .netease，此前把网易云
// 跳过、只剩 QQ/酷狗慢慢试，经常直接暂无歌词。负 id 不跳。
if song.id < 0 || song.source != .netease,
let candidates = try? await NetEaseAPI.shared.search(keyword: keyword, limit: 10),
let match = bestMatch(in: candidates, for: song),
let raw = try? await NetEaseAPI.shared.lyric(id: match.id),
isUsable(raw) {
BeansLogger.shared.log("歌词兜底：\(song.name) 用网易云同名歌词", level:.info)
return raw
}
if song.source != .qq,
let candidates = try? await QQMusicAPI.shared.searchSongs(keyword: keyword, limit: 10),
let match = bestMatch(in: candidates, for: song),
let mid = match.qqMid,
let raw = try? await QQMusicAPI.shared.lyric(songmid: mid),
isUsable(raw) {
BeansLogger.shared.log("歌词兜底：\(song.name) 用 QQ 同名歌词", level:.info)
return raw
}
if song.source != .kugou,
let candidates = try? await KugouMusicAPI.shared.searchSongs(keyword: keyword, limit: 10),
let match = bestMatch(in: candidates, for: song),
let hash = match.kugouHash {
let raw = await KugouMusicAPI.shared.lyric(hash: hash, duration: match.duration)
if isUsable(raw) {
BeansLogger.shared.log("歌词兜底：\(song.name) 用酷狗同名歌词", level:.info)
return raw
}
}
return nil
}

private static func isUsable(_ raw: String?) -> Bool {
guard let raw,!raw.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return false}
// 纯音乐/无歌词占位不算有歌词，继续找下一家。
let placeholders = ["纯音乐", "暂无歌词", "敬请期待"]
if placeholders.contains(where: { raw.contains($0)}) && raw.count < 200 { return false}
return LyricParser.parse(raw).contains {!$0.text.isEmpty}
}

private static func bestMatch(in candidates: [Song], for song: Song) -> Song? {
let targetName = normalized(song.name)
let targetArtists = artistTokens(song.artists)
var best: (song: Song, score: Int)?
for candidate in candidates {
let name = normalized(candidate.name)
guard !name.isEmpty else { continue}
var score = 0
if name == targetName {
score += 4
} else if name.contains(targetName) || targetName.contains(name) {
score += 2
} else {
continue
}
let artists = artistTokens(candidate.artists)
if !targetArtists.isEmpty && !artists.isEmpty {
if !targetArtists.intersection(artists).isEmpty {
score += 3
} else {
// 歌手完全对不上，多半是同名不同歌，不要。
continue
}
}
if song.duration > 0, candidate.duration > 0 {
let diff = abs(song.duration - candidate.duration)
if diff <= 3 {
score += 2
} else if diff <= 8 {
score += 1
} else if diff > 20 {
// build70：DJ/慢摇等版本时长能比原版差 25 秒以上，歌名规范化后
// 相等且歌手对得上时仍借原版歌词（扣 1 分，时长接近的优先）；
// 歌名只是包含关系时仍按旧规则拒绝，避免借错歌。
let exactName = name == targetName
let artistMatched = !targetArtists.isEmpty && !artists.isEmpty
&& !targetArtists.intersection(artists).isEmpty
if exactName && artistMatched && diff <= 60 {
score -= 1
} else {
continue
}
}
}
if best == nil || score > best!.score {
best = (candidate, score)
}
}
guard let best, best.score >= 6 else { return nil}
return best.song
}

/// 去掉歌名里的括号版本说明，作跨平台搜索词用。
private static func strippedVersionName(_ text: String) -> String {
var value = text
let pairs: [(String, String)] = [("(", ")"), ("（", "）"), ("[", "]"), ("【", "】")]
for pair in pairs {
while let open = value.range(of: pair.0),
let close = value.range(of: pair.1, range: open.upperBound..<value.endIndex) {
value.removeSubrange(open.lowerBound..<close.upperBound)
}
}
let stripped = value.trimmingCharacters(in: .whitespacesAndNewlines)
return stripped.isEmpty ? text : stripped
}

/// 去掉括号里的版本说明和标点空格再比歌名（“（越南鼓版）”这类尾巴不挡匹配）。
private static func normalized(_ text: String) -> String {
var value = text.lowercased()
let pairs: [(String, String)] = [("(", ")"), ("（", "）"), ("[", "]"), ("【", "】")]
for pair in pairs {
while let open = value.range(of: pair.0),
let close = value.range(of: pair.1, range: open.upperBound..<value.endIndex) {
value.removeSubrange(open.lowerBound..<close.upperBound)
}
}
return value.filter { $0.isLetter || $0.isNumber}
}

private static func artistTokens(_ text: String) -> Set<String> {
let separators = CharacterSet(charactersIn: "/、,&，+·")
return Set(text.components(separatedBy: separators)
.map { normalized($0)}
.filter {!$0.isEmpty})
}
}
