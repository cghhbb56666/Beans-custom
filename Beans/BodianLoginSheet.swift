import SwiftUI

/// 波点音乐扫码登录：用波点音乐 App 扫码确认，session 保存在本机。
struct BodianLoginSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var api = BodianMusicAPI.shared

    @State private var scanURL: URL?
    @State private var statusText = "正在生成二维码…"
    @State private var failed = false
    @State private var pollTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 18) {
            Capsule()
                .fill(Color.beansComment.opacity(0.3))
                .frame(width: 38, height: 4)
                .padding(.top, 12)

            HStack {
                Text("登录波点音乐")
                    .font(BeansFont.appFont(20, .bold))
                    .foregroundStyle(Color.beansLabel)
                Spacer()
                Button {
                    BeansHaptics.tap()
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(Color.beansComment)
                }
                .buttonStyle(GlassPressButtonStyle(scale: 0.9))
            }
            .padding(.horizontal, 24)

            if api.isLoggedIn {
                VStack(spacing: 14) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(Color.green)
                    Text("已登录：\(api.nickname)")
                        .font(BeansFont.appFont(15, .semibold))
                        .foregroundStyle(Color.beansLabel)
                    GlassButton(title: "退出登录", systemName: "rectangle.portrait.and.arrow.right") {
                        api.logout()
                        startLogin()
                    }
                }
                .padding(.top, 30)
            } else {
                ZStack {
                    if let scanURL {
                        QRCodeView(text: scanURL.absoluteString)
                    } else {
                        ProgressView()
                    }
                    if failed {
                        VStack(spacing: 10) {
                            Image(systemName: "arrow.clockwise.circle.fill")
                                .font(.system(size: 34))
                            GlassButton(title: "刷新二维码", systemName: "arrow.clockwise", prominent: true) {
                                startLogin()
                            }
                        }
                        .foregroundStyle(Color.beansLabel)
                        .frame(width: 210, height: 210)
                        .background(.black.opacity(0.55))
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
                .frame(width: 250, height: 250)
                .padding(18)
                .background { BeansSurface(shape: RoundedRectangle(cornerRadius: 30, style: .continuous)) }
                .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))

                Text(statusText)
                    .font(BeansFont.appFont(13))
                    .foregroundStyle(Color.beansComment)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            Spacer()
        }
        .onAppear { if !api.isLoggedIn { startLogin() } }
        .onDisappear { pollTask?.cancel() }
    }

    private func startLogin() {
        pollTask?.cancel()
        failed = false
        scanURL = nil
        statusText = "正在生成二维码…"
        pollTask = Task { @MainActor in
            do {
                let qr = try await api.qrCode()
                scanURL = qr.scanURL
                statusText = "用波点音乐 App 扫码登录"
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    switch try await api.pollQRCode(qr.key) {
                    case .waiting:
                        continue
                    case .scanned:
                        statusText = "已扫码，请在波点音乐里确认"
                    case .expired:
                        failed = true
                        statusText = "二维码已过期，请刷新"
                        return
                    case .confirmed:
                        statusText = "登录成功"
                        dismiss()
                        return
                    }
                }
            } catch {
                if !Task.isCancelled {
                    failed = true
                    statusText = "二维码生成失败：\(error.localizedDescription)"
                }
            }
        }
    }
}
