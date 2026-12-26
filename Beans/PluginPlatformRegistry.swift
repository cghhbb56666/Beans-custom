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
    /// build48 方案1（用户两次回「1」拍板）：内置平台全删，
    /// 平台只来自已安装插件，没装插件就没有这个平台。
    static let builtInPlatforms: [(id: String, name: String, short: String)] = []
    static var builtInIDs: Set<String> { Set(builtInPlatforms.map(\.id)) }

    @Published private(set) var platforms: [Platform] = []
    nonisolated(unsafe) static var installedEnabledIDs: Set<String> = []
    @Published private(set) var loaded = false
    /// build51：插件源里有更高版本的已装插件个数，>0 时
    /// 「我的 → 插件」入口与插件页「插件源」行亮红点。
    @Published private(set) var pluginUpdateCount = 0
    private var updateCheckTask: Task<Void, Never>?

    private var runtimes: [String: PluginRuntime] = [:]
    /// 首页栏目缓存（10 分钟）：每日/漫游点开时不用再调一次
    /// getHomeFeed 现拉（2026-12-22 用户反馈每日好卡、Coda
    /// 一点就开）。首页全量拉栏目时顺带按平台填好。
    private var homeShelvesCache: [String: (fetchedAt: Date, shelves: [PluginHomeShelf])] = [:]
    /// build68：插件取流地址缓存（6 分钟）+ 在途合并。切歌卡的主因
    /// 是每切一首都现调插件 getAudioSource（慢时十几秒）；当前歌
    /// 开播后预取下一首地址进缓存，切过去直接命中、不用等。
    private var playbackURLCache: [String: (url: URL, at: Date)] = [:]
    private var playbackURLInFlight: [String: Task<URL?, Never>] = [:]
    /// build77续：等在途取流的人数。切歌/看门狗取消外层任务时，
    /// 内层取流任务是独立 Task、不会自动停，还在后台逐档试、
    /// 占插件队列拖慢当前首。没人等了就真取消它；还有人等
    /// （如预取取消但用户正切到这首）就不取消。
    private var playbackURLWaiters: [String: Int] = [:]
    private var playbackURLInFlightToken: [String: UUID] = [:]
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
        // build77续：各插件运行时并行启动。此前逐个 await 启动，
        // 装了八九个插件时 ensureReady 要等它们一个个起完，
        // 首页栏目和点歌取流全被挡在后面。
        let toStart = installed.values.filter { runtimes[$0.id] == nil }
        await withTaskGroup(of: Void.self) { group in
            for manifest in toStart {
                group.addTask { await self.startRuntime(manifest) }
            }
        }
        rebuildPlatforms()
        await restoreSessions()
        checkPluginUpdates()
    }

    /// build51：后台拉一次插件源，数已装插件里源版本更高的个数，
    /// 给入口红点用。拉不到就保持原数，不弹任何提示。
    /// 同一时间只跑一个检查，重复调用直接忽略。
    func checkPluginUpdates() {
        guard updateCheckTask == nil else { return }
        let installedVersions = Dictionary(
            uniqueKeysWithValues: manifests.values.map { ($0.id, $0.version) })
        guard !installedVersions.isEmpty else {
            pluginUpdateCount = 0
            return
        }
        let sourceText = UserDefaults.standard.string(forKey: "beans.platformPluginSourceURL")
            ?? "https://raw.githubusercontent.com/GJY1026/coda-plugins/main/index.json"
        guard let url = URL(string: sourceText.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.hasPrefix("http") == true else { return }
        updateCheckTask = Task { @MainActor [weak self] in
            defer { self?.updateCheckTask = nil }
            guard let entries = try? await PlatformPluginStore.fetchSourceEntries(from: url)
            else { return }
            var count = 0
            for entry in entries {
                guard let installed = installedVersions[entry.id],
                      let current = SemanticVersion(installed),
                      let latest = SemanticVersion(entry.version),
                      latest > current else { continue }
                count += 1
            }
            self?.pluginUpdateCount = count
            BeansLogger.shared.log("插件更新检查：\(count) 个可更新", level: .info)
        }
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
        for manifest in manifests.values.sorted(by: { $0.id < $1.id }) {
            for source in manifest.sources where source.id != "spotify" {
                let ready = runtimes[manifest.id]?.sourceRegistrations[source.id] != nil
                byID[source.id] = Platform(
                    id: source.id, name: source.name.localized,
                    shortName: source.shortName?.localized ?? source.name.localized,
                    isBuiltIn: false,
                    pluginID: manifest.id, pluginVersion: manifest.version,
                    enabled: !disabledIDs.contains(source.id),
                    runtimeReady: ready, runtimeError: nil,
                    pluginNickname: account(for: source.id)?.nickname
                )
            }
        }
        platforms = byID.values.sorted { $0.name < $1.name }
        Self.installedEnabledIDs = Set(platforms.filter(\.enabled).map(\.id))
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
            for source in manifest.sources {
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
        if let account = try? JSONDecoder().decode(PluginAccount.self, from: data) {
            return account
        }
        // build76：旧存档 credentials 里混有数字/布尔、或 nickname
        // 缺失时严格解码整份失败，账号页明明登录过、漫游却查不到
        // 账号报未登入。容错解析：标量一律转字符串，昵称缺失用占位。
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        var credentials: [String: String] = [:]
        if let dict = raw["credentials"] as? [String: Any] {
            for (key, value) in dict {
                switch value {
                case let text as String: credentials[key] = text
                case let number as NSNumber: credentials[key] = number.stringValue
                default: break
                }
            }
        }
        let nickname = (raw["nickname"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "已登录"
        guard !credentials.isEmpty else { return nil }
        return PluginAccount(credentials: credentials, nickname: nickname)
    }

    /// 装了该平台插件（不管宿主账号记录在不在）。插件自己可能
    /// 在私有存储里持有登录态，漫游/每日应走插件通道试，
    /// 不能只凭宿主账号记录报未登入（build76）。
    func hasInstalledPlugin(_ platformID: String) -> Bool {
        platform(id: platformID)?.pluginID != nil
    }

    /// build74：多平台未登录一起修。插件是登录入口，但首页漫游/
    /// 每日/聚合大卡走各平台原生登录态，两边不通就会误报未登录。
    /// 插件登录/恢复时把凭证同步进原生：酷狗/QQ/汽水/波点直接
    /// 导入，网易云导入 MUSIC_U 后拉账号资料。同步不上的平台
    /// 点卡时走插件通道兜底（DiscoverView），不报未登录。
    static func syncNativeLogin(platformID: String,
                                credentials: [String: String],
                                nickname: String?) {
        switch platformID {
        case "kugou":
            KugouMusicAuth.shared.importPluginCredentials(credentials)
        case "qq":
            QQMusicAuth.shared.importPluginCredentials(credentials, nickname: nickname)
        case "qishui":
            QishuiMusicAPI.shared.importPluginCredentials(credentials)
        case "bodian":
            BodianMusicAPI.shared.importPluginCredentials(credentials)
        case "netease":
            var cookies: [String: String] = [:]
            if let cookie = credentials["cookie"] ?? credentials["cookies"] {
                for pair in cookie.split(separator: ";") {
                    let parts = pair.split(separator: "=", maxSplits: 1)
                    if parts.count == 2 {
                        cookies[String(parts[0]).trimmingCharacters(in: .whitespaces)] =
                            String(parts[1]).trimmingCharacters(in: .whitespaces)
                    }
                }
            }
            for key in ["MUSIC_U", "__csrf", "MUSIC_A", "MUSIC_SNS"] {
                if let value = credentials[key], !value.isEmpty { cookies[key] = value }
            }
            guard !(cookies["MUSIC_U"] ?? "").isEmpty else { return }
            NetEaseAPI.shared.importWebCookies(cookies)
            if !AuthStore.shared.isLoggedIn {
                Task { @MainActor in try? await AuthStore.shared.finishLogin() }
            }
        default:
            break
        }
    }

    /// 点卡前同步单个平台（插件刚登录/恢复还没跑完时兜底）。
    func syncNativeLogin(platformID: String) {
        guard let account = account(for: platformID) else { return }
        Self.syncNativeLogin(platformID: platformID,
                             credentials: account.credentials,
                             nickname: account.nickname)
    }

    /// 首页加载前把所有已登录插件平台同步一遍。
    func syncAllNativeLogins() {
        for platform in platforms where platform.pluginID != nil {
            syncNativeLogin(platformID: platform.id)
        }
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
    /// build76：宿主账号记录缺失/不全时也向插件问 getProfile——
    /// 插件私有存储里可能还持有登录态（账号页显示已登录、漫游
    /// 却报未登入就是这么来的）。问到资料就回填账号记录并同步
    /// 原生登录态，不用用户重新登录。
    private func restoreSessions() async {
        // build77：此前各平台串行 restoreSession+getProfile，每个
        // invoke 默认等 20 秒，ensureReady 又挡在首页栏目和插件
        // 取流前面——打开软件卡片半天不出来、点歌一直转圈超时
        // 跳跨平台，就是被这里拖住。现在各平台并行喂登录态
        // （8 秒封顶），getProfile 回填挪后台不挡取流和首页。
        let targets = platforms.filter { $0.pluginID != nil }
        await withTaskGroup(of: Void.self) { group in
            for platform in targets {
                group.addTask { await self.restoreSession(platform) }
            }
        }
    }

    private func restoreSession(_ platform: Platform) async {
        guard let runtime = runtime(for: platform) else { return }
        let saved = account(for: platform.id)
        if let saved {
            Self.syncNativeLogin(platformID: platform.id,
                                 credentials: saved.credentials,
                                 nickname: saved.nickname)
            if hasAuth(platform, "restoreSession") {
                _ = try? await runtime.invoke(
                    source: platform.id, capability: "auth@1", member: "restoreSession",
                    [.object(saved.credentials.mapValues { .string($0) })],
                    timeout: 8
                )
            }
        }
        // getProfile 只是回填昵称/账号记录，不挡 ensureReady。
        Task { [weak self] in
            await self?.refreshProfile(platform, saved: saved)
        }
    }

    private func refreshProfile(_ platform: Platform, saved: PluginAccount?) async {
        guard let runtime = runtime(for: platform),
              hasAuth(platform, "getProfile"),
              let value = try? await runtime.invoke(
                  source: platform.id, capability: "auth@1", member: "getProfile",
                  [.object((saved?.credentials ?? [:]).mapValues { .string($0) })],
                  timeout: 8
              ) else { return }
        let nickname = value["nickname"]?.string
        let profileID = value["userId"]?.string ?? value["userid"]?.string
            ?? value["uin"]?.string ?? value["id"]?.string
        guard (nickname?.isEmpty == false) || (profileID?.isEmpty == false)
        else { return }
        var credentials = saved?.credentials ?? [:]
        if let profileID, !profileID.isEmpty, profileID != "0" {
            if (credentials["userid"] ?? "").isEmpty { credentials["userid"] = profileID }
            if (credentials["uin"] ?? "").isEmpty { credentials["uin"] = profileID }
        }
        let nextNickname = (nickname?.isEmpty == false ? nickname : nil)
            ?? saved?.nickname ?? platform.name
        if saved == nil || credentials != saved?.credentials
            || nextNickname != saved?.nickname {
            saveAccount(PluginAccount(credentials: credentials,
                                      nickname: nextNickname),
                        for: platform.id)
        }
        Self.syncNativeLogin(platformID: platform.id,
                             credentials: credentials,
                             nickname: nextNickname)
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
        Self.syncNativeLogin(platformID: platform.id,
                             credentials: credentials, nickname: nickname)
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
    /// 插件歌曲原始条目（播放时交回插件 getAudioSource 取流）。
    // build75：此表会被取流后台任务读、首页拉歌时写，此前是无锁
    // 全局字典并发读写，点歌时正好撞上首页刷新会闪退；且只增不减，
    // 拉过的插件歌全攒在内存里。改加锁访问 + 限容。
    private nonisolated(unsafe) static var pluginSongItemsStorage: [String: (platformID: String, item: JSONValue)] = [:]
    private nonisolated(unsafe) static let pluginSongItemsLock = NSLock()

    nonisolated static func pluginSongItem(forKey key: String) -> (platformID: String, item: JSONValue)? {
        pluginSongItemsLock.lock()
        defer { pluginSongItemsLock.unlock() }
        return pluginSongItemsStorage[key]
    }

    nonisolated static func storePluginSongItem(_ value: (platformID: String, item: JSONValue), forKey key: String) {
        pluginSongItemsLock.lock()
        if pluginSongItemsStorage.count > 6000, pluginSongItemsStorage[key] == nil {
            // 限容：清掉一半旧条目，当前队列的歌即使被清也能走原生/跨平台兜底。
            for oldKey in Array(pluginSongItemsStorage.keys.prefix(3000)) {
                pluginSongItemsStorage.removeValue(forKey: oldKey)
            }
        }
        pluginSongItemsStorage[key] = value
        pluginSongItemsLock.unlock()
    }

    static func pluginSong(_ item: JSONValue, platformID: String) -> Song? {
        guard let title = item["title"]?.string, !title.isEmpty else { return nil }
        let artists = (item["artists"]?.array ?? [])
            .compactMap { $0["name"]?.string ?? $0.string }
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
        let album = item["album"]?["name"]?.string ?? item["album"]?.string ?? ""
        // 汽水插件封面常缺模板后缀，直接请求会失败成灰卡，
        // 走原生汽水的地址补全（2026-12-21）。
        let coverText = item["coverUrl"]?.string ?? item["coverURL"]?.string
        let cover = (platformID == "qishui"
            ? coverText.map { QishuiMusicAPI.imageURL($0) }
            : coverText)
            .flatMap { $0.isEmpty ? nil : URL(string: $0) }
        let duration = (item["durationMs"]?.double ?? 0) / 1000
        let rawID = item["id"]?.string ?? ""
        let source = SongSource(rawValue: platformID)
        var hash = 5381
        for byte in (platformID + rawID + title).utf8 {
            hash = ((hash << 5) &+ hash) &+ Int(byte)
        }
        // Apple Music 等无原生来源的平台 id 也是纯数字，但那不是
        // 网易云 id：此前照单全收成正数 id + .netease，播放时拿
        // Apple 的 id 去网易云取流必然失败（2026-12-21 用户反馈
        // Apple Music 不能正常播放）。只有原生认得的平台才用原
        // 数字 id，其余一律负数占位，走跨平台同名匹配。
        let numericID = source == nil ? nil : Int(rawID).flatMap { $0 > 0 ? $0 : nil }
        let song = Song(
            id: numericID ?? (-abs(hash % 2_000_000_000) - 1),
            name: title, artists: artists, album: album,
            coverURL: cover, duration: duration,
            source: source ?? .netease,
            qqMid: platformID == "qq" ? rawID : nil,
            kugouHash: platformID == "kugou" ? (item["hash"]?.string ?? rawID) : nil,
            miguCopyrightId: platformID == "migu"
                ? (item["copyrightId"]?.string ?? (rawID.isEmpty ? nil : rawID)) : nil,
            qishuiID: platformID == "qishui" ? rawID : nil,
            bilibiliID: platformID == "bilibili" ? rawID : nil,
            bodianID: platformID == "bodian" ? rawID : nil
        )
        storePluginSongItem((platformID, item), forKey: song.identityKey)
        return song
    }

    /// 插件取流（playback.audio@1.getAudioSource，最高档优先）。
    /// 插件拿不到时返回 nil，播放器再走原有兜底匹配。
    func pluginPlaybackURL(for song: Song, retryAfterCancel: Bool = true) async -> URL? {
        // build76：此前硬拦 Apple Music 插件取流、逼它跨平台
        // 匹配别家同名歌，原生登录态一不通就一路失败跳到酷狗
        // （用户反馈 Apple 直接跳酷狗；Coda 里正常正是走插件
        // getAudioSource）。现在 Apple 也先走插件最高档取流，
        // 插件明确不用试听片段；拿不到再由播放器跨平台兜底。
        // build70：取流前先等插件运行时启动+登录态恢复完成。此前刚打开
        // App / 插件刚重启时就点歌（或预取下一首），插件里还没喂回
        // 登录态，按匿名取流，VIP 歌整批播不了还误报登录过期——
        // 账号页明明是登录状态。
        await ensureReady()
        guard let entry = Self.pluginSongItem(forKey: song.identityKey),
              let platform = platform(id: entry.platformID), platform.enabled,
              registration(for: platform)?.has("playback.audio@1", "getAudioSource") == true,
              let runtime = runtime(for: platform)
        else { return nil }
        let declared = (registration(for: platform)?
            .value("playback.audio@1", "qualities")?.array ?? [])
            .compactMap(\.string)
        let order = ["master", "atmos_plus", "atmos", "hires", "lossless",
                     "flac24bit", "flac", "exhigh", "high", "320k", "standard", "128k"]
        // build77：此前只试声明里最高一档，这首歌没那一档插件就
        // 报错、整首跳跨平台兜底，还经常只拿到标准音质。现在
        // 同平台内从高到低逐档试（最多四档），拿得到的最高档
        // 先播；全部拿不到才跨平台。不降能拿到的音质。
        let declaredLevels = order.filter { declared.contains($0) }
        let levels = declaredLevels.isEmpty ? ["master"] : Array(declaredLevels.prefix(4))
        let cacheKey = song.identityKey
        if let cached = playbackURLCache[cacheKey],
           Date().timeIntervalSince(cached.at) < 360 {
            return cached.url
        }
        if let inFlight = playbackURLInFlight[cacheKey], !inFlight.isCancelled {
            let url = await awaitPlaybackTask(inFlight, cacheKey: cacheKey)
            // 在途任务被别人取消了、自己没被取消：重新取一次，
            // 别把取消误报成这首歌播不了、跳跨平台标准音质。
            if url == nil, inFlight.isCancelled, retryAfterCancel,
               !Task.isCancelled {
                return await pluginPlaybackURL(for: song, retryAfterCancel: false)
            }
            return url
        }
        let savedCredentials = account(for: platform.id)?.credentials
        let canRestore = hasAuth(platform, "restoreSession")
        let task = Task<URL?, Never> { [weak self] in
            func attempt(_ level: String, timeout: TimeInterval) async -> (url: URL?, error: PluginError?) {
                do {
                    let value = try await runtime.invoke(
                        source: platform.id, capability: "playback.audio@1",
                        member: "getAudioSource", [entry.item, .string(level)],
                        timeout: timeout)
                    let text = value["url"]?.string ?? value["address"]?.string
                        ?? value["audioUrl"]?.string ?? value["streamUrl"]?.string
                        ?? value.string
                    guard let text, let url = URL(string: text),
                          url.scheme?.hasPrefix("http") == true else {
                        return (nil, PluginError.host("no-stream", "插件没有返回播放地址"))
                    }
                    return (url, nil)
                } catch {
                    return (nil, error as? PluginError
                        ?? PluginError.host("script", error.localizedDescription))
                }
            }
            var result: (url: URL?, error: PluginError?) = (nil, nil)
            var usedLevel = levels[0]
            var didRestore = false
            for (index, level) in levels.enumerated() {
                if Task.isCancelled { break }
                usedLevel = level
                // 首档最多等 10 秒（build78：此前 15 秒，插件卡住
                // 时用户转圈太久；超时说明插件本身卡住，尽快兜底，
                // 档位选择不变、不降能拿到的音质）。
                result = await attempt(level, timeout: index == 0 ? 10 : 8)
                if result.url != nil { break }
                // 超时/取消说明插件本身卡住，再逐档试只会更久转圈。
                if result.error?.code == "timeout" || result.error?.code == "cancelled" {
                    break
                }
                if !didRestore, let savedCredentials, !savedCredentials.isEmpty,
                   canRestore, let error = result.error {
                    // build70：像登录/权限问题时，把保存的登录态重新喂给
                    // 插件再试一次（插件重启后 session 丢失、宿主恢复
                    // 时机没赶上都会这样），别直接判定播不了。
                    let hint = (error.code + " " + error.message).lowercased()
                    let looksLikeAuth = ["auth", "login", "登录", "登入", "权限",
                                         "no-stream", "会员"].contains { hint.contains($0) }
                    if looksLikeAuth {
                        didRestore = true
                        BeansLogger.shared.log(
                            "插件取流失败像登录问题，恢复登录态重试：\(platform.id) \(song.name)｜\(error.code) \(error.message)",
                            level: .warn)
                        _ = try? await runtime.invoke(
                            source: platform.id, capability: "auth@1",
                            member: "restoreSession",
                            [.object(savedCredentials.mapValues { .string($0) })],
                            timeout: 8)
                        result = await attempt(level, timeout: 10)
                        if result.url != nil { break }
                        if result.error?.code == "timeout" { break }
                    }
                }
            }
            guard let url = result.url else {
                if let error = result.error {
                    BeansLogger.shared.log(
                        "插件取流失败：\(platform.id) \(song.name)｜\(error.code) \(error.message)",
                        level: .warn)
                }
                return nil
            }
            BeansLogger.shared.log("插件取流：\(platform.id) \(usedLevel) \(song.name)", level: .info)
            await MainActor.run {
                self?.playbackURLCache[cacheKey] = (url, Date())
            }
            return url
        }
        let token = UUID()
        playbackURLInFlight[cacheKey] = task
        playbackURLInFlightToken[cacheKey] = token
        let url = await awaitPlaybackTask(task, cacheKey: cacheKey)
        if playbackURLInFlightToken[cacheKey] == token {
            playbackURLInFlight.removeValue(forKey: cacheKey)
            playbackURLInFlightToken.removeValue(forKey: cacheKey)
        }
        if url == nil, task.isCancelled, retryAfterCancel,
           !Task.isCancelled {
            return await pluginPlaybackURL(for: song, retryAfterCancel: false)
        }
        return url
    }

    /// 等在途取流；等待者被取消（切歌/看门狗/预取作废）且没
    /// 别人再等这首时，把内层取流任务一并取消，不让它在后台
    /// 继续逐档试、占插件队列。还有等待者则不动它。
    private func awaitPlaybackTask(
        _ task: Task<URL?, Never>, cacheKey: String
    ) async -> URL? {
        playbackURLWaiters[cacheKey, default: 0] += 1
        // 计数只在 MainActor 上增减，flag 保证每个等待者只减一次：
        // 取消先到就由取消处理减、减到 0 真取消内层任务；正常
        // 返回先到就由返回路径减，迟到的取消处理直接跳过。
        let counted = PlaybackWaiterFlag()
        let url = await withTaskCancellationHandler {
            await task.value
        } onCancel: { [weak self] in
            Task { @MainActor in
                guard let self, !counted.done else { return }
                counted.done = true
                self.playbackURLWaiters[cacheKey, default: 1] -= 1
                if (self.playbackURLWaiters[cacheKey] ?? 0) <= 0 {
                    self.playbackURLWaiters.removeValue(forKey: cacheKey)
                    task.cancel()
                }
            }
        }
        if !counted.done {
            counted.done = true
            playbackURLWaiters[cacheKey, default: 1] -= 1
            if (playbackURLWaiters[cacheKey] ?? 0) <= 0 {
                playbackURLWaiters.removeValue(forKey: cacheKey)
            }
        }
        return url
    }

    private final class PlaybackWaiterFlag {
        var done = false
    }

    /// build68：播放失败时清掉该歌缓存地址，下次重取新地址，
    /// 不拿过期/失效地址反复重试。
    func invalidatePlaybackURLCache(for song: Song) {
        playbackURLCache.removeValue(forKey: song.identityKey)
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

    /// 插件平台每日推荐：和漫游必须不是一回事（2026-12-21 用户
    /// 反馈咪咕每日和漫游点了是一个效果——此前两张卡都调
    /// roamingSongs 直接播放）。漫游=推荐流点开直放；每日=
    /// 当天固定的一组歌，进列表页自己挑。取数顺序：栏目里带
    /// 「每日/日推」的先用；其次按日期轮换栏目歌单；再其次用
    /// 漫游之外的栏目歌曲；咪咕原生按星期轮换关键词补齐。
    /// 2026-12-22 用户反馈咪咕/Apple 每日全是英文歌：此前按
    /// 日期轮换到的正好是欧美/英文歌单。每日优先华语——歌单
    /// 标题带华语/中文/国语的排前面，取回的歌里华语不够一半
    /// 就换下一组；实在没有华语组才用原结果兜底，不空着。
    func dailySongs(platformID: String) async -> [Song] {
        await ensureReady()
        let shelves = await homeShelves(onlyPlatformID: platformID)
        let daySeed = Calendar.current.ordinality(of: .day, in: .year, for: Date()) ?? 0
        func dedup(_ songs: [Song]) -> [Song] {
            var seen = Set<String>()
            return songs.filter { seen.insert($0.identityKey).inserted }
        }
        func isChinese(_ song: Song) -> Bool {
            (song.name + song.artists).unicodeScalars.contains {
                (0x4E00...0x9FFF).contains(Int($0.value))
            }
        }
        /// 华语优先的一组歌：华语歌够 10 首就只留华语；
        /// 华语过半整组可用；否则返回 nil 让调用方换一组。
        func chinesePreferred(_ songs: [Song]) -> [Song]? {
            let unique = dedup(songs)
            let chinese = unique.filter(isChinese)
            if chinese.count >= 10 { return chinese }
            if unique.count >= 10, chinese.count * 2 >= unique.count {
                return unique
            }
            return nil
        }
        var fallback: [Song] = []
        func noteFallback(_ songs: [Song]) {
            if fallback.isEmpty, !songs.isEmpty { fallback = dedup(songs) }
        }
        for shelf in shelves
        where shelf.title.contains("每日") || shelf.title.contains("日推")
            || shelf.title.lowercased().contains("daily") {
            if let preferred = chinesePreferred(shelf.songs) {
                return preferred
            }
            noteFallback(shelf.songs)
            for playlist in shelf.playlists {
                let songs = await pluginPlaylistSongs(playlist)
                if let preferred = chinesePreferred(songs) {
                    return preferred
                }
                noteFallback(songs)
            }
        }
        // 歌单按标题打分：华语/中文/国语/热歌靠前，欧美/英文靠后；
        // 同分保持栏目原顺序。再按日期在前几组里轮换，同一天
        // 点开是同一组，明天换一组。
        func playlistScore(_ title: String) -> Int {
            var score = 0
            for word in ["华语", "中文", "国语", "华人"] where title.contains(word) {
                score += 4
            }
            for word in ["热歌", "新歌", "流行", "经典", "情歌", "每日", "推荐"]
            where title.contains(word) {
                score += 1
            }
            for word in ["欧美", "英文", "英语", "外语", "西洋", "摇滚", "金属"]
            where title.contains(word) {
                score -= 4
            }
            return score
        }
        let playlists = shelves.flatMap(\.playlists)
            .enumerated()
            .sorted {
                let left = playlistScore($0.element.title)
                let right = playlistScore($1.element.title)
                return left == right ? $0.offset < $1.offset : left > right
            }
            .map { $0.element }
        if !playlists.isEmpty {
            // 候选歌单并行拉，不再一个个等（每日卡顿主因之一）。
            let window = min(playlists.count, 8)
            let candidates = (0..<window).map {
                playlists[(daySeed + $0) % window]
            }
            var fetched: [Int: [Song]] = [:]
            await withTaskGroup(of: (Int, [Song]).self) { group in
                for (index, playlist) in candidates.enumerated() {
                    group.addTask { [self] in
                        (index, await pluginPlaylistSongs(playlist))
                    }
                }
                for await (index, songs) in group {
                    fetched[index] = songs
                }
            }
            for index in candidates.indices {
                let songs = fetched[index] ?? []
                if let preferred = chinesePreferred(songs) {
                    return preferred
                }
                noteFallback(songs)
            }
        }
        let shelfSongs = dedup(shelves.flatMap(\.songs))
        if let preferred = chinesePreferred(shelfSongs) { return preferred }
        noteFallback(shelfSongs)
        if platformID == "migu" {
            let keywords = ["新歌", "热歌", "流行", "经典", "民谣", "摇滚", "情歌"]
            let keyword = keywords[daySeed % keywords.count]
            let songs = (try? await AdditionalCatalogSearchAPI.searchMigu(
                keyword: keyword, limit: 30)) ?? []
            if let preferred = chinesePreferred(songs) { return preferred }
            noteFallback(songs)
        }
        let recommended = await recommendedSongs(platformID: platformID)
        if let preferred = chinesePreferred(recommended) { return preferred }
        noteFallback(recommended)
        return fallback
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
        if let onlyPlatformID,
           let cached = homeShelvesCache[onlyPlatformID],
           Date().timeIntervalSince(cached.fetchedAt) < 600,
           !cached.shelves.isEmpty {
            return cached.shelves
        }
        // build77：各平台栏目并行拉。此前串行 await 每个插件的
        // getHomeFeed，全部拉完首页才显示，慢的一个平台拖住
        // 所有卡片（打开软件卡片图半天才出来）。结果仍按平台
        // 原顺序拼，卡片顺序不变。
        let targets = platforms.filter {
            $0.enabled && $0.pluginID != nil && $0.id != "spotify"
                && (onlyPlatformID == nil || onlyPlatformID == $0.id)
        }
        var byIndex: [Int: [PluginHomeShelf]] = [:]
        await withTaskGroup(of: (Int, [PluginHomeShelf]).self) { group in
            for (index, platform) in targets.enumerated() {
                group.addTask {
                    (index, await self.homeShelves(for: platform))
                }
            }
            for await (index, platformShelves) in group {
                byIndex[index] = platformShelves
            }
        }
        let shelves = targets.indices.flatMap { byIndex[$0] ?? [] }
        if let onlyPlatformID {
            if !shelves.isEmpty {
                homeShelvesCache[onlyPlatformID] = (Date(), shelves)
            }
        } else {
            for platformID in Set(shelves.map(\.platformID)) {
                homeShelvesCache[platformID] = (
                    Date(), shelves.filter { $0.platformID == platformID })
            }
        }
        return shelves
    }

    private func homeShelves(for platform: Platform) async -> [PluginHomeShelf] {
            var platformShelves: [PluginHomeShelf] = []
            if let registration = registration(for: platform),
               registration.has("coda.home@1", "getHomeFeed"),
               let runtime = runtime(for: platform),
               let feed = try? await runtime.invoke(
                source: platform.id, capability: "coda.home@1",
                member: "getHomeFeed", [], timeout: 15),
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
                                coverURL: {
                                    let text = item["coverUrl"]?.string
                                        ?? item["coverURL"]?.string
                                    let resolved = platform.id == "qishui"
                                        ? text.map { QishuiMusicAPI.imageURL($0) }
                                        : text
                                    return resolved.flatMap {
                                        $0.isEmpty ? nil : URL(string: $0)
                                    }
                                }(),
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
            return platformShelves
    }

    /// 点开插件歌单取歌（catalog@1.getPlaylistDetail）。
    func pluginPlaylistSongs(_ playlist: PluginHomePlaylist) async -> [Song] {
        await ensureReady()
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
