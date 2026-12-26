import SwiftUI
import UIKit
import CiliCiliKit

private enum DiscoverRoute: Hashable {
    case topList(TopList)
    case playlist(Playlist)
    case album(Album)
    case artist(Artist)
    case qqTopList(QQTopInfo)
    case kugouTopList(KugouTopInfo)
    case dailySongs([Song])
    case platformDailySongs([Song], SearchProvider)
    case pluginPlaylistSongs([Song], String)
}

/// 首页听歌模式下方的一个栏目货架（同 Coda：每个平台按自己插件声明的
/// blocks 出栏目，歌曲三行一列横滑，歌单/专辑/歌手封面货架）。
private struct HomeDiscoveryShelf: Identifiable {
    enum Kind {
        case songs([Song])
        case playlists([Playlist])
        case pluginPlaylists([PluginPlatformRegistry.PluginHomePlaylist])
        case albums([Album])
        case artists([Artist])
    }
    let title: String
    let platformID: String
    let platformName: String
    let provider: SearchProvider?
    let kind: Kind
    var id: String { "\(platformID)-\(title)" }
    var songs: [Song] {
        if case .songs(let v) = kind { return v }
        return []
    }
    var isEmpty: Bool {
        switch kind {
        case .songs(let v): return v.isEmpty
        case .playlists(let v): return v.isEmpty
        case .pluginPlaylists(let v): return v.isEmpty
        case .albums(let v): return v.isEmpty
        case .artists(let v): return v.isEmpty
        }
    }
}

/// 栏目头前的平台标（同 Coda AggregateSectionHeader：平台图标 + 栏目标题）。
private struct HomeShelfPlatformMark: View {
    let shelf: HomeDiscoveryShelf

    var body: some View {
        if let provider = shelf.provider, let imageName = provider.brandImageName {
            Image(imageName)
                .resizable()
                .scaledToFit()
                .frame(width: 24, height: 24)
                .clipShape(Circle())
        } else if let provider = shelf.provider {
            Image(systemName: provider.icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(provider.tint, in: Circle())
        } else {
            Text(String(shelf.platformName.prefix(1)))
                .font(BeansFont.appFont(12, .bold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(platformColor, in: Circle())
        }
    }

    private var platformColor: Color {
        switch shelf.platformID {
        case "applemusic": return Color(red: 0.98, green: 0.18, blue: 0.28)
        case "kuwo": return Color(red: 1.0, green: 0.48, blue: 0.09)
        case "migu": return Color(red: 0.92, green: 0.25, blue: 0.55)
        default: return Color(red: 0.45, green: 0.45, blue: 0.50)
        }
    }
}

/// 聚合漫游单平台竞速门：工作和超时谁先到谁恢复 continuation，
/// 只恢复一次；慢请求不阻塞（2026-12-20 build36 点不动修复）。
private final class RoamingBucketGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[Song], Never>?

    init(_ continuation: CheckedContinuation<[Song], Never>) {
        self.continuation = continuation
    }

    func resume(_ songs: [Song]) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: songs)
    }
}

struct DiscoverView: View {
    @EnvironmentObject private var theme: ThemeStore
    @EnvironmentObject private var auth: AuthStore
    @EnvironmentObject private var player: PlayerManager
    @Environment(\.beansUsesSharedRootBackdrop) private var usesSharedRootBackdrop
    @ObservedObject private var platformPrefs = PlatformPreferenceStore.shared

    @State private var topLists: [TopList] = []
    @State private var dailySongs: [Song] = []
    @State private var newAlbums: [Album] = []
    @State private var topArtists: [Artist] = []
    @State private var personalized: [Playlist] = []

    @State private var loading = true
    @State private var errorMessage: String?
    @State private var navigationPath: [DiscoverRoute] = []
    @State private var legacyRoute: DiscoverRoute?
    @State private var recommendationActionLoading: String?
    /// 各平台每日推荐缓存：进首页就后台预拉，点开直接进列表
    /// （2026-12-22 用户反馈每个平台每日都好卡、Coda 一点就开；
    /// 此前点开才现拉网络）。当天内复用，拉不到的不缓存可重试。
    @State private var platformDailyCache: [String: [Song]] = [:]
    /// 聚合漫游自己的加载态：不被其它卡片的 loading 挡住点不动（2026-12-20 用户反馈）。
    @State private var aggregateRoamingLoading = false
    @State private var aggregateRoamingGeneration = 0
    /// 聚合漫游设置页（仿 Coda，2026-12-21 用户截图要求）：
    /// 点横条进页选参与平台与推荐来源，不再点开直接混播。
    @State private var showAggregateRoaming = false
    @State private var aggregateRoamingDisabledIDs: Set<String> = []
    @State private var aggregateRoamingSourceByID: [String: String] = [:]
    /// 首页大卡各平台封面（预载各平台推荐歌的封面，不再纯色，2026-12-20 用户反馈）。
    @State private var platformCardCovers: [String: [URL]] = [:]
    /// 已拉过封面的插件平台签名：新装平台（如咪咕）后签名变化，
    /// 封面要重拉，不能只在首次进首页拉一次（2026-12-21 用户反馈
    /// 新安装的咪咕卡片没有图片）。
    @State private var platformCardCoversSignature = ""
    /// 上次拉封面时间：某平台首拉为空（如汽水）时隔一会儿回首页要重试，
    /// 不能被签名守卫永久挡住（2026-12-21 汽水卡片加载不出来）。
    @State private var platformCardCoversLastAttempt = Date.distantPast
    @State private var qishuiScenes: [QishuiScene] = []
    @State private var showQishuiLogin = false
    @ObservedObject private var qishuiAPI = QishuiMusicAPI.shared
    @State private var showBodianLogin = false
    /// 听歌模式下方栏目（同 Coda）：近期热播/专属好歌/新歌速递/小众宝藏/偶遇心动单曲
    @State private var homeShelves: [HomeDiscoveryShelf] = []
    @State private var qqRadioStations: [QQMusicAPI.QQRadioStation] = []
    @State private var qishuiRadioStations: [QishuiMusicAPI.RadioStation] = []
    @State private var homeShelvesSignature: String?
    @ObservedObject private var bodianAPI = BodianMusicAPI.shared
    @ObservedObject private var pluginRegistry = PluginPlatformRegistry.shared
    @State private var showHomePlatformMenu = false
    @State private var showProfile = false
    @State private var showSectionSort = false
    /// 主页板块顺序（每日推荐 / 排行榜，可自定义）
    @State private var homeOrder = SectionOrderStore.load(SectionOrderStore.homeKey, defaults: SectionOrderStore.homeDefaults)

    /// 主页下方同 Coda：大卡 + 聚合漫游 + 听歌模式 + 各平台栏目货架
    /// （都在 dailySection 内）；Beans 原来的单平台排行榜/新碟上架/歌手
    /// 不再挂在首页尾巴上（2026-12-20 用户要求首页下面和 Coda 一样）。
    private var availableSections: [String] { ["每日推荐"] }
    /// 首页数据源：记住上次选择，下次打开仍保持该平台（默认哔哩哔哩）
    @AppStorage("beans.homeSource") private var homeSourceRaw = SearchProvider.bilibili.rawValue
    /// 每日推荐的旧版横向歌曲卡样式，默认使用新版推荐卡片。
    @AppStorage("beans.home.dailySongsListStyle") private var dailySongsListStyle = false
    /// build57 漫游过滤英文歌开关（聚合漫游设置页）
    @AppStorage(RoamingFeedback.filterEnglishKey) private var roamingFilterEnglish = false
    @State private var roamingDislikedCount = RoamingFeedback.dislikedCount
    @AppStorage("beans.homeGreetingText") private var homeGreetingText = ""
    @AppStorage("beans.homeGreetingSize") private var homeGreetingSize = 30.0
    @AppStorage("beans.homeGreetingHeight") private var homeGreetingHeight = 0.0
    @AppStorage("beans.homeGreetingColorHex") private var homeGreetingColorHex = ""
    @AppStorage("beans.homeGreetingLine1Size") private var homeGreetingLine1Size = 0.0
    @AppStorage("beans.homeGreetingLine2Size") private var homeGreetingLine2Size = 0.0
    @AppStorage("beans.homeGreetingLine3Size") private var homeGreetingLine3Size = 0.0
    @AppStorage("beans.homeGreetingLine1ColorHex") private var homeGreetingLine1ColorHex = ""
    @AppStorage("beans.homeGreetingLine2ColorHex") private var homeGreetingLine2ColorHex = ""
    @AppStorage("beans.homeGreetingLine3ColorHex") private var homeGreetingLine3ColorHex = ""
    @AppStorage("beans.homeGreetingLine1OffsetY") private var homeGreetingLine1OffsetY = 0.0
    @AppStorage("beans.homeGreetingLine2OffsetY") private var homeGreetingLine2OffsetY = 0.0
    @AppStorage("beans.homeGreetingLine3OffsetY") private var homeGreetingLine3OffsetY = 0.0
    @AppStorage("beans.homeGreetingLine1GradientStartHex") private var homeGreetingLine1GradientStartHex = ""
    @AppStorage("beans.homeGreetingLine2GradientStartHex") private var homeGreetingLine2GradientStartHex = ""
    @AppStorage("beans.homeGreetingLine3GradientStartHex") private var homeGreetingLine3GradientStartHex = ""
    @AppStorage("beans.homeGreetingLine1GradientEndHex") private var homeGreetingLine1GradientEndHex = ""
    @AppStorage("beans.homeGreetingLine2GradientEndHex") private var homeGreetingLine2GradientEndHex = ""
    @AppStorage("beans.homeGreetingLine3GradientEndHex") private var homeGreetingLine3GradientEndHex = ""
    @AppStorage("beans.homeGreetingGlowEnabled") private var homeGreetingGlowEnabled = false
    @AppStorage("beans.homeGreetingGlowIntensity") private var homeGreetingGlowIntensity = 0.45
    @AppStorage("beans.homeGreetingUnderline") private var homeGreetingUnderline = false
    @AppStorage("beans.homeGreetingGradient") private var homeGreetingGradient = false
    @AppStorage("beans.homeGreetingGradientStartHex") private var homeGreetingGradientStartHex = ""
    @AppStorage("beans.homeGreetingGradientEndHex") private var homeGreetingGradientEndHex = ""
    @AppStorage("beans.homeGreetingFont") private var homeGreetingFontName = ""
    @AppStorage("beans.homeHideUsername") private var homeHideUsername = false
    @AppStorage("beans.pauseHomeRendering") private var homeRenderingPaused = false
    @AppStorage("beans.homeHeaderHideSort") private var homeHeaderHideSort = false
    @AppStorage("beans.homeHeaderHideRefresh") private var homeHeaderHideRefresh = true
    @AppStorage("beans.homePlatformHintDismissed.v2") private var homePlatformHintDismissed = false
    @AppStorage("beans.homeWallpaperBlur") private var homeWallpaperBlur = 0.0
    @AppStorage("beans.uiStyle") private var uiStyleRaw = BeansUIStyle.liquid.rawValue
    @AppStorage("beans.remoteAnnouncement.enabled") private var remoteAnnouncementEnabled = false
    @AppStorage("beans.remoteAnnouncement.text") private var remoteAnnouncementText = ""
    @AppStorage("beans.remoteAnnouncement.imageURL") private var remoteAnnouncementImageURL = ""
    @AppStorage("beans.remoteAnnouncement.mediaURL") private var remoteAnnouncementMediaURL = ""
    @AppStorage("beans.remoteAnnouncement.mediaType") private var remoteAnnouncementMediaType = ""
    @AppStorage("beans.remoteAnnouncement.textColor") private var remoteAnnouncementTextColor = ""
    @AppStorage("beans.remoteAnnouncement.updatedAt") private var remoteAnnouncementUpdatedAt = ""
    @AppStorage("beans.remoteAnnouncement.homeBannerDismissedKey") private var remoteAnnouncementBannerDismissedKey = ""
    @AppStorage("beans.showSongVIPBadge") private var showSongVIPBadge = true
    private var homeProviders: [SearchProvider] { platformPrefs.enabledSearchProviders }
    /// 首页大卡平台顺序：与「平台显示」/插件页同一份统一顺序。
    private var homeCardPlatformIDs: [String] {
        let existing = pluginRegistry.platforms.filter(\.enabled).map(\.id)
        return platformPrefs.orderedPlatformIDs(existing: existing)
    }
    /// 首页数据源：网易云 / QQ音乐（与搜索页同一控件样式）
    private var source: SearchProvider {
        guard let saved = SearchProvider(rawValue: homeSourceRaw), homeProviders.contains(saved) else {
            return homeProviders.first ?? .netease
        }
        return saved
    }
    private var isNativeClean: Bool { BeansUIStyle(rawValue: uiStyleRaw) == .nativeClean }

    @State private var qqTopLists: [QQTopInfo] = []
    @State private var kugouTopLists: [KugouTopInfo] = []
    /// 排行榜展开状态：收起显示前 3，展开显示前 10
    @State private var ranksExpanded = false
    /// 歌单广场展开状态：收起显示前 6，展开显示全部
    @State private var playlistsExpanded = false
    /// 首页加载去重：SwiftUI 视图刷新时 .task 可能被重复触发，避免网络请求风暴。
    @State private var activeLoadKey: String?
    /// 当前请求令牌：登录切换触发强制刷新时，旧请求即使晚返回也不能覆盖新账号结果。
    @State private var activeLoadToken: UUID?
    @State private var lastLoadedKey = ""
    @State private var lastLoadedAt = Date.distantPast
    /// 登录后让对应平台绕过缓存重新拉取主页数据。
    @State private var forceHomeReload = false
    @State private var homeReloadToken = 0
    /// 首次启动免责声明：确认进入后若加载失败自动刷新
    @AppStorage("beans.disclaimerAccepted") private var disclaimerAccepted = false
    /// 网易云歌单广场当前分类（「全部」展示官方精品歌单）
    @State private var neteaseCat = "全部"
    /// 官方歌单分类列表
    @State private var playlistCats: [String] = []
    /// 网易云歌单广场搜索状态；搜索结果沿用现有歌单卡片和详情路由
    @State private var playlistSearchText = ""
    @State private var playlistSearchResults: [Playlist] = []
    @State private var playlistSearchActive = false
    @State private var playlistSearchLoading = false
    @State private var playlistSearchTask: Task<Void, Never>?

    init() {
        let savedRaw = UserDefaults.standard.string(forKey: "beans.homeSource")
            ?? SearchProvider.bilibili.rawValue
        let savedSource = SearchProvider(rawValue: savedRaw) ?? .bilibili
        let snapshot = DiscoverCache.shared.cached(for: savedSource)
        _topLists = State(initialValue: snapshot?.topLists ?? [])
        _dailySongs = State(initialValue: snapshot?.dailySongs ?? [])
        _newAlbums = State(initialValue: snapshot?.newAlbums ?? [])
        _topArtists = State(initialValue: snapshot?.topArtists ?? [])
        _personalized = State(initialValue: snapshot?.personalized ?? [])
        _qqTopLists = State(initialValue: snapshot?.qqTopLists ?? [])
        _kugouTopLists = State(initialValue: snapshot?.kugouTopLists ?? [])
        _loading = State(initialValue: snapshot == nil || snapshot?.isEmpty == true)
        _aggregateRoamingDisabledIDs = State(initialValue: Set(
            UserDefaults.standard.stringArray(
                forKey: "beans.aggregateRoaming.disabledIDs") ?? []))
        // build57：每日推荐磁盘缓存，冷启动点开秒进，后台再刷新。
        let dailyCache = PlatformDailyDiskCache.load()
        _platformDailyCache = State(initialValue: dailyCache)
        // build79：大卡封面冷开先用上次存的地址上图，不等现拉
        // 9 个平台歌单；缓存里没有的平台拿今日每日缓存的封面补。
        var cardCovers = PlatformCardCoverCache.load()
        let cardKeyByID = [
            "netease": "网易云", "qq": "QQ音乐", "kugou": "酷狗",
            "qishui": "汽水", "bodian": "波点", "kuwo": "酷我",
            "bilibili": "哔哩哔哩", "migu": "咪咕",
            "applemusic": "Apple Music",
        ]
        for (platformID, songs) in dailyCache {
            var seen = Set<String>()
            let urls = songs.compactMap(\.coverURL)
                .filter { seen.insert($0.absoluteString).inserted }
            guard !urls.isEmpty else { continue }
            if cardCovers[platformID] == nil { cardCovers[platformID] = urls }
            if let cardKey = cardKeyByID[platformID],
               cardCovers[cardKey] == nil {
                cardCovers[cardKey] = urls
            }
        }
        _platformCardCovers = State(initialValue: cardCovers)
        _aggregateRoamingSourceByID = State(initialValue:
            UserDefaults.standard.dictionary(
                forKey: "beans.aggregateRoaming.sourceByID") as? [String: String] ?? [:])
    }

    var body: some View {
        if source == .bilibili {
            CiliCiliHomeView(
                platforms: homeProviders.map(\.rawValue),
                selectPlatform: { rawValue in
                    guard SearchProvider(rawValue: rawValue) != nil else { return }
                    homeSourceRaw = rawValue
                }
            )
        } else {
            musicHomeContent
        }
    }

