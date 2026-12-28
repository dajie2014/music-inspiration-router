import SwiftUI
import AppKit
import Foundation

// MARK: - 接入设置（和 ACE MIR 共用 ~/Library/Application Support/ACE MIR/assistant.json）

struct AgentConfig: Equatable {
    var provider: String = "ollama"      // off / ollama / openai
    var ollamaURL: String = "http://127.0.0.1:11434"
    var ollamaModel: String = "qwen3.6-35b-a3b-q4:64k"
    var baseURL: String = ""
    var model: String = ""
    var apiKey: String = ""

    var hasKey: Bool { !apiKey.isEmpty }
}

enum AgentConfigStore {
    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ACE MIR/assistant.json")
    }

    static func loadRaw() -> [String: Any] {
        guard let data = try? Data(contentsOf: fileURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    static func load() -> AgentConfig {
        var c = AgentConfig()
        let raw = loadRaw()
        if let v = raw["provider"] as? String, !v.isEmpty { c.provider = v }
        if let v = raw["ollama_url"] as? String, !v.isEmpty { c.ollamaURL = v }
        if let v = raw["ollama_model"] as? String, !v.isEmpty { c.ollamaModel = v }
        if let v = raw["base_url"] as? String { c.baseURL = v }
        if let v = raw["model"] as? String { c.model = v }
        if let v = raw["api_key"] as? String { c.apiKey = v }
        return c
    }

    /// newKey 为空 = 不改原来存的 key；clearKey = 清掉。
    static func save(_ cfg: AgentConfig, newKey: String?, clearKey: Bool) {
        var d = loadRaw()
        d["provider"] = ["off", "ollama", "openai"].contains(cfg.provider) ? cfg.provider : "off"
        d["ollama_url"] = cfg.ollamaURL.trimmingCharacters(in: .whitespacesAndNewlines)
        d["ollama_model"] = cfg.ollamaModel.trimmingCharacters(in: .whitespacesAndNewlines)
        d["base_url"] = cfg.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        d["model"] = cfg.model.trimmingCharacters(in: .whitespacesAndNewlines)
        if clearKey {
            d["api_key"] = ""
        } else if let k = newKey?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty {
            d["api_key"] = k
        }
        let url = fileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}

// MARK: - 聊天消息与模型

struct AgentMessage: Identifiable, Equatable {
    enum Role { case user, assistant }
    let id = UUID()
    let role: Role
    var text: String
    var caption: String = ""
    var lyrics: String = ""
    var apiContent: String = ""
}

@MainActor
final class AgentChatModel: ObservableObject {
    @Published var messages: [AgentMessage] = []
    @Published var draft = ""
    @Published var busy = false
    @Published var errorText = ""
    @Published var appliedNote = ""
    @Published var config = AgentConfigStore.load()
    @Published var busyText = ""
    let vm: AppViewModel
    private var sendTask: Task<Void, Never>?
    private var localModelUsed: (url: String, model: String)?

    init(vm: AppViewModel) { self.vm = vm }

    var statusLine: String {
        switch config.provider {
        case "off": return i18n("还没接入智能体")
        case "openai": return i18n("已接入：云端 API · ") + (config.model.isEmpty ? i18n("未填模型名") : config.model)
        case "ollama": return i18n("已接入：本机 Ollama · ") + (config.ollamaModel.isEmpty ? i18n("未填模型名") : config.ollamaModel)
        default: return i18n("还没接入智能体")
        }
    }

    func reloadConfig() {
        config = AgentConfigStore.load()
        errorText = ""
    }

    func flash(_ text: String) {
        appliedNote = text
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if appliedNote == text { appliedNote = "" }
        }
    }

    func applyCaption(_ caption: String) {
        let text = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        vm.form.prompt = text
        vm.scheduleBridgeWriteBack()
        flash(i18n("已把描述填进灵感助手的描述框"))
    }

    func applyLyrics(_ lyrics: String) {
        let text = lyrics.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = text.isEmpty || text == "[Instrumental]" ? "[Instrumental]" : text
        if value == "[Instrumental]" { vm.lyricsBeforeInstrumental = "" }
        vm.form.lyrics = value
        vm.scheduleBridgeWriteBack()
        flash(value == "[Instrumental]" ? i18n("已把歌词设为「纯器乐」") : i18n("已把歌词填进灵感助手的歌词框"))
    }

    func applyBoth(caption: String, lyrics: String) {
        let c = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        let l = lyrics.trimmingCharacters(in: .whitespacesAndNewlines)
        if !c.isEmpty { vm.form.prompt = c }
        let value = l.isEmpty || l == "[Instrumental]" ? "[Instrumental]" : l
        if value == "[Instrumental]" { vm.lyricsBeforeInstrumental = "" }
        vm.form.lyrics = value
        vm.scheduleBridgeWriteBack()
        flash(i18n("已把描述和歌词都填进灵感助手"))
    }

    func clear() {
        guard !busy else { return }
        messages = []
        errorText = ""
        appliedNote = ""
    }

    func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !busy else { return }
        let cfg = config
        if cfg.provider == "off" {
            errorText = i18n("还没接入智能体 —— 点右上角「接入设置…」接上本机 Ollama 或云端 API。")
            return
        }
        errorText = ""
        busy = true
        let isLocal = cfg.provider == "ollama"
        busyText = isLocal ? i18n("正在停掉其他引擎，腾内存给本机模型…") : i18n("智能体正在想…")
        sendTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                if isLocal {
                    // 安全机制：和本机模型聊之前，别的本地引擎必须停 —— 一次只跑一件吃内存的活。
                    if self.vm.isRunning {
                        throw AgentClient.Failure.message(i18n("灵感助手正在出歌 —— 等它写完（或换云端模型）再和本机模型聊，别让两个大模型抢内存。"))
                    }
                    try await AgentEngineGuard.prepareForLocalChat(config: cfg)
                    if Task.isCancelled { throw CancellationError() }
                    self.localModelUsed = (cfg.ollamaURL, cfg.ollamaModel)
                    AgentChatRuntime.localChatBusy = true
                    self.busyText = i18n("智能体正在想…")
                }
                self.draft = ""
                self.messages.append(AgentMessage(role: .user, text: text))
                let history = Array(self.messages.suffix(18))
                let content = try await AgentClient.chat(config: cfg, history: history)
                if Task.isCancelled { throw CancellationError() }
                self.messages.append(AgentClient.parse(content))
            } catch is CancellationError {
                // 窗口关了：不算错，直接收工
            } catch {
                self.errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            if isLocal { AgentChatRuntime.localChatBusy = false }
            self.busy = false
            self.busyText = ""
            self.sendTask = nil
        }
    }

    /// 聊天窗口关掉时调用：取消还在想的请求，并把本机千问从内存里卸掉。
    func shutdown() {
        sendTask?.cancel()
        sendTask = nil
        busy = false
        busyText = ""
        AgentChatRuntime.localChatBusy = false
        var targets: [(String, String)] = []
        if let used = localModelUsed { targets.append(used); localModelUsed = nil }
        let cfg = config
        if cfg.provider == "ollama", !cfg.ollamaModel.isEmpty {
            if !targets.contains(where: { $0.0 == cfg.ollamaURL && $0.1 == cfg.ollamaModel }) {
                targets.append((cfg.ollamaURL, cfg.ollamaModel))
            }
        }
        let list = targets
        Task.detached(priority: .utility) {
            for (url, model) in list {
                await AgentEngineGuard.unloadOllama(url: url, model: model)
            }
        }
    }
}

