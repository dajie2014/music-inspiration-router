import Foundation
import Combine

/// 界面语言 —— 对齐 ACE MIR 的那 11 种（2026-12-26）。
///
/// 怎么工作：
///   · 中文是原文（源文），代码里写的就是它；
///   · 其余 10 种在 App 包里的 i18n-mir.json 里：{"names": …, "dicts": {code: {中文: 译文}}}；
///   · i18n("中文") 查表；带 %@ 的模板 i18n("共 %@ 首", "3") 先把 %@ 换成实参。
///   · 查不到就原样返回中文 —— 不会因为漏一条就空字。
///
/// 选的语言存在 UserDefaults "mir.ui.language"；没选过就看系统首选语言，都不支持就中文。
final class LanguageStore: ObservableObject {
    static let shared = LanguageStore()

    struct Choice {
        let code: String
        let name: String
    }

    /// 和 ACE MIR 的 i18n.js 里 NAMES 同一份名单、同一个顺序。
    static let choices: [Choice] = [
        .init(code: "en", name: "English"),
        .init(code: "zh", name: "简体中文"),
        .init(code: "ja", name: "日本語"),
        .init(code: "ko", name: "한국어"),
        .init(code: "es", name: "Español"),
        .init(code: "fr", name: "Français"),
        .init(code: "de", name: "Deutsch"),
        .init(code: "pt-BR", name: "Português (Brasil)"),
        .init(code: "ru", name: "Русский"),
        .init(code: "ar", name: "العربية"),
        .init(code: "hi", name: "हिन्दी"),
    ]

    static var codes: [String] { choices.map(\.code) }
    static let defaultsKey = "mir.ui.language"

    @Published var code: String {
        didSet {
            guard oldValue != code else { return }
            UserDefaults.standard.set(code, forKey: Self.defaultsKey)
            reload()
        }
    }

    private var dict: [String: String] = [:]
    private var loadedFor = ""

    private init() {
        let saved = UserDefaults.standard.string(forKey: Self.defaultsKey) ?? ""
        self.code = Self.normalize(saved) ?? Self.systemDefault()
        reload()
    }

    /// "pt-BR" / "pt-br" / "pt_BR" → "pt-BR"；"zh-CN" → "zh"。
    static func normalize(_ raw: String) -> String? {
        let low = raw.replacingOccurrences(of: "_", with: "-").lowercased()
        if let hit = codes.first(where: { $0.lowercased() == low }) { return hit }
        let head = low.split(separator: "-").first.map(String.init) ?? ""
        return codes.first(where: { $0.split(separator: "-").first.map(String.init) == head })
    }

    /// 系统的首选语言列表里，第一门我们有的；都没有就中文。
    static func systemDefault() -> String {
        for raw in Locale.preferredLanguages {
            if let c = normalize(raw) { return c }
        }
        return "zh"
    }

    private func reload() {
        loadedFor = code
        dict = [:]
        guard code != "zh" else { return }
        guard let url = Self.dictURL(),
              let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let dicts = root["dicts"] as? [String: [String: String]],
              let d = dicts[code] else { return }
        dict = d
    }

    /// App 包里的词表；找不到 App 包时（swift build 出来的裸可执行文件）再沿
    /// 源码根找一份 —— 只给开发 / 自检用。
    private static func dictURL() -> URL? {
        // 自检用：MIR_I18N_JSON 直接指词表文件
        if let p = ProcessInfo.processInfo.environment["MIR_I18N_JSON"], !p.isEmpty {
            return URL(fileURLWithPath: p)
        }
        if let u = Bundle.main.url(forResource: "i18n-mir", withExtension: "json") { return u }
        if let root = Bundle.main.url(forResource: "root", withExtension: "txt")
            .flatMap({ try? String(contentsOf: $0, encoding: .utf8) })?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !root.isEmpty {
            let u = URL(fileURLWithPath: root).appendingPathComponent("gui/i18n-mir.json")
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    /// 查一条。
    func t(_ s: String) -> String {
        if code == "zh" { return s }
        if loadedFor != code { reload() }
        return dict[s] ?? s
    }

    /// 带 %@ 占位符的模板：把译文里的 %@ 按顺序换成实参。
    /// 译文里 %@ 的个数应当和原文一致（翻译时已经校验过）。
    func format(_ template: String, _ args: [String]) -> String {
        let tr = t(template)
        if args.isEmpty { return tr }
        var out = ""
        var rest = Substring(tr)
        var i = 0
        while let r = rest.range(of: "%@") {
            out += rest[..<r.lowerBound]
            if i < args.count { out += args[i]; i += 1 } else { out += "%@" }
            rest = rest[r.upperBound...]
        }
        out += rest
        return out
    }
}

/// 查一条界面文字（简体中文是原文）。
@inline(__always) func i18n(_ s: String) -> String {
    LanguageStore.shared.t(s)
}

/// 带 %@ 占位符的一条：i18n("共 %@ 首", String(n))。
func i18n(_ template: String, _ args: String...) -> String {
    LanguageStore.shared.format(template, args)
}
