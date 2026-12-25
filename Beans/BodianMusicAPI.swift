// Bodian （波点音乐） desktop protocol, ported from Coda's BodianMusicAPI
// (itself ported from bodian-music-api 0.1.2, Mintcolour, AGPL-3.0,
// extracted from chthollyphile/folia-major). Request signing, QR login,
// catalog, playback rights and lyric decoding follow Coda; the surface is
// trimmed to what Beans needs (QR login, search, home recommendations,
// personal FM, playback URL, plain LRC lyrics) and adapted to Beans'
// Song model. Credentials live in UserDefaults, not Coda's
// ProviderCredentialDefaults.
import Combine
import CryptoKit
import Foundation

enum BodianError: LocalizedError, Equatable {
    case authRequired
    case regionRestricted(String)
    case notPlayable
    case previewOnly
    case business(Int)
    case httpStatus(Int)
    case invalidResponse
    case qrExpired

    var errorDescription: String? {
        switch self {
        case .authRequired: return "波点音乐登录已失效，请使用波点音乐 App 重新扫码"
        case .regionRestricted(let message): return "\(message)，请检查网络环境"
        case .notPlayable: return "波点音乐暂无此歌曲的播放权限"
        case .previewOnly: return "当前波点账号仅可试听此歌曲"
        case .business(let code): return "波点音乐请求被拒绝（\(code)），请稍后重试"
        case .httpStatus(let code): return "波点音乐请求失败（HTTP \(code)），请稍后重试"
        case .invalidResponse: return "波点音乐返回了无法识别的数据，请稍后重试"
        case .qrExpired: return "二维码已过期，请刷新"
        }
    }
}

@MainActor
final class BodianMusicAPI: ObservableObject {
    static let shared = BodianMusicAPI()

    @Published private(set) var isLoggedIn: Bool = false
    @Published private(set) var nickname: String = ""

    private static let apiOrigin = "https://bd-api.kuwo.cn"
    private static let lyricOrigin = "https://mlyric.kuwo.cn"
    private static let credentialKey = "beans.bodian.session.v1"
    private static let deviceKey = "beans.bodian.device.v1"
    private static let qrLifetime: TimeInterval = 5 * 60

    private let session: URLSession
    private let deviceID: String
    private var credentials: [String: String] = [:]
    /// Bumped whenever the session changes, so a late QR response from the
    /// old account never writes over the new one.
    private var revision = UUID()
    private var pendingQRCodes: [String: (expiresAt: Date, revision: UUID)] = [:]
    /// `freeSign` is not part of Beans' Song model, so the value seen when a
    /// song was parsed is kept here for playback. In-memory only: after a
    /// relaunch, a restored song plays without it (freeSign is empty, as for
    /// songs that never carried one).
    private var freeSignCache: [String: String] = [:]

