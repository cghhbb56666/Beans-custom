import SwiftUI
import AVFoundation
import WebKit
import UIKit
import CoreImage
import UniformTypeIdentifiers

// MARK: - 网盘音乐（参考 Aloha：阿里云盘 / 百度网盘 / 光鸭云盘 / 115 / 123）
// 登录方式（官方只给光鸭留了第三方短信验证码接口，其余用最省事的官方方式，
// 登录一次自动保存，不用粘 token；粘贴入口保留作备用）：
// - 光鸭云盘：手机号短信验证码登录。
// - 123云盘：手机号 + 密码登录（login.123pan.com sign_in）。
// - 阿里云盘 / 115网盘：扫码登录，二维码可存相册，再用对应 App 从相册扫，本机完成。
// - 百度网盘：打开官方登录页（里面可短信验证码登录），登完自动保存 Cookie。

struct CloudFile: Identifiable {
    let id: String
    let name: String
    let isFolder: Bool
    let size: Int64
    var etag: String = ""
    var s3keyFlag: String = ""
    var pickCode: String = ""
    var fsId: Int64 = 0
}

enum CloudProvider: String, CaseIterable, Identifiable {
    case aliyun = "阿里云盘"
    case baidu = "百度网盘"
    case guangya = "光鸭云盘"
    case pan115 = "115网盘"
    case pan123 = "123云盘"
    var id: String { rawValue }
    var iconName: String {
        switch self {
        case .aliyun: return "cloud.fill"
        case .baidu: return "cloud.fill"
        case .guangya: return "sun.max.fill"
        case .pan115: return "externaldrive.fill"
        case .pan123: return "cylinder.fill"
        }
    }
    var iconColor: Color {
        switch self {
        case .aliyun: return .orange
        case .baidu: return .indigo
        case .guangya: return .yellow
        case .pan115: return .teal
        case .pan123: return .green
        }
    }
    var shortName: String {
        switch self {
        case .aliyun: return "阿里"
        case .baidu: return "百度"
        case .guangya: return "光鸭"
        case .pan115: return "115"
        case .pan123: return "123"
        }
    }
}

@MainActor
final class CloudDriveStore: ObservableObject {
    @Published var files: [CloudFile] = []
    @Published var status = ""
    @Published var loading = false
    @Published var playingName = ""
    @Published var qrImage: UIImage?
    @Published var qrHint = ""

    private var player: AVPlayer?
    private var streamLoader: CloudStreamLoader?
    private var itemObserver: NSKeyValueObservation?
    private var timeControlObserver: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var cloudActuallyPlaying = false
    private var cloudFailed = false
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

