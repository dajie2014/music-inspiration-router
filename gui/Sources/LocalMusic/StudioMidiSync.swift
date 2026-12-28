import Foundation

/// 把 Studio 的产物自动放进**这首歌自己的文件夹**（灵感路由 app 有外盘写权限）：
/// · <歌曲文件夹>/Studio Audio/<轨名>.flac —— 每一条分出来的音频（无损 FLAC）
/// · <歌曲文件夹>/Studio MIDI/<轨名>.mid + all.mid —— 笔记转出来的、改完保存的音符
///
/// 为什么：官方 Studio 把分轨和音符都存进 ACE Music 引擎的曲库（外盘 ACE Music Flash），
/// 用户要在自己这首歌的文件夹里直接看到音频和 .mid，拖进任何 DAW 接着改。
/// 面板开着时每 1.5 秒问一下引擎：分轨音频按「这一批分轨」的完成时间做指纹，变了才重下；
/// 音符只问有音符的轨，内容一变就取 MIDI 写盘。面板关了任务就停，下次打开再对一遍。
final class StudioMidiSync {
    private let sessionID: String
    private let folder: URL
    private let panel = "http://127.0.0.1:23766"
    private var lastSignature: [String: String] = [:]
    private var lastAll = ""
    private var audioBatchSignature = ""
    private var audioSaved: Set<String> = []
    private var busy = false

    init(sessionID: String, folder: URL) {
        self.sessionID = sessionID
        self.folder = folder
    }

    private var engineBase: String {
        if let raw = ProcessInfo.processInfo.environment["ACEMUSIC_HOST"], !raw.isEmpty {
            return raw.hasSuffix("/") ? String(raw.dropLast()) : raw
        }
        return "http://127.0.0.1:23765"
    }

    func run() async {
        while !Task.isCancelled {
            await tick()
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
    }

    private func get(_ url: URL, timeout: TimeInterval = 20) async -> Data? {
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        return data
    }

    private func tick() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        guard let stateData = await get(URL(string: "\(engineBase)/api/sessions/\(sessionID)/stems")!),
              let state = try? JSONSerialization.jsonObject(with: stateData) as? [String: Any],
              let stems = state["stems"] as? [[String: Any]] else { return }

        // 分轨音频：先存进 Studio Audio/（就算还没转 MIDI 也存）。
        if !stems.isEmpty { await syncAudio(state: state, stems: stems) }

        let noted: [String] = stems.compactMap { stem in
            guard (stem["notes"] as? Bool) == true else { return nil }
            return stem["name"] as? String
        }
        if noted.isEmpty { return }

        var changed = false
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        for name in noted {
            guard let enc = name.addingPercentEncoding(withAllowedCharacters: allowed),
                  let notesData = await get(URL(string: "\(engineBase)/api/sessions/\(sessionID)/stems/\(enc)/notes")!) else { continue }
            let sig = signature(notesData)
            if lastSignature[name] == sig { continue }
            guard let midi = await get(URL(string: "\(panel)/studio/midi?id=\(sessionID)&track=\(enc)")!) else { continue }
            if write(midi, filename: safeName(name) + ".mid") {
                lastSignature[name] = sig
                changed = true
            }
        }

        // 合集：所有有音符的轨（各自的部分）放进一个多轨 MIDI，拖一次进 DAW 全都有。
        let allSig = noted.sorted().map { "\($0)=\(lastSignature[$0] ?? "")" }.joined(separator: "\n")
        if changed || allSig != lastAll {
            if let midi = await get(URL(string: "\(panel)/studio/midi-all?id=\(sessionID)")!, timeout: 60) {
                if write(midi, filename: "all.mid") { lastAll = allSig }
            }
        }
    }

    // MARK: - 分轨音频 → Studio Audio/<轨名>.flac

    /// 用「会话号 + 这一批分轨的完成时间 + 轨名列表」做指纹。重新分轨后 finished 变了 → 全部重下覆盖；
    /// 同一批里只补没下成功的，不重复下载。
    private func syncAudio(state: [String: Any], stems: [[String: Any]]) async {
        let names = stems.compactMap { $0["name"] as? String }
        guard !names.isEmpty else { return }
        let dir = folder.appendingPathComponent("Studio Audio", isDirectory: true)
        let finished = (state["finished"] as? NSNumber)?.stringValue ?? ""
        let sig = "\(sessionID)|\(finished)|" + names.sorted().joined(separator: ",")
        let manifest = loadManifest(dir)
        let manifestMatches = (manifest["signature"] as? String) == sig
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

        if audioBatchSignature != sig {
            var saved = Set<String>()
            if manifestMatches {
                for name in names {
                    let file = dir.appendingPathComponent(safeName(name) + ".flac")
                    if FileManager.default.fileExists(atPath: file.path) { saved.insert(name) }
                }
            }
            audioSaved = saved
            audioBatchSignature = sig
        }

        for name in names {
            let file = dir.appendingPathComponent(safeName(name) + ".flac")
            if audioSaved.contains(name), FileManager.default.fileExists(atPath: file.path) { continue }
            audioSaved.remove(name)
            if Task.isCancelled { return }
            guard let enc = name.addingPercentEncoding(withAllowedCharacters: allowed),
                  let data = await get(URL(string: "\(engineBase)/api/sessions/\(sessionID)/stems/\(enc)/audio.flac")!, timeout: 300),
                  data.count > 8, data.prefix(4) == Data("fLaC".utf8) else { continue }
            if writeFlac(data, name: name, dir: dir) { audioSaved.insert(name) }
        }

        if audioSaved.count == Set(names).count, !manifestMatches {
            writeManifest(signature: sig, tracks: names, dir: dir)
        }
    }

    private func loadManifest(_ dir: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(".manifest.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    private func writeManifest(signature: String, tracks: [String], dir: URL) {
        let payload: [String: Any] = ["signature": signature, "session": sessionID, "tracks": tracks]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: dir.appendingPathComponent(".manifest.json"), options: .atomic)
    }

    private func writeFlac(_ data: Data, name: String, dir: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: dir.appendingPathComponent(safeName(name) + ".flac"), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    // MARK: - 音符 → Studio MIDI/<轨名>.mid

    /// 只比「音符 + 是否改过」，别让返回里的耗时秒数之类影响判断。
    private func signature(_ data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let payload: [String: Any] = ["parts": obj["parts"] ?? [], "edited": (obj["edited"] as? Bool) ?? false]
            if let d = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
                return String(decoding: d, as: UTF8.self)
            }
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func safeName(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|")
        return name.components(separatedBy: bad).joined(separator: "_")
    }

    private func write(_ data: Data, filename: String) -> Bool {
        guard data.count > 14, data.prefix(4) == Data("MThd".utf8) else { return false }
        let dir = folder.appendingPathComponent("Studio MIDI", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: dir.appendingPathComponent(filename), options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