// MARK: - 安全闸门：本机聊天时停掉其他引擎；关窗卸下千问

@MainActor
enum AgentChatRuntime {
    /// 本机模型（千问）正在思考：这时灵感助手不让再起别的出歌引擎。
    static var localChatBusy = false
}

enum AgentEngineGuard {
    private static let aceBase = "http://127.0.0.1:23765"
    private static var stopProcess: Process?

    private static func probe(_ url: URL, timeout: TimeInterval = 2) async -> Bool {
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    private static func aceInfo() async -> [String: Any]? {
        guard let url = URL(string: aceBase + "/api/info") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func acemusicBinary() -> String? {
        var candidates: [String] = []
        if let env = ProcessInfo.processInfo.environment["ACEMUSIC_BIN"], !env.isEmpty {
            candidates.append(env)
        }
        candidates += [NSHomeDirectory() + "/.local/bin/acemusic",
                       "/opt/homebrew/bin/acemusic", "/usr/local/bin/acemusic"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// 和本机 Ollama 模型聊天之前的闸门：
    /// 1) 先确认 Ollama 连得上（连不上就报错，不白停别的引擎）；
    /// 2) ACE Music 引擎如果在出歌 → 不聊（不能把人家正在写的歌硬停掉）；
    /// 3) ACE Music 引擎闲着 → 停掉它，把内存让给千问。
    /// 灵感助手自己的生成、YuE2 等其它本地引擎由 vm.isRunning 拦在 send() 那里。
    static func prepareForLocalChat(config: AgentConfig) async throws {
        let model = config.ollamaModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            throw AgentClient.Failure.message(i18n("还没填 Ollama 的模型名 —— 去「接入设置…」里选一个。"))
        }
        let base = config.ollamaURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let baseURL = base.isEmpty ? "http://127.0.0.1:11434" : base
        guard let tags = URL(string: baseURL + "/api/tags"), await probe(tags, timeout: 3) else {
            throw AgentClient.Failure.message(i18n("连不上本机 Ollama（%@）—— 其他引擎没动。", config.ollamaURL))
        }
        if let info = await aceInfo() {
            let queued = (info["queued"] as? [Any])?.isEmpty == false
            let busy = (info["busy"] as? Bool ?? false) || queued || info["current"] is [String: Any]
            if busy {
                throw AgentClient.Failure.message(i18n("ACE Music 正在出歌 —— 等它写完（或先停掉）再和本机模型聊，别让两个模型抢内存。"))
            }
            try await stopAceMusic()
        }
    }

    static func stopAceMusic() async throws {
        if let url = URL(string: aceBase + "/api/shutdown") {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 5
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data("{}".utf8)
            _ = try? await URLSession.shared.data(for: req)
        }
        for _ in 0..<40 {
            if await aceInfo() == nil { return }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        if let bin = acemusicBinary() {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: bin)
            p.arguments = ["service", "stop"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            if (try? p.run()) != nil {
                stopProcess = p
                for _ in 0..<60 {
                    if await aceInfo() == nil { return }
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
        }
        if await aceInfo() != nil {
            throw AgentClient.Failure.message(i18n("ACE Music 引擎没停下来 —— 没法保证不抢内存，先不聊了。"))
        }
    }

    /// 让 Ollama 立刻把某个模型从内存卸掉（keep_alive: 0）。
    static func unloadOllama(url: String, model: String) async {
        let base = url.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let baseURL = base.isEmpty ? "http://127.0.0.1:11434" : base
        guard !model.isEmpty, let u = URL(string: baseURL + "/api/generate") else { return }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.timeoutInterval = 6
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["model": model, "keep_alive": 0] as [String: Any])
        _ = try? await URLSession.shared.data(for: req)
    }
}

// MARK: - 智能体接口（本机 Ollama / OpenAI 兼容）

enum AgentClient {
    enum Failure: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self { case .message(let s): return s }
        }
    }

    static let systemPrompt = """
    你是「灵感助手」（灵感路由 MIR）里的歌曲创作聊天搭子。用户通常用中文和你聊他想要什么歌。你的任务：帮他把想法打磨成能直接放进灵感助手的「描述」(caption) 和「歌词」(lyrics)。

    描述写法（给 ACE Music 用的提示词）：用英文写，像官方示例那样组合「风格 / 年代 / 情绪 → 主奏乐器和编配 → 鼓和贝斯怎么走 → 人声类型 → 段落走向」，逗号分隔，约 150–400 个字符。要具体（乐器、速度、气氛），不要写成一句介绍；不要写歌手名字，也不要写 "in the style of ..."；中文歌写 Chinese ...，其他语言同理；纯器乐就写 instrumental。

    歌词：用 ACE Music 的段落标记 [Intro] [Verse 1] [Chorus] [Bridge] [Outro] 等；语言跟用户说的一致；押韵自然，16–30 行；纯器乐不要编人声歌词（lyrics 给 ""）。

    重要：每次回复只输出一个 JSON 对象，不要代码围栏、不要任何别的文字。键固定为：
      "reply": 给用户看的简短中文回话（聊天、说明你改了什么）
      "caption": 目前这一版完整的英文描述（还没定或用户只是闲聊可给 ""）
      "lyrics": 目前这一版完整的歌词（没有或纯器乐给 ""）
      "title": 给这首歌起的名字（可不填 ""）
    caption 和 lyrics 每一轮都给「当前完整版」（不是只给改动的几句），方便用户一键填进灵感助手。
    """

    static func chat(config: AgentConfig, history: [AgentMessage]) async throws -> String {
        var msgs: [[String: String]] = [["role": "system", "content": systemPrompt]]
        for m in history {
            switch m.role {
            case .user:
                msgs.append(["role": "user", "content": m.text])
            case .assistant:
                msgs.append(["role": "assistant", "content": m.apiContent.isEmpty ? m.text : m.apiContent])
            }
        }
        switch config.provider {
        case "ollama": return try await ollamaChat(config, msgs)
        case "openai": return try await openAIChat(config, msgs)
        default: throw Failure.message(i18n("还没接入智能体 —— 点「接入设置…」接上本机 Ollama 或云端 API。"))
        }
    }

    private static func post(_ url: URL, headers: [String: String], body: [String: Any], timeout: TimeInterval = 300) async throws -> [String: Any] {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp): (Data, URLResponse)
        do {
            (data, resp) = try await URLSession.shared.data(for: req)
        } catch let e as URLError {
            throw Failure.message(i18n("连不上智能体服务（%@）：%@", url.host ?? "", e.localizedDescription))
        } catch {
            throw Failure.message(i18n("连不上智能体服务：%@", error.localizedDescription))
        }
        guard let http = resp as? HTTPURLResponse else {
            throw Failure.message(i18n("智能体回了一句看不懂的话。"))
        }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(http.statusCode) else {
            var msg = (obj["error"] as? String) ?? (obj["message"] as? String) ?? ""
            if let errObj = obj["error"] as? [String: Any], let m = errObj["message"] as? String { msg = m }
            if msg.isEmpty { msg = String(decoding: data.prefix(300), as: UTF8.self) }
            throw Failure.message(i18n("智能体服务返回了 HTTP %@：%@", String(http.statusCode), msg))
        }
        return obj
    }

    private static func ollamaChat(_ cfg: AgentConfig, _ msgs: [[String: String]]) async throws -> String {
        let base = cfg.ollamaURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let urlStr = (base.isEmpty ? "http://127.0.0.1:11434" : base) + "/api/chat"
        guard let url = URL(string: urlStr) else { throw Failure.message(i18n("Ollama 地址填得不对：%@", cfg.ollamaURL)) }
        let model = cfg.ollamaModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw Failure.message(i18n("还没填 Ollama 的模型名 —— 去「接入设置…」里选一个。")) }
        let body: [String: Any] = [
            "model": model, "messages": msgs, "stream": false, "think": false, "format": "json",
            "keep_alive": 0,
            "options": ["temperature": 0.7, "num_predict": 1800]
        ]
        let obj = try await post(url, headers: [:], body: body)
        let content = ((obj["message"] as? [String: Any])?["content"] as? String) ?? ""
        if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw Failure.message(i18n("智能体没回话（可能是本机模型还在加载，或模型名不对）。"))
        }
        return content
    }