    private func getJSON(_ urlString: String, headers: [String: String] = [:]) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, _) = try await URLSession.shared.data(for: req)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// 表单 POST，返回 (JSON, 响应头)，扫码登录要从响应头拿 Cookie。
    private func postForm(_ urlString: String, fields: [String: String], headers: [String: String] = [:]) async throws -> ([String: Any], [AnyHashable: Any]) {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let body = fields.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? value)"
        }.joined(separator: "&")
        req.httpBody = body.data(using: .utf8)
        let (data, response) = try await URLSession.shared.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let headerFields = (response as? HTTPURLResponse)?.allHeaderFields ?? [:]
        return (json, headerFields)
    }

    private func makeQRImage(_ text: String) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    func saveQRToPhotos() {
        guard let qrImage else { return }
        UIImageWriteToSavedPhotosAlbum(qrImage, nil, nil, nil)
        status = "二维码已存相册：打开对应网盘 App，扫一扫里选从相册扫描这张图，确认登录后回这里等几秒"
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
                    size: (item["size"] as? NSNumber)?.int64Value ?? 0,
                    fsId: (item["fs_id"] as? NSNumber)?.int64Value ?? 0
                )
            }
            status = files.isEmpty ? "这个文件夹是空的" : "共 \(files.count) 个文件，点歌曲播放（百度直链受限时可能播不了）"
        } catch {
            status = "百度网盘加载失败：\(error.localizedDescription)"
        }
    }

    func playBaidu(_ file: CloudFile, cookie: String) async {
        status = "正在取播放地址：\(file.name)"
        // 先走新版 xpan 接口（按 fs_id 取直链），取不到再退回旧的 filemetas。
        var dlink: String?
        if file.fsId > 0 {
            var comps = URLComponents(string: "https://pan.baidu.com/rest/2.0/xpan/multimedia")!
            comps.queryItems = [
                URLQueryItem(name: "method", value: "filemetas"),
                URLQueryItem(name: "dlink", value: "1"),
                URLQueryItem(name: "fsids", value: "[\(file.fsId)]")
            ]
            var req = URLRequest(url: comps.url!)
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
            req.setValue("https://pan.baidu.com/disk/home", forHTTPHeaderField: "Referer")
            if let (data, _) = try? await URLSession.shared.data(for: req),
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let info = ((json["list"] as? [[String: Any]]) ?? []).first {
                dlink = info["dlink"] as? String
            }
        }
        if dlink == nil {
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
                dlink = info?["dlink"] as? String
            } catch {
                status = "播放失败：\(error.localizedDescription)"
                return
            }
        }
        guard let dlink, let url = URL(string: dlink) else {
            status = "百度取不到直链（常见限制），这个文件暂时播不了"
            return
        }
        // 百度直链超过 50MB 时只认 UA=pan.baidu.com；下载器都是只带 UA 不带
        // Cookie。先只带 UA 拉，万一返回 403，流式代理会自动换成带
        // Cookie+Referer 再试一次。AVPlayer 直连会静默失败，走流式代理。
        play(url: url, name: file.name, headers: [
            "User-Agent": "pan.baidu.com"
        ], alternateHeaders: [
            "Cookie": cookie,
            "User-Agent": "pan.baidu.com",
            "Referer": "https://pan.baidu.com/disk/home"
        ], size: file.size)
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
        // Dt=4 是网页端，非会员大文件会被限（"网页端非会员下载文件大小超过限制"）。
        // 依次试客户端式接口和不同设备标识，哪个先给出直链用哪个。
        let attempts: [(String, [String: String])] = [
            ("https://api.guangyapan.com/userres/v1/get_res_download_url",
             ["Authorization": "Bearer \(token)", "Did": guangyaDeviceID()]),
            ("https://api.guangyapan.com/userres/v1/get_res_download_url",
             ["Authorization": "Bearer \(token)", "Did": guangyaDeviceID(), "Dt": "1"]),
            ("https://api.guangyapan.com/nd.bizuserres.s/v1/get_res_download_url",
             ["Authorization": "Bearer \(token)", "Did": guangyaDeviceID(), "Dt": "1"]),
            ("https://api.guangyapan.com/nd.bizuserres.s/v1/get_res_download_url",
             ["Authorization": "Bearer \(token)", "Did": guangyaDeviceID(), "Dt": "2"]),
            ("https://api.guangyapan.com/nd.bizuserres.s/v1/get_res_download_url",
             ["Authorization": "Bearer \(token)", "Did": guangyaDeviceID(), "Dt": "4"])
        ]
        var lastError = "返回为空"
        for (endpoint, headers) in attempts {
            do {
                let result = try await postJSON(endpoint, body: ["fileId": file.id], headers: headers)
                let data = (result["data"] as? [String: Any]) ?? [:]
                let urlString = (data["signedURL"] as? String) ?? (data["downloadUrl"] as? String) ?? ""
                if let url = URL(string: urlString), !urlString.isEmpty {
                    play(url: url, name: file.name)
                    return
                }
                if let error = guangyaError(result) { lastError = error }
            } catch {
                lastError = error.localizedDescription
            }
        }
        status = "光鸭取不到播放地址：\(lastError)"
    }

    // MARK: 阿里云盘扫码登录
    /// 生成二维码并轮询，成功返回 refresh_token。用户可用阿里云盘 App 扫，
    /// 或先存相册再从相册扫。
    func loginAliyunQR() async -> String? {
        loading = true
        defer { loading = false }
        do {
            let gen = try await getJSON(
                "https://passport.aliyundrive.com/newlogin/qrcode/generate.do?appName=aliyun_drive&fromSite=52",
                headers: ["Referer": "https://www.alipan.com/"]
            )
            let data = ((gen["content"] as? [String: Any])?["data"] as? [String: Any]) ?? [:]
            guard let t = data["t"] as? String,
                  let ck = data["ck"] as? String,
                  let codeContent = data["codeContent"] as? String else {
                status = "阿里云盘二维码生成失败，稍后再试"
                return nil
            }
            qrImage = makeQRImage(codeContent)
            qrHint = "用阿里云盘 App 扫码，或点「保存二维码到相册」后在阿里云盘 App 里从相册扫"
            status = "等待扫码确认…（二维码约 2 分钟有效）"
            for _ in 0..<60 {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                let (query, _) = try await postForm(
                    "https://passport.aliyundrive.com/newlogin/qrcode/query.do",
                    fields: [
                        "t": t, "ck": ck, "appName": "aliyun_drive",
                        "appEntrance": "web", "isMobile": "false",
                        "lang": "zh_CN", "returnUrl": "", "fromSite": "52"
                    ],
                    headers: ["Referer": "https://www.alipan.com/"]
                )
                let qData = ((query["content"] as? [String: Any])?["data"] as? [String: Any]) ?? [:]
                let qrStatus = (qData["qrCodeStatus"] as? String) ?? ""
                if qrStatus == "CONFIRMED" {
                    if let bizExt = qData["bizExt"] as? String,
                       let decoded = Data(base64Encoded: bizExt),
                       let obj = try? JSONSerialization.jsonObject(with: decoded) as? [String: Any],
                       let result = obj["pds_login_result"] as? [String: Any],
                       let refresh = result["refreshToken"] as? String, !refresh.isEmpty {
                        qrImage = nil
                        aliyunAccessToken = ""
                        status = "阿里云盘登录成功，正在加载文件…"
                        return refresh
                    }
                    status = "扫码已确认但没拿到登录凭据，再试一次"
                    return nil
                }
                if qrStatus == "EXPIRED" || qrStatus == "CANCELED" {
                    status = "二维码已过期，重新点扫码登录"
                    qrImage = nil
                    return nil
                }
            }
            status = "等太久了，二维码可能已过期，重新扫码"
            qrImage = nil
            return nil
        } catch {
            status = "阿里云盘扫码登录失败：\(error.localizedDescription)"
            return nil
        }
    }

    // MARK: 115网盘（扫码登录）
    func login115QR() async -> String? {
        loading = true
        defer { loading = false }
        do {
            let token = try await getJSON("https://qrcodeapi.115.com/api/1.0/web/1.0/token/")
            let data = (token["data"] as? [String: Any]) ?? [:]
            guard let uid = data["uid"] as? String,
                  let time = (data["time"] as? NSNumber)?.stringValue ?? (data["time"] as? String),
                  let sign = data["sign"] as? String,
                  let qrcode = data["qrcode"] as? String else {
                status = "115 二维码生成失败，稍后再试"
                return nil
            }
            qrImage = makeQRImage(qrcode)
            qrHint = "用 115 App 扫码，或点「保存二维码到相册」后在 115 App 里从相册扫"
            status = "等待扫码确认…（二维码约 2 分钟有效）"
            for _ in 0..<60 {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                let statusJSON = try await getJSON(
                    "https://qrcodeapi.115.com/get/status/?uid=\(uid)&time=\(time)&sign=\(sign)"
                )
                let sData = (statusJSON["data"] as? [String: Any]) ?? [:]
                let code = (sData["status"] as? NSNumber)?.intValue ?? 0
                if code == 2 {
                    let (login, headers) = try await postForm(
                        "https://passportapi.115.com/app/1.0/web/1.0/login/qrcode/",
                        fields: ["uid": uid]
                    )
                    var cookie = ""
                    if let setCookie = headers["Set-Cookie"] as? String, setCookie.contains("UID=") {
                        cookie = setCookie
                    }
                    if cookie.isEmpty, let cookieDict = (login["data"] as? [String: Any])?["cookie"] as? [String: Any] {
                        cookie = cookieDict.compactMap { key, value in
                            (value as? String).map { "\(key)=\($0)" }
                        }.joined(separator: "; ")
                    }
                    guard cookie.contains("UID=") else {
                        status = "115 扫码已确认但没拿到登录凭据，再试一次"
                        return nil
                    }
                    qrImage = nil
                    status = "115 登录成功，正在加载文件…"
                    return cookie
                }
                if code == -1 || code == -2 {
                    status = "二维码已过期或已取消，重新点扫码登录"
                    qrImage = nil
                    return nil
                }
            }
            status = "等太久了，二维码可能已过期，重新扫码"
            qrImage = nil
            return nil
        } catch {
            status = "115 扫码登录失败：\(error.localizedDescription)"
            return nil
        }
    }

    func load115(cookie: String, folderID: String = "0") async {
        loading = true
        defer { loading = false }
        let url = "https://webapi.115.com/files?aid=1&cid=\(folderID)&o=user_ptime&asc=1&offset=0&show_dir=1&limit=200&code=&scid=&snap=0&natsort=1&record_open_time=1&count_folders=1&format=json"
        do {
            let json = try await getJSON(url, headers: ["Cookie": cookie])
            guard ((json["state"] as? NSNumber)?.boolValue ?? false) else {
                status = "115 登录可能已失效，重新扫码登录"
                return
            }
            let items = (json["data"] as? [[String: Any]]) ?? []
            files = items.map { item in
                let fid = item["fid"] as? String
                return CloudFile(
                    id: fid ?? (item["cid"] as? String) ?? UUID().uuidString,
                    name: (item["n"] as? String) ?? "未知",
                    isFolder: fid == nil,
                    size: (item["s"] as? NSNumber)?.int64Value ?? 0,
                    pickCode: (item["pc"] as? String) ?? ""
                )
            }
            status = files.isEmpty ? "这个文件夹是空的" : "共 \(files.count) 个文件，点歌曲直接播放"
        } catch {
            status = "115 加载失败：\(error.localizedDescription)"
        }
    }

    func play115(_ file: CloudFile, cookie: String) async {
        status = "正在取播放地址：\(file.name)"
        do {
            let json = try await getJSON(
                "https://webapi.115.com/files/download?pickcode=\(file.pickCode)",
                headers: ["Cookie": cookie]
            )
            guard let urlString = json["file_url"] as? String,
                  let url = URL(string: urlString), !urlString.isEmpty else {
                status = "115 取不到播放地址，可能需要会员或文件受限"
                return
            }
            play(url: url, name: file.name, headers: ["Cookie": cookie, "User-Agent": "Mozilla/5.0"], size: file.size)
        } catch {
            status = "播放失败：\(error.localizedDescription)"
        }
    }

    // MARK: 123云盘（手机号 + 密码登录）
    private func crc32(_ text: String) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in text.utf8 {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ (0xEDB8_8320 & (0 &- (crc & 1)))
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    /// 123 每个请求 URL 都要带 crc32 签名（与 AList/OpenList 驱动一致）。
    private func pan123SignedURL(_ path: String) -> String {
        let table: [Character] = ["a", "d", "e", "f", "g", "h", "l", "m", "y", "i", "j", "n", "o", "p", "k", "q", "r", "s", "t", "u", "b", "c", "v", "w", "s", "z"]
        let now = Date().addingTimeInterval(8 * 3600)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: now)
        let nowStr = String(format: "%04d%02d%02d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
        let mapped = String(nowStr.map { ch -> Character in
            guard let digit = ch.wholeNumberValue, digit < table.count else { return ch }
            return table[digit]
        })
        let timeSign = String(crc32(mapped))
        let timestamp = String(Int(Date().timeIntervalSince1970) + 8 * 3600)
        let random = String(Int.random(in: 0...10_000_000))
        let dataSign = String(crc32([timestamp, random, path, "web", "3", timeSign].joined(separator: "|")))
        return "https://yun.123pan.com/b/api\(path)?\(timeSign)=\(timestamp)-\(random)-\(dataSign)"
    }

    private func pan123Headers(_ token: String) -> [String: String] {
        [
            "Authorization": "Bearer \(token)",
            "Origin": "https://yun.123pan.com",
            "Referer": "https://yun.123pan.com/",
            "platform": "web",
            "app-version": "3"
        ]
    }

    func login123(phone: String, password: String) async -> String? {
        let account = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !account.isEmpty, !password.isEmpty else {
            status = "先填 123 的手机号和密码"
            return nil
        }
        loading = true
        defer { loading = false }
        do {
            let body: [String: Any] = account.contains("@")
                ? ["mail": account, "password": password, "type": 2]
                : ["passport": account, "password": password, "remember": true]
            let json = try await postJSON(
                "https://login.123pan.com/api/user/sign_in",
                body: body,
                headers: [
                    "Origin": "https://yun.123pan.com",
                    "Referer": "https://yun.123pan.com/",
                    "platform": "web",
                    "app-version": "3"
                ]
            )
            guard ((json["code"] as? NSNumber)?.intValue ?? 0) == 200,
                  let token = (json["data"] as? [String: Any])?["token"] as? String,
                  !token.isEmpty else {
                status = "123 登录失败：\((json["message"] as? String) ?? "账号或密码不对")"
                return nil
            }
            status = "123 登录成功，正在加载文件…"
            return token
        } catch {
            status = "123 登录失败：\(error.localizedDescription)"
            return nil
        }
    }

    func load123(token: String, parentID: String = "0") async {
        loading = true
        defer { loading = false }
        let query = "&driveId=0&limit=100&next=0&orderBy=file_name&orderDirection=asc&parentFileId=\(parentID)&trashed=false&SearchData=&Page=1&OnlyLookAbnormalFile=0&event=homeListFile&operateType=4&inDirectSpace=false"
        do {
            let json = try await getJSON(pan123SignedURL("/file/list/new") + query, headers: pan123Headers(token))
            guard ((json["code"] as? NSNumber)?.intValue ?? -1) == 0 else {
                status = "123 加载失败：\((json["message"] as? String) ?? "登录可能已失效，重新登录")"
                return
            }
            let items = ((json["data"] as? [String: Any])?["InfoList"] as? [[String: Any]]) ?? []
            files = items.map { item in
                CloudFile(
                    id: String((item["FileId"] as? NSNumber)?.int64Value ?? 0),
                    name: (item["FileName"] as? String) ?? "未知",
                    isFolder: ((item["Type"] as? NSNumber)?.intValue ?? 0) == 1,
                    size: (item["Size"] as? NSNumber)?.int64Value ?? 0,
                    etag: (item["Etag"] as? String) ?? "",
                    s3keyFlag: (item["S3KeyFlag"] as? String) ?? ""
                )
            }
            status = files.isEmpty ? "这个文件夹是空的" : "共 \(files.count) 个文件，点歌曲直接播放"
        } catch {
            status = "123 加载失败：\(error.localizedDescription)"
        }
    }

    func play123(_ file: CloudFile, token: String) async {
        status = "正在取播放地址：\(file.name)"
        do {
            let json = try await postJSON(
                pan123SignedURL("/file/download_info"),
                body: [
                    "driveId": 0, "etag": file.etag,
                    "fileId": Int64(file.id) ?? 0, "fileName": file.name,
                    "s3keyFlag": file.s3keyFlag, "size": file.size, "type": 2
                ],
                headers: pan123Headers(token)
            )
            var urlString = ((json["data"] as? [String: Any])?["DownloadUrl"] as? String) ?? ""
            if let comps = URLComponents(string: urlString),
               let params = comps.queryItems?.first(where: { $0.name == "params" })?.value,
               let decoded = Data(base64Encoded: params),
               let decodedString = String(data: decoded, encoding: .utf8),
               decodedString.hasPrefix("http") {
                urlString = decodedString
            }
            guard let url = URL(string: urlString), !urlString.isEmpty else {
                status = "123 取不到播放地址：\((json["message"] as? String) ?? "返回为空")"
                return
            }
            play(url: url, name: file.name)
        } catch {
            status = "播放失败：\(error.localizedDescription)"
        }
    }

    private func play(url: URL, name: String, headers: [String: String]? = nil, alternateHeaders: [String: String]? = nil, size: Int64 = 0) {
        // 先停掉上一首网盘播放，避免旧的流式请求继续占带宽
        streamLoader?.cancelAll()
        player?.pause()
        cloudActuallyPlaying = false
        cloudFailed = false
        let asset: AVURLAsset
        if let headers, !headers.isEmpty {
            let loader = CloudStreamLoader(remoteURL: url, headers: headers, alternateHeaders: alternateHeaders, fileSize: size, fileName: name)
            loader.onProgress = { [weak self] received in
                Task { @MainActor [weak self] in
                    guard let self, !self.cloudActuallyPlaying, !self.cloudFailed, self.playingName == name else { return }
                    let gotMB = Double(received) / 1_048_576
                    if size > 0 {
                        let totalMB = Double(size) / 1_048_576
                        self.status = String(format: "缓冲中：%@（已收到 %.1f / %.1f MB）", name, gotMB, totalMB)
                    } else {
                        self.status = String(format: "缓冲中：%@（已收到 %.1f MB）", name, gotMB)
                    }
                }
            }
            loader.onError = { [weak self] message in
                Task { @MainActor [weak self] in
                    guard let self, self.playingName == name else { return }
                    self.cloudFailed = true
                    self.status = "播放失败：\(message)"
                }
            }
            streamLoader = loader
            var comps = URLComponents()
            comps.scheme = "cloudstream"
            comps.host = "file"
            comps.percentEncodedPath = "/" + (name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "audio.flac")
            asset = AVURLAsset(url: comps.url ?? url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
            asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        } else {
            streamLoader = nil
            asset = AVURLAsset(url: url)
        }
        // 网盘播放也要激活音频会话，否则可能显示播放却没声音
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 4
        itemObserver = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            if item.status == .failed {
                let message = item.error?.localizedDescription ?? "未知错误"
                Task { @MainActor [weak self] in
                    guard let self, self.playingName == name else { return }
                    self.cloudActuallyPlaying = false
                    self.cloudFailed = true
                    if !self.status.hasPrefix("播放失败") {
                        self.status = "播放失败：\(message)"
                    }
                }
            }
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.playingName = ""
                self?.cloudActuallyPlaying = false
                self?.status = "播放结束：\(name)"
            }
        }
        let newPlayer = AVPlayer(playerItem: item)
        player = newPlayer
        // 没真正出声前只显示缓冲中，不再假装正在播放
        timeControlObserver = newPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let playing = player.timeControlStatus == .playing
            Task { @MainActor [weak self] in
                guard let self, self.playingName == name else { return }
                self.cloudActuallyPlaying = playing
                if playing {
                    self.status = "正在播放：\(name)"
                } else if !self.cloudFailed, !self.status.contains("已收到") {
                    self.status = "缓冲中：\(name)（多连接拉取中）"
                }
            }
        }
        playingName = name
        status = "缓冲中：\(name)（多连接拉取中）"
        newPlayer.automaticallyWaitsToMinimizeStalling = false
        newPlayer.play()
    }

    func stop() {
        player?.pause()
        streamLoader?.cancelAll()
        streamLoader = nil
        cloudActuallyPlaying = false
        cloudFailed = false
        playingName = ""
        status = "已停止播放"
    }
}


