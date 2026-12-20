import SwiftUI

/// 插件平台登录页：方法由插件 auth@1 声明（扫码 / 网页 / 短信），
/// 照 Coda 的登录流程。登录成功后凭据存本地，重启自动恢复。
struct PluginLoginSheet: View {
    let platformID: String
    @ObservedObject private var registry = PluginPlatformRegistry.shared
    @ObservedObject private var pluginInterface = PluginInterface.shared
    @Environment(\.dismiss) private var dismiss

    @State private var qrImage: UIImage?
    @State private var qrKey: String?
    @State private var prompt = ""
    @State private var status = ""
    @State private var busy = false
    @State private var phone = ""
    @State private var smsCode = ""
    @State private var pollTask: Task<Void, Never>?

    private var platform: PluginPlatformRegistry.Platform? {
        registry.platform(id: platformID)
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 18) {
                    if let platform {
                        Text(platform.name)
                            .font(BeansFont.appFont(20, .bold))
                            .foregroundStyle(Color.beansLabel)
                        if platform.hasPluginSession {
                            Text("已登录：\(platform.pluginNickname ?? "")")
                                .font(BeansFont.appFont(14))
                                .foregroundStyle(Color.beansComment)
                            Button(role: .destructive) {
                                Task {
                                    await registry.logout(platform)
                                    dismiss()
                                }
                            } label: {
                                Text("退出登录")
                                    .font(BeansFont.appFont(15, .semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 13)
                            }
                        } else {
                            loginBody(platform)
                        }
                        if !status.isEmpty {
                            Text(status)
                                .font(BeansFont.appFont(13))
                                .foregroundStyle(Color.beansAmber)
                                .multilineTextAlignment(.center)
                        }
                    } else {
                        Text("平台不存在（插件可能已卸载）")
                            .foregroundStyle(Color.beansComment)
                    }
                }
                .padding(20)
            }
            .background(GlassBackdrop())
            .navigationTitle("登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
        // 插件登录中打开的网页/页面在本页之上呈现（同 Coda 登录页承载方式）
        .sheet(item: Binding(
            get: { pluginInterface.webSession.flatMap { $0.isOverSignIn ? $0 : nil } },
            set: { if $0 == nil { pluginInterface.webSession?.cancel() } }
        )) { session in
            PluginWebSessionView(session: session)
                .interactiveDismissDisabled()
        }
        .sheet(item: Binding(
            get: { pluginInterface.page },
            set: { if $0 == nil { pluginInterface.page?.dismiss() } }
        )) { page in
            PluginWebPageView(page: page)
                .interactiveDismissDisabled()
        }
        .onAppear {
            if let platform { registry.beginLoginMarker(platform) }
        }
        .onDisappear {
            pollTask?.cancel()
            if let platform {
                if let qrKey { registry.cancelQR(platform, key: qrKey) }
                registry.endLoginMarker(platform)
            }
        }
    }

