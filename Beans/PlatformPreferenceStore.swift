import SwiftUI
import Combine

/// 用户选择需要显示的平台。只控制入口可见性，不删除平台能力。
final class PlatformPreferenceStore: ObservableObject {
    static let shared = PlatformPreferenceStore()

    private static let key = "beans.enabledPlatforms.v1"
    private static let orderKey = "beans.platformOrder.v1"
    private static let orderIDsKey = "beans.platformOrderIDs.v2"

    @Published private(set) var selectedRaw: Set<String>
    @Published var orderedRaw: [String]
    /// 全平台统一顺序（插件平台 id，含酷我/Apple Music/映匣等插件带来的平台）。
    /// 「平台显示」与插件/登录列表共用这一份顺序，首页卡片顺序取其中
    /// 内置平台的相对顺序（orderedRaw 与它同步），不再各排各的。
    @Published var platformOrderIDs: [String]

    /// 仅隐藏页面顶部的平台切换控件，不影响平台启用状态或后台加载能力。
    static let hidePickerKey = "beans.hidePlatformPicker"

    var changes: AnyPublisher<Set<String>, Never> { $selectedRaw.eraseToAnyPublisher() }

    private init() {
        let saved = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
        var selected = saved.isEmpty
            ? Set(SearchProvider.allCases.map(\.rawValue))
            : Set(saved.map(Self.migrateRawValue))
        if !saved.isEmpty, !UserDefaults.standard.bool(forKey: "beans.platforms.migrated.bilibili.v1") {
            selected.insert(SearchProvider.bilibili.rawValue)
            UserDefaults.standard.set(true, forKey: "beans.platforms.migrated.bilibili.v1")
        }
        if !saved.isEmpty, !UserDefaults.standard.bool(forKey: "beans.platforms.migrated.bodian.v1") {
            selected.insert(SearchProvider.bodian.rawValue)
            UserDefaults.standard.set(true, forKey: "beans.platforms.migrated.bodian.v1")
        }
        selectedRaw = selected
        orderedRaw = UserDefaults.standard.stringArray(forKey: Self.orderKey)?
            .map(Self.migrateRawValue) ?? []
        platformOrderIDs = UserDefaults.standard.stringArray(forKey: Self.orderIDsKey) ?? []
        normalize()
        normalizeOrder()
        if platformOrderIDs.isEmpty {
            platformOrderIDs = orderedRaw.compactMap {
                SearchProvider(rawValue: $0)?.pluginPlatformID
            }
        }
    }

    var enabledSearchProviders: [SearchProvider] {
        let list = orderedSearchProviders.filter { selectedRaw.contains($0.rawValue) }
        return list.isEmpty ? [.netease] : list
    }

    var enabledLibraryProviders: [LibraryProvider] {
        let providers = enabledSearchProviders.filter { $0 != .qishui && $0 != .bodian }.compactMap { provider in
            LibraryProvider(rawValue: provider.rawValue)
        }
        return providers.isEmpty ? [.netease] : providers
    }

    var summaryText: String {
        enabledSearchProviders.map(\.rawValue).joined(separator: " / ")
    }

    func isEnabled(_ provider: SearchProvider) -> Bool {
        selectedRaw.contains(provider.rawValue)
    }

    func isEnabled(_ provider: LibraryProvider) -> Bool {
        isEnabled(provider.searchProvider)
    }

    func set(_ provider: SearchProvider, enabled: Bool) {
        if enabled {
            selectedRaw.insert(provider.rawValue)
        } else if selectedRaw.count > 1 {
            selectedRaw.remove(provider.rawValue)
        }
        normalize()
        save()
    }

    func ensureVisible(_ provider: SearchProvider) -> SearchProvider {
        isEnabled(provider) ? provider : enabledSearchProviders.first ?? .netease
    }

    func ensureVisible(_ provider: LibraryProvider) -> LibraryProvider {
        enabledLibraryProviders.contains(provider) ? provider : enabledLibraryProviders.first ?? .netease
    }

    func resetToDefault() {
        selectedRaw = Set(SearchProvider.allCases.map(\.rawValue))
        resetOrder()
        save()
    }

    func applyRemoteEnabledProviders(_ providers: [SearchProvider]) {
        let values = Set(providers.map(\.rawValue))
        guard !values.isEmpty else { return }
        selectedRaw = values
        normalize()
        save()
        objectWillChange.send()
    }

    func resetOrder() {
        orderedRaw = SearchProvider.allCases.map(\.rawValue)
        platformOrderIDs = SearchProvider.allCases.map(\.pluginPlatformID)
        saveOrder()
        saveOrderIDs()
        objectWillChange.send()
    }