    private var musicHomeContent: some View {
        let _ = theme.accent
        return BeansNavigationStackWithPath(path: $navigationPath) {
        ZStack {
            if !usesSharedRootBackdrop {
                // 主页背景：壁纸/背景色永远在发现页生效（homeMode），同步开启时其他页面也生效
                GlassBackdrop(customColor: theme.customBackground, homeMode: true, wallpaperBlur: CGFloat(homeWallpaperBlur))
            }
            // 实例级 UITabBar 清透风格（固定全透明，无需调节）
            TabBarAppearanceConfigurator()
            if #unavailable(iOS 16.0) {
                NavigationLink(
                    destination: discoverDestination(legacyRoute ?? .dailySongs([])),
                    isActive: Binding(
                        get: { legacyRoute != nil },
                        set: { if !$0 { legacyRoute = nil } }
                    )
                ) {
                    EmptyView()
                }
                .hidden()
            }
            ScrollView {
                if !homeRenderingPaused {
                    ScrollViewReader { proxy in
                    VStack(alignment: .leading, spacing: isNativeClean ? 34 : 26) {
                        header
                        if shouldShowRemoteAnnouncementBanner {
                            remoteAnnouncementBanner
                        }
                        if let errorMessage {
                            ErrorStateView(message: errorMessage) {
                                Task { await load(force: true) }
                            }
                        } else if loading {
                            discoverLoadingState
                        } else {
                            // 板块按用户自定义顺序渲染（可拖拽排序）
                            ForEach(homeOrder.filter { availableSections.contains($0) }, id: \.self) { key in
                                switch key {
                                case "每日推荐":
                                    dailySection
                                        .sectionEntrance(delay: 0)
                                case "新碟上架":
                                    if source != .qq, !newAlbums.isEmpty {
                                        newAlbumsSection
                                            .sectionEntrance(delay: 0.04)
                                    }
                                case "歌手":
                                    if source == .kugou || !topArtists.isEmpty {
                                        artistsSection
                                            .sectionEntrance(delay: 0.08)
                                    }
                                case "排行榜":
                                    if hasRankData { topListsSection.sectionEntrance(delay: 0.12) }
                                default:
                                    EmptyView()
                                }
                            }
                        }
                    }
                    .padding(.horizontal, isNativeClean ? 24 : 16)
                    .padding(.top, isNativeClean ? 32 : 8)
                    .padding(.bottom, 190)
                    .beansAdaptiveContentWidth()
                    }
                }
            }
            .beansScrollIndicatorsHidden()
            .confirmationDialog("主页平台", isPresented: $showHomePlatformMenu, titleVisibility: .visible) {
                homePlatformSelectionMenu
            }
            .task(id: "\(source.rawValue)-\(homeRenderingPaused)-\(homeReloadToken)") {
                guard !homeRenderingPaused else { return }
                let force = forceHomeReload
                let reloadToken = homeReloadToken
                await load(force: force)
                if force, reloadToken == homeReloadToken {
                    forceHomeReload = false
                }
            }
            .onAppear {
                guard !homeRenderingPaused else { return }
                guard let saved = SearchProvider(rawValue: homeSourceRaw), homeProviders.contains(saved) else {
                    homeSourceRaw = (homeProviders.first ?? .netease).rawValue
                    return
                }
            }
            .onReceive(platformPrefs.changes) { _ in
                guard !homeRenderingPaused else { return }
                let next = platformPrefs.ensureVisible(source)
                if next != source {
                    homeSourceRaw = next.rawValue
                }
            }
            .onChange(of: source) { _ in
                guard !homeRenderingPaused else { return }
                clearPlaylistSearch()
                homeOrder = SectionOrderStore.load(SectionOrderStore.homeKey, defaults: availableSections)
            }
            .onChange(of: disclaimerAccepted) { accepted in
                guard !homeRenderingPaused else { return }
                // 免责声明确认进入后：若首页加载失败则自动刷新（无需手动下拉）
                if accepted, errorMessage != nil {
                    Task { await load(force: true) }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .beansNeteaseLoginDidUpdate)) { _ in
                guard !homeRenderingPaused else { return }
                guard platformPrefs.isEnabled(SearchProvider.netease) else { return }
                reloadAfterLoginUpdate(.netease)
            }
            .onReceive(NotificationCenter.default.publisher(for: .beansQQLoginDidUpdate)) { _ in
                guard !homeRenderingPaused else { return }
                guard platformPrefs.isEnabled(SearchProvider.qq) else { return }
                reloadAfterLoginUpdate(.qq)
            }
            .onReceive(NotificationCenter.default.publisher(for: .beansKugouLoginDidUpdate)) { _ in
                guard !homeRenderingPaused else { return }
                guard platformPrefs.isEnabled(SearchProvider.kugou) else { return }
                reloadAfterLoginUpdate(.kugou)
            }
            .sheet(isPresented: $showSectionSort) {
                SectionOrderSheet(
                    title: "主页板块排序",
                    sections: availableSections,
                    order: $homeOrder,
                    platformOrder: Binding(
                        get: { platformPrefs.orderedRaw },
                        set: { platformPrefs.orderedRaw = $0 }
                    )
                )
                    .onDisappear { SectionOrderStore.save(SectionOrderStore.homeKey, homeOrder) }
            }
            .sheet(isPresented: $showAggregateRoaming) {
                aggregateRoamingSheet
            }
            .sheet(isPresented: $showProfile) {
                ProfileView(forceHomeBackdrop: true)
                    .environmentObject(theme)
                    .environmentObject(auth)
                    .environmentObject(player)
                    .modifier(BeansProfileSheetBackground())
            }
        }
            .beansNavigationDestination(for: DiscoverRoute.self) { route in
                discoverDestination(route)
            }
            .beansHomeNavigationBarTransparent()
        }
    }

    @ViewBuilder
    private func discoverDestination(_ route: DiscoverRoute) -> some View {
        switch route {
        case .topList(let topList):
            TopListDetailView(topList: topList)
                .environmentObject(player)
                .environmentObject(auth)
        case .playlist(let playlist):
            PlaylistView(playlist: playlist)
                .environmentObject(player)
                .environmentObject(auth)
        case .album(let album):
            AlbumDetailView(album: album, embeddedInNavigation: true)
                .environmentObject(player)
        case .artist(let artist):
            ArtistHomeSheet(artist: artist, embeddedInNavigation: true)
                .environmentObject(player)
        case .qqTopList(let info):
            QQTopListDetailView(topList: info)
                .environmentObject(player)
                .environmentObject(auth)
        case .kugouTopList(let info):
            KugouTopListDetailView(topList: info)
                .environmentObject(player)
                .environmentObject(auth)
        case .dailySongs(let songs):
            DailySongsSheet(songs: songs, source: source) { refreshedSongs in
                replaceDailySongs(refreshedSongs, for: source)
            }
                .environmentObject(player)
                .environmentObject(auth)
        case .pluginPlaylistSongs(let songs, let title):
            PluginPlaylistSongsView(title: title, songs: songs)
                .environmentObject(player)
        case .platformDailySongs(let songs, let provider):
            DailySongsSheet(songs: songs, source: provider) { refreshedSongs in
                replaceDailySongs(refreshedSongs, for: provider)
            }
                .environmentObject(player)
                .environmentObject(auth)
        }
    }

    private func openRoute(_ route: DiscoverRoute) {
        if #available(iOS 16.0, *) {
            navigationPath.append(route)
        } else {
            legacyRoute = route
        }
    }

    private var remoteAnnouncementBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "megaphone.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.beansAmber)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 8) {
                let mediaURL = remoteAnnouncementMediaURL.isEmpty ? remoteAnnouncementImageURL : remoteAnnouncementMediaURL
                if let url = URL(string: mediaURL), !mediaURL.isEmpty {
                    if remoteAnnouncementMediaType.lowercased() == "video" {
                        AnnouncementVideoView(url: url)
                            .frame(maxWidth: .infinity)
                            .frame(height: 160)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else {
                        AsyncImage(url: url) { phase in
                            if let image = phase.image {
                                image.resizable().scaledToFit()
                            } else if phase.error == nil {
                                ProgressView().frame(maxWidth: .infinity, minHeight: 60)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: 180)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                Text(remoteAnnouncementText)
                    .foregroundStyle(remoteAnnouncementColor)
            }
                .font(BeansFont.appFont(13, .medium))
                .fixedSize(horizontal: false, vertical: true)
            Button {
                BeansHaptics.tap()
                remoteAnnouncementBannerDismissedKey = remoteAnnouncementBannerKey
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Color.beansComment)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭公告")
        }
        .padding(14)
        .background {
            BeansGlass(shape: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .beansCardShadow(radius: 8, y: 3)
    }

    private var remoteAnnouncementColor: Color {
        Color(hex: remoteAnnouncementTextColor) ?? Color.beansLabel
    }

    private var remoteAnnouncementBannerKey: String {
        "\(remoteAnnouncementUpdatedAt)|\(remoteAnnouncementText)|\(remoteAnnouncementMediaURL)|\(remoteAnnouncementImageURL)|\(remoteAnnouncementMediaType)"
    }

    private var shouldShowRemoteAnnouncementBanner: Bool {
        remoteAnnouncementEnabled
            && (!remoteAnnouncementText.isEmpty || !remoteAnnouncementMediaURL.isEmpty || !remoteAnnouncementImageURL.isEmpty)
            && remoteAnnouncementBannerDismissedKey != remoteAnnouncementBannerKey
    }

    private var bilibiliHeader: some View {
        // 平台切换圆标与头像已去掉（2026-12-20 用户要求），此栏不再占位。
        EmptyView()
    }

    /// 顶部栏：平台切换圆标与右上角头像已按用户要求去掉（2026-12-20，全平台同页后无用）；
    /// 只剩可选的排序/刷新按钮，两者都隐藏时整行不占位。下方为问候区。
    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !homeHeaderHideSort || !homeHeaderHideRefresh {
                HStack(alignment: .center, spacing: 10) {
                    Spacer()
                    if !homeHeaderHideSort {
                        GlassIconButton(systemName: "arrow.up.arrow.down") {
                            BeansHaptics.tap()
                            showSectionSort = true
                        }
                    }
                    if !homeHeaderHideRefresh {
                        GlassIconButton(systemName: "arrow.clockwise") {
                            BeansHaptics.tap()
                            Task { await load(force: true) }
                        }
                    }
                }
            }
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(greetingLines.enumerated()), id: \.offset) { index, line in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Group {
                                if homeGreetingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Text(LocalizedStringKey(line))
                                } else {
                                    Text(verbatim: line)
                                }
                            }
                            .font(BeansFont.greetingFont(isNativeClean ? max(42, greetingLineSize(index)) : greetingLineSize(index), .bold))
                            .foregroundStyle(greetingLineStyle(index))
                                    .overlay(alignment: .bottomLeading) {
                                        if homeGreetingUnderline {
                                            Rectangle()
                                                .fill(greetingLineColor(index))
                                                .frame(height: 1.5)
                                                .offset(y: 2)
                                        }
                                    }
                                    .shadow(
                                        color: homeGreetingGlowEnabled
                                            ? greetingLineColor(index).opacity(min(1, 0.75 * homeGreetingGlowIntensity))
                                            : .clear,
                                        radius: homeGreetingGlowEnabled
                                            ? 8 + 28 * homeGreetingGlowIntensity
                                            : 0
                                    )
                                    .shadow(
                                        color: homeGreetingGlowEnabled
                                            ? greetingLineColor(index).opacity(min(1, 0.95 * homeGreetingGlowIntensity))
                                            : .clear,
                                        radius: homeGreetingGlowEnabled
                                            ? 2 + 10 * homeGreetingGlowIntensity
                                            : 0
                                    )
                                    .fixedSize(horizontal: false, vertical: true)
                                    .offset(y: greetingLineOffsetY(index))
                            }
                        }
                    }
                    .contentShape(Rectangle())
                    .simultaneousGesture(
                        LongPressGesture(minimumDuration: 0.55)
                            .onEnded { _ in
                                BeansHaptics.select()
                                showHomePlatformMenu = true
                            }
                    )
                    if !homeHideUsername {
                        Group {
                            if let nickname = auth.user?.nickname, !nickname.isEmpty {
                                Text(nickname)
                            } else {
                                Text(LocalizedStringKey("发现好音乐"))
                            }
                        }
                        .font(BeansFont.appFont(13))
                        .foregroundStyle(Color.beansComment)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(.top, isNativeClean ? 4 : 8)
        .frame(minHeight: homeGreetingHeight > 0 ? homeGreetingHeight : nil, alignment: .top)
    }

    /// 主页右上角的“我的”入口，复用我的页面头像并保持液态玻璃边框。
    private var homeProfileButton: some View {
        BeansProfileShortcutButton {
            showProfile = true
        }
    }

    /// 2.0.3 样式平台切换：左上角圆形当前平台图标，点按弹出平台菜单（无分段条）。
    /// 平台列表与状态沿用 homeProviders / homeSourceRaw，含网易云/QQ/酷狗/汽水/哔哩哔哩（以启用设置为准）。
    private var platformLogoSize: CGFloat {
        (source == .qishui || source == .bilibili) ? 38 : 52
    }

    private var platformCircleButton: some View {
        Menu {
            ForEach(homeProviders) { provider in
                Button {
                    BeansHaptics.tap()
                    if source != provider { homeSourceRaw = provider.rawValue }
                } label: {
                    Label(
                        LocalizedStringKey(provider.rawValue),
                        systemImage: provider == source ? "checkmark" : provider.icon
                    )
                }
            }
        } label: {
            Group {
                if let imageName = source.brandImageName {
                    // 品牌图多为带白边的方形图标，放大裁圆让平台色填满圆圈（汽水/B站图无白边，不放大）。
                    Image(imageName)
                        .resizable()
                        .scaledToFill()
                        .frame(width: platformLogoSize, height: platformLogoSize)
                        .frame(width: 38, height: 38)
                        .clipShape(Circle())
                } else {
                    Circle()
                        .fill(source.tint)
                        .frame(width: 38, height: 38)
                        .overlay {
                            Image(systemName: source.icon)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(Color.white)
                        }
                }
            }
            .overlay {
                Circle().strokeBorder(source.tint, lineWidth: 1)
            }
            .padding(4)
            .background {
                BeansGlass(shape: Circle(), forceLiquid: true)
            }
            .clipShape(Circle())
            .contentShape(Circle())
            .frame(width: 46, height: 46)
            .fixedSize()
        }
        .buttonStyle(.plain)
        .disabled(homeProviders.count < 2)
        .accessibilityLabel("切换平台，当前\(source.rawValue)")
        .animation(.easeInOut(duration: 0.2), value: source)
    }

    private var greeting: String {
        let custom = homeGreetingText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom }
        let hour = Calendar.current.component(.hour, from: Date())
        if isNativeClean { return "推荐" }
        switch hour {
        case 5..<12: return "早上好"
        case 12..<18: return "下午好"
        default: return "晚上好"
        }
    }

    private var discoverLoadingState: some View {
        VStack(alignment: .leading, spacing: isNativeClean ? 34 : 26) {
            ForEach(homeOrder.filter { availableSections.contains($0) }, id: \.self) { key in
                switch key {
                case "每日推荐":
                    loadingRecommendationSection
                case "新碟上架":
                    loadingHorizontalCoverSection(titleWidth: 116, itemSize: isNativeClean ? 148 : 124, itemCount: 4)
                case "歌手":
                    loadingArtistSection
                case "排行榜":
                    loadingRankSection
                default:
                    EmptyView()
                }
            }
        }
        .accessibilityLabel(Text("加载中"))
    }

    private var loadingRecommendationSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !isNativeClean {
                BeansShimmerSkeleton(cornerRadius: 8)
                    .frame(width: 78, height: 24)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(0..<recommendationSkeletonCount, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 0) {
                            BeansShimmerSkeleton(cornerRadius: isNativeClean ? 16 : 18)
                                .frame(
                                    width: recommendationSkeletonSize.width,
                                    height: recommendationSkeletonSize.height
                                )
                            if index == 0 && dailySongsListStyle {
                                BeansShimmerSkeleton(cornerRadius: 5)
                                    .frame(width: 108, height: 12)
                                    .padding(.top, 8)
                                BeansShimmerSkeleton(cornerRadius: 5)
                                    .frame(width: 74, height: 10)
                                    .padding(.top, 8)
                            }
                        }
                    }
                    Color.clear.frame(width: 0, height: 1)
                }
                .padding(.vertical, 3)
                .frame(height: recommendationSkeletonHeight)
            }
            .beansCompatScrollClipDisabled()
            .padding(.trailing, isNativeClean ? -24 : 0)
        }
    }

    private var recommendationSkeletonCount: Int {
        if dailySongsListStyle { return 4 }
        return source == .netease ? 3 : 2
    }

    private var recommendationSkeletonSize: CGSize {
        if dailySongsListStyle {
            let side = isNativeClean ? 156.0 : 108.0
            return CGSize(width: side, height: side)
        }
        let side = isNativeClean ? 172.0 : 160.0
        return CGSize(width: side, height: side)
    }

    private var recommendationSkeletonHeight: CGFloat {
        if dailySongsListStyle { return isNativeClean ? 198 : 150 }
        return isNativeClean ? 178 : 166
    }

    private func loadingHorizontalCoverSection(titleWidth: CGFloat, itemSize: CGFloat, itemCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            BeansShimmerSkeleton(cornerRadius: 8)
                .frame(width: titleWidth, height: isNativeClean ? 26 : 22)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(0..<itemCount, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 7) {
                            BeansShimmerSkeleton(cornerRadius: 6)
                                .frame(width: itemSize, height: itemSize)
                            BeansShimmerSkeleton(cornerRadius: 5)
                                .frame(width: index.isMultiple(of: 2) ? itemSize * 0.78 : itemSize * 0.58, height: 12)
                            BeansShimmerSkeleton(cornerRadius: 5)
                                .frame(width: itemSize * 0.48, height: 10)
                        }
                        .frame(width: itemSize, alignment: .leading)
                    }
                    Color.clear.frame(width: isNativeClean ? 0 : 8, height: 1)
                }
                .padding(.vertical, 2)
                .frame(height: itemSize + 50)
            }
            .beansCompatScrollClipDisabled()
            .padding(.trailing, isNativeClean ? -24 : 0)
        }
    }

    private var loadingArtistSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            BeansShimmerSkeleton(cornerRadius: 8)
                .frame(width: 64, height: isNativeClean ? 26 : 22)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 16) {
                    ForEach(0..<5, id: \.self) { index in
                        let size = isNativeClean ? 136.0 : 116.0
                        VStack(spacing: 8) {
                            BeansShimmerSkeleton(cornerRadius: size / 2)
                                .frame(width: size, height: size)
                            BeansShimmerSkeleton(cornerRadius: 5)
                                .frame(width: index.isMultiple(of: 2) ? 72 : 54, height: 12)
                        }
                        .frame(width: size)
                    }
                    Color.clear.frame(width: isNativeClean ? 0 : 8, height: 1)
                }
                .padding(.vertical, 2)
                .frame(height: isNativeClean ? 168 : 146)
            }
            .beansCompatScrollClipDisabled()
            .padding(.trailing, isNativeClean ? -24 : 0)
        }
    }

    @ViewBuilder
    private var loadingRankSection: some View {
        if isNativeClean {
            loadingHorizontalCoverSection(titleWidth: 78, itemSize: 148, itemCount: 4)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                BeansShimmerSkeleton(cornerRadius: 8)
                    .frame(width: 78, height: 22)
                VStack(spacing: 0) {
                    ForEach(0..<3, id: \.self) { index in
                        HStack(spacing: 12) {
                            BeansShimmerSkeleton(cornerRadius: 5)
                                .frame(width: 24, height: 18)
                            BeansShimmerSkeleton(cornerRadius: 6)
                                .frame(width: 52, height: 52)
                            VStack(alignment: .leading, spacing: 8) {
                                BeansShimmerSkeleton(cornerRadius: 5)
                                    .frame(width: index == 1 ? 132 : 168, height: 13)
                                BeansShimmerSkeleton(cornerRadius: 5)
                                    .frame(width: 92, height: 10)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 8)
                        if index < 2 {
                            Divider().overlay(Color.beansComment.opacity(0.12))
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(Color.black.opacity(0.06))
                        .background {
                            BeansGlass(shape: RoundedRectangle(cornerRadius: 22, style: .continuous))
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: 22, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8)
                        }
                }
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .beansCardShadow(radius: 9, y: 3)
            }
        }
    }


    /// 每日推荐封面右下角播放状态：当前播放中显示动态指示器，暂停显示暂停，其余显示播放
    @ViewBuilder
    private func dailyPlayStateBadge(for song: Song) -> some View {
        let isCurrent = player.currentSong?.identityKey == song.identityKey
        ZStack {
            if isCurrent && player.isPlaying {
                NowPlayingIndicator()
                    .frame(width: 24, height: 24)
                    .background(.black.opacity(0.45), in: Circle())
            } else {
                Image(systemName: isCurrent ? "pause.fill" : "play.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(.black.opacity(0.45), in: Circle())
            }
        }
        .padding(7)
    }

    /// 网易云排行榜：全部榜单保留，热歌榜置顶
    private var neteaseTopLists: [TopList] {
        let preferredIDs = [19_723_756, 3_779_629, 2_884_035, 3_778_678, 60_198]
        let byID = Dictionary(uniqueKeysWithValues: topLists.map { ($0.id, $0) })
        let preferred = preferredIDs.compactMap { byID[$0] }
        let preferredIDSet = Set(preferred.map { $0.id })
        var list = preferred + topLists.filter { !preferredIDSet.contains($0.id) }
        if let hot = list.first(where: { $0.name.contains("热歌榜") }),
           let idx = list.firstIndex(where: { $0.id == hot.id }), idx != 0 {
            list.remove(at: idx)
            list.insert(hot, at: 0)
        }
        return Array(list.prefix(10))
    }

    /// 每平台排行榜最多 10 个（收起只显示前 3，展开显示前 10）
    private var visibleRankCount: Int {
        switch source {
        case .netease: return neteaseTopLists.count
        case .qq: return qqTopLists.count
        case .kugou: return kugouTopLists.count
        case .qishui: return 0
        case .bilibili: return 0
        case .bodian: return 0
        }
    }

    private var displayedRankCount: Int {
        ranksExpanded ? min(visibleRankCount, 10) : min(visibleRankCount, 3)
    }

    /// 当前平台是否有排行榜数据（网易云用 topLists，QQ 用 qqTopLists）
    private var hasRankData: Bool {
        switch source {
        case .netease: return !topLists.isEmpty
        case .qq: return !qqTopLists.isEmpty
        case .kugou: return !kugouTopLists.isEmpty
        case .qishui: return false
        case .bilibili: return false
        case .bodian: return false
        }
    }

    // MARK: - 排行榜（竖排行列表）

    @ViewBuilder
    private var topListsSection: some View {
        if isNativeClean {
            nativeCleanTopListsSection
        } else {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "排行榜")
            VStack(spacing: 0) {
                if ranksExpanded {
                    rankToggleButton(label: "收起", icon: "chevron.up")
                    Divider().overlay(Color.beansComment.opacity(0.12))
                }
                rankRowsContent
                if !ranksExpanded, visibleRankCount > 3 {
                    rankToggleButton(label: "展开全部（\(min(visibleRankCount, 10))）", icon: "chevron.down")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color.black.opacity(0.06))
                    .background {
                        BeansGlass(shape: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8)
                    }
            }
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .beansCardShadow(radius: 9, y: 3)
            .id("rankTopSection")
        }
        }
    }

    private var nativeCleanTopListsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "排行榜")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 16) {
                    if source == .netease {
                        ForEach(Array(neteaseTopLists.prefix(min(visibleRankCount, 10)).enumerated()), id: \.element.id) { index, topList in
                            nativeRankCard(index: index, name: beansChartName(topList.name), subtitle: beansChartSubtitle(topList.updateFrequency), coverURL: topList.coverURL) {
                                openRoute(DiscoverRoute.topList(topList))
                            }
                        }
                    } else if source == .qq {
                        ForEach(Array(qqTopLists.prefix(min(visibleRankCount, 10)).enumerated()), id: \.element.id) { index, info in
                            nativeRankCard(index: index, name: beansChartName(info.name), subtitle: beansChartSubtitle(info.subTitle), coverURL: info.coverURL) {
                                openRoute(DiscoverRoute.qqTopList(info))
                            }
                        }
                    } else {
                        ForEach(Array(kugouTopLists.prefix(min(visibleRankCount, 10)).enumerated()), id: \.element.id) { index, info in
                            nativeRankCard(index: index, name: beansChartName(info.name), subtitle: beansChartSubtitle(info.updateFrequency), coverURL: info.coverURL) {
                                openRoute(DiscoverRoute.kugouTopList(info))
                            }
                        }
                    }
                    Color.clear.frame(width: 0, height: 1)
                }
                .padding(.vertical, 2)
                .frame(height: 202)
            }
            .beansCompatScrollClipDisabled()
            // 保留首页左侧起始边距，右侧滚动时才延伸到屏幕边缘。
            .padding(.trailing, isNativeClean ? -24 : 0)
        }
        .id("rankTopSection")
    }

    private func nativeRankCard(index: Int, name: String, subtitle: String, coverURL: URL?, action: @escaping () -> Void) -> some View {
        Button {
            BeansHaptics.tap()
            action()
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                ZStack {
                    CoverImage(url: coverURL, size: 148, cornerRadius: 6)
                }
                .frame(width: 148, height: 148)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                Text(name)
                    .font(BeansFont.appFont(15, .bold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .frame(width: 148, alignment: .leading)
                Text(subtitle)
                    .font(BeansFont.appFont(12, .medium))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
            .frame(width: 148, alignment: .leading)
        }
        .buttonStyle(GlassPressButtonStyle(scale: 0.96))
    }

    /// 排行榜行列表（按平台渲染）
    @ViewBuilder
    private var rankRowsContent: some View {
        if source == .netease {
            ForEach(Array(neteaseTopLists.prefix(displayedRankCount).enumerated()), id: \.element.id) { index, topList in
                rankRow(index: index, name: beansChartName(topList.name), subtitle: beansChartSubtitle(topList.updateFrequency), coverURL: topList.coverURL) {
                    BeansHaptics.tap()
                    openRoute(DiscoverRoute.topList(topList))
                }
                Divider().overlay(Color.beansComment.opacity(0.12))
            }
        } else if source == .qq {
            ForEach(Array(qqTopLists.prefix(displayedRankCount).enumerated()), id: \.element.id) { index, info in
                rankRow(index: index, name: beansChartName(info.name), subtitle: beansChartSubtitle(info.subTitle), coverURL: info.coverURL) {
                    BeansHaptics.tap()
                    openRoute(DiscoverRoute.qqTopList(info))
                }
                Divider().overlay(Color.beansComment.opacity(0.12))
            }
        } else if source == .kugou {
            ForEach(Array(kugouTopLists.prefix(displayedRankCount).enumerated()), id: \.element.id) { index, info in
                rankRow(index: index, name: beansChartName(info.name), subtitle: beansChartSubtitle(info.updateFrequency), coverURL: info.coverURL) {
                    BeansHaptics.tap()
                    openRoute(DiscoverRoute.kugouTopList(info))
                }
                Divider().overlay(Color.beansComment.opacity(0.12))
            }
        } else {
            EmptyView()
        }
    }

    /// 展开 / 收起切换按钮
    private func rankToggleButton(label: String, icon: String) -> some View {
        Button {
            BeansHaptics.select()
            withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) { ranksExpanded.toggle() }
        } label: {
            HStack(spacing: 6) {
                Text(label)
                    .font(BeansFont.appFont(13, .medium))
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(Color.beansAmber)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func rankRow(index: Int, name: String, subtitle: String, coverURL: URL?, action: @escaping () -> Void) -> some View {
        Button {
            action()
        } label: {
            HStack(spacing: 12) {
                Text("\(index + 1)")
                    .font(BeansFont.appFont(16, .bold, .rounded))
                    .foregroundStyle(index < 3 ? Color.beansAmber : Color.beansComment)
                    .frame(width: 24)
                CoverImage(url: coverURL, size: 52, cornerRadius: 6)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name)
                        .font(BeansFont.appFont(15, .semibold))
                        .foregroundStyle(Color.beansLabel)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(BeansFont.appFont(12))
                        .foregroundStyle(Color.beansComment)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.beansComment.opacity(0.6))
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// QQ 峰尖榜占位渐变（保留备用）
    private func qqRankGradient(_ name: String) -> LinearGradient {
        let palettes: [[Color]] = [
            [Color(red: 0.35, green: 0.55, blue: 0.95), Color(red: 0.20, green: 0.30, blue: 0.65)],
            [Color(red: 0.95, green: 0.42, blue: 0.36), Color(red: 0.70, green: 0.18, blue: 0.20)],
            [Color(red: 0.20, green: 0.78, blue: 0.62), Color(red: 0.08, green: 0.52, blue: 0.44)],
            [Color(red: 0.92, green: 0.62, blue: 0.25), Color(red: 0.72, green: 0.38, blue: 0.12)],
            [Color(red: 0.62, green: 0.45, blue: 0.90), Color(red: 0.40, green: 0.25, blue: 0.68)],
            [Color(red: 0.30, green: 0.70, blue: 0.85), Color(red: 0.16, green: 0.45, blue: 0.65)]
        ]
        let seed = abs(name.hashValue) % palettes.count
        return LinearGradient(colors: palettes[seed], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    // MARK: - 每日推荐

    /// 全平台同页显示（同 Coda，2026-12-19 用户要求）：不用再切换平台。
    /// 2026-12-20 改仿 Coda 大竖卡：各平台漫游/猜你喜欢与每日推荐混排一排，
    /// 下方一条跨平台聚合漫游横条，再下面汽水听歌模式；点哪张卡才拉哪个
    /// 平台，音质走原取流不降。
    /// 各平台大卡分组，顺序由 homeProviders（平台显示顺序）决定。
    @ViewBuilder
    private func platformRecommendationCards(_ provider: SearchProvider) -> some View {
        switch provider {
        case .netease:
            Group {
                        neteaseRecommendationCard(
                            title: "网易云漫游",
                            subtitle: "私人漫游 · 点开直接播放",
                            icon: "wave.3.right.circle.fill",
                            coverURL: platformCover("网易云", 0),
                            gradient: [Color(red: 0.16, green: 0.22, blue: 0.42), Color(red: 0.41, green: 0.28, blue: 0.65)],
                            loadingKey: "fm",
                            emphasized: true,
                            large: true,
                            platform: "网易云"
                        ) { startPersonalFM() }
                        neteaseRecommendationCard(
                            title: "网易云每日",
                            subtitle: "每天 6:00 更新",
                            icon: "calendar",
                            coverURL: platformCover("网易云", 1),
                            gradient: [Color(red: 0.95, green: 0.36, blue: 0.28), Color(red: 0.96, green: 0.68, blue: 0.30)],
                            loadingKey: "daily-netease",
                            emphasized: true,
                            large: true,
                            platform: "网易云"
                        ) {
                            openPlatformDaily(key: "daily-netease", title: "网易云每日推荐", provider: .netease) {
                                (try? await NetEaseAPI.shared.dailyRecommend()) ?? []
                            }
                        }
                        neteaseRecommendationCard(
                            title: "网易云心动",
                            subtitle: "红心歌曲和相似推荐",
                            icon: "heart.circle.fill",
                            coverURL: platformCover("网易云", 2),
                            gradient: [Color(red: 0.84, green: 0.16, blue: 0.38), Color(red: 0.98, green: 0.43, blue: 0.35)],
                            loadingKey: "heartbeat",
                            emphasized: true,
                            large: true,
                            platform: "网易云"
                        ) { startHeartbeatMode() }
            }
        case .qq:
            Group {
                        neteaseRecommendationCard(
                            title: "QQ猜你喜欢",
                            subtitle: "点开直接播放",
                            icon: "heart.circle.fill",
                            coverURL: platformCover("QQ音乐", 0),
                            gradient: [Color(red: 0.10, green: 0.72, blue: 0.38), Color(red: 0.16, green: 0.86, blue: 0.55)],
                            loadingKey: "qqGuess",
                            emphasized: true,
                            large: true,
                            platform: "QQ音乐"
                        ) { startQQGuessYouLike() }
                        neteaseRecommendationCard(
                            title: "QQ每日",
                            subtitle: "每天 6:00 更新",
                            icon: "calendar",
                            coverURL: platformCover("QQ音乐", 1),
                            gradient: [Color(red: 0.15, green: 0.55, blue: 0.92), Color(red: 0.20, green: 0.78, blue: 0.84)],
                            loadingKey: "daily-qq",
                            emphasized: true,
                            large: true,
                            platform: "QQ音乐"
                        ) {
                            openPlatformDaily(key: "daily-qq", title: "QQ每日推荐", provider: .qq) {
                                (try? await QQMusicAPI.shared.recommendSongs(limit: 30)) ?? []
                            }
                        }
            }
        case .kugou:
            Group {
                        neteaseRecommendationCard(
                            title: "酷狗漫游",
                            subtitle: "私人漫游 · 点开直接播放",
                            icon: "wave.3.right.circle.fill",
                            coverURL: platformCover("酷狗", 0),
                            gradient: [Color(red: 0.08, green: 0.46, blue: 0.82), Color(red: 0.18, green: 0.72, blue: 0.72)],
                            loadingKey: "kugouFM",
                            emphasized: true,
                            large: true,
                            platform: "酷狗"
                        ) { startKugouPersonalFM() }
                        neteaseRecommendationCard(
                            title: "酷狗每日",
                            subtitle: "每天 6:00 更新",
                            icon: "calendar",
                            coverURL: platformCover("酷狗", 1),
                            gradient: [Color(red: 0.08, green: 0.46, blue: 0.82), Color(red: 0.30, green: 0.70, blue: 0.95)],
                            loadingKey: "daily-kugou",
                            emphasized: true,
                            large: true,
                            platform: "酷狗"
                        ) {
                            openPlatformDaily(key: "daily-kugou", title: "酷狗每日推荐", provider: .kugou) {
                                await loadKugouDailySongs(limit: 30)
                            }
                        }
            }
        case .qishui:
            Group {
                        neteaseRecommendationCard(
                            title: "汽水推荐",
                            subtitle: "默认推荐 · 点开直接播放",
                            icon: "wave.3.right.circle.fill",
                            coverURL: platformCover("汽水", 0),
                            gradient: [Color(red: 0.98, green: 0.45, blue: 0.16), Color(red: 0.85, green: 0.25, blue: 0.55)],
                            loadingKey: "qishui-\(QishuiScene.defaultRecommendation.mode)",
                            emphasized: true,
                            large: true,
                            platform: "汽水"
                        ) { startQishuiScene(.defaultRecommendation) }
                        neteaseRecommendationCard(
                            title: "汽水每日",
                            subtitle: "默认推荐",
                            icon: "calendar",
                            coverURL: platformCover("汽水", 1),
                            gradient: [Color(red: 0.98, green: 0.45, blue: 0.16), Color(red: 0.99, green: 0.72, blue: 0.25)],
                            loadingKey: "qishuiDaily",
                            emphasized: true,
                            large: true,
                            platform: "汽水"
                        ) { startQishuiDaily() }
            }
        case .bodian:
            Group {
                        neteaseRecommendationCard(
                            title: "波点漫游",
                            subtitle: "私人漫游 · 点开直接播放",
                            icon: "wave.3.right.circle.fill",
                            coverURL: platformCover("波点", 0),
                            gradient: [Color(red: 0.20, green: 0.65, blue: 0.95), Color(red: 0.45, green: 0.35, blue: 0.98)],
                            loadingKey: "bodianFM",
                            emphasized: true,
                            large: true,
                            platform: "波点"
                        ) { startBodianPersonalFM() }
                        neteaseRecommendationCard(
                            title: "波点每日",
                            subtitle: "每天更新",
                            icon: "calendar",
                            coverURL: platformCover("波点", 1),
                            gradient: [Color(red: 0.55, green: 0.35, blue: 0.98), Color(red: 0.35, green: 0.20, blue: 0.85)],
                            loadingKey: "daily-bodian",
                            emphasized: true,
                            large: true,
                            platform: "波点"
                        ) {
                            openPlatformDaily(key: "daily-bodian", title: "波点每日推荐", provider: .bodian) {
                                (try? await BodianMusicAPI.shared.dailySongs(limit: 30)) ?? []
                            }
                        }
            }
        case .bilibili:
            Group {
                        neteaseRecommendationCard(
                            title: "哔哩漫游",
                            subtitle: "热门推荐 · 点开直接播放",
                            icon: "wave.3.right.circle.fill",
                            coverURL: platformCover("哔哩哔哩", 0),
                            gradient: [Color(red: 0.98, green: 0.45, blue: 0.62), Color(red: 0.92, green: 0.30, blue: 0.48)],
                            loadingKey: "bilibiliFM",
                            emphasized: true,
                            large: true,
                            platform: "哔哩哔哩"
                        ) { startBilibiliRoaming() }
                        neteaseRecommendationCard(
                            title: "哔哩推荐",
                            subtitle: "音乐区热门",
                            icon: "calendar",
                            coverURL: platformCover("哔哩哔哩", 1),
                            gradient: [Color(red: 0.20, green: 0.72, blue: 0.92), Color(red: 0.98, green: 0.45, blue: 0.62)],
                            loadingKey: "daily-bilibili",
                            emphasized: true,
                            large: true,
                            platform: "哔哩哔哩"
                        ) {
                            openPlatformDaily(key: "daily-bilibili", title: "哔哩哔哩推荐", provider: .bilibili) {
                                (try? await BilibiliAPI.shared.recommendedSongs(limit: 30)) ?? []
                            }
                        }
            }
        }
    }

    /// 插件平台大卡：装了哪个平台就自动出哪张卡（咪咕等新装平台
    /// 也一样，2026-12-21 用户反馈装了咪咕卡片不自动出来——此前
    /// 这里只写死了酷我/Apple Music，其它平台直接 EmptyView）。
    /// 顺序跟「平台显示」统一顺序走；酷我卡也归到这里统一排。
    @ViewBuilder
    private func pluginPlatformCards(_ platformID: String) -> some View {
        switch platformID {
        case "kuwo":
            neteaseRecommendationCard(
                title: "酷我漫游",
                subtitle: "热门歌曲 · 点开直接播放",
                icon: "wave.3.right.circle.fill",
                coverURL: platformCover("酷我", 0),
                gradient: [Color(red: 0.95, green: 0.70, blue: 0.10), Color(red: 0.90, green: 0.45, blue: 0.12)],
                loadingKey: "kuwoFM",
                emphasized: true,
                large: true,
                platform: "酷我"
            ) { startKuwoRoaming() }
        default:
            if let platform = pluginRegistry.platform(id: platformID),
               platform.enabled, platform.pluginID != nil {
                let short = platform.shortName
                neteaseRecommendationCard(
                    title: platformID == "applemusic" ? "Apple 推荐" : "\(short)漫游",
                    subtitle: "为你推荐 · 点开直接播放",
                    icon: "wave.3.right.circle.fill",
                    coverURL: pluginCardCover(platformID, 0)
                        ?? platformCover(platformID, 0)
                        ?? platformCover(short, 0),
                    gradient: pluginCardGradient(platformID),
                    loadingKey: "pluginFM-\(platformID)",
                    emphasized: true,
                    large: true,
                    platform: short
                ) { startPluginRoaming(platformID) }
                neteaseRecommendationCard(
                    title: platformID == "applemusic" ? "Apple 每日" : "\(short)每日",
                    subtitle: "每天更新",
                    icon: "calendar",
                    coverURL: pluginCardCover(platformID, 1)
                        ?? platformCover(platformID, 1)
                        ?? platformCover(short, 1),
                    gradient: Array(pluginCardGradient(platformID).reversed()),
                    loadingKey: "pluginDaily-\(platformID)",
                    emphasized: true,
                    large: true,
                    platform: short
                ) { openPluginDaily(platformID) }
            }
        }
    }

    /// 插件卡封面：用它首页栏目里的封面（歌曲封面优先，
    /// 栏目只有歌单时用歌单封面），两张卡取不同图。
    private func pluginCardCover(_ platformID: String, _ index: Int) -> URL? {
        // build75：此前每次 body 求值都把该平台全部栏目/歌曲的
        // 封面扫一遍建完整列表，只为取第 index 张；首页刷新频繁，
        // 横滑时这笔账全压在主线程。只收集到 index+1 张就停，
        // 取到的图和原来一致。
        var urls: [URL] = []
        var seen = Set<String>()
        for shelf in homeShelves where shelf.platformID == platformID {
            let shelfURLs: [URL]
            switch shelf.kind {
            case .songs(let songs):
                shelfURLs = songs.compactMap(\.coverURL)
            case .playlists(let playlists):
                shelfURLs = playlists.compactMap(\.coverURL)
            case .pluginPlaylists(let playlists):
                shelfURLs = playlists.compactMap(\.coverURL)
            case .albums(let albums):
                shelfURLs = albums.compactMap(\.coverURL)
            case .artists(let artists):
                shelfURLs = artists.compactMap(\.coverURL)
            }
            for url in shelfURLs where seen.insert(url.absoluteString).inserted {
                urls.append(url)
                if urls.count > index { return urls[index] }
            }
        }
        guard !urls.isEmpty else { return nil }
        return urls[index % urls.count]
    }

    private func pluginCardGradient(_ platformID: String) -> [Color] {
        if platformID == "applemusic" {
            return [Color(red: 0.98, green: 0.18, blue: 0.28),
                    Color(red: 0.85, green: 0.25, blue: 0.45)]
        }
        let palettes: [[Color]] = [
            [Color(red: 0.98, green: 0.45, blue: 0.20), Color(red: 0.85, green: 0.25, blue: 0.45)],
            [Color(red: 0.10, green: 0.65, blue: 0.55), Color(red: 0.15, green: 0.45, blue: 0.85)],
            [Color(red: 0.55, green: 0.35, blue: 0.98), Color(red: 0.35, green: 0.20, blue: 0.85)],
            [Color(red: 0.95, green: 0.55, blue: 0.10), Color(red: 0.90, green: 0.30, blue: 0.25)],
        ]
        let seed = platformID.utf8.reduce(0) { $0 + Int($1) }
        return palettes[seed % palettes.count]
    }

    private func startPluginRoaming(_ platformID: String) {
        let key = "pluginFM-\(platformID)"
        guard recommendationActionLoading == nil else { return }
        recommendationActionLoading = key
        Task { @MainActor in
            defer { recommendationActionLoading = nil }
            let songs = RoamingFeedback.filterRoaming(await pluginRegistry.roamingSongs(platformID: platformID))
            if songs.isEmpty {
                let name = pluginRegistry.platform(id: platformID)?.name ?? platformID
                ToastCenter.shared.show("\(name)暂时没有推荐，确认插件页已登录")
            } else {
                // 2026-12-22 用户反馈 Apple 推荐每次都是同一首：
                // 推荐流顺序固定、此前每次从第 0 首播。漫游每次
                // 打乱顺序，且不以正在播的这首开头。
                var shuffled = songs.shuffled()
                if shuffled.count > 1,
                   shuffled.first?.identityKey == player.currentSong?.identityKey {
                    shuffled.swapAt(0, 1)
                }
                player.play(songs: shuffled, startAt: 0)
            }
        }
    }

    /// 插件平台每日：进列表页（播放全部/随机在页里），和漫游
    /// 点开直放区分开；取数走 dailySongs，不再和漫游同一组歌
    /// （2026-12-21 用户反馈咪咕每日和漫游是一个效果）。
    private func openPluginDaily(_ platformID: String) {
        let key = "pluginDaily-\(platformID)"
        guard recommendationActionLoading == nil else { return }
        if let cached = platformDailyCache[platformID], !cached.isEmpty {
            let short = pluginRegistry.platform(id: platformID)?.shortName ?? platformID
            openRoute(DiscoverRoute.pluginPlaylistSongs(
                cached, platformID == "applemusic" ? "Apple 每日" : "\(short)每日推荐"))
            return
        }
        recommendationActionLoading = key
        Task { @MainActor in
            defer { recommendationActionLoading = nil }
            let songs = await pluginRegistry.dailySongs(platformID: platformID)
            cachePlatformDaily(platformID, songs)
            if songs.isEmpty {
                let name = pluginRegistry.platform(id: platformID)?.name ?? platformID
                ToastCenter.shared.show("\(name)每日暂时没有内容，确认插件页已登录")
            } else {
                let short = pluginRegistry.platform(id: platformID)?.shortName ?? platformID
                openRoute(DiscoverRoute.pluginPlaylistSongs(
                    songs, platformID == "applemusic" ? "Apple 每日" : "\(short)每日推荐"))
            }
        }
    }

    private func startBilibiliRoaming() {
        guard recommendationActionLoading == nil else { return }
        recommendationActionLoading = "bilibiliFM"
        Task { @MainActor in
            defer { recommendationActionLoading = nil }
            let songs = RoamingFeedback.filterRoaming((try? await BilibiliAPI.shared.recommendedSongs(limit: 30)) ?? [])
            if songs.isEmpty {
                ToastCenter.shared.show("哔哩漫游暂时没有推荐")
            } else {
                player.play(songs: songs.shuffled(), startAt: 0)
            }
        }
    }

    private func startAppleMusicRoaming() {
        guard recommendationActionLoading == nil else { return }
        recommendationActionLoading = "appleFM"
        Task { @MainActor in
            defer { recommendationActionLoading = nil }
            pluginRegistry.loadIfNeeded()
            let songs = RoamingFeedback.filterRoaming(await pluginRegistry.recommendedSongs(platformID: "applemusic"))
            if songs.isEmpty {
                ToastCenter.shared.show("Apple Music 推荐暂时没有内容，确认插件页已登录")
            } else {
                player.play(songs: songs.shuffled(), startAt: 0)
            }
        }
    }

    private var dailySection: some View {
        VStack(alignment: .leading, spacing: 26) {
            VStack(alignment: .leading, spacing: 14) {
                if !isNativeClean {
                    SectionHeader(title: "专属精选推荐")
                }
                // 仿 Coda 大竖卡（2026-12-20 用户截图要求）：各平台漫游和每日
                // 按平台交错混在同一排横滑，下一张露边；聚合漫游移到下方横条。
                // 用 HStack 不用 LazyHStack，免得横向宽度量错滑不动。
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        // 卡片顺序与「我的→平台显示」拖动顺序同步
                        // （2026-12-20 用户要求）；隐藏的平台卡片也显示
                        // （同日用户追加「隐藏的也显示出来吧」），
                        // 只按顺序排、不按显示/隐藏过滤。
                        // 全平台卡片按「平台显示」统一顺序排（含酷我、
                        // Apple Music、哔哩哔哩），隐藏的也显示。
                        ForEach(homeCardPlatformIDs, id: \.self) { platformID in
                            if let provider = SearchProvider(pluginPlatformID: platformID) {
                                platformRecommendationCards(provider)
                            } else {
                                pluginPlatformCards(platformID)
                            }
                        }
                        Color.clear.frame(width: 0, height: 1)
                    }
                    .padding(.vertical, 3)
                    .frame(height: 338)
                }
                // 不用 scrollClipDisabled：溢出到横条区域的阴影/内容会抢点击，
                // 聚合漫游横条点了没反应（2026-12-20 用户反馈连提示都没有）。
                .padding(.trailing, isNativeClean ? -24 : 0)
            }

            if homeCardPlatformIDs.isEmpty {
                Text("还没有安装平台插件：到「我的 → 插件 → 插件源」安装网易云/QQ/酷狗/汽水等插件，装好这里就会出现对应平台，再点插件登录。")
                    .font(BeansFont.appFont(14))
                    .foregroundStyle(Color.beansComment)
                    .padding(16)
            }
            aggregateRoamingBar
                .zIndex(1)

            if pluginRegistry.platforms.contains(where: { $0.id == "qishui" && $0.enabled }) {
                qishuiRecommendationCards(includeAggregateAndDaily: false)
            }

            homeDiscoveryShelves
        }
        .sheet(isPresented: $showBodianLogin) {
            BodianLoginSheet()
                .environmentObject(theme)
        }
        .task(id: homeShelvesTaskID) { await loadPlatformCardCovers() }
        .task(id: "daily-prefetch-" + homeShelvesTaskID) {
            // build79：每日预拉延后 3 秒。冷开时它和大卡封面、
            // 首页栏目同时抢网络，首屏图反而慢；每日有磁盘缓存
            // 点开秒进，3 秒内点开走缓存/现拉，不受影响。
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            await prefetchPlatformDaily()
        }
    }

    // MARK: - 听歌模式下方栏目（同 Coda 首页货架，全平台）

    /// 各平台栏目对照 Coda 插件 coda.home@1 blocks：
    /// 网易云 近期热播/分地区热门/推荐歌单/新碟上架/热门歌手；
    /// QQ 近期热播/新歌速递/推荐歌单/电台/新碟上架/热门歌手；
    /// 酷狗 近期热播/专属好歌/新歌速递/小众宝藏/推荐歌单/新碟上架/热门歌手；
    /// 波点 偶遇心动单曲/心动收藏相似推荐/个性化歌单/宝藏歌单库/你的主题歌单；
    /// 汽水 电台/推荐歌单；酷我/Apple Music/咪咕等走已装插件 getHomeFeed。
    /// 哪栏拉不到就不显示哪栏，不拿假内容占位；点歌直接播整栏，
    /// 点歌单/专辑/歌手进对应页。栏目按「平台显示」顺序排。
    /// 插件平台就绪/新装/卸载后签名变化，栏目自动重拉，
    /// 不再出现装了平台首页下面却没它的栏目。
    private var homeShelvesTaskID: String {
        pluginRegistry.platforms
            .map { "\($0.id):\($0.enabled):\($0.runtimeReady)" }
            .joined(separator: ",")
    }

    @ViewBuilder
    private var homeDiscoveryShelves: some View {
        VStack(alignment: .leading, spacing: 26) {
            ForEach(homeShelves) { shelf in
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 8) {
                        HomeShelfPlatformMark(shelf: shelf)
                        SectionHeader(title: shelf.title)
                    }
                    shelfContent(shelf)
                }
            }

            if !qqRadioStations.isEmpty {
                radioShelf(title: "电台", provider: .qq,
                           stations: qqRadioStations.prefix(20).map { station in
                               (name: station.name, coverURL: station.coverURL,
                                subtitle: "QQ电台 · 点开播放",
                                action: { startQQRadio(station) })
                           })
            }
            if !qishuiRadioStations.isEmpty {
                radioShelf(title: "电台", provider: .qishui,
                           stations: qishuiRadioStations.prefix(20).map { station in
                               (name: station.name, coverURL: station.coverURL,
                                subtitle: "汽水电台 · 点开播放",
                                action: { startQishuiRadio(station) })
                           })
            }
        }
        .task(id: homeShelvesTaskID) { await loadHomeDiscoveryShelves() }
    }

    @ViewBuilder
    private func shelfContent(_ shelf: HomeDiscoveryShelf) -> some View {
        switch shelf.kind {
        case .songs(let songs):
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 18) {
                    ForEach(Array(stride(from: 0,
                                         to: min(songs.count, 30),
                                         by: 3)), id: \.self) { columnStart in
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(songs[columnStart..<min(columnStart + 3, songs.count)].enumerated()),
                                    id: \.element.identityKey) { offset, song in
                                Button {
                                    BeansHaptics.tap()
                                    player.play(songs: songs,
                                                startAt: columnStart + offset)
                                } label: {
                                    HStack(spacing: 10) {
                                        CoverImage(url: song.coverURL, song: song,
                                                   size: 48, cornerRadius: 10)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(song.name)
                                                .font(BeansFont.appFont(14, .medium))
                                                .foregroundStyle(Color.beansLabel)
                                                .lineLimit(1)
                                            Text(song.artists)
                                                .font(BeansFont.appFont(12))
                                                .foregroundStyle(Color.beansComment)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .frame(width: 292, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.vertical, 3)
            }
            .beansCompatScrollClipDisabled()
        case .playlists(let playlists):
            coverShelf(items: playlists.prefix(20).map { playlist in
                (title: playlist.name, coverURL: playlist.coverURL,
                 subtitle: playlist.trackCount > 0 ? "\(playlist.trackCount) 首" : shelf.platformName,
                 action: { openRoute(DiscoverRoute.playlist(playlist)) })
            })
        case .pluginPlaylists(let playlists):
            coverShelf(items: playlists.prefix(20).map { playlist in
                (title: playlist.title, coverURL: playlist.coverURL,
                 subtitle: playlist.trackCount > 0 ? "\(playlist.trackCount) 首" : shelf.platformName,
                 action: { openPluginPlaylist(playlist) })
            })
        case .albums(let albums):
            coverShelf(items: albums.prefix(20).map { album in
                (title: album.name, coverURL: album.coverURL,
                 subtitle: album.artistName,
                 action: { openRoute(DiscoverRoute.album(album)) })
            })
        case .artists(let artists):
            coverShelf(items: artists.prefix(20).map { artist in
                (title: artist.name, coverURL: artist.coverURL,
                 subtitle: shelf.platformName,
                 action: { openRoute(DiscoverRoute.artist(artist)) })
            })
        }
    }

    private func coverShelf(items: [(title: String, coverURL: URL?,
                                     subtitle: String, action: () -> Void)]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Button {
                        BeansHaptics.tap()
                        item.action()
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            CoverImage(url: item.coverURL, size: 108, cornerRadius: 16)
                            Text(item.title)
                                .font(BeansFont.appFont(12, .medium))
                                .foregroundStyle(Color.beansLabel)
                                .lineLimit(1)
                                .frame(width: 108, alignment: .leading)
                            Text(item.subtitle)
                                .font(BeansFont.appFont(11))
                                .foregroundStyle(Color.beansComment)
                                .lineLimit(1)
                                .frame(width: 108, alignment: .leading)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 3)
        }
        .beansCompatScrollClipDisabled()
    }

    private func radioShelf(title: String, provider: SearchProvider,
                            stations: [(name: String, coverURL: URL?,
                                        subtitle: String, action: () -> Void)]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                HomeShelfPlatformMark(shelf: HomeDiscoveryShelf(
                    title: title, platformID: provider.pluginPlatformID,
                    platformName: provider.rawValue, provider: provider,
                    kind: .songs([])))
                SectionHeader(title: title)
            }
            coverShelf(items: stations.map {
                (title: $0.name, coverURL: $0.coverURL,
                 subtitle: $0.subtitle, action: $0.action)
            })
        }
    }

    private func openPluginPlaylist(_ playlist: PluginPlatformRegistry.PluginHomePlaylist) {
        let key = "pluginPlaylist-\(playlist.id)"
        guard recommendationActionLoading == nil else { return }
        recommendationActionLoading = key
        Task { @MainActor in
            defer { recommendationActionLoading = nil }
            let songs = await pluginRegistry.pluginPlaylistSongs(playlist)
            if songs.isEmpty {
                ToastCenter.shared.show("《\(playlist.title)》暂时没有内容")
            } else {
                openRoute(DiscoverRoute.pluginPlaylistSongs(songs, playlist.title))
            }
        }
    }

    private func loadHomeDiscoveryShelves() async {
        let signature = homeShelvesTaskID
        guard signature != homeShelvesSignature else { return }
        homeShelvesSignature = signature
        pluginRegistry.loadIfNeeded()
        // build48 全插件：首页栏目只来自已装插件的 coda.home@1，
        // 内置栏目已删；没装插件的平台不出现。
        // build77续：逐平台并行拉、哪个先回来先显示。此前等
        // 全部平台拉完才一次性赋值，一个慢平台（getHomeFeed
        // 最多等 15 秒）拖住所有卡片，打开软件半天没图没栏。
        await pluginRegistry.ensureReady()
        guard !Task.isCancelled else { return }
        let platformIDs = pluginRegistry.platforms
            .filter { $0.enabled && $0.pluginID != nil && $0.id != "spotify" }
            .map(\.id)
        var byPlatform: [String: [HomeDiscoveryShelf]] = [:]
        await withTaskGroup(
            of: (String, [PluginPlatformRegistry.PluginHomeShelf]).self
        ) { group in
            for platformID in platformIDs {
                group.addTask { [pluginRegistry] in
                    (platformID,
                     await pluginRegistry.homeShelves(onlyPlatformID: platformID))
                }
            }
            for await (platformID, pluginShelves) in group {
                guard !Task.isCancelled else { continue }
                byPlatform[platformID] = pluginShelves.map { pluginShelf in
                    let kind: HomeDiscoveryShelf.Kind = pluginShelf.songs.isEmpty
                        ? .pluginPlaylists(pluginShelf.playlists)
                        : .songs(pluginShelf.songs)
                    return HomeDiscoveryShelf(
                        title: pluginShelf.title,
                        platformID: pluginShelf.platformID,
                        platformName: pluginShelf.platformName,
                        provider: SearchProvider(
                            pluginPlatformID: pluginShelf.platformID),
                        kind: kind)
                }
                // 按「平台显示」顺序排平台，平台内按声明顺序；
                // 没排到的平台放最后。先到的先上屏，顺序不乱。
                let order = homeCardPlatformIDs
                let orderedIDs = order.filter { byPlatform[$0] != nil }
                    + byPlatform.keys.filter { !order.contains($0) }.sorted()
                homeShelves = orderedIDs.flatMap { byPlatform[$0] ?? [] }
                    .filter { !$0.isEmpty }
            }
        }
        guard !Task.isCancelled else { return }
        qqRadioStations = []
        qishuiRadioStations = []
        BeansLogger.shared.log(
            "首页栏目加载：\(homeShelves.map { "\($0.platformName)·\($0.title)" }.joined(separator: "/")) QQ电台\(qqRadioStations.count)个 汽水电台\(qishuiRadioStations.count)个",
            level: .info)
    }

    private func startQQRadio(_ station: QQMusicAPI.QQRadioStation) {
        let key = "qqRadio-\(station.id)"
        guard recommendationActionLoading == nil else { return }
        recommendationActionLoading = key
        Task { @MainActor in
            defer { recommendationActionLoading = nil }
            let songs = (try? await QQMusicAPI.shared.radioSongs(id: station.id)) ?? []
            if songs.isEmpty {
                ToastCenter.shared.show("\(station.name)暂时没有内容")
            } else {
                player.play(songs: songs, startAt: 0)
                ToastCenter.shared.show("已开启\(station.name)")
            }
        }
    }

    private func startQishuiRadio(_ station: QishuiMusicAPI.RadioStation) {
        let key = "qishuiRadio-\(station.id)"
        guard recommendationActionLoading == nil else { return }
        recommendationActionLoading = key
        Task { @MainActor in
            defer { recommendationActionLoading = nil }
            let songs = (try? await QishuiMusicAPI.shared.radioSongs(station)) ?? []
            if songs.isEmpty {
                ToastCenter.shared.show("\(station.name)暂时没有内容")
            } else {
                player.play(songs: songs, startAt: 0)
                ToastCenter.shared.show("已开启\(station.name)")
            }
        }
    }

    /// 各平台每日的统一取数（预拉与点开共用同一口径）。
    @MainActor
    private func fetchPlatformDaily(_ platformID: String) async -> [Song] {
        pluginRegistry.syncNativeLogin(platformID: platformID)
        let songs: [Song]
        switch platformID {
        case "netease":
            songs = (try? await NetEaseAPI.shared.dailyRecommend()) ?? []
        case "qq":
            songs = (try? await QQMusicAPI.shared.recommendSongs(limit: 30)) ?? []
        case "kugou":
            songs = await loadKugouDailySongs(limit: 30)
        case "qishui":
            songs = qishuiAPI.isLoggedIn
                ? ((try? await qishuiAPI.dailySongs(limit: 30)) ?? []) : []
        case "bodian":
            songs = (try? await BodianMusicAPI.shared.dailySongs(limit: 30)) ?? []
        case "bilibili":
            songs = (try? await BilibiliAPI.shared.recommendedSongs(limit: 30)) ?? []
        case "kuwo":
            songs = []
        default:
            songs = await pluginRegistry.dailySongs(platformID: platformID)
        }
        // build74：原生没拉到但插件已登录，走插件每日兜底，
        // 不让每日大卡空着/误报未登录。
        if songs.isEmpty,
           ["netease", "qq", "kugou", "qishui", "bodian"].contains(platformID),
           pluginRegistry.hasInstalledPlugin(platformID) {
            return await pluginRegistry.dailySongs(platformID: platformID)
        }
        return songs
    }

    /// 每日缓存写入内存+磁盘（当天有效，冷启动秒开）。
    @MainActor
    private func cachePlatformDaily(_ platformID: String, _ songs: [Song]) {
        guard !songs.isEmpty else { return }
        platformDailyCache[platformID] = songs
        PlatformDailyDiskCache.save(platformDailyCache)
    }

    /// 进首页后台并行预拉各平台每日，点开时直接用缓存进列表。
    /// build57：有磁盘缓存也后台刷新一遍（先用旧的秒开，新的到了替换）。
    @MainActor
    private func prefetchPlatformDaily() async {
        let ids = homeCardPlatformIDs.filter { $0 != "kuwo" }
        guard !ids.isEmpty else { return }
        await withTaskGroup(of: (String, [Song]).self) { group in
            for id in ids {
                group.addTask {
                    (id, await fetchPlatformDaily(id))
                }
            }
            for await (id, songs) in group where !songs.isEmpty {
                cachePlatformDaily(id, songs)
            }
        }
    }

    /// 点开某平台每日推荐：现拉该平台的歌再进歌单页（可随机/全部播放），
    /// 歌单页刷新也按该平台拉，不受当前切换到的平台影响。
    private func openPlatformDaily(key: String, title: String, provider: SearchProvider, fetch: @escaping () async -> [Song]) {
        guard recommendationActionLoading == nil else { return }
        if let cached = platformDailyCache[provider.pluginPlatformID],
           !cached.isEmpty {
            openRoute(DiscoverRoute.platformDailySongs(cached, provider))
            return
        }
        recommendationActionLoading = key
        Task { @MainActor in
            defer { recommendationActionLoading = nil }
            let songs = await fetch()
            cachePlatformDaily(provider.pluginPlatformID, songs)
            if songs.isEmpty {
                ToastCenter.shared.show("\(title)暂时没有内容")
            } else {
                openRoute(DiscoverRoute.platformDailySongs(songs, provider))
            }
        }
    }

    /// 酷我漫游单点：热搜词拉热门歌直接播（酷我没有私人漫游接口）。
    private func startKuwoRoaming() {
        guard recommendationActionLoading == nil else { return }
        recommendationActionLoading = "kuwoFM"
        Task { @MainActor in
            defer { recommendationActionLoading = nil }
            // 取歌加超时，慢就提示，不让按钮一直转圈干等。
            let songs = RoamingFeedback.filterRoaming(await roamingBucket(timeoutSeconds: 6) {
                await kuwoRoamingSongs()
            })
            if songs.isEmpty {
                ToastCenter.shared.show("酷我漫游暂时没有推荐")
            } else {
                player.play(songs: songs, startAt: 0)
                ToastCenter.shared.show("已开启酷我漫游")
            }
        }
    }

    @ViewBuilder
    private var qqRecommendationCards: some View {
        let cardHeight: CGFloat = isNativeClean ? 172 : 160
        VStack(alignment: .leading, spacing: 14) {
            if !isNativeClean {
                SectionHeader(title: "推荐")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    aggregateRoamingCard
                    neteaseRecommendationCard(
                        title: "每日推荐",
                        subtitle: dailyRecommendationSubtitle,
                        icon: "calendar",
                        coverURL: dailySongs.first?.coverURL,
                        gradient: [Color(red: 0.15, green: 0.55, blue: 0.92), Color(red: 0.20, green: 0.78, blue: 0.84)],
                        loadingKey: nil,
                        emphasized: true
                    ) {
                        BeansHaptics.tap()
                        openRoute(DiscoverRoute.dailySongs(dailySongs))
                    }
                    neteaseRecommendationCard(
                        title: "猜你喜欢",
                        subtitle: "点开直接播放",
                        icon: "heart.circle.fill",
                        coverURL: nil,
                        gradient: [Color(red: 0.10, green: 0.72, blue: 0.38), Color(red: 0.16, green: 0.86, blue: 0.55)],
                        loadingKey: "qqGuess",
                        emphasized: true
                    ) {
                        startQQGuessYouLike()
                    }
                    Color.clear.frame(width: 0, height: 1)
                }
                .padding(.vertical, 3)
                .frame(height: cardHeight + 6)
            }
            .beansCompatScrollClipDisabled()
            .padding(.trailing, isNativeClean ? -24 : 0)
        }
    }

    private var kugouRecommendationCards: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !isNativeClean {
                SectionHeader(title: "推荐")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    aggregateRoamingCard
                    neteaseRecommendationCard(
                        title: "每日推荐",
                        subtitle: dailyRecommendationSubtitle,
                        icon: "calendar",
                        coverURL: dailySongs.first?.coverURL,
                        gradient: [Color(red: 0.95, green: 0.36, blue: 0.28), Color(red: 0.96, green: 0.68, blue: 0.30)],
                        loadingKey: nil,
                        emphasized: true
                    ) {
                        BeansHaptics.tap()
                        openRoute(DiscoverRoute.dailySongs(dailySongs))
                    }

                    neteaseRecommendationCard(
                        title: "私人漫游",
                        subtitle: "从喜欢的歌开始漫游",
                        icon: "wave.3.right.circle.fill",
                        coverURL: nil,
                        gradient: [Color(red: 0.08, green: 0.46, blue: 0.82), Color(red: 0.18, green: 0.72, blue: 0.72)],
                        loadingKey: "kugouFM",
                        emphasized: true
                    ) {
                        startKugouPersonalFM()
                    }
                    Color.clear.frame(width: 0, height: 1)
                }
                .padding(.vertical, 3)
                .frame(height: isNativeClean ? 178 : 166)
            }
            .beansCompatScrollClipDisabled()
            .padding(.trailing, isNativeClean ? -24 : 0)
        }
    }

    private var neteaseRecommendationCards: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !isNativeClean {
                SectionHeader(title: "推荐")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    aggregateRoamingCard
                    neteaseRecommendationCard(
                        title: "每日推荐",
                        subtitle: dailyRecommendationSubtitle,
                        icon: "calendar",
                        coverURL: dailySongs.first?.coverURL,
                        gradient: [Color(red: 0.95, green: 0.36, blue: 0.28), Color(red: 0.96, green: 0.68, blue: 0.30)],
                        loadingKey: nil,
                        emphasized: true
                    ) {
                        BeansHaptics.tap()
                        openRoute(DiscoverRoute.dailySongs(dailySongs))
                    }

                    neteaseRecommendationCard(
                        title: "私人漫游",
                        subtitle: "从喜欢的歌开始漫游",
                        icon: "wave.3.right.circle.fill",
                        coverURL: nil,
                        gradient: [Color(red: 0.16, green: 0.22, blue: 0.42), Color(red: 0.41, green: 0.28, blue: 0.65)],
                        loadingKey: "fm",
                        emphasized: true
                    ) {
                        startPersonalFM()
                    }

                    neteaseRecommendationCard(
                        title: "心动模式",
                        subtitle: "你的红心歌曲和相似推荐",
                        icon: "heart.circle.fill",
                        coverURL: nil,
                        gradient: [Color(red: 0.84, green: 0.16, blue: 0.38), Color(red: 0.98, green: 0.43, blue: 0.35)],
                        loadingKey: "heartbeat",
                        emphasized: true
                    ) {
                        startHeartbeatMode()
                    }
                    Color.clear.frame(width: 0, height: 1)
                }
                .padding(.vertical, 3)
                .frame(height: isNativeClean ? 178 : 166)
            }
            .beansCompatScrollClipDisabled()
            .padding(.trailing, isNativeClean ? -24 : 0)
        }
    }

    private var dailySongCards: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 横滑歌曲卡：每日推荐前 8 首
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    aggregateRoamingCard
                    ForEach(Array(dailySongs.prefix(8).enumerated()), id: \.element.identityKey) { index, song in
                        Button {
                            BeansHaptics.tap()
                            player.play(songs: dailySongs, startAt: index)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                CoverImage(url: song.coverURL, song: song, size: isNativeClean ? 156 : 108, cornerRadius: isNativeClean ? 14 : 16)
                                    .overlay(alignment: .topLeading) {
                                    if showSongVIPBadge, song.isVIP {
                                            Text("VIP")
                                                .font(BeansFont.appFont(9, .bold))
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1.5)
                                                .background(Capsule().fill(Color(red: 0.93, green: 0.25, blue: 0.22)))
                                                .padding(6)
                                        }
                                    }
                                    .overlay(alignment: .bottomTrailing) {
                                        dailyPlayStateBadge(for: song)
                                    }
                                Text(song.name)
                                    .font(BeansFont.appFont(isNativeClean ? 15 : 12, isNativeClean ? .bold : .medium))
                                    .foregroundStyle(Color.beansLabel)
                                    .lineLimit(1)
                                    .frame(width: isNativeClean ? 156 : 108, alignment: .leading)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                Text(song.artists.isEmpty ? song.album : song.artists)
                                    .font(BeansFont.appFont(10))
                                    .foregroundStyle(Color.beansComment)
                                    .lineLimit(1)
                                    .frame(width: isNativeClean ? 156 : 108, alignment: .leading)
                            }
                        }
                        .buttonStyle(GlassPressButtonStyle(scale: 0.94))
                    }
                    Button {
                        BeansHaptics.tap()
                        openRoute(DiscoverRoute.dailySongs(dailySongs))
                    } label: {
                        VStack(spacing: 5) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 15, weight: .semibold))
                            Text("查看更多")
                                .font(BeansFont.appFont(11, .semibold))
                        }
                        .foregroundStyle(Color.beansLabel)
                            .frame(width: isNativeClean ? 72 : 68, height: isNativeClean ? 132 : 96)
                        .background { BeansGlass(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)) }
                    }
                    .buttonStyle(GlassPressButtonStyle(scale: 0.94))
                    Color.clear.frame(width: isNativeClean ? 0 : 8, height: 1)
                }
                .padding(.vertical, 2)
            }
            .beansCompatScrollClipDisabled()
            // 保留首页左侧起始边距，右侧滚动时才延伸到屏幕边缘。
            .padding(.trailing, isNativeClean ? -24 : 0)
        }
    }

    private var dailyRecommendationSubtitle: String {
        if dailySongs.isEmpty {
            return beansLocalized("每天 6:00 更新", "Refreshes at 6:00 daily")
        }
        return String(format: beansLocalized("%d 首 · 每天 6:00 更新", "%d songs · refreshes at 6:00 daily"), dailySongs.count)
    }

    @ViewBuilder
    private func neteaseRecommendationCard(
        title: String,
        subtitle: String,
        icon: String,
        coverURL: URL?,
        gradient: [Color],
        loadingKey: String?,
        emphasized: Bool = false,
        translucent: Bool = false,
        large: Bool = false,
        platform: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        // All recommendation cards share one size (like Kugou's row):
        // QQ 每日推荐 / 猜你喜欢 match 私人漫游 exactly.
        // large = 仿 Coda 专属精选大竖卡（2026-12-20 用户截图要求）：
        // 约 248x330，下一张露边，右上角平台标，底部专属推荐+大标题。
        let cardWidth: CGFloat = large ? 248 : (emphasized ? (isNativeClean ? 172 : 160) : (isNativeClean ? 160 : 148))
        let cardHeight: CGFloat = large ? 330 : cardWidth
        let cardRadius: CGFloat = large ? 22 : 10
        Button(action: action) {
            ZStack(alignment: .bottomLeading) {
                // 渐变底常驻：封面加载中/失败时露渐变，不再灰底
                // （2026-12-21 汽水卡片加载不出来反馈）。
                RoundedRectangle(cornerRadius: cardRadius, style: .continuous)
                    .fill(LinearGradient(
                        colors: translucent
                            ? [Color.white.opacity(0.16), Color.white.opacity(0.07)]
                            : gradient,
                        startPoint: .topLeading, endPoint: .bottomTrailing))
                if let coverURL {
                    CoverImage(url: coverURL, size: cardHeight, aspectRatio: cardWidth / cardHeight, cornerRadius: 6, transparentPlaceholder: true)
                        .frame(width: cardWidth, height: cardHeight)
                        .overlay {
                            LinearGradient(
                                colors: [.black.opacity(0.05), .black.opacity(0.62)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        }
                } else {
                    RoundedRectangle(cornerRadius: cardRadius, style: .continuous)
                        .fill(LinearGradient(
                            // 半透明时用白透底，不再叠橙红渐变，否则封面颜色透不出来、
                            // 汽水板块看着永远是红的（2026-12-20 用户截图反馈）。
                            colors: translucent
                                ? [Color.white.opacity(0.16), Color.white.opacity(0.07)]
                                : gradient,
                            startPoint: .topLeading, endPoint: .bottomTrailing))
                        .overlay(alignment: .topTrailing) {
                            Circle()
                                .fill(.white.opacity(0.16))
                                .frame(width: large ? 150 : 92, height: large ? 150 : 92)
                                .offset(x: large ? 40 : 24, y: large ? -44 : -26)
                        }
                        .overlay(alignment: .center) {
                            Image(systemName: icon)
                                .font(.system(size: large ? 84 : 46, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.32))
                                .offset(x: large ? 52 : 34, y: large ? -52 : -18)
                        }
                }

                if large, let platform {
                    // Coda 大卡右上角的平台标
                    Text(platform)
                        .font(BeansFont.appFont(15, .bold))
                        .foregroundStyle(.white.opacity(0.95))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(18)
                }

                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 7) {
                        Image(systemName: icon)
                            .font(.system(size: 15, weight: .bold))
                        if let loadingKey, recommendationActionLoading == loadingKey {
                            ProgressView()
                                .tint(.white)
                                .scaleEffect(0.72)
                        }
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    Spacer(minLength: 0)
                    if large {
                        Text("专属推荐")
                            .font(BeansFont.appFont(14, .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(1)
                    }
                    Text(LocalizedStringKey(title))
                        .font(BeansFont.appFont(large ? 26 : (isNativeClean ? 20 : 18), .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(BeansFont.appFont(large ? 14 : 12, .semibold))
                        .foregroundStyle(.white.opacity(0.78))
                        .lineLimit(2)
                        .minimumScaleFactor(0.82)
                }
                .padding(large ? 18 : 14)
            }
            .frame(width: cardWidth, height: cardHeight)
            .clipShape(RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
            // 大卡不加阴影：横滑一排大卡逐张算阴影是掉帧大户，
            // 封面本身已有层次（2026-12-21 卡片滑动不流畅）。
            .shadow(color: Color.black.opacity(large ? 0 : (isNativeClean ? 0.06 : 0.12)), radius: large ? 0 : 16, x: 0, y: large ? 0 : 8)
            .contentShape(RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
        }
        .buttonStyle(GlassPressButtonStyle(scale: 0.95))
        .disabled(loadingKey != nil && recommendationActionLoading != nil)
    }

    @MainActor

    @ViewBuilder
    private var bodianRecommendationCards: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !isNativeClean {
                SectionHeader(title: "推荐")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    aggregateRoamingCard
                    neteaseRecommendationCard(
                        title: "每日推荐",
                        subtitle: dailyRecommendationSubtitle,
                        icon: "calendar",
                        coverURL: dailySongs.first?.coverURL,
                        gradient: [Color(red: 0.55, green: 0.35, blue: 0.98), Color(red: 0.35, green: 0.20, blue: 0.85)],
                        loadingKey: nil,
                        emphasized: true
                    ) {
                        BeansHaptics.tap()
                        openRoute(DiscoverRoute.dailySongs(dailySongs))
                    }
                    neteaseRecommendationCard(
                        title: "私人漫游",
                        subtitle: "点开直接播放",
                        icon: "wave.3.right.circle.fill",
                        coverURL: nil,
                        gradient: [Color(red: 0.20, green: 0.65, blue: 0.95), Color(red: 0.45, green: 0.35, blue: 0.98)],
                        loadingKey: "bodianFM",
                        emphasized: true
                    ) {
                        startBodianPersonalFM()
                    }
                    if !bodianAPI.isLoggedIn, !pluginRegistry.hasInstalledPlugin("bodian") {
                        neteaseRecommendationCard(
                            title: "登录波点音乐",
                            subtitle: "扫码登录后开启漫游",
                            icon: "qrcode.viewfinder",
                            coverURL: nil,
                            gradient: [Color(red: 0.95, green: 0.55, blue: 0.20), Color(red: 0.85, green: 0.30, blue: 0.55)],
                            loadingKey: nil,
                            emphasized: true
                        ) {
                            BeansHaptics.tap()
                            showBodianLogin = true
                        }
                    }
                    Color.clear.frame(width: 0, height: 1)
                }
                .padding(.vertical, 3)
                .frame(height: isNativeClean ? 178 : 166)
            }
            .beansCompatScrollClipDisabled()
            .padding(.trailing, isNativeClean ? -24 : 0)
        }
        .sheet(isPresented: $showBodianLogin) {
            BodianLoginSheet()
                .environmentObject(theme)
        }
    }


    // MARK: - 聚合漫游（同 Coda：各平台漫游混在一起播）

    private var aggregateRoamingCard: some View {
        neteaseRecommendationCard(
            title: "聚合漫游",
            subtitle: "网易云/QQ/酷狗/汽水/波点/酷我混播",
            icon: "shuffle.circle.fill",
            coverURL: nil,
            gradient: [Color(red: 0.45, green: 0.20, blue: 0.85), Color(red: 0.92, green: 0.30, blue: 0.62)],
            loadingKey: nil,
            emphasized: true
        ) {
            // 点卡直接播，不跳设置页（2026-12-22 用户反馈）。
            startAggregateRoaming(append: false)
        }
    }

    /// 首页大卡下方的一条跨平台聚合漫游横条（仿 Coda，2026-12-20 用户截图）：
    /// 左边粉紫圆标、标题+融合平台、右边播放钮，点横条直接混播；
    /// 设置页单独走最右边小齿轮（2026-12-22 用户反馈点横条跳设置页）。
    private var aggregateRoamingBar: some View {
        HStack(spacing: 6) {
            Button {
                startAggregateRoaming(append: false)
            } label: {
                HStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(LinearGradient(
                                colors: [Color(red: 0.92, green: 0.30, blue: 0.62), Color(red: 0.45, green: 0.20, blue: 0.85)],
                                startPoint: .topLeading, endPoint: .bottomTrailing))
                        Image(systemName: "wave.3.right")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 52, height: 52)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("跨平台聚合漫游")
                            .font(BeansFont.appFont(17, .bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text("融合各平台私人 FM、每日推荐与猜你喜欢")
                            .font(BeansFont.appFont(13, .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }

                    Spacer(minLength: 0)

                    if aggregateRoamingLoading {
                        ProgressView()
                            .frame(width: 44, height: 44)
                    } else {
                        ZStack {
                            Circle()
                                .fill(Color.primary.opacity(0.06))
                            Image(systemName: "play.fill")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.primary.opacity(0.75))
                        }
                        .frame(width: 44, height: 44)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("跨平台聚合漫游，点开直接播放")

            // 设置单独一个小钮：点横条直接播，点这里才进设置页。
            Button {
                showAggregateRoaming = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 52)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("聚合漫游设置")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(uiColor: .secondarySystemBackground))
        )
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - 聚合漫游设置页（仿 Coda，2026-12-21 用户截图要求）

    /// 参与聚合漫游的平台：已安装并启用的插件平台，按首页卡片
    /// 同一份顺序排；插件还没加载完时为空，开始时走旧兜底。
    private var aggregateRoamingPlatforms: [PluginPlatformRegistry.Platform] {
        let order = homeCardPlatformIDs
        return pluginRegistry.platforms
            .filter(\.enabled)
            .sorted {
                (order.firstIndex(of: $0.id) ?? Int.max)
                    < (order.firstIndex(of: $1.id) ?? Int.max)
            }
    }

    private func aggregateRoamingLoggedIn(
        _ platform: PluginPlatformRegistry.Platform
    ) -> Bool {
        switch platform.id {
        case "netease": return auth.isLoggedIn || platform.hasPluginSession
        case "qq": return QQMusicAuth.shared.isLoggedIn || platform.hasPluginSession
        case "kugou": return KugouMusicAuth.shared.isLoggedIn || platform.hasPluginSession
        case "qishui": return qishuiAPI.isLoggedIn || platform.hasPluginSession
        case "bodian": return bodianAPI.isLoggedIn || platform.hasPluginSession
        default: return platform.hasPluginSession
        }
    }

    private func aggregateRoamingSourceTitle(_ platformID: String) -> String {
        aggregateRoamingSourceByID[platformID] == "daily"
            ? "每日推荐" : "智能漫游（推荐）"
    }

    private func saveAggregateRoamingSettings() {
        UserDefaults.standard.set(
            Array(aggregateRoamingDisabledIDs),
            forKey: "beans.aggregateRoaming.disabledIDs")
        UserDefaults.standard.set(
            aggregateRoamingSourceByID,
            forKey: "beans.aggregateRoaming.sourceByID")
    }

    private var aggregateRoamingSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("把所有已启用音乐平台的私人 FM、每日推荐与猜你喜欢自动去重混合，一键开启全平台随机电台。")
                            .font(BeansFont.appFont(15))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 12) {
                            Button {
                                startAggregateRoaming(append: false)
                            } label: {
                                HStack(spacing: 8) {
                                    if aggregateRoamingLoading {
                                        ProgressView().tint(.white)
                                    } else {
                                        Image(systemName: "play.fill")
                                    }
                                    Text(aggregateRoamingLoading
                                         ? "正在开启…" : "立即开始聚合漫游")
                                        .font(BeansFont.appFont(16, .bold))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 15)
                                .background(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(Color(red: 0.92, green: 0.27, blue: 0.30)))
                            }
                            .buttonStyle(.plain)
                            .disabled(aggregateRoamingLoading)

                            Button {
                                startAggregateRoaming(append: true)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "plus.circle")
                                    Text("续播一批")
                                        .font(BeansFont.appFont(16, .bold))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 15)
                                .background(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(Color(uiColor: .tertiarySystemFill)))
                            }
                            .buttonStyle(.plain)
                            .disabled(aggregateRoamingLoading)
                        }
                    }
                    .padding(16)
                    .background(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(Color(uiColor: .secondarySystemGroupedBackground)))

                    // build57：漫游偏好——英文过滤、不喜欢记录、换一批
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(isOn: $roamingFilterEnglish) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("漫游过滤英文歌")
                                    .font(BeansFont.appFont(15))
                                Text("开启后各平台漫游和聚合漫游只推中文歌")
                                    .font(BeansFont.appFont(12))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .tint(Color(red: 0.92, green: 0.27, blue: 0.30))
                        Divider()
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("不喜欢的歌：\(roamingDislikedCount) 首")
                                    .font(BeansFont.appFont(15))
                                Text("播放页更多菜单点「不喜欢这首」，漫游少推")
                                    .font(BeansFont.appFont(12))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("清除记录") {
                                RoamingFeedback.clearDisliked()
                                roamingDislikedCount = 0
                                ToastCenter.shared.show("已清除不喜欢记录")
                            }
                            .font(BeansFont.appFont(14, .semibold))
                            .foregroundStyle(Color(red: 0.92, green: 0.27, blue: 0.30))
                            .disabled(roamingDislikedCount == 0)
                        }
                        Divider()
                        Button {
                            startAggregateRoaming(append: false)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                Text("换一批重新漫游")
                                    .font(BeansFont.appFont(15, .bold))
                            }
                            .foregroundStyle(Color(red: 0.92, green: 0.27, blue: 0.30))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color(red: 0.92, green: 0.27, blue: 0.30).opacity(0.10)))
                        }
                        .buttonStyle(.plain)
                        .disabled(aggregateRoamingLoading)
                    }
                    .padding(16)
                    .background(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(Color(uiColor: .secondarySystemGroupedBackground)))
                    .onAppear { roamingDislikedCount = RoamingFeedback.dislikedCount }

                    Text("参与漫游的平台与模式")
                        .font(BeansFont.appFont(20, .bold))
                        .foregroundStyle(.secondary)

                    if aggregateRoamingPlatforms.isEmpty {
                        Text("还没有安装平台插件：到「我的 → 插件 → 插件源」安装并登录后，这里会出现对应平台。")
                            .font(BeansFont.appFont(14))
                            .foregroundStyle(.secondary)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .fill(Color(uiColor: .secondarySystemGroupedBackground)))
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(aggregateRoamingPlatforms.enumerated()),
                                    id: \.element.id) { index, platform in
                                aggregateRoamingRow(platform)
                                if index < aggregateRoamingPlatforms.count - 1 {
                                    Divider().padding(.leading, 16)
                                }
                            }
                        }
                        .background(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .fill(Color(uiColor: .secondarySystemGroupedBackground)))
                    }
                }
                .padding(16)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("跨平台聚合漫游")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { showAggregateRoaming = false }
                        .foregroundStyle(Color(red: 0.92, green: 0.27, blue: 0.30))
                }
            }
        }
        .presentationDragIndicator(.visible)
    }

    private func aggregateRoamingRow(
        _ platform: PluginPlatformRegistry.Platform
    ) -> some View {
        let loggedIn = aggregateRoamingLoggedIn(platform)
        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(platform.name)
                        .font(BeansFont.appFont(17, .bold))
                    Text(loggedIn ? "已登录" : (platform.pluginID != nil ? "插件通道" : "未登录"))
                        .font(BeansFont.appFont(13))
                        .foregroundStyle(loggedIn ? Color.green : Color.secondary)
                }
                Text("推荐来源")
                    .font(BeansFont.appFont(15))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 10) {
                Toggle("", isOn: Binding(
                    get: { !aggregateRoamingDisabledIDs.contains(platform.id) },
                    set: { enabled in
                        if enabled {
                            aggregateRoamingDisabledIDs.remove(platform.id)
                        } else {
                            aggregateRoamingDisabledIDs.insert(platform.id)
                        }
                        saveAggregateRoamingSettings()
                    }
                ))
                .labelsHidden()
                .tint(Color(red: 0.92, green: 0.27, blue: 0.30))
                Menu {
                    Button {
                        aggregateRoamingSourceByID[platform.id] = "smart"
                        saveAggregateRoamingSettings()
                    } label: {
                        if aggregateRoamingSourceByID[platform.id] != "daily" {
                            Label("智能漫游（推荐）", systemImage: "checkmark")
                        } else {
                            Text("智能漫游（推荐）")
                        }
                    }
                    Button {
                        aggregateRoamingSourceByID[platform.id] = "daily"
                        saveAggregateRoamingSettings()
                    } label: {
                        if aggregateRoamingSourceByID[platform.id] == "daily" {
                            Label("每日推荐", systemImage: "checkmark")
                        } else {
                            Text("每日推荐")
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(aggregateRoamingSourceTitle(platform.id))
                            .font(BeansFont.appFont(16))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(Color(red: 0.92, green: 0.27, blue: 0.30))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    /// 单个平台按所选推荐来源取歌：智能漫游走私人 FM/猜你喜欢/
    /// 推荐流，每日推荐走各平台每日；原生没登录时用插件通道兜底。
    /// 音质走各平台原有取流逻辑，不降音质。
    private func aggregateRoamingSongs(platformID: String,
                                       daily: Bool) async -> [Song] {
        pluginRegistry.syncNativeLogin(platformID: platformID)
        let songs = await aggregateRoamingNativeSongs(platformID: platformID, daily: daily)
        // build76：原生登录态不通/拉空时走插件通道兜底，
        // 不让已装插件的平台在聚合里整栏落空像未登入。
        if songs.isEmpty, pluginRegistry.hasInstalledPlugin(platformID),
           ["netease", "qq", "kugou", "qishui", "bodian"].contains(platformID) {
            return daily
                ? await pluginRegistry.dailySongs(platformID: platformID)
                : await pluginRegistry.roamingSongs(platformID: platformID)
        }
        return songs
    }

    private func aggregateRoamingNativeSongs(platformID: String,
                                             daily: Bool) async -> [Song] {
        switch platformID {
        case "netease" where auth.isLoggedIn:
            return daily
                ? ((try? await NetEaseAPI.shared.dailyRecommend()) ?? [])
                : ((try? await NetEaseAPI.shared.personalFM(limit: 9)) ?? [])
        case "qq" where QQMusicAuth.shared.isLoggedIn:
            return (try? await QQMusicAPI.shared.recommendSongs(
                limit: daily ? 30 : 20)) ?? []
        case "kugou" where KugouMusicAuth.shared.isLoggedIn:
            return daily
                ? await loadKugouDailySongs(limit: 30)
                : ((try? await KugouMusicAPI.shared.personalFM(limit: 9)) ?? [])
        case "qishui" where qishuiAPI.isLoggedIn:
            return daily
                ? ((try? await qishuiAPI.dailySongs(limit: 30)) ?? [])
                : ((try? await qishuiAPI.feedSongs(
                    scene: .defaultRecommendation)) ?? [])
        case "bodian" where bodianAPI.isLoggedIn:
            return daily
                ? ((try? await bodianAPI.dailySongs(limit: 30)) ?? [])
                : await bodianRoamingSongs(loggedIn: true)
        case "kuwo":
            return await kuwoRoamingSongs()
        case "bilibili":
            let songs = (try? await BilibiliAPI.shared
                .recommendedSongs(limit: 30)) ?? []
            return songs.shuffled()
        default:
            return daily
                ? await pluginRegistry.dailySongs(platformID: platformID)
                : await pluginRegistry.roamingSongs(platformID: platformID)
        }
    }

    /// 波点漫游：登录了用私人漫游，没登录/拉不到就用波点首页推荐兜底，
    /// 保证波点始终参与聚合。
    private func bodianRoamingSongs(loggedIn: Bool) async -> [Song] {
        if loggedIn, let songs = try? await bodianAPI.personalFM(), !songs.isEmpty {
            return songs
        }
        return (try? await bodianAPI.dailySongs(limit: 30)) ?? []
    }

    /// 酷我漫游：酷我没有私人漫游接口，用酷我热搜词拉热门歌参与聚合，
    /// 播放走原有酷我取流（第三方音源解析），不降音质。
    private func kuwoRoamingSongs() async -> [Song] {
        var keywords = (try? await AdditionalCatalogSearchAPI.hotKeywords(for: .kuwo)) ?? []
        if keywords.isEmpty { keywords = ["热门", "抖音热歌", "新歌"] }
        // 三个关键词并行搜，不再串行等（串行最慢能拖 30 秒，聚合像点不动）。
        let picked = Array(keywords.shuffled().prefix(2))
        var songs: [Song] = []
        await withTaskGroup(of: [Song].self) { group in
            for keyword in picked {
                group.addTask {
                    (try? await AdditionalCatalogSearchAPI.searchKuwo(keyword: keyword, limit: 10)) ?? []
                }
            }
            for await found in group { songs.append(contentsOf: found) }
        }
        return Array(songs.shuffled().prefix(30))
    }

    /// 单个平台取歌加超时：慢的平台超时跳过，不拖住整条聚合漫游。
    /// 不用 withTaskGroup 等取消——有的平台请求不响应取消，task group
    /// 会一直等它结束，超时等于没超时，整条卡住、按钮像点不动
    /// （2026-12-20 build36 用户反馈）。改竞速：谁先到用谁，
    /// 超时直接返回空，慢请求在后台自己结束、不阻塞播放。
    private func roamingBucket(timeoutSeconds: Double = 5,
                               _ work: @escaping () async -> [Song]) async -> [Song] {
        await withCheckedContinuation { continuation in
            let gate = RoamingBucketGate(continuation)
            Task {
                let songs = await work()
                gate.resume(songs)
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                gate.resume([])
            }
        }
    }

    /// 首页大卡封面：预载各平台推荐歌的封面图（2026-12-20 用户反馈大卡纯色没图）。
    /// 拉不到的平台保留渐变底，不占位假图；音质/取流不动。
    private func platformCover(_ platform: String, _ index: Int) -> URL? {
        guard let urls = platformCardCovers[platform], !urls.isEmpty else { return nil }
        return urls[index % urls.count]
    }

    private func loadPlatformCardCovers() async {
        await pluginRegistry.ensureReady()
        pluginRegistry.syncAllNativeLogins()
        let signature = homeShelvesTaskID
        if signature == platformCardCoversSignature {
            // 签名没变但还有平台没封面：隔 45 秒允许重试一次，
            // 避免首拉失败后卡片一直没图；已有封面的不重拉。
            let missingCover = ["网易云", "QQ音乐", "酷狗", "汽水", "波点"]
                .contains { platformCardCovers[$0]?.isEmpty ?? true }
            guard missingCover,
                  Date().timeIntervalSince(platformCardCoversLastAttempt) > 45
            else { return }
        }
        platformCardCoversSignature = signature
        platformCardCoversLastAttempt = Date()
        let neteaseLoggedIn = auth.isLoggedIn
        let qqLoggedIn = QQMusicAuth.shared.isLoggedIn
        let kugouLoggedIn = KugouMusicAuth.shared.isLoggedIn
        let qishuiLoggedIn = qishuiAPI.isLoggedIn
        // build79：逐平台并行拉、哪个先回来哪个先上图。此前 9 个
        // 平台 async let 全 await 完才一次性赋值，最慢的平台
        // （5 秒超时）拖住所有大卡，打开软件整排纯色等图。
        // 中文名与插件 id 双键存：大卡按中文名取，插件补拉按 id
        // 判断，两边对不上时汽水等平台封面永远上不了卡（2026-12-21）。
        var covers: [String: [URL]] = [:]
        await withTaskGroup(of: ([String], [Song]).self) { group in
            group.addTask {
                (["网易云", "netease"], await self.roamingBucket {
                    neteaseLoggedIn ? ((try? await NetEaseAPI.shared.dailyRecommend()) ?? []) : []
                })
            }
            group.addTask {
                (["QQ音乐", "qq"], await self.roamingBucket {
                    qqLoggedIn ? ((try? await QQMusicAPI.shared.recommendSongs(limit: 10)) ?? []) : []
                })
            }
            group.addTask {
                (["酷狗", "kugou"], await self.roamingBucket {
                    kugouLoggedIn ? await self.loadKugouDailySongs(limit: 10) : []
                })
            }
            group.addTask {
                (["汽水", "qishui"], await self.roamingBucket {
                    qishuiLoggedIn ? ((try? await self.qishuiAPI.feedSongs(scene: .defaultRecommendation)) ?? []) : []
                })
            }
            group.addTask {
                (["波点", "bodian"], await self.roamingBucket {
                    (try? await self.bodianAPI.dailySongs(limit: 10)) ?? []
                })
            }
            group.addTask {
                (["酷我", "kuwo"], await self.roamingBucket {
                    (try? await AdditionalCatalogSearchAPI.searchKuwo(keyword: "热门", limit: 10)) ?? []
                })
            }
            group.addTask {
                (["哔哩哔哩", "bilibili"], await self.roamingBucket {
                    (try? await BilibiliAPI.shared.recommendedSongs(limit: 10)) ?? []
                })
            }
            group.addTask {
                (["Apple Music", "applemusic"], await self.roamingBucket {
                    await PluginPlatformRegistry.shared.recommendedSongs(platformID: "applemusic")
                })
            }
            // 咪咕此前不在封面预载里，卡片只能靠栏目首歌封面，
            // 栏目没拉到就纯色没图（2026-12-21 用户反馈）。
            group.addTask {
                (["咪咕", "咪咕音乐", "migu"], await self.roamingBucket {
                    (try? await AdditionalCatalogSearchAPI.searchMigu(keyword: "热门", limit: 10)) ?? []
                })
            }
            for await (keys, songs) in group {
                var seen = Set<String>()
                let urls = songs.compactMap(\.coverURL)
                    .filter { seen.insert($0.absoluteString).inserted }
                guard !urls.isEmpty else { continue }
                // 合并而不是整表替换：重拉时先保留已有封面，
                // 避免卡片闪回纯色；拉到就存盘，下次冷开直接用。
                for key in keys {
                    covers[key] = urls
                    platformCardCovers[key] = urls
                }
                PlatformCardCoverCache.save(platformCardCovers)
            }
        }
        // 其它新装插件平台：用它自己的漫游/推荐歌封面，
        // 按平台 id 存，卡片直接按 id 取，不靠平台名对齐。
        // 逐个补、补到就上图，不挡已拉到的封面。
        // build79：判断用本次拉到的 covers 不用 platformCardCovers，
        // 冷开种子缓存让后者一开始就非空，插件平台封面会永远不刷新。
        for platform in pluginRegistry.platforms
        where platform.enabled && platform.pluginID != nil
            && covers[platform.id] == nil {
            let songs = await roamingBucket {
                await PluginPlatformRegistry.shared.roamingSongs(platformID: platform.id)
            }
            var seen = Set<String>()
            let urls = songs.compactMap(\.coverURL)
                .filter { seen.insert($0.absoluteString).inserted }
            if !urls.isEmpty {
                covers[platform.id] = urls
                platformCardCovers[platform.id] = urls
                // 同步到大卡实际取的中文键（汽水插件登录、原生没登录时
                // 只存 id 的话卡片还是没图）。
                let cardKey = [
                    "netease": "网易云", "qq": "QQ音乐", "kugou": "酷狗",
                    "qishui": "汽水", "bodian": "波点", "kuwo": "酷我",
                    "bilibili": "哔哩哔哩", "migu": "咪咕",
                ][platform.id] ?? platform.shortName
                if platformCardCovers[cardKey]?.isEmpty ?? true {
                    covers[cardKey] = urls
                    platformCardCovers[cardKey] = urls
                }
                PlatformCardCoverCache.save(platformCardCovers)
            }
        }
        BeansLogger.shared.log(
            "首页大卡封面：\(covers.map { "\($0.key)\($0.value.count)张" }.sorted().joined(separator: "/"))",
            level: .info)
    }

    /// 跨平台聚合漫游（仿 Coda 设置页，2026-12-21）：只拉设置页里
    /// 打开的平台，各按所选推荐来源（智能漫游/每日推荐）并行取歌，
    /// 每平台 6 秒超时跳过，按平台轮流交错、歌名+歌手去重，凑满
    /// 60 首。append=false 立即开始（替换队列并关页），true 续播
    /// 一批（追加到当前队列后面，不打断正在播的歌）。
    private func startAggregateRoaming(append: Bool) {
        BeansHaptics.tap()
        guard !aggregateRoamingLoading else { return }
        var platformIDs = aggregateRoamingPlatforms
            .map(\.id)
            .filter { !aggregateRoamingDisabledIDs.contains($0) }
        if aggregateRoamingPlatforms.isEmpty {
            // 插件还没加载完：按旧行为拉核心平台，避免点下去没歌。
            platformIDs = ["netease", "qq", "kugou", "qishui", "bodian", "kuwo"]
        }
        guard !platformIDs.isEmpty else {
            ToastCenter.shared.show("请至少打开一个平台")
            return
        }
        let sourceByID = aggregateRoamingSourceByID
        aggregateRoamingLoading = true
        aggregateRoamingGeneration += 1
        let generation = aggregateRoamingGeneration
        ToastCenter.shared.show(
            append ? "正在续播一批…" : "正在开启聚合漫游…", duration: 5)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if aggregateRoamingGeneration == generation {
                aggregateRoamingLoading = false
            }
        }
        let fallbackSongs = homeShelves.flatMap(\.songs) + dailySongs
        Task { @MainActor in
            defer {
                if aggregateRoamingGeneration == generation {
                    aggregateRoamingLoading = false
                }
            }
            var fetched: [String: [Song]] = [:]
            await withTaskGroup(of: (String, [Song]).self) { group in
                for platformID in platformIDs {
                    group.addTask { @MainActor in
                        let songs = await self.roamingBucket(timeoutSeconds: 6) {
                            await self.aggregateRoamingSongs(
                                platformID: platformID,
                                daily: sourceByID[platformID] == "daily")
                        }
                        return (platformID, songs)
                    }
                }
                for await (platformID, songs) in group {
                    fetched[platformID] = songs
                }
            }
            BeansLogger.shared.log(
                "聚合漫游各平台返回：\(platformIDs.map { "\($0)\(fetched[$0]?.count ?? 0)首" }.joined(separator: "/")) append=\(append)",
                level: .info)
            let buckets = platformIDs.compactMap { fetched[$0] }
                .filter { !$0.isEmpty }
            var seen = Set<String>()
            var mixed: [Song] = []
            let maxCount = buckets.map(\.count).max() ?? 0
            for row in 0..<maxCount where mixed.count < 60 {
                for bucket in buckets where row < bucket.count && mixed.count < 60 {
                    let song = bucket[row]
                    let signature = song.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        + "|" + song.artists.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if seen.insert(signature).inserted {
                        mixed.append(song)
                    }
                }
            }
            // build57：聚合漫游过滤不喜欢/英文歌（开关在漫游设置页）。
            mixed = RoamingFeedback.filterRoaming(mixed)
            if !mixed.isEmpty {
                if append, !player.queue.isEmpty {
                    player.append(songs: mixed)
                    ToastCenter.shared.show("已续播一批 \(mixed.count) 首", duration: 4)
                } else {
                    player.play(songs: mixed, startAt: 0)
                    showAggregateRoaming = false
                }
            } else if !append, !fallbackSongs.isEmpty {
                var fallbackSeen = Set<String>()
                let fallback = fallbackSongs.filter {
                    fallbackSeen.insert($0.identityKey).inserted
                }
                player.play(songs: Array(fallback.shuffled().prefix(60)), startAt: 0)
                showAggregateRoaming = false
                ToastCenter.shared.show("聚合漫游各平台没返回，先播首页推荐", duration: 5)
            } else {
                ToastCenter.shared.show(
                    "聚合漫游没拉到歌，确认各平台已登录再点一次", duration: 5)
            }
        }
    }

    private func startBodianPersonalFM() {
        pluginRegistry.syncNativeLogin(platformID: "bodian")
        guard bodianAPI.isLoggedIn else {
            if pluginRegistry.hasInstalledPlugin("bodian") {
                startPluginRoaming("bodian")
            } else {
                showBodianLogin = true
            }
            return
        }
        guard recommendationActionLoading == nil else { return }
        recommendationActionLoading = "bodianFM"
        Task { @MainActor in
            defer { recommendationActionLoading = nil }
            do {
                let songs = RoamingFeedback.filterRoaming(try await bodianAPI.personalFM())
                if songs.isEmpty {
                    ToastCenter.shared.show("波点私人漫游暂时没有推荐")
                } else {
                    player.play(songs: songs, startAt: 0)
                    ToastCenter.shared.show("已开启波点私人漫游")
                }
            } catch {
                BeansLogger.shared.log("波点私人漫游加载失败：\(error.localizedDescription)", level: .error)
                ToastCenter.shared.show("波点私人漫游加载失败")
            }
        }
    }

    @ViewBuilder
    private func qishuiRecommendationCards(includeAggregateAndDaily: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if !isNativeClean {
                SectionHeader(title: "汽水漫游")
            }
            if !qishuiAPI.isLoggedIn, !pluginRegistry.hasInstalledPlugin("qishui") {
                neteaseRecommendationCard(
                    title: "登录汽水音乐",
                    subtitle: "扫码登录后开启漫游",
                    icon: "qrcode.viewfinder",
                    coverURL: nil,
                    gradient: [Color(red: 0.98, green: 0.45, blue: 0.16), Color(red: 0.99, green: 0.72, blue: 0.25)],
                    loadingKey: nil,
                    emphasized: true
                ) {
                    BeansHaptics.tap()
                    showQishuiLogin = true
                }
            } else {
                // 汽水板块纵向排：两列网格往下排，不再横滑（2026-12-09 用户要求）
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 14),
                        GridItem(.flexible(), spacing: 14)
                    ],
                    alignment: .leading,
                    spacing: 14
                ) {
                    if includeAggregateAndDaily {
                        // 汽水每日推荐：默认推荐流，点开进歌单页（可随机/全部播放）
                        aggregateRoamingCard
                        neteaseRecommendationCard(
                            title: "每日推荐",
                            subtitle: "默认推荐",
                            icon: "calendar",
                            coverURL: nil,
                            gradient: [Color(red: 0.98, green: 0.45, blue: 0.16), Color(red: 0.99, green: 0.72, blue: 0.25)],
                            loadingKey: "qishuiDaily",
                            emphasized: true,
                            translucent: player.currentSong?.coverURL != nil
                        ) {
                            startQishuiDaily()
                        }
                    }
                    ForEach(qishuiScenes.isEmpty ? [QishuiScene.defaultRecommendation] : qishuiScenes) { scene in
                        neteaseRecommendationCard(
                            title: scene.title,
                            subtitle: "点开直接播放",
                            icon: "wave.3.right.circle.fill",
                            coverURL: nil,
                            gradient: [Color(red: 0.98, green: 0.45, blue: 0.16), Color(red: 0.85, green: 0.25, blue: 0.55)],
                            loadingKey: "qishui-\(scene.mode)",
                            emphasized: true,
                            translucent: player.currentSong?.coverURL != nil
                        ) {
                            startQishuiScene(scene)
                        }
                    }
                }
                .padding(.vertical, 3)
            }
        }
        .padding(14)
        .background {
            // 汽水板块背景随正在播的歌曲封面变色（同 Coda）：模糊封面 + 深色罩，
            // 卡片半透明；没在播歌时回退固定橙色渐变。
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.98, green: 0.45, blue: 0.16), Color(red: 0.85, green: 0.25, blue: 0.55)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
                if let coverURL = player.currentSong?.coverURL {
                    // 尺寸要盖满整个板块（3 行卡片约 550pt 高），420 只盖上半截、
                    // 下半截露出橙红底，看着不随封面变色。
                    CoverImage(url: coverURL, song: player.currentSong, size: 900, cornerRadius: 0)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                        .blur(radius: 36)
                        .overlay(Color.black.opacity(0.22))
                        .id(coverURL)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.6), value: player.currentSong?.coverURL)
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .sheet(isPresented: $showQishuiLogin) {
            QishuiLoginSheet()
                .environmentObject(theme)
        }
        .task(id: qishuiAPI.isLoggedIn) {
            if qishuiAPI.isLoggedIn, qishuiScenes.isEmpty {
                qishuiScenes = (try? await qishuiAPI.listeningScenes()) ?? []
            }
        }
    }

    private func startQQGuessYouLike() {
        pluginRegistry.syncNativeLogin(platformID: "qq")
        guard QQMusicAuth.shared.isLoggedIn else {
            if pluginRegistry.hasInstalledPlugin("qq") {
                startPluginRoaming("qq")
            } else {
                ToastCenter.shared.show("请先登录 QQ 音乐")
            }
            return
        }
        guard recommendationActionLoading == nil else { return }
        recommendationActionLoading = "qqGuess"
        Task { @MainActor in
            defer { recommendationActionLoading = nil }
            do {
                // 先拿第一页（约 10 首）立刻播，后台再补满 30 首追加队列：
                // 此前等 3 页串行请求全部回来才起播，点开要卡好几秒。
                let songs = RoamingFeedback.filterRoaming(try await QQMusicAPI.shared.recommendSongs(limit: 10))
                if songs.isEmpty {
                    ToastCenter.shared.show("猜你喜欢暂时没有推荐")
                } else {
                    player.play(songs: songs, startAt: 0)
                    ToastCenter.shared.show("已开启猜你喜欢")
                    Task { @MainActor in
                        if let more = try? await QQMusicAPI.shared.recommendSongs(limit: 30) {
                            player.append(songs: RoamingFeedback.filterRoaming(more))
                        }
                    }
                }
            } catch {
                BeansLogger.shared.log("QQ 猜你喜欢加载失败：\(error.localizedDescription)", level: .error)
                ToastCenter.shared.show("猜你喜欢加载失败")
            }
        }
    }

    private func startQishuiDaily() {
        pluginRegistry.syncNativeLogin(platformID: "qishui")
        guard qishuiAPI.isLoggedIn else {
            if pluginRegistry.hasInstalledPlugin("qishui") {
                openPluginDaily("qishui")
            } else {
                showQishuiLogin = true
            }
            return
        }
        guard recommendationActionLoading == nil else { return }
        if let cached = platformDailyCache["qishui"], !cached.isEmpty {
            openRoute(DiscoverRoute.platformDailySongs(cached, .qishui))
            return
        }
        recommendationActionLoading = "qishuiDaily"
        Task { @MainActor in
            defer { recommendationActionLoading = nil }
            do {
                var scenes = qishuiScenes
                if scenes.isEmpty {
                    scenes = (try? await qishuiAPI.listeningScenes()) ?? []
                    qishuiScenes = scenes
                }
                let scene = scenes.first { $0.title == QishuiScene.defaultRecommendation.title }
                    ?? QishuiScene.defaultRecommendation
                // feed 一次约 6 首，连拉补到 30 首（用户反馈太少）。
                let songs = try await qishuiAPI.dailySongs(scene: scene, limit: 30)
                if songs.isEmpty {
                    ToastCenter.shared.show("汽水每日推荐暂时没有内容")
                } else {
                    cachePlatformDaily("qishui", songs)
                    openRoute(DiscoverRoute.platformDailySongs(songs, .qishui))
                }
            } catch {
                ToastCenter.shared.show("汽水每日推荐加载失败")
            }
        }
    }

    private func startQishuiScene(_ scene: QishuiScene) {
        pluginRegistry.syncNativeLogin(platformID: "qishui")
        guard qishuiAPI.isLoggedIn else {
            if pluginRegistry.hasInstalledPlugin("qishui") {
                startPluginRoaming("qishui")
            } else {
                showQishuiLogin = true
            }
            return
        }
        guard recommendationActionLoading == nil else { return }
        recommendationActionLoading = "qishui-\(scene.mode)"
        Task { @MainActor in
            defer { recommendationActionLoading = nil }
            do {
                var scenes = qishuiScenes
                if scenes.isEmpty {
                    scenes = (try? await qishuiAPI.listeningScenes()) ?? []
                    qishuiScenes = scenes
                }
                let resolved = scenes.first { $0.title == scene.title } ?? scene
                let songs = RoamingFeedback.filterRoaming(try await qishuiAPI.feedSongs(scene: resolved))
                if songs.isEmpty {
                    ToastCenter.shared.show("汽水漫游暂时没有推荐")
                } else {
                    player.play(songs: songs, startAt: 0)
                    player.setRate(resolved.rate ?? 1.0)
                    ToastCenter.shared.show("已开启\(resolved.title)")
                }
            } catch {
                BeansLogger.shared.log("汽水漫游加载失败：\(error.localizedDescription)", level: .error)
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func startPersonalFM() {
        pluginRegistry.syncNativeLogin(platformID: "netease")
        guard auth.isLoggedIn else {
            if pluginRegistry.hasInstalledPlugin("netease") {
                startPluginRoaming("netease")
            } else {
                ToastCenter.shared.show("请先登录网易云音乐")
            }
            return
        }
        guard recommendationActionLoading == nil else { return }
        recommendationActionLoading = "fm"
        Task { @MainActor in
            var didStartPlayback = false
            do {
                _ = try await NetEaseAPI.shared.personalFM(limit: 60) { rawBatch in
                    let batch = RoamingFeedback.filterRoaming(rawBatch)
                    guard !batch.isEmpty else { return }
                    if didStartPlayback {
                        player.append(songs: batch)
                    } else {
                        didStartPlayback = true
                        player.play(songs: batch, startAt: 0)
                        recommendationActionLoading = nil
                        ToastCenter.shared.show("已开启私人漫游")
                    }
                }
                recommendationActionLoading = nil
                if !didStartPlayback { ToastCenter.shared.show("私人漫游暂时没有推荐") }
            } catch {
                recommendationActionLoading = nil
                BeansLogger.shared.log("私人漫游加载失败：\(error.localizedDescription)", level: .error)
                if !didStartPlayback { ToastCenter.shared.show("私人漫游加载失败") }
            }
        }
    }

    private func startKugouPersonalFM() {
        // build73：插件已登录但原生登录态还没同步时，点漫游前先同步，
        // 不误报未登录。
        pluginRegistry.syncNativeLogin(platformID: "kugou")
        guard KugouMusicAuth.shared.isLoggedIn else {
            if pluginRegistry.hasInstalledPlugin("kugou") {
                startPluginRoaming("kugou")
            } else {
                ToastCenter.shared.show("请先登录酷狗音乐")
            }
            return
        }
        guard recommendationActionLoading == nil else { return }
        recommendationActionLoading = "kugouFM"
        Task {
            defer { Task { @MainActor in recommendationActionLoading = nil } }
            do {
                let songs = RoamingFeedback.filterRoaming(try await KugouMusicAPI.shared.personalFM(limit: 12))
                await MainActor.run {
                    if songs.isEmpty {
                        ToastCenter.shared.show("私人漫游暂时没有推荐")
                    } else {
                        player.play(songs: songs, startAt: 0)
                        ToastCenter.shared.show("已开启私人漫游")
                    }
                }
            } catch {
                await MainActor.run {
                    BeansLogger.shared.log("酷狗私人漫游加载失败：\(error.localizedDescription)", level: .error)
                    ToastCenter.shared.show("私人漫游加载失败")
                }
            }
        }
    }

    private func startHeartbeatMode() {
        pluginRegistry.syncNativeLogin(platformID: "netease")
        guard let uid = auth.user?.uid else {
            if pluginRegistry.hasInstalledPlugin("netease") {
                startPluginRoaming("netease")
            } else {
                ToastCenter.shared.show("请先登录网易云音乐")
            }
            return
        }
        guard recommendationActionLoading == nil else { return }
        recommendationActionLoading = "heartbeat"
        Task {
            defer { Task { @MainActor in recommendationActionLoading = nil } }
            do {
                let playlists = try await NetEaseAPI.shared.userPlaylists(uid: uid)
                let liked = playlists.first(where: { $0.isNetEaseLikedPlaylist })
                let songs: [Song]
                if let liked {
                    let likedSongs = try await NetEaseAPI.shared.playlistTracks(id: liked.id)
                    guard let seed = likedSongs.randomElement() else {
                        await MainActor.run { ToastCenter.shared.show("先收藏一些喜欢的歌曲吧") }
                        return
                    }
                    songs = try await NetEaseAPI.shared.intelligenceList(songID: seed.id, playlistID: liked.id)
                    BeansLogger.shared.log("心动模式：喜欢歌单 specialType=\(liked.specialType) id=\(liked.id) seed=\(seed.id) 返回 \(songs.count) 首", level: songs.isEmpty ? .warn : .info)
                } else if let seed = dailySongs.randomElement() ?? player.currentSong {
                    songs = try await NetEaseAPI.shared.simiSongs(id: seed.id)
                    BeansLogger.shared.log("心动模式：未找到喜欢歌单，使用相似歌曲兜底 seed=\(seed.id) 返回 \(songs.count) 首", level: songs.isEmpty ? .warn : .info)
                } else {
                    await MainActor.run { ToastCenter.shared.show("先播放或收藏一些歌曲吧") }
                    return
                }
                await MainActor.run {
                    if songs.isEmpty {
                        ToastCenter.shared.show("心动模式暂时不可用")
                    } else {
                        player.play(songs: songs, startAt: 0)
                        ToastCenter.shared.show("已开启心动模式")
                    }
                }
            } catch {
                await MainActor.run {
                    BeansLogger.shared.log("心动模式加载失败：\(error.localizedDescription)", level: .error)
                    ToastCenter.shared.show("心动模式加载失败")
                }
            }
        }
    }

    @ViewBuilder
    private var homePlatformSelectionMenu: some View {
        let current = SearchProvider(rawValue: homeSourceRaw) ?? homeProviders.first ?? .netease
        ForEach(homeProviders) { provider in
            Button {
                BeansHaptics.select()
                homeSourceRaw = provider.rawValue
            } label: {
                Label(LocalizedStringKey(provider.rawValue), systemImage: provider == current ? "checkmark" : provider.icon)
            }
        }
    }

    // MARK: - 歌单广场（官方分类 + 双列网格）

    /// 官方歌单分类：全部 + 热门分类（接口失败时用内置兜底）
    private var catChips: [String] {
        if playlistCats.isEmpty {
            return ["全部", "华语", "流行", "经典", "摇滚", "民谣", "电子", "影视原声", "ACG", "怀旧", "欧美", "日韩", "粤语", "古风", "轻音乐", "治愈", "学习", "运动", "夜晚"]
        }
        return ["全部"] + Array(playlistCats.prefix(18))
    }

    private var personalizedSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: playlistSectionTitle)
            if source != .kugou {
                playlistSearchField
            }
            if playlistSearchLoading && visiblePersonalizedPlaylists.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 88)
                    .tint(Color.beansAmber)
            } else if visiblePersonalizedPlaylists.isEmpty {
                EmptyStateView(icon: "music.note.list", text: playlistEmptyText)
            } else if isNativeClean && !playlistsExpanded {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 16) {
                        ForEach(visiblePersonalizedPlaylists, id: \.id) { (playlist: Playlist) in
                            Button {
                                BeansHaptics.tap()
                                openRoute(DiscoverRoute.playlist(playlist))
                            } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    CoverImage(url: playlist.coverURL, size: 166, cornerRadius: 6)
                                    Text(playlist.name)
                                        .font(BeansFont.appFont(15, .bold))
                                        .foregroundStyle(Color.primary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                        .frame(width: 166, alignment: .leading)
                                    if playlist.trackCount > 0 {
                                        Text(beansSongCountText(playlist.trackCount))
                                            .font(BeansFont.appFont(12, .medium))
                                            .foregroundStyle(Color.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                .frame(width: 166, alignment: .leading)
                            }
                            .buttonStyle(GlassPressButtonStyle(scale: 0.96))
                        }
                        Color.clear.frame(width: isNativeClean ? 0 : 8, height: 1)
                    }
                    .padding(.vertical, 2)
                    .frame(height: 238)
                    .beansCompatScrollClipDisabled()
                }
            } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    ForEach(visiblePersonalizedPlaylists) { playlist in
                        Button {
                            openRoute(DiscoverRoute.playlist(playlist))
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                CoverImage(url: playlist.coverURL, size: 144, cornerRadius: 6)
                                    .frame(maxWidth: .infinity)
                                Text(playlist.name)
                                    .font(BeansFont.appFont(12, .medium))
                                    .foregroundStyle(Color.beansLabel)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background {
                                if isNativeClean {
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .fill(Color.primary.opacity(0.04))
                                } else {
                                    BeansGlass(shape: RoundedRectangle(cornerRadius: 22, style: .continuous))
                                }
                            }
                        }
                        .buttonStyle(GlassPressButtonStyle(scale: 0.96))
                    }
                }
            }
            if playlistDisplayItems.count > collapsedPlaylistCount {
                Button {
                    BeansHaptics.select()
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) {
                        playlistsExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(playlistsExpanded
                             ? beansLocalized("收起歌单广场", "Collapse Playlist Square")
                             : beansLocalized("展开全部（\(playlistDisplayItems.count)）", "Show all (\(playlistDisplayItems.count))"))
                            .font(BeansFont.appFont(13, .semibold))
                        Image(systemName: playlistsExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(Color.beansAmber)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background {
                        if isNativeClean {
                            Capsule().fill(Color.primary.opacity(0.045))
                        } else {
                            BeansGlass(shape: Capsule())
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(GlassPressButtonStyle(scale: 0.97))
            }
        }
    }

    private var playlistSectionTitle: String {
        if playlistSearchActive {
            return beansLocalized("歌单搜索结果", "Playlist Search Results")
        }
        switch source {
        case .netease: return "推荐歌单"
        case .qq: return "QQ音乐热门歌单"
        case .kugou: return "歌单广场"
        case .qishui: return "汽水音乐歌单"
        case .bilibili: return "哔哩哔哩音乐"
        case .bodian: return "波点音乐歌单"
        }
    }

    private var playlistEmptyText: String {
        if playlistSearchActive {
            return beansLocalized("没有找到相关歌单", "No matching playlists found")
        }
        switch source {
        case .netease: return "推荐歌单暂时没有内容"
        case .qq: return "QQ音乐热门歌单暂未加载成功\n请稍后重试"
        case .kugou: return "歌单广场暂时没有内容"
        case .qishui: return "汽水音乐歌单暂时没有内容"
        case .bilibili: return "哔哩哔哩音乐暂时没有内容"
        case .bodian: return "波点音乐歌单暂时没有内容"
        }
    }

    private var collapsedPlaylistCount: Int { 6 }

    private var playlistDisplayItems: [Playlist] {
        playlistSearchActive ? playlistSearchResults : personalized
    }

    private var visiblePersonalizedPlaylists: [Playlist] {
        playlistsExpanded ? playlistDisplayItems : Array(playlistDisplayItems.prefix(collapsedPlaylistCount))
    }

    @ViewBuilder
    private var playlistSearchField: some View {
        if #available(iOS 26, *) {
            GlassEffectContainer {
                playlistSearchFieldContent
                    .glassEffect(.regular, in: .rect(cornerRadius: 16))
            }
        } else {
            playlistSearchFieldContent
                .background {
                    BeansGlass(shape: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
        }
    }

    // MARK: - 新碟与歌手

    private var newAlbumsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: beansLocalized("新碟上架", "New Releases"))
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(newAlbums) { album in
                        Button {
                            BeansHaptics.tap()
                            openRoute(.album(album))
                        } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                CoverImage(url: album.coverURL, size: isNativeClean ? 148 : 124, cornerRadius: 6)
                                Text(album.name)
                                    .font(BeansFont.appFont(isNativeClean ? 14 : 12, .semibold))
                                    .foregroundStyle(Color.beansLabel)
                                    .lineLimit(1)
                                    .frame(width: isNativeClean ? 148 : 124, alignment: .leading)
                                Text(album.artistName.isEmpty ? beansLocalized("未知歌手", "Unknown artist") : album.artistName)
                                    .font(BeansFont.appFont(11))
                                    .foregroundStyle(Color.beansComment)
                                    .lineLimit(1)
                                    .frame(width: isNativeClean ? 148 : 124, alignment: .leading)
                            }
                        }
                        .buttonStyle(GlassPressButtonStyle(scale: 0.95))
                    }
                    Color.clear.frame(width: isNativeClean ? 0 : 8, height: 1)
                }
                .padding(.vertical, 2)
                .frame(height: isNativeClean ? 198 : 170)
            }
            .beansCompatScrollClipDisabled()
            .padding(.trailing, isNativeClean ? -24 : 0)
        }
    }

    private var artistsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: beansLocalized("歌手", "Artists"))
            if topArtists.isEmpty {
                Text(beansLocalized("暂无音乐人", "No artists available"))
                    .font(BeansFont.appFont(13))
                    .foregroundStyle(Color.beansComment)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 18)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 16) {
                        ForEach(topArtists) { artist in
                            Button {
                                BeansHaptics.tap()
                                openRoute(.artist(artist))
                            } label: {
                                VStack(spacing: 8) {
                                    CoverImage(url: artist.coverURL, size: isNativeClean ? 136 : 116, cornerRadius: isNativeClean ? 68 : 58)
                                    Text(artist.name)
                                        .font(BeansFont.appFont(isNativeClean ? 14 : 12, .semibold))
                                        .foregroundStyle(Color.beansLabel)
                                        .lineLimit(1)
                                        .frame(width: isNativeClean ? 136 : 116)
                                }
                            }
                            .buttonStyle(GlassPressButtonStyle(scale: 0.95))
                        }
                        Color.clear.frame(width: isNativeClean ? 0 : 8, height: 1)
                    }
                    .padding(.vertical, 2)
                    .frame(height: isNativeClean ? 168 : 146)
                }
                .beansCompatScrollClipDisabled()
                .padding(.trailing, isNativeClean ? -24 : 0)
            }
        }
    }

    @ViewBuilder
    private var playlistSearchFieldContent: some View {
        if #available(iOS 26, *) {
            ZStack(alignment: .trailing) {
                NativeSearchBar(
                    text: $playlistSearchText,
                    placeholder: playlistSearchPrompt,
                    onTextChange: { value in
                        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, playlistSearchActive {
                            clearPlaylistSearch()
                        }
                    },
                    onSubmit: { _ in submitPlaylistSearch() }
                )
                if playlistSearchLoading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Color.beansAmber)
                        .padding(.trailing, 14)
                        .allowsHitTesting(false)
                }
            }
            .frame(height: 46)
        } else {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color.beansComment)

                TextField(playlistSearchPrompt, text: $playlistSearchText)
                    .font(BeansFont.appFont(14))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { submitPlaylistSearch() }

                if playlistSearchLoading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Color.beansAmber)
                } else if !playlistSearchText.isEmpty {
                    Button { clearPlaylistSearch() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(Color.beansComment.opacity(0.85))
                    }
                    .buttonStyle(.plain)
                }

                Button { submitPlaylistSearch() } label: {
                    Image(systemName: "arrow.right.circle.fill")
                        .font(.system(size: 19))
                        .foregroundStyle(Color.beansAmber)
                }
                .buttonStyle(.plain)
                .disabled(playlistSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || playlistSearchLoading)
                .opacity(playlistSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1)
            }
            .padding(.horizontal, 13)
            .frame(height: 42)
            .background {
                BeansGlass(shape: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    @MainActor
    private func submitPlaylistSearch() {
        let keyword = playlistSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        playlistSearchTask?.cancel()
        guard !keyword.isEmpty else {
            clearPlaylistSearch()
            return
        }

        playlistSearchActive = true
        playlistSearchLoading = true
        playlistSearchResults = []
        playlistsExpanded = true

        playlistSearchTask = Task {
            do {
                let results: [Playlist]
                switch source {
                case .netease:
                    results = try await NetEaseAPI.shared.searchPlaylists(keyword: keyword, limit: 30)
                case .qq:
                    results = try await QQMusicAPI.shared.searchPlaylists(keyword: keyword, limit: 30)
                case .kugou:
                    results = []
                case .qishui:
                    results = (try? await QishuiAPI.shared.searchPlaylists(keyword: keyword, limit: 30)) ?? []
                case .bilibili:
                    results = (try? await BilibiliAPI.shared.searchPlaylists(keyword: keyword, limit: 30)) ?? []
                case .bodian:
                    results = []
                }
                guard !Task.isCancelled else { return }
                playlistSearchResults = results
            } catch {
                guard !Task.isCancelled else { return }
                playlistSearchResults = []
            }
            playlistSearchLoading = false
        }
    }

    private var playlistSearchPrompt: String {
        switch source {
        case .netease:
            return beansLocalized("搜索网易云歌单", "Search NetEase playlists")
        case .qq:
            return beansLocalized("搜索 QQ 音乐歌单", "Search QQ Music playlists")
        case .kugou:
            return ""
        case .qishui:
            return beansLocalized("搜索汽水音乐歌单", "Search Qishui playlists")
        case .bilibili:
            return beansLocalized("搜索哔哩哔哩音乐", "Search Bilibili music")
        case .bodian:
            return beansLocalized("搜索波点音乐歌单", "Search Bodian playlists")
        }
    }

    @MainActor
    private func clearPlaylistSearch() {
        playlistSearchTask?.cancel()
        playlistSearchTask = nil
        playlistSearchText = ""
        playlistSearchResults = []
        playlistSearchActive = false
        playlistSearchLoading = false
        playlistsExpanded = false
    }

    // MARK: - 动作

    @MainActor
    private func load(force: Bool = false) async {
        guard !homeRenderingPaused else { return }
        let cache = DiscoverCache.shared
        let requestedSource = source
        if requestedSource == .bilibili {
            loading = false
            errorMessage = nil
            return
        }
        // 网易云非「全部」分类的歌单不缓存（切换分类即重新拉取）
        let requestedCat = neteaseCat
        let loadKey = "\(requestedSource.rawValue)|\(requestedCat)"
        // 普通重复任务直接复用当前请求；强制刷新必须允许替换旧请求，
        // 否则登录通知到达时会被首次启动时尚未完成的匿名请求拦截。
        if activeLoadKey == loadKey, !force {
            return
        }
        if !force,
           lastLoadedKey == loadKey,
           Date().timeIntervalSince(lastLoadedAt) < 20,
           hasAnyData {
            loading = false
            errorMessage = nil
            return
        }
        let loadToken = UUID()
        activeLoadKey = loadKey
        activeLoadToken = loadToken
        defer {
            if activeLoadToken == loadToken {
                activeLoadToken = nil
                activeLoadKey = nil
            }
        }
        let cacheable = requestedCat == "全部" || requestedSource != .netease
        if let cached = cache.cached(for: requestedSource), !force, cacheable {
            guard !Task.isCancelled, activeLoadToken == loadToken, requestedSource == source else { return }
            apply(cached)
            loading = false
            errorMessage = nil
            lastLoadedKey = loadKey
            lastLoadedAt = Date()
            if cache.isFresh(cached, source: requestedSource),
               requestedSource == .qishui || !BeansNetworkStatus.shared.isReachable { return }
            // 缓存过期：先用缓存展示，后台静默刷新
        } else {
            loading = true
            errorMessage = nil
        }

        do {
            let snapshot = try await fetchSnapshot(for: requestedSource, neteaseCat: requestedCat)
            guard !Task.isCancelled, activeLoadToken == loadToken, requestedSource == source else { return }
            apply(snapshot)
            if cacheable, !snapshot.isEmpty {
                cache.save(snapshot, for: requestedSource)
            }
            loading = false
            errorMessage = nil
            lastLoadedKey = loadKey
            lastLoadedAt = Date()
        } catch {
            guard !Task.isCancelled, activeLoadToken == loadToken, requestedSource == source else { return }
            loading = false
            if !hasAnyData {
                errorMessage = error.localizedDescription
            }
        }
    }

    private var greetingLines: [String] {
        let custom = homeGreetingText.trimmingCharacters(in: .whitespacesAndNewlines)
        if custom.isEmpty { return [greeting] }
        return custom.components(separatedBy: .newlines)
    }

    private func greetingLineSize(_ index: Int) -> CGFloat {
        guard index < 3 else { return CGFloat(homeGreetingSize) }
        let value: Double
        switch index {
        case 0: value = homeGreetingLine1Size
        case 1: value = homeGreetingLine2Size
        default: value = homeGreetingLine3Size
        }
        return CGFloat(value > 0 ? value : homeGreetingSize)
    }

    private func greetingLineColor(_ index: Int) -> Color {
        guard index < 3 else { return homeGreetingColor }
        let raw: String
        switch index {
        case 0: raw = homeGreetingLine1ColorHex
        case 1: raw = homeGreetingLine2ColorHex
        default: raw = homeGreetingLine3ColorHex
        }
        return Color(hex: raw) ?? homeGreetingColor
    }

    private func greetingLineStyle(_ index: Int) -> AnyShapeStyle {
        let color = greetingLineColor(index)
        if homeGreetingGradient {
            let startHex: String
            let endHex: String
            switch index {
            case 0:
                startHex = homeGreetingLine1GradientStartHex
                endHex = homeGreetingLine1GradientEndHex
            case 1:
                startHex = homeGreetingLine2GradientStartHex
                endHex = homeGreetingLine2GradientEndHex
            case 2:
                startHex = homeGreetingLine3GradientStartHex
                endHex = homeGreetingLine3GradientEndHex
            default:
                startHex = ""
                endHex = ""
            }
            let start = Color(hex: startHex) ?? Color(hex: homeGreetingGradientStartHex) ?? color
            let end = Color(hex: endHex) ?? Color(hex: homeGreetingGradientEndHex) ?? color.opacity(0.42)
            return AnyShapeStyle(LinearGradient(
                colors: [start, end],
                startPoint: .top,
                endPoint: .bottom
            ))
        }
        return AnyShapeStyle(color)
    }

    private func greetingLineOffsetY(_ index: Int) -> CGFloat {
        guard index < 3 else { return 0 }
        switch index {
        case 0: return CGFloat(homeGreetingLine1OffsetY)
        case 1: return CGFloat(homeGreetingLine2OffsetY)
        default: return CGFloat(homeGreetingLine3OffsetY)
        }
    }

    @MainActor
    private func reloadAfterLoginUpdate(_ provider: SearchProvider) {
        // 登录态会改变推荐内容和会员状态，先切到对应平台，再绕过旧快照刷新。
        forceHomeReload = true
        homeReloadToken += 1
        if source == provider {
            // 刷新令牌会重启 .task，避免在当前视图生命周期中遗留旧缓存。
        } else {
            homeSourceRaw = provider.rawValue
        }
    }

    @MainActor
    private func replaceDailySongs(_ songs: [Song], for source: SearchProvider) {
        guard !songs.isEmpty else { return }
        dailySongs = songs
        guard var snapshot = DiscoverCache.shared.cached(for: source) else { return }
        snapshot.dailySongs = songs
        snapshot.savedAt = Date()
        DiscoverCache.shared.save(snapshot, for: source)
    }

    private var homeGreetingColor: Color {
        if let color = Color(hex: homeGreetingColorHex) { return color }
        return Color.beansLabel
    }

    /// 网易云歌单广场：切换官方分类时单独拉取（不写缓存）
    @MainActor
    private func loadPlaylists(cat: String) async {
        guard source == .netease else { return }
        do {
            let pp = cat == "全部"
                ? try await NetEaseAPI.shared.highQualityPlaylists(limit: 18)
                : try await NetEaseAPI.shared.playlistSquare(cat: cat, order: "hot", limit: 18)
            personalized = pp
            errorMessage = nil
        } catch {
            // 分类拉取失败：保留现有歌单，不打断用户
        }
    }

    private func fetchSnapshot(for source: SearchProvider, neteaseCat: String) async throws -> DiscoverCache.Snapshot {
        var snapshot = DiscoverCache.Snapshot()
        snapshot.savedAt = Date()
        switch source {
        case .qq:
            async let a: [Song] = (try? await QQMusicAPI.shared.recommendSongs(limit: 30)) ?? []
            async let b: [QQTopInfo] = (try? await QQMusicAPI.shared.topLists()) ?? []
            async let c: [Album] = (try? await QQMusicAPI.shared.newAlbums(limit: 18)) ?? []
            async let d: [Artist] = (try? await QQMusicAPI.shared.topArtists(limit: 18)) ?? []
            async let e: [Playlist] = (try? await QQMusicAPI.shared.hotPlaylists(limit: 18)) ?? []
            let (dr, tl, albums, artists, playlists) = await (a, b, c, d, e)
            snapshot.dailySongs = dr
            snapshot.qqTopLists = tl
            snapshot.newAlbums = albums
            snapshot.topArtists = artists
            snapshot.personalized = playlists
        case .netease:
            async let a: [TopList] = (try? await NetEaseAPI.shared.topLists()) ?? []
            async let b: [Song] = (try? await NetEaseAPI.shared.dailyRecommend()) ?? []
            async let c: [Album] = (try? await NetEaseAPI.shared.newAlbums(limit: 18)) ?? []
            async let d: [Artist] = (try? await NetEaseAPI.shared.topArtists(limit: 18)) ?? []
            async let e: [Playlist] = (try? await NetEaseAPI.shared.recommendedHomePlaylists(loggedIn: auth.isLoggedIn, limit: 18)) ?? []
            let (tl, dr, albums, artists, playlists) = await (a, b, c, d, e)
            snapshot.topLists = tl
            snapshot.dailySongs = dr
            snapshot.newAlbums = albums
            snapshot.topArtists = artists
            snapshot.personalized = playlists
        case .kugou:
            async let songs = loadKugouDailySongs(limit: 30)
            async let ranks = KugouMusicAPI.shared.topLists(limit: 10)
            async let albums: [Album] = (try? await KugouMusicAPI.shared.newAlbums(limit: 18)) ?? []
            async let artists: [Artist] = (try? await KugouMusicAPI.shared.topArtists(limit: 18)) ?? []
            async let playlists: [Playlist] = (try? await KugouMusicAPI.shared.recommendPlaylists(limit: 18)) ?? []
            let (daily, top, newAlbums, topArtists, personalized) = await (songs, ranks, albums, artists, playlists)
            snapshot.dailySongs = daily
            snapshot.kugouTopLists = top
            snapshot.newAlbums = newAlbums
            snapshot.topArtists = topArtists
            snapshot.personalized = personalized
        case .bodian:
            snapshot.dailySongs = (try? await BodianMusicAPI.shared.dailySongs(limit: 30)) ?? []
        case .qishui:
            break
        case .bilibili:
            // Bilibili has its own native browse surface. Keep its videos out
            // of the generic music精选 page.
            snapshot.dailySongs = []
            snapshot.personalized = []
        }
        return snapshot
    }

    private func loadKugouDailySongs(limit: Int) async -> [Song] {
        if let songs = try? await KugouMusicAPI.shared.everydayRecommend(limit: limit), !songs.isEmpty {
            return songs
        }
        return (try? await KugouMusicAPI.shared.searchSongs(keyword: "热门歌曲", limit: limit)) ?? []
    }

    @MainActor
    private func apply(_ snapshot: DiscoverCache.Snapshot) {
        dailySongs = snapshot.dailySongs
        newAlbums = snapshot.newAlbums
        topArtists = snapshot.topArtists
        topLists = snapshot.topLists
        personalized = snapshot.personalized
        qqTopLists = snapshot.qqTopLists
        kugouTopLists = snapshot.kugouTopLists
        CoverImagePrefetcher.shared.prefetch(snapshot: snapshot)
    }

    private var hasAnyData: Bool {
        !dailySongs.isEmpty || !newAlbums.isEmpty || !topArtists.isEmpty
            || !topLists.isEmpty || !personalized.isEmpty
            || !qqTopLists.isEmpty || !kugouTopLists.isEmpty
    }
}

// MARK: - QQ 峰尖榜详情

struct QQTopListDetailView: View {
    @EnvironmentObject private var player: PlayerManager
    @EnvironmentObject private var auth: AuthStore
    @EnvironmentObject private var theme: ThemeStore

    let topList: QQTopInfo
    @State private var tracks: [Song] = []
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var searchText = ""
    @State private var showBatchDownload = false
    @State private var resolvedTrackCount: Int?
    @State private var resolvedPlayCount: Int?
    @State private var resolvedDescription: String?
    @State private var resolvedCoverURL: URL?
    @AppStorage(BeansBackendSettings.downloadUnlockKey) private var downloadFeatureUnlocked = false

    init(topList: QQTopInfo) {
        self.topList = topList
        let cached = DetailSongsCache.shared.cachedSongs(for: "qq-top-\(topList.id)")
        _tracks = State(initialValue: cached?.songs ?? [])
        _loading = State(initialValue: cached?.songs.isEmpty ?? true)
    }

    var body: some View {
        let _ = theme.accent
        ZStack {
                GlassBackdrop(customColor: theme.backgroundSyncAll ? theme.customBackground : nil)
                Group {
                if loading {
                    BeansDetailSongsLoadingState(coverSize: 88, rowCount: 10, showsRank: false)
                } else if let errorMessage {
                    ErrorStateView(message: errorMessage) {
                        Task { await load() }
                    }
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            header
                            ForEach(Array(filteredTracks.enumerated()), id: \.element.identityKey) { index, song in
                                SongCell(
                                    song: song,
                                    showCover: true,
                                    suppressNativeCleanRowGlass: true,
                                    coverSize: 46,
                                    fixedRowHeight: 64,
                                    playbackContext: filteredTracks,
                                    playbackIndex: index
                                ) {
                                    player.play(songs: filteredTracks, startAt: index)
                                }
                                .padding(.horizontal, beansDetailContentInset)
                            }
                        }
                        .padding(.top, 12)
                        .padding(.bottom, 118)
                    }
                    .beansScrollIndicatorsHidden()
                }
            }
            }
            .navigationTitle(beansChartName(topList.name))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: beansLocalized("搜索榜单歌曲", "Search chart songs"))
            .beansDetailProfileToolbar()
        .task { await load() }
        .sheet(isPresented: $showBatchDownload) {
            BatchDownloadSheet(songs: filteredTracks, title: "下载排行榜")
                .environmentObject(theme)
        }
    }

    private var header: some View {
        ChartDetailHeader(
            title: topList.name,
            provider: .qq,
            coverURL: resolvedCoverURL ?? topList.coverURL ?? tracks.first?.coverURL,
            trackCount: resolvedTrackCount ?? topList.trackCount ?? tracks.count,
            playCount: resolvedPlayCount ?? topList.playCount,
            chartDescription: resolvedDescription ?? topList.chartDescription,
            filteredCount: filteredTracks.count,
            downloadEnabled: downloadFeatureUnlocked,
            onPlay: {
                BeansHaptics.tap()
                player.play(songs: filteredTracks, startAt: 0)
            },
            onShuffle: {
                BeansHaptics.tap()
                player.playMode = .shuffle
                player.play(songs: filteredTracks.shuffled(), startAt: 0)
            },
            onDownload: {
                BeansHaptics.tap()
                showBatchDownload = true
            }
        )
    }

    private var filteredTracks: [Song] {
        let kw = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !kw.isEmpty else { return tracks }
        return tracks.filter { song in
            song.name.lowercased().contains(kw)
                || song.artists.lowercased().contains(kw)
                || song.album.lowercased().contains(kw)
        }
    }

    @MainActor
    private func load() async {
        let cache = DetailSongsCache.shared
        let cacheKey = "qq-top-\(topList.id)"
        if let cached = cache.cachedSongs(for: cacheKey) {
            tracks = cached.songs
            loading = false
            errorMessage = nil
            if cache.isFresh(cached), !BeansNetworkStatus.shared.isReachable {
                return
            }
        } else {
            loading = true
            errorMessage = nil
        }
        do {
            let detail = try await QQMusicAPI.shared.topListDetail(topid: topList.id, limit: 100)
            if !detail.songs.isEmpty {
                tracks = detail.songs
                cache.save(detail.songs, for: cacheKey)
            }
            resolvedTrackCount = detail.trackCount
            resolvedPlayCount = detail.playCount
            resolvedDescription = detail.chartDescription
            resolvedCoverURL = detail.coverURL
            loading = false
        } catch {
            if tracks.isEmpty {
                errorMessage = error.localizedDescription
            } else {
                BeansLogger.shared.log(
                    "QQ 排行榜详情后台刷新失败，继续使用缓存 topID=\(topList.id) error=\(error.localizedDescription)",
                    level: .warn
                )
            }
            loading = false
        }
    }
}

