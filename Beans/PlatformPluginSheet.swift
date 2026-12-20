import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 平台插件页（2026-12-20 用户截图要求，仿 Coda「插件」页）：
/// 已安装列表 + 安装插件（从文件安装 / 从网址安装 / 插件源）。
/// 注意：这是平台插件，不是音源插件；音源插件在页面底部单独入口。
/// Beans 内置平台直接启用；导入的 .codaplugin 先存本地，
/// 插件运行时（先酷我、再 Apple Music，不加 Spotify）为下一大批，
/// 导入的插件在运行时接通前标注「已导入」，不假装已启用。
struct PlatformPluginSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var imported: [ImportedPlatformPlugin] = []
    @State private var showFilePicker = false
    @State private var showURLInstall = false
    @State private var installURLText = ""
    @State private var showSource = false
    @State private var showSourceManager = false
    @State private var statusText: String?

    /// Beans 已原生接入并启用的平台；酷我目前只有搜索/热门，
    /// Apple Music、咪咕、映匣靠平台插件运行时接入（下一大批）。
    private let builtInPlatforms: [(name: String, detail: String)] = [
        ("波点音乐", "波点音乐 · Beans 内置 · 启用"),
        ("酷狗音乐", "酷狗音乐 · Beans 内置 · 启用"),
        ("酷我音乐", "酷我音乐 · Beans 内置搜索/热门 · 启用"),
        ("汽水音乐", "汽水音乐 · Beans 内置 · 启用"),
        ("网易云音乐", "网易云音乐 · Beans 内置 · 启用"),
        ("QQ 音乐", "QQ 音乐 · Beans 内置 · 启用"),
        ("哔哩哔哩", "哔哩哔哩 · Beans 内置 · 启用"),
    ]

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if let statusText {
                        Text(statusText)
                            .font(BeansFont.appFont(13, .medium))
                            .foregroundStyle(Color.beansAmber)
                    }

                    sectionTitle("已安装")
                    card {
                        ForEach(Array(builtInPlatforms.enumerated()), id: \.element.name) { index, platform in
                            pluginRow(
                                name: platform.name,
                                detail: platform.detail,
                                enabled: true
                            )
                            if index < builtInPlatforms.count - 1 || !imported.isEmpty {
                                divider
                            }
                        }
                        ForEach(Array(imported.enumerated()), id: \.element.id) { index, plugin in
                            pluginRow(
                                name: plugin.name,
                                detail: "平台插件 · 已导入，运行时接通后启用",
                                enabled: false
                            )
                            if index < imported.count - 1 {
                                divider
                            }
                        }
                    }

                    sectionTitle("安装插件")
                    card {
                        installRow(icon: "doc.badge.plus", title: "从文件安装…") {
                            showFilePicker = true
                        }
                        divider
                        installRow(icon: "link.badge.plus", title: "从网址安装…") {
                            showURLInstall = true
                        }
                        divider
                        installRow(icon: "shippingbox", title: "插件源", chevron: true) {
                            showSource = true
                        }
                    }

                    sectionTitle("音源插件")
                    card {
                        installRow(icon: "waveform", title: "音源插件导入 / 管理", chevron: true) {
                            showSourceManager = true
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
                .beansAdaptiveContentWidth()
            }
            .background(GlassBackdrop())
            .navigationTitle("插件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
        .onAppear { reloadImported() }
        .fullScreenCover(isPresented: $showFilePicker) {
            PlatformPluginDocumentPicker(
                onPick: { url in
                    showFilePicker = false
                    importPluginFile(url)
                },
                onCancel: { showFilePicker = false }
            )
            .ignoresSafeArea()
        }
        .alert("从网址安装", isPresented: $showURLInstall) {
            TextField("插件文件网址（.codaplugin）", text: $installURLText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("取消", role: .cancel) {}
            Button("安装") { installFromURLText() }
        }
        .sheet(isPresented: $showSource) {
            PlatformPluginSourceSheet { name in
                statusText = "已导入平台插件：\(name)"
                reloadImported()
            }
        }
        .sheet(isPresented: $showSourceManager) {
            ThirdPartySourceManagerSheet()
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(BeansFont.appFont(15, .semibold))
            .foregroundStyle(Color.beansComment)
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .padding(.horizontal, 16)
            .background {
                BeansGlass(shape: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
            .beansCardShadow(radius: 8, y: 3)
    }

    private var divider: some View {
        Divider().overlay(Color.beansComment.opacity(0.15))
    }

    private func pluginRow(name: String, detail: String, enabled: Bool) -> some View {
        HStack(spacing: 12) {
            Circle()
                .fill(enabled ? Color.green : Color.beansComment.opacity(0.5))
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                    .font(BeansFont.appFont(16, .medium))
                    .foregroundStyle(Color.beansLabel)
                Text(detail)
                    .font(BeansFont.appFont(12))
                    .foregroundStyle(Color.beansComment)
            }
            Spacer()
        }
        .padding(.vertical, 13)
    }

    private func installRow(icon: String, title: String, chevron: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button {
            BeansHaptics.tap()
            action()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.beansAmber)
                    .frame(width: 26)
                Text(title)
                    .font(BeansFont.appFont(16, .medium))
                    .foregroundStyle(Color.beansLabel)
                Spacer()
                if chevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.beansComment.opacity(0.65))
                }
            }
            .padding(.vertical, 15)
            .contentShape(Rectangle())
        }
        .buttonStyle(GlassPressButtonStyle(scale: 0.98))
    }

    private func reloadImported() {
        imported = PlatformPluginStore.importedPlugins()
    }

    private func importPluginFile(_ url: URL) {
        do {
            let name = try PlatformPluginStore.importFile(at: url)
            statusText = "已导入平台插件：\(name)"
            reloadImported()
        } catch {
            statusText = "导入失败：\(error.localizedDescription)"
        }
    }

    private func installFromURLText() {
        let text = installURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text), url.scheme?.hasPrefix("http") == true else {
            statusText = "网址不对，粘贴 .codaplugin 的完整网址"
            return
        }
        statusText = "正在下载插件…"
        Task { @MainActor in
            do {
                let name = try await PlatformPluginStore.install(from: url)
                statusText = "已导入平台插件：\(name)"
                reloadImported()
            } catch {
                statusText = "下载失败：\(error.localizedDescription)"
            }
        }
    }
}

