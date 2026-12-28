import SwiftUI
import WebKit

/// MIR 里内嵌的「ACE Music 工作台」（2026-12-19 加）：
/// 把工作台上那套本事原样搬进 MIR —— 先出谱子、谱下逐字歌词、五线谱上直接改音高
/// （选中变蓝、行内 ♭/♯/八度、键盘快捷键、列表同步）、Cover、移调/人声八度、导入 MusicXML。
/// 页面服务由 LaunchAgent `com.jieda.ace-workbench` 常驻在 127.0.0.1:23766。
struct WorkbenchWebView: NSViewRepresentable {
    /// 要打开工作台的哪个页面：默认首页；Studio 分轨是 /studio，局部改歌是 /#cut。
    var path: String = "/"
    /// 把界面语言带在工作台 URL 上（ACE MIR 的 i18n.js 认 ?lang=）。
    /// 例如 /studio?id=x → /studio?id=x&lang=de；/#cut → /?lang=de#cut。
    static func url(for path: String) -> URL? {
        let lang = LanguageStore.shared.code
        var base = path
        var frag = ""
        if let i = base.firstIndex(of: "#") { frag = String(base[i...]); base = String(base[..<i]) }
        let sep = base.contains("?") ? "&" : "?"
        return URL(string: "http://127.0.0.1:23766" + base + sep + "lang=" + lang + frag)
    }

    func makeNSView(context: Context) -> WKWebView {
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        if let url = Self.url(for: path) {
            view.load(URLRequest(url: url))
        }
        return view
    }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct ACEBoardSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "music.note.list")
                Text(i18n("ACE Music 工作台 · 五线谱改谱 / Cover / 移调"))
                    .font(.system(size: 13, weight: .medium))
                Spacer()
                Button(i18n("关闭")) { dismiss() }
                    .keyboardShortcut(.escape)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Palette.card)
            Divider()
            WorkbenchWebView()
        }
        .frame(minWidth: 1120, minHeight: 760)
    }
}


// MARK: - ACE Music 0.4.1 新功能（2026-12-26 接进 MIR）

/// 「Studio 分轨」：只做两件事 —— **分轨（音频）** 和 **音频转 MIDI**（官方 Studio 的钢琴卷帘里改音符、试听）。
/// 只处理**左边曲目列表里选中的那一首**：不再在面板里放一个「哪一首歌」的下拉去列整个曲库。
struct StudioBoardSheet: View {
    @Environment(\.dismiss) private var dismiss
    /// 打开面板时左边列表选中的那一首（由 ContentView 传进来）。
    let item: GenerationItem?

    private enum Phase: Equatable {
        case preparing
        case ready(String)
        case failed(String)
    }
    @State private var phase: Phase = .preparing

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "music.note.list")
                Text(i18n("Studio · 分轨（音频）/ 音频转 MIDI"))
                    .font(.system(size: 13, weight: .medium))
                if let item {
                    Text("· \(item.title)")
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(1)
                }
                Spacer()
                Button(i18n("关闭")) { dismiss() }
                    .keyboardShortcut(.escape)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Palette.card)
            Divider()
            switch phase {
            case .preparing:
                VStack(spacing: 10) {
                    ProgressView()
                    Text(i18n("正在把这首歌交给 Studio…"))
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let msg):
                VStack(spacing: 10) {
                    Text(msg)
                        .font(.system(size: 13))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready(let sid):
                WorkbenchWebView(path: "/studio?id=\(sid)")
            }
        }
        .frame(minWidth: 1120, minHeight: 760)
        .task(id: item?.id) { await prepareAndSync() }
    }

    @MainActor
    private func prepareAndSync() async {
        phase = .preparing
        do {
            let sid = try await StudioBridge.sessionID(for: item)
            phase = .ready(sid)
            // 面板开着期间：改完「保存音符」后，把标准 MIDI 放进这首歌的 Studio MIDI/ 文件夹。
            if let folder = StudioBridge.songFolder(for: item) {
                await StudioMidiSync(sessionID: sid, folder: folder).run()
            }
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }
}

/// 「局部改歌」：打开工作台首页的改歌区（#cut 自动展开）。
struct CutBoardSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "scissors")
                Text(i18n("局部改歌 · 换一段 / 插入 / 剪掉 / 整首重做"))
                    .font(.system(size: 13, weight: .medium))
                Spacer()
                Button(i18n("关闭")) { dismiss() }
                    .keyboardShortcut(.escape)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Palette.card)
            Divider()
            WorkbenchWebView(path: "/#cut")
        }
        .frame(minWidth: 1120, minHeight: 760)
    }
}

extension Notification.Name {
    static let mirOpenStudio = Notification.Name("com.jieda.mir.openStudio")
    static let mirOpenCut = Notification.Name("com.jieda.mir.openCut")
    static let mirOpenAgent = Notification.Name("com.jieda.mir.openAgent")
}