// MARK: - QQ 歌单内歌曲

struct QQPlaylistSongsSheet: View {
    @EnvironmentObject private var player: PlayerManager
    @EnvironmentObject private var auth: AuthStore
    @EnvironmentObject private var theme: ThemeStore

    let playlist: Playlist
    @State private var tracks: [Song] = []
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var searchText = ""

    var body: some View {
        let _ = theme.accent
        ZStack {
                GlassBackdrop(customColor: theme.backgroundSyncAll ? theme.customBackground : nil)
                Group {
                if loading {
                    BeansDetailSongsLoadingState(coverSize: 88, rowCount: 10, showsRank: false)
                } else if let errorMessage {
                    ErrorStateView(message: errorMessage) {
                        Task { await load() }
                    }
                } else {
                    List {
                        Section {
                            HStack(spacing: 12) {
                                GlassButton(title: "播放全部", systemName: "play.fill", prominent: true, expandsHorizontally: true) {
                                    guard !filteredTracks.isEmpty else { return }
                                    BeansHaptics.tap()
                                    player.play(songs: filteredTracks, startAt: 0)
                                }
                                GlassButton(title: "随机播放", systemName: "shuffle", prominent: true, expandsHorizontally: true) {
                                    guard !filteredTracks.isEmpty else { return }
                                    BeansHaptics.tap()
                                    player.playMode = .shuffle
                                    player.play(songs: filteredTracks.shuffled(), startAt: 0)
                                }
                            }
                            .listRowBackground(Color.clear)
                            .padding(.vertical, 8)
                        }
                        Section {
                            ForEach(Array(filteredTracks.enumerated()), id: \.element.identityKey) { index, song in
                                SongCell(song: song, glassRow: true) {
                                    player.play(songs: filteredTracks, startAt: index)
                                }
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                            }
                        }
                    }
                    .beansScrollContentBackgroundHidden()
                    .listStyle(.plain)
                }
            }
            }
            .navigationTitle(playlist.name)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: beansLocalized("搜索歌单内歌曲", "Search playlist songs"))
            .beansDetailProfileToolbar()
        .task { await load() }
    }

    private var filteredTracks: [Song] {
        let kw = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !kw.isEmpty else { return tracks }
        return tracks.filter { song in
            song.name.lowercased().contains(kw)
                || song.artists.lowercased().contains(kw)
                || song.album.lowercased().contains(kw)
        }
    }

    @MainActor
    private func load() async {
        loading = true
        errorMessage = nil
        do {
            tracks = try await QQMusicAPI.shared.playlistSongs(listID: playlist.id)
            loading = false
        } catch {
            errorMessage = error.localizedDescription
            loading = false
        }
    }
}

