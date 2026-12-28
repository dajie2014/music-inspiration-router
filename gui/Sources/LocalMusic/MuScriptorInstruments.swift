import Foundation

/// MuScriptor 认得哪些乐器（2026-10-29 加「改改乐器」时整理）。
///
/// 模型内部把 128 个 MIDI 音色归成 36 组（35 类乐器 + 鼓），这一份就是那 36 组。
/// 它有两个用处：
///   ① 界面上给人勾 —— 「这首歌里其实有哪几样」；
///   ② 交给模型时写成 `--request-option instruments=...`，**勾了只出勾中的**。
///
/// ⚠️ 三句实话（写在这里，也写在界面上）：
///   · 勾上不是「让它更准」，是「让它只出这些」。漏勾一样，那样就没了。
///   · 一个都不勾 = 让它自己判断（默认就是这样，最省事）。
///   · 这张表里**没有中国民族乐器**（古筝、琵琶、二胡都不在）——
///     遇到民乐它会归到最近的西洋音色上，点名也治不了这个。
///
/// 依据：`audio.cpp/docs/models/muscriptor.md` 的 `instruments` 一栏，
/// 以及 `src/models/muscriptor/tokenizer.cpp` 里的组表。
struct MuScriptorInstrument: Identifiable, Hashable {
    /// 传给模型的英文名，也是事件 JSON 里 `instrument` 字段的值。
    let key: String
    /// 界面上说的中文。
    let chinese: String
    /// 分组，只为了让清单排得有条理。
    let group: String
    var id: String { key }
}

enum MuScriptorInstrumentCatalog {

    /// 分组顺序 —— 跟 GM 音色表的顺序大体一致，找起来顺手。
    static var groups: [String] { [i18n("键盘"), i18n("吉他贝斯"), i18n("弦乐"), i18n("铜管"), i18n("木管"), i18n("打击"), i18n("合成与其它")] }

    static var all: [MuScriptorInstrument] { [
        .init(key: "acoustic_piano", chinese: i18n("原声钢琴"), group: i18n("键盘")),
        .init(key: "electric_piano", chinese: i18n("电钢琴"), group: i18n("键盘")),
        .init(key: "chromatic_percussion", chinese: i18n("钟琴类（钢片琴、马林巴）"), group: i18n("键盘")),
        .init(key: "organ", chinese: i18n("风琴"), group: i18n("键盘")),

        .init(key: "acoustic_guitar", chinese: i18n("原声吉他"), group: i18n("吉他贝斯")),
        .init(key: "clean_electric_guitar", chinese: i18n("清音电吉他"), group: i18n("吉他贝斯")),
        .init(key: "distorted_electric_guitar", chinese: i18n("失真吉他"), group: i18n("吉他贝斯")),
        .init(key: "acoustic_bass", chinese: i18n("原声贝斯"), group: i18n("吉他贝斯")),
        .init(key: "electric_bass", chinese: i18n("电贝斯"), group: i18n("吉他贝斯")),

        .init(key: "violin", chinese: i18n("小提琴"), group: i18n("弦乐")),
        .init(key: "viola", chinese: i18n("中提琴"), group: i18n("弦乐")),
        .init(key: "cello", chinese: i18n("大提琴"), group: i18n("弦乐")),
        .init(key: "contrabass", chinese: i18n("低音提琴"), group: i18n("弦乐")),
        .init(key: "orchestral_harp", chinese: i18n("竖琴"), group: i18n("弦乐")),
        .init(key: "string_ensemble", chinese: i18n("弦乐组"), group: i18n("弦乐")),

        .init(key: "trumpet", chinese: i18n("小号"), group: i18n("铜管")),
        .init(key: "trombone", chinese: i18n("长号"), group: i18n("铜管")),
        .init(key: "tuba", chinese: i18n("大号"), group: i18n("铜管")),
        .init(key: "french_horn", chinese: i18n("圆号"), group: i18n("铜管")),
        .init(key: "brass_section", chinese: i18n("铜管组"), group: i18n("铜管")),

        .init(key: "soprano_and_alto_sax", chinese: i18n("高音/中音萨克斯"), group: i18n("木管")),
        .init(key: "tenor_sax", chinese: i18n("次中音萨克斯"), group: i18n("木管")),
        .init(key: "baritone_sax", chinese: i18n("上低音萨克斯"), group: i18n("木管")),
        .init(key: "oboe", chinese: i18n("双簧管"), group: i18n("木管")),
        .init(key: "english_horn", chinese: i18n("英国管"), group: i18n("木管")),
        .init(key: "bassoon", chinese: i18n("大管"), group: i18n("木管")),
        .init(key: "clarinet", chinese: i18n("单簧管"), group: i18n("木管")),
        .init(key: "flutes", chinese: i18n("长笛类（含短笛、竖笛）"), group: i18n("木管")),

        .init(key: "timpani", chinese: i18n("定音鼓"), group: i18n("打击")),
        .init(key: "drums", chinese: i18n("鼓组"), group: i18n("打击")),

        .init(key: "voice", chinese: i18n("人声"), group: i18n("合成与其它")),
        .init(key: "synth_lead", chinese: i18n("合成主音"), group: i18n("合成与其它")),
        .init(key: "synth_pad", chinese: i18n("合成铺底"), group: i18n("合成与其它")),
        .init(key: "synth_strings", chinese: i18n("合成弦乐"), group: i18n("合成与其它")),
        .init(key: "orchestra_hit", chinese: i18n("管弦乐重击"), group: i18n("合成与其它")),
    ] }

    static func instruments(in group: String) -> [MuScriptorInstrument] {
        all.filter { $0.group == group }
    }

    /// 英文名 → 中文名。界面把事件 JSON 里的 key 翻成人话时用。
    static func chinese(for key: String) -> String {
        all.first { $0.key == key }?.chinese ?? key
    }
}
