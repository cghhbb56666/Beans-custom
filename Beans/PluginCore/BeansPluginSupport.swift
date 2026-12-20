import Foundation
import UIKit
import UniformTypeIdentifiers

// Beans 适配层（2026-12-20）：Coda 插件体系搬入 Beans。
// PluginCore 其余文件源自 Coda 官方源码（AGPL-3.0），此处补 Beans 缺的
// 目录、文件选择与登录标记，接口与 Coda 原版保持一致。

enum BeansPluginDirectories {
    static func applicationSupport(_ sub: String? = nil) -> URL {
        directory(for: .applicationSupportDirectory, sub: sub)
    }

    static func caches(_ sub: String? = nil) -> URL {
        directory(for: .cachesDirectory, sub: sub)
    }

    private static func directory(for base: FileManager.SearchPathDirectory, sub: String?) -> URL {
        var url = FileManager.default.urls(for: base, in: .userDomainMask)[0]
            .appendingPathComponent("com.beans.app", isDirectory: true)
        if let sub { url.appendPathComponent(sub, isDirectory: true) }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// 标记「某插件正在登录」，插件网页页只在登录语境里显示（同 Coda）。
@MainActor
final class BeansPluginLoginMarker: NSObject {
    let pluginID: String
    init(pluginID: String) { self.pluginID = pluginID }
}

/// 插件请求选文件时用的系统文件选择器；取消必须回调（Coda 原版取消不回调，
/// 会让插件调用永久挂起，这里修掉）。
@MainActor
final class FilePicker: NSObject, UIDocumentPickerDelegate {
    private var completion: ((Result<[URL], Error>) -> Void)?
    private var retainedDelegate: FilePicker?

    func present(_ types: [UTType], asCopy: Bool,
                 completion: @escaping (Result<[URL], Error>) -> Void) {
        self.completion = completion
        retainedDelegate = self
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: asCopy)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        topViewController()?.present(picker, animated: true)
    }

    private func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var top = scene?.windows.first { $0.isKeyWindow }?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }

    private func finish(_ result: Result<[URL], Error>) {
        let completion = self.completion
        self.completion = nil
        // 等选择器先收起，免得紧接着弹的登录页被吞。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [self] in
            completion?(result)
            retainedDelegate = nil
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        finish(.success(urls))
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish(.failure(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)))
    }
}

/// 脚本拼的地址常带未转义空格/中文，URL(string:) 会拒（源自 Coda LX 运行时）。
enum BeansPluginURL {
    static func url(_ address: String) -> URL? {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "%:/?#[]@!$&'()*+,;=-._~").union(.init(charactersIn: "A"..."Z"))
            .union(.init(charactersIn: "a"..."z")).union(.init(charactersIn: "0"..."9"))
        return text.addingPercentEncoding(withAllowedCharacters: allowed).flatMap(URL.init(string:))
    }
}