// MARK: - 每日推荐全部歌曲

/// 插件歌单（酷我/Apple Music 等首页栏目点开）：歌曲列表 + 播放全部/随机。
struct PluginPlaylistSongsView: View {
    @EnvironmentObject private var player: PlayerManager
    let title: String
    let songs: [Song]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    Button {
                        BeansHaptics.tap()
                        player.play(songs: songs, startAt: 0)
                    } label: {
                        Label("播放全部", systemImage: "play.fill")
                            .font(BeansFont.appFont(14, .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18).padding(.vertical, 10)
                            .background(Color.beansAmber, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    Button {
                        BeansHaptics.tap()
                        player.play(songs: songs.shuffled(), startAt: 0)
                    } label: {
                        Label("随机播放", systemImage: "shuffle")
                            .font(BeansFont.appFont(14, .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18).padding(.vertical, 10)
                            .background(Color.beansAmber, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
                ForEach(Array(songs.enumerated()), id: \.element.identityKey) { index, song in
                    SongCell(song: song, showCover: true,
                             suppressNativeCleanRowGlass: true,
                             coverSize: 46, fixedRowHeight: 64,
                             playbackContext: songs, playbackIndex: index) {
                        player.play(songs: songs, startAt: index)
                    }
                    .padding(.horizontal, 22)
                }
            }
            .padding(.bottom, 118)
        }
        .beansScrollIndicatorsHidden()
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct DailySongsSheet: View {
    @EnvironmentObject private var player: PlayerManager
    @EnvironmentObject private var auth: AuthStore
    @EnvironmentObject private var theme: ThemeStore

    let songs: [Song]
    let source: SearchProvider
    var onRefreshed: (([Song]) -> Void)? = nil
    @State private var searchText = ""
    @State private var displayedSongs: [Song]
    @State private var isRefreshing = false
    @State private var refreshError: String?
    @State private var showBatchDownload = false
    @AppStorage(BeansBackendSettings.downloadUnlockKey) private var downloadFeatureUnlocked = false

    init(songs: [Song], source: SearchProvider, onRefreshed: (([Song]) -> Void)? = nil) {
        self.songs = songs
        self.source = source
        self.onRefreshed = onRefreshed
        _displayedSongs = State(initialValue: songs)
    }

    var body: some View {
        let _ = theme.accent
        ZStack {
                GlassBackdrop(customColor: theme.backgroundSyncAll ? theme.customBackground : nil)
                Group {
                if displayedSongs.isEmpty {
                    EmptyStateView(icon: "sparkles", text: "今日推荐加载中，请稍后重试")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if let refreshError {
                                Text(refreshError)
                                    .font(BeansFont.appFont(12, .medium))
                                    .foregroundStyle(.red)
                                    .padding(.horizontal, beansDetailContentInset)
                                    .padding(.bottom, 8)
                            }
                            dailyHeader
                            ForEach(Array(filteredSongs.enumerated()), id: \.element.identityKey) { index, song in
                                SongCell(
                                    song: song,
                                    showCover: true,
                                    suppressNativeCleanRowGlass: true,
                                    coverSize: 46,
                                    fixedRowHeight: 64,
                                    playbackContext: filteredSongs,
                                    playbackIndex: index
                                ) {
                                    BeansHaptics.tap()
                                    player.play(songs: filteredSongs, startAt: index)
                                }
                                .padding(.horizontal, beansDetailContentInset)
                            }
                        }
                        .padding(.top, 12)
                        .padding(.bottom, 118)
                    }
                    .beansScrollIndicatorsHidden()
                    .refreshable {
                        await refreshDailySongs()
                    }
                }
            }
            }
            .navigationTitle("今日推荐")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: beansLocalized("搜索每日推荐", "Search daily recommendations"))
            .beansDetailProfileToolbar()
            .task {
                // 点卡时已经拉过歌了，进页不要再拉一遍：QQ 每日
                // 因此慢一倍，汽水还会把补齐的 30 首刷回 6 首
                // （2026-12-21 用户反馈）。下拉才刷新。
                if displayedSongs.isEmpty {
                    await refreshDailySongs()
                }
            }
            .sheet(isPresented: $showBatchDownload) {
                BatchDownloadSheet(songs: filteredSongs, title: "下载每日推荐")
                    .environmentObject(theme)
            }
    }

    private var dailyHeader: some View {
        ChartDetailHeader(
            title: "今日推荐",
            provider: source,
            coverURL: displayedSongs.first?.coverURL,
            trackCount: filteredSongs.count,
            playCount: nil,
            chartDescription: dailyRecommendationDescription,
            filteredCount: filteredSongs.count,
            downloadEnabled: downloadFeatureUnlocked,
            downloadAccessibilityLabel: "批量下载每日推荐",
            onPlay: {
                guard !filteredSongs.isEmpty else { return }
                BeansHaptics.tap()
                player.play(songs: filteredSongs, startAt: 0)
            },
            onShuffle: {
                guard !filteredSongs.isEmpty else { return }
                BeansHaptics.tap()
                player.playMode = .shuffle
                player.play(songs: filteredSongs.shuffled(), startAt: 0)
            },
            onDownload: {
                BeansHaptics.tap()
                showBatchDownload = true
            }
        )
    }

    private var dailyRecommendationDescription: String {
        switch source {
        case .netease:
            return beansLocalized(
                "根据你的听歌偏好，每天为你整理一组推荐歌曲。",
                "A fresh set of songs is curated for you every day based on your listening preferences."
            )
        case .qq:
            return beansLocalized(
                "根据你的音乐口味，为你推荐适合今天聆听的歌曲。",
                "Songs selected for today based on your music taste."
            )
        case .kugou:
            return beansLocalized(
                "为你整理的每日推荐歌曲，随时发现新的喜欢。",
                "Daily recommendations picked to help you discover your next favorite songs."
            )
        case .qishui:
            return beansLocalized(
                "汽水音乐暂不提供每日推荐。",
                "Qishui daily recommendations are unavailable."
            )
        case .bilibili:
            return beansLocalized(
                "来自哔哩哔哩音乐榜单的热门视频音轨。",
                "Popular video audio from Bilibili's music ranking."
            )
        case .bodian:
            return beansLocalized(
                "波点音乐为你整理的每日推荐（潮趣日推）。",
                "Daily recommendations from Bodian Music."
            )
        }
    }

    private var filteredSongs: [Song] {
        let kw = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !kw.isEmpty else { return displayedSongs }
        return displayedSongs.filter { song in
            song.name.lowercased().contains(kw)
                || song.artists.lowercased().contains(kw)
                || song.album.lowercased().contains(kw)
        }
    }

    @MainActor
    private func refreshDailySongs() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        refreshError = nil
        defer { isRefreshing = false }

        do {
            let refreshed: [Song]
            switch source {
            case .netease:
                refreshed = try await NetEaseAPI.shared.dailyRecommend()
            case .qq:
                refreshed = try await QQMusicAPI.shared.recommendSongs(limit: 30)
            case .kugou:
                if let songs = try? await KugouMusicAPI.shared.everydayRecommend(limit: 30), !songs.isEmpty {
                    refreshed = songs
                } else {
                    refreshed = try await KugouMusicAPI.shared.searchSongs(keyword: "热门歌曲", limit: 30)
                }
            case .qishui:
                refreshed = try await QishuiMusicAPI.shared.dailySongs(limit: 30)
            case .bilibili:
                refreshed = try await BilibiliAPI.shared.recommendedSongs(limit: 30)
            case .bodian:
                refreshed = try await BodianMusicAPI.shared.dailySongs(limit: 30)
            }
            guard !refreshed.isEmpty else { throw BeansDailyRecommendError.empty }
            displayedSongs = refreshed
            onRefreshed?(refreshed)
        } catch {
            refreshError = "刷新失败：\(error.localizedDescription)"
        }
    }
}

struct BeansProfileSheetBackground: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content.presentationBackground(.clear)
        } else {
            content
        }
    }
}

