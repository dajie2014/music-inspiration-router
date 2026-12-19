import SwiftUI
import WebKit

/// MIR 里内嵌的「ACE Music 工作台」（2026-12-19 加）：
/// 把工作台上那套本事原样搬进 MIR —— 先出谱子、谱下逐字歌词、五线谱上直接改音高
/// （选中变蓝、行内 ♭/♯/八度、键盘快捷键、列表同步）、Cover、移调/人声八度、导入 MusicXML。
/// 页面服务由 LaunchAgent `com.jieda.ace-workbench` 常驻在 127.0.0.1:23766。
struct WorkbenchWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView {
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        if let url = URL(string: "http://127.0.0.1:23766") {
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
                Text("ACE Music 工作台 · 五线谱改谱 / Cover / 移调")
                    .font(.system(size: 13, weight: .medium))
                Spacer()
                Button("关闭") { dismiss() }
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
