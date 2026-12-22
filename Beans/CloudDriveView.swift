import SwiftUI
import AVFoundation

// MARK: - 网盘音乐（参考 Aloha：阿里云盘 / 百度网盘 / 光鸭云盘）
// 阿里云盘：填 refresh_token（扫码登录后从 alipan 网页版获取），可浏览文件夹、点歌直接播放。
// 百度网盘：填 Cookie（需含 BDUSS），可浏览文件夹、点歌尝试取直链播放。
// 光鸭云盘：手机号验证码登录（captcha/init → 发验证码 → verify → signin），
// 登录后保存 access_token / refresh_token，可浏览文件夹、点歌直接播放。

struct CloudFile: Identifiable {
    let id: String
    let name: String
    let isFolder: Bool
    let size: Int64
}

enum CloudProvider: String, CaseIterable, Identifiable {
    case aliyun = "阿里云盘"
    case baidu = "百度网盘"
    case guangya = "光鸭云盘"
    var id: String { rawValue }
}

@MainActor
final class CloudDriveStore: ObservableObject {
    @Published var files: [CloudFile] = []
    @Published var status = ""
    @Published var loading = false
    @Published var playingName = ""

    private var player: AVPlayer?
    private var aliyunAccessToken = ""
    private var aliyunDriveID = ""
    private var currentPath = "/"
    private var pathStack: [String] = []
    private var guangyaVerificationID = ""
    private var guangyaAccessToken = ""