private enum BeansDailyRecommendError: LocalizedError {
    case empty

    var errorDescription: String? {
        "当前账号没有返回新的每日推荐内容"
    }
}

private struct ChartPlatformBadge: View {
    let provider: SearchProvider
    var creatorName: String? = nil
    var creatorAvatarURL: URL? = nil

    private var imageName: String {
        switch provider {
        case .netease: return "BrandNetease"
        case .qq: return "BrandQQ"
        case .kugou: return "BrandKugou"
        case .qishui: return "BrandQishui"
        case .bilibili: return "BrandBilibili"
        default: return ""
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            if let creatorAvatarURL {
                CoverImage(url: creatorAvatarURL, size: 22, cornerRadius: 11)
            } else if !imageName.isEmpty {
                Image(imageName)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 22, height: 22)
                    .clipShape(Circle())
            }
            Text(creatorName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? creatorName!
                : beansPlatformName(provider))
                .font(BeansFont.appFont(14, .medium))
                .foregroundStyle(Color.beansComment)
                .lineLimit(1)
        }
    }
}

private struct ChartDetailHeader: View {
    let title: String
    let provider: SearchProvider
    let coverURL: URL?
    let trackCount: Int
    let playCount: Int?
    let chartDescription: String?
    let filteredCount: Int
    let downloadEnabled: Bool
    var creatorName: String? = nil
    var creatorAvatarURL: URL? = nil
    var downloadAccessibilityLabel = "批量下载排行榜"
    let onPlay: () -> Void
    var onShuffle: (() -> Void)? = nil
    let onDownload: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                CoverImage(url: coverURL, size: 120, cornerRadius: 12)
                VStack(alignment: .leading, spacing: 8) {
                    Text(beansChartName(title))
                        .font(BeansFont.appFont(18, .bold))
                        .foregroundStyle(Color.beansLabel)
                        .lineLimit(3)
                    ChartPlatformBadge(
                        provider: provider,
                        creatorName: creatorName,
                        creatorAvatarURL: creatorAvatarURL
                    )
                    Text(beansChartStatsText(trackCount: trackCount, playCount: playCount))
                        .font(BeansFont.appFont(13, .medium))
                        .foregroundStyle(Color.beansComment)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 0)
            }

            if let chartDescription,
               !chartDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(beansCleanChartDescription(chartDescription))
                    .font(BeansFont.appFont(14))
                    .foregroundStyle(Color.beansComment)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if filteredCount > 0 {
              HStack(spacing: 10) {
                Button(action: onPlay) {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill")
                        Text("播放全部（\(filteredCount)）")
                    }
                    .font(BeansFont.appFont(13, .semibold))
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(
                        LinearGradient(
                            colors: [Color.beansAmber, Color.beansAmber.opacity(0.78)],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        in: Capsule()
                    )
                    .shadow(color: Color.beansAmber.opacity(0.26), radius: 6, y: 2)
                }
                .buttonStyle(GlassPressButtonStyle(scale: 0.97))

                if let onShuffle {
                    Button(action: onShuffle) {
                        HStack(spacing: 6) {
                            Image(systemName: "shuffle")
                            Text("随机播放")
                        }
                        .font(BeansFont.appFont(13, .semibold))
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(
                            LinearGradient(
                                colors: [Color.beansAmber, Color.beansAmber.opacity(0.78)],
                                startPoint: .leading,
                                endPoint: .trailing
                            ),
                            in: Capsule()
                        )
                        .shadow(color: Color.beansAmber.opacity(0.26), radius: 6, y: 2)
                    }
                    .buttonStyle(GlassPressButtonStyle(scale: 0.97))
                }
              }

                if downloadEnabled, filteredCount > 1 {
                    HStack {
                        Spacer()
                        Button(action: onDownload) {
                            Label("批量下载", systemImage: "arrow.down.to.line.compact")
                                .font(BeansFont.appFont(12, .semibold))
                                .foregroundStyle(Color.beansAmber)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(downloadAccessibilityLabel)
                        .help("批量下载")
                    }
                }
            }
        }
        .padding(.horizontal, beansDetailContentInset)
        .padding(.bottom, 14)
    }
}

