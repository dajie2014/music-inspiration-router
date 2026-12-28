import Foundation
import AVFoundation
import CoreAudio

/// 「边生成边听」（2026-12-20）：直接跟本机 ACE Music 引擎的流式接口说话。
///
/// 引擎在边生成边发 `audio` 事件（start/end：现在有哪些采样可以拿了）。
/// 本类做三件事：
///   ① 轮询 /api/sessions/{id}/events → 记下「能听到几秒」；
///   ② /api/sessions/{id}/pcm?start=&end=&mix=preview 一段段拿 48kHz 立体声 float32；
///   ③ 把每一段做成 AVAudioPCMBuffer 排进 AVAudioPlayerNode —— 用户按了播放以后，
///      放完了就等；一有新的一段接着排，照旧往下放（不重新开播）。
///
/// 界面只看 @Published：frontierSeconds（能听几秒）、playing、waiting（等下一段）、ended。
@MainActor
final class AceLiveStream: ObservableObject {

    @Published private(set) var frontierSeconds: Double = 0
    @Published private(set) var playedSeconds: Double = 0
    @Published private(set) var playing: Bool = false
    @Published private(set) var waiting: Bool = false
    @Published private(set) var ended: Bool = false
    @Published private(set) var errorText: String = ""

    var onChange: (() -> Void)?
    var onEnded: (() -> Void)?

    let sessionID: String
    private let host: String
    private let device: AudioDeviceID?
    private let format: AVAudioFormat

    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var task: Task<Void, Never>?

    private var seenSeq = 0
    private var frontierFrames = 0
    private var fetchedFrames = 0
    private var scheduledFrames = 0
    private var playedFrames = 0
    private var finalFrames: Int? = nil
    private var generationDone = false
    private var wantPlay = false
    private var finished = false
    private var trace = ""   // 自检用：start/play 那一刻引擎到底跑没跑