    private func postJSON(_ urlString: String, body: [String: Any], headers: [String: String] = [:]) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: req)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    // MARK: 阿里云盘
    func loadAliyun(refreshToken: String, folderID: String = "root") async {
        loading = true
        defer { loading = false }
        do {
            if aliyunAccessToken.isEmpty {
                let token = try await postJSON(
                    "https://auth.aliyundrive.com/v2/account/token",
                    body: ["grant_type": "refresh_token", "refresh_token": refreshToken]
                )
                guard let access = token["access_token"] as? String else {
                    status = "阿里云盘登录失败：refresh_token 可能已过期，重新扫码获取一个再填"
                    return
                }
                aliyunAccessToken = access
                if let newRefresh = token["refresh_token"] as? String {
                    UserDefaults.standard.set(newRefresh, forKey: "beans.cloud.aliyunRefresh")
                }
                let user = try await postJSON(
                    "https://user.aliyundrive.com/v2/user/get",
                    body: [:],
                    headers: ["Authorization": "Bearer \(access)"]
                )
                aliyunDriveID = (user["default_drive_id"] as? String)
                    ?? (user["resource_drive_id"] as? String)
                    ?? (user["backup_drive_id"] as? String) ?? ""
            }
            let list = try await postJSON(
                "https://api.aliyundrive.com/adrive/v3/file/list",
                body: [
                    "drive_id": aliyunDriveID,
                    "parent_file_id": folderID,
                    "limit": 200,
                    "order_by": "name",
                    "order_direction": "ASC"
                ],
                headers: ["Authorization": "Bearer \(aliyunAccessToken)"]
            )
            let items = (list["items"] as? [[String: Any]]) ?? []
            files = items.map { item in
                CloudFile(
                    id: (item["file_id"] as? String) ?? UUID().uuidString,
                    name: (item["name"] as? String) ?? "未知",
                    isFolder: (item["type"] as? String) == "folder",
                    size: (item["size"] as? NSNumber)?.int64Value ?? 0
                )
            }
            status = files.isEmpty ? "这个文件夹是空的" : "共 \(files.count) 个文件，点歌曲直接播放"
        } catch {
            status = "阿里云盘加载失败：\(error.localizedDescription)"
        }
    }

    func playAliyun(_ file: CloudFile) async {
        status = "正在取播放地址：\(file.name)"
        do {
            let result = try await postJSON(
                "https://api.aliyundrive.com/v2/file/get_download_url",
                body: ["drive_id": aliyunDriveID, "file_id": file.id],
                headers: ["Authorization": "Bearer \(aliyunAccessToken)"]
            )
            guard let urlString = result["url"] as? String, let url = URL(string: urlString) else {
                status = "取不到播放地址，可能需要会员或文件受限"
                return
            }
            play(url: url, name: file.name)
        } catch {
            status = "播放失败：\(error.localizedDescription)"
        }
    }

    // MARK: 百度网盘
    func loadBaidu(cookie: String, path: String = "/") async {
        loading = true
        defer { loading = false }
        currentPath = path
        var comps = URLComponents(string: "https://pan.baidu.com/api/list")!
        comps.queryItems = [
            URLQueryItem(name: "dir", value: path),
            URLQueryItem(name: "order", value: "name"),
            URLQueryItem(name: "desc", value: "0"),
            URLQueryItem(name: "num", value: "200"),
            URLQueryItem(name: "page", value: "1")
        ]
        var req = URLRequest(url: comps.url!)
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        req.setValue("https://pan.baidu.com/disk/home", forHTTPHeaderField: "Referer")
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            let json = (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let errno = (json["errno"] as? NSNumber)?.intValue ?? -1
            guard errno == 0 else {
                status = "百度网盘登录失效（errno \(errno)），重新获取 Cookie 再填"
                return
            }
            let list = (json["list"] as? [[String: Any]]) ?? []
            files = list.map { item in
                CloudFile(
                    id: (item["path"] as? String) ?? UUID().uuidString,
                    name: (item["server_filename"] as? String) ?? "未知",
                    isFolder: ((item["isdir"] as? NSNumber)?.intValue ?? 0) == 1,
                    size: (item["size"] as? NSNumber)?.int64Value ?? 0
                )
            }
            status = files.isEmpty ? "这个文件夹是空的" : "共 \(files.count) 个文件，点歌曲播放（百度直链受限时可能播不了）"
        } catch {
            status = "百度网盘加载失败：\(error.localizedDescription)"
        }
    }

    func playBaidu(_ file: CloudFile, cookie: String) async {
        status = "正在取播放地址：\(file.name)"
        var comps = URLComponents(string: "https://pan.baidu.com/api/filemetas")!
        comps.queryItems = [
            URLQueryItem(name: "dlink", value: "1"),
            URLQueryItem(name: "target", value: "[\"\(file.id)\"]")
        ]
        var req = URLRequest(url: comps.url!)
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        req.setValue("https://pan.baidu.com/disk/home", forHTTPHeaderField: "Referer")
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            let json = (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let info = ((json["info"] as? [[String: Any]]) ?? []).first
            guard let dlink = info?["dlink"] as? String, let url = URL(string: dlink) else {
                status = "百度取不到直链（常见限制），这个文件暂时播不了"
                return
            }
            play(url: url, name: file.name, cookie: cookie)
        } catch {
            status = "播放失败：\(error.localizedDescription)"
        }
    }

    func goUpBaidu(cookie: String) async {
        guard currentPath != "/" else { return }
        let parent = (currentPath as NSString).deletingLastPathComponent
        await loadBaidu(cookie: cookie, path: parent.isEmpty ? "/" : parent)
    }

    // MARK: 光鸭云盘（手机号验证码登录）
    private static let guangyaClientID = "aMe-8VSlkrbQXpUR"

    private func guangyaDeviceID() -> String {
        let key = "beans.cloud.guangyaDeviceID"
        if let saved = UserDefaults.standard.string(forKey: key), saved.count == 32 {
            return saved
        }
        let generated = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(generated, forKey: key)
        return generated
    }

    private func guangyaAccountHeaders(captchaToken: String? = nil) -> [String: String] {
        let deviceID = guangyaDeviceID()
        var headers = [
            "Accept": "application/json, text/plain, */*",
            "X-Device-Model": "chrome%2F147.0.0.0",
            "X-Device-Name": "PC-Chrome",
            "X-Device-Sign": "wdi10.\(deviceID)",
            "X-Net-Work-Type": "NONE",
            "X-OS-Version": "MacIntel",
            "X-Platform-Version": "1",
            "X-Protocol-Version": "301",
            "X-Provider-Name": "NONE",
            "X-SDK-Version": "9.0.2",
            "X-Client-Id": Self.guangyaClientID,
            "X-Client-Version": "0.0.1",
            "X-Device-Id": deviceID
        ]
        if let captchaToken, !captchaToken.isEmpty {
            headers["X-Captcha-Token"] = captchaToken
        }
        return headers
    }

    private func normalizeGuangyaPhone(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
        if trimmed.hasPrefix("+86"), trimmed.count > 3 {
            return "+86 " + String(trimmed.dropFirst(3))
        }
        if trimmed.hasPrefix("+") { return trimmed }
        let digits = trimmed.filter(\.isNumber)
        if digits.count == 11 { return "+86 \(digits)" }
        if digits.hasPrefix("86"), digits.count == 13 {
            return "+86 " + String(digits.dropFirst(2))
        }
        return trimmed
    }

    private func guangyaError(_ json: [String: Any]) -> String? {
        if let desc = json["error_description"] as? String, !desc.isEmpty { return desc }
        if let error = json["error"] as? String, !error.isEmpty { return error }
        if let msg = json["msg"] as? String, !msg.isEmpty, msg != "success" { return msg }
        return nil
    }

    /// 第一步：发短信验证码。成功后把 verification_id 留在 store 里等第二步用。
    func sendGuangyaCode(phone rawPhone: String) async {
        let phone = normalizeGuangyaPhone(rawPhone)
        guard phone.filter(\.isNumber).count >= 11 else {
            status = "先填手机号"
            return
        }
        loading = true
        defer { loading = false }
        do {
            let captcha = try await postJSON(
                "https://account.guangyapan.com/v1/shield/captcha/init",
                body: [
                    "client_id": Self.guangyaClientID,
                    "action": "POST:/v1/auth/verification",
                    "device_id": guangyaDeviceID(),
                    "meta": [
                        "username": phone,
                        "phone_number": phone,
                        "VERIFICATION_PHONE": phone
                    ]
                ],
                headers: guangyaAccountHeaders()
            )
            guard let captchaToken = captcha["captcha_token"] as? String, !captchaToken.isEmpty else {
                status = "光鸭发验证码失败：\(guangyaError(captcha) ?? "拿不到 captcha_token")"
                return
            }
            let verification = try await postJSON(
                "https://account.guangyapan.com/v1/auth/verification",
                body: [
                    "phone_number": phone,
                    "captcha_token": captchaToken,
                    "target": "ANY",
                    "client_id": Self.guangyaClientID
                ],
                headers: guangyaAccountHeaders(captchaToken: captchaToken)
            )
            guard let verificationID = verification["verification_id"] as? String, !verificationID.isEmpty else {
                status = "光鸭发验证码失败：\(guangyaError(verification) ?? "拿不到 verification_id")"
                return
            }
            guangyaVerificationID = verificationID
            status = "验证码已发到 \(phone)，填下面再点「验证码登录」"
        } catch {
            status = "光鸭发验证码失败：\(error.localizedDescription)"
        }
    }

    /// 第二步：填验证码登录，成功返回 (access_token, refresh_token) 给界面保存。
    func loginGuangya(phone rawPhone: String, code rawCode: String) async -> (String, String)? {
        let phone = normalizeGuangyaPhone(rawPhone)
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else {
            status = "先填验证码"
            return nil
        }
        guard !guangyaVerificationID.isEmpty else {
            status = "先点「发送验证码」，收到短信再登录"
            return nil
        }
        loading = true
        defer { loading = false }
        do {
            let verify = try await postJSON(
                "https://account.guangyapan.com/v1/auth/verification/verify",
                body: [
                    "verification_id": guangyaVerificationID,
                    "verification_code": code,
                    "client_id": Self.guangyaClientID
                ],
                headers: guangyaAccountHeaders()
            )
            guard let verificationToken = verify["verification_token"] as? String, !verificationToken.isEmpty else {
                status = "验证码不对或已过期：\(guangyaError(verify) ?? "校验失败")，重新发一次"
                return nil
            }
            let signin = try await postJSON(
                "https://account.guangyapan.com/v1/auth/signin",
                body: [
                    "verification_code": code,
                    "verification_token": verificationToken,
                    "username": phone,
                    "client_id": Self.guangyaClientID
                ],
                headers: guangyaAccountHeaders()
            )
            guard let access = signin["access_token"] as? String, !access.isEmpty else {
                status = "光鸭登录失败：\(guangyaError(signin) ?? "拿不到 access_token")"
                return nil
            }
            let refresh = (signin["refresh_token"] as? String) ?? ""
            guangyaAccessToken = access
            guangyaVerificationID = ""
            status = "光鸭登录成功，正在加载文件…"
            return (access, refresh)
        } catch {
            status = "光鸭登录失败：\(error.localizedDescription)"
            return nil
        }
    }

    private func refreshGuangya(refreshToken: String) async -> (String, String)? {
        guard !refreshToken.isEmpty else { return nil }
        let json = try? await postJSON(
            "https://account.guangyapan.com/v1/auth/token",
            body: [
                "refresh_token": refreshToken,
                "client_id": Self.guangyaClientID,
                "grant_type": "refresh_token"
            ],
            headers: guangyaAccountHeaders()
        )
        guard let access = json?["access_token"] as? String, !access.isEmpty else { return nil }
        let refresh = (json?["refresh_token"] as? String) ?? refreshToken
        guangyaAccessToken = access
        return (access, refresh)
    }

    /// 加载光鸭文件列表。access 过期时用 refresh 续一次再重试；
    /// 返回非 nil 表示 token 有更新，界面要保存。
    func loadGuangya(access: String, refresh: String, parentID: String = "") async -> (String, String)? {
        loading = true
        defer { loading = false }
        var token = guangyaAccessToken.isEmpty ? access : guangyaAccessToken
        var updated: (String, String)?
        if token.isEmpty, let refreshed = await refreshGuangya(refreshToken: refresh) {
            token = refreshed.0
            updated = refreshed
        }
        guard !token.isEmpty else {
            status = "光鸭还没登录，先用手机号验证码登录"
            return updated
        }
        for attempt in 0..<2 {
            do {
                let list = try await postJSON(
                    "https://api.guangyapan.com/userres/v1/file/get_file_list",
                    body: [
                        "parentId": parentID,
                        "page": 0,
                        "pageSize": 200,
                        "orderBy": 3,
                        "sortType": 1
                    ],
                    headers: [
                        "Authorization": "Bearer \(token)",
                        "Did": guangyaDeviceID(),
                        "Dt": "4"
                    ]
                )
                let data = (list["data"] as? [String: Any]) ?? [:]
                let items = (data["list"] as? [[String: Any]])
                    ?? (data["fileList"] as? [[String: Any]]) ?? []
                if items.isEmpty, let error = guangyaError(list) {
                    if attempt == 0, let refreshed = await refreshGuangya(refreshToken: refresh) {
                        token = refreshed.0
                        updated = refreshed
                        continue
                    }
                    status = "光鸭加载失败：\(error)，重新验证码登录试试"
                    return updated
                }
                files = items.map { item in
                    CloudFile(
                        id: (item["fileId"] as? String) ?? (item["id"] as? String) ?? UUID().uuidString,
                        name: (item["fileName"] as? String) ?? (item["name"] as? String) ?? "未知",
                        // resType == 2 是文件夹
                        isFolder: ((item["resType"] as? NSNumber)?.intValue ?? 0) == 2,
                        size: (item["fileSize"] as? NSNumber)?.int64Value
                            ?? (item["size"] as? NSNumber)?.int64Value ?? 0
                    )
                }
                status = files.isEmpty ? "这个文件夹是空的" : "共 \(files.count) 个文件，点歌曲直接播放"
                return updated
            } catch {
                if attempt == 0, let refreshed = await refreshGuangya(refreshToken: refresh) {
                    token = refreshed.0
                    updated = refreshed
                    continue
                }
                status = "光鸭加载失败：\(error.localizedDescription)"
                return updated
            }
        }
        return updated
    }

    func playGuangya(_ file: CloudFile, access: String) async {
        status = "正在取播放地址：\(file.name)"
        let token = guangyaAccessToken.isEmpty ? access : guangyaAccessToken
        do {
            let result = try await postJSON(
                "https://api.guangyapan.com/nd.bizuserres.s/v1/get_res_download_url",
                body: ["fileId": file.id],
                headers: [
                    "Authorization": "Bearer \(token)",
                    "Did": guangyaDeviceID(),
                    "Dt": "4"
                ]
            )
            let data = (result["data"] as? [String: Any]) ?? [:]
            let urlString = (data["signedURL"] as? String) ?? (data["downloadUrl"] as? String) ?? ""
            guard let url = URL(string: urlString), !urlString.isEmpty else {
                status = "光鸭取不到播放地址：\(guangyaError(result) ?? "返回为空")"
                return
            }
            play(url: url, name: file.name)
        } catch {
            status = "播放失败：\(error.localizedDescription)"
        }
    }

    private func play(url: URL, name: String, cookie: String? = nil) {
        let asset: AVURLAsset
        if let cookie {
            asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": ["Cookie": cookie, "User-Agent": "netdisk"]])
        } else {
            asset = AVURLAsset(url: url)
        }
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        player?.play()
        playingName = name
        status = "正在播放：\(name)"
    }

    func stop() {
        player?.pause()
        playingName = ""
    }
}

