import Foundation
import SwiftUI

/// 插件平台体系（2026-12-20 用户拍板，照 Coda 搬）：
/// 一个平台只出现一次。装了哪个平台插件，平台列表与账号登录里就自动
/// 出现对应平台+登录入口；卸载后消失。Beans 原有平台（网易/QQ/酷狗/
/// 汽水/波点/B站）作为内置平台并入同一套列表，装了同名插件不重复；
/// 已登录账号的登录态原地保留（原生登录存储不动），不用重新登录。
/// 插件运行时为 Coda 官方插件核心（PluginCore，AGPL-3.0）原样搬入，
/// .codaplugin 在 Beans 里真运行（JS 宿主接口 coda.*）。
/// Spotify 按用户要求不加：源里不显示、装了也拒绝启用。
@MainActor
final class PluginPlatformRegistry: ObservableObject {
    static let shared = PluginPlatformRegistry()

    struct Platform: Identifiable {
        /// 平台 id（插件 source id / 内置 id，如 netease、applemusic）。
        let id: String
        let name: String
        let shortName: String
        /// Beans 内置平台（原生接入，登录走原有登录页，登录态不迁移不丢失）。
        let isBuiltIn: Bool
        /// 承接此平台的插件 id；内置平台装了同名插件时也有值（去重合并）。
        let pluginID: String?
        let pluginVersion: String?
        var enabled: Bool
        /// 插件运行时是否已启动并注册了此平台。
        var runtimeReady: Bool
        var runtimeError: String?
        /// 插件平台的登录态（内置平台登录态在各自原生 Auth 里，不在此）。
        var pluginNickname: String?
        var hasPluginSession: Bool { pluginNickname != nil }
    }

    /// 内置平台：顺序与「平台显示」一致由调用方排，这里只给全集。
    static let builtInPlatforms: [(id: String, name: String, short: String)] = [
        ("netease", "网易云音乐", "网易云"),
        ("qq", "QQ 音乐", "QQ"),
        ("kugou", "酷狗音乐", "酷狗"),
        ("qishui", "汽水音乐", "汽水"),
        ("bodian", "波点音乐", "波点"),
        ("bilibili", "哔哩哔哩", "B站"),
        ("kuwo", "酷我音乐", "酷我"),
    ]
    static var builtInIDs: Set<String> { Set(builtInPlatforms.map(\.id)) }

    @Published private(set) var platforms: [Platform] = []
    @Published private(set) var loaded = false

    private var runtimes: [String: PluginRuntime] = [:]
    private var manifests: [String: PluginManifest] = [:]
    private var loginMarkers: [String: BeansPluginLoginMarker] = [:]

