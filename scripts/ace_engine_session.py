#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""直接跟本机 ACE Music 引擎（HTTP）跑一趟会话 —— 2026-12-19 加。

为什么要有它：命令行 `acemusic run` 没有「只出谱不出声」(music:false) 和
「整谱移调 / 人声八度」(score_semitones / score_octaves) 的开关，
而引擎的 HTTP 接口两样都有；MIR 的「先出谱子」和「移调」只能走这条路。

用法（由 ace_music_adapter.sh 调）：
  ace_engine_session.py --host URL --params params.json --mode score-only|score-follow|generate \
      --run-dir DIR --result RESULT_JSON [--score-file ABC]
  · score-only  ：POST /api/sessions {abc:true, music:false} → 等完 → GET /score → run-dir/plan-score.abc
  · score-follow：POST /api/sessions {score:<ABC>, abc:true, score_semitones?, score_octaves?}
                  → 等完 → GET /flac → run-dir/take.flac；GET /score → run-dir/take.abc
  · generate    ：同 score-follow，但 --score-file 可有可无（2026-12-20 起 MIR 的普通生成
                  也走这里 —— 这样界面能拿到会话号，边生成边听）。
  任何模式拿到会话号都写一份 <run-dir>/session.json（id / host / mode）——
  MIR 的流式播放读它；SIGTERM 时顺手向引擎发 /stop（跟 CLI 的 Ctrl-C 一样）。