    /// 按统一顺序排现有全平台；新装插件带来的平台自动补到末尾。
    func orderedPlatformIDs(existing: [String]) -> [String] {
        var result = platformOrderIDs.filter { existing.contains($0) }
        for id in existing where !result.contains(id) {
            result.append(id)
        }
        return result
    }

    /// 「平台显示」里拖动任意平台（含插件平台）：统一顺序与首页
    /// 内置平台顺序一起更新。
    func movePlatform(id: String, to targetID: String, existing: [String]) {
        guard id != targetID else { return }
        var ids = orderedPlatformIDs(existing: existing)
        guard let from = ids.firstIndex(of: id),
              let to = ids.firstIndex(of: targetID) else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            ids.move(fromOffsets: IndexSet(integer: from),
                     toOffset: to > from ? to + 1 : to)
        }
        platformOrderIDs = ids
        saveOrderIDs()
        syncOrderedRaw(from: ids)
        objectWillChange.send()
    }

    private func syncOrderedRaw(from ids: [String]) {
        var raw = ids.compactMap { SearchProvider(pluginPlatformID: $0)?.rawValue }
        for provider in SearchProvider.allCases where !raw.contains(provider.rawValue) {
            raw.append(provider.rawValue)
        }
        orderedRaw = raw
        saveOrder()
    }

    private func saveOrderIDs() {
        UserDefaults.standard.set(platformOrderIDs, forKey: Self.orderIDsKey)
    }

    var orderedSearchProviders: [SearchProvider] {
        orderedRaw.compactMap(SearchProvider.init(rawValue:))
    }

    func moveProviders(from offsets: IndexSet, to destination: Int) {
        orderedRaw.move(fromOffsets: offsets, toOffset: destination)
        normalizeOrder()
        saveOrder()
        syncPlatformOrderIDsFromOrderedRaw()
        objectWillChange.send()
    }

    /// 板块排序页只排内置平台：把它们在统一顺序里占的位置按新相对
    /// 顺序回填，插件平台位置不动。
    private func syncPlatformOrderIDsFromOrderedRaw() {
        let searchIDs = orderedRaw.compactMap { SearchProvider(rawValue: $0)?.pluginPlatformID }
        var iterator = searchIDs.makeIterator()
        platformOrderIDs = platformOrderIDs.map { id in
            SearchProvider(pluginPlatformID: id) != nil ? (iterator.next() ?? id) : id
        }
        for id in searchIDs where !platformOrderIDs.contains(id) {
            platformOrderIDs.append(id)
        }
        saveOrderIDs()
    }

    /// 「平台显示」页长按拖动排序（2026-12-20 用户问「这个平台可以调顺序不」）
    func moveProvider(rawValue: String, to targetRawValue: String) {
        guard rawValue != targetRawValue,
              let from = orderedRaw.firstIndex(of: rawValue),
              let to = orderedRaw.firstIndex(of: targetRawValue) else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            orderedRaw.move(fromOffsets: IndexSet(integer: from),
                            toOffset: to > from ? to + 1 : to)
        }
        normalizeOrder()
        saveOrder()
        syncPlatformOrderIDsFromOrderedRaw()
        objectWillChange.send()
    }

    private func normalize() {
        let allowed = Set(SearchProvider.allCases.map(\.rawValue))
        selectedRaw = selectedRaw.intersection(allowed)
        if selectedRaw.isEmpty {
            selectedRaw = [SearchProvider.netease.rawValue]
        }
    }

    private func save() {
        UserDefaults.standard.set(Array(selectedRaw), forKey: Self.key)
    }

    private func normalizeOrder() {
        let defaults = SearchProvider.allCases.map(\.rawValue)
        var result = orderedRaw.filter { defaults.contains($0) }
        for raw in defaults where !result.contains(raw) {
            result.append(raw)
        }
        orderedRaw = result
    }

    private func saveOrder() {
        UserDefaults.standard.set(orderedRaw, forKey: Self.orderKey)
    }

    private static func migrateRawValue(_ raw: String) -> String {
        raw == "网易云" ? SearchProvider.netease.rawValue : raw
    }
}

extension SearchProvider {
    /// 与插件平台体系共用的平台 id（PluginPlatformRegistry.Platform.id）。
    var pluginPlatformID: String {
        switch self {
        case .netease: return "netease"
        case .qq: return "qq"
        case .kugou: return "kugou"
        case .qishui: return "qishui"
        case .bilibili: return "bilibili"
        case .bodian: return "bodian"
        }
    }

    init?(pluginPlatformID: String) {
        guard let match = SearchProvider.allCases.first(where: { $0.pluginPlatformID == pluginPlatformID })
        else { return nil }
        self = match
    }
}

extension LibraryProvider {
    var searchProvider: SearchProvider {
        switch self {
        case .netease: return .netease
        case .qq: return .qq
        case .kugou: return .kugou
        case .qishui: return .qishui
        case .bilibili: return .bilibili
        }
    }
}