// MARK: - 流式代理（百度等要带 Cookie/UA 的直链，AVPlayer 直连播不了）
// 自定义 scheme 拦截 AVPlayer 的 Range 请求，带上请求头转发给网盘直链。
// 百度限速是按连接算的：单条连接拉 52MB 的 FLAC 根本喂不饱播放器，
// 会一直缓冲没声音。所以每个请求拆成 1MB 分片、6 条连接并行拉，
// 分片按顺序拼好立刻喂给 AVPlayer（边下边播）。
// 首选请求头被拒（401/403）时，自动换备用请求头整批重试一次。
final class CloudStreamLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate {
    private let remoteURL: URL
    private var headers: [String: String]
    private let alternateHeaders: [String: String]?
    private var triedAlternate = false
    private let fileSize: Int64
    private let fileName: String
    var onProgress: ((Int64) -> Void)?
    var onError: ((String) -> Void)?

    /// 资源加载回调和网络回调共用同一条串行队列，避免状态竞态。
    let queue = DispatchQueue(label: "beans.cloud.stream")

    private let pieceSize: Int64 = 1024 * 1024
    private let maxParallel = 6

    private final class Context {
        let request: AVAssetResourceLoadingRequest
        let offset: Int64
        var wanted: Int64
        var delivered: Int64 = 0
        var nextFetchPiece = 0
        var deliverPiece = 0
        var buffered: [Int: Data] = [:]
        var attempts: [Int: Int] = [:]
        var finished = false
        var cancelled = false
        init(request: AVAssetResourceLoadingRequest, offset: Int64, wanted: Int64) {
            self.request = request
            self.offset = offset
            self.wanted = wanted
        }
    }