    private let enabledKey = "beans.pluginPlatform.enabled"
    private var disabledIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: enabledKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: enabledKey) }
    }

    private init() {}

    // MARK: - 加载 / 迁移

    /// 启动时调用：把此前导入的 .codaplugin（Documents/PlatformPlugins）
    /// 自动安装进插件目录并启动运行时；已安装的直接启动。
    private var loadTask: Task<Void, Never>?

    func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        PluginInterface.shared.install()
        loadTask = Task { await reload() }
    }

    /// 等插件运行时真正就绪（首页栏目/卡片拉数据前调用）。
    /// 此前首页在插件还没加载完时就拉栏目，Apple Music/咪咕等
    /// 插件平台的栏目整栏落空且不再重试（2026-12-21 用户反馈）。
    func ensureReady() async {
        loadIfNeeded()
        await loadTask?.value
    }

    func reload() async {
        migrateImportedFiles()
        let installed = installedManifests()
        // 停掉已卸载的运行时
        for (id, runtime) in runtimes where installed[id] == nil {
            runtime.stop()
            runtimes[id] = nil
        }
        manifests = installed
        rebuildPlatforms()
        for (id, manifest) in installed where runtimes[id] == nil {
            await startRuntime(manifest)
        }
        rebuildPlatforms()
        await restoreSessions()
    }

    /// 旧版导入只存文件；新版首次加载把它们正式安装（解包+校验+启动），
    /// 用户已装的 aloha-channels/applemusic/bodian/kugou 自动带出平台。
    private func migrateImportedFiles() {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first
        guard let docs else { return }
        let dir = docs.appendingPathComponent("PlatformPlugins", isDirectory: true)
        let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension.lowercased() == "codaplugin" {
            guard let data = try? Data(contentsOf: file) else { continue }
            _ = try? installPackage(data: data)
        }
    }

    private func installedManifests() -> [String: PluginManifest] {
        let fm = FileManager.default
        var result: [String: PluginManifest] = [:]
        let dirs = (try? fm.contentsOfDirectory(at: PluginDirectories.packages,
                                                 includingPropertiesForKeys: nil)) ?? []
        for dir in dirs {
            let manifestURL = dir.appendingPathComponent("plugin.json")
            guard let data = try? Data(contentsOf: manifestURL),
                  let manifest = try? JSONDecoder().decode(PluginManifest.self, from: data),
                  manifest.id != "spotify",
                  (try? manifest.validate(hostVersion: nil)) != nil
            else { continue }
            result[manifest.id] = manifest
        }
        return result
    }

    private func rebuildPlatforms() {
        var byID: [String: Platform] = [:]
        // 内置平台先占位（登录态在原生 Auth 里，原地保留）
        for builtIn in Self.builtInPlatforms {
            byID[builtIn.id] = Platform(
                id: builtIn.id, name: builtIn.name, shortName: builtIn.short,
                isBuiltIn: true, pluginID: nil, pluginVersion: nil,
                enabled: !disabledIDs.contains(builtIn.id),
                runtimeReady: true, runtimeError: nil,
                pluginNickname: nil
            )
        }
        // 插件平台合并进来：同 id 只留一条（插件信息补上），新平台新增一条
        for manifest in manifests.values.sorted(by: { $0.id < $1.id }) {
            for source in manifest.sources where source.id != "spotify" {
                let ready = runtimes[manifest.id]?.sourceRegistrations[source.id] != nil
                let nickname = account(for: source.id)?.nickname
                if var existing = byID[source.id] {
                    existing = Platform(
                        id: existing.id, name: source.name.localized,
                        shortName: source.shortName?.localized ?? existing.shortName,
                        isBuiltIn: existing.isBuiltIn,
                        pluginID: manifest.id, pluginVersion: manifest.version,
                        enabled: existing.enabled,
                        runtimeReady: existing.isBuiltIn ? true : ready,
                        runtimeError: existing.runtimeError,
                        pluginNickname: nickname
                    )
                    byID[source.id] = existing
                } else {
                    byID[source.id] = Platform(
                        id: source.id, name: source.name.localized,
                        shortName: source.shortName?.localized ?? source.name.localized,
                        isBuiltIn: false,
                        pluginID: manifest.id, pluginVersion: manifest.version,
                        enabled: !disabledIDs.contains(source.id),
                        runtimeReady: ready, runtimeError: nil,
                        pluginNickname: nickname
                    )
                }
            }
        }
        // 内置按原顺序在前，插件新增平台按名字排在后
        let builtInOrder = Self.builtInPlatforms.map(\.id)
        platforms = byID.values.sorted {
            let a = builtInOrder.firstIndex(of: $0.id) ?? Int.max
            let b = builtInOrder.firstIndex(of: $1.id) ?? Int.max
            if a != b { return a < b }
            return $0.name < $1.name
        }
    }

    private func startRuntime(_ manifest: PluginManifest) async {
        let runtime = PluginRuntime(
            manifest: manifest,
            directory: PluginDirectories.package(manifest.id),
            dataDirectory: PluginDirectories.data(manifest.id),
            legacyKeys: []
        )
        runtime.onRegistration = { [weak self] _, _ in
            Task { @MainActor in self?.rebuildPlatforms() }
        }
        runtimes[manifest.id] = runtime
        do {
            try await runtime.start()
            BeansLogger.shared.log("插件已启动：\(manifest.id) \(manifest.version)", level: .info)
        } catch {
            BeansLogger.shared.log("插件启动失败：\(manifest.id) \(error.localizedDescription)", level: .error)
            if let index = platforms.firstIndex(where: { $0.pluginID == manifest.id }) {
                platforms[index].runtimeError = error.localizedDescription
            }
        }
        rebuildPlatforms()
    }

    // MARK: - 安装 / 卸载 / 启停

    /// 安装 .codaplugin 数据：解包校验后落盘并启动，平台随即出现在列表里。
    @discardableResult
    func installPackage(data: Data) throws -> String {
        let staging = PluginDirectories.staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try PluginArchive.extract(data, to: staging)
        let manifestData = try Data(contentsOf: staging.appendingPathComponent("plugin.json"))
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: manifestData)
        guard manifest.id != "spotify" else {
            throw PluginError.host("unsupported", "Spotify 不加（按你的要求）")
        }
        try manifest.validate(hostVersion: nil)
        let destination = PluginDirectories.package(manifest.id)
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            runtimes[manifest.id]?.stop()
            runtimes[manifest.id] = nil
            try fm.removeItem(at: destination)
        }
        try fm.createDirectory(at: PluginDirectories.packages, withIntermediateDirectories: true)
        try fm.moveItem(at: staging, to: destination)
        manifests[manifest.id] = manifest
        rebuildPlatforms()
        Task {
            await startRuntime(manifest)
            await restoreSessions()
        }
        return manifest.name.localized
    }

    /// 卸载插件：停运行时、删包与数据、对应平台与登录入口随之消失。
    /// 内置平台本体不删（只是去掉插件那份），原生登录态不动。
    func uninstall(pluginID: String) {
        runtimes[pluginID]?.stop()
        runtimes[pluginID] = nil
        if let manifest = manifests[pluginID] {
            for source in manifest.sources where !Self.builtInIDs.contains(source.id) {
                clearAccount(for: source.id)
            }
        }
        manifests[pluginID] = nil
        let fm = FileManager.default
        try? fm.removeItem(at: PluginDirectories.package(pluginID))
        try? fm.removeItem(at: PluginDirectories.data.appendingPathComponent(pluginID, isDirectory: true))
        // 旧导入文件一并删（按包内 manifest id 匹配，文件名未必等于 id），
        // 免得下次加载又装回来。
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let dir = docs.appendingPathComponent("PlatformPlugins", isDirectory: true)
            let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.pathExtension.lowercased() == "codaplugin" {
                if file.deletingPathExtension().lastPathComponent == pluginID {
                    try? fm.removeItem(at: file)
                    continue
                }
                if let data = try? Data(contentsOf: file),
                   let entries = try? PluginArchive.centralDirectory(data),
                   let entry = entries.first(where: { $0.name == "plugin.json" || $0.name.hasSuffix("/plugin.json") }),
                   let manifestData = try? PluginArchive.contents(of: entry, in: data),
                   let manifest = try? JSONDecoder().decode(PluginManifest.self, from: manifestData),
                   manifest.id == pluginID {
                    try? fm.removeItem(at: file)
                }
            }
        }
        rebuildPlatforms()
    }

    func setEnabled(_ enabled: Bool, platformID: String) {
        var disabled = disabledIDs
        if enabled { disabled.remove(platformID) } else { disabled.insert(platformID) }
        disabledIDs = disabled
        rebuildPlatforms()
    }

    func platform(id: String) -> Platform? { platforms.first { $0.id == id } }

    // MARK: - 插件账号（登录态持久化，重启不丢）

    struct PluginAccount: Codable {
        var credentials: [String: String]
        var nickname: String
    }

    private func accountKey(_ sourceID: String) -> String { "beans.pluginAccount.\(sourceID)" }

    func account(for sourceID: String) -> PluginAccount? {
        guard let data = UserDefaults.standard.data(forKey: accountKey(sourceID)) else { return nil }
        return try? JSONDecoder().decode(PluginAccount.self, from: data)
    }

    private func saveAccount(_ account: PluginAccount, for sourceID: String) {
        if let data = try? JSONEncoder().encode(account) {
            UserDefaults.standard.set(data, forKey: accountKey(sourceID))
        }
        rebuildPlatforms()
    }

    private func clearAccount(for sourceID: String) {
        UserDefaults.standard.removeObject(forKey: accountKey(sourceID))
    }

    private func runtime(for platform: Platform) -> PluginRuntime? {
        platform.pluginID.flatMap { runtimes[$0] }
    }

    func registration(for platform: Platform) -> PluginSourceRegistration? {
        runtime(for: platform)?.sourceRegistrations[platform.id]
    }

    func hasAuth(_ platform: Platform, _ member: String) -> Bool {
        registration(for: platform)?.has("auth@1", member) ?? false
    }

    /// 启动后把已保存的插件登录态喂回插件，并刷新昵称。
    private func restoreSessions() async {
        for platform in platforms where platform.pluginID != nil {
            guard let account = account(for: platform.id),
                  let runtime = runtime(for: platform) else { continue }
            if hasAuth(platform, "restoreSession") {
                _ = try? await runtime.invoke(
                    source: platform.id, capability: "auth@1", member: "restoreSession",
                    [.object(account.credentials.mapValues { .string($0) })]
                )
            }
            if hasAuth(platform, "getProfile"),
               let value = try? await runtime.invoke(
                   source: platform.id, capability: "auth@1", member: "getProfile",
                   [.object(account.credentials.mapValues { .string($0) })]
               ),
               let nickname = value["nickname"]?.string, !nickname.isEmpty,
               nickname != account.nickname {
                saveAccount(PluginAccount(credentials: account.credentials, nickname: nickname),
                            for: platform.id)
            }
        }
    }

    // MARK: - 登录（auth@1：扫码 / 网页 / 短信，同 Coda）

    func beginLoginMarker(_ platform: Platform) {
        guard let pluginID = platform.pluginID else { return }
        let marker = BeansPluginLoginMarker(pluginID: pluginID)
        loginMarkers[pluginID] = marker
        PluginInterface.shared.register(marker)
    }

    func endLoginMarker(_ platform: Platform) {
        if let pluginID = platform.pluginID { loginMarkers[pluginID] = nil }
    }

    private func callAuth(_ platform: Platform, _ member: String,
                          _ arguments: [JSONValue] = [],
                          timeout: TimeInterval? = nil) async throws -> JSONValue {
        guard let runtime = runtime(for: platform) else { throw PluginError.notRunning }
        return try await runtime.invoke(source: platform.id, capability: "auth@1",
                                        member: member, arguments, timeout: timeout)
    }

    static func credentials(from value: JSONValue?) -> [String: String] {
        guard let object = value?.object else { return [:] }
        var result: [String: String] = [:]
        for (key, item) in object {
            if let text = item.string { result[key] = text }
        }
        return result
    }

    private func confirmLogin(_ platform: Platform, _ value: JSONValue) throws {
        let credentials = Self.credentials(from: value["credentials"])
        guard !credentials.isEmpty else {
            throw PluginError.host("script", "平台没有返回登录凭证")
        }
        let nickname = value["nickname"]?.string ?? credentials["nickname"] ?? platform.name
        saveAccount(PluginAccount(credentials: credentials, nickname: nickname), for: platform.id)
    }

    struct QRCode {
        var key: String
        var image: UIImage?
        var prompt: String
    }

    func createQR(_ platform: Platform) async throws -> QRCode {
        let channels = registration(for: platform)?.value("auth@1", "qrChannels")?.array ?? []
        let channelID = channels.first?["id"]?.string
        let value = try await callAuth(platform, "createQr",
                                       channelID.map { [.string($0)] } ?? [])
        guard let key = value["key"]?.string else {
            throw PluginError.host("script", "插件没有返回扫码 key")
        }
        var image: UIImage?
        if let base64 = value["imageBase64"]?.string, let data = Data(base64Encoded: base64) {
            image = UIImage(data: data)
        } else if let url = value["url"]?.string {
            image = Self.qrImage(url)
        }
        let prompt = value["prompt"]?.string
            ?? channels.first?["prompt"]?.string
            ?? "用\(platform.name) App 扫码并确认登录"
        return QRCode(key: key, image: image, prompt: prompt)
    }

    enum QRState { case waiting, scanned, expired, confirmed, error(String) }

    func checkQR(_ platform: Platform, key: String) async throws -> QRState {
        let value = try await callAuth(platform, "checkLogin", [.string(key)])
        switch value["status"]?.string {
        case "scanned": return .scanned
        case "expired": return .expired
        case "error": return .error(value["message"]?.string ?? "登录失败")
        case "confirmed":
            try confirmLogin(platform, value)
            return .confirmed
        default: return .waiting
        }
    }

    func cancelQR(_ platform: Platform, key: String) {
        Task { _ = try? await callAuth(platform, "cancelQr", [.string(key)]) }
    }

    func webLogin(_ platform: Platform) async throws {
        beginLoginMarker(platform)
        defer { endLoginMarker(platform) }
        let value = try await callAuth(platform, "webLogin", [.object([:])], timeout: 600)
        try confirmLogin(platform, value)
    }

    func sendSMSCode(_ platform: Platform, phone: String) async throws {
        _ = try await callAuth(platform, "sendSmsCode",
                               [.object(["phone": .string(phone), "countryCode": .string("86")])],
                               timeout: 600)
    }

    func smsLogin(_ platform: Platform, phone: String, code: String) async throws {
        beginLoginMarker(platform)
        defer { endLoginMarker(platform) }
        let value = try await callAuth(
            platform, "smsLogin",
            [.object(["phone": .string(phone), "countryCode": .string("86"), "code": .string(code)])],
            timeout: 600
        )
        try confirmLogin(platform, value)
    }

    /// 插件歌曲 -> Beans Song。酷我/咪咕 id 是数字、Beans 原生取流认，
    /// 直接用原 id+来源；Apple Music 等受 DRM/无原生取流的用负数 id，
    /// 靠播放器跨平台匹配在其它平台找同一首播（build42/44 已接）。
    static func pluginSong(_ item: JSONValue, platformID: String) -> Song? {
        guard let title = item["title"]?.string, !title.isEmpty else { return nil }
        let artists = (item["artists"]?.array ?? [])
            .compactMap { $0["name"]?.string ?? $0.string }
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
        let album = item["album"]?["name"]?.string ?? item["album"]?.string ?? ""
        let cover = (item["coverUrl"]?.string ?? item["coverURL"]?.string)
            .flatMap(URL.init(string:))
        let duration = (item["durationMs"]?.double ?? 0) / 1000
        let rawID = item["id"]?.string ?? ""
        if platformID == "kuwo" || platformID == "migu",
           let number = Int(rawID), number > 0 {
            return Song(id: number, name: title, artists: artists, album: album,
                        coverURL: cover, duration: duration,
                        source: platformID == "kuwo" ? .kuwo : .migu)
        }
        var hash = 5381
        for byte in (platformID + rawID + title).utf8 {
            hash = ((hash << 5) &+ hash) &+ Int(byte)
        }
        return Song(id: -abs(hash % 2_000_000_000) - 1, name: title,
                    artists: artists, album: album, coverURL: cover,
                    duration: duration, source: .netease)
    }

    /// 插件平台推荐歌曲（recommendations@1，如 Apple Music 首页卡）。
    func recommendedSongs(platformID: String) async -> [Song] {
        guard let platform = platform(id: platformID),
              platform.enabled,
              registration(for: platform)?.has("recommendations@1", "getRecommendedSongs") == true,
              let runtime = runtime(for: platform),
              let value = try? await runtime.invoke(
                source: platform.id, capability: "recommendations@1",
                member: "getRecommendedSongs", []
              ),
              let items = value.array
        else { return [] }
        return items.compactMap { Self.pluginSong($0, platformID: platformID) }
    }

    /// 任意插件平台的漫游歌曲：装了哪个平台，首页大卡点开就播哪个。
    /// 优先 recommendations@1，没有就用它首页栏目里的歌曲，
    /// 再没有就用栏目歌单里的歌；咪咕另有原生目录搜索兜底。
    func roamingSongs(platformID: String) async -> [Song] {
        await ensureReady()
        let recommended = await recommendedSongs(platformID: platformID)
        if !recommended.isEmpty { return recommended }
        let shelves = await homeShelves(onlyPlatformID: platformID)
        for shelf in shelves where !shelf.songs.isEmpty {
            return shelf.songs
        }
        for shelf in shelves {
            for playlist in shelf.playlists {
                let songs = await pluginPlaylistSongs(playlist)
                if !songs.isEmpty { return songs }
            }
        }
        if platformID == "migu" {
            return (try? await AdditionalCatalogSearchAPI.searchMigu(
                keyword: "热门", limit: 30)) ?? []
        }
        return []
    }

    // MARK: - 插件首页栏目（coda.home@1，同 Coda 首页货架）

    struct PluginHomePlaylist: Identifiable {
        let platformID: String
        let title: String
        let coverURL: URL?
        let trackCount: Int
        /// 原始插件条目，点开时原样交回 catalog@1.getPlaylistDetail。
        let item: JSONValue
        var id: String { "\(platformID)-\(item["id"]?.string ?? title)" }
    }

    struct PluginHomeShelf: Identifiable {
        let platformID: String
        let platformName: String
        let title: String
        var songs: [Song] = []
        var playlists: [PluginHomePlaylist] = []
        var id: String { "\(platformID)-\(title)" }
    }

    /// 已装插件平台的首页栏目：按插件声明的 blocks（slot/标题/布局）
    /// 调 getHomeFeed。Beans 原生已供栏目的平台（网易/QQ/酷狗/汽水/
    /// 波点/B站）跳过免重复；酷我原生只有搜索，栏目靠插件供；
    /// Apple Music/咪咕等新装平台自动出栏目。Spotify 不加。
    func homeShelves(onlyPlatformID: String? = nil) async -> [PluginHomeShelf] {
        await ensureReady()
        let nativeCovered: Set<String> = ["netease", "qq", "kugou", "qishui", "bodian", "bilibili"]
        var shelves: [PluginHomeShelf] = []
        for platform in platforms
        where platform.enabled && platform.pluginID != nil
            && !nativeCovered.contains(platform.id) && platform.id != "spotify"
            && (onlyPlatformID == nil || onlyPlatformID == platform.id) {
            var platformShelves: [PluginHomeShelf] = []
            if let registration = registration(for: platform),
               registration.has("coda.home@1", "getHomeFeed"),
               let runtime = runtime(for: platform),
               let feed = try? await runtime.invoke(
                source: platform.id, capability: "coda.home@1",
                member: "getHomeFeed", []),
               let feedObject = feed.object {
                let blocks = registration.value("coda.home@1", "blocks")?.array ?? []
                // 声明顺序优先；没声明 blocks 的按 feed 键名兜底出栏。
                var ordered: [(slot: String, title: String, layout: String)] =
                    blocks.compactMap { block in
                        guard let slot = block["slot"]?.string,
                              let title = block["title"]?.string else { return nil }
                        return (slot, title, block["layout"]?.string ?? "playlists")
                    }
                if ordered.isEmpty {
                    ordered = feedObject.keys.sorted().map { ($0, $0, "songs") }
                }
                for block in ordered where block.slot != "radios" {
                    guard let items = feedObject[block.slot]?.array, !items.isEmpty
                    else { continue }
                    var shelf = PluginHomeShelf(platformID: platform.id,
                                                platformName: platform.shortName,
                                                title: block.title)
                    if block.layout == "songs" {
                        shelf.songs = items.compactMap {
                            Self.pluginSong($0, platformID: platform.id)
                        }
                    } else {
                        shelf.playlists = items.compactMap { item in
                            let title = item["title"]?.string ?? item["name"]?.string ?? ""
                            guard !title.isEmpty else { return nil }
                            return PluginHomePlaylist(
                                platformID: platform.id, title: title,
                                coverURL: (item["coverUrl"]?.string
                                           ?? item["coverURL"]?.string)
                                    .flatMap(URL.init(string:)),
                                trackCount: item["trackCount"]?.int ?? 0,
                                item: item)
                        }
                    }
                    if !shelf.songs.isEmpty || !shelf.playlists.isEmpty {
                        platformShelves.append(shelf)
                    }
                }
            }
            // 插件没供首页栏目（或拉不到）时，用它的推荐歌曲补一栏，
            // 不让装了的平台在首页下面整块缺席（Apple Music/咪咕，
            // 2026-12-21 用户反馈「首页下面没补齐」）。
            if platformShelves.isEmpty {
                var songs = await recommendedSongs(platformID: platform.id)
                if songs.isEmpty, platform.id == "migu" {
                    songs = (try? await AdditionalCatalogSearchAPI.searchMigu(
                        keyword: "热门", limit: 30)) ?? []
                }
                if !songs.isEmpty {
                    platformShelves.append(PluginHomeShelf(
                        platformID: platform.id,
                        platformName: platform.shortName,
                        title: "为你推荐", songs: songs))
                }
            }
            shelves += platformShelves
        }
        return shelves
    }

    /// 点开插件歌单取歌（catalog@1.getPlaylistDetail）。
    func pluginPlaylistSongs(_ playlist: PluginHomePlaylist) async -> [Song] {
        guard let platform = platform(id: playlist.platformID),
              registration(for: platform)?.has("catalog@1", "getPlaylistDetail") == true,
              let runtime = runtime(for: platform),
              let value = try? await runtime.invoke(
                source: platform.id, capability: "catalog@1",
                member: "getPlaylistDetail", [playlist.item])
        else { return [] }
        let items = value["songs"]?.array ?? value["items"]?.array ?? value.array ?? []
        return items.compactMap { Self.pluginSong($0, platformID: playlist.platformID) }
    }

    func logout(_ platform: Platform) async {
        if hasAuth(platform, "logout") {
            _ = try? await callAuth(platform, "logout")
        }
        clearAccount(for: platform.id)
        rebuildPlatforms()
    }

    private static func qrImage(_ text: String) -> UIImage? {
        let filter = CIFilter(name: "CIQRCodeGenerator")
        filter?.setValue(Data(text.utf8), forKey: "inputMessage")
        filter?.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter?.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
