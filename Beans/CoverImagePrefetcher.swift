import Foundation

/// 在首帧之后后台预加载已知封面；只负责填充共享磁盘缓存，不修改任何 SwiftUI 状态。
@MainActor
final class CoverImagePrefetcher {
    static let shared = CoverImagePrefetcher()

    private var scheduledURLs = Set<URL>()
    private var didStartStartupPrefetch = false

    private init() {}

    func prefetchStartupCovers(
        auth: AuthStore,
        player: PlayerManager,
        favorites: FavoritesStore
    ) {
        guard !didStartStartupPrefetch else { return }
        didStartStartupPrefetch = true

        var urls = Set<URL>()
        for snapshot in DiscoverCache.shared.allSnapshots() {
            urls.formUnion(Self.urls(in: snapshot))
        }
        urls.formUnion(Self.urls(in: auth.playlists))
        urls.formUnion(Self.urls(in: player.queue))
        urls.formUnion(Self.urls(in: player.history))
        urls.formUnion(Self.urls(in: favorites.neteaseFavoriteSongs))
        urls.formUnion(Self.urls(in: favorites.qqFavoriteSongs))
        urls.formUnion(Self.urls(in: favorites.kugouFavoriteSongs))
        urls.formUnion(Self.urls(in: LocalLibraryStore.shared.playlists.flatMap(\.songs)))
        urls.formUnion(Self.urls(in: SyncedPlaylistCache.shared.allCachedPlaylists()))
        urls.formUnion(Self.urls(in: SyncedPlaylistCache.shared.allCachedSongs()))
        urls.formUnion(Self.urls(in: DetailSongsCache.shared.allCachedSongs()))
        // build77：启动预取延后几秒、量也收小，先让首屏正在看的
        // 卡片图下完，别一打开就和它们抢带宽和磁盘队列。
        schedule(urls, delaySeconds: 4)
    }

    /// build57：切歌前提前拉接下来几首的封面，切过去不闪空白。
    func prefetch(songs: [Song]) {
        schedule(Self.urls(in: songs))
    }

    /// 主页请求完成后立即补充本次新拿到的封面，不必等下次启动。
    func prefetch(snapshot: DiscoverCache.Snapshot) {
        schedule(Self.urls(in: snapshot))
    }

    private func schedule(_ urls: Set<URL>, delaySeconds: Double = 0) {
        // build75/77：预加载和正在看的首页卡片抢带宽，图片反而
        // 加载慢。每批最多预拉 36 张，其余进入页面时按需加载。
        let pending = Set(urls.subtracting(scheduledURLs).prefix(36))
        guard !pending.isEmpty else { return }
        if scheduledURLs.count > 2000 { scheduledURLs.removeAll() }
        scheduledURLs.formUnion(pending)
        Task.detached(priority: .utility) {
            if delaySeconds > 0 {
                try? await Task.sleep(
                    nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            }
            await BeansCoverImageStore.prefetch(urls: pending)
        }
    }

    private static func urls(in snapshot: DiscoverCache.Snapshot) -> Set<URL> {
        var urls = Set<URL>()
        urls.formUnion(Self.urls(in: snapshot.dailySongs))
        urls.formUnion(snapshot.newAlbums.compactMap(\.coverURL))
        urls.formUnion(snapshot.topArtists.compactMap(\.coverURL))
        urls.formUnion(snapshot.topLists.compactMap(\.coverURL))
        urls.formUnion(Self.urls(in: snapshot.personalized))
        urls.formUnion(snapshot.qqTopLists.compactMap(\.coverURL))
        urls.formUnion(snapshot.kugouTopLists.compactMap(\.coverURL))
        return urls
    }

    private static func urls(in playlists: [Playlist]) -> Set<URL> {
        Set(playlists.flatMap { playlist in
            [playlist.coverURL, playlist.creatorAvatarURL].compactMap { $0 }
        })
    }

    private static func urls(in songs: [Song]) -> Set<URL> {
        Set(songs.compactMap(\.coverURL))
    }
}