    private static func openAIChat(_ cfg: AgentConfig, _ msgs: [[String: String]]) async throws -> String {
        let base = cfg.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !base.isEmpty else { throw Failure.message(i18n("云端 API 的地址（base_url）还没填 —— 去「接入设置…」里填。")) }
        let urlStr = base.hasSuffix("/chat/completions") ? base : base + "/chat/completions"
        guard let url = URL(string: urlStr) else { throw Failure.message(i18n("接口地址填得不对：%@", cfg.baseURL)) }
        var headers: [String: String] = [:]
        if !cfg.apiKey.isEmpty { headers["Authorization"] = "Bearer " + cfg.apiKey }
        let body: [String: Any] = [
            "model": cfg.model.trimmingCharacters(in: .whitespacesAndNewlines),
            "messages": msgs, "temperature": 0.7, "max_tokens": 1800, "stream": false
        ]
        let obj = try await post(url, headers: headers, body: body)
        let content = (((obj["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String) ?? ""
        if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw Failure.message(i18n("智能体没回话（检查模型名、地址和 API Key）。"))
        }
        return content
    }

    /// 把智能体的回复拆成「回话 + 描述 + 歌词」；不是 JSON 就整段当回话显示。
    static func parse(_ content: String) -> AgentMessage {
        var raw = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.hasPrefix("```") {
            if let nl = raw.firstIndex(of: "\n") { raw = String(raw[raw.index(after: nl)...]) }
            if raw.hasSuffix("```") { raw = String(raw.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        var obj: [String: Any]? = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any]
        if obj == nil, let a = raw.firstIndex(of: "{"), let b = raw.lastIndex(of: "}"), a < b {
            let sub = String(raw[a...b])
            obj = (try? JSONSerialization.jsonObject(with: Data(sub.utf8))) as? [String: Any]
        }
        guard let d = obj else {
            return AgentMessage(role: .assistant, text: raw, apiContent: content)
        }
        func str(_ key: String) -> String {
            let v = d[key]
            if let s = v as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
            return ""
        }
        let caption = str("caption")
        let lyrics = str("lyrics")
        var reply = str("reply")
        if reply.isEmpty { reply = str("message") }
        if reply.isEmpty { reply = (caption.isEmpty && lyrics.isEmpty) ? raw : i18n("写好了，看看下面的描述和歌词。") }
        return AgentMessage(role: .assistant, text: reply, caption: caption, lyrics: lyrics, apiContent: content)
    }
}

// MARK: - 独立聊天窗口

@MainActor
final class AgentChatWindowController: NSObject, NSWindowDelegate {
    static let shared = AgentChatWindowController()
    private var window: NSWindow?
    private var model: AgentChatModel?

    func open(vm: AppViewModel) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let m = AgentChatModel(vm: vm)
        let created = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        created.title = i18n("灵感助手 · 智能体聊天")
        created.contentView = NSHostingView(rootView: AgentChatView(model: m))
        created.minSize = NSSize(width: 440, height: 520)
        created.isReleasedWhenClosed = false
        created.center()
        created.delegate = self
        window = created
        model = m
        created.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        model?.shutdown()
    }
}

struct AgentChatView: View {
    @ObservedObject var model: AgentChatModel
    @State private var showSettings = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.and.bubble.right.fill").foregroundStyle(Palette.accent)
                Text(i18n("接入智能体")).font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.textPrimary)
                Text(model.statusLine).font(.system(size: 11)).foregroundStyle(Palette.textSecondary).lineLimit(1)
                Spacer()
                Button(i18n("接入设置…")) { showSettings = true }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Palette.accent)
                Button(i18n("清空")) { model.clear() }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Palette.textSecondary)
                    .disabled(model.busy)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            Divider().overlay(Palette.stroke)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if model.messages.isEmpty { welcomeCard }
                        ForEach(model.messages) { msg in
                            AgentBubble(message: msg, model: model).id(msg.id)
                        }
                        if model.busy {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(model.busyText.isEmpty ? i18n("智能体正在想…") : model.busyText).font(.system(size: 12)).foregroundStyle(Palette.textSecondary)
                            }.padding(.vertical, 4)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.messages.count) { _, _ in
                    if let last = model.messages.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }

