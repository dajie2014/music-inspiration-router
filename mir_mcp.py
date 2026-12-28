#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""MIR（灵感路由）本地 MCP server —— stdio JSON-RPC 2.0（也能 --http 端口 出 Streamable HTTP）。

给本地 / 云端的智能体用：看 MIR 状态、列作品、读一首的参数与文件、看进度，
以及借 MIR 的适配器出一首歌（acemusic / yue2）。
数据来自 ~/Volumes 的作品目录、my-songwriter/output/progress.json、mir-remote/state/songs.json。
"""
import json
import os
import random
import subprocess
import sys
import time
import urllib.request

ROOT = os.path.dirname(os.path.abspath(__file__))
PROGRESS = os.path.join(ROOT, "output", "progress.json")
MCP_PROGRESS = os.path.join(ROOT, "output", "mcp-progress.json")
MCP_JOB = os.path.join(ROOT, "output", "mcp-job.json")
REMOTE_SONGS = os.path.join(ROOT, "mir-remote", "state", "songs.json")
VERSION = "0.1.0"
NAME = "mir-mcp"
PROTOCOL = "2024-11-05"


def _songs_root():
    env = os.environ.get("MIR_SONGS_DIR")
    if env: return env
    try:
        import plistlib
        p = os.path.expanduser("~/Library/Preferences/com.jieda.composerstep.plist")
        with open(p, "rb") as f:
            d = plistlib.load(f)
        v = d.get("outputFolderPath") or ""
        if v and os.path.isdir(os.path.dirname(v)):
            return v
    except Exception:
        pass
    for c in ("/Volumes/REBIRTH/MI/Songs", os.path.join(ROOT, "output")):
        if os.path.isdir(c): return c
    return os.path.join(ROOT, "output")


def _load_json(path, default=None):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return default


def _remote_meta():
    d = _load_json(REMOTE_SONGS, [])
    out = {}
    if isinstance(d, list):
        for x in d:
            if isinstance(x, dict) and x.get("dir"):
                out[os.path.basename(str(x["dir"]).rstrip("/"))] = x
    return out


def _audios(files):
    return [x for x in files if os.path.splitext(x)[1].lower() in (".flac", ".wav", ".mp3", ".m4a", ".ogg", ".opus")]


def _scores(files):
    return [x for x in files if os.path.splitext(x)[1].lower() in (".abc", ".xml", ".musicxml", ".mid", ".midi")]


def _entry(name):
    root = _songs_root()
    d = os.path.join(root, name)
    if not os.path.isdir(d): return None
    try: files = sorted(os.listdir(d))
    except Exception: return None
    params = _load_json(os.path.join(d, "params.json"), {}) or {}
    if not isinstance(params, dict): params = {}
    meta = _remote_meta().get(name) or {}
    title = (params.get("title") or meta.get("title") or name.split(" ", 1)[-1]).strip()
    engine = params.get("engine") or meta.get("engine") or ""
    secs = meta.get("seconds") or params.get("duration") or 0
    return {"id": name, "title": title, "engine": engine, "seconds": secs, "path": d,
            "files": files, "audio": _audios(files), "scores": _scores(files),
            "params": params, "meta": meta}


def _all_entries():
    root = _songs_root()
    try: names = os.listdir(root)
    except Exception: return []
    out = []
    for n in names:
        if n.startswith(".") or n.startswith("_"): continue
        if not os.path.isdir(os.path.join(root, n)): continue
        e = _entry(n)
        if e and (e["audio"] or e["scores"]): out.append(e)
    out.sort(key=lambda e: os.path.getmtime(e["path"]), reverse=True)
    return out


def _progress():
    p = _load_json(PROGRESS, None)
    q = _load_json(MCP_PROGRESS, None)
    if isinstance(p, dict) and isinstance(q, dict):
        return p if (p.get("updated") or 0) >= (q.get("updated") or 0) else q
    return p if isinstance(p, dict) else (q if isinstance(q, dict) else {})


def _progress_text(p):
    if not p: return "没有进度文件（可能还没出过歌）。"
    lines = ["状态：%s  %s%%" % (p.get("state") or "?", p.get("percent") or 0)]
    if p.get("message"): lines.append("现在：%s" % p.get("message"))
    if p.get("detail"): lines.append("说明：%s" % p.get("detail"))
    if p.get("output"): lines.append("音频：%s" % p.get("output"))
    if p.get("score"): lines.append("谱：%s" % p.get("score"))
    u = p.get("updated")
    if u: lines.append("更新于：%s" % time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(float(u))))
    return "\n".join(lines)


def tool_status(args):
    out = {}
    try:
        r = subprocess.run(["/usr/bin/pgrep", "-x", "LocalMusic"], capture_output=True, text=True, timeout=5)
        out["app_running"] = bool(r.stdout.strip())
    except Exception as e: out["app_error"] = str(e)[:120]
    try:
        ch = open(os.path.join(ROOT, "CHANGELOG.md"), encoding="utf-8").read().splitlines()
        v = ""
        for line in ch:
            if line.startswith("## ") and any(c.isdigit() for c in line):
                v = line[3:].strip(); break
        out["version"] = v
    except Exception: pass
    try:
        out["songs_root"] = _songs_root()
        out["songs"] = len(_all_entries())
    except Exception as e: out["songs_error"] = str(e)[:120]
    try:
        with urllib.request.urlopen("http://127.0.0.1:23765/api/info", timeout=5) as rr:
            info = json.loads(rr.read().decode())
        out["ace_engine_ready"] = info.get("readiness")
    except Exception: out["ace_engine_ready"] = "不在线"
    out["progress"] = _progress().get("state") or "无"
    return json.dumps(out, ensure_ascii=False)


def tool_list_songs(args):
    lim = max(1, min(50, int(args.get("limit") or 15)))
    q = str(args.get("q") or "").strip().lower()
    es = _all_entries()
    if q:
        es = [e for e in es if q in (e["title"] or "").lower() or q in e["id"].lower() or q in json.dumps(e.get("params") or {}, ensure_ascii=False).lower()]
    lines = []
    for e in es[:lim]:
        flags = ("有声" if e["audio"] else "") + ("/有谱" if e["scores"] else "")
        lines.append("%s | %s | %s | %ss | %s" % (e["id"], e["title"], e["engine"] or "?", e["seconds"] or "?", flags))
    if not lines: return "没有作品。"
    if len(es) > lim: lines.append("（还有 %d 首，把 limit 调大或 q 搜）" % (len(es) - lim))
    return "作品目录：%s\n%s" % (_songs_root(), "\n".join(lines))


def _pick_song(s):
    s = str(s or "").strip()
    if not s: raise ValueError("要 song（作品文件夹名或标题）")
    es = _all_entries()
    for e in es:
        if e["id"] == s or e["title"] == s: return e
    for e in es:
        if e["id"].startswith(s) or s.lower() in e["title"].lower() or s.lower() in e["id"].lower(): return e
    raise ValueError("找不到这首歌：" + s)


def tool_get_song(args):
    e = _pick_song(args.get("song"))
    p = e.get("params") or {}
    d = {"id": e["id"], "title": e["title"], "engine": e["engine"], "seconds": e["seconds"], "path": e["path"],
         "files": e["files"], "audio": e["audio"], "scores": e["scores"],
         "prompt": p.get("prompt") or p.get("style") or "", "lyrics": p.get("lyrics") or p.get("words") or "",
         "params_keys": sorted(p.keys())}
    return json.dumps(d, ensure_ascii=False)[:12000]


def tool_get_progress(args):
    p = _progress()
    text = _progress_text(p)
    job = _load_json(MCP_JOB, {}) or {}
    if job: text += "\n本次 MCP 出歌：%s（%s）" % (job.get("id") or "", job.get("dir") or "")
    return text


def tool_wait_progress(args):
    lim = max(5, min(900, float(args.get("timeout_seconds") or 120)))
    deadline = time.time() + lim
    while True:
        p = _progress()
        st = str(p.get("state") or "")
        if st in ("done", "failed"): return _progress_text(p)
        if time.time() >= deadline: return "还在跑。\n" + _progress_text(p)
        time.sleep(2)


def _safe_stem(s):
    s = str(s or "未命名").strip()
    for ch in "/\\:*?\"<>|\n\r\t":
        s = s.replace(ch, "_")
    s = s.strip(". ") or "未命名"
    return s[:60]


def tool_generate(args):
    engine = str(args.get("engine") or "acemusic").strip()
    scripts = {"acemusic": "ace_music_adapter.sh", "yue2": "yue2_adapter.sh"}
    if engine not in scripts: raise ValueError("engine 只支持 acemusic 或 yue2")
    script = os.path.join(ROOT, scripts[engine])
    if not os.path.isfile(script): raise ValueError("找不到适配器脚本：" + scripts[engine])
    p = _progress()
    if p.get("state") == "running" and time.time() - float(p.get("updated") or 0) < 900:
        raise ValueError("MIR 正在出歌。先等它完，或看 mir_get_progress。")
    prompt = str(args.get("prompt") or args.get("style") or "").strip()
    lyrics = str(args.get("lyrics") or "").strip()
    if not prompt and not lyrics: raise ValueError("要 prompt/style（风格描述）")
    title = _safe_stem(args.get("title") or (lyrics if lyrics and lyrics != "[Instrumental]" else prompt) or "未命名")
    try: duration = int(float(args.get("duration") or 30))
    except Exception: duration = 30
    duration = max(10, min(600, duration))
    seed = args.get("seed")
    if seed is None: seed = random.randrange(1, 2 ** 31 - 1)
    root = _songs_root()
    stamp = time.strftime("%Y%m%d-%H%M%S")
    name = "%s %s" % (stamp, title)
    folder = os.path.join(root, name)
    try: os.makedirs(folder, exist_ok=True)
    except Exception as e: raise ValueError("作品目录写不进去：" + str(e))
    params = {"prompt": prompt, "lyrics": lyrics or "[Instrumental]", "title": title, "engine": engine,
              "mode": "generate", "duration": duration, "seed": int(seed), "thinking": False,
              "language": "unknown", "plan_only": False}
    for k in ("bpm", "keyscale", "timesignature", "language"):
        if args.get(k) not in (None, ""): params[k] = args.get(k)
    with open(os.path.join(folder, "params.json"), "w", encoding="utf-8") as f:
        json.dump(params, f, ensure_ascii=False, indent=1)
    os.makedirs(os.path.join(ROOT, "output"), exist_ok=True)
    with open(MCP_JOB, "w", encoding="utf-8") as f:
        json.dump({"id": name, "dir": folder, "engine": engine, "pid": None, "started": time.time()}, f, ensure_ascii=False)
    logf = open(os.path.join(folder, "mcp-run.log"), "w", encoding="utf-8")
    proc = subprocess.Popen(["/bin/bash", script, "--params", os.path.join(folder, "params.json"),
                             "--out-dir", folder, "--progress", MCP_PROGRESS], cwd=ROOT,
                            stdout=logf, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, start_new_session=True)
    try:
        j = _load_json(MCP_JOB, {}) or {}
        j["pid"] = proc.pid
        with open(MCP_JOB, "w", encoding="utf-8") as f: json.dump(j, f, ensure_ascii=False)
    except Exception: pass
    msg = "已排上：%s\n（%s，%s 秒，seed %s）" % (name, engine, duration, seed)
    if args.get("wait_seconds"):
        msg += "\n" + tool_wait_progress({"timeout_seconds": args.get("wait_seconds")})
    return msg


TOOLS = [
    {"name": "mir_status", "description": "看灵感路由（MIR）是否在跑、版本、作品目录与数量、进度状态。",
     "inputSchema": {"type": "object", "properties": {}}},
    {"name": "mir_list_songs", "description": "列灵感路由的作品（文件夹名 / 标题 / 引擎 / 时长 / 有无音频和谱），可搜索 q。",
     "inputSchema": {"type": "object", "properties": {"limit": {"type": "integer", "default": 15}, "q": {"type": "string"}}}},
    {"name": "mir_get_song", "description": "读一首作品的详情：路径、文件、描述（prompt）、歌词、参数。song 可给文件夹名或标题片段。",
     "inputSchema": {"type": "object", "properties": {"song": {"type": "string"}}, "required": ["song"]}},
    {"name": "mir_get_progress", "description": "看灵感路由现在出歌到哪了（百分比、状态、音频/谱子的路径）。",
     "inputSchema": {"type": "object", "properties": {}}},
    {"name": "mir_wait_progress", "description": "等当前的出歌完成（最多 900 秒）。",
     "inputSchema": {"type": "object", "properties": {"timeout_seconds": {"type": "integer", "default": 120}}}},
    {"name": "mir_generate", "description": "让灵感路由（MIR）出一首歌：给 engine（acemusic / yue2）、prompt（英文风格描述最稳）、lyrics、duration、title，可选 seed。会真的起出歌进程。",
     "inputSchema": {"type": "object", "properties": {"engine": {"type": "string", "enum": ["acemusic", "yue2"], "default": "acemusic"}, "prompt": {"type": "string"}, "lyrics": {"type": "string"}, "duration": {"type": "integer", "default": 30}, "title": {"type": "string"}, "seed": {"type": "integer"}, "wait_seconds": {"type": "integer", "default": 0}}, "required": ["prompt"]}},
]
TOOL_FN = {
    "mir_status": tool_status,
    "mir_list_songs": tool_list_songs,
    "mir_get_song": tool_get_song,
    "mir_get_progress": tool_get_progress,
    "mir_wait_progress": tool_wait_progress,
    "mir_generate": tool_generate,
}


def mcp_rpc(msg):
    rid = msg.get("id")
    method = str(msg.get("method") or "")
    params = msg.get("params") or {}
    if not isinstance(params, dict): params = {}
    def ok(result): return {"jsonrpc": "2.0", "id": rid, "result": result}
    def err(code, message): return {"jsonrpc": "2.0", "id": rid, "error": {"code": code, "message": message}}
    if method == "initialize":
        proto = str(params.get("protocolVersion") or PROTOCOL)
        if proto not in ("2024-11-05", "2025-03-26", "2025-06-18"): proto = PROTOCOL
        return ok({"protocolVersion": proto, "capabilities": {"tools": {}},
                   "serverInfo": {"name": NAME, "version": VERSION},
                   "instructions": "MIR（灵感路由）的本地 MCP：看状态、列作品、读一首、看/等进度、让它出一首歌。"})
    if method == "tools/list": return ok({"tools": TOOLS})
    if method == "tools/call":
        nm = str(params.get("name") or "")
        fn = TOOL_FN.get(nm)
        if not fn:
            return ok({"content": [{"type": "text", "text": "未知工具：" + nm}], "isError": True})
        try:
            out = fn(params.get("arguments") or {})
            return ok({"content": [{"type": "text", "text": str(out)}]})
        except Exception as e:
            return ok({"content": [{"type": "text", "text": "出错：" + str(e)}], "isError": True})
    if method == "ping": return ok({})
    return err(-32601, "未实现：" + method)


def main():
    args = sys.argv[1:]
    if args and args[0] == "--http":
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        port = int(args[1]) if len(args) > 1 else 23768
        class H(BaseHTTPRequestHandler):
            def log_message(self, *a): pass
            def _send(self, code, body, ctype="application/json; charset=utf-8"):
                data = body.encode("utf-8") if isinstance(body, str) else body
                self.send_response(code); self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
            def do_POST(self):
                from urllib.parse import urlparse
                if urlparse(self.path).path != "/mcp":
                    return self._send(404, json.dumps({"error": "not found"}))
                n = int(self.headers.get("Content-Length") or 0)
                try: req = json.loads(self.rfile.read(n).decode("utf-8") if n else "{}")
                except Exception as e: return self._send(400, json.dumps({"error": "bad json: " + str(e)}))
                msgs = req if isinstance(req, list) else [req]
                outs = []
                for m in msgs:
                    if isinstance(m, dict) and "id" in m and not str(m.get("method") or "").startswith("notifications/"):
                        outs.append(mcp_rpc(m))
                if not outs:
                    self.send_response(202); self.send_header("Content-Length", "0"); self.end_headers(); return
                body_txt = json.dumps(outs[0] if not isinstance(req, list) else outs, ensure_ascii=False)
                acc = self.headers.get("Accept") or ""
                if "text/event-stream" in acc and "application/json" not in acc:
                    self._send(200, "event: message\ndata: " + body_txt + "\n\n", "text/event-stream; charset=utf-8")
                    return
                self._send(200, body_txt)
            def do_GET(self):
                self._send(405, json.dumps({"error": "stateless MCP: POST /mcp only"}))
            def do_DELETE(self):
                self._send(405, json.dumps({"error": "stateless MCP: no session"}))
            def do_OPTIONS(self):
                self.send_response(204)
                self.send_header("Allow", "POST, OPTIONS")
                self.send_header("Access-Control-Allow-Origin", "*")
                self.send_header("Access-Control-Allow-Headers", "Content-Type, Accept, MCP-Protocol-Version, MCP-Session-Id")
                self.send_header("Access-Control-Allow-Methods", "POST, OPTIONS")
                self.send_header("Content-Length", "0")
                self.end_headers()
        print("mir-mcp HTTP: http://127.0.0.1:%d/mcp" % port, flush=True)
        ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
        return
    for raw in sys.stdin.buffer:
        try:
            line = raw.decode("utf-8", "replace").strip()
            if not line: continue
            msg = json.loads(line)
        except Exception: continue
        if not isinstance(msg, dict): continue
        rid = msg.get("id")
        if rid is None: continue
        try:
            out = mcp_rpc(msg)
            sys.stdout.write(json.dumps(out, ensure_ascii=False) + "\n"); sys.stdout.flush()
        except Exception as e:
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": rid, "error": {"code": -32603, "message": str(e)}}, ensure_ascii=False) + "\n"); sys.stdout.flush()


if __name__ == "__main__":
    main()