    var userID: String { credentials["userid"] ?? "" }
    var avatarURL: URL? { credentials["avatar"].flatMap { $0.isEmpty ? nil : URL(string: $0) } }

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration)

        if let saved = UserDefaults.standard.string(forKey: Self.deviceKey), Self.validDeviceID(saved) {
            deviceID = saved
        } else {
            let generated = Self.makeDeviceID()
            UserDefaults.standard.set(generated, forKey: Self.deviceKey)
            deviceID = generated
        }

        if let saved = UserDefaults.standard.dictionary(forKey: Self.credentialKey) as? [String: String],
           Self.validSession(saved) {
            credentials = saved
            isLoggedIn = true
            nickname = saved["nickname"] ?? ""
        }
    }

    // MARK: - Session

    nonisolated static func validDeviceID(_ value: String) -> Bool {
        value.count == 32 && value.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    nonisolated static func makeDeviceID() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    nonisolated static func validUserID(_ value: String) -> Bool {
        (1...20).contains(value.count) && value.allSatisfy(\.isASCII) && value.allSatisfy(\.isNumber) && value.first != "0"
    }

    nonisolated static func validSession(_ value: [String: String]) -> Bool {
        guard let token = value["token"], validUserID(value["userid"] ?? "") else { return false }
        return !token.isEmpty && token.utf8.count <= 4096
            && !token.contains { $0.isWhitespace || $0.asciiValue.map { $0 < 32 || $0 == 127 } == true }
    }

    private func applyCredentials(_ value: [String: String]) {
        credentials = value
        UserDefaults.standard.set(value, forKey: Self.credentialKey)
        isLoggedIn = true
        nickname = value["nickname"] ?? ""
        revision = UUID()
    }

    private func clearSession() {
        credentials = [:]
        UserDefaults.standard.removeObject(forKey: Self.credentialKey)
        isLoggedIn = false
        nickname = ""
        pendingQRCodes = [:]
        revision = UUID()
    }

    func logout() {
        clearSession()
        freeSignCache = [:]
    }

    /// build74：插件登录凭证同步进原生登录态（userid+token，
    /// 兼容 uid/access_token 键名），不然波点漫游误报未登录。
    func importPluginCredentials(_ credentials: [String: String]) {
        var next: [String: String] = [:]
        next["userid"] = (credentials["userid"] ?? credentials["user_id"]
            ?? credentials["uid"] ?? "").filter(\.isNumber)
        next["token"] = credentials["token"] ?? credentials["access_token"] ?? ""
        if let nickname = credentials["nickname"], !nickname.isEmpty {
            next["nickname"] = nickname
        }
        if let avatar = credentials["avatar"], !avatar.isEmpty {
            next["avatar"] = avatar
        }
        guard Self.validSession(next) else { return }
        guard next["userid"] != userID || !isLoggedIn else { return }
        applyCredentials(next)
    }

    /// Drops a session the server rejected, unless the account changed meanwhile.
    private func expire(_ rejected: [String: String]?) {
        guard let rejected, rejected == credentials, isLoggedIn else { return }
        clearSession()
    }

    // MARK: - Transport

    /// The desktop client signs the encoded query (and the exact JSON body, if any).
    nonisolated static func sign(path: String, query: String, body: String = "") -> String {
        var seed = "kuwotest" + String(query.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.sorted())
        if !body.isEmpty { seed += md5(body + "kuwotest") }
        return md5(seed + path)
    }

    nonisolated static func md5(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// `URLSearchParams` encoding, which the signature is computed over.
    nonisolated static func formEncode(_ items: [(String, String)]) -> String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        allowed.insert(charactersIn: "*-._")
        func encode(_ value: String) -> String {
            value.split(separator: " ", omittingEmptySubsequences: false)
                .map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
                .joined(separator: "+")
        }
        return items.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&")
    }

    nonisolated static func headers(deviceID: String) -> [String: String] {
        ["User-Agent": "Dart/3.3 (dart:io)", "plat": "win", "channel": "W1", "ver": "1.1.7",
         "svrver": "13", "api-ver": "application/json", "brand": "Windows", "net": "wifi",
         "devid": deviceID, "qimei36": deviceID, "Content-Type": "application/json"]
    }

    /// Builds one request. Playback endpoints are signed GETs whose parameters
    /// the desktop client also repeats in a JSON body; URLSession cannot send a
    /// GET body, and the query alone carries them, so GETs are signed without it.
    private func request(_ path: String, params: [(String, String)] = [], body: [String: Any]? = nil,
                         method: String = "GET", signed: Bool = false, anonymous: Bool = false,
                         lyric: Bool = false, account: [String: String]? = nil) throws -> URLRequest {
        guard path.hasPrefix("/"), !path.contains("..") else { throw BodianError.invalidResponse }
        let account = anonymous ? nil : (account ?? (isLoggedIn ? credentials : nil))
        var query = params + [("uid", account?["userid"] ?? "-1"), ("token", account?["token"] ?? "")]
        var bodyText = ""
        if let body, method != "GET" {
            let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            bodyText = String(decoding: data, as: UTF8.self)
        }
        if signed {
            query.append(("timestamp", String(Int64(Date().timeIntervalSince1970 * 1000))))
            query.append(("sign", Self.sign(path: path, query: Self.formEncode(query), body: bodyText)))
        }
        guard let url = URL(string: (lyric ? Self.lyricOrigin : Self.apiOrigin) + path + "?" + Self.formEncode(query)) else {
            throw BodianError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (key, value) in Self.headers(deviceID: deviceID) { request.setValue(value, forHTTPHeaderField: key) }
        if let account {
            request.setValue(account["userid"], forHTTPHeaderField: "uid")
            request.setValue(account["token"], forHTTPHeaderField: "token")
        }
        if !bodyText.isEmpty { request.httpBody = Data(bodyText.utf8) }
        return request
    }

    @discardableResult
    private func call(_ path: String, params: [(String, String)] = [], body: [String: Any]? = nil,
                      method: String = "GET", signed: Bool = false, anonymous: Bool = false,
                      lyric: Bool = false) async throws -> [String: Any] {
        let used = anonymous ? nil : (isLoggedIn ? credentials : nil)
        let request = try request(path, params: params, body: body, method: method, signed: signed,
                                  anonymous: anonymous, lyric: lyric, account: used)
        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse else { throw BodianError.invalidResponse }
        if http.statusCode == 401 { expire(used); throw BodianError.authRequired }
        guard (200..<300).contains(http.statusCode) else { throw BodianError.httpStatus(http.statusCode) }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BodianError.invalidResponse
        }
        do { try Self.check(json) }
        catch BodianError.authRequired { expire(used); throw BodianError.authRequired }
        return json
    }

    /// The service drops idle keep-alive connections without closing them, so
    /// the first request on a stale connection only fails at the timeout. One
    /// retry on a fresh connection covers it.
    private func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        var attempt = request
        attempt.timeoutInterval = 8
        do { return try await session.data(for: attempt) }
        catch let error as URLError where Self.retriesOnFreshConnection(error.code) {
            try Task.checkCancellation()
            attempt.timeoutInterval = 15
            return try await session.data(for: attempt)
        }
    }

    nonisolated static func retriesOnFreshConnection(_ code: URLError.Code) -> Bool {
        [.timedOut, .networkConnectionLost, .cannotConnectToHost, .secureConnectionFailed].contains(code)
    }

    nonisolated static func check(_ json: [String: Any]) throws {
        let code = int(json["code"]) ?? -1
        guard code != 200 else { return }
        switch code {
        case 407:
            let message = (json["msg"] as? String ?? json["message"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw BodianError.regionRestricted(message.isEmpty ? "由于版权保护，该资源仅限中国大陆地区使用" : message)
        case 11012: throw BodianError.authRequired
        case 20018: throw BodianError.notPlayable
        default: throw BodianError.business(code)
        }
    }

    private func data(_ path: String, _ params: [(String, String)] = [], signed: Bool = false) async throws -> [String: Any] {
        try await call("/api/\(path)", params: params, signed: signed)["data"] as? [String: Any] ?? [:]
    }

    // MARK: - QR login

    enum QRStatus: Equatable { case waiting, scanned, expired, confirmed }

    func qrCode() async throws -> (key: String, scanURL: URL) {
        pendingQRCodes = pendingQRCodes.filter { $0.value.expiresAt > Date() }
        let json = try await call("/api/ucenter/login/qrCode", signed: true, anonymous: true)
        guard let key = (json["data"] as? [String: Any])?["qrCode"] as? String, !key.isEmpty,
              var components = URLComponents(string: "https://bodian-oia.kuwo.cn/bodian/download.html") else {
            throw BodianError.invalidResponse
        }
        components.queryItems = [.init(name: "pageName", value: "login_pc"),
                                 .init(name: "pt", value: "3"),
                                 .init(name: "id", value: key)]
        guard let url = components.url else { throw BodianError.invalidResponse }
        pendingQRCodes[key] = (Date().addingTimeInterval(Self.qrLifetime), revision)
        return (key: key, scanURL: url)
    }

    func cancelLogin() {
        pendingQRCodes = [:]
    }

    /// Polls one QR code. On `.confirmed` the credentials are already saved
    /// and `isLoggedIn` / `nickname` updated; the caller just dismisses.
    func pollQRCode(_ key: String) async throws -> QRStatus {
        guard let pending = pendingQRCodes[key], pending.expiresAt > Date() else {
            pendingQRCodes[key] = nil
            return .expired
        }
        let json = try await call("/api/ucenter/login/qrCodeStatus", params: [("qrCode", key)],
                                  signed: true, anonymous: true)
        guard pendingQRCodes[key]?.revision == pending.revision else { return .expired }
        switch Self.int((json["data"] as? [String: Any])?["status"]) {
        case 1: return .waiting
        case 2:
            pendingQRCodes[key] = nil
            return .expired
        case 3: break
        default: throw BodianError.invalidResponse
        }
        let login: [String: Any]
        do {
            login = try await call("/api/ucenter/users/login", body: ["authType": 10, "qrCode": key],
                                   method: "POST", signed: true, anonymous: true)["data"] as? [String: Any] ?? [:]
        } catch BodianError.business(11027) {
            // Scanned in the app but not yet confirmed there.
            return .scanned
        }
        guard pendingQRCodes[key]?.revision == pending.revision else { return .expired }
        let credentials = try Self.loginCredentials(login)
        pendingQRCodes = [:]
        applyCredentials(credentials)
        return .confirmed
    }

    /// Rejects contradictory identities before any credential is accepted.
    nonisolated static func loginCredentials(_ login: [String: Any]) throws -> [String: String] {
        let user = login["userInfo"] as? [String: Any] ?? login["user"] as? [String: Any] ?? [:]
        let ids = [login["id"], login["uid"], user["id"], user["uid"]].compactMap { $0 }.compactMap(idString)
        guard let uid = ids.first, validUserID(uid), ids.allSatisfy({ $0 == uid }),
              let token = login["token"] as? String, !token.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw BodianError.invalidResponse
        }
        var credentials = ["userid": uid, "token": token]
        let nickname = string(user["nickname"])
        if !nickname.isEmpty { credentials["nickname"] = nickname }
        let avatar = coverURL(user["headImg"] ?? user["avatarUrl"])?.absoluteString ?? ""
        if !avatar.isEmpty { credentials["avatar"] = avatar }
        guard validSession(credentials) else { throw BodianError.invalidResponse }
        return credentials
    }

    // MARK: - Catalog

    func searchSongs(keyword: String, limit: Int = 30) async throws -> [Song] {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, keyword.count <= 500 else { return [] }
        let size = min(max(limit, 1), 100)
        let data = try await data("search/music/list",
                                  [("keyword", keyword), ("correct", "1"), ("pn", "0"), ("rn", String(size))])
        return songs(from: data["resultList"] as? [[String: Any]] ?? [])
    }

    /// Home-page recommended singles （首页推荐， home module 3 in Coda). The
    /// module returns one fixed batch, so `limit` only trims it.
    func dailySongs(limit: Int = 30) async throws -> [Song] {
        let data = try await data("service/home/module", [("moduleId", "3")])
        var result = songs(from: data["musicList"] as? [[String: Any]] ?? [])
        // 模块一次只回约 15 首（2026-12-21 用户反馈波点只有
        // 15 首）：不够就用心动收藏相似推荐（type 10）补齐去重。
        if result.count < limit {
            let modules = await homeModules()
            var seen = Set(result.map(\.identityKey))
            for song in modules.similar + modules.encounter
            where seen.insert(song.identityKey).inserted {
                result.append(song)
                if result.count >= limit { break }
            }
        }
        return Array(result.prefix(max(limit, 0)))
    }

    /// 偶遇心动单曲（同 Coda 波点首页模块 type 3）：先从 home/index 找
    /// 该模块的真实 id 再拉歌，找不到时退回固定 moduleId 3。
    func encounterSongs(limit: Int = 30) async throws -> [Song] {
        var moduleID = 3
        if let index = try? await data("service/home/index"),
           let modules = index["moduleList"] as? [[String: Any]],
           let match = modules.first(where: { Self.int($0["type"]) == 3 }),
           let id = Self.int(match["id"]) {
            moduleID = id
        }
        let data = try await data("service/home/module", [("moduleId", String(moduleID))])
        return Array(songs(from: data["musicList"] as? [[String: Any]] ?? []).prefix(max(limit, 0)))
    }

    /// 首页全部栏目（同 Coda 波点插件 coda.home@1）：偶遇心动单曲 /
    /// 心动收藏相似推荐 / 个性化歌单 / 宝藏歌单库 / 你的主题歌单。
    /// home/index 列模块，按 type 归类后逐个拉 home/module；
    /// 哪栏拉不到就空着，调用方不显示。
    struct HomeModules {
        var encounter: [Song] = []
        var similar: [Song] = []
        var personalPlaylists: [Playlist] = []
        var treasurePlaylists: [Playlist] = []
        var themePlaylists: [Playlist] = []
    }

    func homeModules() async -> HomeModules {
        var result = HomeModules()
        guard let index = try? await data("service/home/index"),
              let modules = index["moduleList"] as? [[String: Any]] else { return result }
        // type -> 栏目；同 type 只取第一个模块（同 Coda 插件）。
        var picked: [(type: Int, id: Int)] = []
        var seenTypes = Set<Int>()
        for row in modules {
            guard let type = Self.int(row["type"]), let id = Self.int(row["id"]),
                  [3, 4, 5, 10, 11].contains(type), seenTypes.insert(type).inserted
            else { continue }
            picked.append((type, id))
        }
        await withTaskGroup(of: (Int, [String: Any]?).self) { group in
            for module in picked {
                group.addTask { [self] in
                    (module.type,
                     try? await data("service/home/module",
                                     [("moduleId", String(module.id))]))
                }
            }
            for await (type, payload) in group {
                guard let payload else { continue }
                switch type {
                case 3:
                    result.encounter = songs(from: payload["musicList"] as? [[String: Any]] ?? [])
                case 10:
                    result.similar = songs(from: payload["musicList"] as? [[String: Any]] ?? [])
                case 5:
                    result.treasurePlaylists = (payload["songList"] as? [[String: Any]] ?? [])
                        .compactMap { Self.homePlaylist($0) }
                case 4:
                    result.personalPlaylists = aiPlaylists(payload["songList"] as? [[String: Any]] ?? [])
                case 11:
                    result.themePlaylists = aiPlaylists(payload["songList"] as? [[String: Any]] ?? [])
                default:
                    break
                }
            }
        }
        return result
    }

    /// 个性化/主题歌单（AI 歌单组）：点开走 aiPlaylistDetail，
    /// 引用编码进 Playlist.bodianID = "ai:<index>:<passRecName>"。
    private func aiPlaylists(_ groups: [[String: Any]]) -> [Playlist] {
        groups.enumerated().compactMap { position, group in
            let title = Self.string(group["title"]).isEmpty
                ? Self.string(group["passRecName"]) : Self.string(group["title"])
            let preview = songs(from: group["songs"] as? [[String: Any]] ?? [])
            guard !title.isEmpty, !preview.isEmpty else { return nil }
            return Playlist(
                id: -900_000 - position * 1_000 - (title.unicodeScalars.reduce(0) { $0 + Int($1.value) } % 997),
                name: title, coverURL: preview.first?.coverURL,
                trackCount: 30, source: .bodian,
                bodianID: "ai:\(position):\(Self.string(group["passRecName"]))")
        }
    }

    private static func homePlaylist(_ item: [String: Any]) -> Playlist? {
        guard let id = idString(item["id"]), let number = Int(id) else { return nil }
        let name = string(item["name"])
        guard !name.isEmpty else { return nil }
        let source = int(item["sourceType"]) ?? 4
        return Playlist(
            id: number, name: name, coverURL: coverURL(item["pic"]),
            trackCount: int(item["musicCount"]) ?? int(item["musicCnt"]) ?? 0,
            playCount: int(item["playNum"]) ?? 0,
            creatorName: string(item["creatorName"]),
            playlistDescription: string(item["description"]),
            source: .bodian, bodianID: "list:\(id):\(source)")
    }

    /// 首页歌单点开取歌：AI 歌单走 aiPlaylistDetail，
    /// 普通歌单走 service/playlist/<id>/musicList（同 Coda 插件）。
    func playlistSongs(playlist: Playlist) async throws -> [Song] {
        let ref = playlist.bodianID ?? "list:\(playlist.id):4"
        if ref.hasPrefix("ai:") {
            let parts = ref.dropFirst(3).split(separator: ":", maxSplits: 1).map(String.init)
            let payload = try await data("service/home/aiPlaylistDetail", [
                ("index", parts.first ?? "0"),
                ("passRecName", parts.count > 1 ? parts[1] : ""),
            ])
            return songs(from: payload["musicList"] as? [[String: Any]] ?? [])
        }
        let parts = ref.split(separator: ":").map(String.init)
        let id = parts.count > 1 ? parts[1] : String(playlist.id)
        let source = parts.count > 2 ? parts[2] : "4"
        var rows: [[String: Any]] = []
        var page = 1
        while page <= 10 {
            let payload = try await data("service/playlist/\(id)/musicList", [
                ("source", source), ("pn", String(page)), ("rn", "100"),
            ])
            let list = payload["resultList"] as? [[String: Any]]
                ?? payload["list"] as? [[String: Any]] ?? []
            if list.isEmpty { break }
            rows += list
            if list.count < 100 { break }
            page += 1
        }
        return songs(from: rows)
    }

    /// Personal FM / roaming batch; each call asks the server for a new one.
    func personalFM() async throws -> [Song] {
        let data = try await data("service/music/recommendList")
        return songs(from: data["musicList"] as? [[String: Any]] ?? [])
    }

    // MARK: - Playback

    /// One Bodian desktop quality tier. The desktop protocol only exposes
    /// three: 128k MP3, 320k MP3 and FLAC (`2000kflac`), so Beans'
    /// lossless / Hi-Res / Master all map to the FLAC tier, exactly as in
    /// Coda's `format(for:)`. `rank` orders tiers for served-quality checks.
    private struct Tier: Equatable {
        let format: String
        let br: String
        let rank: Int
    }

    private static func tier(for quality: BeansAudioQuality) -> Tier {
        switch quality {
        case .standard, .higher:
            return Tier(format: "mp3", br: "128kmp3", rank: 1)
        case .exhigh:
            return Tier(format: "mp3", br: "320kmp3", rank: 2)
        case .lossless, .hires, .master:
            return Tier(format: "flac", br: "2000kflac", rank: 3)
        }
    }

    /// Highest tier first: the requested quality's tier is tried first and
    /// lower tiers are only attempted when the server refuses or silently
    /// serves less than asked, stepping down `quality.fallbackChain` one
    /// distinct Bodian tier at a time. A preview-only account/song throws
    /// `BodianError.previewOnly` instead of returning a trial clip.
    /// Returns nil only when the song carries no usable Bodian id.
    func playbackURL(for song: Song, quality: BeansAudioQuality) async throws -> URL? {
        guard let musicID = song.bodianID.flatMap({ Self.idString($0) })
                ?? (song.source == .bodian ? Self.idString(String(song.id)) : nil) else {
            return nil
        }
        let freeSign = String((freeSignCache[musicID] ?? "").prefix(4096))
        let right = try await call("/api/play/music/v2/checkRight",
                                   params: [("musicId", musicID), ("freeSign", freeSign)],
                                   signed: true)["data"] as? [String: Any]
        switch Self.int(right?["status"]) {
        case 3?:
            throw BodianError.previewOnly
        case 7?, nil:
            throw isLoggedIn ? BodianError.notPlayable : BodianError.authRequired
        default:
            break
        }

        var tiers: [Tier] = []
        for step in quality.fallbackChain {
            let tier = Self.tier(for: step)
            if !tiers.contains(tier) { tiers.append(tier) }
        }

        var best: (url: URL, servedRank: Int)?
        var sawPreview = false
        var lastError: Error?
        for tier in tiers {
            try Task.checkCancellation()
            do {
                let audio = try await call("/api/play/music/v2/audioUrl",
                                           params: [("devId", deviceID), ("musicId", musicID),
                                                    ("format", tier.format), ("br", tier.br),
                                                    ("freeSign", freeSign)],
                                           signed: true)["data"] as? [String: Any] ?? [:]
                let address = Self.string(audio["audioHttpsUrl"]).isEmpty
                    ? Self.string(audio["audioUrl"]) : Self.string(audio["audioHttpsUrl"])
                guard let url = URL(string: address),
                      ["http", "https"].contains(url.scheme ?? ""), url.user == nil else {
                    throw BodianError.invalidResponse
                }
                if Self.isPreviewClip(servedSeconds: Self.int(audio["duration"]) ?? 0,
                                      songDuration: song.duration) {
                    // Trial clip at this tier; a lower tier may still be the
                    // full track, so keep stepping down before giving up.
                    sawPreview = true
                    continue
                }
                let servedRank = Self.servedRank(format: Self.string(audio["format"]),
                                                 bitrate: Self.int(audio["bitrate"]) ?? 0)
                if servedRank >= tier.rank { return url }
                // The server fell back silently; remember what it did serve
                // and explicitly ask for the next tier down.
                if best == nil || servedRank > best!.servedRank { best = (url, servedRank) }
            } catch let error as BodianError {
                // Region restriction applies to every tier; anything else
                // (no rights at this tier, business refusal, …) steps down.
                if case .regionRestricted = error { throw error }
                lastError = error
            }
        }
        if let best { return best.url }
        if sawPreview { throw BodianError.previewOnly }
        if let lastError { throw lastError }
        return nil
    }

    /// The server falls back silently; rank what it actually served.
    nonisolated static func servedRank(format: String, bitrate: Int) -> Int {
        if format.lowercased() == "flac" { return 3 }
        return bitrate >= 320 ? 2 : 1
    }

    /// A trial clip is a short served duration for a much longer song.
    /// `checkRight` status 3 is the primary preview signal; this catches
    /// clips served despite a playable rights status.
    nonisolated static func isPreviewClip(servedSeconds: Int, songDuration: TimeInterval) -> Bool {
        guard servedSeconds > 0, songDuration >= 90 else { return false }
        return servedSeconds <= 60 && Double(servedSeconds) < songDuration * 0.75
    }

    // MARK: - Lyrics

    /// Plain LRC text (word-timing tags stripped, translation lines dropped),
    /// or nil when the song has no lyric. Network/business failures throw.
    func lyricText(musicID: String) async throws -> String? {
        guard Self.idString(musicID) != nil else { return nil }
        let query = "type=lyric&req=2&lrcx=1&rid=\(musicID)&songname=&artist=&corp=kuwo&fromchannel=bodian"
        let json = try await call("/mobi.s", params: [("f", "bodian"),
                                                      ("q", Data(query.utf8).base64EncodedString())],
                                  anonymous: true, lyric: true)
        guard let content = (json["data"] as? [String: Any])?["content"] as? String,
              let decoded = Data(base64Encoded: content) else {
            return nil
        }
        let text = Self.plainLRC(String(decoding: decoded, as: UTF8.self))
        return text.isEmpty ? nil : text
    }

    /// Keeps the first line per timestamp, without Bodian's `<offset,duration>`
    /// word-timing tags; a repeated timestamp carries the translation, which
    /// plain LRC drops (Coda additionally decodes word timing and translation).
    nonisolated static func plainLRC(_ content: String) -> String {
        let wordTag = try? NSRegularExpression(pattern: "<-?\\d+,-?\\d+>")
        var lines: [String] = []
        var seenStamps = Set<String>()
        for raw in content.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let stamp = String(line[...close])
            // Only [mm:ss…] timestamps; skips [kuwo:…] and other metadata.
            let inner = stamp.dropFirst().dropLast()
            guard inner.contains(":"), inner.allSatisfy({ $0.isNumber || $0 == ":" || $0 == "." }) else { continue }
            guard seenStamps.insert(stamp).inserted else { continue }
            var body = String(line[line.index(after: close)...])
            if let wordTag {
                body = wordTag.stringByReplacingMatches(
                    in: body, range: NSRange(body.startIndex..., in: body), withTemplate: "")
            }
            lines.append(stamp + body)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Normalization

    nonisolated static func int(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }

    nonisolated static func string(_ value: Any?) -> String {
        switch value {
        case let value as String: return value
        case let value as NSNumber: return value.stringValue
        default: return ""
        }
    }

    /// A positive numeric id of up to 20 digits.
    nonisolated static func idString(_ value: Any?) -> String? {
        let text: String
        if let number = value as? NSNumber {
            guard CFNumberIsFloatType(number) == false else { return nil }
            text = number.stringValue
        } else { text = string(value) }
        return validUserID(text) ? text : nil
    }

    /// Single-level `*.kuwo.cn` hosts serve the same image over HTTPS; nested
    /// CDN hosts are not covered by the certificate and stay as returned.
    nonisolated static func coverURL(_ value: Any?) -> URL? {
        var text = string(value)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("http://"),
           let host = URL(string: text)?.host,
           host.hasSuffix(".kuwo.cn"), host.split(separator: ".").count == 3 {
            text = "https://" + text.dropFirst("http://".count)
        }
        return URL(string: text)
    }

    private func songs(from rows: [[String: Any]]) -> [Song] {
        var seen = Set<String>()
        return rows.compactMap { row in
            guard let song = makeSong(row), let id = song.bodianID, seen.insert(id).inserted else { return nil }
            return song
        }
    }

    private func makeSong(_ item: [String: Any]) -> Song? {
        guard let musicID = Self.idString(item["id"]), let number = Int(musicID) else { return nil }
        let title = Self.string(item["songName"]).isEmpty ? Self.string(item["name"]) : Self.string(item["songName"])
        guard !title.isEmpty else { return nil }

        let artistRows = item["artists"] as? [[String: Any]] ?? []
        let credits = artistRows.map { Self.string($0["name"]) }.filter { !$0.isEmpty }
        let artists = credits.isEmpty ? Self.string(item["artist"]) : credits.joined(separator: " / ")

        let album: String
        if let albumDict = item["album"] as? [String: Any] {
            album = Self.string(albumDict["name"])
        } else {
            album = Self.string(item["album"])
        }
        let cover = Self.coverURL(item["albumPic"]) ?? Self.coverURL(item["pic"])

        // Catalog durations are seconds; guard against millisecond rows.
        let rawDuration = max(0, Self.int(item["duration"]) ?? 0)
        let duration = rawDuration > 20_000 ? TimeInterval(rawDuration) / 1000 : TimeInterval(rawDuration)

        let freeSign = Self.string(item["freeSign"]).isEmpty ? Self.string(item["fsig"]) : Self.string(item["freeSign"])
        if !freeSign.isEmpty { freeSignCache[musicID] = freeSign }

        let fee = (item["payInfo"] as? [String: Any]).map { Self.int($0["paytype"]) ?? 0 } ?? 0
        return Song(id: number, name: title, artists: artists, album: album, coverURL: cover,
                    duration: duration, source: .bodian, bodianID: musicID, fee: fee)
    }
}