/// 「平台显示」：全平台都列出来（内置 + 插件带来的酷我/Apple Music/
/// 映匣等），与插件页、已登录平台同一份名单、同一份顺序。
/// 开关与插件页开关同步：这边隐藏，那边也停用，反之亦然。
struct PlatformPreferencePicker: View {
    @ObservedObject private var store = PlatformPreferenceStore.shared
    @ObservedObject private var registry = PluginPlatformRegistry.shared

    /// 插件注册表还没加载完时先用内置全集占位，不出现空白/只有部分。
    private var displayedPlatforms: [PluginPlatformRegistry.Platform] {
        let platforms = registry.platforms.isEmpty
            ? PluginPlatformRegistry.builtInPlatforms.map { builtIn in
                PluginPlatformRegistry.Platform(
                    id: builtIn.id, name: builtIn.name, shortName: builtIn.short,
                    isBuiltIn: true, pluginID: nil, pluginVersion: nil,
                    enabled: true, runtimeReady: true, runtimeError: nil,
                    pluginNickname: nil
                )
            }
            : registry.platforms
        let ids = store.orderedPlatformIDs(existing: platforms.map(\.id))
        return ids.compactMap { id in platforms.first { $0.id == id } }
    }

    private func isShown(_ platform: PluginPlatformRegistry.Platform) -> Bool {
        if let provider = SearchProvider(pluginPlatformID: platform.id) {
            return store.isEnabled(provider) && platform.enabled
        }
        return platform.enabled
    }

    private func toggle(_ platform: PluginPlatformRegistry.Platform) {
        BeansHaptics.select()
        let target = !isShown(platform)
        if let provider = SearchProvider(pluginPlatformID: platform.id) {
            store.set(provider, enabled: target)
            // 至少保留一个平台时 store 会拒绝关闭，此时插件开关也不动。
            guard store.isEnabled(provider) == target else { return }
        }
        registry.setEnabled(target, platformID: platform.id)
    }

    var body: some View {
        VStack(spacing: 10) {
            ForEach(displayedPlatforms) { platform in
                platformRow(platform)
            }
            Text("点选显示 / 隐藏，长按拖动可调顺序")
                .font(BeansFont.appFont(11))
                .foregroundStyle(Color.beansComment)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 2)
        }
        .onAppear {
            registry.loadIfNeeded()
            Task { await registry.reload() }
        }
    }

    private func platformRow(_ platform: PluginPlatformRegistry.Platform) -> some View {
        let shown = isShown(platform)
        return Button {
            toggle(platform)
        } label: {
            HStack(spacing: 12) {
                platformIcon(platform)
                VStack(alignment: .leading, spacing: 2) {
                    Text(platform.name)
                        .font(BeansFont.appFont(14, .semibold))
                        .foregroundStyle(Color.beansLabel)
                    Text(LocalizedStringKey(shown ? "已显示" : "已隐藏"))
                        .font(BeansFont.appFont(11))
                        .foregroundStyle(Color.beansComment)
                }
                Spacer()
                Image(systemName: shown ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(shown ? Color.beansAmber : Color.beansComment)
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.beansComment.opacity(0.55))
            }
            .padding(12)
            .background {
                ZStack {
                    BeansGlass(shape: RoundedRectangle(cornerRadius: 16, style: .continuous), forceLiquid: true)
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(shown ? Color.beansAmber.opacity(0.14) : Color.clear)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(shown ? Color.beansAmber.opacity(0.35) : Color.beansComment.opacity(0.12), lineWidth: 0.8)
            }
        }
        .buttonStyle(.plain)
        .draggable(platform.id)
        .dropDestination(for: String.self) { items, _ in
            guard let id = items.first else { return false }
            store.movePlatform(id: id, to: platform.id,
                               existing: displayedPlatforms.map(\.id))
            BeansHaptics.select()
            return true
        }
    }

    @ViewBuilder
    private func platformIcon(_ platform: PluginPlatformRegistry.Platform) -> some View {
        if let provider = SearchProvider(pluginPlatformID: platform.id),
           let imageName = provider.brandImageName {
            Image(imageName)
                .resizable()
                .scaledToFit()
                .frame(width: 28, height: 28)
        } else if let provider = SearchProvider(pluginPlatformID: platform.id) {
            Image(systemName: provider.icon)
                .font(.system(size: 18, weight: .semibold))
                .frame(width: 28, height: 28)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.98, green: 0.45, blue: 0.20), Color(red: 0.85, green: 0.25, blue: 0.45)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 28, height: 28)
                Text(String(platform.shortName.prefix(1)))
                    .font(BeansFont.appFont(13, .bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 28, height: 28)
        }
    }
}