进度用 stderr 打 `Audio: N s`（adapter 的进度环照旧认这一行）。
"""
import argparse
import json
import os
import signal
import sys
import time
import urllib.error
import urllib.request


def call(host, path, body=None, timeout=120):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(host + path, data=data,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read())


def add_plan_fields(body, params):
    """把界面「编辑 plan」改过的字段带进 /api/sessions（2026-12-20）。

    空着的就不带 —— 让模型自己定。语言的代码只认 2~3 个字母（unknown = 没指定）。
    这些就是 ACE Music 官方 docs/API.md「Preview and edit a Flash plan」那几项。
    """
    caption = " ".join((params.get("plan_caption") or "").split())
    if caption:
        body["plan_caption"] = caption
        if params.get("plan_caption_prompt") is True:
            body["plan_caption_prompt"] = True
    bpm = params.get("bpm")
    if bpm not in (None, ""):
        body["bpm"] = float(bpm)
    keyscale = str(params.get("keyscale") or "").strip()
    if keyscale:
        body["keyscale"] = keyscale
    ts = str(params.get("timesignature") or "").strip()
    if ts:
        body["timesignature"] = ts.split("/")[0].strip()
    language = str(params.get("language") or "").strip().lower()
    if language and language != "unknown":
        body["language"] = language
    return body


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="http://127.0.0.1:23765")
    ap.add_argument("--params", required=True)
    ap.add_argument("--mode", choices=("score-only", "score-follow", "generate"), required=True)
    ap.add_argument("--run-dir", required=True)
    ap.add_argument("--result", required=True)
    ap.add_argument("--score-file", default="")
    args = ap.parse_args()
    host = args.host.rstrip("/")
    params = json.load(open(args.params, encoding="utf-8"))
    caption = (params.get("prompt") or "").strip()
    if not caption:
        print("描述是空的", file=sys.stderr)
        return 2
    dur_auto = params.get("duration_auto") in (True, "true", "True", 1, "1")
    body = {
        "caption": caption,
        "seed": int(params.get("seed") or 42),
        "abc": True,
    }
    # ★ 2026-12-20：用户勾了「自动」—— 不给 duration，让 plan 按提示词和 plan 自己定。
    if not dur_auto:
        body["duration"] = float(params.get("duration") or 60)
    lyr = (params.get("lyrics") or "").strip()
    if lyr and lyr != "[Instrumental]":
        body["lyrics"] = lyr
    add_plan_fields(body, params)
    if args.mode == "score-only":
        body["music"] = False
    elif args.mode == "score-follow" and not args.score_file:
        print("score-follow 需要 --score-file", file=sys.stderr)
        return 2
    else:
        # score-follow：照一份给定的谱写；generate：不带谱（或者也带一份谱）生成，plan 字段照用。
        if args.score_file:
            with open(args.score_file, encoding="utf-8") as f:
                body["score"] = f.read()
        if args.score_file:
            for key in ("score_semitones", "score_octaves"):
                try:
                    v = int(params.get(key) or 0)
                except Exception:
                    v = 0
                if v:
                    body[key] = v
    try:
        s = call(host, "/api/sessions", body, timeout=60)
    except Exception as e:
        print("提交失败：%s" % e, file=sys.stderr)
        return 5
    sid = s.get("id")
    if not sid:
        print("引擎没给出会话编号", file=sys.stderr)
        return 5
    # ★ 2026-12-20：把会话号写出来 —— MIR 的「边生成边听」靠它直接问引擎
    #   要 PCM（/api/sessions/{id}/pcm）。写 .acm/session.json，界面那一边读。
    try:
        os.makedirs(args.run_dir, exist_ok=True)
        with open(os.path.join(args.run_dir, "session.json"), "w", encoding="utf-8") as f:
            json.dump({"id": sid, "host": host, "mode": args.mode}, f)
    except Exception as e:
        print("写会话号失败：%s" % e, file=sys.stderr)

    # ★ 2026-12-20：MIR 按「停止」会 SIGTERM 这个子进程。以前只有 CLI 会顺手
    #   向引擎发 /stop；现在走 HTTP 了，这里要自己做 —— 否则脚本死了引擎还在唱。
    interrupted = {"stop": False}

    def _ask_stop(signum, frame):
        interrupted["stop"] = True

    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            signal.signal(sig, _ask_stop)
        except Exception:
            pass

    seen = 0
    last_audio = -1
    deadline = time.time() + 3600
    status = "running"
    while time.time() < deadline:
        if interrupted["stop"]:
            try:
                call(host, f"/api/sessions/{sid}/stop", {}, timeout=10)
            except Exception:
                pass
            print("被停止", file=sys.stderr)
            return 130
        try:
            ev = call(host, f"/api/sessions/{sid}/events?since={seen}", timeout=60)
        except Exception as e:
            print("读进度失败：%s" % e, file=sys.stderr)
            time.sleep(1)
            continue
        for e in ev.get("events", []):
            seen = max(seen, int(e.get("seq") or 0))
            if e.get("event") == "audio" and e.get("end"):
                sec = int(round(e["end"] / 48000.0))
                if sec != last_audio:
                    last_audio = sec
                    print("Audio: %d s" % sec, file=sys.stderr, flush=True)
            if e.get("event") == "error":
                print("出错：%s" % (e.get("message") or ""), file=sys.stderr)
            if e.get("event") == "metadata":
                md = e.get("metadata") or {}
                if md.get("duration") is not None:
                    # 「自动时长」时，这里就是模型定下的秒数（adapter 会拿它算进度）。
                    print("Duration: %s s" % md["duration"], file=sys.stderr, flush=True)
            if e.get("event") == "status" and e.get("status"):
                status = e["status"]
        status = ev.get("status") or status
        if status in ("complete", "failed", "stopped"):
            break
        time.sleep(1)
    if status not in ("complete", "stopped"):
        print("生成失败（状态：%s）" % status, file=sys.stderr)
        return 5
    out = {"id": sid}
    try:
        if args.mode == "score-only":
            sc = call(host, f"/api/sessions/{sid}/score", {}, timeout=120)
            abc = sc.get("abc") or ""
            path = args.run_dir + "/plan-score.abc"
            with open(path, "w", encoding="utf-8") as f:
                f.write(abc)
            out["file"] = None
            out["score_file"] = path
        else:
            flac = args.run_dir + "/take.flac"
            with urllib.request.urlopen(host + f"/api/sessions/{sid}/flac", timeout=300) as r:
                with open(flac, "wb") as f:
                    f.write(r.read())
            sc = call(host, f"/api/sessions/{sid}/score", {}, timeout=120)
            abc = sc.get("abc") or ""
            path = args.run_dir + "/take.abc"
            with open(path, "w", encoding="utf-8") as f:
                f.write(abc)
            out["file"] = flac
            out["score_file"] = path
    except Exception as e:
        print("取结果失败：%s" % e, file=sys.stderr)
        return 5
    with open(args.result, "w", encoding="utf-8") as f:
        json.dump(out, f, ensure_ascii=False)
    return 0


if __name__ == "__main__":
    sys.exit(main())