private let beansDetailContentInset: CGFloat = 22

private func beansChartStatsText(trackCount: Int, playCount: Int?) -> String {
    var parts = [beansLocalized("\(trackCount) 首", "\(trackCount) songs")]
    if let playCount, playCount > 0 {
        parts.append(beansLocalized("\(beansCompactChartNumber(playCount)) 次播放", "\(beansCompactChartNumber(playCount)) plays"))
    }
    return parts.joined(separator: " · ")
}

private func beansCompactChartNumber(_ value: Int) -> String {
    let number = Double(max(0, value))
    let divisor: Double
    let suffix: String
    switch number {
    case 1_000_000_000...:
        divisor = 1_000_000_000
        suffix = "B"
    case 1_000_000...:
        divisor = 1_000_000
        suffix = "M"
    case 1_000...:
        divisor = 1_000
        suffix = "K"
    default:
        return String(value)
    }
    let text = String(format: "%.1f", number / divisor)
    return "\(text.hasSuffix(".0") ? String(text.dropLast(2)) : text)\(suffix)"
}

private func beansCleanChartDescription(_ value: String) -> String {
    value
        .replacingOccurrences(of: "<br>", with: " ", options: .caseInsensitive)
        .replacingOccurrences(of: "<br/>", with: " ", options: .caseInsensitive)
        .replacingOccurrences(of: "<br />", with: " ", options: .caseInsensitive)
        .replacingOccurrences(of: "\\n", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: - 排行榜详情

struct TopListDetailView: View {
    @EnvironmentObject private var player: PlayerManager
    @EnvironmentObject private var theme: ThemeStore
    @EnvironmentObject private var auth: AuthStore

    let topList: TopList
    @State private var tracks: [Song] = []
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var searchText = ""
    @State private var showBatchDownload = false
    @State private var resolvedPlaylistInfo: Playlist?
    @AppStorage(BeansBackendSettings.downloadUnlockKey) private var downloadFeatureUnlocked = false

    init(topList: TopList) {
        self.topList = topList
        let cached = DetailSongsCache.shared.cachedSongs(for: "netease-top-\(topList.id)")
        _tracks = State(initialValue: cached?.songs ?? [])
        _loading = State(initialValue: cached?.songs.isEmpty ?? true)
    }

    var body: some View {
        let _ = theme.accent
        ZStack {
                GlassBackdrop(customColor: theme.backgroundSyncAll ? theme.customBackground : nil)
                Group {
                if loading {
                    BeansDetailSongsLoadingState(coverSize: 88, rowCount: 10, showsRank: false)
                } else if let errorMessage {
                    ErrorStateView(message: errorMessage) {
                        Task { await load() }
                    }
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            header
                            ForEach(Array(filteredTracks.enumerated()), id: \.element.identityKey) { index, song in
                                SongCell(
                                    song: song,
                                    showCover: true,
                                    suppressNativeCleanRowGlass: true,
                                    coverSize: 46,
                                    fixedRowHeight: 64,
                                    playbackContext: filteredTracks,
                                    playbackIndex: index
                                ) {
                                    player.play(songs: filteredTracks, startAt: index)
                                }
                                .padding(.horizontal, beansDetailContentInset)
                            }
                        }
                        .padding(.top, 12)
                        .padding(.bottom, 118)
                    }
                    .beansScrollIndicatorsHidden()
                }
            }
            }
            .navigationTitle(beansChartName(topList.name))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: beansLocalized("搜索榜单歌曲", "Search chart songs"))
            .beansDetailProfileToolbar()
        .task { await load() }
        .sheet(isPresented: $showBatchDownload) {
            BatchDownloadSheet(songs: filteredTracks, title: "下载排行榜")
                .environmentObject(theme)
        }
    }

    private var header: some View {
        ChartDetailHeader(
            title: topList.name,
            provider: .netease,
            coverURL: resolvedPlaylistInfo?.coverURL ?? topList.coverURL,
            trackCount: resolvedPlaylistInfo?.trackCount ?? topList.trackCount ?? tracks.count,
            playCount: resolvedPlaylistInfo?.playCount ?? topList.playCount,
            chartDescription: resolvedPlaylistInfo?.playlistDescription ?? topList.chartDescription,
            filteredCount: filteredTracks.count,
            downloadEnabled: downloadFeatureUnlocked,
            creatorName: resolvedPlaylistInfo?.creatorName ?? topList.creatorName,
            // Keep the avatar URL from the first chart snapshot stable while
            // the richer playlist metadata arrives. Replacing it mid-render
            // makes the native cover loader briefly show an empty frame.
            creatorAvatarURL: topList.creatorAvatarURL ?? resolvedPlaylistInfo?.creatorAvatarURL,
            onPlay: {
                BeansHaptics.tap()
                player.play(songs: filteredTracks, startAt: 0)
            },
            onShuffle: {
                BeansHaptics.tap()
                player.playMode = .shuffle
                player.play(songs: filteredTracks.shuffled(), startAt: 0)
            },
            onDownload: {
                BeansHaptics.tap()
                showBatchDownload = true
            }
        )
    }

    private var filteredTracks: [Song] {
        let kw = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !kw.isEmpty else { return tracks }
        return tracks.filter { song in
            song.name.lowercased().contains(kw)
                || song.artists.lowercased().contains(kw)
                || song.album.lowercased().contains(kw)
        }
    }

    @MainActor
    private func load() async {
        let cache = DetailSongsCache.shared
        let cacheKey = "netease-top-\(topList.id)"
        if let cached = cache.cachedSongs(for: cacheKey) {
            tracks = cached.songs
            loading = false
            errorMessage = nil
            if cache.isFresh(cached), !BeansNetworkStatus.shared.isReachable {
                return
            }
        } else {
            loading = true
            errorMessage = nil
        }
        do {
            let songs = try await NetEaseAPI.shared.playlistTracks(id: topList.id)
            if !songs.isEmpty {
                tracks = songs
                cache.save(songs, for: cacheKey)
            }
            resolvedPlaylistInfo = try? await NetEaseAPI.shared.playlistInfo(id: topList.id)
            loading = false
        } catch {
            if tracks.isEmpty {
                errorMessage = error.localizedDescription
            } else {
                BeansLogger.shared.log(
                    "网易云排行榜详情后台刷新失败，继续使用缓存 id=\(topList.id) error=\(error.localizedDescription)",
                    level: .warn
                )
            }
            loading = false
        }
    }
}