            if !model.errorText.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.orange)
                    Text(model.errorText).font(.system(size: 12)).foregroundStyle(Color.orange).textSelection(.enabled)
                    Spacer()
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))
            }
            if !model.appliedNote.isEmpty {
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.green)
                    Text(model.appliedNote).font(.system(size: 12)).foregroundStyle(Palette.textSecondary)
                    Spacer()
                }.padding(.horizontal, 14).padding(.vertical, 6)
            }

            Divider().overlay(Palette.stroke)
            HStack(alignment: .bottom, spacing: 8) {
                TextField(i18n("说说你想要什么歌…（回车发送）"), text: $model.draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1...5)
                    .padding(9)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Palette.field))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.stroke))
                    .onSubmit { model.send() }
                Button(i18n("发送")) { model.send() }
                    .buttonStyle(.plain)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 8).fill(model.busy || model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Palette.field : Palette.accent))
                    .disabled(model.busy || model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
        }
        .background(Palette.windowBG)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showSettings) {
            AgentSettingsView {
                model.reloadConfig()
                showSettings = false
            } onCancel: { showSettings = false }
        }
    }

    private var welcomeCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(i18n("和智能体聊聊你想要什么歌")).font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.textPrimary)
            Text(i18n("比如：「写一首冬天夜里想家的中文民谣，木吉他，慢一点，带一段副歌歌词。」"))
                .font(.system(size: 13)).foregroundStyle(Palette.textSecondary)
            Text(i18n("智能体会给出「描述」和「歌词」。看中了，点「填入描述框」「填入歌词框」或「两个都填进灵感助手」，会直接放进灵感助手主窗口的对应输入框；也可以只点复制。"))
                .font(.system(size: 12)).foregroundStyle(Palette.textSecondary)
            Text(i18n("接入方式和 ACE MIR 共用一份设置：右上角「接入设置…」里可以选本机 Ollama 或云端 API（OpenAI 兼容）。"))
                .font(.system(size: 12)).foregroundStyle(Palette.textSecondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Palette.card))
    }
}

