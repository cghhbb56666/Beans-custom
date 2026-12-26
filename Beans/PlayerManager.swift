import AVFoundation
import MediaPlayer
import SwiftUI
import UIKit
import CiliCiliKit

enum PlayMode: String, CaseIterable, Identifiable {
    case sequential
    case repeatAll
    case repeatOne
    case shuffle

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .sequential: return "arrow.right"
        case .repeatAll: return "repeat"
        case .repeatOne: return "repeat.1"
        case .shuffle: return "shuffle"
        }
    }

    var title: String {
        switch self {
        case .sequential: return "顺序播放"
        case .repeatAll: return "列表循环"
        case .repeatOne: return "单曲循环"
        case .shuffle: return "随机播放"
        }
    }
}

/// 播放器编辑页显示时暂停底层播放器的高频渲染，音频引擎和实时预览继续运行。
final class PlaybackRenderGate {
    static let shared = PlaybackRenderGate()

    private var suppressionDepth = 0

    private init() {}

    var isSuppressed: Bool {
        suppressionDepth > 0
    }

    func beginSuppression() {
        suppressionDepth += 1
    }

    func endSuppression() {
        suppressionDepth = max(0, suppressionDepth - 1)
    }
}

final class PlaybackClock: ObservableObject {
    @Published private(set) var progress: Double = 0
    @Published private(set) var duration: Double = 0

