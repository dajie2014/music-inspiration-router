import SwiftUI
import Foundation

/// ACE Music 官方内置的提示词示例（200 条），从本机引擎 http://127.0.0.1:23765/examples.json 取。
struct AceExample: Identifiable, Decodable {
    let id: String
    let language: String?
    let family: String?
    let style: String?
    let caption: String
    let lyrics: String?

    private enum CodingKeys: String, CodingKey { case id, language, family, style, caption, lyrics }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        language = try? c.decode(String.self, forKey: .language)
        family = try? c.decode(String.self, forKey: .family)
        style = try? c.decode(String.self, forKey: .style)
        caption = (try? c.decode(String.self, forKey: .caption)) ?? ""
        lyrics = try? c.decode(String.self, forKey: .lyrics)
    }
}

/// 用户自己存进 ACE Music 的「我的提示词」（/api/prompts）。
struct AceSavedPrompt: Identifiable, Decodable {
    let id: String
    let name: String?
    let caption: String?
    let lyrics: String?

    private enum CodingKeys: String, CodingKey { case id, name, caption, lyrics }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        name = try? c.decode(String.self, forKey: .name)
        caption = try? c.decode(String.self, forKey: .caption)
        lyrics = try? c.decode(String.self, forKey: .lyrics)
    }
}

struct AcePromptsResponse: Decodable { let prompts: [AceSavedPrompt] }

/// MIR 里的「官方提示词示例」面板：
///   带风格标签（family）筛选；可搜关键词、随机一条；
///   选中的描述+歌词可回表单里手动改；也能把「当前描述+歌词」保存提交成「我的提示词」。
struct AceExamplesSheet: View {
    let currentCaption: String
    let currentLyrics: String
    let onPick: (_ caption: String, _ lyrics: String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var examples: [AceExample] = []
    @State private var prompts: [AceSavedPrompt] = []
    @State private var query = ""
    @State private var family = "全部"
    @State private var errorText = ""
    @State private var loading = true
    @State private var saveName = ""
    @State private var saveStatus = ""

    private var families: [String] {
        var out = ["全部", "我的提示词"]
        for ex in examples {
            if let f = ex.family, !f.isEmpty, !out.contains(f) { out.append(f) }
        }
        return out
    }

    private var filteredExamples: [AceExample] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return examples.filter { ex in
            if family != "全部" && (ex.family ?? "") != family { return false }
            if q.isEmpty { return true }
            return [ex.id, ex.language ?? "", ex.family ?? "", ex.style ?? "", ex.caption, ex.lyrics ?? ""]
                .joined(separator: " ").lowercased().contains(q)
        }
    }