    init(sessionID: String, host: String = "http://127.0.0.1:23765", device: AudioDeviceID?) {
        self.sessionID = sessionID
        var h = host
        while h.hasSuffix("/") { h.removeLast() }
        self.host = h
        self.device = device
        self.format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                    channels: 2, interleaved: false)!
    }

    // MARK: - 起

    /// 开始盯着这个会话（还没开始放；有音频了再等用户按播放键）。
    func start() {
        guard task == nil else { return }
        guard ensureEngine() else { return }
        task = Task { @MainActor in await self.run() }
    }

    /// 开引擎 + 接播放节点 —— 这一块照 DevicePlayer 的做法选输出声卡。
    private func ensureEngine() -> Bool {
        if engine != nil { return true }
        let e = AVAudioEngine()
        let n = AVAudioPlayerNode()
        e.attach(n)

        if let d = device, let unit = e.outputNode.audioUnit {
            var value = d
            _ = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                     kAudioUnitScope_Global, 0, &value,
                                     UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        e.connect(n, to: e.mainMixerNode, format: format)
        e.prepare()
        do {
            try e.start()
        } catch {
            errorText = i18n("边听的声音没开起来：%@", String(describing: (error.localizedDescription)))
            onChange?()
            return false
        }
        trace += " [start running=\(e.isRunning)]"
        engine = e
        node = n
        return true
    }

    // MARK: - 用户按播放 / 暂停

    @discardableResult
    func play() -> Bool {
        if ended { return false }
        if engine == nil {
            guard ensureEngine() else { return false }
        }
        wantPlay = true
        // ★ 2026-12-20 实测：引擎 start 后过几秒可能自己变成 isRunning=false
        //   （系统改了音频配置 / 设备被占）—— 到真的按播放时先把它重新叫起来。
        if let e = engine, !e.isRunning {
            do { try e.start() } catch {
                errorText = i18n("边听的声音没开起来：%@", String(describing: (error.localizedDescription)))
                onChange?()
                return false
            }
            trace += " [play-restart running=\(e.isRunning)]"
        }
        if let node, !node.isPlaying { node.play() }
        trace += " [play running=\(engine?.isRunning ?? false) nodePlaying=\(node?.isPlaying ?? false)]"
        if !playing { playing = true }
        updateWaiting()
        onChange?()
        return true
    }

    func pause() {
        wantPlay = false
        node?.pause()
        if playing { playing = false }
        if waiting { waiting = false }
        onChange?()
    }

    func stop() {
        task?.cancel()
        task = nil
        wantPlay = false
        node?.stop()
        engine?.stop()
        node = nil
        engine = nil
        playing = false
        waiting = false
    }

    // MARK: - 事件环

    private func run() async {
        while !Task.isCancelled {
            // 引擎自己停了就把它重新叫起来（见 play() 那条注释）。
            if let e = engine, !e.isRunning {
                do {
                    try e.start()
                    trace += " [loop-restart running=\(e.isRunning)]"
                    if wantPlay, let node, !node.isPlaying { node.play() }
                } catch {
                    trace += " [loop-restart-fail]"
                }
            }
            do {
                let n = try await pollEvents()
                try await fetchAvailable()
                updateWaiting()
                checkFinished()
                if generationDone && fetchedFrames >= frontierFrames { break }
                if n >= 256 { continue }   // 一页还没读完，马上接着翻
            } catch {
                if Task.isCancelled { return }
                let msg = i18n("边听：%@", String(describing: (error.localizedDescription)))
                if errorText != msg { errorText = msg; onChange?() }
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        checkFinished()
    }

    @discardableResult
    private func pollEvents() async throws -> Int {
        let obj = try await getJSON("/api/sessions/\(sessionID)/events?since=\(seenSeq)")
        let events = (obj["events"] as? [[String: Any]]) ?? []
        for e in events {
            if let seq = Self.num(e["seq"]) { seenSeq = max(seenSeq, Int(seq)) }
            switch (e["event"] as? String) ?? "" {
            case "audio":
                if let end = Self.num(e["end"]) {
                    let f = Int(end.rounded())
                    if f > frontierFrames {
                        frontierFrames = f
                        updateFrontier()
                    }
                }
            case "error":
                let m = (e["message"] as? String) ?? i18n("ACE Music 报了一个错")
                if errorText != m { errorText = m; onChange?() }
            case "status":
                if let s = e["samples"] as? NSNumber, s.intValue > 0 { finalFrames = s.intValue }
            default: break
            }
        }
        let st = (obj["status"] as? String) ?? ""
        if st == "complete" || st == "stopped" || st == "failed" {
            if !generationDone {
                generationDone = true
                if let f = finalFrames, f > frontierFrames {
                    frontierFrames = f
                    updateFrontier()
                }
                if finalFrames == nil { finalFrames = frontierFrames }
            }
        }
        return events.count
    }

    private func updateFrontier() {
        let sec = Double(frontierFrames) / 48000
        if frontierSeconds != sec { frontierSeconds = sec; onChange?() }
    }

    private func updateWaiting() {
        let w = playing && scheduledFrames <= playedFrames && !ended
        if waiting != w { waiting = w; onChange?() }
    }

    private func checkFinished() {
        guard !finished, generationDone else { return }
        checkFinishedAfterBuffer()
    }

    private func checkFinishedAfterBuffer() {
        guard !finished, generationDone else { return }
        let target = max(frontierFrames, finalFrames ?? 0)
        if target == 0 {
            // 没有音频（失败 / 没有生成出东西）：不冒充「播完了」
            return
        }
        if playedFrames >= target && scheduledFrames >= target {
            finish()
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        ended = true
        playing = false
        waiting = false
        task?.cancel()
        node?.stop()
        engine?.stop()
        onChange?()
        onEnded?()
    }

    // MARK: - 拿 PCM 并排进播放节点

    private func fetchAvailable() async throws {
        guard let node else { return }
        while fetchedFrames < frontierFrames {
            let end = min(frontierFrames, fetchedFrames + 480_000)  // 一次最多 10 秒
            let data = try await getPCM(start: fetchedFrames, end: end)
            let frames = end - fetchedFrames
            guard data.count == frames * 8 else {
                throw NSError(domain: "AceLiveStream", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: i18n("音频长度对不上（要 %@ 字节，拿到 %@）", String(describing: (frames * 8)), String(describing: (data.count))),
                ])
            }
            schedule(data, frames: frames)
            fetchedFrames = end
            _ = node
        }
    }

    private func schedule(_ data: Data, frames: Int) {
        guard let node,
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                             frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let src = raw.bindMemory(to: Float32.self)
            guard let ch = buffer.floatChannelData else { return }
            let left = ch[0], right = ch[1]
            for i in 0..<frames {
                left[i] = src[2 * i]
                right[i] = src[2 * i + 1]
            }
        }
        scheduledFrames += frames
        let endFrame = scheduledFrames
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in self?.bufferPlayed(until: endFrame) }
        }
        if wantPlay && !node.isPlaying { node.play() }
        updateWaiting()
    }

    private func bufferPlayed(until endFrame: Int) {
        if endFrame > playedFrames {
            playedFrames = endFrame
            let sec = Double(playedFrames) / 48000
            if playedSeconds != sec { playedSeconds = sec; onChange?() }
        }
        updateWaiting()
        if wantPlay, scheduledFrames > playedFrames, node?.isPlaying != true { node?.play() }
        checkFinishedAfterBuffer()
    }

    // MARK: - HTTP

    private func getJSON(_ path: String) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: host + path)!)
        req.timeoutInterval = 30
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw NSError(domain: "AceLiveStream", code: -1, userInfo: [
                NSLocalizedDescriptionKey: i18n("ACE Music 回了一句看不懂的话"),
            ])
        }
        if http.statusCode != 200 {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let msg = (obj["error"] as? String) ?? i18n("ACE Music 返回 %@", String(describing: (http.statusCode)))
            throw NSError(domain: "AceLiveStream", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: msg,
            ])
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "AceLiveStream", code: -2, userInfo: [
                NSLocalizedDescriptionKey: i18n("ACE Music 回的不是 JSON"),
            ])
        }
        return obj
    }

    private func getPCM(start: Int, end: Int) async throws -> Data {
        var comps = URLComponents(string: host + "/api/sessions/\(sessionID)/pcm")!
        comps.queryItems = [
            URLQueryItem(name: "start", value: String(start)),
            URLQueryItem(name: "end", value: String(end)),
            URLQueryItem(name: "mix", value: "preview"),
        ]
        var req = URLRequest(url: comps.url!)
        req.timeoutInterval = 60
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw NSError(domain: "AceLiveStream", code: -1, userInfo: [
                NSLocalizedDescriptionKey: i18n("ACE Music 回的音频看不懂"),
            ])
        }
        if http.statusCode != 200 {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let msg = (obj["error"] as? String) ?? i18n("取音频失败（%@）", String(describing: (http.statusCode)))
            throw NSError(domain: "AceLiveStream", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: msg,
            ])
        }
        return data
    }

    private static func num(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    /// 自检用的诊断串（2026-12-20）：卡住时能看到是引擎没开、没排进队列，还是没回调。
    var debugSummary: String {
        "engine=\(engine != nil) running=\(engine?.isRunning ?? false) node=\(node != nil)"
            + " nodePlaying=\(node?.isPlaying ?? false) frontierFrames=\(frontierFrames)"
            + " fetched=\(fetchedFrames) scheduled=\(scheduledFrames) played=\(playedFrames)"
            + " final=\(finalFrames.map(String.init) ?? "-") done=\(generationDone)"
            + " err=\(errorText) \(trace)"
    }
}
