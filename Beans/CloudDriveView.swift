import SwiftUI
import AVFoundation

// MARK: - 网盘音乐（参考 Aloha：阿里云盘 / 百度网盘 / 光鸭云盘）
// 阿里云盘：填 refresh_token（扫码登录后从 alipan 网页版获取），可浏览文件夹、点歌直接播放。
// 百度网盘：填 Cookie（需含 BDUSS），可浏览文件夹、点歌尝试取直链播放。
// 光鸭云盘：填 access_token / refresh_token，先保存凭据，接口联调中。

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
                        TextField("光鸭 access_token", text: $guangyaAccess)
                            .autocorrectionDisabled()
                        TextField("光鸭 refresh_token", text: $guangyaRefresh)
                            .autocorrectionDisabled()
                        Text("光鸭凭据已保存，文件列表接口还在联调，下一版接上。")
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
                                    }
                                }
                            } else {
                                Task {
                                    if provider == .aliyun {
                                        await store.playAliyun(file)
                                    } else if provider == .baidu {
                                        await store.playBaidu(file, cookie: baiduCookie)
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