    @ViewBuilder
    private func loginBody(_ platform: PluginPlatformRegistry.Platform) -> some View {
        if !platform.runtimeReady {
            Text(platform.runtimeError ?? "插件正在启动，稍等一下再点登录")
                .font(BeansFont.appFont(13))
                .foregroundStyle(Color.beansComment)
        }
        if registry.hasAuth(platform, "createQr") {
            if let qrImage {
                Image(uiImage: qrImage)
                    .resizable()
                    .interpolation(.none)
                    .frame(width: 220, height: 220)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                Text(prompt.isEmpty ? "用\(platform.name) App 扫码并确认登录" : prompt)
                    .font(BeansFont.appFont(13))
                    .foregroundStyle(Color.beansComment)
                    .multilineTextAlignment(.center)
            }
            Button {
                startQR(platform)
            } label: {
                HStack {
                    if busy { ProgressView().controlSize(.small) }
                    Text(qrImage == nil ? "扫码登录" : "刷新二维码")
                        .font(BeansFont.appFont(15, .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }
            .buttonStyle(GlassPressButtonStyle(scale: 0.98))
            .disabled(busy)
        }
        if registry.hasAuth(platform, "webLogin") {
            Button {
                busy = true
                status = "正在打开登录页…"
                Task { @MainActor in
                    defer { busy = false }
                    do {
                        try await registry.webLogin(platform)
                        status = "登录成功"
                        dismiss()
                    } catch {
                        status = "登录没完成：\(error.localizedDescription)"
                    }
                }
            } label: {
                Text("网页登录")
                    .font(BeansFont.appFont(15, .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .contentShape(Rectangle())
            }
            .buttonStyle(GlassPressButtonStyle(scale: 0.98))
            .disabled(busy)
        }
        if registry.hasAuth(platform, "sendSmsCode"), registry.hasAuth(platform, "smsLogin") {
            VStack(spacing: 10) {
                TextField("手机号", text: $phone)
                    .keyboardType(.phonePad)
                    .textContentType(.telephoneNumber)
                    .padding(12)
                    .background { BeansGlass(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)) }
                HStack(spacing: 10) {
                    TextField("短信验证码", text: $smsCode)
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .padding(12)
                        .background { BeansGlass(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)) }
                    Button("发验证码") {
                        Task { @MainActor in
                            do {
                                try await registry.sendSMSCode(platform, phone: phone)
                                status = "验证码已发"
                            } catch {
                                status = "发码失败：\(error.localizedDescription)"
                            }
                        }
                    }
                    .font(BeansFont.appFont(14, .semibold))
                    .disabled(phone.count < 11)
                }
                Button {
                    busy = true
                    Task { @MainActor in
                        defer { busy = false }
                        do {
                            try await registry.smsLogin(platform, phone: phone, code: smsCode)
                            status = "登录成功"
                            dismiss()
                        } catch {
                            status = "登录失败：\(error.localizedDescription)"
                        }
                    }
                } label: {
                    Text("手机号登录")
                        .font(BeansFont.appFont(15, .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .contentShape(Rectangle())
                }
                .buttonStyle(GlassPressButtonStyle(scale: 0.98))
                .disabled(busy || phone.count < 11 || smsCode.isEmpty)
            }
        }
        if platform.pluginID == nil {
            Text("还没装\(platform.name)插件：到「我的 → 插件 → 插件源」安装后，这里就有登录入口")
                .font(BeansFont.appFont(13))
                .foregroundStyle(Color.beansComment)
                .multilineTextAlignment(.center)
        } else if !registry.hasAuth(platform, "createQr"),
           !registry.hasAuth(platform, "webLogin"),
           !registry.hasAuth(platform, "smsLogin") {
            Text(platform.runtimeReady ? "这个插件没有声明登录方式" : "插件正在启动，稍等一下")
                .font(BeansFont.appFont(13))
                .foregroundStyle(Color.beansComment)
        }
    }

    private func startQR(_ platform: PluginPlatformRegistry.Platform) {
        busy = true
        status = "正在生成二维码…"
        pollTask?.cancel()
        Task { @MainActor in
            defer { busy = false }
            do {
                let qr = try await registry.createQR(platform)
                qrImage = qr.image
                qrKey = qr.key
                prompt = qr.prompt
                status = "等待扫码"
                pollTask = Task { @MainActor in
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        guard !Task.isCancelled else { return }
                        do {
                            switch try await registry.checkQR(platform, key: qr.key) {
                            case .waiting:
                                continue
                            case .scanned:
                                status = "已扫码，在 App 里确认登录"
                            case .expired:
                                status = "二维码过期了，点刷新二维码"
                                return
                            case .confirmed:
                                status = "登录成功"
                                dismiss()
                                return
                            case .error(let message):
                                status = message
                                return
                            }
                        } catch {
                            status = "查登录状态失败：\(error.localizedDescription)"
                            return
                        }
                    }
                }
            } catch {
                status = "生成二维码失败：\(error.localizedDescription)"
            }
        }
    }
}
