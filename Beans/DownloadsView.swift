import SwiftUI
import AVFoundation

// MARK: - 已下载音乐（Documents/BeansDownloads，单曲与批量下载都存这里）

struct DownloadsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var files: [URL] = []
    @State private var player: AVPlayer?
    @State private var playingURL: URL?
    @State private var isPlaying = false
    @State private var shareFile: ShareFileItem?
    @State private var endObserver: NSObjectProtocol?

    var body: some View {
        NavigationView {
            Group {
                if files.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 40))
                            .foregroundStyle(Color.beansComment)
                        Text("还没有下载的音乐")
                            .font(BeansFont.appFont(16, .semibold))
                            .foregroundStyle(Color.beansLabel)
                        Text("在歌曲或播放页点下载，下载好的歌会出现在这里")
                            .font(BeansFont.appFont(13))
                            .foregroundStyle(Color.beansComment)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(files, id: \.path) { url in
                            HStack(spacing: 12) {
                                Image(systemName: playingURL == url && isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                    .font(.system(size: 30))
                                    .foregroundStyle(Color.beansAmber)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(url.deletingPathExtension().lastPathComponent)
                                        .font(BeansFont.appFont(15, .medium))
                                        .foregroundStyle(Color.beansLabel)
                                        .lineLimit(2)
                                    Text("\(url.pathExtension.uppercased()) · \(fileSizeText(url))")
                                        .font(BeansFont.appFont(12))
                                        .foregroundStyle(Color.beansComment)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { togglePlay(url) }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    deleteFile(url)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                Button {
                                    shareFile = ShareFileItem(url: url)
                                } label: {
                                    Label("分享", systemImage: "square.and.arrow.up")
                                }
                                .tint(.blue)
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("已下载（\(files.count)）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .onAppear { reload() }
        .onDisappear { stop() }
        .sheet(item: $shareFile) { item in
            ShareSheet(items: [item.url])
        }
    }

    private func reload() {
        let dir = DownloadManager.downloadsDirectory
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        files = contents
            .filter { ["mp3", "flac", "m4a", "aac", "wav", "ogg", "ape", "wma"].contains($0.pathExtension.lowercased()) }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
    }

    private func fileSizeText(_ url: URL) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    private func togglePlay(_ url: URL) {
        if playingURL == url, let player {
            if isPlaying {
                player.pause()
                isPlaying = false
            } else {
                player.play()
                isPlaying = true
            }
            return
        }
        stop()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        let item = AVPlayerItem(url: url)
        let newPlayer = AVPlayer(playerItem: item)
        player = newPlayer
        playingURL = url
        isPlaying = true
        newPlayer.play()
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { _ in
            // 一首播完自动播下一首（列表顺序）
            if let index = files.firstIndex(of: url), index + 1 < files.count {
                togglePlay(files[index + 1])
            } else {
                isPlaying = false
            }
        }
    }

    private func stop() {
        player?.pause()
        player = nil
        playingURL = nil
        isPlaying = false
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }

    private func deleteFile(_ url: URL) {
        if playingURL == url { stop() }
        try? FileManager.default.removeItem(at: url)
        reload()
    }
}