    private var filteredPrompts: [AceSavedPrompt] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return prompts.filter { p in
            if q.isEmpty { return true }
            return [p.name ?? "", p.caption ?? "", p.lyrics ?? ""].joined(separator: " ").lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(i18n("ACE Music 官方示例")).font(.system(size: 14, weight: .semibold))
                Text(i18n("点一条：描述和歌词一起填进去（%@ 条官方 + %@ 条我的）", String(describing: (examples.count)), String(describing: (prompts.count))))
                    .font(.system(size: 11)).foregroundStyle(Palette.textSecondary)
                Spacer()
                Button(i18n("随机一条")) {
                    if let ex = examples.randomElement() { onPick(ex.caption, ex.lyrics ?? "") ; dismiss() }
                }
                .disabled(examples.isEmpty)
                Button(i18n("关闭")) { dismiss() }.keyboardShortcut(.escape)
            }
            .padding(12)
            Divider()
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(Palette.textSecondary)
                TextField(i18n("搜关键词（如 jazz、rock、zh、中文、country）"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
            }
            .padding(10)
            Divider()
            // 风格标签（family）：点一个按它筛；「我的提示词」里是自己存进去的
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(families, id: \.self) { f in
                        Button(i18n(f)) { family = f }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(family == f ? .white : Palette.textPrimary)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(Capsule().fill(family == f ? Palette.accent : Palette.field))
                            .overlay(Capsule().stroke(family == f ? Palette.accent : Palette.stroke))
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
            Divider()
            content
            Divider()
            // 保存提交：把当前表单里的描述+歌词（已手动改过的）存成「我的提示词」
            HStack(spacing: 8) {
                Text(i18n("把当前描述+歌词存成「我的提示词」："))
                    .font(.system(size: 11)).foregroundStyle(Palette.textSecondary)
                TextField(i18n("起个名字（留空 = 用描述开头）"), text: $saveName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .frame(maxWidth: 260)
                Button(i18n("保存提交")) { saveCurrent() }
                    .disabled(currentCaption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if !saveStatus.isEmpty {
                    Text(saveStatus).font(.system(size: 11)).foregroundStyle(Palette.textSecondary)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
        }
        .frame(minWidth: 760, minHeight: 560)
        .background(Palette.windowBG)
        .task { await loadAll() }
    }

    @ViewBuilder
    private var content: some View {
        if loading {
            ProgressView(i18n("正在取官方示例…")).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !errorText.isEmpty {
            Text(i18n("取不到官方示例：%@", String(describing: (errorText))))
                .foregroundStyle(Color(red: 0.85, green: 0.55, blue: 0.15))
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if family == "我的提示词" {
            if filteredPrompts.isEmpty {
                Text(i18n("还没有保存过提示词 —— 改好描述/歌词，点下面「保存提交」。"))
                    .font(.system(size: 12)).foregroundStyle(Palette.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(filteredPrompts) { p in
                            Button {
                                onPick(p.caption ?? "", p.lyrics ?? "")
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text((p.name ?? "我的提示词") + i18n("  [我的]"))
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(Palette.textPrimary)
                                    Text(String((p.caption ?? "").prefix(170)))
                                        .font(.system(size: 11))
                                        .foregroundStyle(Palette.textSecondary)
                                        .lineLimit(2)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }
                }
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(filteredExamples) { ex in
                        Button {
                            onPick(ex.caption, ex.lyrics ?? "")
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text("#\(ex.id)  [\(ex.language ?? "")]")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(Palette.textPrimary)
                                    Text("\(ex.family ?? "")\(ex.style.map { " · \($0)" } ?? "")")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(Palette.accent)
                                        .padding(.horizontal, 6).padding(.vertical, 1)
                                        .background(Capsule().fill(Palette.accent.opacity(0.14)))
                                }
                                Text(String(ex.caption.prefix(170)))
                                    .font(.system(size: 11))
                                    .foregroundStyle(Palette.textSecondary)
                                    .lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                }
            }
        }
    }

    private func loadAll() async {
        loading = true
        defer { loading = false }
        if examples.isEmpty {
            guard let url = URL(string: "http://127.0.0.1:23765/examples.json") else {
                errorText = i18n("地址不对")
                return
            }
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                examples = try JSONDecoder().decode([AceExample].self, from: data)
            } catch {
                errorText = error.localizedDescription
            }
        }
        await loadPrompts()
    }

    private func loadPrompts() async {
        guard let url = URL(string: "http://127.0.0.1:23765/api/prompts") else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let resp = try JSONDecoder().decode(AcePromptsResponse.self, from: data)
            await MainActor.run { prompts = resp.prompts }
        } catch {}
    }

    private func saveCurrent() {
        let cap = currentCaption.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cap.isEmpty else { return }
        let name = saveName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? String(cap.prefix(24)) : saveName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: "http://127.0.0.1:23765/api/prompts") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "action": "save", "caption": cap, "lyrics": currentLyrics,
            "name": name, "language": "", "style": ""
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        Task {
            do {
                let (_, resp) = try await URLSession.shared.data(for: req)
                if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    await MainActor.run { saveStatus = i18n("保存失败（HTTP %@）", String(describing: (http.statusCode))) }
                    return
                }
                await MainActor.run { saveName = ""; saveStatus = i18n("已存进「我的提示词」：《%@》", String(describing: (name))) }
                await loadPrompts()
            } catch {
                await MainActor.run { saveStatus = i18n("保存失败：%@", String(describing: (error.localizedDescription))) }
            }
        }
    }
}
