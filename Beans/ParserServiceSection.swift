import SwiftUI

/// 解析服务（build51，用户 2026-12-21 截图规格：「觉得有用就搬」）：
/// Beans 的解析线路写死在 PublicMasterLines 里、没有远程线路配置，
/// 所以不搬对方的「更新线路配置/配置版本」，只搬有用的部分——
/// 各条线路一键检测通不通 + 耗时，播不了时先分清是线路挂了还是歌的问题。
struct ParserServiceSection: View {
    @State private var expanded = false
    @State private var checking = false
    @State private var results: [String: LineResult] = [:]
    @State private var lastCheckedAt: Date?

    private struct Line: Identifiable {
        let id: String
        let name: String
        let detail: String
        let url: String
    }

    private struct LineResult {
        let ok: Bool
        let milliseconds: Int
        let note: String
    }

    /// 与 PublicMasterLines 实际取流地址一一对应，改线路时同步改这里。
    private let lines: [Line] = [
        Line(id: "qq", name: "线路一 · QQ 母带线", detail: "公开线 RS01 母带档",
             url: "https://api.vkeys.cn/music/tencent/song/link"),
        Line(id: "netease-main", name: "线路二 · 网易母带线（主）", detail: "jymaster 解析",
             url: "https://music.haitangw.cc/music/wy_song_kw.php"),
        Line(id: "netease-backup", name: "线路三 · 网易母带线（备）", detail: "jymaster 解析",
             url: "https://musicapi.haitangw.net/music/wy_song_kw.php"),
        Line(id: "kugou", name: "线路四 · 酷狗无损线", detail: "封顶无损，最后兜底",
             url: "https://music.haitangw.cc/music/kg_song_kw.php"),
        Line(id: "kuwo", name: "线路五 · 酷我无损线", detail: "封顶无损，最后兜底",
             url: "https://music.haitangw.cc/music/kw.php"),
        Line(id: "migu", name: "线路六 · 咪咕官方线", detail: "SQ 封顶，最后兜底",
             url: "https://app.c.nf.migu.cn/MIGUM2.0/v2.0/content/listen-url"),
        Line(id: "qishui", name: "线路七 · 汽水 SEO 线", detail: "high 封顶，最后兜底",
             url: "https://beta-luna.douyin.com/luna/h5/seo_track"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                BeansHaptics.select()
                withAnimation(.easeInOut(duration: 0.22)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.beansAmber)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("解析服务")
                            .font(BeansFont.appFont(15))
                            .foregroundStyle(Color.beansLabel)
                        Text(summaryText)
                            .font(BeansFont.appFont(11))
                            .foregroundStyle(Color.beansComment)
                    }
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.beansComment.opacity(0.6))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                Button {
                    checkAllLines()
                } label: {
                    HStack(spacing: 8) {
                        if checking { ProgressView().controlSize(.small) }
                        Text(checking ? "正在检测…" : "检测线路")
                            .font(BeansFont.appFont(14, .semibold))
                            .foregroundStyle(Color.beansAmber)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(checking)

                Text("检测的是每条线路接口通不通和耗时，不代表每首歌都能播；不通时右边写明原因。")
                    .font(BeansFont.appFont(11))
                    .foregroundStyle(Color.beansComment)

                ForEach(lines) { line in
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(line.name)
                                .font(BeansFont.appFont(13, .medium))
                                .foregroundStyle(Color.beansLabel)
                            Text(line.detail)
                                .font(BeansFont.appFont(11))
                                .foregroundStyle(Color.beansComment)
                        }
                        Spacer()
                        resultText(for: line)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private var summaryText: String {
        if checking { return "正在检测线路…" }
        guard let lastCheckedAt else { return "各条解析线路通不通，一键检测" }
        let okCount = results.values.filter(\.ok).count
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return "上次检测 \(formatter.string(from: lastCheckedAt)) · \(okCount)/\(lines.count) 条通"
    }

    @ViewBuilder
    private func resultText(for line: Line) -> some View {
        if checking, results[line.id] == nil {
            Text("检测中…")
                .font(BeansFont.appFont(12))
                .foregroundStyle(Color.beansComment)
        } else if let result = results[line.id] {
            Text(result.ok ? "通 · \(result.milliseconds)ms" : "不通 · \(result.note)")
                .font(BeansFont.appFont(12, .medium))
                .foregroundStyle(result.ok ? Color.green : Color.red)
                .multilineTextAlignment(.trailing)
        } else {
            Text("未检测")
                .font(BeansFont.appFont(12))
                .foregroundStyle(Color.beansComment)
        }
    }

    private func checkAllLines() {
        guard !checking else { return }
        BeansHaptics.tap()
        checking = true
        results = [:]
        Task { @MainActor in
            await withTaskGroup(of: (String, LineResult).self) { group in
                for line in lines {
                    group.addTask { (line.id, await Self.probe(line.url)) }
                }
                for await (id, result) in group {
                    results[id] = result
                }
            }
            lastCheckedAt = Date()
            checking = false
            let okCount = results.values.filter(\.ok).count
            BeansLogger.shared.log("解析线路检测：\(okCount)/\(lines.count) 条通", level: .info)
        }
    }

    /// 探活：接口有 HTTP 响应就算通（没带歌曲参数时返回错误码也说明
    /// 线路活着）；连不上/超时才算不通，并写明原因。
    private static func probe(_ urlText: String) async -> LineResult {
        guard let url = URL(string: urlText) else {
            return LineResult(ok: false, milliseconds: 0, note: "地址不对")
        }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let start = Date()
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            if let http = response as? HTTPURLResponse {
                return LineResult(ok: true, milliseconds: ms, note: "HTTP \(http.statusCode)")
            }
            return LineResult(ok: true, milliseconds: ms, note: "")
        } catch {
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            let note: String
            if let urlError = error as? URLError {
                switch urlError.code {
                case .timedOut: note = "超时"
                case .notConnectedToInternet: note = "没网络"
                case .cannotFindHost, .dnsLookupFailed: note = "域名解析失败"
                case .cannotConnectToHost: note = "连不上服务器"
                case .secureConnectionFailed: note = "证书/SSL 失败"
                default: note = "网络错误 \(urlError.code.rawValue)"
                }
            } else {
                note = error.localizedDescription
            }
            return LineResult(ok: false, milliseconds: ms, note: note)
        }
    }
}
