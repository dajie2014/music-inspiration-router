import Foundation

/// 「Studio 分轨」只做两件事：**分轨（音频）** 和 **音频转 MIDI**（改音符、试听交给官方 Studio 的钢琴卷帘）。
/// 面板只处理**左边列表选中的那首歌**：
/// 先在引擎曲库里找到这首歌的会话（ACE Music 出的歌，目录里的 .acm/session.json 记着会话号）；
/// 找不到就把它的音频上传进引擎曲库（只传一次，以后记住会话号），再让官方 Studio 打开这一首。
/// 不再让 Studio 页面自己列整个歌曲列表 —— 引擎没起时那里会报「读不到歌曲列表」。
enum StudioBridge {
    enum Failure: LocalizedError {
        case noSong
        case noAudio(String)
        case engine(String)

        var errorDescription: String? {
            switch self {
            case .noSong:
                return i18n("请先在左边列表里选中一首歌，再点「Studio 分轨」。")
            case .noAudio(let title):
                return i18n("「%@」还没有音频文件（可能只出了谱子）。先让它出音频，再来分轨 / 转 MIDI。", title)
            case .engine(let msg):
                return msg
            }
        }
    }

    private static let cacheDefaultsKey = "mirStudioSessionMap"

    private static var engineBase: URL {
        if let raw = ProcessInfo.processInfo.environment["ACEMUSIC_HOST"],
           !raw.isEmpty, let url = URL(string: raw) {
            return url
        }
        return URL(string: "http://127.0.0.1:23765")!
    }

    private static func engineURL(_ path: String) -> URL {
        var s = engineBase.absoluteString
        while s.hasSuffix("/") { s.removeLast() }
        return URL(string: s + path)!
    }

    static func isSessionID(_ s: String) -> Bool {
        s.count == 32 && s.allSatisfy { $0.isHexDigit }
    }

    /// 这首歌在左侧列表里对应的文件夹（音频所在目录）。MIDI 保存就放它下面的 Studio MIDI/。
    static func songFolder(for item: GenerationItem?) -> URL? {
        guard let path = item?.outputPath, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path).deletingLastPathComponent()
    }

    private static var engineStarter: Process?

    private static func engineAlive() async -> Bool {
        var req = URLRequest(url: engineURL("/api/info"))
        req.timeoutInterval = 2
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return http.statusCode == 200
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

    /// 引擎没起来就先叫醒它（和「生成」时同一条命令：acemusic service start）。
    /// 这样即使没开 ACE MIR，只开灵感路由也能进 Studio。第一次装模型进内存约一分多钟。
    static func ensureEngine() async throws {
        if await engineAlive() { return }
        guard let bin = acemusicBinary() else {
            throw Failure.engine(i18n("找不到 ACE Music 引擎（acemusic）。请先装好 ACE Music，或打开一次 ACE MIR。"))
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["service", "start"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            engineStarter = p
        } catch {
            throw Failure.engine(i18n("ACE Music 引擎没起来：%@", String(describing: error.localizedDescription)))
        }
        for _ in 0..<80 {
            if await engineAlive() { return }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        throw Failure.engine(i18n("等了两分钟 ACE Music 引擎还没起来。打开一次 ACE MIR 看看引擎状态。"))
    }

    /// 这一首在引擎曲库里的会话号。面板用这个号把官方 Studio 直接开在它上面。
    static func sessionID(for item: GenerationItem?) async throws -> String {
        guard let item else { throw Failure.noSong }
        guard let path = item.outputPath,
              FileManager.default.fileExists(atPath: path) else {
            throw Failure.noAudio(item.title)
        }
        try await ensureEngine()

        // ① ACE Music 出的歌：生成时这里就记着引擎的会话号，直接核对还在不在。
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
        let sessionFile = folder.appendingPathComponent(".acm/session.json")
        if let data = try? Data(contentsOf: sessionFile),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let id = obj["id"] as? String, isSessionID(id),
           await sessionExists(id) {
            return id
        }

        // ② 以前上传过（YuE2 等别的引擎出的歌）：记住的号还在就用它，不重复上传。
        let key = cacheKey(for: path)
        var map = (UserDefaults.standard.dictionary(forKey: cacheDefaultsKey) as? [String: String]) ?? [:]
        if let id = map[key], isSessionID(id), await sessionExists(id) {
            return id
        }

        // ③ 把音频传进引擎曲库，以后就用这个会话。
        let id = try await upload(path: path, title: item.title)
        map[key] = id
        if map.count > 300 {
            map = Dictionary(uniqueKeysWithValues: Array(map).suffix(300).map { ($0.key, $0.value) })
        }
        UserDefaults.standard.set(map, forKey: cacheDefaultsKey)
        return id
    }

    private static func cacheKey(for path: String) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(path)|\(size)|\(Int(mtime))"
    }

    private static func sessionExists(_ id: String) async -> Bool {
        var req = URLRequest(url: engineURL("/api/sessions/\(id)"))
        req.timeoutInterval = 5
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    private static func upload(path: String, title: String) async throws -> String {
        let fileURL = URL(fileURLWithPath: path)
        let ext = fileURL.pathExtension.isEmpty ? "flac" : fileURL.pathExtension
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw Failure.noAudio(title)
        }
        let base = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? fileURL.deletingPathExtension().lastPathComponent : title
        let filename = "MIR - \(base).\(ext)"
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let encoded = filename.addingPercentEncoding(withAllowedCharacters: allowed) ?? filename

        var req = URLRequest(url: engineURL("/api/library/upload"))
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(encoded, forHTTPHeaderField: "X-Filename")
        req.setValue("default", forHTTPHeaderField: "X-Workspace")
        req.httpBody = data

        do {
            let (rdata, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                throw Failure.engine(i18n("ACE Music 回了一句看不懂的话。"))
            }
            let obj = (try? JSONSerialization.jsonObject(with: rdata)) as? [String: Any] ?? [:]
            guard http.statusCode == 200 else {
                let msg = (obj["error"] as? String) ?? (obj["message"] as? String) ?? ""
                throw Failure.engine(msg.isEmpty ? i18n("ACE Music 返回了 HTTP %@", String(describing: http.statusCode)) : msg)
            }
            guard let id = obj["id"] as? String, isSessionID(id) else {
                throw Failure.engine(i18n("ACE Music 没有给出这首歌的会话号。"))
            }
            return id
        } catch let e as URLError {
            throw Failure.engine(i18n("连不上 ACE Music（127.0.0.1:23765）：%@", String(describing: e.localizedDescription)))
        }
    }
}