struct CloudDriveView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = CloudDriveStore()
    @State private var provider: CloudProvider = .aliyun
    @AppStorage("beans.cloud.aliyunRefresh") private var aliyunRefresh = ""
    @AppStorage("beans.cloud.baiduCookie") private var baiduCookie = ""
    @AppStorage("beans.cloud.guangyaAccess") private var guangyaAccess = ""
    @AppStorage("beans.cloud.guangyaRefresh") private var guangyaRefresh = ""
    @AppStorage("beans.cloud.guangyaPhone") private var guangyaPhone = ""
    @State private var guangyaCode = ""
    @State private var folderStack: [CloudFile] = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("网盘", selection: $provider) {
                        ForEach(CloudProvider.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: provider) { _, _ in
                        store.files = []
                        folderStack = []
                        store.status = ""
                    }
                }
                Section("登录") {
                    switch provider {
                    case .aliyun:
                        TextField("粘贴阿里云盘 refresh_token", text: $aliyunRefresh)
                            .autocorrectionDisabled()
                        Button("连接阿里云盘") {
                            folderStack = []
                            Task { await store.loadAliyun(refreshToken: aliyunRefresh.trimmingCharacters(in: .whitespacesAndNewlines)) }
                        }
                    case .baidu:
                        TextField("粘贴百度网盘 Cookie（含 BDUSS）", text: $baiduCookie)
                            .autocorrectionDisabled()
                        Button("连接百度网盘") {
                            folderStack = []
                            Task { await store.loadBaidu(cookie: baiduCookie.trimmingCharacters(in: .whitespacesAndNewlines)) }
                        }
                    case .guangya:
                        if !guangyaAccess.isEmpty || !guangyaRefresh.isEmpty {
                            Button("连接光鸭云盘（已登录）") {
                                folderStack = []
                                Task {
                                    if let updated = await store.loadGuangya(access: guangyaAccess, refresh: guangyaRefresh) {
                                        guangyaAccess = updated.0
                                        guangyaRefresh = updated.1
                                    }
                                }
                            }
                        }
                        TextField("手机号", text: $guangyaPhone)
                            .keyboardType(.phonePad)
                            .autocorrectionDisabled()
                        Button("发送验证码") {
                            Task { await store.sendGuangyaCode(phone: guangyaPhone) }
                        }
                        TextField("短信验证码", text: $guangyaCode)
                            .keyboardType(.numberPad)
                            .autocorrectionDisabled()
                        Button("验证码登录") {
                            folderStack = []
                            Task {
                                if let tokens = await store.loginGuangya(phone: guangyaPhone, code: guangyaCode) {
                                    guangyaAccess = tokens.0
                                    guangyaRefresh = tokens.1
                                    guangyaCode = ""
                                    _ = await store.loadGuangya(access: tokens.0, refresh: tokens.1)
                                }
                            }
                        }
                        Text("不用粘 token：填手机号发验证码，收到短信填进来登录就行，登录状态会保存。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                if !store.status.isEmpty {
                    Section {
                        Text(store.status).font(.footnote)
                        if !store.playingName.isEmpty {
                            Button("停止播放") { store.stop() }
                        }
                    }
                }
                Section("文件") {
                    if store.loading {
                        ProgressView("加载中…")
                    }
                    if !folderStack.isEmpty {
                        Button("← 返回上一级") {
                            folderStack.removeLast()
                            let parent = folderStack.last
                            Task {
                                if provider == .aliyun {
                                    await store.loadAliyun(refreshToken: aliyunRefresh, folderID: parent?.id ?? "root")
                                } else if provider == .baidu {
                                    await store.goUpBaidu(cookie: baiduCookie)
                                } else if provider == .guangya {
                                    if let updated = await store.loadGuangya(access: guangyaAccess, refresh: guangyaRefresh, parentID: parent?.id ?? "") {
                                        guangyaAccess = updated.0
                                        guangyaRefresh = updated.1
                                    }
                                }
                            }
                        }
                    }
                    ForEach(store.files) { file in
                        Button {
                            if file.isFolder {
                                folderStack.append(file)
                                Task {
                                    if provider == .aliyun {
                                        await store.loadAliyun(refreshToken: aliyunRefresh, folderID: file.id)
                                    } else if provider == .baidu {
                                        await store.loadBaidu(cookie: baiduCookie, path: file.id)
                                    } else if provider == .guangya {
                                        if let updated = await store.loadGuangya(access: guangyaAccess, refresh: guangyaRefresh, parentID: file.id) {
                                            guangyaAccess = updated.0
                                            guangyaRefresh = updated.1
                                        }
                                    }
                                }
                            } else {
                                Task {
                                    if provider == .aliyun {
                                        await store.playAliyun(file)
                                    } else if provider == .baidu {
                                        await store.playBaidu(file, cookie: baiduCookie)
                                    } else if provider == .guangya {
                                        await store.playGuangya(file, access: guangyaAccess)
                                    }
                                }
                            }
                        } label: {
                            HStack {
                                Image(systemName: file.isFolder ? "folder.fill" : "music.note")
                                Text(file.name).lineLimit(1)
                                Spacer()
                                if !file.isFolder, file.size > 0 {
                                    Text(String(format: "%.1f MB", Double(file.size) / 1_048_576))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("网盘音乐")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
