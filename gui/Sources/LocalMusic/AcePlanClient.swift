import Foundation

/// ACE Music V1 Flash 的「预览 plan」客户端（2026-12-20）。
///
/// 官方做法（ACE Music 的 docs/API.md「Preview and edit a Flash plan」）：
///   发描述 + 歌词，abc:false、music:false —— 只让模型想一份方案
///   （bpm / keyscale / timesignature / duration / language / caption），不出声、不写谱；
///   等最终那条 `metadata` 事件（中途的 metadata_preview 不算）。
///   想好之后把字段摆进界面的「编辑 plan」；生成时由 ace_music_adapter.sh 带回去。
enum AcePlanClient {
    struct Plan: Equatable {
        var caption: String = ""
        var bpm: Int? = nil
        var keyscale: String = ""
        var timesignature: String = ""
        var duration: Double = 0
        var language: String = ""
        var seed: Int = 42
    }

    enum Failure: LocalizedError {
        case badReply(String)
        case engine(String)

        var errorDescription: String? {
            switch self {
            case .badReply(let s): return s
            case .engine(let s): return s
            }
        }
    }

    private static var base: URL {
        if let raw = ProcessInfo.processInfo.environment["ACEMUSIC_HOST"],
           !raw.isEmpty, let url = URL(string: raw) {
            return url
        }
        return URL(string: "http://127.0.0.1:23765")!
    }

    private static func url(_ path: String) -> URL {
        var s = base.absoluteString
        while s.hasSuffix("/") { s.removeLast() }
        return URL(string: s + path)!
    }

    /// 一次 JSON 往返；非 200 就把引擎给的 error 拿出来当人话。
    private static func json(_ path: String, method: String = "GET",
                             body: [String: Any]? = nil, timeout: TimeInterval = 60) async throws -> [String: Any] {
        var req = URLRequest(url: url(path))
        req.httpMethod = method
        req.timeoutInterval = timeout
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                throw Failure.badReply(i18n("ACE Music 回了一句看不懂的话。"))
            }
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            if http.statusCode != 200 {
                let msg = (obj["error"] as? String) ?? (obj["message"] as? String) ?? ""
                throw Failure.engine(msg.isEmpty ? i18n("ACE Music 返回了 HTTP %@", String(describing: (http.statusCode))) : msg)
            }
            return obj
        } catch let e as URLError {
            throw Failure.engine(i18n("连不上 ACE Music（127.0.0.1:23765）：%@", String(describing: (e.localizedDescription))))
        }
    }

    private static func text(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }

    private static func number(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    /// 只出方案（abc:false + music:false）→ 等最终 metadata → 返回方案。
    static func preview(caption: String, lyrics: String, duration: Double?, seed: Int) async throws -> Plan {
        var body: [String: Any] = [
            "caption": caption,
            "seed": seed,
            "abc": false,
            "music": false,
        ]
        // ★ 2026-12-20：「自动时长」= 连预览这一趟也不给 duration —— 让模型按提示词定。
        if let duration { body["duration"] = duration }
        let ly = lyrics.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ly.isEmpty && ly != "[Instrumental]" { body["lyrics"] = lyrics }

        let session = try await json("/api/sessions", method: "POST", body: body)
        guard let id = session["id"] as? String, !id.isEmpty else {
            throw Failure.badReply(i18n("ACE Music 没给出会话编号。"))
        }
        var usedSeed = seed
        if let opts = session["options"] as? [String: Any], let n = number(opts["seed"]) {
            usedSeed = Int(n)
        }

        var seen = 0
        var meta: [String: Any]? = nil
        var status = "running"
        var lastError = ""
        let deadline = Date().addingTimeInterval(3600)
        while Date() < deadline {
            let ev = try await json("/api/sessions/\(id)/events?since=\(seen)")
            for e in (ev["events"] as? [[String: Any]] ?? []) {
                if let n = number(e["seq"]) { seen = max(seen, Int(n)) }
                switch e["event"] as? String {
                case "metadata":
                    if let m = e["metadata"] as? [String: Any] { meta = m }
                case "error":
                    lastError = text(e["message"])
                default: break
                }
            }
            status = (ev["status"] as? String) ?? status
            if status == "complete" || status == "stopped" || status == "failed" { break }
            try await Task.sleep(nanoseconds: 700_000_000)
        }

        guard let meta else {
            if status == "failed" {
                throw Failure.engine(lastError.isEmpty ? i18n("ACE Music 想方案失败。") : lastError)
            }
            throw Failure.badReply(i18n("ACE Music 没给出方案（没等到 metadata）。"))
        }

        var plan = Plan()
        plan.caption = text(meta["caption"])
        if let b = number(meta["bpm"]) { plan.bpm = Int(b.rounded()) }
        plan.keyscale = text(meta["keyscale"])
        let ts = text(meta["timesignature"]).trimmingCharacters(in: .whitespacesAndNewlines)
        plan.timesignature = (ts.split(separator: "/").first.map(String.init) ?? "").trimmingCharacters(in: .whitespaces)
        plan.duration = number(meta["duration"]) ?? (duration ?? 0)
        let lang = text(meta["language"]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        plan.language = lang.range(of: "^[a-z]{2,3}$", options: .regularExpression) != nil ? lang : ""
        plan.seed = usedSeed
        return plan
    }
}