/// 插件源页：填插件源地址（index.json），列出平台插件，点「安装」下载导入。
/// 默认源为公开的 Coda 插件源；Spotify 按用户要求不显示、不安装。
private struct PlatformPluginSourceSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onInstalled: (String) -> Void

    @AppStorage("beans.platformPluginSourceURL")
    private var sourceURLText = "https://raw.githubusercontent.com/GJY1026/coda-plugins/main/index.json"
    @State private var entries: [PlatformPluginSourceEntry] = []
    @State private var loading = false
    @State private var statusText: String?
    @State private var installingID: String?

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    TextField("插件源地址", text: $sourceURLText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(BeansFont.appFont(13))
                        .padding(12)
                        .background {
                            BeansGlass(shape: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                    Button {
                        loadSource()
                    } label: {
                        HStack {
                            if loading { ProgressView().controlSize(.small) }
                            Text(loading ? "正在加载插件源…" : "加载插件源")
                                .font(BeansFont.appFont(15, .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(GlassPressButtonStyle(scale: 0.98))

                    if let statusText {
                        Text(statusText)
                            .font(BeansFont.appFont(13))
                            .foregroundStyle(Color.beansAmber)
                    }

                    ForEach(entries) { entry in
                        HStack(alignment: .top, spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(entry.name) \(entry.version)")
                                    .font(BeansFont.appFont(16, .semibold))
                                    .foregroundStyle(Color.beansLabel)
                                if !entry.description.isEmpty {
                                    Text(entry.description)
                                        .font(BeansFont.appFont(12))
                                        .foregroundStyle(Color.beansComment)
                                        .lineLimit(3)
                                }
                            }
                            Spacer()
                            Button {
                                install(entry)
                            } label: {
                                Text(installingID == entry.id ? "安装中…" : "安装")
                                    .font(BeansFont.appFont(15, .semibold))
                                    .foregroundStyle(Color.beansAmber)
                            }
                            .disabled(installingID != nil)
                        }
                        .padding(16)
                        .background {
                            BeansGlass(shape: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
                .beansAdaptiveContentWidth()
            }
            .background(GlassBackdrop())
            .navigationTitle("插件源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
        .onAppear {
            if entries.isEmpty { loadSource() }
        }
    }

    private func loadSource() {
        let text = sourceURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text), url.scheme?.hasPrefix("http") == true else {
            statusText = "插件源地址不对"
            return
        }
        loading = true
        statusText = nil
        Task { @MainActor in
            defer { loading = false }
            do {
                entries = try await PlatformPluginStore.fetchSourceEntries(from: url)
                if entries.isEmpty {
                    statusText = "插件源里没有可安装的平台插件"
                }
            } catch {
                statusText = "加载失败：\(error.localizedDescription)"
            }
        }
    }

    private func install(_ entry: PlatformPluginSourceEntry) {
        guard let url = URL(string: entry.url) else {
            statusText = "插件下载地址不对"
            return
        }
        installingID = entry.id
        Task { @MainActor in
            defer { installingID = nil }
            do {
                let name = try await PlatformPluginStore.install(from: url)
                statusText = "已导入平台插件：\(name)"
                onInstalled(name)
            } catch {
                statusText = "安装失败：\(error.localizedDescription)"
            }
        }
    }
}

struct ImportedPlatformPlugin: Identifiable {
    let id: String
    let name: String
}

struct PlatformPluginSourceEntry: Identifiable {
    let id: String
    let name: String
    let version: String
    let description: String
    let url: String
}

/// 平台插件本地存储：导入的 .codaplugin 存 Documents/PlatformPlugins。
enum PlatformPluginStore {
    private static var directory: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("PlatformPlugins", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func importedPlugins() -> [ImportedPlatformPlugin] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension.lowercased() == "codaplugin" }
            .map {
                ImportedPlatformPlugin(
                    id: $0.lastPathComponent,
                    name: $0.deletingPathExtension().lastPathComponent
                )
            }
            .sorted { $0.name < $1.name }
    }

    @discardableResult
    static func importFile(at url: URL) throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let destination = directory.appendingPathComponent(url.lastPathComponent)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: url, to: destination)
        return destination.deletingPathExtension().lastPathComponent
    }

    @discardableResult
    static func install(from url: URL) async throws -> String {
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(domain: "PlatformPlugin", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "服务器返回 \(http.statusCode)"])
        }
        var fileName = url.lastPathComponent
        if !fileName.lowercased().hasSuffix(".codaplugin") {
            fileName += ".codaplugin"
        }
        let destination = directory.appendingPathComponent(fileName)
        try data.write(to: destination, options: .atomic)
        return destination.deletingPathExtension().lastPathComponent
    }

    static func fetchSourceEntries(from url: URL) async throws -> [PlatformPluginSourceEntry] {
        let (data, _) = try await URLSession.shared.data(from: url)
        let object = try JSONSerialization.jsonObject(with: data)
        let root = object as? [String: Any] ?? [:]
        let plugins = root["plugins"] as? [[String: Any]] ?? []
        return plugins.compactMap { item in
            let id = item["id"] as? String ?? ""
            let name = item["name"] as? String ?? ""
            let downloadURL = item["url"] as? String ?? ""
            guard !name.isEmpty, !downloadURL.isEmpty else { return nil }
            // 用户明确不要 Spotify，不显示、不安装。
            if id.lowercased().contains("spotify") || name.lowercased().contains("spotify") {
                return nil
            }
            return PlatformPluginSourceEntry(
                id: id.isEmpty ? name : id,
                name: name,
                version: item["version"] as? String ?? "",
                description: item["description"] as? String ?? "",
                url: downloadURL
            )
        }
    }
}

private struct PlatformPluginDocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.item],
            asCopy: true
        )
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: PlatformPluginDocumentPicker
        init(_ parent: PlatformPluginDocumentPicker) { self.parent = parent }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            parent.onPick(url)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.onCancel()
        }
    }
}