// MARK: - 酷狗排行榜详情

struct KugouTopListDetailView: View {
    @EnvironmentObject private var player: PlayerManager
    @EnvironmentObject private var theme: ThemeStore
    @Environment(\.dismiss) private var dismiss

    let topList: KugouTopInfo
    @State private var tracks: [Song] = []
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var searchText = ""
    @State private var showBatchDownload = false
    @AppStorage(BeansBackendSettings.downloadUnlockKey) private var downloadFeatureUnlocked = false

    init(topList: KugouTopInfo) {
        self.topList = topList
        let cached = DetailSongsCache.shared.cachedSongs(for: "kugou-top-\(topList.id)")
        _tracks = State(initialValue: cached?.songs ?? [])
        _loading = State(initialValue: cached?.songs.isEmpty ?? true)
    }

    var body: some View {
        let _ = theme.accent
        ZStack {
                GlassBackdrop(customColor: theme.backgroundSyncAll ? theme.customBackground : nil)
                Group {
                if loading {
                    BeansDetailSongsLoadingState(coverSize: 88, rowCount: 10, showsRank: false)
                } else if let errorMessage {
                    ErrorStateView(message: errorMessage) {
                        Task { await load() }
                    }
                } else if tracks.isEmpty {
                    EmptyStateView(icon: "music.note.list", text: beansLocalized("该排行榜暂无歌曲", "This chart has no songs yet"))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            header
                            ForEach(Array(filteredTracks.enumerated()), id: \.element.identityKey) { index, song in
                                SongCell(
                                    song: song,
                                    showCover: true,
                                    suppressNativeCleanRowGlass: true,
                                    coverSize: 46,
                                    fixedRowHeight: 64,
                                    playbackContext: filteredTracks,
                                    playbackIndex: index
                                ) {
                                    player.play(songs: filteredTracks, startAt: index)
                                }
                                .padding(.horizontal, beansDetailContentInset)
                            }
                        }
                        .padding(.top, 12)
                        .padding(.bottom, 118)
                    }
                    .beansScrollIndicatorsHidden()
                }
            }
            }
            .navigationTitle(beansChartName(topList.name))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: beansLocalized("搜索榜单歌曲", "Search chart songs"))
            .beansDetailProfileToolbar()
        .task { await load() }
        .sheet(isPresented: $showBatchDownload) {
            BatchDownloadSheet(songs: filteredTracks, title: "下载排行榜")
                .environmentObject(theme)
        }
    }

    private var header: some View {
        ChartDetailHeader(
            title: topList.name,
            provider: .kugou,
            coverURL: topList.coverURL,
            trackCount: topList.trackCount ?? tracks.count,
            playCount: topList.playCount,
            chartDescription: topList.chartDescription,
            filteredCount: filteredTracks.count,
            downloadEnabled: downloadFeatureUnlocked,
            onPlay: {
                BeansHaptics.tap()
                player.play(songs: filteredTracks, startAt: 0)
            },
            onShuffle: {
                BeansHaptics.tap()
                player.playMode = .shuffle
                player.play(songs: filteredTracks.shuffled(), startAt: 0)
            },
            onDownload: {
                BeansHaptics.tap()
                showBatchDownload = true
            }
        )
    }

    private var filteredTracks: [Song] {
        let kw = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !kw.isEmpty else { return tracks }
        return tracks.filter { song in
            song.name.lowercased().contains(kw)
                || song.artists.lowercased().contains(kw)
                || song.album.lowercased().contains(kw)
        }
    }

    @MainActor
    private func load() async {
        let cache = DetailSongsCache.shared
        let cacheKey = "kugou-top-\(topList.id)"
        if let cached = cache.cachedSongs(for: cacheKey) {
            tracks = cached.songs
            loading = false
            errorMessage = nil
            if cache.isFresh(cached), !BeansNetworkStatus.shared.isReachable {
                return
            }
        } else {
            loading = true
            errorMessage = nil
        }
        do {
            let songs = try await KugouMusicAPI.shared.rankSongs(rankID: topList.id)
            if !songs.isEmpty {
                tracks = songs
                cache.save(songs, for: cacheKey)
            }
            loading = false
        } catch {
            if tracks.isEmpty {
                errorMessage = error.localizedDescription
            } else {
                BeansLogger.shared.log(
                    "酷狗排行榜详情后台刷新失败，继续使用缓存 id=\(topList.id) error=\(error.localizedDescription)",
                    level: .warn
                )
            }
            loading = false
        }
    }
}