    private final class PieceState {
        let context: Context
        let piece: Int
        let expected: Int64
        var buffer = Data()
        var skip: Int64 = 0
        var httpCode = 0
        init(context: Context, piece: Int, expected: Int64) {
            self.context = context
            self.piece = piece
            self.expected = expected
        }
    }

    private var contexts: [Context] = []
    private var pieceStates: [Int: PieceState] = [:]
    private var session: URLSession?
    private var totalResponded: Int64 = 0
    private var lastProgressNotice: Int64 = 0
    private var errorNotified = false
    private var invalidated = false

    init(remoteURL: URL, headers: [String: String], alternateHeaders: [String: String]? = nil,
         fileSize: Int64, fileName: String) {
        self.remoteURL = remoteURL
        self.headers = headers
        self.alternateHeaders = alternateHeaders
        self.fileSize = fileSize
        self.fileName = fileName
        super.init()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 3600
        config.httpMaximumConnectionsPerHost = 8
        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 1
        opQueue.underlyingQueue = queue
        session = URLSession(configuration: config, delegate: self, delegateQueue: opQueue)
    }

    func cancelAll() {
        queue.async { [weak self] in
            guard let self else { return }
            self.invalidated = true
            for context in self.contexts { context.cancelled = true }
            self.contexts.removeAll()
            // 先摘掉状态再取消任务，取消回调进来时查不到状态会被忽略
            let states = Array(self.pieceStates.values)
            self.pieceStates.removeAll()
            _ = states
            self.session?.invalidateAndCancel()
            self.session = nil
        }
    }

