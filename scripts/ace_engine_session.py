#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""直接跟本机 ACE Music 引擎（HTTP）跑一趟会话 —— 2026-12-19 加。

为什么要有它：命令行 `acemusic run` 没有「只出谱不出声」(music:false) 和
「整谱移调 / 人声八度」(score_semitones / score_octaves) 的开关，
而引擎的 HTTP 接口两样都有；MIR 的「先出谱子」和「移调」只能走这条路。

用法（由 ace_music_adapter.sh 调）：
  ace_engine_session.py --host URL --params params.json --mode score-only|score-follow \
      --run-dir DIR --result RESULT_JSON [--score-file ABC]
  · score-only  ：POST /api/sessions {abc:true, music:false} → 等完 → GET /score → run-dir/plan-score.abc
  · score-follow：POST /api/sessions {score:<ABC>, abc:true, score_semitones?, score_octaves?}
                  → 等完 → GET /flac → run-dir/take.flac；GET /score → run-dir/take.abc
进度用 stderr 打 `Audio: N s`（adapter 的进度环照旧认这一行）。
"""
import argparse
import json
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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="http://127.0.0.1:23765")
    ap.add_argument("--params", required=True)
    ap.add_argument("--mode", choices=("score-only", "score-follow"), required=True)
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
    body = {
        "caption": caption,
        "duration": float(params.get("duration") or 60),
        "seed": int(params.get("seed") or 42),
        "abc": True,
    }
    lyr = (params.get("lyrics") or "").strip()
    if lyr and lyr != "[Instrumental]":
        body["lyrics"] = lyr
    if args.mode == "score-only":
        body["music"] = False
    else:
        with open(args.score_file, encoding="utf-8") as f:
            body["score"] = f.read()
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
    seen = 0
    last_audio = -1
    deadline = time.time() + 3600
    status = "running"
    while time.time() < deadline:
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