private struct HomeUnifiedSearchSheet: View {
    @EnvironmentObject private var theme: ThemeStore
    @EnvironmentObject private var player: PlayerManager
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var platformPrefs = PlatformPreferenceStore.shared

    @State private var keyword = ""
    @State private var results: [Song] = []
    @State private var searching = false
    @State private var errorMessage: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var debounceTask: Task<Void, Never>?
    @State private var searchController = SearchFieldController()
    @State private var showBatchDownload = false
    @AppStorage(BeansBackendSettings.downloadUnlockKey) private var downloadFeatureUnlocked = false

    private var providers: [SearchProvider] {
        platformPrefs.enabledSearchProviders
    }

    var body: some View {
        BeansNavigationStack {
            ZStack {
                GlassBackdrop(customColor: theme.backgroundSyncAll ? theme.customBackground : nil)
            VStack(spacing: 12) {
                searchField
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .navigationTitle("全平台搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .onChange(of: keyword) { newValue in
            debounceTask?.cancel()
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                results = []
                errorMessage = nil
                return
            }
            debounceTask = Task {
                try? await Task.sleep(nanoseconds: 420_000_000)
                guard !Task.isCancelled else { return }
                await startSearch(trimmed)
            }
        }
        .onDisappear {
            debounceTask?.cancel()
            searchTask?.cancel()
        }
        .sheet(isPresented: $showBatchDownload) {
            BatchDownloadSheet(songs: results, title: "下载搜索结果")
                .environmentObject(theme)
        }
    }

    @ViewBuilder
    private var searchField: some View {
        if #available(iOS 26, *) {
            NativeSearchBar(
                text: $keyword,
                controller: searchController,
                placeholder: beansLocalized("搜索三平台歌曲", "Search across three platforms"),
                onSubmit: { text in
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    debounceTask?.cancel()
                    Task { await startSearch(trimmed) }
                }
            )
            .frame(height: 46)
        } else {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.beansComment)
                SearchTextField(
                    text: $keyword,
                    controller: searchController,
                    placeholder: beansLocalized("搜索三平台歌曲", "Search across three platforms"),
                    textColor: UIColor.beansLabel,
                    onSubmit: { text in
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        debounceTask?.cancel()
                        Task { await startSearch(trimmed) }
                    }
                )
                .frame(height: 34)
                .frame(maxWidth: .infinity)
                ZStack {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Color.beansAmber)
                        .opacity(searching ? 1 : 0)
                }
                .frame(width: 20, height: 22)
                .animation(nil, value: searching)
                ZStack {
                    Button {
                        keyword = ""
                        results = []
                        errorMessage = nil
                        debounceTask?.cancel()
                        searchTask?.cancel()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(Color.beansComment.opacity(0.85))
                    }
                    .buttonStyle(.plain)
                    .opacity(keyword.isEmpty ? 0 : 1)
                    .disabled(keyword.isEmpty)
                }
                .frame(width: 20, height: 22)
                Button {
                    let text = searchController.commit()
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    debounceTask?.cancel()
                    Task { await startSearch(trimmed) }
                } label: {
                    Text("搜索")
                        .font(BeansFont.appFont(13, .semibold))
                        .foregroundStyle(Color.beansAmber)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background { BeansGlass(shape: Capsule()) }
                }
                .buttonStyle(GlassPressButtonStyle(scale: 0.9))
                .frame(width: 54, height: 30)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background {
                BeansGlass(shape: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
            .beansCardShadow(radius: 8, y: 3)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var content: some View {
        if keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            EmptyStateView(icon: "magnifyingglass", text: "输入歌名后会同时搜索网易云、QQ音乐和酷狗音乐")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage, results.isEmpty {
            ErrorStateView(message: errorMessage) {
                Task { await startSearch(keyword) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if searching && results.isEmpty {
            unifiedSearchLoadingState
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if results.isEmpty {
            EmptyStateView(icon: "music.note", text: "暂未找到相关歌曲")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Text(beansLocalized("找到 \(results.count) 首 · 全平台", "Found \(results.count) songs · All Platforms"))
                            .font(BeansFont.appFont(12))
                            .foregroundStyle(Color.beansComment)
                            .lineLimit(1)
                            .minimumScaleFactor(0.72)
                            .truncationMode(.tail)
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                            .layoutPriority(1)
                        Button {
                            BeansHaptics.tap()
                            player.play(songs: results, startAt: 0)
                        } label: {
                            Label("播放全部", systemImage: "play.fill")
                                .font(BeansFont.appFont(12, .semibold))
                                .foregroundStyle(Color.beansAmber)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background { BeansGlass(shape: Capsule()) }
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)
                        if downloadFeatureUnlocked {
                            Button {
                                showBatchDownload = true
                            } label: {
                                Image(systemName: "arrow.down.to.line.compact")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(Color.beansAmber)
                                    .frame(width: 30, height: 30)
                                    .background { BeansGlass(shape: Circle()) }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("批量下载搜索结果")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)

                    ForEach(Array(results.enumerated()), id: \.element.identityKey) { index, song in
                        SongCell(song: song) {
                            BeansHaptics.tap()
                            player.play(songs: results, startAt: index)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background {
                            BeansGlass(shape: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 120)
            }
            .beansScrollIndicatorsHidden()
            .beansScrollDismissesKeyboard()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var unifiedSearchLoadingState: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                HStack(spacing: 8) {
                    BeansShimmerSkeleton(cornerRadius: 5)
                        .frame(width: 168, height: 12)
                    Spacer(minLength: 0)
                    BeansShimmerSkeleton(cornerRadius: 16)
                        .frame(width: 78, height: 30)
                }
                .padding(.vertical, 8)

                ForEach(0..<9, id: \.self) { index in
                    HStack(spacing: 12) {
                        BeansShimmerSkeleton(cornerRadius: 8)
                            .frame(width: 46, height: 46)
                        VStack(alignment: .leading, spacing: 8) {
                            BeansShimmerSkeleton(cornerRadius: 5)
                                .frame(height: 13)
                                .frame(maxWidth: index.isMultiple(of: 3) ? 220 : 160, alignment: .leading)
                            BeansShimmerSkeleton(cornerRadius: 5)
                                .frame(width: index.isMultiple(of: 2) ? 140 : 96, height: 10)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background {
                        BeansGlass(shape: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 120)
        }
        .beansScrollIndicatorsHidden()
        .beansScrollDismissesKeyboard()
    }

    @MainActor
    private func startSearch(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        searchTask?.cancel()
        searchTask = Task {
            searching = true
            errorMessage = nil
            BeansLogger.shared.log("主页聚合搜索：\(trimmed)", level: .info)
            defer { if !Task.isCancelled { searching = false } }

            let enabledProviders = providers
            async let netease: [Song] = searchSongs(on: .netease, keyword: trimmed, enabledProviders: enabledProviders)
            async let qq: [Song] = searchSongs(on: .qq, keyword: trimmed, enabledProviders: enabledProviders)
            async let kugou: [Song] = searchSongs(on: .kugou, keyword: trimmed, enabledProviders: enabledProviders)

            let merged = await (netease + qq + kugou)
            guard !Task.isCancelled else { return }
            results = deduplicated(merged)
            if results.isEmpty {
                errorMessage = "三个平台都没有返回可展示的歌曲"
            } else {
                BeansHaptics.success()
            }
            BeansLogger.shared.log("主页聚合搜索完成：\(trimmed) 结果=\(results.count)", level: .info)
        }
        await searchTask?.value
    }

    private func searchSongs(on provider: SearchProvider, keyword: String, enabledProviders: [SearchProvider]) async -> [Song] {
        guard enabledProviders.contains(provider) else { return [] }
        switch provider {
        case .netease:
            return (try? await NetEaseAPI.shared.search(keyword: keyword, limit: 30)) ?? []
        case .qq:
            return (try? await QQMusicAPI.shared.searchSongs(keyword: keyword, limit: 30)) ?? []
        case .kugou:
            return (try? await KugouMusicAPI.shared.searchSongs(keyword: keyword, limit: 30)) ?? []
        case .qishui:
            return (try? await QishuiAPI.shared.searchSongs(keyword: keyword, limit: 30)) ?? []
        case .bilibili:
            return (try? await BilibiliAPI.shared.searchSongs(keyword: keyword, limit: 30)) ?? []
        case .bodian:
            return (try? await BodianMusicAPI.shared.searchSongs(keyword: keyword, limit: 30)) ?? []
        }
    }

    private func deduplicated(_ songs: [Song]) -> [Song] {
        var seen = Set<String>()
        var output: [Song] = []
        for song in songs {
            let key = "\(song.source.rawValue)-\(song.name.lowercased())-\(song.artists.lowercased())"
            if seen.insert(key).inserted {
                output.append(song)
            }
        }
        return output
    }
}