struct AgentBubble: View {
    let message: AgentMessage
    @ObservedObject var model: AgentChatModel

    var body: some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: 40)
                Text(message.text)
                    .font(.system(size: 14))
                    .foregroundStyle(Palette.textPrimary)
                    .textSelection(.enabled)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Palette.accent.opacity(0.32)))
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(message.text)
                    .font(.system(size: 14))
                    .foregroundStyle(Palette.textPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if !message.caption.isEmpty {
                    card(title: i18n("描述"), body: message.caption, what: .caption)
                }
                if !message.lyrics.isEmpty {
                    card(title: i18n("歌词"), body: message.lyrics, what: .lyrics)
                }
                if !message.caption.isEmpty && !message.lyrics.isEmpty {
                    Button(i18n("把描述和歌词都填进灵感助手")) {
                        model.applyBoth(caption: message.caption, lyrics: message.lyrics)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Palette.accent))
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Palette.card))
        }
    }

    private enum What { case caption, lyrics }

    private func card(title: String, body: String, what: What) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.textSecondary)
            Text(body)
                .font(.system(size: 13))
                .foregroundStyle(Palette.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                miniButton(i18n("复制")) { copyToPasteboard(body, title: title) }
                if what == .caption {
                    miniButton(i18n("填入描述框")) { model.applyCaption(body) }
                } else {
                    miniButton(i18n("填入歌词框")) { model.applyLyrics(body) }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Palette.field))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.stroke))
    }

    private func miniButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(Palette.textPrimary)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(Palette.fieldHover))
    }

    private func copyToPasteboard(_ s: String, title: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        model.flash(i18n("已复制%@", title))
    }
}

