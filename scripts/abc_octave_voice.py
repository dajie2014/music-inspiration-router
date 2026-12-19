#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 ABC 谱里某一条声部整体搬一个八度（2026-12-19 加）。

为什么要有它：ACE Music 的谱子里，人声（Vocal）记在高八度、伴奏（Ins）不是。
给 Dorico 看的 MusicXML 已经把 Vocal 降下来了；改完 XML 再转回 ABC 时，
只把 Vocal 升回去、伴奏不动 —— 否则伴奏会被一起抬高八度。
（`abcxml to-abc` 是两条声部一起升，那是 YuE2 的规矩，ACE Music 不适用。）

用法：
    abc_octave_voice.py in.abc out.abc [--voice vocal] [--octaves +1]

只认 ABC 的音符记号（含临时升降号、八度逗号/撇号、和弦方括号、装饰音）；
`"和弦名"` 引号里的不算、`w:` 歌词行不算、字段行不算。
找不到目标声部时原样复制，并往 stderr 说一句（退出码仍是 0，不拖垮生成）。
"""
import argparse
import re
import sys


def voice_headers(rest: str):
    """一行 `V:` 后面的描述 → 能不能认出这是人声声部。"""
    low = rest.lower()
    names = re.findall(r'(?:nm|snm|name)\s*=\s*"([^"]*)"', rest, re.I)
    text = " ".join(names).lower() + " " + low
    return bool(re.search(r'vocal|lead|sing|人声|主唱', text))


def shift_note(acc: str, letter: str, marks: str, delta: int) -> str:
    if delta == 0:
        return acc + letter + marks
    lower = letter.islower()
    base = 5 if lower else 4
    commas = marks.count(',')
    quotes = marks.count("'")
    idx = base - commas + quotes + delta
    # 夹进可写的八度范围（太夸张的输入就别乱改了）
    idx = max(0, min(9, idx))
    if idx >= 5:
        return acc + letter.lower() + "'" * (idx - 5)
    return acc + letter.upper() + ',' * (4 - idx)


NOTE_RE = re.compile(r'([\^_=]{0,2})([A-Ga-g])([,\']*)')


def shift_music_line(line: str, delta: int) -> str:
    out = []
    in_quote = False
    buf = []
    for ch in line:
        if ch == '"':
            if buf:
                out.append(NOTE_RE.sub(lambda m: shift_note(m.group(1), m.group(2), m.group(3), delta),
                                       "".join(buf)))
                buf = []
            in_quote = not in_quote
            out.append(ch)
        elif in_quote:
            out.append(ch)
        else:
            buf.append(ch)
    if buf:
        out.append(NOTE_RE.sub(lambda m: shift_note(m.group(1), m.group(2), m.group(3), delta),
                               "".join(buf)))
    return "".join(out)


FIELD_RE = re.compile(r'^\s*[A-Za-z%%]:')


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("src")
    ap.add_argument("dst")
    ap.add_argument("--voice", default="vocal")
    ap.add_argument("--octaves", type=int, default=1)
    args = ap.parse_args()

    with open(args.src, encoding="utf-8") as f:
        lines = f.read().splitlines(keepends=True)

    target_ids = set()
    for ln in lines:
        m = re.match(r'^\s*V:\s*(\S+)(.*)$', ln)
        if m:
            vid, rest = m.group(1), m.group(2)
            if vid.lower() == args.voice or voice_headers(rest):
                target_ids.add(vid)
    if not target_ids:
        # 没有任何 V: 声明：整份当一条声部处理（单声部 ABC 常见）
        has_any_v = any(re.match(r'^\s*V:', ln) for ln in lines)
        if has_any_v:
            sys.stderr.write("abc_octave_voice: 没认出人声声部，原样输出\n")
            with open(args.dst, "w", encoding="utf-8") as f:
                f.writelines(lines)
            return 0
        target_ids = {None}

    cur = None
    out = []
    for ln in lines:
        m = re.match(r'^\s*V:\s*(\S+)', ln)
        if m:
            cur = m.group(1)
            out.append(ln)
            continue
        s = ln.lstrip()
        if cur in target_ids and not FIELD_RE.match(s) and s and not s.startswith("%"):
            out.append(shift_music_line(ln, args.octaves))
        else:
            out.append(ln)

    with open(args.dst, "w", encoding="utf-8") as f:
        f.writelines(out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