    func update(progress: Double? = nil, duration: Double? = nil) {
        let apply = {
            if let progress, abs(progress - self.progress) > 0.01 {
                self.progress = progress
            }
            if let duration, abs(duration - self.duration) > 0.01 {
                self.duration = duration
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }
}

final class PlayerManager: NSObject, ObservableObject {
    @Published var queue: [Song] = []
    @Published var currentIndex = 0
    @Published var isPlaying = false
    @Published var isBuffering = false
    @Published var loadFailed = false
    /// 切歌代次：防止旧歌的 URL 解析任务覆盖新歌（快速切歌时）
    private var loadGeneration = 0
    private var webDAVLoadTask: Task<Void, Never>?
    /// build66：当前歌曲的取流解析任务。切歌时必须取消旧任务，
    /// 否则旧歌的插件/官方/第三方请求还在后台跑（插件运行时是
    /// 串行队列），新歌的取流排在它们后面，表现为切歌卡住、
    /// 点播放/下一首半天没反应。
    private var loadTask: Task<Void, Never>?
    /// build67：本次取流开始时间 + 取流看门狗。取流链（插件 20 秒
    /// 超时 + 官方 + 第三方 + 跨平台匹配）此前没有总时限，一首歌
    /// 能卡在 0:00 几分钟，点播放又被 build66 的防重启逻辑吞掉，
    /// 表现为「点播放没反应」。现在取流超过 20 秒还没拿到地址，
    /// 直接取消并走跨平台同名歌/自动下一首，不降音质、不干等。
    private var loadStartedAt: Date?
    private var resolveWatchdogWorkItem: DispatchWorkItem?
    private var webDAVAudioLease: WebDAVAudioLease?
    let clock = PlaybackClock()
    var progress: Double = 0 {
        didSet { clock.update(progress: progress) }
    }
    var duration: Double = 0 {
        didSet { clock.update(duration: duration) }
    }
    @Published var playMode: PlayMode = .sequential {
        didSet {
            guard oldValue != playMode else { return }
            defaults.set(playMode.rawValue, forKey: playModeKey)
        }
    }
    @Published var rate: Double = 1.0
    /// Beans 自身的播放音量，不改变系统音量，方便和其他音频应用混合播放。
    @Published var softwareVolume: Double = 1.0 {
        didSet {
            let clamped = min(max(softwareVolume, 0), 1)
            if softwareVolume != clamped {
                softwareVolume = clamped
                return
            }
            defaults.set(clamped, forKey: softwareVolumeKey)
            player?.volume = Float(clamped)
        }
    }
    @Published var sleepTimerEndsAt: Date?
    @Published var sleepTimerRemaining: Int = 0
    /// 播放当前歌曲自然结束后停止，不受当前播放模式影响。
    @Published var stopAfterCurrentSong = false
    @Published var history: [Song] = []
    @Published var playCounts: [String: Int] = [:]
    /// 仅在 AVPlayer 实际输出音频时累积，不包含暂停、缓冲和拖动进度的跳变。
    @Published private(set) var listeningDuration: TimeInterval = 0
    /// 每次用户主动拖动进度或点击歌词都会递增，歌词视图据此立即重新定位。
    @Published private(set) var seekRevision = 0
    /// 歌词统一使用的播放游标，和播放器时间观察器使用同一个时间源。
    /// 高频游标不再触发整个播放器模型发布，由 PlaybackClock 驱动进度条与歌词局部刷新。
    private(set) var lyricProgress: Double = 0

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    private var itemStatusObserver: NSKeyValueObservation?
    private var timeControlStatusObserver: NSKeyValueObservation?
    private var equalizerSettingsObserver: NSObjectProtocol?
    private var backendBlockObserver: NSObjectProtocol?
    private var customCoverObserver: NSObjectProtocol?
    private var listeningStatsObserver: NSObjectProtocol?
    private var playbackConfirmed = false
    private var pendingThirdPartyVIPNotice: ThirdPartyVIPNotice?
    private var sessionConfigured = false
    private var systemPlaybackPrepared = false
    private var routeObserverInstalled = false
    private var interruptionObserverInstalled = false
    private var secondaryAudioHintObserverInstalled = false
    private var mediaServicesObserverInstalled = false
    private var applicationAudioObserverInstalled = false
    private var applicationIsInBackground = false
    private var remoteCommandsInstalled = false
    private var playOrder: [Int] = []
    private var orderPosition = 0
    private var sleepTimer: Timer?
    private var lastCountedSongID: String?
    private var wasPlayingBeforeInterruption = false
    private var interruptionInProgress = false
    private var interruptionResumeWorkItem: DispatchWorkItem?
    private var audioRecoveryWorkItem: DispatchWorkItem?
    private var audioSessionWatchdogTimer: Timer?
    private var shouldResumeAfterAudioLoss = false
    private var audioLossInProgress = false
    private var lastNowPlayingRefreshUptime = 0.0
    private var lastPublishedProgress: Double = -1
    private var lastPersistedProgress: Double = -1
    private var lastListeningProgress: Double?
    private var lastListeningSongKey: String?
    private var pendingListeningDuration: TimeInterval = 0
    /// 单调时钟记录当前实际播放片段，不依赖歌曲进度，避免拖动/切歌放大统计。
    private var listeningSegmentStartedUptime: TimeInterval?
    private var lastListeningPublishUptime = 0.0
    /// Encode and persist playback snapshots away from the main thread.
    private let playbackPersistenceQueue = DispatchQueue(
        label: "Beans.PlayerManager.playback-persistence",
        qos: .utility
    )
    private var lastNowPlayingArtworkKey: String?
    private var nowPlayingSongKey: String?
    /// Lock-screen lyric: title line shows the current lyric, artist shows
    /// "歌名 · 歌手". Artwork in nowPlayingInfo is never touched by refreshes.
    private var lockLyricLines: [LyricLine] = []
    private var lockLyricSongKey: String?
    private var lockLyricText: String?
    private var nowPlayingInfo: [String: Any] = [:]
    private lazy var lockScreenArtwork: BeansLockScreenArtwork = {
        let artwork = BeansLockScreenArtwork()
        artwork.onReady = { [weak self] in self?.updateNowPlaying() }
        return artwork
    }()
    /// 酷狗高音质地址在部分账号/系统上会返回但无法由 AVPlayer 打开；每首歌只自动降级一次。
    private var kugouStandardFallbackSongKey: String?
    /// 第三方地址偶发过期或节点不可用时，按失败域名重试，避免同一节点反复进入播放器。
    private var thirdPartyRetryExcludedHostsBySong: [String: Set<String>] = [:]
    /// 记录已经交给 AVPlayer 的第三方音质，失败后选择下一个更低档位。
    private var attemptedThirdPartyQualitiesBySong: [String: Set<String>] = [:]
    @Published private(set) var activeThirdPartyQuality: ThirdPartyAudioQuality?
    /// 记录 QQ 官方 vkey 已经尝试过的 BR，官方地址实际打不开时继续换档位。
    private var attemptedQQOfficialBRsBySong: [String: Set<String>] = [:]
    @Published private(set) var activeQQOfficialBR: String?
    /// build51：当前实际播放来源（平台名 / 第三方解析），与音质一起
    /// 显示在播放页徽标上，不再只显示设置里的音质。
    @Published private(set) var activePlaybackSourceLabel: String?
    private var bilibiliPlaybackAlternatives: [URL] = []
    private var bilibiliRetryScheduled = false
    /// KVO 与 AVPlayerItemFailedToPlayToEndTime 可能同时报告同一次失败。
    private var playbackRecoveryInFlightSongKey: String?
    /// 同一首歌的多个 AVFoundation 失败回调只允许弹一次提示并自动切歌一次。
    private var finalizedFailureSongKey: String?
    /// 播放失败后安排到下一个主线程周期切歌，避免 AVFoundation 回调中同步重入。
    private var failureAutoSkipWorkItem: DispatchWorkItem?
    /// QQ 官方地址返回成功但实际不可播放时，只切换到第三方一次，避免官方/第三方之间循环。
    private var qqThirdPartyFallbackSongKey: String?
    private var playbackConfirmationWorkItem: DispatchWorkItem?
    private var playbackStallWorkItem: DispatchWorkItem?
    /// 地址已交给 AVPlayer 但长时间既不播放也不报错时的兜底看门狗。
    private var playbackLoadWatchdogWorkItem: DispatchWorkItem?
    /// 提前解析下一首第三方地址，切歌时直接命中 UnblockService 的短缓存。
    private var thirdPartyPrefetchTask: Task<Void, Never>?
    private var pluginPrefetchTask: Task<Void, Never>?
    /// build82：Apple Music 歌改用系统应用内播放器
    /// （MPMusicPlayerController.applicationMusicPlayer）播
    /// Apple 本身：不跳出 Zmusic、不再跨平台搜别家同名歌。
    /// 此前 build78 用 systemMusicPlayer+打开 Apple Music App
    /// 被用户否掉（点了就跳自带软件）；build79-81 跨平台匹配
    /// 又慢、徽标还明说别家平台。应用内播放器是第三条路。
    private var appleAppPlayer: MPMusicPlayerController?
    private var appleAppPlayerTimer: Timer?
    private var appleAppPlayerSongKey: String?
    private var appleAppPlayerStartedAt: Date?
    private var appleAppPlayerConfirmed = false
    private var appleAppPlayerResumeAt: Double = 0
    private var appleAppPlayerCatalogID: String?
    private var appleAppPlayerPausedSince: Date?
    /// 本首歌应用内播放已失败过、已落回跨平台匹配时置位，
    /// 避免失败收尾重进 loadCurrent 又试一遍应用内播放。
    private var appleAppPlayerBypassSongKey: String?
    private static let nowPlayingArtworkCache = NSCache<NSURL, UIImage>()

    private let historyKey = "beans.history"
    private let countsKey = "beans.playcounts"
    private let playbackStateKey = "beans.player.playbackState.v1"
    private let audioMixKey = "beans.audio.mixothers.v1"
    private let nowPlayingEnabledKey = "beans.nowPlaying.enabled.v1"
    private let playModeKey = "beans.player.playMode"
    private let softwareVolumeKey = "beans.player.softwareVolume.v1"
    private let autoSkipOnFailureKey = "beans.playback.autoSkipOnFailure"
    static let autoCrossPlatformFallbackKey = "beans.playback.autoCrossPlatformFallback"
    static let playbackSourcePreferenceKey = PlaybackSourcePreference.storageKey
    static let listeningDurationKey = "beans.playback.listeningDuration.v1"
    private static let listeningPlayCountOffsetKey = "beans.playback.listeningPlayCountOffset.v1"
    private let autoResumeLastPlaybackKey = "beans.playback.autoResumeLast"
    private let thirdPartyVIPNoticeKey = "beans.showThirdPartyVIPNotice"
    private let defaults = UserDefaults.standard
    private var didAttemptAutoResume = false
    /// 当前故障恢复链已尝试的平台，避免不同平台间反复切换同一首歌曲。
    private var crossPlatformFallbackOriginKey: String?
    private var crossPlatformFallbackTriedSources = Set<String>()
    private var crossPlatformFallbackInFlightSongKey: String?
    /// build72：一次匹配收集到的剩余候选（按平台优先级排好）。
    /// 第一个候选播不了直接换下一个，不再整轮重搜各平台。
    private var crossPlatformFallbackPendingCandidates: [Song] = []
    /// build80（照 Coda）：队列/显示永远是原曲（如 Apple Music 的歌），
    /// 跨平台匹配到的候选只作后台音频源，不写回队列、不换显示。
    /// 此前 queue[currentIndex]=候选，显示歌名/封面/队列全被换掉，
    /// 候选播不了时失败收尾还按候选身份走、容易误跳队列下一首。
    private(set) var activeStreamSong: Song?
    /// 实际取流/重试用的歌：有后台候选时是候选，否则是队列原曲。
    var playbackSong: Song? { activeStreamSong ?? currentSong }

    static var storedListeningDuration: TimeInterval {
        max(0, UserDefaults.standard.double(forKey: listeningDurationKey))
    }

    static var storedPlayCount: Int {
        storedLocalPlayCount + max(0, UserDefaults.standard.integer(forKey: listeningPlayCountOffsetKey))
    }

    private static var storedLocalPlayCount: Int {
        guard let data = UserDefaults.standard.data(forKey: "beans.playcounts"),
              let counts = try? JSONDecoder().decode([String: Int].self, from: data) else {
            return 0
        }
        return counts.values.reduce(0, +)
    }

    static func mergeServerListeningStats(seconds: Int?, playCount: Int?) {
        let defaults = UserDefaults.standard
        if let seconds, seconds > Int(storedListeningDuration.rounded(.down)) {
            defaults.set(Double(seconds), forKey: listeningDurationKey)
        }
        if let playCount, playCount > storedPlayCount {
            let increase = playCount - storedPlayCount
            let offset = max(0, defaults.integer(forKey: listeningPlayCountOffsetKey))
            defaults.set(offset + increase, forKey: listeningPlayCountOffsetKey)
        }
    }

    var totalPlayCount: Int {
        playCounts.values.reduce(0, +)
            + max(0, defaults.integer(forKey: Self.listeningPlayCountOffsetKey))
    }

    var formattedListeningDuration: String {
        Self.formatListeningDuration(listeningDuration)
    }

    static func formatListeningDuration(_ duration: TimeInterval) -> String {
        let totalMinutes = max(0, Int(duration / 60))
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        let minutes = totalMinutes % 60
        if days > 0 { return "\(days) 天 \(hours) 小时 \(minutes) 分钟" }
        if hours > 0 { return "\(hours) 小时 \(minutes) 分钟" }
        return "\(minutes) 分钟"
    }

    /// 只要存在启用的自定义音源，就允许官方地址失败后进行兜底解析。
    private var externalSourcesEnabled: Bool {
        UnblockSourceStore.shared.sources.contains(where: \.enabled)
    }

    private struct ThirdPartyVIPNotice {
        let songKey: String
        let message: String
    }

    private enum PlaybackFailureCategory {
        case membership
        case network
        case sourceUnavailable
        case unsupportedFormat
        case thirdPartyUnavailable
        case unknown
    }

    private struct PersistedPlaybackState: Codable {
        let queue: [Song]
        let currentIndex: Int
        let progress: Double
        let duration: Double
        let savedAt: Date
    }

    var currentSong: Song? {
        queue.indices.contains(currentIndex) ? queue[currentIndex] : nil
    }

    /// 播放页音质徽标文案：优先显示实际播放流的音质
    /// （第三方解析结果 / QQ 官方实际档位），未知时回退到当前设置音质；
    /// build51 起后面带实际来源，如「母带 · QQ音乐」「无损 · 第三方解析」。
    var currentQualityLabel: String {
        // build82：Apple 歌在软件内用 Apple 本身播，徽标就写
        // Apple Music，不再显示别家平台+标准档。
        if appleAppPlayerSongKey != nil,
           appleAppPlayerSongKey == currentSong?.identityKey {
            return "Apple Music"
        }
        let quality: String
        if let active = activeThirdPartyQuality {
            quality = Self.qualityBadgeLabel(active)
        } else if let br = activeQQOfficialBR {
            switch br {
            // RS01 是 QQ 母带档，此前误标 Hi-Res（build51 更正）。
            case "RS01": quality = beansLocalized("母带", "Master")
            case "F000": quality = beansLocalized("无损", "Lossless")
            case "M800": quality = beansLocalized("高品质", "High")
            default: quality = beansLocalized("标准", "Standard")
            }
        } else if PlaybackSourcePreference.current == .thirdParty {
            quality = Self.qualityBadgeLabel(NetworkAudioQuality.thirdPartyPreferred)
        } else {
            switch NetworkAudioQuality.officialPreferred {
            case .higher: quality = beansLocalized("高品质", "High")
            case let preferred: quality = preferred.displayName
            }
        }
        if let source = activePlaybackSourceLabel, !source.isEmpty {
            return "\(quality) · \(source)"
        }
        return quality
    }

    /// 歌曲来源的显示名（播放页徽标用）。
    static func playbackSourceName(for source: SongSource) -> String {
        switch source {
        case .netease: return "网易云"
        case .qq: return "QQ音乐"
        case .kugou: return "酷狗"
        case .kuwo: return "酷我"
        case .migu: return "咪咕"
        case .qishui: return "汽水"
        case .bilibili: return "哔哩哔哩"
        case .bodian: return "波点"
        case .webdav: return "WebDAV"
        }
    }

    private static func qualityBadgeLabel(_ quality: ThirdPartyAudioQuality) -> String {
        switch quality {
        case .flac: return beansLocalized("无损", "Lossless")
        case .flac24bit: return beansLocalized("无损 24 位", "Lossless 24-bit")
        case .master: return beansLocalized("母带", "Master")
        default: return quality.displayName
        }
    }

    /// 当前实际播放顺序中、当前歌曲之后尚未播放的项目。
    /// 随机模式使用内部随机顺序，而不是原始队列顺序。
    var upcomingQueue: [(index: Int, song: Song)] {
        guard !queue.isEmpty else { return [] }
        let indices: [Int]
        if playMode == .shuffle, !playOrder.isEmpty {
            let nextPosition = min(orderPosition + 1, playOrder.count)
            indices = Array(playOrder.dropFirst(nextPosition))
        } else {
            indices = Array(queue.indices.dropFirst(min(currentIndex + 1, queue.count)))
        }
        return indices.compactMap { index in
            guard queue.indices.contains(index) else { return nil }
            return (index, queue[index])
        }
    }

    override init() {
        super.init()
        softwareVolume = min(max(defaults.object(forKey: softwareVolumeKey) as? Double ?? 1.0, 0), 1)
        // Ensure a stale auxiliary-audio category cannot carry a previous mix
        // preference into the first playback after relaunch.
        sessionConfigured = Self.applyAudioMixPreference(mixesWithOthers, activate: false)
        if let raw = defaults.string(forKey: playModeKey),
           let saved = PlayMode(rawValue: raw) {
            playMode = saved
        }
        loadHistory()
        loadPlayCounts()
        listeningDuration = Self.storedListeningDuration
        lastListeningPublishUptime = ProcessInfo.processInfo.systemUptime
        restorePersistedPlaybackState()
        equalizerSettingsObserver = NotificationCenter.default.addObserver(
            forName: BeansEqualizer.settingsDidChange,
            object: BeansEqualizer.shared,
            queue: .main
        ) { [weak self] _ in
            self?.applyEqualizerToCurrentItem()
        }
        backendBlockObserver = NotificationCenter.default.addObserver(
            forName: .beansBackendBlockStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.stopPlaybackIfBackendBlocked()
        }
        customCoverObserver = NotificationCenter.default.addObserver(
            forName: .beansCustomSongCoverDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateNowPlaying()
        }
        listeningStatsObserver = NotificationCenter.default.addObserver(
            forName: .beansListeningStatsDidSync,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.listeningDuration = max(self.listeningDuration, Self.storedListeningDuration)
            self.objectWillChange.send()
        }
    }

    deinit {
        loadTask?.cancel()
        webDAVLoadTask?.cancel()
        flushListeningDuration()
        interruptionResumeWorkItem?.cancel()
        audioRecoveryWorkItem?.cancel()
        audioSessionWatchdogTimer?.invalidate()
        if let equalizerSettingsObserver {
            NotificationCenter.default.removeObserver(equalizerSettingsObserver)
        }
        if let backendBlockObserver {
            NotificationCenter.default.removeObserver(backendBlockObserver)
        }
        if let customCoverObserver {
            NotificationCenter.default.removeObserver(customCoverObserver)
        }
        if let listeningStatsObserver {
            NotificationCenter.default.removeObserver(listeningStatsObserver)
        }
    }

    /// 在首帧之后恢复轻量播放偏好，避免安装后启动阶段触碰系统媒体服务。
    func restorePersistedPlayMode() {
        guard let raw = defaults.string(forKey: playModeKey),
              let saved = PlayMode(rawValue: raw) else { return }
        guard playMode != saved else { return }
        playMode = saved
        if !queue.isEmpty {
            buildPlayOrder()
        }
    }

    // MARK: - 播放控制

    func play(songs: [Song], startAt index: Int = 0) {
        guard !songs.isEmpty else { return }
        guard ensurePlaybackAllowed() else { return }
        queue = songs
        buildPlayOrder()
        jumpToOrderPosition(min(max(index, 0), songs.count - 1))
    }

    /// 由哔哩哔哩“听视频”模式复用 Beans 音频播放器，保留当前详情页的续播时间和播放意图。
    func playBilibiliAudio(_ song: Song, context: [Song] = [], resumeAt: TimeInterval = 0, shouldResume: Bool = true) {
        guard song.source == .bilibili, ensurePlaybackAllowed() else { return }
        let videos = context.filter { $0.source == .bilibili }
        queue = videos.contains(where: { $0.identityKey == song.identityKey }) ? videos : [song] + videos
        currentIndex = queue.firstIndex { $0.identityKey == song.identityKey } ?? 0
        buildPlayOrder()
        orderPosition = playMode == .shuffle ? (playOrder.firstIndex(of: currentIndex) ?? 0) : currentIndex
        loadCurrent(resumeAt: resumeAt, autoplay: shouldResume)
    }

    // Apply a resolved list without replacing the AVPlayer or losing its playhead.
    func updateBilibiliAudioContext(_ context: [Song], currentSongKey: String) {
        guard currentSong?.identityKey == currentSongKey,
              let index = context.firstIndex(where: { $0.identityKey == currentSongKey }),
              context.allSatisfy({ $0.source == .bilibili }) else { return }
        queue = context
        currentIndex = index
        buildPlayOrder()
        orderPosition = playMode == .shuffle ? (playOrder.firstIndex(of: currentIndex) ?? 0) : currentIndex
        savePersistedPlaybackState()
    }

    /// 追加后台继续加载的私人漫游歌曲，不打断当前歌曲或重置播放位置。
    func append(songs newSongs: [Song]) {
        guard !newSongs.isEmpty else { return }
        let existing = Set(queue.map(\.identityKey))
        let additions = newSongs.filter { !existing.contains($0.identityKey) }
        guard !additions.isEmpty else { return }
        queue.append(contentsOf: additions)
        buildPlayOrder()
        savePersistedPlaybackState()
    }

    func playSong(_ song: Song, in context: [Song]) {
        play(songs: context, startAt: context.firstIndex(of: song) ?? 0)
    }

    /// 插队播放：把歌曲放到当前歌曲之后，不打断当前播放
    func playNext(_ song: Song) {
        guard !queue.isEmpty else {
            play(songs: [song], startAt: 0)
            return
        }
        let insertAt = currentIndex + 1
        queue.insert(song, at: min(insertAt, queue.count))
        switch playMode {
        case .shuffle:
            playOrder = playOrder.map { $0 >= insertAt ? $0 + 1 : $0 }
            let nextOrderPosition = min(orderPosition + 1, playOrder.count)
            playOrder.insert(min(insertAt, queue.count - 1), at: nextOrderPosition)
        default:
            buildPlayOrder()
        }
        savePersistedPlaybackState()
        Task { @MainActor in
            ToastCenter.shared.show("已加入下一首播放")
        }
    }

    /// 可选地恢复上次退出时的歌曲并立即播放，只在每次应用启动时执行一次。
    func resumePersistedPlaybackIfEnabled() {
        guard !didAttemptAutoResume else { return }
        didAttemptAutoResume = true
        guard defaults.object(forKey: autoResumeLastPlaybackKey) as? Bool ?? false,
              currentSong != nil else { return }
        loadCurrent(resumeAt: progress)
    }

    func togglePlayPause() {
        guard ensurePlaybackAllowed() else { return }
        // build82：Apple 歌走应用内播放器，播放/暂停也走它，
        // AVPlayer 这时是 nil，不能落到下面重新 loadCurrent。
        if let applePlayer = appleAppPlayer,
           appleAppPlayerSongKey == currentSong?.identityKey {
            clearAudioRecoveryIntent()
            if applePlayer.playbackState == .playing || isPlaying {
                applePlayer.pause()
                isPlaying = false
                isBuffering = false
                appleAppPlayerPausedSince = nil
                stopListeningSegment()
                resetListeningProgress()
            } else {
                // 自然播完后状态是 stopped，play() 从头播这首；
                // 进度游标先归零，别让定时器按旧进度判结束。
                if applePlayer.playbackState == .stopped {
                    appleAppPlayerConfirmed = false
                    progress = 0
                    lyricProgress = 0
                }
                applePlayer.play()
                isPlaying = true
                loadFailed = false
                isBuffering = !appleAppPlayerConfirmed
                if !appleAppPlayerConfirmed {
                    appleAppPlayerStartedAt = Date()
                }
                appleAppPlayerPausedSince = nil
                startAppleAppPlayerTimer(generation: loadGeneration)
                startListeningSegment()
            }
            savePersistedPlaybackState()
            updateNowPlaying()
            return
        }
        guard let player else {
            guard currentSong != nil else { return }
            if isBuffering {
                // build67：取流中点播放不能再被静默吞掉（用户反馈
                // build66 点播放没反应）。刚开始加载先给明确反馈；
                // 已卡超过 8 秒说明这条取流链多半死了，用户再点
                // 就强制取消重取，不用等看门狗。
                if let started = loadStartedAt,
                   Date().timeIntervalSince(started) >= 8 {
                    Task { @MainActor in ToastCenter.shared.show("重新加载这首歌…", duration: 1.5) }
                    resetCrossPlatformFallbackState()
                    loadCurrent(resumeAt: progress)
                } else {
                    Task { @MainActor in ToastCenter.shared.show("正在加载这首歌…", duration: 1.5) }
                }
                return
            }
            loadCurrent(resumeAt: progress)
            return
        }
        // 上次解析/加载已经失败时，旧 item 再 playImmediately 也不会出声，
        // 表现为停在 0:00 点播放没反应；必须重新走完整解析（含降级/换源）。
        if loadFailed || player.currentItem?.status == .failed {
            loadCurrent(resumeAt: progress)
            return
        }
        if player.timeControlStatus == .playing
            || (player.timeControlStatus == .waitingToPlayAtSpecifiedRate && isPlaying) {
            // build67：缓冲等待中也要能点暂停，此前 waiting 状态
            // 点播放只会再 playImmediately，图标和状态都不变。
            clearAudioRecoveryIntent()
            isPlaying = false
            player.pause()
            stopListeningSegment()
            resetListeningProgress()
            stopAudioSessionWatchdog()
        } else {
            clearAudioRecoveryIntent()
            player.playImmediately(atRate: Float(rate))
            isPlaying = true
            startListeningSegment()
            startAudioSessionWatchdogIfNeeded()
        }
        savePersistedPlaybackState()
        updateNowPlaying()
    }

    func next(manual: Bool = true) {
        guard ensurePlaybackAllowed() else { return }
        guard !queue.isEmpty else { return }
        // 单曲循环只影响自然播放结束；用户手动点击下一首时始终切换歌曲。
        advance()
        loadCurrent()
    }

    func previous() {
        guard ensurePlaybackAllowed() else { return }
        guard !queue.isEmpty else { return }
        // 直接切换到上一首（不再做“播放超过 3 秒先重头播放”的判断）
        appleAppPlayerBypassSongKey = nil
        if playMode == .shuffle {
            orderPosition = (orderPosition - 1 + playOrder.count) % playOrder.count
            currentIndex = playOrder[orderPosition]
        } else {
            currentIndex = (currentIndex - 1 + queue.count) % queue.count
        }
        resetCrossPlatformFallbackState()
        loadCurrent()
    }

    func seek(to seconds: Double) {
        // 与播放器的歌词游标保持同一套逻辑：以用户指定的时间立即更新，
        // 不等待 AVPlayer 回调，也不使用回调中的旧 currentTime 覆盖目标位置。
        let clamped = max(0, min(seconds, max(duration, currentSong?.duration ?? seconds)))
        progress = clamped
        lyricProgress = clamped
        resetListeningProgress()
        seekRevision &+= 1
        if let applePlayer = appleAppPlayer,
           appleAppPlayerSongKey == currentSong?.identityKey {
            applePlayer.currentPlaybackTime = clamped
        }
        player?.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
        updateNowPlaying()
        savePersistedPlaybackState()
    }

    /// 歌词点击专用的精确跳转。
    /// 保持 AVPlayer 的当前播放意图，避免连续点歌词时上一笔跳转留下暂停状态。
    func seekPrecisely(to seconds: Double) {
        let knownDuration = max(duration, currentSong?.duration ?? seconds)
        let target = knownDuration > 0
            ? max(0, min(seconds, knownDuration))
            : max(0, seconds)
        let shouldKeepPlaying = isPlaying || player?.timeControlStatus == .playing
        let seekSongKey = currentSong?.identityKey
        seekRevision &+= 1
        let revision = seekRevision
        progress = target
        lyricProgress = target
        resetListeningProgress()
        if let applePlayer = appleAppPlayer,
           appleAppPlayerSongKey == currentSong?.identityKey {
            applePlayer.currentPlaybackTime = target
        }
        player?.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] finished in
            guard finished else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.currentSong?.identityKey == seekSongKey,
                      self.seekRevision == revision else { return }
                self.progress = target
                self.lyricProgress = target
                self.lastPublishedProgress = target
                if shouldKeepPlaying {
                    self.player?.playImmediately(atRate: Float(self.rate))
                    self.isPlaying = true
                    self.startListeningSegment()
                }
                self.updateNowPlaying()
                self.savePersistedPlaybackState()
                self.seekRevision &+= 1
            }
        }
        updateNowPlaying()
    }

    func seekBy(_ delta: Double) {
        seek(to: progress + delta)
    }

    func togglePlayMode() {
        switch playMode {
        case .sequential: playMode = .repeatAll
        case .repeatAll: playMode = .repeatOne
        case .repeatOne: playMode = .shuffle
        case .shuffle: playMode = .sequential
        }
        buildPlayOrder()
    }

    func setPlayMode(_ mode: PlayMode) {
        playMode = mode
        buildPlayOrder()
    }

    func setRate(_ newRate: Double) {
        rate = newRate
        if let applePlayer = appleAppPlayer,
           appleAppPlayerSongKey == currentSong?.identityKey {
            applePlayer.currentPlaybackRate = Float(newRate)
        } else if isPlaying {
            player?.playImmediately(atRate: Float(newRate))
        }
        updateNowPlaying()
    }

    func playQueueIndex(_ index: Int) {
        guard ensurePlaybackAllowed() else { return }
        guard queue.indices.contains(index) else { return }
        jumpToOrderPosition(index)
    }

    func removeFromQueue(at index: Int) {
        guard queue.indices.contains(index), queue.count > 1 else { return }
        let removedID = queue[index].id
        queue.remove(at: index)
        if index < currentIndex {
            currentIndex -= 1
        } else if index == currentIndex {
            currentIndex = min(currentIndex, queue.count - 1)
            loadCurrent()
        }
        buildPlayOrder(avoiding: removedID)
        savePersistedPlaybackState()
    }

    /// Move one queue item while keeping the current song and shuffle order
    /// pointing at the same songs.
    func moveQueueItem(from source: Int, to destination: Int, persist: Bool = true) {
        guard queue.indices.contains(source), queue.indices.contains(destination), source != destination else { return }
        let oldQueue = queue
        let currentSongID = currentSong?.identityKey
        let shuffleSongIDs = playOrder.compactMap { oldQueue.indices.contains($0) ? oldQueue[$0].identityKey : nil }

        var reordered = oldQueue
        let moved = reordered.remove(at: source)
        let insertionIndex = min(max(destination, 0), reordered.count)
        reordered.insert(moved, at: insertionIndex)
        queue = reordered

        if let currentSongID, let newCurrentIndex = queue.firstIndex(where: { $0.identityKey == currentSongID }) {
            currentIndex = newCurrentIndex
        } else {
            currentIndex = min(currentIndex, max(0, queue.count - 1))
        }

        if playMode == .shuffle {
            playOrder = shuffleSongIDs.compactMap { id in
                queue.firstIndex(where: { $0.identityKey == id })
            }
            orderPosition = playOrder.firstIndex(of: currentIndex) ?? 0
        } else {
            playOrder = Array(queue.indices)
            orderPosition = currentIndex
        }
        if persist { savePersistedPlaybackState() }
    }

    /// 按播放列表当前显示顺序移动“接下来播放”的歌曲。
    /// 顺序播放直接调整队列；随机播放只调整当前歌曲之后的随机顺序，
    /// 不重新洗牌，也不会改变当前歌曲和已经播放过的歌曲。
    func moveUpcomingQueueItem(from sourcePosition: Int, to destinationPosition: Int, persist: Bool = true) {
        let upcoming = upcomingQueue
        guard upcoming.indices.contains(sourcePosition), !upcoming.isEmpty else { return }
        let destination = min(max(destinationPosition, 0), upcoming.count - 1)
        guard sourcePosition != destination else { return }

        if playMode == .shuffle {
            let nextStart = min(orderPosition + 1, playOrder.count)
            var future = Array(playOrder.dropFirst(nextStart))
            guard future.indices.contains(sourcePosition), future.indices.contains(destination) else { return }
            let moved = future.remove(at: sourcePosition)
            future.insert(moved, at: destination)
            objectWillChange.send()
            playOrder = Array(playOrder.prefix(nextStart)) + future
            orderPosition = playOrder.firstIndex(of: currentIndex) ?? max(0, nextStart - 1)
            if persist { savePersistedPlaybackState() }
        } else {
            moveQueueItem(from: upcoming[sourcePosition].index, to: upcoming[destination].index, persist: persist)
        }
    }

    func finishUpcomingQueueReorder() {
        savePersistedPlaybackState()
    }

    func retryCurrent() {
        guard ensurePlaybackAllowed() else { return }
        loadFailed = false
        appleAppPlayerBypassSongKey = nil
        resetCrossPlatformFallbackState()
        loadCurrent()
    }

    /// 删除单条播放历史（含持久化）
    func removeHistory(at offsets: IndexSet) {
        for index in offsets.sorted(by: >) {
            guard history.indices.contains(index) else { continue }
            history.remove(at: index)
        }
        if let data = try? JSONEncoder().encode(history) {
            defaults.set(data, forKey: historyKey)
        }
    }

    /// 清空播放历史（含持久化）
    func clearHistory() {
        history.removeAll()
        defaults.removeObject(forKey: historyKey)
    }

    /// 清空队列，仅保留当前歌曲
    func clearQueue() {
        guard !queue.isEmpty else { return }
        if let current = currentSong {
            queue = [current]
            currentIndex = 0
        } else {
            queue = []
            currentIndex = 0
        }
        buildPlayOrder()
        savePersistedPlaybackState()
    }

    // MARK: - 睡眠定时

    func startSleepTimer(minutes: Int) {
        stopSleepTimer()
        sleepTimerEndsAt = Date().addingTimeInterval(TimeInterval(minutes * 60))
        sleepTimerRemaining = minutes * 60
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, let end = self.sleepTimerEndsAt else { return }
            let remain = Int(end.timeIntervalSinceNow)
            self.sleepTimerRemaining = max(0, remain)
            if remain <= 0 {
                self.stopSleepTimer()
                self.pausePlayback()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        sleepTimer = timer
    }

    func stopSleepTimer() {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepTimerEndsAt = nil
        sleepTimerRemaining = 0
    }

    var sleepTimerFormatted: String? {
        guard sleepTimerRemaining > 0 else { return nil }
        return String(format: "%d:%02d", sleepTimerRemaining / 60, sleepTimerRemaining % 60)
    }

    func pauseForBilibiliVideo() {
        guard isPlaying || isBuffering else { return }
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        resolveWatchdogWorkItem?.cancel()
        resolveWatchdogWorkItem = nil
        webDAVLoadTask?.cancel()
        webDAVLoadTask = nil
        isBuffering = false
        bilibiliPlaybackAlternatives = []
        bilibiliRetryScheduled = false
        pausePlayback()
    }

    private func pausePlayback() {
        clearAudioRecoveryIntent()
        isPlaying = false
        appleAppPlayer?.pause()
        player?.pause()
        stopListeningSegment()
        stopAudioSessionWatchdog()
        updateNowPlaying()
    }

    // Read the AVPlayer clock on visible lyric frames; wall-clock extrapolation
    // would advance during buffering and ignore playback speed changes.
    @MainActor
    func currentPlaybackTime() -> Double {
        if let applePlayer = appleAppPlayer,
           appleAppPlayerSongKey == currentSong?.identityKey {
            let time = applePlayer.currentPlaybackTime
            return time.isFinite ? max(0, time) : progress
        }
        guard !isBuffering, let time = player?.currentTime().seconds, time.isFinite else { return progress }
        return max(0, time)
    }

    // Bridges can reject asynchronous queue additions after a new load/ownership change.
    var queueContextRevision: Int { loadGeneration }

    // MARK: - 播放顺序

    private func buildPlayOrder(avoiding removedID: Int? = nil) {
        switch playMode {
        case .shuffle:
            var indices = Array(queue.indices).filter { $0 != removedID }
            indices.shuffle()
            playOrder = indices
            orderPosition = 0
        default:
            playOrder = Array(queue.indices)
            orderPosition = currentIndex
        }
    }

    private func advance() {
        // 换到下一首后，上一首 Apple 应用内播放失败的标记作废，
        // 以后队列转回来还能再试 Apple 本身。
        appleAppPlayerBypassSongKey = nil
        resetCrossPlatformFallbackState()
        switch playMode {
        case .shuffle:
            guard !playOrder.isEmpty else { return }
            orderPosition = (orderPosition + 1) % playOrder.count
            currentIndex = playOrder[orderPosition]
        default:
            currentIndex = (currentIndex + 1) % queue.count
            orderPosition = currentIndex
        }
    }

    private func jumpToOrderPosition(_ index: Int) {
        appleAppPlayerBypassSongKey = nil
        resetCrossPlatformFallbackState()
        currentIndex = index
        if playMode == .shuffle {
            orderPosition = 0
            if let pos = playOrder.firstIndex(of: index) {
                orderPosition = pos
            }
        } else {
            orderPosition = index
        }
        loadCurrent()
    }

    // MARK: - 播放

    private func restartCurrent() {
        guard ensurePlaybackAllowed() else { return }
        seek(to: 0)
        if let applePlayer = appleAppPlayer,
           appleAppPlayerSongKey == currentSong?.identityKey {
            appleAppPlayerConfirmed = false
            appleAppPlayerStartedAt = Date()
            appleAppPlayerPausedSince = nil
            isBuffering = true
            applePlayer.play()
            startAppleAppPlayerTimer(generation: loadGeneration)
        } else {
            player?.playImmediately(atRate: Float(rate))
        }
        isPlaying = true
        startListeningSegment()
        updateNowPlaying()
    }

    // build82：Apple Music 歌用系统应用内播放器
    // （MPMusicPlayerController.applicationMusicPlayer）在
    // Zmusic 里直接播 Apple 本身。build78 跳到 Apple Music
    // App 被用户否掉；build79-81 跨平台匹配别家同名歌又慢，
    // 徽标还明说 QQ 标准版，用户反馈「转了半天来到 qq
    // 标准版了」「太卡了」。应用内播放器不跳出软件、不搜
    // 别家，音质是 Apple Music 本身的。只有拿不到 catalog
    // id、没授权、或 10 秒还没出声时，才落回原来的跨平台
    // 匹配兜底（不降音质那套不变）。
    static func isAppleMusicSong(_ song: Song) -> Bool {
        PluginPlatformRegistry.pluginSongItem(forKey: song.identityKey)?.platformID == "applemusic"
    }

    /// Apple 插件歌曲的 catalog id：条目 id 本身是数字，或从
    /// 条目带的 music.apple.com 链接里提取（build78 已验证
    /// 这条路能定位到歌，只是当时跳出了软件）。
    private static func appleMusicCatalogID(for song: Song) -> String? {
        guard let entry = PluginPlatformRegistry.pluginSongItem(forKey: song.identityKey),
              entry.platformID == "applemusic" else { return nil }
        for key in ["id", "catalogId", "catalogID", "storeId", "storeID",
                    "playbackStoreId", "playbackStoreID", "appleMusicId",
                    "appleMusicID", "trackId", "trackID"] {
            let raw = entry.item[key]?.string?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !raw.isEmpty, raw.allSatisfy(\.isNumber) { return raw }
        }
        for key in ["url", "link", "shareUrl", "webUrl", "href"] {
            guard let text = entry.item[key]?.string,
                  text.contains("music.apple.com") else { continue }
            if let range = text.range(of: #"i=(\d+)"#, options: .regularExpression) {
                return String(text[range].dropFirst(2))
            }
            let last = text.split(separator: "/").last.map(String.init) ?? ""
            let digits = last.prefix(while: \.isNumber)
            if !digits.isEmpty { return String(digits) }
        }
        return nil
    }

    private var isAppleAppPlayerActive: Bool {
        appleAppPlayer != nil
            && appleAppPlayerSongKey != nil
            && appleAppPlayerSongKey == currentSong?.identityKey
    }

    /// 停掉应用内播放器并清状态。切到非 Apple 歌、失败兜底、
    /// 后台封禁时都要停，不然 Apple 的声音会和 AVPlayer 叠。
    private func stopAppleAppPlayer() {
        appleAppPlayerTimer?.invalidate()
        appleAppPlayerTimer = nil
        if let applePlayer = appleAppPlayer {
            applePlayer.pause()
            applePlayer.stop()
        }
        appleAppPlayer = nil
        appleAppPlayerSongKey = nil
        appleAppPlayerCatalogID = nil
        appleAppPlayerStartedAt = nil
        appleAppPlayerConfirmed = false
        appleAppPlayerResumeAt = 0
        appleAppPlayerPausedSince = nil
    }

    private func startAppleAppPlayer(
        song: Song,
        catalogID: String,
        resumeAt: Double,
        autoplay: Bool,
        generation: Int
    ) {
        removeCurrentObservers()
        prepareForSystemPlayback()
        configureAudioSession()
        UIApplication.shared.beginReceivingRemoteControlEvents()
        appleAppPlayerSongKey = song.identityKey
        appleAppPlayerCatalogID = catalogID
        appleAppPlayerConfirmed = false
        appleAppPlayerResumeAt = resumeAt
        appleAppPlayerStartedAt = nil
        appleAppPlayerPausedSince = nil
        activeThirdPartyQuality = nil
        activeQQOfficialBR = nil
        activePlaybackSourceLabel = "Apple Music"
        isBuffering = autoplay
        isPlaying = autoplay
        loadFailed = false
        updateNowPlaying()
        BeansLogger.shared.log(
            "Apple 歌应用内播放：\(song.name)｜catalog=\(catalogID)",
            level: .info)
        // 先要媒体库授权（build78 已弹过一次，授权后这里直接过）。
        // 没授权就不硬等，立刻落回跨平台匹配并告诉用户原因。
        MPMediaLibrary.requestAuthorization { [weak self] status in
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      generation == self.loadGeneration,
                      self.currentSong?.identityKey == song.identityKey,
                      self.appleAppPlayerSongKey == song.identityKey else { return }
                guard status == .authorized else {
                    self.fallbackFromAppleAppPlayer(
                        song: song,
                        reason: "没有 Apple Music 授权",
                        toast: "没给 Apple Music 授权，先用别家同名歌播")
                    return
                }
                let applePlayer = MPMusicPlayerController.applicationMusicPlayer
                self.appleAppPlayer = applePlayer
                applePlayer.repeatMode = .none
                applePlayer.shuffleMode = .off
                applePlayer.currentPlaybackRate = Float(self.rate)
                applePlayer.setQueue(with: [catalogID])
                applePlayer.prepareToPlay { [weak self] error in
                    DispatchQueue.main.async { [weak self] in
                        guard let self,
                              generation == self.loadGeneration,
                              self.appleAppPlayerSongKey == song.identityKey else { return }
                        if let error {
                            BeansLogger.shared.log(
                                "Apple 应用内播放准备失败：\(song.name)｜\(error.localizedDescription)",
                                level: .warn)
                        }
                        if resumeAt > 0.5 {
                            applePlayer.currentPlaybackTime = resumeAt
                        }
                        if autoplay, self.isPlaying {
                            applePlayer.play()
                        }
                    }
                }
                if autoplay {
                    self.appleAppPlayerStartedAt = Date()
                    applePlayer.play()
                    self.startListeningSegment()
                    if self.lastCountedSongID != song.identityKey {
                        self.bumpPlayCount(song)
                        self.lastCountedSongID = song.identityKey
                    }
                }
                self.startAppleAppPlayerTimer(generation: generation)
                self.startAudioSessionWatchdogIfNeeded()
                self.updateNowPlaying()
                // 下一首照常预取（Apple 歌预取里会跳过），
                // 切歌不用现等取流。
                self.prefetchNextThirdPartyIfNeeded(
                    currentWasThirdParty: false, song: song)
            }
        }
    }

    private func startAppleAppPlayerTimer(generation: Int) {
        appleAppPlayerTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.handleAppleAppPlayerTick(generation: generation)
        }
        RunLoop.main.add(timer, forMode: .common)
        appleAppPlayerTimer = timer
    }

    private func handleAppleAppPlayerTick(generation: Int) {
        guard generation == loadGeneration,
              let applePlayer = appleAppPlayer,
              let song = currentSong,
              appleAppPlayerSongKey == song.identityKey else {
            appleAppPlayerTimer?.invalidate()
            appleAppPlayerTimer = nil
            return
        }
        let state = applePlayer.playbackState
        let time = applePlayer.currentPlaybackTime
        // 自然播完：队列只有一首，播完状态变 stopped。先判
        // 结束再更新进度，不然结束时 time 归零会把进度抹掉。
        if appleAppPlayerConfirmed, state == .stopped {
            handleAppleAppPlayerEnded()
            return
        }
        if let itemDuration = applePlayer.nowPlayingItem?.playbackDuration,
           itemDuration.isFinite, itemDuration > 0,
           abs(itemDuration - duration) > 0.25 {
            duration = itemDuration
        }
        if state == .playing {
            appleAppPlayerPausedSince = nil
            if !appleAppPlayerConfirmed {
                // nowPlayingItem 对得上 catalog id 才算真出声；
                // 对不上说明系统播的是别的队列，不能确认。
                let storeID = applePlayer.nowPlayingItem?.playbackStoreID
                if storeID == nil || storeID == appleAppPlayerCatalogID {
                    appleAppPlayerConfirmed = true
                    isBuffering = false
                    loadFailed = false
                    BeansLogger.shared.log(
                        "Apple 应用内播放已出声：\(song.name)",
                        level: .info)
                    updateNowPlaying()
                }
            }
            if !isPlaying {
                isPlaying = true
                startListeningSegment()
                updateNowPlaying()
            }
        } else if appleAppPlayerConfirmed,
                  state == .paused || state == .interrupted {
            // 耳机拔掉/来电等系统暂停：等 2 秒再同步 UI，
            // 中途缓冲的短暂 paused 不误报成用户暂停。
            if appleAppPlayerPausedSince == nil {
                appleAppPlayerPausedSince = Date()
            } else if isPlaying,
                      Date().timeIntervalSince(appleAppPlayerPausedSince!) >= 2 {
                isPlaying = false
                isBuffering = false
                stopListeningSegment()
                resetListeningProgress()
                updateNowPlaying()
            }
        }
        // 还没出声就等太久：别让用户干转圈，落回跨平台匹配。
        // 用户自己暂停了（isPlaying=false）不算失败。
        if !appleAppPlayerConfirmed, isPlaying,
           let startedAt = appleAppPlayerStartedAt,
           Date().timeIntervalSince(startedAt) >= 10 {
            fallbackFromAppleAppPlayer(
                song: song,
                reason: "10 秒还没出声",
                toast: "Apple Music 这首没播起来，换别家同名歌")
            return
        }
        guard time.isFinite, time >= 0 else { return }
        // 续播位置还没生效时 time 是 0，别把进度打回开头。
        if !appleAppPlayerConfirmed, appleAppPlayerResumeAt > 0.5,
           time < appleAppPlayerResumeAt - 1 {
            return
        }
        if abs(time - progress) >= 0.18 || state == .playing {
            progress = time
            lyricProgress = time
            refreshLockLyric(at: time)
            if abs(time - lastPersistedProgress) >= 5.0 {
                lastPersistedProgress = time
                savePersistedPlaybackState()
            }
        }
    }

    private func handleAppleAppPlayerEnded() {
        appleAppPlayerTimer?.invalidate()
        appleAppPlayerTimer = nil
        appleAppPlayerConfirmed = false
        appleAppPlayerPausedSince = nil
        if stopAfterCurrentSong {
            stopAfterCurrentSong = false
            pausePlayback()
        } else if playMode == .repeatOne {
            restartCurrent()
        } else if playMode == .sequential,
                  currentIndex >= queue.count - 1 {
            isPlaying = false
            isBuffering = false
            progress = duration
            lyricProgress = duration
            stopListeningSegment()
            stopAudioSessionWatchdog()
            updateNowPlaying()
        } else {
            advance()
            loadCurrent()
        }
    }

    /// 应用内播放这首失败：标记本首不再试 Apple，直接重进
    /// loadCurrent 走原来的跨平台匹配（最高音质优先不变）。
    private func fallbackFromAppleAppPlayer(
        song: Song,
        reason: String,
        toast: String
    ) {
        guard currentSong?.identityKey == song.identityKey else { return }
        BeansLogger.shared.log(
            "Apple 应用内播放失败，落回跨平台匹配：\(song.name)｜\(reason)",
            level: .warn)
        let resume = progress
        appleAppPlayerBypassSongKey = song.identityKey
        stopAppleAppPlayer()
        Task { @MainActor in
            ToastCenter.shared.show(toast, duration: 2)
        }
        loadCurrent(resumeAt: resume)
    }

    private func loadCurrent(
        resumeAt: Double? = nil,
        forceKugouStandard: Bool = false,
        autoplay: Bool = true,
        streamSong: Song? = nil
    ) {
        guard ensurePlaybackAllowed() else { return }
        guard let displaySong = currentSong else { return }
        // build80：song 是实际取流的歌（后台候选或原曲本身），
        // displaySong 是队列原曲，显示/历史/持久化都用它。
        let song = streamSong ?? displaySong
        activeStreamSong = streamSong
        // build66：先取消上一首的取流任务再开新解析，旧请求不再
        // 占用插件串行队列和网络，切到哪首就只解析哪首。
        loadTask?.cancel()
        loadTask = nil
        webDAVLoadTask?.cancel()
        webDAVLoadTask = nil
        audioRecoveryWorkItem?.cancel()
        audioRecoveryWorkItem = nil
        stopAudioSessionWatchdog()
        clearAudioRecoveryIntent()
        loadGeneration += 1
        let generation = loadGeneration
        bilibiliPlaybackAlternatives = []
        bilibiliRetryScheduled = false
        thirdPartyRetryExcludedHostsBySong.removeValue(forKey: song.identityKey)
        attemptedThirdPartyQualitiesBySong.removeValue(forKey: song.identityKey)
        attemptedQQOfficialBRsBySong.removeValue(forKey: song.identityKey)
        if !forceKugouStandard {
            // 每次重新点播都允许再降级一次；否则同一首歌第二次播时
            // 高音质地址打不开就直接失败、再也不试标准音质。
            kugouStandardFallbackSongKey = nil
        }
        activeThirdPartyQuality = nil
        activeQQOfficialBR = nil
        activePlaybackSourceLabel = nil
        playbackRecoveryInFlightSongKey = nil
        finalizedFailureSongKey = nil
        failureAutoSkipWorkItem?.cancel()
        failureAutoSkipWorkItem = nil
        playbackStallWorkItem?.cancel()
        playbackStallWorkItem = nil
        playbackLoadWatchdogWorkItem?.cancel()
        playbackLoadWatchdogWorkItem = nil
        thirdPartyPrefetchTask?.cancel()
        thirdPartyPrefetchTask = nil
        // build77：切歌时也停掉旧的插件预取轮次，别让过时预取
        // 继续占插件队列、拖慢当前这首取流。
        pluginPrefetchTask?.cancel()
        pluginPrefetchTask = nil
        qqThirdPartyFallbackSongKey = nil
        stopListeningSegment()
        flushListeningDuration()
        resetListeningProgress()
        let initialProgress = max(0, min(resumeAt ?? 0, max(displaySong.duration, 0)))
        resolveWatchdogWorkItem?.cancel()
        resolveWatchdogWorkItem = nil
        // 切歌时同时解除旧 item，避免旧音频在新播放器建立期间残留输出。
        // build82：上一首如果是 Apple 应用内播放，也一并停掉，
        // 不能和新歌的 AVPlayer 叠着出声。
        stopAppleAppPlayer()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        webDAVAudioLease = nil
        duration = displaySong.duration
        progress = initialProgress
        lyricProgress = initialProgress
        isPlaying = false
        isBuffering = true
        loadFailed = false
        loadStartedAt = Date()
        // build82：Apple Music 歌先走应用内播放器播 Apple
        // 本身，不进下面的跨平台匹配。后台候选（streamSong
        // 非 nil）是匹配兜底的结果，不走这里；本首刚失败过
        // （bypass 标记）也不再试，直接匹配别家。
        if streamSong == nil,
           appleAppPlayerBypassSongKey != displaySong.identityKey,
           Self.isAppleMusicSong(displaySong),
           let catalogID = Self.appleMusicCatalogID(for: displaySong) {
            pushHistory(displaySong)
            savePersistedPlaybackState()
            startAppleAppPlayer(
                song: displaySong,
                catalogID: catalogID,
                resumeAt: initialProgress,
                autoplay: autoplay,
                generation: generation)
            return
        }
        if song.source != .webdav {
            // 看门狗按队列原曲身份守候选取流，候选身份与显示不一致
            // 时也不能失效（build80 候选播不了长时间转圈的根因之一）。
            scheduleResolveWatchdog(generation: generation, songKey: displaySong.identityKey, seconds: streamSong == nil ? 20 : 9)
        }
        pushHistory(displaySong)
        savePersistedPlaybackState()
        if song.source == .webdav {
            webDAVLoadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    guard let track = song.webDAVTrack else { throw WebDAVError.missingConnection }
                    let client = try WebDAVStore.shared.client(for: track)
                    let lease = try await WebDAVAudioCache.shared.file(for: track, client: client)
                    try Task.checkCancellation()
                    guard generation == self.loadGeneration else { return }
                    self.webDAVAudioLease = lease
                    self.setupPlayer(url: lease.url, resumeAt: initialProgress, autoplay: autoplay)
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled, generation == self.loadGeneration else { return }
                    self.isBuffering = false
                    self.loadFailed = true
                    self.finishUnrecoverablePlaybackFailure(song: song, reason: error.localizedDescription)
                }
            }
            return
        }
        loadTask = Task {
            // build75：Apple Music 等负 id 歌本平台没有可直放的流，
            // 此前先串行走网易云匹配取流、失败再整轮跨平台搜，
            // 两轮叠加经常超过看门狗、用户看到的就是播不了。
            // 现在点开直接全平台并行匹配（网易云也在内），
            // 候选队列逐个试，最高音质优先不降音质。
            // build82：Apple Music 正常走上面的应用内播放器，
            // 走到这里说明拿不到 catalog id 或应用内播放刚
            // 失败过，这时才并行匹配别家同名歌兜底。插件
            // getAudioSource 对 Apple 没用（清单没声明播放
            // 能力、FairPlay），不要再让它先等插件超时。
            if streamSong == nil, song.id < 0, song.source != .bilibili, song.source != .webdav {
                let started = await MainActor.run { () -> Bool in
                    guard generation == self.loadGeneration,
                          self.currentSong?.identityKey == displaySong.identityKey,
                          self.crossPlatformFallbackPendingCandidates.isEmpty,
                          self.crossPlatformFallbackInFlightSongKey == nil else { return false }
                    return self.attemptCrossPlatformFallbackIfNeeded(
                        for: song, reason: "插件平台歌曲跨平台匹配")
                }
                if started { return }
            }
            var urlString: String?
            var bilibiliURLs: [URL] = []
            var bilibiliErrorMessage: String?
            var resolvedThirdParty: UnblockService.Resolved?
            var qqOfficialBR: String?
            var attemptedQQOfficialBRs: [String] = []
            let sourcePreference = PlaybackSourcePreference.current
            // 只用官方时不触发第三方解析；只用第三方时完全跳过官方地址请求。
            let enableUnblock = externalSourcesEnabled && sourcePreference != .official
            let strictUnlock = shouldLockOfficialOnly(song)
            let quality = (forceKugouStandard && song.source == .kugou) ? .standard : NetworkAudioQuality.officialPreferred
            let thirdPartyQuality = NetworkAudioQuality.thirdPartyPreferred
            // build81：后台候选只试一轮，失败立刻换下一个候选；
            // 此前同一候选整链重试 3 遍，是转半天的主因之一。
            for attempt in 0..<(streamSong == nil ? 3 : 1) {
                let attemptStartedAt = Date()
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    if Task.isCancelled { return }
                }
                urlString = nil
                resolvedThirdParty = nil
                qqOfficialBR = nil
                attemptedQQOfficialBRs = []
                guard generation == self.loadGeneration else { return }
                if PluginPlatformRegistry.pluginSongItem(forKey: song.identityKey) != nil,
                   let pluginURL = await PluginPlatformRegistry.shared.pluginPlaybackURL(for: song) {
                    // build48 全插件：插件歌曲先走插件 getAudioSource 取流。
                    urlString = pluginURL.absoluteString
                } else if song.source == .bilibili {
                    do {
                        bilibiliURLs = try await BilibiliAPI.shared.playbackURLs(for: song, quality: quality)
                        urlString = bilibiliURLs.first?.absoluteString
                    } catch is CancellationError { return }
                    catch {
                        bilibiliErrorMessage = error.localizedDescription
                        BeansLogger.shared.log("B站播放解析失败：\(song.bilibiliID ?? "unknown")｜\(error.localizedDescription)", level: .warn)
                    }
                } else if song.id < 0 {
                    // Apple Music 等插件平台占位负 id：不管音源偏好如何，
                    // 都先匹配网易云同名歌再播（build44，用户反馈
                    // build42 applemusic 还是播放不了）。
                    (urlString, resolvedThirdParty) = await neteaseResolve(
                        song: song,
                        quality: quality,
                        thirdPartyQuality: thirdPartyQuality,
                        enableUnblock: true,
                        strict: strictUnlock
                    )
                } else if sourcePreference == .thirdParty {
                    resolvedThirdParty = await resolveThirdParty(
                        song: song,
                        quality: thirdPartyQuality,
                        strict: strictUnlock
                    )
                    if resolvedThirdParty == nil, song.source == .qishui {
                        // 汽水第三方音源拿不到时回退汽水官方流（仍是
                        // Master 优先），不要直接判定无法播放。
                        urlString = (try? await QishuiAPI.shared.playbackURL(for: song))?.absoluteString
                    }
                } else if song.source == .kugou {
                    // build43（用户 2026-12-20「要」Soda 解析）：Soda 酷狗线
                    // 与官方并行跑，官方拿到最高档优先用官方；官方拿不到
                    // 直接用已在跑的 Soda 线，不再先等第三方音源慢慢超时。
                    let sodaTask: Task<String?, Never>? = song.kugouHash.flatMap { hash in
                        hash.isEmpty ? nil : Task { await PublicMasterLines.kugouLosslessURL(hash: hash) }
                    }
                    urlString = try? await KugouMusicAPI.shared.songURL(song: song, quality: quality)
                    if urlString == nil, let sodaTask {
                        urlString = await sodaTask.value
                    } else {
                        sodaTask?.cancel()
                    }
                    if urlString == nil {
                        resolvedThirdParty = await kugouFallback(
                            song: song,
                            thirdPartyQuality: thirdPartyQuality,
                            enableUnblock: enableUnblock
                        )
                    }
                } else if song.source == .qq, let mid = song.qqMid {
                    // build34：官方登录态 vkey 与 QQ 公开线(RS01 母带档)并行探测。
                    // 官方 RS01 优先；官方只拿到低档时用公开线母带，不降音质。
                    let officialTask = Task {
                        try? await QQMusicAPI.shared.songURLResult(
                            songmid: mid,
                            mediaMid: song.qqMediaMid,
                            quality: quality
                        )
                    }
                    let publicTask = Task {
                        await PublicMasterLines.qqMasterURL(
                            songmid: mid,
                            numericID: song.id
                        )
                    }
                    let officialResult = await officialTask.value
                    // build68：官方已拿到 RS01 母带就直接播，不再等
                    // 公开线回来（此前每切一首 QQ 都要等两条线里慢的
                    // 那条，公开线超时能拖十几秒）。官方没到母带才等
                    // 公开线兜母带，不降音质。
                    let publicMaster: String?
                    if officialResult?.br == "RS01" {
                        publicTask.cancel()
                        publicMaster = nil
                    } else {
                        publicMaster = await publicTask.value
                    }
                    if officialResult?.br == "RS01" || publicMaster == nil {
                        urlString = officialResult?.url
                        qqOfficialBR = officialResult?.br
                    } else {
                        urlString = publicMaster
                        qqOfficialBR = "RS01"
                        BeansLogger.shared.log("QQ 用公开线母带（官方档=\(officialResult?.br ?? "无")）", level: .info)
                    }
                    attemptedQQOfficialBRs = officialResult?.attemptedBRs ?? []
                    // build81：跨平台候选（Apple 等）QQ 只拿到标准档
                    // (M500/C400) 不许直接播——用户截图就是转半天落到
                    // QQ 标准版。先走 QQ 插件通道（插件里是 VIP 登录
                    // 态，原生凭证没被 vkey 识别时高档全被拒、只剩
                    // 免费标准档），插件也拿不到再走第三方解析，
                    // 还不行就换下一个候选，不降音质。
                    if streamSong != nil, quality != .standard,
                       let br = qqOfficialBR, br != "RS01", br != "F000", br != "M800" {
                        BeansLogger.shared.log("QQ 候选只拿到标准档 \(br)，不播，改走插件/解析：\(song.name)", level: .warn)
                        urlString = nil
                        qqOfficialBR = nil
                        PluginPlatformRegistry.storePluginSongItem(
                            (platformID: "qq", item: .object([
                                "id": .string(mid),
                                "title": .string(song.name),
                                "artists": .array([.object(["name": .string(song.artists)])]),
                                "album": .object(["name": .string(song.album)]),
                                "durationMs": .number(song.duration * 1000),
                                "mediaMid": .string(song.qqMediaMid ?? mid),
                            ])),
                            forKey: song.identityKey)
                        if let pluginURL = await PluginPlatformRegistry.shared.pluginPlaybackURL(for: song) {
                            urlString = pluginURL.absoluteString
                        }
                    }
                    if urlString == nil {
                        (urlString, resolvedThirdParty) = await qqFallback(
                            song: song,
                            quality: quality,
                            thirdPartyQuality: thirdPartyQuality,
                            enableUnblock: enableUnblock,
                            strict: strictUnlock
                        )
                    }
                } else if song.source == .netease {
                    (urlString, resolvedThirdParty) = await neteaseResolve(
                        song: song,
                        quality: quality,
                        thirdPartyQuality: thirdPartyQuality,
                        enableUnblock: enableUnblock,
                        strict: strictUnlock,
                        rejectStandard: streamSong != nil
                    )
                } else if song.source == .qishui {
                    // build43：Soda seo 线与汽水官方并行预跑，官方/音源都
                    // 拿不到时直接用现成结果，不再串行多等一轮。
                    let seoTask: Task<String?, Never>? = song.qishuiID.flatMap { trackID in
                        trackID.isEmpty ? nil : Task { await PublicMasterLines.qishuiSeoURL(trackID: trackID) }
                    }
                    do {
                        urlString = (try await QishuiAPI.shared.playbackURL(for: song))?.absoluteString
                    } catch {
                        BeansLogger.shared.log("汽水官方取流失败：\(song.name)｜\(error.localizedDescription)", level: .warn)
                    }
                    if urlString == nil, enableUnblock {
                        resolvedThirdParty = await resolveThirdParty(
                            song: song,
                            quality: thirdPartyQuality,
                            strict: strictUnlock
                        )
                    }
                    if urlString == nil, resolvedThirdParty == nil, let seoTask {
                        urlString = await seoTask.value
                    } else {
                        seoTask?.cancel()
                    }
                } else if song.source == .bodian {
                    do {
                        urlString = (try await BodianMusicAPI.shared.playbackURL(for: song, quality: quality))?.absoluteString
                    } catch {
                        BeansLogger.shared.log("波点官方取流失败：\(song.name)｜\(error.localizedDescription)", level: .warn)
                    }
                    if urlString == nil, enableUnblock {
                        resolvedThirdParty = await resolveThirdParty(
                            song: song,
                            quality: thirdPartyQuality,
                            strict: strictUnlock
                        )
                    }
                } else if song.source == .kuwo || song.source == .migu {
                    // build43（用户 2026-12-20「要」Soda 解析）：Soda 酷我
                    // 解析线 / 咪咕官方线排到第三方音源前面，先拿到先播，
                    // 不再等音源超时才轮到它；拿不到再走音源。
                    if song.source == .kuwo {
                        urlString = await PublicMasterLines.kuwoLosslessURL(id: song.id)
                    } else if let copyrightID = song.miguCopyrightId, !copyrightID.isEmpty {
                        urlString = await PublicMasterLines.miguURL(
                            copyrightID: copyrightID,
                            contentID: nil
                        )
                    }
                    if urlString == nil, enableUnblock {
                        resolvedThirdParty = await resolveThirdParty(
                            song: song,
                            quality: thirdPartyQuality,
                            strict: strictUnlock
                        )
                    }
                    if urlString == nil, resolvedThirdParty == nil,
                       let matched = await matchNetEaseSong(
                           name: song.name,
                           artists: song.artists,
                           durationMS: Int(song.duration * 1000),
                           strict: strictUnlock
                       ) {
                        // 最后兜底：网易云同名歌官方最高音质播，
                        // 不再重试三遍干等。
                        BeansLogger.shared.log(
                            "酷我/咪咕取流失败，匹配网易云同名歌：\(song.name) -> \(matched.id)",
                            level: .info)
                        (urlString, resolvedThirdParty) = await neteaseResolve(
                            song: matched,
                            quality: quality,
                            thirdPartyQuality: thirdPartyQuality,
                            enableUnblock: enableUnblock,
                            strict: strictUnlock
                        )
                    }
                } else {
                    resolvedThirdParty = await resolveThirdParty(
                        song: song,
                        quality: thirdPartyQuality,
                        strict: strictUnlock
                    )
                }
                if Task.isCancelled { return }
                if urlString == nil, resolvedThirdParty == nil,
                   streamSong == nil,
                   song.source != .netease, song.source != .bilibili,
                   song.source != .webdav,
                   let matched = await matchNetEaseSong(
                       name: song.name,
                       artists: song.artists,
                       durationMS: Int(song.duration * 1000),
                       strict: strictUnlock
                   ) {
                    // 全平台最后兜底（2026-12-20 用户反馈部分播放不了）：
                    // 本平台官方最高音质和音源都拿不到时，匹配网易云
                    // 同名歌官方播，总比直接播放失败强。
                    BeansLogger.shared.log(
                        "本平台取流失败，匹配网易云同名歌：\(song.name)（\(song.source)）-> \(matched.id)",
                        level: .info)
                    (urlString, resolvedThirdParty) = await neteaseResolve(
                        song: matched,
                        quality: quality,
                        thirdPartyQuality: thirdPartyQuality,
                        enableUnblock: enableUnblock,
                        strict: strictUnlock
                    )
                }
                if urlString != nil || resolvedThirdParty != nil { break }
                if Task.isCancelled { return }
                // build66：一整轮取流已经等了很久还没拿到地址，
                // 说明各条线都在超时，再原样重复两遍只会卡几分钟。
                // 快速失败（多半是瞬时网络问题）才重试，慢失败
                // 直接走失败收尾自动切下一首，不降音质。
                if Date().timeIntervalSince(attemptStartedAt) > 12 { break }
            }
            // build81：候选解析只拿到 128k 也不播，换下一个候选。
            if streamSong != nil, let resolved = resolvedThirdParty,
               resolved.quality == .kb128, thirdPartyQuality != .kb128 {
                BeansLogger.shared.log("候选解析只拿到 128k，不播换下一家：\(song.name)", level: .warn)
                resolvedThirdParty = nil
            }
            if let resolved = resolvedThirdParty {
                let notice = self.thirdPartyVIPNotice(for: song, sourceTitle: resolved.sourceTitle)
                await MainActor.run {
                    guard generation == self.loadGeneration else { return }
                    self.setupPlayer(
                        url: resolved.url,
                        thirdPartyVIPNotice: notice,
                        resumeAt: initialProgress,
                        autoplay: autoplay,
                        isThirdParty: true,
                        thirdPartyQuality: resolved.quality
                    )
                    self.prefetchNextThirdPartyIfNeeded(currentWasThirdParty: true)
                }
                return
            }
            guard let urlString, let url = URL(string: urlString) else {
                await MainActor.run {
                    guard generation == self.loadGeneration else { return }
                    self.isBuffering = false
                    self.loadFailed = true
                    let reason = bilibiliErrorMessage ?? "解析播放地址失败"
                    let failureMessage = beansLocalized(
                        "播放失败：\(self.playbackFailureMessage(for: song, reason: reason))",
                        "Playback failed: \(self.playbackFailureMessage(for: song, reason: reason, english: true))"
                    )
                    self.finishUnrecoverablePlaybackFailure(
                        song: song,
                        reason: reason,
                        message: failureMessage
                    )
                }
                return
            }
            await MainActor.run {
                guard generation == self.loadGeneration else { return }
                self.bilibiliPlaybackAlternatives = Array(bilibiliURLs.dropFirst())
                self.setupPlayer(
                    url: url,
                    resumeAt: initialProgress,
                    autoplay: autoplay,
                    qqOfficialBR: qqOfficialBR,
                    attemptedQQOfficialBRs: attemptedQQOfficialBRs
                )
                self.prefetchNextThirdPartyIfNeeded(currentWasThirdParty: false, song: song)
            }
        }
    }

    /// build57 提速：不再只在第三方/VIP 时预取——每首歌开播后就提前
    /// 解析接下来两首（结果进 UnblockService 短缓存）并预拉封面，
    /// 切歌时直接命中缓存，向 Coda 一点就开靠。不改队列和播放器状态。
    private func prefetchNextThirdPartyIfNeeded(currentWasThirdParty: Bool, song: Song? = nil) {
        guard playMode != .repeatOne else { return }
        let upcoming = Array(upcomingQueue.prefix(2).map(\.song))
        guard !upcoming.isEmpty else { return }
        Task { @MainActor in CoverImagePrefetcher.shared.prefetch(songs: upcoming) }
        // build68：预取接下来两首的插件播放地址进缓存，切歌直接
        // 命中不用现等 getAudioSource。不随 loadCurrent 取消——
        // 切到下一首后给再下一首的预取继续跑；新一轮预取替换旧轮，
        // 同一首歌在途合并不会重复调插件。
        pluginPrefetchTask?.cancel()
        pluginPrefetchTask = Task { [weak self] in
            // build77：只预取紧接着的下一首。此前连预取两首，
            // 第二首的取流占着插件队列，用户切歌时当前首反而排队。
            for nextSong in upcoming.prefix(1) {
                if Task.isCancelled { return }
                guard self != nil else { return }
                // Apple 歌走应用内播放器，不靠插件取流；
                // 预取它的插件地址纯占队列、拖慢当前首，跳过。
                if Self.isAppleMusicSong(nextSong) { continue }
                _ = await PluginPlatformRegistry.shared.pluginPlaybackURL(for: nextSong)
            }
        }
        // build77：当前歌是官方/插件流时不再预取第三方解析。
        // 此前每首开播都跑一轮音源解析抢带宽和 CPU，切歌和
        // 缓冲都被拖慢；真需要兜底时再现解析。
        guard currentWasThirdParty, externalSourcesEnabled else { return }

        thirdPartyPrefetchTask?.cancel()
        let quality = NetworkAudioQuality.thirdPartyPreferred
        thirdPartyPrefetchTask = Task { [weak self] in
            guard let self else { return }
            for nextSong in upcoming {
                if Task.isCancelled { return }
                _ = await self.resolveThirdParty(song: nextSong, quality: quality, strict: false)
            }
        }
    }

    private var nextSongForPrefetch: Song? {
        guard !queue.isEmpty else { return nil }
        let nextIndex: Int
        if playMode == .shuffle, !playOrder.isEmpty {
            nextIndex = playOrder[(orderPosition + 1) % playOrder.count]
        } else {
            nextIndex = (currentIndex + 1) % queue.count
        }
        guard queue.indices.contains(nextIndex), nextIndex != currentIndex else { return nil }
        return queue[nextIndex]
    }

    /// 网易云播放地址解析：按设置音质取 URL，VIP/灰色歌曲交给第三方解锁。
    private func neteaseResolve(
        song: Song,
        quality: BeansAudioQuality,
        thirdPartyQuality: ThirdPartyAudioQuality = .current,
        enableUnblock: Bool,
        strict: Bool = false,
        rejectStandard: Bool = false
    ) async -> (String?, UnblockService.Resolved?) {
        if Task.isCancelled { return (nil, nil) }
        // Apple Music 等插件平台的歌 id 是负数占位（DRM 不能直放）：
        // 先在网易云按歌名+歌手+时长匹配同一首，再走官方最高音质播。
        // 此前只靠第三方音源兜底，没启用音源时必然播放失败
        // （2026-12-20 用户反馈 applemusic 播放不了）。
        if song.id < 0 {
            // 候选逐个试：第一首匹配上但取不到流（试听/灰色）时
            // 继续试下一首，不要一首失败就整首播放失败。
            let candidates = await matchNetEaseSongs(
                name: song.name,
                artists: song.artists,
                durationMS: Int(song.duration * 1000),
                strict: strict
            )
            // build71：候选并行取流、先成功先播。此前逐个串行试，
            // 每首都要等官方逐档+解析线+音源，整条链经常超过
            // 20 秒取流看门狗被取消，Apple 歌就播不出来。每首
            // 候选内部仍是最高档优先，不降音质。
            let matchedCandidates = Array(candidates.prefix(4))
            for matched in matchedCandidates {
                BeansLogger.shared.log(
                    "插件平台歌曲匹配网易云：\(song.name) -> \(matched.name)（\(matched.id)）",
                    level: .info)
            }
            let parallelResult: (String?, UnblockService.Resolved?)? =
                await withTaskGroup(
                    of: (String?, UnblockService.Resolved?)?.self
                ) { group in
                    for matched in matchedCandidates {
                        group.addTask { [weak self] in
                            guard let self else { return nil }
                            let result = await self.neteaseResolve(
                                song: matched,
                                quality: quality,
                                thirdPartyQuality: thirdPartyQuality,
                                enableUnblock: enableUnblock,
                                strict: strict
                            )
                            return (result.0 != nil || result.1 != nil) ? result : nil
                        }
                    }
                    for await value in group {
                        if let value {
                            group.cancelAll()
                            return value
                        }
                    }
                    return nil
                }
            if let parallelResult { return parallelResult }
            BeansLogger.shared.log(
                "插件平台歌曲网易云候选都取不到流：\(song.name) / \(song.artists) 候选\(candidates.count)首",
                level: .warn)
            // 插件歌本平台没有可直放的流，音源兜底不能再被
            // enableUnblock 挡住，否则必然播放失败。
            let resolved = await UnblockService.resolve(
                name: song.name,
                artists: song.artists,
                neteaseID: candidates.first?.id ?? 0,
                songSource: .netease,
                quality: thirdPartyQuality,
                strict: strict
            )
            return (nil, resolved)
        }
        var urlString: String?
        var resolved: UnblockService.Resolved?
        // build34：jymaster 解析线与官方逐档并行探测，母带优先不降音质。
        let parserTask = Task { await PublicMasterLines.neteaseMasterURL(id: song.id) }
        var hitTier: BeansAudioQuality?
        // 逐档降级：Master 拿不到就试 Hi-Res/无损/极高……直到标准，
        // 不能只跳标准一档（标准也可能无地址而中间档有）。
        for tier in quality.fallbackChain {
            // build81：跨平台候选不接受标准档，宁可换下一家。
            if rejectStandard, tier == .standard, quality != .standard { continue }
            let infos = try? await NetEaseAPI.shared.songURLInfo(ids: [song.id], level: tier.level)
            guard let info = infos?[song.id] else { continue }
            if info.freeTrial == true {
                // 试听是会员限制，降到任何档位都还是试听，直接交第三方解锁。
                break
            }
            if let u = info.url, !u.isEmpty {
                urlString = u
                hitTier = tier
                break
            }
        }
        // build68：官方已拿到可用档时，jymaster 解析线最多再等
        // 3 秒；解析线慢/挂掉不再把切歌拖到它超时。母带优先不变，
        // 3 秒内回来的解析线母带照样顶掉官方低档。
        let parserMaster: String? = hitTier == .master ? nil : await withTaskGroup(of: String?.self) { group in
            group.addTask { await parserTask.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                return nil
            }
            var found: String?
            for await value in group {
                found = value
                group.cancelAll()
                break
            }
            return found
        }
        if hitTier != .master, let parserMaster {
            BeansLogger.shared.log("网易用解析线 jymaster（官方档=\(hitTier?.rawValue ?? "无")）", level: .info)
            urlString = parserMaster
        } else {
            parserTask.cancel()
        }
        if urlString == nil, enableUnblock {
            resolved = await UnblockService.resolve(
                name: song.name,
                artists: song.artists,
                neteaseID: song.id,
                songSource: .netease,
                quality: thirdPartyQuality,
                strict: strict
            )
        }
        return (urlString, resolved)
    }

    /// QQ 歌曲兜底：官方失败后只走 QQ 第三方接口，不跨平台匹配同名歌曲。
    private func qqFallback(
        song: Song,
        quality _: BeansAudioQuality,
        thirdPartyQuality: ThirdPartyAudioQuality = .current,
        enableUnblock: Bool,
        strict: Bool = false,
        excludedHosts: Set<String> = []
    ) async -> (String?, UnblockService.Resolved?) {
        if Task.isCancelled { return (nil, nil) }
        guard enableUnblock else {
            return (nil, nil)
        }
        let resolved = await UnblockService.resolve(
            name: song.name,
            artists: song.artists,
            // QQ 专属音源要求传数字 songId；mid 仅作为兼容接口的后备参数。
            neteaseID: song.id,
            songSource: .qq,
            qqMid: song.qqMid,
            qqMediaMid: song.qqMediaMid,
            quality: thirdPartyQuality,
            strict: strict,
            excludedHosts: excludedHosts
        )
        return (nil, resolved)
    }

    /// 酷狗兜底：官方播放失败后使用内置音源作为备选。
    private func kugouFallback(
        song: Song,
        thirdPartyQuality: ThirdPartyAudioQuality = .current,
        enableUnblock: Bool
    ) async -> UnblockService.Resolved? {
        if Task.isCancelled { return nil }
        guard enableUnblock else { return nil }
        let kugouID = song.kugouHash ?? song.kugouAlbumAudioId ?? ""
        if !kugouID.isEmpty {
            let resolved = await UnblockService.resolve(
                name: song.name,
                artists: song.artists,
                neteaseID: 0,
                songSource: .kugou,
                kugouID: kugouID,
                quality: thirdPartyQuality
            )
            if let resolved {
                return resolved
            }
        }

        let strict = shouldLockOfficialOnly(song)
        if let matched = await matchNetEaseSong(
            name: song.name,
            artists: song.artists,
            durationMS: Int(song.duration * 1000),
            strict: strict
        ) {
            let resolved = await UnblockService.resolve(
                name: matched.name,
                artists: matched.artists,
                neteaseID: matched.id,
                songSource: .netease,
                quality: thirdPartyQuality,
                strict: strict
            )
            return resolved
        }

        return nil
    }

    /// 不再按歌手硬拦截跨平台兜底，避免 QQ 官方失败后把可播的网易云链路一并阻断。
    private func shouldLockOfficialOnly(_ song: Song) -> Bool {
        false
    }

    /// 在网易云按 歌名+歌手 匹配同名歌曲（QQ vkey 失败时的免费播放兜底）
    private func matchNetEaseSong(name: String, artists: String, durationMS: Int, strict: Bool = false) async -> Song? {
        await matchNetEaseSongs(name: name, artists: artists, durationMS: durationMS, strict: strict).first
    }

    /// 匹配候选列表（按可信度排序）。build44 放宽：插件歌时长可能
    /// 缺失（0）或与网易云版本差几十秒，旧版只认时长接近会整批
    /// 匹配不到（用户反馈 applemusic 还是播放不了）；现在歌名
    /// 规范化相等 + 歌手对上即可，时长只作排序参考。
    private func matchNetEaseSongs(name: String, artists: String, durationMS: Int, strict: Bool = false) async -> [Song] {
        if Task.isCancelled { return [] }
        func normalized(_ text: String) -> String {
            var t = text.lowercased()
            for suffix in ["（", "(", "[", "【"] {
                if let range = t.range(of: suffix) { t = String(t[..<range.lowerBound]) }
            }
            return t.filter { $0.isLetter || $0.isNumber }
        }
        let targetName = normalized(name)
        guard !targetName.isEmpty else { return [] }
        var results: [Song] = []
        // build70：搜索词去掉（DJ钓鱼佬版）这类版本后缀，别家平台按
        // 原名才搜得到；带后缀搜常常整批为空，兜底等于没兜。
        var strippedName = name
        for suffix in ["（", "(", "[", "【"] {
            if let range = strippedName.range(of: suffix) {
                strippedName = String(strippedName[..<range.lowerBound])
            }
        }
        strippedName = strippedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let searchName = strippedName.isEmpty ? name : strippedName
        // build71：只带第一位歌手搜，斜杠双歌手（如陈绮贞 / 卢广仲）
        // 搜网易云常常整批为空。
        let firstArtist = artists
            .components(separatedBy: CharacterSet(charactersIn: "/&、,，;；"))
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let keyword = ([searchName, firstArtist].filter { !$0.isEmpty }).joined(separator: " ")
        if !keyword.isEmpty,
           let found = try? await NetEaseAPI.shared.search(keyword: keyword, limit: 20) {
            results = found
        }
        if results.isEmpty,
           let found = try? await NetEaseAPI.shared.search(keyword: searchName, limit: 20) {
            results = found
        }
        guard !results.isEmpty else { return [] }
        let target = Double(durationMS) / 1000.0
        let artistTokens = artists.lowercased()
            .split(whereSeparator: { $0 == " " || $0 == "/" || $0 == "&" || $0 == "," || $0 == "、" })
            .map(String.init)
            .filter { !$0.isEmpty }
        func score(_ song: Song) -> Int? {
            let songName = normalized(song.name)
            var value = 0
            if songName == targetName {
                value += 100
            } else if songName.contains(targetName) || targetName.contains(songName) {
                value += 40
            } else {
                return nil
            }
            let songArtists = song.artists.lowercased()
            let artistOK = artistTokens.contains { songArtists.contains($0) }
                || (songArtists.contains("周杰伦") && artists.lowercased().contains("jay chou"))
            if artistOK {
                value += 50
            } else if strict {
                return nil
            }
            if target > 0 {
                let diff = abs(song.duration - target)
                if diff < 5 { value += 30 }
                else if diff < 12 { value += 20 }
                else if diff < 30 { value += 10 }
                else if !artistOK { return nil }
            }
            // 歌名只是包含关系又对不上歌手：不可靠，宁可不要。
            if value < 100 && !artistOK { return nil }
            return value
        }
        var seen = Set<Int>()
        return results
            .compactMap { song -> (Song, Int)? in
                guard let value = score(song), seen.insert(song.id).inserted else { return nil }
                return (song, value)
            }
            .sorted { $0.1 > $1.1 }
            .map { $0.0 }
    }

    /// 仅在高音质地址已经交给 AVPlayer 但实际无法打开时回退标准音质。
    /// 这样正常账号仍优先使用高音质，兼容部分旧系统或账号返回的不可解码资源。
    @discardableResult
    private func retryKugouAtStandardIfNeeded(error _: Error?) -> Bool {
        // build81：跨平台候选不降标准，失败换下一个候选。
        guard activeStreamSong == nil,
              let song = playbackSong,
              song.source == .kugou,
              PlaybackSourcePreference.current != .thirdParty,
              NetworkAudioQuality.officialPreferred != .standard,
              kugouStandardFallbackSongKey != song.identityKey else { return false }
        kugouStandardFallbackSongKey = song.identityKey
        let resume = progress
        loadCurrent(resumeAt: resume, forceKugouStandard: true, streamSong: activeStreamSong)
        return true
    }

    @discardableResult
    private func retryThirdPartyIfNeeded(excludingHost: String? = nil) -> Bool {
        guard let song = playbackSong,
              externalSourcesEnabled else { return false }
        if playbackRecoveryInFlightSongKey == song.identityKey {
            return true
        }

        let generation = loadGeneration
        let resume = progress
        let strict = shouldLockOfficialOnly(song)
        let currentQuality = activeThirdPartyQuality ?? NetworkAudioQuality.thirdPartyPreferred
        let attempted = attemptedThirdPartyQualitiesBySong[song.identityKey] ?? []
        guard let thirdPartyQuality = currentQuality.fallbackChain.first(where: {
            !attempted.contains($0.rawValue)
                && !(activeStreamSong != nil && $0 == .kb128
                     && NetworkAudioQuality.thirdPartyPreferred != .kb128)
        }) else {
            return false
        }
        attemptedThirdPartyQualitiesBySong[song.identityKey, default: []].insert(thirdPartyQuality.rawValue)
        var excludedHosts = thirdPartyRetryExcludedHostsBySong[song.identityKey] ?? []
        if let excludingHost, !excludingHost.isEmpty {
            excludedHosts.insert(excludingHost.lowercased())
        }
        guard excludedHosts.count <= 6 else {
            return false
        }
        thirdPartyRetryExcludedHostsBySong[song.identityKey] = excludedHosts
        playbackRecoveryInFlightSongKey = song.identityKey
        let excludedHostsForRetry = excludedHosts
        Task {
            let resolved = await self.resolveThirdParty(
                song: song,
                quality: thirdPartyQuality,
                strict: strict,
                excludedHosts: excludedHostsForRetry
            )
            await MainActor.run {
                guard generation == self.loadGeneration,
                      self.playbackSong?.identityKey == song.identityKey else {
                    if self.playbackRecoveryInFlightSongKey == song.identityKey {
                        self.playbackRecoveryInFlightSongKey = nil
                    }
                    return
                }
                self.playbackRecoveryInFlightSongKey = nil
                if let resolved {
                    let notice = self.thirdPartyVIPNotice(for: song, sourceTitle: resolved.sourceTitle)
                    self.setupPlayer(
                        url: resolved.url,
                        thirdPartyVIPNotice: notice,
                        resumeAt: resume,
                        isThirdParty: true,
                        thirdPartyQuality: resolved.quality
                    )
                } else {
                    if self.retryThirdPartyIfNeeded() { return }
                    self.finishUnrecoverablePlaybackFailure(song: song, reason: "第三方播放地址重试失败")
                }
            }
        }
        return true
    }

    @discardableResult
    private func retryQQOfficialIfNeeded() -> Bool {
        guard let song = playbackSong,
              song.source == .qq,
              PlaybackSourcePreference.current != .thirdParty,
              let qqMid = song.qqMid,
              !qqMid.isEmpty else { return false }
        if playbackRecoveryInFlightSongKey == song.identityKey {
            return true
        }

        let officialBRs = ["RS01", "F000", "M800", "M500", "C400"]
        var attempted = attemptedQQOfficialBRsBySong[song.identityKey] ?? []
        if let activeQQOfficialBR { attempted.insert(activeQQOfficialBR) }
        // 只向下重试：M800 失败后先试 F000（更高）只会再失败一次，
        // 非会员账号每首歌都要多等一轮，最终表现为 QQ 全部播不了。
        let lowestAttemptedIndex = officialBRs.indices
            .filter { attempted.contains(officialBRs[$0]) }
            .max() ?? -1
        // build81：跨平台候选不许一路降到 M500/C400 标准档。
        let allowedBRs = activeStreamSong != nil
            && NetworkAudioQuality.officialPreferred != .standard
            ? ["RS01", "F000", "M800"] : officialBRs
        guard let nextBR = allowedBRs.enumerated().first(where: {
            $0.offset > lowestAttemptedIndex && !attempted.contains($0.element)
        })?.element else {
            return false
        }
        attemptedQQOfficialBRsBySong[song.identityKey, default: []].insert(nextBR)
        playbackRecoveryInFlightSongKey = song.identityKey
        let generation = loadGeneration
        let resume = progress
        Task {
            let urlString = try? await QQMusicAPI.shared.songURL(
                songmid: qqMid,
                mediaMid: song.qqMediaMid,
                br: nextBR
            )
            await MainActor.run {
                guard generation == self.loadGeneration,
                      self.playbackSong?.identityKey == song.identityKey else {
                    if self.playbackRecoveryInFlightSongKey == song.identityKey {
                        self.playbackRecoveryInFlightSongKey = nil
                    }
                    return
                }
                self.playbackRecoveryInFlightSongKey = nil
                if let urlString, let url = URL(string: urlString) {
                    self.setupPlayer(
                        url: url,
                        resumeAt: resume,
                        qqOfficialBR: nextBR
                    )
                    return
                }
                if self.retryQQOfficialIfNeeded() { return }
                if self.fallbackQQToThirdPartyIfNeeded() { return }
                self.finishUnrecoverablePlaybackFailure(song: song, reason: "QQ 官方音质均不可播放")
            }
        }
        return true
    }

    @discardableResult
    private func fallbackQQToThirdPartyIfNeeded() -> Bool {
        guard let song = playbackSong,
              song.source == .qq,
              let qqMid = song.qqMid,
              !qqMid.isEmpty,
              qqThirdPartyFallbackSongKey != song.identityKey,
              externalSourcesEnabled else { return false }
        if playbackRecoveryInFlightSongKey == song.identityKey {
            return true
        }

        qqThirdPartyFallbackSongKey = song.identityKey
        playbackRecoveryInFlightSongKey = song.identityKey
        let generation = loadGeneration
        let resume = progress
        let strict = shouldLockOfficialOnly(song)
        let thirdPartyQuality = NetworkAudioQuality.thirdPartyPreferred
        Task {
            let (_, resolved) = await self.qqFallback(
                song: song,
                quality: NetworkAudioQuality.officialPreferred,
                thirdPartyQuality: thirdPartyQuality,
                enableUnblock: true,
                strict: strict
            )
            await MainActor.run {
                guard generation == self.loadGeneration,
                      self.playbackSong?.identityKey == song.identityKey else {
                    if self.playbackRecoveryInFlightSongKey == song.identityKey {
                        self.playbackRecoveryInFlightSongKey = nil
                    }
                    return
                }
                self.playbackRecoveryInFlightSongKey = nil
                if let resolved {
                    let notice = self.thirdPartyVIPNotice(for: song, sourceTitle: resolved.sourceTitle)
                    self.setupPlayer(
                        url: resolved.url,
                        thirdPartyVIPNotice: notice,
                        resumeAt: resume,
                        isThirdParty: true,
                        thirdPartyQuality: resolved.quality
                    )
                } else {
                    self.finishUnrecoverablePlaybackFailure(song: song, reason: "QQ 第三方解析失败")
                }
            }
        }
        return true
    }

    private func setupPlayer(
        url: URL,
        thirdPartyVIPNotice: ThirdPartyVIPNotice? = nil,
        resumeAt: Double = 0,
        autoplay: Bool = true,
        isThirdParty: Bool = false,
        thirdPartyQuality: ThirdPartyAudioQuality? = nil,
        qqOfficialBR: String? = nil,
        attemptedQQOfficialBRs: [String] = []
    ) {
        guard ensurePlaybackAllowed(), let loadedSong = playbackSong,
              currentSong != nil else { return }
        // 已拿到地址建好播放器，取流看门狗完成使命；后续卡顿由
        // 播放器自己的 stall/load 看门狗管。
        resolveWatchdogWorkItem?.cancel()
        resolveWatchdogWorkItem = nil
        // AVPlayer 出声前确保 Apple 应用内播放器已停，不叠声。
        stopAppleAppPlayer()
        if isThirdParty {
            let quality = thirdPartyQuality ?? NetworkAudioQuality.thirdPartyPreferred
            activeThirdPartyQuality = quality
            activeQQOfficialBR = nil
            activePlaybackSourceLabel = beansLocalized("第三方解析", "Parser")
            if let songKey = playbackSong?.identityKey {
                attemptedThirdPartyQualitiesBySong[songKey, default: []].insert(quality.rawValue)
            }
        } else {
            activeThirdPartyQuality = nil
            activeQQOfficialBR = qqOfficialBR
            activePlaybackSourceLabel = Self.playbackSourceName(for: loadedSong.source)
            if let songKey = playbackSong?.identityKey, !attemptedQQOfficialBRs.isEmpty {
                attemptedQQOfficialBRsBySong[songKey, default: []].formUnion(attemptedQQOfficialBRs)
            }
        }
        prepareForSystemPlayback()
        configureAudioSession()
        UIApplication.shared.beginReceivingRemoteControlEvents()
        removeCurrentObservers()
        pendingThirdPartyVIPNotice = thirdPartyVIPNotice
        // QQ CDN 地址需要基础请求头；第三方地址也可能落在
        // ptqqmusic.gitv.tv / aqqmusic.tc.qq.com 等 QQ CDN 域名。
        // 这些地址在低系统上如果缺少 Referer/Cookie，常见表现是先进入
        // playing，随后以 AVFoundation -11849 失败。
        let item: AVPlayerItem
        var playbackHeaders: [String: String] = [:]
        if isQQAudioHost(url.host) {
            playbackHeaders = [
                "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:80.0) Gecko/20100101 Firefox/80.0",
                "Referer": "https://y.qq.com/",
            ]
            let cookie = QQMusicAuth.shared.cookieHeader
            if !cookie.isEmpty {
                playbackHeaders["Cookie"] = cookie
            }
            let asset = AVURLAsset(url: url, options: [
                "AVURLAssetHTTPHeaderFieldsKey": playbackHeaders
            ])
            item = AVPlayerItem(asset: asset)
        } else if url.host?.contains("kugou.com") == true || url.host?.contains("kgimg.com") == true {
            playbackHeaders = [
                "User-Agent": "Android15-1070-11440-46-0-DiscoveryDRADProtocol-wifi",
                "Referer": "https://www.kugou.com/",
            ]
            let cookie = KugouMusicAuth.shared.cookieHeader
            if !cookie.isEmpty { playbackHeaders["Cookie"] = cookie }
            let asset = AVURLAsset(url: url, options: [
                "AVURLAssetHTTPHeaderFieldsKey": playbackHeaders
            ])
            item = AVPlayerItem(asset: asset)
        } else if loadedSong.source == .bilibili || isBilibiliAudioHost(url.host) {
            playbackHeaders = BilibiliAPI.headers
            let asset = AVURLAsset(url: url, options: [
                "AVURLAssetHTTPHeaderFieldsKey": playbackHeaders
            ])
            item = AVPlayerItem(asset: asset)
        } else {
            item = AVPlayerItem(url: url)
        }
        let player = AVPlayer(playerItem: item)
        // QQ CDN 返回的首包较小，避免 AVPlayer 为了预缓冲过久而表现为
        // “点击后没反应”；真正不可播放时仍由 item 失败回调触发音质降级。
        player.automaticallyWaitsToMinimizeStalling = false
        player.volume = Float(softwareVolume)
        player.rate = Float(rate)
        self.player = player
        configureEqualizer(for: item)
        playbackConfirmed = false
        // Master / premium streams are large FLAC (or a decrypted local
        // Qishui file whose first frames AVPlayer still has to parse):
        // on a slow node they legitimately need well over 8-10s before
        // the first frame. The original had no 10s load watchdog and
        // only the 8s stall timer; killing a slow-but-valid Master load
        // at 10s and downgrading is exactly what made Master "fail"
        // here while the original played it. Give premium gears a
        // 30s grace; ordinary tiers keep the snappy 8/10s recovery.
        let isPremiumGear = qqOfficialBR == "F000"
            || loadedSong.source == .qishui
            || (isThirdParty
                ? [.master, .atmosPlus, .atmos, .hires, .flac24bit].contains(thirdPartyQuality ?? .kb320)
                : [.master, .hires, .lossless].contains(NetworkAudioQuality.officialPreferred))
        // build80：后台候选地址打不开时别等满 30 秒——候选还有备选，
        // 12 秒无声就换下一个候选（同最高音质，不降档）。原曲直放
        // 仍给 Master 30 秒宽限。
        let isBackgroundCandidate = activeStreamSong != nil
        let loadGraceSeconds: Double = isBackgroundCandidate ? 9 : (isPremiumGear ? 30 : 10)
        let stallGraceSeconds: Double = isBackgroundCandidate ? 9 : (isPremiumGear ? 30 : 8)
        itemStatusObserver = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard let self else { return }
            self.performOnMain { [weak self] in
                guard let self,
                      self.player === player,
                      self.playbackSong?.identityKey == loadedSong.identityKey else { return }
                if item.status == .readyToPlay { return }
                guard item.status == .failed else { return }
                if self.retryBilibiliIfNeeded(failedURL: url) { return }
                if isThirdParty && self.retryThirdPartyIfNeeded(excludingHost: url.host) { return }
                if !isThirdParty && self.retryQQOfficialIfNeeded() { return }
                if !isThirdParty && self.fallbackQQToThirdPartyIfNeeded() { return }
                if self.retryKugouAtStandardIfNeeded(error: item.error) { return }
                let reason = loadedSong.source == .bilibili
                    ? "B站音频加载失败（\((item.error as NSError?)?.code ?? 0)），请检查网络或稍后重试"
                    : "AVPlayerItem 加载失败"
                self.finishUnrecoverablePlaybackFailure(song: loadedSong, reason: reason)
            }
        }
        timeControlStatusObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            guard let self else { return }
            self.performOnMain { [weak self] in
                guard let self, self.player === player else { return }
                if player.timeControlStatus == .paused, self.isPlaying {
                    if self.applicationIsInBackground,
                       item.status == .readyToPlay {
                        // iOS 26.x can pause an AVPlayer while the app is being
                        // suspended without delivering a complete interruption
                        // sequence. Keep the user's playback intent and retry
                        // after the background audio session has settled.
                        self.rememberAudioPlaybackIntent()
                        self.isPlaying = false
                        self.stopListeningSegment()
                        self.refreshNowPlayingOwnership()
                        self.scheduleAudioRecovery(reason: "后台播放器暂停", delay: 0.25)
                    } else if self.mixesWithOthers,
                       item.status == .readyToPlay {
                        // 某些外部音频只会让 AVPlayer 暂停，不会发出完整的 interruption
                        // 通知；保留播放意图，等系统音频会话释放后自动恢复。
                        self.rememberAudioPlaybackIntent()
                        self.isPlaying = false
                        self.stopListeningSegment()
                        self.refreshNowPlayingOwnership()
                        self.scheduleAudioRecovery(reason: "外部音频暂停播放器", delay: 0.25)
                    } else if self.audioLossInProgress {
                        self.isPlaying = false
                        self.stopListeningSegment()
                        self.refreshNowPlayingOwnership()
                    }
                }
                if player.timeControlStatus == .playing, self.audioLossInProgress {
                    self.isPlaying = true
                    self.startListeningSegment()
                }
                if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                    self.isBuffering = true
                    self.playbackStallWorkItem?.cancel()
                    let stall = DispatchWorkItem { [weak self, weak player, weak item] in
                        guard let self,
                              let player,
                              let item,
                              self.player === player,
                              player.currentItem === item,
                              self.playbackSong?.identityKey == loadedSong.identityKey,
                              player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                              !self.playbackConfirmed else { return }
                        if self.retryBilibiliIfNeeded(failedURL: url) { return }
                        if isThirdParty && self.retryThirdPartyIfNeeded(excludingHost: url.host) { return }
                        if !isThirdParty && self.retryQQOfficialIfNeeded() { return }
                        if !isThirdParty && self.fallbackQQToThirdPartyIfNeeded() { return }
                        if self.retryKugouAtStandardIfNeeded(error: item.error) { return }
                        self.finishUnrecoverablePlaybackFailure(
                            song: loadedSong,
                            reason: "播放地址长时间未响应"
                        )
                    }
                    self.playbackStallWorkItem = stall
                    DispatchQueue.main.asyncAfter(deadline: .now() + stallGraceSeconds, execute: stall)
                    return
                }
                self.playbackStallWorkItem?.cancel()
                self.playbackStallWorkItem = nil
                guard player.timeControlStatus == .playing, !self.playbackConfirmed else { return }
                self.playbackConfirmationWorkItem?.cancel()
                let confirmation = DispatchWorkItem { [weak self, weak player, weak item] in
                    guard let self,
                          let player,
                          let item,
                          self.player === player,
                          player.currentItem === item,
                          player.timeControlStatus == .playing,
                          item.status == .readyToPlay,
                          !self.playbackConfirmed else { return }
                    self.playbackConfirmed = true
                    self.playbackLoadWatchdogWorkItem?.cancel()
                    self.playbackLoadWatchdogWorkItem = nil
                    self.showPendingThirdPartyVIPNoticeIfNeeded()
                }
                self.playbackConfirmationWorkItem = confirmation
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: confirmation)
            }
        }
        if resumeAt > 0.5 {
            let seekTime = CMTime(seconds: resumeAt, preferredTimescale: 600)
            player.seek(to: seekTime, toleranceBefore: .zero, toleranceAfter: .zero)
            progress = resumeAt
        }
        guard autoplay else {
            isBuffering = false
            loadFailed = false
            refreshNowPlayingOwnership()
            return
        }
        player.playImmediately(atRate: Float(rate))
        isPlaying = true
        startListeningSegment()
        isBuffering = false
        loadFailed = false
        startAudioSessionWatchdogIfNeeded()
        // 看门狗：有些地址 AVPlayer 既不失败也不进入 waiting，
        // 就停在 0:00 无声。宽限期（普通档 10 秒、Master 等高档
        // 30 秒）内还没真正播起来、且没有任何已缓冲数据时，才走
        // 降级/换源链；已经在缓冲的 Master 不误杀。用户中途暂停
        // （isPlaying=false）则不触发。
        playbackLoadWatchdogWorkItem?.cancel()
        let watchdog = DispatchWorkItem { [weak self, weak player, weak item] in
            guard let self,
                  let player,
                  let item,
                  self.player === player,
                  player.currentItem === item,
                  self.playbackSong?.identityKey == loadedSong.identityKey,
                  self.isPlaying,
                  !self.playbackConfirmed,
                  self.progress <= resumeAt + 0.5,
                  item.loadedTimeRanges.isEmpty else { return }
            if self.retryBilibiliIfNeeded(failedURL: url) { return }
            if isThirdParty && self.retryThirdPartyIfNeeded(excludingHost: url.host) { return }
            if !isThirdParty && self.retryQQOfficialIfNeeded() { return }
            if !isThirdParty && self.fallbackQQToThirdPartyIfNeeded() { return }
            if self.retryKugouAtStandardIfNeeded(error: item.error) { return }
            // 网易云/汽水等没有专属重试的平台：走统一失败收尾，
            // 里面会跨平台找同名歌，仍不行就提示并自动切下一首。
            self.finishUnrecoverablePlaybackFailure(
                song: loadedSong,
                reason: "播放地址长时间未响应"
            )
        }
        playbackLoadWatchdogWorkItem = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + loadGraceSeconds, execute: watchdog)
        // 修复：播放次数原先在 loadCurrent 里预计数，URL 加载失败/手动重试也会 +1，
        // 导致统计异常；改为真正开始播放时计数，且同一首歌同一会话只计一次。
        if let song = currentSong, lastCountedSongID != song.identityKey {
            bumpPlayCount(song)
            lastCountedSongID = song.identityKey
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.2, preferredTimescale: 600), queue: .main) { [weak self] time in
            guard let self, let player = self.player else { return }
            if time.seconds.isFinite {
                self.recordListeningProgress(at: time.seconds, player: player)
                self.lyricProgress = time.seconds
                self.refreshLockLyric(at: time.seconds)
                if abs(time.seconds - self.lastPublishedProgress) >= 0.18 {
                    self.lastPublishedProgress = time.seconds
                    self.progress = time.seconds
                    if abs(time.seconds - self.lastPersistedProgress) >= 5.0 {
                        self.lastPersistedProgress = time.seconds
                        self.savePersistedPlaybackState()
                    }
                }
                // 其他音频 App 播放时可能会覆盖系统唯一的 Now Playing 信息。
                // 混音模式下定期重发轻量状态，让 Beans 继续保持锁屏/灵动岛控制权。
                let uptime = ProcessInfo.processInfo.systemUptime
                if self.isPlaying,
                   self.mixesWithOthers,
                   uptime - self.lastNowPlayingRefreshUptime >= 0.6 {
                    self.lastNowPlayingRefreshUptime = uptime
                    self.refreshNowPlayingOwnership()
                }
            }
            if let itemDuration = player.currentItem?.duration, itemDuration.isNumeric {
                let seconds = itemDuration.seconds
                if seconds.isFinite, abs(seconds - self.duration) > 0.25 {
                    self.duration = seconds
                }
            }
            let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            if waiting != self.isBuffering {
                self.isBuffering = waiting
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            guard let self else { return }
            if self.stopAfterCurrentSong {
                self.stopAfterCurrentSong = false
                self.pausePlayback()
            } else if self.playMode == .repeatOne {
                self.restartCurrent()
            } else if self.playMode == .sequential,
                      self.currentIndex >= self.queue.count - 1 {
                self.isPlaying = false
                self.stopListeningSegment()
                self.stopAudioSessionWatchdog()
                self.updateNowPlaying()
            } else {
                self.advance()
                self.loadCurrent()
            }
        }
        failureObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            guard let self,
                  self.player?.currentItem === item,
                  self.playbackSong?.identityKey == loadedSong.identityKey else { return }
            if self.retryBilibiliIfNeeded(failedURL: url) { return }
            if !isThirdParty && self.retryQQOfficialIfNeeded() { return }
            if !isThirdParty && self.fallbackQQToThirdPartyIfNeeded() { return }
            if isThirdParty && self.retryThirdPartyIfNeeded(excludingHost: url.host) { return }
            if self.retryKugouAtStandardIfNeeded(error: item.error) { return }
            self.finishUnrecoverablePlaybackFailure(song: loadedSong, reason: "播放中断失败")
        }
        updateNowPlaying()
    }

    private func retryBilibiliIfNeeded(failedURL: URL) -> Bool {
        guard let song = currentSong, song.source == .bilibili else { return false }
        if bilibiliRetryScheduled { return true }
        guard !bilibiliPlaybackAlternatives.isEmpty else { return false }
        let generation = loadGeneration
        let failedPlayer = player
        let resume = progress
        bilibiliRetryScheduled = true
        stopListeningSegment()
        isBuffering = true
        DispatchQueue.main.async { [weak self, weak failedPlayer] in
            guard let self, self.loadGeneration == generation,
                  self.player === failedPlayer,
                  self.playbackSong?.identityKey == song.identityKey else { return }
            self.bilibiliRetryScheduled = false
            guard !self.bilibiliPlaybackAlternatives.isEmpty else { return }
            let next = self.bilibiliPlaybackAlternatives.removeFirst()
            BeansLogger.shared.log("B站音频切换备用节点：\(failedURL.host ?? "") → \(next.host ?? "")", level: .info)
            self.player?.pause()
            self.setupPlayer(url: next, resumeAt: resume)
        }
        return true
    }

    /// AVFoundation KVO callbacks are not guaranteed to arrive on the main
    /// thread. Serialize callbacks that touch ObservableObject state before
    /// reading or mutating the player model.
    private func performOnMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    /// build67 取流看门狗：20 秒还没拿到播放地址（player 仍为
    /// nil 且在缓冲）就判定这条取流链卡死，取消它并走失败收尾
    /// （跨平台同名歌最高音质 → 自动下一首）。跨平台匹配阶段
    /// 超时则不再叠一层跨平台，直接跳下一首，避免层层等待。
    private func scheduleResolveWatchdog(generation: Int, songKey: String, seconds: Double = 20) {
        resolveWatchdogWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  self.loadGeneration == generation,
                  self.currentSong?.identityKey == songKey,
                  self.player == nil,
                  self.isBuffering,
                  let song = self.currentSong else { return }
            BeansLogger.shared.log(
                "取流超时 \(Int(seconds)) 秒，取消并换源/跳过：\(song.name)｜候选平台=\(self.playbackSong?.source.rawValue ?? song.source.rawValue)",
                level: .warn)
            self.loadTask?.cancel()
            self.loadTask = nil
            let inCrossPlatformMatching =
                self.crossPlatformFallbackInFlightSongKey == songKey
            if inCrossPlatformMatching {
                self.crossPlatformFallbackInFlightSongKey = nil
            }
            self.finishUnrecoverablePlaybackFailure(
                song: self.playbackSong ?? song,
                reason: "取流超时",
                allowCrossPlatformFallback: !inCrossPlatformMatching
            )
        }
        resolveWatchdogWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: workItem)
    }

    private func finishUnrecoverablePlaybackFailure(
        song: Song?,
        reason: String,
        message: String? = nil,
        allowCrossPlatformFallback: Bool = true
    ) {
        if let song {
            Task { @MainActor in
                PluginPlatformRegistry.shared.invalidatePlaybackURLCache(for: song)
            }
        }
        guard let failedSong = song,
              let displaySong = currentSong,
              (displaySong.identityKey == failedSong.identityKey
                || activeStreamSong?.identityKey == failedSong.identityKey),
              finalizedFailureSongKey != failedSong.identityKey else {
            loadFailed = true
            isBuffering = false
            isPlaying = false
            stopListeningSegment()
            stopAudioSessionWatchdog()
            return
        }
        if allowCrossPlatformFallback,
           attemptCrossPlatformFallbackIfNeeded(for: displaySong, failedStreamSong: failedSong, reason: reason) {
            loadFailed = false
            isBuffering = true
            isPlaying = false
            stopListeningSegment()
            stopAudioSessionWatchdog()
            return
        }
        loadFailed = true
        isBuffering = false
        isPlaying = false
        resolveWatchdogWorkItem?.cancel()
        resolveWatchdogWorkItem = nil
        stopListeningSegment()
        stopAudioSessionWatchdog()
        BeansLogger.shared.log("播放失败收尾：\(displaySong.name)｜候选=\(failedSong.source.rawValue) \(failedSong.name)｜原因=\(reason)｜来源模式=\(PlaybackSourcePreference.current.rawValue)", level: .warn)
        finalizedFailureSongKey = failedSong.identityKey
        let shouldAutoSkip = defaults.object(forKey: autoSkipOnFailureKey) as? Bool ?? true
        let failureMessage: String
        if shouldAutoSkip && queue.count > 1 {
            failureMessage = beansLocalized(
                "播放失败：\(playbackFailureMessage(for: failedSong, reason: reason))，已自动切换到下一首",
                "Playback failed: \(playbackFailureMessage(for: failedSong, reason: reason, english: true)). Switched to the next song automatically."
            )
        } else {
            failureMessage = message ?? beansLocalized(
                "播放失败：\(playbackFailureMessage(for: failedSong, reason: reason))",
                "Playback failed: \(playbackFailureMessage(for: failedSong, reason: reason, english: true))"
            )
        }
        // build72：能自动跳下一首就静默跳，不弹长提示（用户
        // 明确要求）；只有没法跳（单曲/关了自动跳）才提示。
        if !(shouldAutoSkip && queue.count > 1) {
            Task { @MainActor in
                ToastCenter.shared.show(failureMessage, duration: 3)
            }
        }
        guard shouldAutoSkip, queue.count > 1 else { return }
        let failedSongKey = displaySong.identityKey
        // build81：finalized 记的是候选身份，此前拿它和原曲身份比，
        // 候选全失败时自动跳下一首永远不触发、卡在原地。
        let finalizedKey = failedSong.identityKey
        let failedGeneration = loadGeneration
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  self.loadGeneration == failedGeneration,
                  self.currentSong?.identityKey == failedSongKey,
                  self.finalizedFailureSongKey == finalizedKey else {
                return
            }
            self.failureAutoSkipWorkItem = nil
            self.next(manual: false)
        }
        failureAutoSkipWorkItem?.cancel()
        failureAutoSkipWorkItem = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    /// 当前平台播放失败时，匹配其它目录平台的同一录音并重新走完整播放链。
    /// 这样会优先遵循用户的官方/第三方播放来源设置；只接受标题、歌手和时长均匹配的结果，避免播放到翻唱或不同版本。
    @discardableResult
    private func attemptCrossPlatformFallbackIfNeeded(for song: Song, failedStreamSong: Song? = nil, reason: String) -> Bool {
        // song 永远是队列原曲（显示歌）；failedStreamSong 是刚播不了的
        // 后台候选（首次匹配时为 nil 或原曲本身）。
        // General Bilibili videos are not music catalog recordings; searching
        // other platforms by a video's title/UP name can play unrelated content.
        guard song.source != .bilibili, song.source != .webdav else { return false }
        let enabled = defaults.object(forKey: Self.autoCrossPlatformFallbackKey) as? Bool ?? true
        guard enabled,
              crossPlatformFallbackInFlightSongKey != song.identityKey else { return false }

        // build72：上一轮匹配已收集好剩余候选，当前候选播不了
        // 直接换下一个（静默，不弹提示、不整轮重搜）。
        if !crossPlatformFallbackPendingCandidates.isEmpty,
           queue.indices.contains(currentIndex) {
            let replacement = crossPlatformFallbackPendingCandidates.removeFirst()
            crossPlatformFallbackTriedSources.insert(replacement.source.rawValue)
            BeansLogger.shared.log(
                "跨平台候选切换（后台）：\(song.name) -> \(replacement.source.rawValue) \(replacement.name)（剩\(crossPlatformFallbackPendingCandidates.count)个候选，队列/显示不变）",
                level: .info)
            loadCurrent(resumeAt: progress, streamSong: replacement)
            return true
        }

        if crossPlatformFallbackOriginKey == nil {
            crossPlatformFallbackOriginKey = song.identityKey
            // build75：负 id（Apple 等）source 是占位的 .netease，
            // 不能把网易云标成已试，否则最可靠的候选平台被排除。
            crossPlatformFallbackTriedSources = song.id < 0 ? [] : [song.source.rawValue]
            if let failedStreamSong, failedStreamSong.identityKey != song.identityKey {
                crossPlatformFallbackTriedSources.insert(failedStreamSong.source.rawValue)
            }
        } else if let failedStreamSong {
            crossPlatformFallbackTriedSources.insert(failedStreamSong.source.rawValue)
        } else {
            crossPlatformFallbackTriedSources.insert(song.source.rawValue)
        }

        // build57：按音质能力排优先级（QQ/网易云/酷狗有母带线在前），
        // 并行查找而不是逐个平台串行等，播不了换平台更快；取流仍走
        // 完整播放链的最高音质，不降音质。
        // build75：网易云排第一。QQ 候选此前排最前，QQ 取流失败
        // 要等一整轮才换候选（用户截图正是切 QQ 后卡住）；网易云
        // 官方+jymaster 母带线不降音质且取流最稳，先播它，
        // QQ/酷狗等仍在候选队列里兜底。
        let priority: [SongSource] = [.netease, .qq, .kugou, .qishui, .bodian, .kuwo, .migu]
        let sources = priority.filter {
            ($0 != song.source || song.id < 0)
                && !crossPlatformFallbackTriedSources.contains($0.rawValue)
        }
        guard !sources.isEmpty else { return false }

        let generation = loadGeneration
        let resume = progress
        let songKey = song.identityKey
        crossPlatformFallbackInFlightSongKey = songKey
        // 跨平台匹配本身也可能卡住（各平台搜索串行等），同样
        // 给 20 秒上限，超时直接跳下一首，不再无限转圈。
        loadStartedAt = Date()
        scheduleResolveWatchdog(generation: generation, songKey: songKey)
        // build72：静默匹配，不弹长提示（用户明确要求无法播放
        // 不要弹提示）；Apple Music 每首都要走这条路，弹提示
        // 等于每首都在报错。
        BeansLogger.shared.log(
            "跨平台静默匹配：\(song.name) / \(song.artists)｜已试=\(crossPlatformFallbackTriedSources.sorted().joined(separator: ","))",
            level: .info)
        Task { [weak self] in
            guard let self else { return }
            // build71：只把真正换过去播的平台记为已试。此前匹配前
            // 就把全部平台都标成已试，切到 QQ 再播不了时没有平台
            // 可换、直接判定播放失败（2026-12-25 用户反馈 Apple
            // Music 播放不了，截图正是切 QQ 后卡住）。
            // build72：每平台收最多 3 个候选，按平台优先级+匹配
            // 分排序成候选队列。只押一个 QQ 候选时它播不了就要
            // 整轮重搜、逐平台慢慢试，用户看到的就是一直卡住。
            // build81 照 Coda 竞速：不再等 8 个平台全搜完才播。
            // 前两家（网易云/QQ）回来且有候选就走；或 2.5 秒内
            // 已有候选就走，慢平台直接取消。都没候选才等齐。
            let found: [(Int, Int, Song)] = await withTaskGroup(
                of: (Int, [Song]).self
            ) { group in
                for (index, source) in sources.enumerated() {
                    group.addTask { [weak self] in
                        guard let self else { return (index, []) }
                        return (index, await self.matchingSongs(song, on: source))
                    }
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    return (-1, [])
                }
                var values: [(Int, Int, Song)] = []
                var finished = Set<Int>()
                for await (index, candidates) in group {
                    if index >= 0 {
                        finished.insert(index)
                        values.append(contentsOf: candidates.enumerated().map {
                            (index, $0.offset, $0.element)
                        })
                        if !values.isEmpty, finished.contains(0), finished.contains(1) {
                            group.cancelAll()
                            break
                        }
                    } else if !values.isEmpty {
                        group.cancelAll()
                        break
                    }
                }
                return values
            }
            guard !Task.isCancelled else { return }
            var ordered = found
                .sorted { ($0.0, $0.1) < ($1.0, $1.1) }
                .map { $0.2 }
            // 同一平台同名多版本只留队列前段，总数封顶，避免
            // 一首歌在候选里试几分钟不跳下一首。
            ordered = Array(ordered.prefix(8))
            let replacement = ordered.first
            let pending = Array(ordered.dropFirst())

            await MainActor.run {
                guard generation == self.loadGeneration,
                      self.currentSong?.identityKey == songKey else { return }
                self.crossPlatformFallbackInFlightSongKey = nil
                guard let replacement,
                      self.queue.indices.contains(self.currentIndex) else {
                    // build72 修无限循环：匹配不到任何候选时此前
                    // 又调 finish -> 又进跨平台匹配 -> 再搜一轮，
                    // 永远卡在“正在查找”不跳下一首。现在直接
                    // 收尾自动跳下一首。
                    BeansLogger.shared.log(
                        "跨平台匹配无候选，跳过：\(song.name) / \(song.artists)",
                        level: .warn)
                    self.finishUnrecoverablePlaybackFailure(
                        song: song,
                        reason: reason,
                        allowCrossPlatformFallback: false
                    )
                    return
                }
                self.crossPlatformFallbackPendingCandidates = pending
                self.crossPlatformFallbackTriedSources.insert(replacement.source.rawValue)
                BeansLogger.shared.log(
                    "跨平台候选（后台）：\(song.name) -> \(replacement.source.rawValue) \(replacement.name)（备选\(pending.count)个，队列/显示不变）",
                    level: .info)
                // build80 照 Coda：候选只供音频流，队列原曲不换；
                // 候选播不了由失败收尾换下一个候选，不跳队列。
                self.loadCurrent(resumeAt: resume, streamSong: replacement)
            }
        }
        return true
    }

    /// build72：返回该平台最多 3 个匹配候选（按匹配分排序），
    /// 搜索 8 秒超时——一个平台搜索挂住不能拖住整轮匹配
    /// 到 20 秒看门狗被取消。搜索条数 12 -> 30，同名歌多时
    /// 原唱版本常排在 12 名开外。
    private func matchingSongs(_ sourceSong: Song, on source: SongSource) async -> [Song] {
        // build71：搜索词去掉（Live）这类版本后缀、只带第一位
        // 歌手，带后缀和斜杠双歌手搜别家常常整批为空。
        var strippedName = sourceSong.name
        for suffix in ["（", "(", "[", "【"] {
            if let range = strippedName.range(of: suffix) {
                strippedName = String(strippedName[..<range.lowerBound])
            }
        }
        strippedName = strippedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstArtist = sourceSong.artists
            .components(separatedBy: CharacterSet(charactersIn: "/&、,，;；"))
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let keyword = [strippedName.isEmpty ? sourceSong.name : strippedName, firstArtist]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !keyword.isEmpty else { return [] }

        let candidates: [Song] = await withTaskGroup(of: [Song]?.self) { group in
            group.addTask {
                switch source {
                case .netease:
                    return (try? await NetEaseAPI.shared.search(keyword: keyword, limit: 30)) ?? []
                case .qq:
                    return (try? await QQMusicAPI.shared.searchSongs(keyword: keyword, limit: 30)) ?? []
                case .kugou:
                    return (try? await KugouMusicAPI.shared.searchSongs(keyword: keyword, limit: 30)) ?? []
                case .kuwo:
                    return (try? await AdditionalCatalogSearchAPI.searchKuwo(keyword: keyword, limit: 30)) ?? []
                case .migu:
                    return (try? await AdditionalCatalogSearchAPI.searchMigu(keyword: keyword, limit: 30)) ?? []
                case .qishui:
                    return (try? await QishuiAPI.shared.searchSongs(keyword: keyword, limit: 30)) ?? []
                case .bilibili:
                    return (try? await BilibiliAPI.shared.searchSongs(keyword: keyword, limit: 30)) ?? []
                case .bodian:
                    return (try? await BodianMusicAPI.shared.searchSongs(keyword: keyword, limit: 30)) ?? []
                case .webdav:
                    return []
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return nil
            }
            for await value in group {
                group.cancelAll()
                return value ?? []
            }
            return []
        }
        return bestMatchingSongs(for: sourceSong, in: candidates)
    }

    private func bestMatchingSongs(for source: Song, in candidates: [Song]) -> [Song] {
        let title = normalizedTrackText(source.name)
        guard !title.isEmpty else { return [] }
        let sourceArtists = artistTokens(source.artists)
        let scored: [(Song, Int)] = candidates.compactMap { candidate -> (Song, Int)? in
            let candidateTitle = normalizedTrackText(candidate.name)
            // build72：标题相等，或一方包含另一方（如别家多了
            // 版本后缀）都算候选，相等分更高；此前严格相等，
            // “太聪明 (Live)”对别家“太聪明”整批匹配不到。
            let titleScore: Int
            if candidateTitle == title {
                titleScore = 100
            } else if !candidateTitle.isEmpty,
                      candidateTitle.contains(title) || title.contains(candidateTitle) {
                titleScore = 60
            } else {
                return nil
            }
            let candidateArtists = artistTokens(candidate.artists)
            let artistMatched = !sourceArtists.intersection(candidateArtists).isEmpty
            guard sourceArtists.isEmpty || candidateArtists.isEmpty || artistMatched else {
                return nil
            }
            // 标题只是包含关系时必须歌手对上，避免同名翻唱。
            guard titleScore == 100 || artistMatched else { return nil }
            let durationDifference = abs(source.duration - candidate.duration)
            // build71：歌名+歌手都对上时放宽时长。Apple Music 的
            // Live/串场曲时长常和别家差几十秒甚至只有几十秒，
            // 旧版差 12 秒就整批匹配不到、兜底等于没兜。
            let durationOK = source.duration <= 0 || candidate.duration <= 0
                || durationDifference <= 12
                || (artistMatched && (source.duration < 60 || durationDifference <= 120))
            guard durationOK else { return nil }
            let artistScore = sourceArtists.intersection(candidateArtists).count * 60
            let durationPenalty = min(Int(durationDifference.rounded()), 90)
            return (candidate, titleScore + artistScore - durationPenalty)
        }
        var seen = Set<String>()
        return scored
            .sorted { $0.1 > $1.1 }
            .compactMap { seen.insert($0.0.identityKey).inserted ? $0.0 : nil }
            .prefix(3)
            .map { $0 }
    }

    private func normalizedTrackText(_ value: String) -> String {
        var result = value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        for marker in ["live版", "现场版", "伴奏版", "remix版", "dj版", "(live)", "（live）", "live", "(remix)", "（remix）", "remix", "(dj)", "（dj）", "dj", "伴奏", "现场"] {
            result = result.replacingOccurrences(of: marker, with: "", options: .caseInsensitive)
        }
        return result
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }

    private func artistTokens(_ value: String) -> Set<String> {
        Set(value
            .components(separatedBy: ["/", "&", "、", ",", "，", ";", "；", "\\"])
            .map(normalizedTrackText)
            .filter { !$0.isEmpty })
    }

    private func platformName(for source: SongSource) -> String {
        switch source {
        case .netease: return "网易云音乐"
        case .qq: return "QQ音乐"
        case .kugou: return "酷狗音乐"
        case .kuwo: return "酷我音乐"
        case .migu: return "咪咕音乐"
        case .qishui: return "汽水音乐"
        case .bilibili: return "哔哩哔哩"
        case .bodian: return "波点音乐"
        case .webdav: return "WebDAV"
        }
    }

    private func resetCrossPlatformFallbackState() {
        activeStreamSong = nil
        crossPlatformFallbackOriginKey = nil
        crossPlatformFallbackTriedSources.removeAll()
        crossPlatformFallbackInFlightSongKey = nil
        crossPlatformFallbackPendingCandidates.removeAll()
    }

    private func playbackFailureMessage(for song: Song, reason: String, english: Bool = false) -> String {
        if song.source == .bilibili || song.source == .webdav { return reason }
        let category = playbackFailureCategory(for: song, reason: reason)
        if english {
            switch category {
            case .membership:
                return "this song may require a platform membership; sign in to the platform and try again"
            case .network:
                return "the source timed out or the network is unavailable; check the connection and try again"
            case .sourceUnavailable:
                return "the platform did not return a playable address"
            case .unsupportedFormat:
                return "the returned audio format is not supported on this device"
            case .thirdPartyUnavailable:
                return "all enabled custom sources failed to return a playable address"
            case .unknown:
                return "the audio address could not be loaded; try again or switch songs"
            }
        }

        switch category {
        case .membership:
            return "该歌曲可能需要平台会员，请登录平台账号后重试"
        case .network:
            return "音源请求超时或网络不可用，请检查网络后重试"
        case .sourceUnavailable:
            return "平台没有返回可播放地址"
        case .unsupportedFormat:
            return "返回的音频格式不受当前设备支持"
        case .thirdPartyUnavailable:
            return "所有已启用的自定义音源都没有返回可播放地址"
        case .unknown:
            return "音频地址加载失败，请重试或切换歌曲"
        }
    }

    private func playbackFailureCategory(for song: Song, reason: String) -> PlaybackFailureCategory {
        let normalizedReason = reason.lowercased()
        if normalizedReason.contains("长时间") || normalizedReason.contains("timeout") || normalizedReason.contains("超时") {
            return .network
        }
        if normalizedReason.contains("第三方") || normalizedReason.contains("自定义") {
            return .thirdPartyUnavailable
        }
        if normalizedReason.contains("格式") || normalizedReason.contains("解码") || normalizedReason.contains("unsupported") {
            return .unsupportedFormat
        }
        if song.isVIP && !hasMembership(for: song.source) && !externalSourcesEnabled {
            return .membership
        }
        if normalizedReason.contains("解析") || normalizedReason.contains("地址") || normalizedReason.contains("加载") {
            return .sourceUnavailable
        }
        return .unknown
    }

    private func ensurePlaybackAllowed() -> Bool {
        guard !defaults.bool(forKey: BeansBackendSettings.blockedKey) else {
            stopPlaybackIfBackendBlocked(showToast: true)
            return false
        }
        return true
    }

    /// 统一按当前歌曲平台重新解析第三方地址，失败重试时不跨平台匹配同名歌曲。
    private func resolveThirdParty(
        song: Song,
        quality: ThirdPartyAudioQuality,
        strict: Bool,
        excludedHosts: Set<String> = []
    ) async -> UnblockService.Resolved? {
        if Task.isCancelled { return nil }
        switch song.source {
        case .netease:
            return await UnblockService.resolve(
                name: song.name,
                artists: song.artists,
                // 插件平台占位负 id 不能传给音源，按歌名匹配。
                neteaseID: max(song.id, 0),
                songSource: .netease,
                quality: quality,
                strict: strict,
                excludedHosts: excludedHosts
            )
        case .qq:
            return await qqFallback(
                song: song,
                quality: NetworkAudioQuality.officialPreferred,
                thirdPartyQuality: quality,
                enableUnblock: true,
                strict: strict,
                excludedHosts: excludedHosts
            ).1
        case .kugou:
            let kugouID = song.kugouHash ?? song.kugouAlbumAudioId
            guard let kugouID, !kugouID.isEmpty else { return nil }
            return await UnblockService.resolve(
                name: song.name,
                artists: song.artists,
                neteaseID: 0,
                songSource: .kugou,
                kugouID: kugouID,
                quality: quality,
                excludedHosts: excludedHosts
            )
        case .kuwo, .migu:
            return await UnblockService.resolve(
                name: song.name,
                artists: song.artists,
                neteaseID: song.id,
                songSource: song.source,
                quality: quality,
                strict: strict,
                excludedHosts: excludedHosts
            )
        case .qishui:
            // 汽水也要走已启用的第三方音源（脚本声明了 qs 平台）：
            // 以前这里直接返回 nil，播放来源选「第三方」时汽水歌
            // 根本没被解析过，必然播放失败；自动模式下官方失败
            // 也没有第三方兜底。传汽水真实 track id 给音源。
            guard let qishuiID = song.qishuiID, !qishuiID.isEmpty else { return nil }
            return await UnblockService.resolve(
                name: song.name,
                artists: song.artists,
                neteaseID: song.id,
                songSource: .qishui,
                qishuiID: qishuiID,
                quality: quality,
                strict: strict,
                excludedHosts: excludedHosts
            )
        case .bodian:
            // 波点第三方音源走酷我（kw）平台，传波点 musicID。
            return await UnblockService.resolve(
                name: song.name,
                artists: song.artists,
                neteaseID: Int(song.bodianID ?? "") ?? song.id,
                songSource: .bodian,
                quality: quality,
                strict: strict,
                excludedHosts: excludedHosts
            )
        case .bilibili, .webdav:
            return nil
        }
    }

    private func stopPlaybackIfBackendBlocked(showToast: Bool = false) {
        guard defaults.bool(forKey: BeansBackendSettings.blockedKey) else { return }
        clearAudioRecoveryIntent()
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        webDAVLoadTask?.cancel()
        webDAVLoadTask = nil
        playbackConfirmationWorkItem?.cancel()
        failureAutoSkipWorkItem?.cancel()
        failureAutoSkipWorkItem = nil
        stopAppleAppPlayer()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        removeCurrentObservers()
        player = nil
        webDAVAudioLease = nil
        isPlaying = false
        isBuffering = false
        loadFailed = true
        updateNowPlaying()
        if showToast {
            Task { @MainActor in
                ToastCenter.shared.show("当前设备暂不可播放")
            }
        }
    }

    private func isQQAudioHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host.contains("qq.com")
            || host.contains("qqmusic")
            || host.contains("ptqqmusic")
    }

    private func removeCurrentObservers() {
        stopAudioSessionWatchdog()
        stopListeningSegment()
        flushListeningDuration()
        resetListeningProgress()
        if let timeObserver {
            player?.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        if let failureObserver {
            NotificationCenter.default.removeObserver(failureObserver)
        }
        failureObserver = nil
        itemStatusObserver = nil
        timeControlStatusObserver = nil
        playbackConfirmationWorkItem?.cancel()
        playbackConfirmationWorkItem = nil
        failureAutoSkipWorkItem?.cancel()
        failureAutoSkipWorkItem = nil
        playbackStallWorkItem?.cancel()
        playbackStallWorkItem = nil
        playbackConfirmed = false
        pendingThirdPartyVIPNotice = nil
        lastPublishedProgress = -1
    }

    private func resetListeningProgress() {
        lastListeningProgress = nil
        lastListeningSongKey = nil
    }

    private func isBilibiliAudioHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "bilivideo.com" || host.hasSuffix(".bilivideo.com")
            || host == "bilivideo.cn" || host.hasSuffix(".bilivideo.cn")
    }

    private func startListeningSegment() {
        guard listeningSegmentStartedUptime == nil else { return }
        listeningSegmentStartedUptime = ProcessInfo.processInfo.systemUptime
    }

    private func stopListeningSegment() {
        guard let started = listeningSegmentStartedUptime else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = max(0, now - started)
        if elapsed > 0 {
            pendingListeningDuration += elapsed
        }
        listeningSegmentStartedUptime = nil
        flushListeningDuration()
    }

    private func recordListeningProgress(at playbackTime: TimeInterval, player: AVPlayer) {
        guard isPlaying,
              player.timeControlStatus == .playing else {
            stopListeningSegment()
            resetListeningProgress()
            return
        }

        startListeningSegment()
        // 统计真实播放经过的时间，而不是歌曲进度变化。这样拖动、循环、
        // 切歌和同一首歌反复测试都不会把统计值重复计算。
        if let started = listeningSegmentStartedUptime {
            let now = ProcessInfo.processInfo.systemUptime
            let elapsed = max(0, now - started)
            if elapsed > 0 {
                pendingListeningDuration += elapsed
                listeningSegmentStartedUptime = now
            }
        }
        let uptime = ProcessInfo.processInfo.systemUptime
        if uptime - lastListeningPublishUptime >= 15 {
            flushListeningDuration()
        }
    }

    private func flushListeningDuration() {
        guard pendingListeningDuration > 0 else { return }
        listeningDuration += pendingListeningDuration
        pendingListeningDuration = 0
        let value = max(0, listeningDuration)
        defaults.set(value, forKey: Self.listeningDurationKey)
        lastListeningPublishUptime = ProcessInfo.processInfo.systemUptime
    }

    /// 均衡器通过 AVAudioMix 的音频处理 tap 工作，不改动 URL、队列或播放器状态。
    /// 曲目切换和开关均复用这里的挂载流程，避免让网络请求跑到主线程。
    private func applyEqualizerToCurrentItem() {
        guard let item = player?.currentItem else { return }
        configureEqualizer(for: item)
    }

    private func configureEqualizer(for item: AVPlayerItem) {
        guard BeansEqualizer.shared.isEnabled else {
            item.audioMix = nil
            return
        }

        let asset = item.asset
        asset.loadValuesAsynchronously(forKeys: ["tracks"]) { [weak self, weak item, weak asset] in
            guard let self, let item, let asset else { return }
            var error: NSError?
            guard asset.statusOfValue(forKey: "tracks", error: &error) == .loaded,
                  let track = asset.tracks(withMediaType: .audio).first,
                  let mix = BeansEqualizer.shared.makeAudioMix(for: track) else {
                return
            }
            self.performOnMain { [weak self, weak item] in
                guard let self,
                      let item,
                      self.player?.currentItem === item,
                      BeansEqualizer.shared.isEnabled else { return }
                item.audioMix = mix
            }
        }
    }

    private func thirdPartyVIPNotice(for song: Song, sourceTitle: String) -> ThirdPartyVIPNotice? {
        guard song.isVIP else { return nil }
        guard defaults.object(forKey: thirdPartyVIPNoticeKey) as? Bool ?? true else { return nil }
        guard !hasMembership(for: song.source) else { return nil }
        let sourceName = sourceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = sourceName.isEmpty ? "第三方音源" : "第三方音源「\(sourceName)」"
        return ThirdPartyVIPNotice(
            songKey: song.identityKey,
            message: "当前账号未识别到对应会员，《\(song.name)》已通过\(suffix)播放"
        )
    }

    private func showPendingThirdPartyVIPNoticeIfNeeded() {
        guard let notice = pendingThirdPartyVIPNotice else { return }
        guard currentSong?.identityKey == notice.songKey else {
            pendingThirdPartyVIPNotice = nil
            return
        }
        guard defaults.object(forKey: thirdPartyVIPNoticeKey) as? Bool ?? true else {
            pendingThirdPartyVIPNotice = nil
            return
        }
        Task { @MainActor in
            ToastCenter.shared.show(notice.message)
        }
        pendingThirdPartyVIPNotice = nil
    }

    private func hasMembership(for source: SongSource) -> Bool {
        switch source {
        case .qq:
            return QQMusicAuth.shared.vipBadge != nil
        case .kugou:
            return KugouMusicAuth.shared.vipBadge != nil
        case .netease:
            guard let data = defaults.data(forKey: "beans.user"),
                  let user = try? JSONDecoder().decode(NetEaseUser.self, from: data) else {
                return false
            }
            return user.vipBadge != nil
        case .kuwo, .migu, .qishui:
            return false
        case .bilibili, .bodian, .webdav:
            return false
        }
    }

    private func configureAudioSession() {
        if Self.applyAudioMixPreference(mixesWithOthers) {
            sessionConfigured = true
        } else {
            sessionConfigured = false
        }
    }

    @discardableResult
    static func applyAudioMixPreference(_ mixesWithOthers: Bool, activate: Bool = true) -> Bool {
        do {
            let session = AVAudioSession.sharedInstance()
            // 「与其他音频同时播放」开关：开启时 mixWithOthers，打开其他音频软件也能继续播放；关闭则自动暂停
            let options: AVAudioSession.CategoryOptions = mixesWithOthers ? [.mixWithOthers] : []
            let policy: AVAudioSession.RouteSharingPolicy = mixesWithOthers ? .default : .longFormAudio
            try session.setCategory(.playback, mode: .default, policy: policy, options: options)
            if activate {
                try session.setActive(true)
            }
            if mixesWithOthers, !session.categoryOptions.contains(.mixWithOthers) {
                return false
            }
            return true
        } catch {
            return false
        }
    }

    /// 延后初始化系统音频服务，降低自签安装后首次启动时的兼容性风险。
    /// 播放真正开始前由 setupPlayer 兜底调用，因此不会影响播放器功能。
    private func prepareForSystemPlayback() {
        guard !systemPlaybackPrepared else { return }
        systemPlaybackPrepared = true
        observeInterruptions()
        observeRouteChanges()
        setupRemoteCommands()
    }

    private func observeRouteChanges() {
        guard !routeObserverInstalled else { return }
        routeObserverInstalled = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance()
        )
    }

    /// 输出设备变化（插拔耳机 / 切换扬声器 / 来电路由等）后重新激活会话，避免播放无声
    @objc private func handleRouteChange(_ notification: Notification) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.handleRouteChange(notification)
            }
            return
        }
        sessionConfigured = false
        if isPlaying || player?.timeControlStatus == .playing {
            rememberAudioPlaybackIntent()
        }
        if shouldResumeAfterAudioLoss || isPlaying || player?.timeControlStatus == .playing {
            scheduleAudioRecovery(reason: "音频路由变化", delay: 0.12)
        }
    }

    // MARK: - 来电/中断处理

    private func observeInterruptions() {
        guard !interruptionObserverInstalled else { return }
        interruptionObserverInstalled = true
        let session = AVAudioSession.sharedInstance()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: session
        )
        guard !secondaryAudioHintObserverInstalled else { return }
        secondaryAudioHintObserverInstalled = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSecondaryAudioHint(_:)),
            name: AVAudioSession.silenceSecondaryAudioHintNotification,
            object: session
        )
        guard !mediaServicesObserverInstalled else { return }
        mediaServicesObserverInstalled = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMediaServicesReset(_:)),
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: nil
        )
        guard !applicationAudioObserverInstalled else { return }
        applicationAudioObserverInstalled = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleApplicationWillResignActive(_:)),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleApplicationDidBecomeActive(_:)),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleApplicationDidEnterBackground(_:)),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.handleInterruption(notification)
            }
            return
        }
        guard let info = notification.userInfo,
              let rawValue = info[AVAudioSessionInterruptionTypeKey] else { return }
        let rawType: UInt
        if let number = rawValue as? NSNumber {
            rawType = number.uintValue
        } else if let value = rawValue as? UInt {
            rawType = value
        } else {
            return
        }
        guard let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began:
            interruptionResumeWorkItem?.cancel()
            interruptionResumeWorkItem = nil
            interruptionInProgress = true
            rememberAudioPlaybackIntent()
            // 混音模式下系统可能只暂停 AVPlayer 而不改变我们的状态；恢复统一交给
            // 结束通知和次级音频提示，避免在系统仍占用音频会话时抢先播放。
            if !mixesWithOthers {
                isPlaying = false
                stopListeningSegment()
                appleAppPlayer?.pause()
                player?.pause()
                updateNowPlaying()
            } else {
                sessionConfigured = false
                scheduleAudioRecovery(reason: "mixed audio interruption", delay: 0.2)
                refreshNowPlayingOwnership()
            }
        case .ended:
            sessionConfigured = false
            guard interruptionInProgress || shouldResumeAfterAudioLoss else { return }
            scheduleAudioRecovery(reason: "系统音频中断结束", delay: 0.18)
        @unknown default:
            break
        }
    }

    /// 开启混音后，视频/语音类音频通常只发送这个通知，不发送完整 interruption ended 回调。
    @objc private func handleSecondaryAudioHint(_ notification: Notification) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.handleSecondaryAudioHint(notification)
            }
            return
        }
        guard mixesWithOthers else { return }
        let rawValue = notification.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey]
        let rawType: UInt?
        if let number = rawValue as? NSNumber {
            rawType = number.uintValue
        } else {
            rawType = rawValue as? UInt
        }
        // 系统定义 began=1、ended=0；使用原始值兼容旧系统 SDK。
        if rawType == 1 {
            rememberAudioPlaybackIntent()
            sessionConfigured = false
            scheduleAudioRecovery(reason: "次级音频开始", delay: 0.12)
            refreshNowPlayingOwnership()
        } else {
            sessionConfigured = false
            scheduleAudioRecovery(reason: "次级音频结束", delay: 0.12)
        }
    }

    @objc private func handleMediaServicesReset(_ notification: Notification) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.handleMediaServicesReset(notification)
            }
            return
        }
        sessionConfigured = false
        guard currentSong != nil else { return }
        rememberAudioPlaybackIntent()
        scheduleAudioRecovery(reason: "系统音频服务重置", delay: 0.2)
    }

    @objc private func handleApplicationWillResignActive(_ notification: Notification) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.handleApplicationWillResignActive(notification)
            }
            return
        }
        guard isPlaying || player?.timeControlStatus == .playing else { return }
        rememberAudioPlaybackIntent()
    }

    @objc private func handleApplicationDidEnterBackground(_ notification: Notification) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.handleApplicationDidEnterBackground(notification)
            }
            return
        }
        applicationIsInBackground = true
        guard currentSong != nil,
              isPlaying || shouldResumeAfterAudioLoss || player?.timeControlStatus == .playing else { return }
        rememberAudioPlaybackIntent()
        sessionConfigured = false
        scheduleAudioRecovery(reason: "进入后台保持播放", delay: 0.25)
    }

    @objc private func handleApplicationDidBecomeActive(_ notification: Notification) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.handleApplicationDidBecomeActive(notification)
            }
            return
        }
        applicationIsInBackground = false
        guard currentSong != nil else { return }
        sessionConfigured = false
        if shouldResumeAfterAudioLoss || isPlaying || player?.timeControlStatus == .playing {
            scheduleAudioRecovery(reason: "应用重新激活", delay: 0.12)
        }
    }

    private func rememberAudioPlaybackIntent() {
        guard currentSong != nil else { return }
        let active = isPlaying || player?.timeControlStatus == .playing || player?.rate != 0
        if active {
            shouldResumeAfterAudioLoss = true
            wasPlayingBeforeInterruption = true
        }
        audioLossInProgress = true
    }

    private func clearAudioRecoveryIntent() {
        shouldResumeAfterAudioLoss = false
        audioLossInProgress = false
        interruptionInProgress = false
        wasPlayingBeforeInterruption = false
        audioRecoveryWorkItem?.cancel()
        audioRecoveryWorkItem = nil
        interruptionResumeWorkItem?.cancel()
        interruptionResumeWorkItem = nil
    }

    /// 混音播放时，部分应用既不发送完整中断通知，也会暂停 AVPlayer 的时间回调。
    /// 用主线程定时器补足这条通知链，同时重新发布系统正在播放信息。
    private func startAudioSessionWatchdogIfNeeded() {
        guard mixesWithOthers,
              currentSong != nil,
              audioSessionWatchdogTimer == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.performOnMain { [weak self] in
                self?.handleAudioSessionWatchdogTick()
            }
        }
        audioSessionWatchdogTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopAudioSessionWatchdog() {
        audioSessionWatchdogTimer?.invalidate()
        audioSessionWatchdogTimer = nil
    }

    private func handleAudioSessionWatchdogTick() {
        guard mixesWithOthers, currentSong != nil else {
            stopAudioSessionWatchdog()
            return
        }
        guard let currentPlayer = player else {
            // build82：Apple 应用内播放没有 AVPlayer，只重申
            // 锁屏信息，别把看门狗停掉后锁屏被别的 App 抢走。
            if isAppleAppPlayerActive {
                let uptime = ProcessInfo.processInfo.systemUptime
                if isPlaying,
                   uptime - lastNowPlayingRefreshUptime >= 0.6 {
                    lastNowPlayingRefreshUptime = uptime
                    refreshNowPlayingOwnership()
                }
                return
            }
            stopAudioSessionWatchdog()
            return
        }

        let itemReady = currentPlayer.currentItem?.status == .readyToPlay
        let playerIsPlaying = currentPlayer.timeControlStatus == .playing
        let playerIsPaused = currentPlayer.timeControlStatus == .paused

        if playerIsPaused, itemReady, (!interruptionInProgress || mixesWithOthers) {
            if !shouldResumeAfterAudioLoss {
                rememberAudioPlaybackIntent()
            }
            if isPlaying {
                isPlaying = false
                stopListeningSegment()
                refreshNowPlayingOwnership()
            }
        }

        let session = AVAudioSession.sharedInstance()
        if !session.categoryOptions.contains(.mixWithOthers) {
            sessionConfigured = Self.applyAudioMixPreference(true)
        }
        let otherAudioIsActive = session.isOtherAudioPlaying || session.secondaryAudioShouldBeSilencedHint
        if shouldResumeAfterAudioLoss,
           !playerIsPlaying,
           itemReady,
           (mixesWithOthers || !otherAudioIsActive) {
            scheduleAudioRecovery(reason: "外部音频结束", delay: 0)
        }

        // 其它应用可能已经覆盖系统唯一的 Now Playing 槽位；播放期间持续重发，
        // 结束后也能立即恢复封面、控制中心和灵动岛内容。
        if playerIsPlaying || (shouldResumeAfterAudioLoss && !otherAudioIsActive) {
            let uptime = ProcessInfo.processInfo.systemUptime
            if uptime - lastNowPlayingRefreshUptime >= 0.6 {
                lastNowPlayingRefreshUptime = uptime
                refreshNowPlayingOwnership()
            }
        }
    }

    private func scheduleAudioRecovery(reason: String, delay: TimeInterval, attempt: Int = 0) {
        guard currentSong != nil else { return }
        guard shouldResumeAfterAudioLoss || isPlaying || player?.timeControlStatus == .playing else { return }
        audioRecoveryWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.recoverAudioSession(reason: reason, attempt: attempt)
        }
        audioRecoveryWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func recoverAudioSession(reason: String, attempt: Int) {
        guard currentSong != nil else { return }
        let session = AVAudioSession.sharedInstance()
        if !mixesWithOthers,
           session.isOtherAudioPlaying || session.secondaryAudioShouldBeSilencedHint {
            scheduleAudioRecovery(
                reason: reason,
                delay: min(0.8, 0.18 + Double(attempt) * 0.08),
                attempt: attempt + 1
            )
            return
        }

        sessionConfigured = false
        guard Self.applyAudioMixPreference(mixesWithOthers) else {
            scheduleAudioRecovery(reason: reason, delay: 0.35, attempt: attempt + 1)
            return
        }

        // build82：Apple 应用内播放时 AVPlayer 本来就是 nil，
        // 恢复时直接让它续播，别误判成播放器没了而整首重载。
        if isAppleAppPlayerActive, let applePlayer = appleAppPlayer {
            applePlayer.play()
            isPlaying = true
            isBuffering = !appleAppPlayerConfirmed
            if !appleAppPlayerConfirmed {
                appleAppPlayerStartedAt = Date()
            }
            appleAppPlayerPausedSince = nil
            startAppleAppPlayerTimer(generation: loadGeneration)
            startListeningSegment()
            audioLossInProgress = false
            shouldResumeAfterAudioLoss = false
            interruptionInProgress = false
            wasPlayingBeforeInterruption = false
            startAudioSessionWatchdogIfNeeded()
            refreshNowPlayingOwnership()
            return
        }
        guard let currentPlayer = player else {
            let resume = progress
            clearAudioRecoveryIntent()
            loadCurrent(resumeAt: resume)
            return
        }
        if currentPlayer.currentItem == nil || currentPlayer.currentItem?.status == .failed {
            let resume = progress
            clearAudioRecoveryIntent()
            loadCurrent(resumeAt: resume)
            return
        }

        currentPlayer.playImmediately(atRate: Float(rate))
        isPlaying = true
        startListeningSegment()
        isBuffering = false
        audioLossInProgress = false
        shouldResumeAfterAudioLoss = false
        interruptionInProgress = false
        wasPlayingBeforeInterruption = false
        startAudioSessionWatchdogIfNeeded()
        refreshNowPlayingOwnership()
    }

    // MARK: - 播放历史与统计

    private func pushHistory(_ song: Song) {
        history.removeAll { $0.identityKey == song.identityKey }
        history.insert(song, at: 0)
        if history.count > 50 {
            history = Array(history.prefix(50))
        }
        if let data = try? JSONEncoder().encode(history) {
            defaults.set(data, forKey: historyKey)
        }
    }

    private func loadHistory() {
        guard let data = defaults.data(forKey: historyKey),
              let saved = try? JSONDecoder().decode([Song].self, from: data) else { return }
        history = saved
    }

    private func bumpPlayCount(_ song: Song) {
        playCounts[song.identityKey, default: 0] += 1
        if let data = try? JSONEncoder().encode(playCounts) {
            defaults.set(data, forKey: countsKey)
        }
    }

    private func loadPlayCounts() {
        guard let data = defaults.data(forKey: countsKey),
              let saved = try? JSONDecoder().decode([String: Int].self, from: data) else { return }
        playCounts = saved
    }

    private func savePersistedPlaybackState() {
        guard !queue.isEmpty, queue.indices.contains(currentIndex) else {
            defaults.removeObject(forKey: playbackStateKey)
            return
        }
        let state = PersistedPlaybackState(
            queue: queue,
            currentIndex: currentIndex,
            progress: progress,
            duration: duration,
            savedAt: Date()
        )
        let defaults = self.defaults
        let key = playbackStateKey
        playbackPersistenceQueue.async {
            guard let data = try? JSONEncoder().encode(state) else { return }
            defaults.set(data, forKey: key)
        }
    }

    private func restorePersistedPlaybackState() {
        guard let data = defaults.data(forKey: playbackStateKey),
              let saved = try? JSONDecoder().decode(PersistedPlaybackState.self, from: data),
              !saved.queue.isEmpty else { return }
        queue = saved.queue
        currentIndex = min(max(saved.currentIndex, 0), saved.queue.count - 1)
        duration = max(saved.duration, currentSong?.duration ?? 0)
        progress = max(0, min(saved.progress, max(duration, currentSong?.duration ?? 0)))
        isPlaying = false
        isBuffering = false
        loadFailed = false
        buildPlayOrder()
    }

    /// 听歌排行：按播放次数排序的前几首
    var topPlayed: [(song: Song, count: Int)] {
        var result: [(song: Song, count: Int)] = []
        for (key, count) in playCounts {
            if let song = history.first(where: { $0.identityKey == key }) {
                result.append((song, count))
            }
        }
        return result.sorted { $0.count > $1.count }.prefix(8).map { $0 }
    }

    // MARK: - 系统正在播放

    private func updateNowPlaying() {
        guard !CiliCiliRuntime.hasActivePlayback else { return }
        guard nowPlayingEnabled else {
            clearNowPlayingInfo()
            return
        }
        guard let song = currentSong else { return }
        if lockLyricSongKey != song.identityKey {
            loadLockLyrics(for: song)
        }
        let lyric = lockLyricSongKey == song.identityKey ? lockLyricText : nil
        let sameSong = nowPlayingSongKey == song.identityKey
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: lyric ?? song.name,
            MPMediaItemPropertyArtist: lyric == nil ? song.artists : "\(song.name) · \(song.artists)",
            MPMediaItemPropertyAlbumTitle: song.album,
            MPMediaItemPropertyPlaybackDuration: max(duration, song.duration),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: progress,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if sameSong, let artwork = nowPlayingInfo[MPMediaItemPropertyArtwork] {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        if let artworkURL = CustomSongCoverStore.shared.url(for: song) ?? song.coverURL {
            let artworkKey = song.identityKey + "|" + artworkURL.absoluteString
            if let cached = Self.nowPlayingArtworkCache.object(forKey: artworkURL as NSURL) {
                info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: cached.size) { _ in cached }
            } else if lastNowPlayingArtworkKey != artworkKey {
                lastNowPlayingArtworkKey = artworkKey
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    let image: UIImage?
                    if artworkURL.isFileURL {
                        image = CustomCoverMedia.systemArtworkImage(at: artworkURL)
                    } else if let data = try? Data(contentsOf: artworkURL) {
                        image = UIImage(data: data)
                    } else {
                        image = nil
                    }
                    if let image {
                        Self.nowPlayingArtworkCache.setObject(image, forKey: artworkURL as NSURL)
                        let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                        DispatchQueue.main.async {
                            guard let self,
                                  self.currentSong?.identityKey == song.identityKey,
                                  (CustomSongCoverStore.shared.url(for: song) ?? song.coverURL) == artworkURL else { return }
                            guard self.nowPlayingEnabled else { return }
                            self.nowPlayingSongKey = song.identityKey
                            self.nowPlayingInfo[MPMediaItemPropertyArtwork] = artwork
                            self.publishNowPlayingInfo()
                        }
                    }
                }
            }
            for (key, artwork) in lockScreenArtwork.artwork(sourceURL: artworkURL) { info[key] = artwork }
        } else {
            lastNowPlayingArtworkKey = nil
        }
        nowPlayingSongKey = song.identityKey
        nowPlayingInfo = info
        publishNowPlayingInfo()
    }

    private func loadLockLyrics(for song: Song) {
        lockLyricSongKey = song.identityKey
        lockLyricLines = []
        lockLyricText = nil
        Task { [weak self] in
            let raw: String?
            switch song.source {
            case .netease:
                raw = (try? await NetEaseAPI.shared.lyric(id: song.id)) ?? nil
            case .qq:
                if let mid = song.qqMid {
                    raw = (try? await QQMusicAPI.shared.lyric(songmid: mid)) ?? nil
                } else { raw = nil }
            case .kugou:
                raw = await KugouMusicAPI.shared.lyric(hash: song.kugouHash ?? "", duration: song.duration)
            case .qishui:
                raw = (try? await QishuiAPI.shared.lyric(for: song)) ?? nil
            case .bodian:
                if let bodianID = song.bodianID {
                    raw = (try? await BodianMusicAPI.shared.lyricText(musicID: bodianID)) ?? nil
                } else { raw = nil }
            case .kuwo, .migu:
                // build70：锁屏歌词此前没接酷我/咪咕本平台歌词，只能靠
                // 跨平台兜底，DJ 版等时长差大的直接没锁屏歌词。
                raw = (try? await AdditionalCatalogSearchAPI.lyric(for: song)) ?? nil
            default:
                raw = nil
            }
            // 本平台没歌词时跨平台找同名歌词兜底，锁屏和播放页一致。
            let resolvedRaw: String?
            if let raw, !raw.isEmpty, LyricParser.parse(raw).contains(where: { !$0.text.isEmpty }) {
                resolvedRaw = raw
            } else {
                resolvedRaw = await CrossPlatformLyricFallback.lyric(for: song)
            }
            guard let self, self.lockLyricSongKey == song.identityKey,
                  let raw = resolvedRaw, !raw.isEmpty else { return }
            await MainActor.run {
                guard self.lockLyricSongKey == song.identityKey else { return }
                self.lockLyricLines = LyricParser.parse(raw).filter { !$0.text.isEmpty }
                self.refreshLockLyric(at: self.progress)
            }
        }
    }

    /// Only Title/Artist change; artwork and other fields stay as published.
    private func refreshLockLyric(at seconds: Double) {
        guard let song = currentSong, lockLyricSongKey == song.identityKey,
              !lockLyricLines.isEmpty, nowPlayingSongKey == song.identityKey else { return }
        // build57：锁屏歌词和播放页共用用户校准偏移（此前锁屏用原始
        // 进度，用户调了偏移后锁屏和播放页对不上）。
        let effective = LyricTiming.effectiveProgress(seconds)
        let current = lockLyricLines.last(where: { $0.time <= effective })?.text
        guard current != lockLyricText else { return }
        lockLyricText = current
        nowPlayingInfo[MPMediaItemPropertyTitle] = current ?? song.name
        nowPlayingInfo[MPMediaItemPropertyArtist] = current == nil
            ? song.artists : "\(song.name) · \(song.artists)"
        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = seconds
        publishNowPlayingInfo()
    }

    /// 混音播放时只更新锁屏所需的轻量字段，避免重复下载或解码封面。
    /// 系统的 Now Playing 信息是全局单例，其他音乐 App 播放后需要重新声明当前内容。
    private func refreshNowPlayingOwnership() {
        guard nowPlayingEnabled, let song = currentSong else { return }
        guard nowPlayingSongKey == song.identityKey, !nowPlayingInfo.isEmpty else {
            updateNowPlaying()
            return
        }
        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = progress
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? rate : 0.0
        nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = max(duration, song.duration)
        if let artworkURL = CustomSongCoverStore.shared.url(for: song) ?? song.coverURL,
           let cached = Self.nowPlayingArtworkCache.object(forKey: artworkURL as NSURL) {
            nowPlayingInfo[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: cached.size) { _ in cached }
        }
        publishNowPlayingInfo()
    }

    private func publishNowPlayingInfo() {
        guard !CiliCiliRuntime.hasActivePlayback else { return }
        guard nowPlayingEnabled, !nowPlayingInfo.isEmpty else { return }
        if isPlaying {
            let center = MPRemoteCommandCenter.shared()
            center.nextTrackCommand.isEnabled = true
            center.previousTrackCommand.isEnabled = true
            center.skipForwardCommand.isEnabled = false
            center.skipBackwardCommand.isEnabled = false
            UIApplication.shared.beginReceivingRemoteControlEvents()
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
        Task { @MainActor in BeansNowPlayingLiveActivity.shared.update(song: self.currentSong, isPlaying: self.isPlaying) }
    }

    private func clearNowPlayingInfo() {
        lockLyricLines = []
        lockLyricSongKey = nil
        lockLyricText = nil
        lastNowPlayingArtworkKey = nil
        nowPlayingSongKey = nil
        nowPlayingInfo = [:]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        Task { @MainActor in BeansNowPlayingLiveActivity.shared.update(song: nil, isPlaying: false) }
    }

    func refreshLockScreenArtwork() { updateNowPlaying() }

    private func setupRemoteCommands() {
        guard !remoteCommandsInstalled else { return }
        remoteCommandsInstalled = true
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.performOnMain { [weak self] in
                guard let self else { return }
                guard !CiliCiliRuntime.hasActivePlayback else { return }
                guard self.ensurePlaybackAllowed() else { return }
                self.clearAudioRecoveryIntent()
                if self.isAppleAppPlayerActive, let applePlayer = self.appleAppPlayer {
                    if applePlayer.playbackState == .stopped {
                        self.appleAppPlayerConfirmed = false
                        self.progress = 0
                        self.lyricProgress = 0
                    }
                    applePlayer.play()
                    self.isBuffering = !self.appleAppPlayerConfirmed
                    if !self.appleAppPlayerConfirmed {
                        self.appleAppPlayerStartedAt = Date()
                    }
                    self.appleAppPlayerPausedSince = nil
                    self.startAppleAppPlayerTimer(generation: self.loadGeneration)
                } else {
                    self.player?.playImmediately(atRate: Float(self.rate))
                }
                self.isPlaying = true
                self.startListeningSegment()
                self.updateNowPlaying()
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.performOnMain { [weak self] in
                guard let self else { return }
                guard !CiliCiliRuntime.hasActivePlayback else { return }
                self.clearAudioRecoveryIntent()
                self.isPlaying = false
                self.isBuffering = false
                self.stopListeningSegment()
                self.appleAppPlayer?.pause()
                self.player?.pause()
                self.stopAudioSessionWatchdog()
                self.updateNowPlaying()
            }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            self?.performOnMain { [weak self] in
                guard !CiliCiliRuntime.hasActivePlayback else { return }
                self?.next()
            }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            self?.performOnMain { [weak self] in
                guard !CiliCiliRuntime.hasActivePlayback else { return }
                self?.previous()
            }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.performOnMain { [weak self] in
                guard !CiliCiliRuntime.hasActivePlayback else { return }
                self?.togglePlayPause()
            }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self?.performOnMain { [weak self] in
                guard !CiliCiliRuntime.hasActivePlayback else { return }
                self?.seek(to: event.positionTime)
            }
            return .success
        }
    }

    // MARK: - 与其他音频同时播放

    /// 与其他 App 音频混合播放。此开关与锁屏/灵动岛显示相互独立。
    var mixesWithOthers: Bool {
        get { defaults.object(forKey: audioMixKey) as? Bool ?? false }
        set { setMixesWithOthers(newValue) }
    }

    /// 更新混音会话后立即重申系统正在播放信息，避免混音开关影响锁屏和灵动岛显示。
    func setMixesWithOthers(_ enabled: Bool) {
        defaults.set(enabled, forKey: audioMixKey)
        sessionConfigured = false
        configureAudioSession()
        if enabled, isPlaying || player?.timeControlStatus == .playing {
            startAudioSessionWatchdogIfNeeded()
        } else if !enabled {
            stopAudioSessionWatchdog()
        }
        updateNowPlaying()
    }

    /// 独立控制锁屏和灵动岛的系统正在播放信息，不影响与其他音频混合播放。
    var nowPlayingEnabled: Bool {
        get { defaults.object(forKey: nowPlayingEnabledKey) as? Bool ?? true }
        set { setNowPlayingEnabled(newValue) }
    }

    func setNowPlayingEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: nowPlayingEnabledKey)
        if enabled {
            updateNowPlaying()
        } else {
            clearNowPlayingInfo()
        }
    }

}