    private var contentType: String {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "flac": return "org.xiph.flac"
        case "mp3": return "public.mp3"
        case "m4a", "aac": return "public.aac-audio"
        case "wav": return "com.microsoft.waveform-audio"
        case "ogg": return "org.xiph.ogg-audio"
        case "ape": return "public.audio"
        default:
            let ext = (fileName as NSString).pathExtension.lowercased()
            if let type = UTType(filenameExtension: ext), !type.identifier.hasPrefix("dyn.") {
                return type.identifier
            }
            return "public.audio"
        }
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let dataRequest = loadingRequest.dataRequest else { return false }
        let offset = dataRequest.requestedOffset
        let wanted: Int64
        if dataRequest.requestsAllDataToEndOfResource {
            wanted = fileSize > offset ? fileSize - offset : Int64.max / 4
        } else {
            wanted = Int64(dataRequest.requestedLength)
        }
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = contentType
            if fileSize > 0 { info.contentLength = fileSize }
            info.isByteRangeAccessSupported = true
        }
        let context = Context(request: loadingRequest, offset: offset, wanted: wanted)
        contexts.append(context)
        schedule(context)
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        for context in contexts where context.request === loadingRequest {
            context.cancelled = true
            cancelPieces(of: context)
        }
        contexts.removeAll { $0.request === loadingRequest }
    }

    // MARK: 分片调度（都在 queue 上跑）

    private func activeCount(of context: Context) -> Int {
        pieceStates.values.filter { $0.context === context }.count
    }

    private func schedule(_ context: Context) {
        guard !invalidated, !context.cancelled, !context.finished else { return }
        while activeCount(of: context) < maxParallel {
            while context.buffered[context.nextFetchPiece] != nil {
                context.nextFetchPiece += 1
            }
            let pieceStart = Int64(context.nextFetchPiece) * pieceSize
            guard pieceStart < context.wanted else { return }
            let piece = context.nextFetchPiece
            context.nextFetchPiece += 1
            startPiece(context, piece: piece)
        }
    }

    private func startPiece(_ context: Context, piece: Int) {
        guard let session, !invalidated, !context.cancelled, !context.finished else { return }
        let pieceStart = Int64(piece) * pieceSize
        let expected = min(pieceSize, context.wanted - pieceStart)
        guard expected > 0 else { return }
        let start = context.offset + pieceStart
        var req = URLRequest(url: remoteURL)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if expected >= Int64.max / 8 {
            req.setValue("bytes=\(start)-", forHTTPHeaderField: "Range")
        } else {
            req.setValue("bytes=\(start)-\(start + expected - 1)", forHTTPHeaderField: "Range")
        }
        let task = session.dataTask(with: req)
        pieceStates[task.taskIdentifier] = PieceState(context: context, piece: piece, expected: expected)
        task.resume()
    }

    private func cancelPieces(of context: Context) {
        let ids = pieceStates.filter { $0.value.context === context }.map { $0.key }
        for id in ids { pieceStates.removeValue(forKey: id) }
        session?.getAllTasks { tasks in
            for task in tasks where ids.contains(task.taskIdentifier) {
                task.cancel()
            }
        }
    }

    private func deliver(_ context: Context) {
        while let data = context.buffered[context.deliverPiece] {
            context.buffered.removeValue(forKey: context.deliverPiece)
            context.deliverPiece += 1
            context.request.dataRequest?.respond(with: data)
            context.delivered += Int64(data.count)
            totalResponded += Int64(data.count)
            if lastProgressNotice == 0 || totalResponded - lastProgressNotice >= 256 * 1024 {
                lastProgressNotice = totalResponded
                onProgress?(totalResponded)
            }
            if context.delivered >= context.wanted {
                context.finished = true
                context.request.finishLoading()
                cancelPieces(of: context)
                contexts.removeAll { $0 === context }
                return
            }
        }
        schedule(context)
    }

    private func fail(_ context: Context, message: String) {
        guard !context.finished, !context.cancelled else { return }
        context.finished = true
        cancelPieces(of: context)
        contexts.removeAll { $0 === context }
        if !errorNotified {
            errorNotified = true
            onError?(message)
        }
        context.request.finishLoading(with: NSError(
            domain: "BeansCloud", code: -1,
            userInfo: [NSLocalizedDescriptionKey: message]))
    }

    /// 首选请求头被拒：换备用请求头，把没拉完的分片整批重拉。
    private func switchToAlternateHeaders() {
        guard let alternateHeaders, !triedAlternate else { return }
        triedAlternate = true
        headers = alternateHeaders
        for context in contexts where !context.finished && !context.cancelled {
            cancelPieces(of: context)
            context.attempts.removeAll()
            context.nextFetchPiece = context.deliverPiece
            schedule(context)
        }
    }

    private func retryOrFail(_ state: PieceState, message: String) {
        let context = state.context
        guard !context.finished, !context.cancelled, !invalidated else { return }
        let attempts = (context.attempts[state.piece] ?? 0) + 1
        context.attempts[state.piece] = attempts
        if attempts <= 3 {
            startPiece(context, piece: state.piece)
        } else {
            fail(context, message: message)
        }
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let state = pieceStates[dataTask.taskIdentifier] else {
            completionHandler(.cancel)
            return
        }
        let http = response as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        state.httpCode = code
        if code == 401 || code == 403, alternateHeaders != nil, !triedAlternate {
            pieceStates.removeValue(forKey: dataTask.taskIdentifier)
            completionHandler(.cancel)
            switchToAlternateHeaders()
            return
        }
        guard code == 200 || code == 206 else {
            pieceStates.removeValue(forKey: dataTask.taskIdentifier)
            completionHandler(.cancel)
            if code == 416 {
                // 请求位置已到文件尾：把 wanted 收缩到已交付处正常结束
                let context = state.context
                context.wanted = context.delivered
                if context.delivered > 0 || context.deliverPiece > 0 {
                    context.finished = true
                    context.request.finishLoading()
                    cancelPieces(of: context)
                    contexts.removeAll { $0 === context }
                } else {
                    fail(context, message: "网盘直链返回 HTTP 416，文件位置不对")
                }
            } else {
                retryOrFail(state, message: "网盘直链返回 HTTP \(code)，可能登录失效或直链受限，重新登录百度再试")
            }
            return
        }
        if code == 200 {
            // 服务端忽略 Range 返回整文件：跳过分片之前的字节
            state.skip = state.context.offset + Int64(state.piece) * pieceSize
        }
        if let info = state.context.request.contentInformationRequest {
            info.contentType = contentType
            var total = fileSize
            if total <= 0, let range = http?.value(forHTTPHeaderField: "Content-Range"),
               let slash = range.lastIndex(of: "/"), let parsed = Int64(range[range.index(after: slash)...]) {
                total = parsed
            }
            if total <= 0, code == 200, response.expectedContentLength > 0 {
                total = response.expectedContentLength
            }
            if total > 0 { info.contentLength = total }
            info.isByteRangeAccessSupported = true
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let state = pieceStates[dataTask.taskIdentifier],
              !state.context.cancelled, !state.context.finished else { return }
        var chunk = data
        if state.skip > 0 {
            if Int64(chunk.count) <= state.skip {
                state.skip -= Int64(chunk.count)
                return
            }
            chunk = chunk.dropFirst(Int(state.skip))
            state.skip = 0
        }
        let room = state.expected - Int64(state.buffer.count)
        guard room > 0 else { return }
        if Int64(chunk.count) > room {
            chunk = chunk.prefix(Int(room))
        }
        state.buffer.append(chunk)
        if Int64(state.buffer.count) >= state.expected {
            pieceStates.removeValue(forKey: dataTask.taskIdentifier)
            dataTask.cancel()
            let context = state.context
            context.buffered[state.piece] = state.buffer
            deliver(context)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let state = pieceStates.removeValue(forKey: task.taskIdentifier) else { return }
        let context = state.context
        guard !context.cancelled, !context.finished, !invalidated else { return }
        if Int64(state.buffer.count) >= state.expected {
            context.buffered[state.piece] = state.buffer
            deliver(context)
            return
        }
        if error == nil, !state.buffer.isEmpty {
            // 服务端提前结束但给了数据：当作最后一片，交付后正常收尾
            let pieceEnd = Int64(state.piece) * pieceSize + Int64(state.buffer.count)
            if pieceEnd < context.wanted { context.wanted = pieceEnd }
            context.buffered[state.piece] = state.buffer
            deliver(context)
            return
        }
        let message = error?.localizedDescription
            ?? "网盘直链提前结束，只收到 \(state.buffer.count / 1024) KB"
        retryOrFail(state, message: message)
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
    @AppStorage("beans.cloud.pan115Cookie") private var pan115Cookie = ""
    @AppStorage("beans.cloud.pan123Token") private var pan123Token = ""
    @AppStorage("beans.cloud.pan123Phone") private var pan123Phone = ""
    @State private var pan123Password = ""
    @State private var showBaiduLogin = false
    @State private var folderStack: [CloudFile] = []
    @State private var showDetail = false
    @AppStorage("beans.cloud.hideUnconnected") private var hideUnconnected = false

    private func isConnected(_ p: CloudProvider) -> Bool {
        switch p {
        case .aliyun: return !aliyunRefresh.isEmpty
        case .baidu: return !baiduCookie.isEmpty
        case .guangya: return !guangyaAccess.isEmpty || !guangyaRefresh.isEmpty
        case .pan115: return !pan115Cookie.isEmpty
        case .pan123: return !pan123Token.isEmpty
        }
    }

    private func connect(_ p: CloudProvider) {
        folderStack = []
        Task {
            switch p {
            case .aliyun:
                await store.loadAliyun(refreshToken: aliyunRefresh.trimmingCharacters(in: .whitespacesAndNewlines))
            case .baidu:
                await store.loadBaidu(cookie: baiduCookie.trimmingCharacters(in: .whitespacesAndNewlines))
            case .guangya:
                if let updated = await store.loadGuangya(access: guangyaAccess, refresh: guangyaRefresh) {
                    guangyaAccess = updated.0
                    guangyaRefresh = updated.1
                }
            case .pan115:
                await store.load115(cookie: pan115Cookie)
            case .pan123:
                await store.load123(token: pan123Token)
            }
        }
    }

    private var providerGrid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("网盘").font(.title2.bold())
                    Text("\(CloudProvider.allCases.filter { isConnected($0) }.count) 个已连接")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    ForEach(CloudProvider.allCases.filter { !hideUnconnected || isConnected($0) }) { p in
                        Button {
                            provider = p
                            store.files = []
                            folderStack = []
                            store.status = ""
                            store.qrImage = nil
                            showDetail = true
                            if isConnected(p) { connect(p) }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: p.iconName)
                                    .font(.title3)
                                    .foregroundStyle(p.iconColor)
                                    .frame(width: 36, height: 36)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(p.rawValue)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                    if isConnected(p) {
                                        Label("已连接", systemImage: "checkmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.green)
                                    } else {
                                        Text("登录")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                            }
                            .padding(14)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20))
                        }
                        .buttonStyle(.plain)
                    }
                }
                Toggle("隐藏未登录的网盘", isOn: $hideUnconnected)
                    .padding(.top, 4)
                if !store.playingName.isEmpty {
                    HStack {
                        Image(systemName: "music.note")
                        Text(store.status.isEmpty ? "正在播放：\(store.playingName)" : store.status).lineLimit(1)
                        Spacer()
                        Button("停止") { store.stop() }
                    }
                    .font(.footnote)
                }
            }
            .padding()
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if showDetail {
                    detailList
                } else {
                    providerGrid
                }
            }
            .sheet(isPresented: $showBaiduLogin) {
                BaiduLoginSheet { cookie in
                    baiduCookie = cookie
                    folderStack = []
                    Task { await store.loadBaidu(cookie: cookie) }
                }
            }
            .navigationTitle(showDetail ? provider.rawValue : "网盘音乐")
            .toolbar {
                if showDetail {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            showDetail = false
                        } label: {
                            Label("网盘", systemImage: "chevron.left")
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private var detailList: some View {
            List {
                Section("登录") {
                    switch provider {
                    case .aliyun:
                        if !aliyunRefresh.isEmpty {
                            Button("连接阿里云盘（已登录）") {
                                folderStack = []
                                Task { await store.loadAliyun(refreshToken: aliyunRefresh.trimmingCharacters(in: .whitespacesAndNewlines)) }
                            }
                        }
                        Button("扫码登录阿里云盘") {
                            folderStack = []
                            Task {
                                if let refresh = await store.loginAliyunQR() {
                                    aliyunRefresh = refresh
                                    await store.loadAliyun(refreshToken: refresh)
                                }
                            }
                        }
                        Text("阿里官方不开放短信验证码给第三方，扫码最省事：二维码出来后可存相册，再用阿里云盘 App 从相册扫，登录一次自动保存。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    case .baidu:
                        if !baiduCookie.isEmpty {
                            Button("连接百度网盘（已登录）") {
                                folderStack = []
                                Task { await store.loadBaidu(cookie: baiduCookie.trimmingCharacters(in: .whitespacesAndNewlines)) }
                            }
                        }
                        Button("打开百度官方登录页（可短信验证码登录）") {
                            showBaiduLogin = true
                        }
                        Text("在官方页里选短信验证码登录，登完点右上角「保存登录」，以后不用再登。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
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
                    case .pan115:
                        if !pan115Cookie.isEmpty {
                            Button("连接 115 网盘（已登录）") {
                                folderStack = []
                                Task { await store.load115(cookie: pan115Cookie) }
                            }
                        }
                        Button("扫码登录 115 网盘") {
                            folderStack = []
                            Task {
                                if let cookie = await store.login115QR() {
                                    pan115Cookie = cookie
                                    await store.load115(cookie: cookie)
                                }
                            }
                        }
                        Text("115 官方不开放短信验证码给第三方，扫码最省事：二维码出来后可存相册，再用 115 App 从相册扫，登录一次自动保存。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    case .pan123:
                        if !pan123Token.isEmpty {
                            Button("连接 123 云盘（已登录）") {
                                folderStack = []
                                Task { await store.load123(token: pan123Token) }
                            }
                        }
                        TextField("手机号", text: $pan123Phone)
                            .keyboardType(.phonePad)
                            .autocorrectionDisabled()
                        SecureField("123 云盘密码", text: $pan123Password)
                        Button("登录 123 云盘") {
                            folderStack = []
                            Task {
                                if let token = await store.login123(phone: pan123Phone, password: pan123Password) {
                                    pan123Token = token
                                    pan123Password = ""
                                    await store.load123(token: token)
                                }
                            }
                        }
                        Text("123 官方不开放短信验证码给第三方，用手机号和密码登录一次，登录状态会保存，密码不保存。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let qrImage = store.qrImage {
                        Image(uiImage: qrImage)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 240)
                            .frame(maxWidth: .infinity)
                        if !store.qrHint.isEmpty {
                            Text(store.qrHint)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Button("保存二维码到相册") {
                            store.saveQRToPhotos()
                        }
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
                                } else if provider == .pan115 {
                                    await store.load115(cookie: pan115Cookie, folderID: parent?.id ?? "0")
                                } else if provider == .pan123 {
                                    await store.load123(token: pan123Token, parentID: parent?.id ?? "0")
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
                                    } else if provider == .pan115 {
                                        await store.load115(cookie: pan115Cookie, folderID: file.id)
                                    } else if provider == .pan123 {
                                        await store.load123(token: pan123Token, parentID: file.id)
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
                                    } else if provider == .pan115 {
                                        await store.play115(file, cookie: pan115Cookie)
                                    } else if provider == .pan123 {
                                        await store.play123(file, token: pan123Token)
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
    }
}


// MARK: - 百度官方登录页（里面可短信验证码登录，登完抓 Cookie 保存）
struct BaiduLoginSheet: View {
    @Environment(\.dismiss) private var dismiss
    var onSaved: (String) -> Void
    @State private var hint = "在下面官方页里登录（可短信验证码），登完点右上角「保存登录」"

    var body: some View {
        NavigationStack {
            VStack {
                Text(hint)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                BaiduLoginWebView()
            }
            .navigationTitle("百度网盘登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存登录") {
                        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                            let wanted = cookies.filter {
                                $0.domain.contains("baidu.com") && ["BDUSS", "STOKEN", "PTOKEN"].contains($0.name)
                            }
                            if wanted.contains(where: { $0.name == "BDUSS" }) {
                                let cookie = wanted.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                                DispatchQueue.main.async {
                                    onSaved(cookie)
                                    dismiss()
                                }
                            } else {
                                DispatchQueue.main.async {
                                    hint = "还没检测到登录成功，先在下面登完（看到百度网盘首页）再点「保存登录」"
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

struct BaiduLoginWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView()
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        if let url = URL(string: "https://wappass.baidu.com/passport/?login&tpl=netdisk&u=https%3A%2F%2Fpan.baidu.com%2Fwap%2Fhome") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