// MARK: - 接入设置面板

struct AgentSettingsView: View {
    var onSave: () -> Void
    var onCancel: () -> Void
    @State private var cfg: AgentConfig
    @State private var newKey = ""
    @State private var clearKey = false
    @State private var localModels: [String] = []
    @State private var modelsNote = ""
    @State private var loadingModels = false
    @State private var showKey = false
    @State private var preset = "OpenAI"

    init(onSave: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.onSave = onSave
        self.onCancel = onCancel
        _cfg = State(initialValue: AgentConfigStore.load())
    }

    private struct Preset: Identifiable {
        let id: String
        let url: String
        let model: String
    }
    private static let presets: [Preset] = [
        Preset(id: "OpenAI", url: "https://api.openai.com/v1", model: "gpt-4o-mini"),
        Preset(id: "DeepSeek", url: "https://api.deepseek.com/v1", model: "deepseek-chat"),
        Preset(id: "百炼 / DashScope", url: "https://dashscope.aliyuncs.com/compatible-mode/v1", model: "qwen-plus"),
        Preset(id: "硅基流动", url: "https://api.siliconflow.cn/v1", model: "Qwen/Qwen2.5-7B-Instruct"),
        Preset(id: "OpenRouter", url: "https://openrouter.ai/api/v1", model: "openai/gpt-4o-mini")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(i18n("接入智能体")).font(.system(size: 16, weight: .semibold)).foregroundStyle(Palette.textPrimary)
                Spacer()
                Text(i18n("和 ACE MIR 共用同一份接入设置")).font(.system(size: 11)).foregroundStyle(Palette.textSecondary)
            }
            Picker(i18n("接入方式"), selection: $cfg.provider) {
                Text(i18n("不接（拔掉）")).tag("off")
                Text(i18n("本机 Ollama（本地模型）")).tag("ollama")
                Text(i18n("云端 API（OpenAI 兼容）")).tag("openai")
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()

            if cfg.provider == "ollama" {
                field(i18n("Ollama 地址"), text: $cfg.ollamaURL, placeholder: "http://127.0.0.1:11434")
                field(i18n("模型名"), text: $cfg.ollamaModel, placeholder: "qwen3.6-35b-a3b-q4:64k")
                HStack {
                    Button(i18n("读一下本机已装的模型")) { loadLocalModels() }.disabled(loadingModels)
                    if loadingModels { ProgressView().controlSize(.small) }
                    Text(modelsNote).font(.system(size: 11)).foregroundStyle(Palette.textSecondary).lineLimit(1)
                    Spacer()
                }
                if !localModels.isEmpty {
                    Picker(i18n("本机已装模型"), selection: $cfg.ollamaModel) {
                        ForEach(localModels, id: \.self) { m in Text(m).tag(m) }
                    }.labelsHidden()
                }
                Text(i18n("本机模型每次答完会马上从内存里卸掉（keep_alive: 0），不和出歌抢内存；下一问会重新加载，头一次约多等十几秒。"))
                    .font(.system(size: 11)).foregroundStyle(Palette.textSecondary)
            }

            if cfg.provider == "openai" {
                HStack {
                    Text(i18n("服务商预设")).font(.system(size: 12)).foregroundStyle(Palette.textSecondary)
                    Picker("", selection: $preset) {
                        ForEach(Self.presets) { p in Text(p.id).tag(p.id) }
                    }.labelsHidden()
                    Button(i18n("填进来")) {
                        if let p = Self.presets.first(where: { $0.id == preset }) { cfg.baseURL = p.url; cfg.model = p.model }
                    }
                }
                field(i18n("接口地址（base_url）"), text: $cfg.baseURL, placeholder: "https://api.deepseek.com/v1")
                field(i18n("模型名"), text: $cfg.model, placeholder: "deepseek-chat")
                HStack {
                    Text(i18n("API Key")).font(.system(size: 12)).foregroundStyle(Palette.textSecondary)
                    Spacer()
                    Toggle(i18n("显示"), isOn: $showKey).toggleStyle(.checkbox).font(.system(size: 11))
                }
                Group {
                    if showKey { TextField(cfg.hasKey ? i18n("已经存了 key（留空 = 不改）") : i18n("粘贴 API Key（只存在本机）"), text: $newKey) }
                    else { SecureField(cfg.hasKey ? i18n("已经存了 key（留空 = 不改）") : i18n("粘贴 API Key（只存在本机）"), text: $newKey) }
                }
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(Palette.textPrimary)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 7).fill(Palette.field))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Palette.stroke))
                if cfg.hasKey {
                    Toggle(i18n("清除已存的 key"), isOn: $clearKey).toggleStyle(.checkbox).font(.system(size: 12))
                }
            }

            if cfg.provider == "off" {
                Text(i18n("现在不接智能体 —— 聊天窗口会提示还没接入。其余功能照旧。"))
                    .font(.system(size: 12)).foregroundStyle(Palette.textSecondary)
            }

            Spacer(minLength: 4)
            HStack {
                Spacer()
                Button(i18n("取消")) { onCancel() }.keyboardShortcut(.escape)
                Button(i18n("保存")) {
                    AgentConfigStore.save(cfg, newKey: newKey.isEmpty ? nil : newKey, clearKey: clearKey)
                    onSave()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 500, height: 520)
        .background(Palette.windowBG)
        .preferredColorScheme(.dark)
    }

    private func field(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 12)).foregroundStyle(Palette.textSecondary)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(Palette.textPrimary)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 7).fill(Palette.field))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Palette.stroke))
        }
    }

    private func loadLocalModels() {
        loadingModels = true; modelsNote = i18n("正在读…")
        let base = cfg.ollamaURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let urlStr = (base.isEmpty ? "http://127.0.0.1:11434" : base) + "/api/tags"
        Task {
            defer { loadingModels = false }
            guard let url = URL(string: urlStr) else { modelsNote = i18n("地址不对"); return }
            var req = URLRequest(url: url); req.timeoutInterval = 5
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = obj["models"] as? [[String: Any]] else { modelsNote = i18n("读不到 Ollama（它没开着，或地址不对）"); return }
            let names = rows.compactMap { $0["name"] as? String }
            localModels = names
            if names.isEmpty { modelsNote = i18n("Ollama 里还没装模型") }
            else {
                modelsNote = i18n("装了 %@ 个", String(names.count))
                if !names.contains(cfg.ollamaModel), let first = names.first { cfg.ollamaModel = first }
            }
        }
    }
}
