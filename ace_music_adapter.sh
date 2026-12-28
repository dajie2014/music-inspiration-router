#!/bin/bash
# ==============================================================================
# ace_music_adapter.sh — MIR 与「ACE Music V1 Flash（本机常驻服务）」之间唯一的桥
#
# 与 yue2_adapter.sh / ace_mlx_adapter.sh **同一套契约**：
#   界面写 params.json → 本脚本写 progress.json → 界面读进度、收产物。
#   退出码也一致：0 成功 / 2 参数错 / 5 生成失败 / 6 超时 / 7 缺环境
#
# 它做四件事：
#   1. 确认本机 ACE Music 服务在（没起就起；模型装进内存约 70 秒）
#   2. 把界面的参数翻成 `acemusic run` 的命令行（歌词走临时文件，时长/种子照传）
#      ★ 2026-12-19：三种走法 ——
#        · 普通生成：先写谱、再照谱唱（--abc）
#        · 改好的谱 → 照谱重唱：params 的 abc_path（ABC 原样传；MusicXML 先转 ABC，
#          只把人声升回高八度 —— 见 scripts/abc_octave_voice.py）→ --score
#        · 丢一段录音 → 翻唱：params 的 cover_audio → --cover（ACE Music 自己叫
#          SheetSage2 把录音听写成谱，再照新风格重唱；时长跟着录音走）
#   3. 一边跑一边把它的 "Audio: N s" 翻成 0-100 的进度
#   4. 收尾把 音频(.flac) 和 谱子(.abc) 摆进这次新建的文件夹，并把两份路径报给界面
#
# ★ 谱子是真的：ACE Music 先写一份 ABC（旋律 + 和弦），再照它唱。
#   器乐版也有谱 —— 人声那条线是整小节休止。
# ★ 歌词：它认 [Verse]/[Chorus] 这类段落标签，也认纯文本。界面照传，不擅自改。
# ★ 提示词语言：英文最稳。实测中文描述会被它的规划层理解偏
#   （写「夜晚慢板大提琴」，它给出一首日式爵士）。这里照原样传、不偷偷翻 ——
#   翻错了人也不知道。
# ★ 服务默认常驻、跑完不卸载（重装一次 70 秒，比跑一首歌还贵）。
#   想让它跑完就退：设 ACE_MUSIC_STOP_AFTER=1。内存紧张时也可手动
#   `~/.local/bin/acemusic service stop`。
#
# 用法：
#   ./ace_music_adapter.sh --params <参数.json> --out-dir <目录> --progress <progress.json>
#
# 参数 JSON（与另外几条共用）：
#   { "prompt": "风格描述", "lyrics": "歌词或 [Instrumental]", "duration": 90,
#     "seed": 42, "title": "这一首叫什么", "language": "zh" }
#   ★ 2026-12-20：bpm / keyscale / timesignature / language / plan_caption 认了 ——
#     要“预览 plan 再改”才有值；有值就走 ace_engine_session.py 的 generate 模式。
# ==============================================================================

set -uo pipefail
set +m

# ------------------------------ 可配置区 --------------------------------------
# 服务加载最多等多久（秒）。冷启动实测约 70 秒，给到 5 分钟够宽松。
SERVICE_WAIT_SECONDS=300
# 出歌本身的护栏（秒）：按时长算（约 1 倍实时，留足余量），再加 5 分钟打底。
WATCHDOG_BASE=300
# -----------------------------------------------------------------------------

PROJECT_ROOT="$(cd "$(dirname "$0")" && pwd)"
PY=/usr/bin/python3

PARAMS=""
OUT_DIR=""
PROGRESS=""

die() { printf '%s\n' "[ace_music_adapter] $1" >&2; exit "${2:-2}"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --params)    PARAMS="${2:-}"; shift 2 ;;
    --out-dir)   OUT_DIR="${2:-}"; shift 2 ;;
    --progress)  PROGRESS="${2:-}"; shift 2 ;;
    -h|--help)   sed -n '2,40p' "$0"; exit 0 ;;
    *)           die "不认识的参数：$1" ;;
  esac
done

[ -n "$PARAMS" ] || die "缺少 --params <参数.json>"
[ -f "$PARAMS" ] || die "参数文件不存在：$PARAMS"

# 路径一律先解析成绝对路径（相对路径在中途 cd 之后会变成另一条路 ——
# yue2_adapter.sh 里记过这条教训，这里照办）。
PARAMS="$(cd "$(dirname "$PARAMS")" && pwd)/$(basename "$PARAMS")"
OUT_DIR="${OUT_DIR:-$PROJECT_ROOT/output}"
PROGRESS="${PROGRESS:-$OUT_DIR/progress.json}"
mkdir -p "$OUT_DIR" || die "建不了输出目录：$OUT_DIR"
mkdir -p "$(dirname "$PROGRESS")"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
PROGRESS="$(cd "$(dirname "$PROGRESS")" && pwd)/$(basename "$PROGRESS")"

RUN_DIR="$OUT_DIR/.acm"          # 杂项放隐藏子目录，界面扫历史时会跳过
mkdir -p "$RUN_DIR"
LOG="$RUN_DIR/last-run.log"

# ------------------------------ 工具 ----------------------------------------

json_escape() { "$PY" -c 'import json,sys;print(json.dumps(sys.argv[1])[1:-1])' "$1"; }

read_param() {
  "$PY" -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print("")
    sys.exit(0)
v = d.get(sys.argv[2], "")
print(v if v is not None else "")
' "$PARAMS" "$1"
}

# ------------------------------ 进度文件 --------------------------------------

LAST_PERCENT=0

# write_progress <percent> <state> <message> [<output 的 JSON 值>] [<score 的 JSON 值>] [<detail>]
# 原子写入 + python 拼 JSON + 自检 —— 与 yue2_adapter.sh 同一套（手工拼 JSON 会错得特别安静）。
write_progress() {
  local pct="$1" state="$2" msg="$3" out="${4:-null}" score="${5:-null}" detail="${6:-}"
  local tmp="${PROGRESS}.tmp"
  "$PY" - "$pct" "$state" "$msg" "$out" "$score" "$detail" > "$tmp" <<'JSONEOF'
import json, sys, time
if len(sys.argv) != 7:
    sys.exit("write_progress 参数个数不对（%d 个）" % (len(sys.argv) - 1))
pct, state, msg, out, score, detail = sys.argv[1:7]
doc = ('{"percent":%d,"state":%s,"message":%s,"detail":%s,"updated":%d,"output":%s,"score":%s}'
       % (int(pct), json.dumps(state), json.dumps(msg), json.dumps(detail),
          int(time.time()), out, score))
json.loads(doc)
print(doc)
JSONEOF
  [ -s "$tmp" ] && mv -f "$tmp" "$PROGRESS"
}

set_percent() {
  local pct="$1" msg="$2" detail="${3:-}"
  [ "$pct" -lt "$LAST_PERCENT" ] && pct="$LAST_PERCENT"
  LAST_PERCENT="$pct"
  write_progress "$pct" "running" "$msg" "null" "null" "$detail"
}

# ------------------------------ 参数翻译 -------------------------------------

PROMPT="$(read_param prompt)"
LYRICS="$(read_param lyrics)"
TITLE="$(read_param title)"
DUR_RAW="$(read_param duration)"
SEED_RAW="$(read_param seed)"

[ -n "$PROMPT" ] || die "描述是空的 —— 至少写一句风格" 2

DUR="$(printf '%s' "$DUR_RAW" | "$PY" -c 'import sys
try:
    v = float(sys.stdin.read().strip() or 60)
except Exception:
    v = 60.0
print(int(max(10, min(600, round(v)))))')"
SEED="$(printf '%s' "$SEED_RAW" | "$PY" -c 'import sys
try:
    v = int(float(sys.stdin.read().strip() or -1))
except Exception:
    v = -1
print(v)')"
[ "$SEED" -lt 0 ] && SEED=$(( (RANDOM << 15) ^ RANDOM ))

# 歌词：[Instrumental] / 空 = 不唱
LYR_FILE=""
if [ -n "$LYRICS" ] && [ "$LYRICS" != "[Instrumental]" ]; then
  LYR_FILE="$RUN_DIR/lyrics.txt"
  printf '%s\n' "$LYRICS" > "$LYR_FILE"
fi

# ------------------------------ 翻唱 / 照谱（2026-12-19） --------------------
# ★ 两个还是一个新接口，都是 ACE Music 0.3.2 起开放、本机 2026-12-19 才备齐的：
#   · cover_audio：一段参考录音 → --cover。ACE Music 自己调 SheetSage2 听写成谱再翻唱。
#     时长**跟着录音**，不认界面上的「时长」格。
#   · abc_path：一份改好的谱 → --score。ABC 原样交；MusicXML 先转 ABC（to-abc-raw，
#     不搬八度），**只把人声（Vocal）升回高八度** —— ACE Music 的人声谱面是高八度记法，
#     伴奏不是；`abcxml to-abc` 是两条一起升（YuE2 的规矩），对 ACE 会把伴奏抬高八度。

COVER_AUDIO="$(read_param cover_audio)"
ABC_PATH="$(read_param abc_path)"
PLAN_ONLY_RAW="$(read_param plan_only)"
case "$PLAN_ONLY_RAW" in True|true|1) PLAN_ONLY=1 ;; *) PLAN_ONLY=0 ;; esac
# ★ 2026-12-20：时长自动（用户勾了「自动 —— 让模型按提示词和 plan 定」）→
#   python 那边不发 duration；等 metadata 回来它打印 Duration，这边拿它算进度。
DUR_AUTO_RAW="$(read_param duration_auto)"
case "$DUR_AUTO_RAW" in True|true|1) DUR_AUTO=1 ;; *) DUR_AUTO=0 ;; esac
SEMI="$(read_param score_semitones)"; [ -n "$SEMI" ] || SEMI=0
OCT="$(read_param score_octaves)"; [ -n "$OCT" ] || OCT=0
# ★ 2026-12-20：ACE Music Flash 的 plan（预览后可以改的 BPM / 调 / 拍号 / 语言 / 描述）。
#   改了才有值 —— 空着 / 没预览过 = 一个字不带，照旧由模型自己定。
PLAN_CAPTION="$(read_param plan_caption)"
BPM_RAW="$(read_param bpm)"
KEYSCALE="$(read_param keyscale)"
TIMESIG="$(read_param timesignature)"
LANGUAGE="$(read_param language)"
HAS_PLAN=0
if [ -n "$PLAN_CAPTION" ] || [ -n "$BPM_RAW" ] || [ -n "$KEYSCALE" ] || [ -n "$TIMESIG" ] \
   || { [ -n "$LANGUAGE" ] && [ "$LANGUAGE" != "unknown" ]; }; then
  HAS_PLAN=1
fi
COVER_MODE=0
SCORE_ABC=""

resolve_param_path() {
  case "$1" in
    /*) printf '%s' "$1" ;;
    *)  printf '%s/%s' "$(cd "$(dirname "$PARAMS")" && pwd)" "$1" ;;
  esac
}

if [ -n "$COVER_AUDIO" ]; then
  COVER_AUDIO="$(resolve_param_path "$COVER_AUDIO")"
  [ -f "$COVER_AUDIO" ] || die "找不到参考录音：$COVER_AUDIO" 2
  COVER_MODE=1
  # 时长：给进度条和看门狗用（引擎那边自己会按录音长度出）
  COVER_SECS=""
  if [ -x /opt/homebrew/bin/ffprobe ]; then
    COVER_SECS="$(/opt/homebrew/bin/ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$COVER_AUDIO" 2>/dev/null | head -1)"
  fi
  if [ -z "$COVER_SECS" ] && [ -x /usr/bin/afinfo ]; then
    COVER_SECS="$(/usr/bin/afinfo "$COVER_AUDIO" 2>/dev/null | awk -F': ' '/estimated duration/{print $2; exit}')"
  fi
  if [ -n "$COVER_SECS" ]; then
    DUR="$(printf '%s' "$COVER_SECS" | "$PY" -c 'import re,sys
s=sys.stdin.read().strip()
m=re.search(r"[0-9]+(?:\.[0-9]+)?", s)
v=float(m.group(0)) if m else 90.0
print(int(max(1, min(600, round(v)))))')"
  fi
fi

if [ "$COVER_MODE" = 0 ] && [ -n "$ABC_PATH" ]; then
  ABC_PATH="$(resolve_param_path "$ABC_PATH")"
  [ -f "$ABC_PATH" ] || die "找不到谱子文件：$ABC_PATH" 2
  ext="$(printf '%s' "$ABC_PATH" | tr 'A-Z' 'a-z')"
  case "$ext" in
    *.xml|*.musicxml|*.mxl)
      ABCXML="$PROJECT_ROOT/../yue2-local/abcxml"
      [ -f "$ABCXML" ] || ABCXML="$HOME/Documents/deepseek-harness/default-workspace/yue2-local/abcxml"
      [ -f "$ABCXML" ] || die "找不到 ABC ↔ MusicXML 转换工具（abcxml）" 7
      STAGE="$RUN_DIR/score-src.${ext##*.}"
      cp -f "$ABC_PATH" "$STAGE"
      tmp_abc="${STAGE%.*}.abc"
      rm -f "$tmp_abc"
      "$ABCXML" to-abc-raw "$STAGE" >/dev/null 2>&1 || true
      [ -f "$tmp_abc" ] || die "这份 XML 转不成 ABC（$ABC_PATH）" 2
      OCT_TOOL="$PROJECT_ROOT/scripts/abc_octave_voice.py"
      if [ -f "$OCT_TOOL" ] && "$PY" "$OCT_TOOL" "$tmp_abc" "$RUN_DIR/score-follow.abc" --voice vocal --octaves +1 >/dev/null 2>&1; then
        SCORE_ABC="$RUN_DIR/score-follow.abc"
      else
        SCORE_ABC="$tmp_abc"
      fi
      ;;
    *.abc)
      cp -f "$ABC_PATH" "$RUN_DIR/score-follow.abc"
      SCORE_ABC="$RUN_DIR/score-follow.abc"
      ;;
    *)
      die "谱子格式不认（只认 .xml / .musicxml / .mxl / .abc）：$ABC_PATH" 2
      ;;
  esac
fi

# ------------------------------ 引擎在位？ ------------------------------------

ACEMUSIC="${ACEMUSIC_BIN:-$HOME/.local/bin/acemusic}"
[ -x "$ACEMUSIC" ] || ACEMUSIC="$(command -v acemusic 2>/dev/null || true)"
[ -n "$ACEMUSIC" ] && [ -x "$ACEMUSIC" ] || die "找不到 acemusic（ACE Music V1 Flash 没装？）" 7

write_progress 0 "running" "正在启动…" "null" "null" "先把本机引擎叫醒，马上就有下文"

readiness() {
  "$ACEMUSIC" ps --json 2>/dev/null | "$PY" -c '
import json, sys
try:
    print(json.load(sys.stdin).get("readiness", "") or "")
except Exception:
    print("")' 2>/dev/null
}

SERVICE_STARTED=0
STATE="$(readiness)"
if [ "$STATE" != "ready" ]; then
  set_percent 2 "正在加载 ACE Music 模型" "第一次约一分多钟；之后它会一直待命"
  "$ACEMUSIC" service start > "$LOG" 2>&1 &
  START_PID=$!
  WAITED=0
  while [ "$WAITED" -lt "$SERVICE_WAIT_SECONDS" ]; do
    s="$(readiness)"
    case "$s" in
      ready) break ;;
      warming) set_percent 4 "模型正在装进内存" "快好了" ;;
      *) : ;;
    esac
    kill -0 "$START_PID" 2>/dev/null || break
    sleep 2
    WAITED=$((WAITED + 2))
  done
  kill -0 "$START_PID" 2>/dev/null && SERVICE_STARTED=1
  if [ "$(readiness)" != "ready" ]; then
    write_progress "$LAST_PERCENT" "failed" "引擎没起来" "null" "null" \
      "日志在 my-songwriter/logs/ —— 通常是模型没下全，或端口被占"
    die "ACE Music 服务起不来（看 $LOG）" 7
  fi
fi

# ------------------------------ 出歌 ------------------------------------------

TMP_FLAC="$RUN_DIR/take.flac"
RESULT_JSON="$RUN_DIR/result.json"
RUN_LOG="$RUN_DIR/run.log"
rm -f "$TMP_FLAC" "$RUN_DIR/take.abc" "$RUN_DIR/plan-score.abc" "$RESULT_JSON"

ACE_HOST="${ACEMUSIC_HOST:-http://127.0.0.1:23765}"
ACE_SESSION="$PROJECT_ROOT/scripts/ace_engine_session.py"
if [ "$DUR_AUTO" = "1" ]; then
  # 模型最多可以定到 600 秒 —— 看门狗按最长的来（不能拿输入框里旧的数）
  WATCHDOG=$(( 600 * 2 + WATCHDOG_BASE ))
else
  WATCHDOG=$(( DUR * 2 + WATCHDOG_BASE ))
fi

if [ "$PLAN_ONLY" = "1" ]; then
  # ★ 2026-12-19：「先出谱子（不唱歌）」—— 引擎 HTTP 的 music:false，只写谱不出音频。
  set_percent 5 "模型就绪，正在写谱（只出谱，不唱歌）" "几秒到半分钟；出完直接摆进乐谱"
  "$PY" "$ACE_SESSION" --host "$ACE_HOST" --params "$PARAMS" --mode score-only \
    --run-dir "$RUN_DIR" --result "$RESULT_JSON" >/dev/null 2> "$RUN_LOG" &
  RUN_PID=$!
elif [ "$COVER_MODE" = "1" ]; then
  # 翻唱照旧走 CLI 的 --cover（SheetSage2 听写）—— 这条路没有流式会话号。
  set_percent 5 "模型就绪，开始翻唱" "先把这段录音听写成谱（本机 SheetSage2），再照新风格重唱"
  ARGS=(run "$PROMPT" -o "$TMP_FLAC" --json --seed "$SEED" --cover "$COVER_AUDIO")
  [ -n "$LYR_FILE" ] && ARGS+=(--lyrics-file "$LYR_FILE")
  "$ACEMUSIC" "${ARGS[@]}" > "$RESULT_JSON" 2> "$RUN_LOG" &
  RUN_PID=$!
else
  # ★ 2026-12-20：其余 ACE Music 生成都走引擎 HTTP（以前是 acemusic run）——
  #   这样拿到会话号（写进 .acm/session.json），MIR 才能边生成边听。
  #   plan 字段、照谱、移调都在这一条里。
  if [ -n "$SCORE_ABC" ]; then
    set_percent 5 "模型就绪，照你给的谱写歌" "谱子当条件，旋律照它来；边写边能听"
  elif [ "$HAS_PLAN" = "1" ]; then
    set_percent 5 "模型就绪，按你改过的 plan 写歌" "速度、调、拍号、语言、描述都照 plan 来；边写边能听"
  else
    set_percent 5 "模型就绪，开始写歌" "边写边能听：有第一段就能按播放键"
  fi
  SESSION_ARGS=(--host "$ACE_HOST" --params "$PARAMS" --mode generate \
    --run-dir "$RUN_DIR" --result "$RESULT_JSON")
  [ -n "$SCORE_ABC" ] && SESSION_ARGS+=(--score-file "$SCORE_ABC")
  "$PY" "$ACE_SESSION" "${SESSION_ARGS[@]}" >/dev/null 2> "$RUN_LOG" &
  RUN_PID=$!
fi

# 到点就杀 —— 防卡死，不是性能估计。
# 用一个普通的计时循环，不另起后台杀手：后者被 kill 时 bash 会往 stderr
# 打一行 "Terminated: 15"，看着像出错，其实一切正常（实测踩到过）。
START_TS=$(date +%s)
TIMEOUT=0
while kill -0 "$RUN_PID" 2>/dev/null; do
  NOW=$(date +%s)
  if [ $((NOW - START_TS)) -ge "$WATCHDOG" ]; then
    echo "[adapter] 超过 ${WATCHDOG} 秒，已中止" >> "$RUN_LOG"
    kill -TERM "$RUN_PID" 2>/dev/null
    TIMEOUT=1
    break
  fi
  if [ "$DUR_AUTO" = "1" ]; then
    DUR_PLAN="$(grep -o 'Duration: [0-9.]* s' "$RUN_LOG" 2>/dev/null \
      | tail -1 | sed -E 's/Duration: ([0-9.]+) s/\1/' | cut -d. -f1)"
    if [ -n "$DUR_PLAN" ] && [ "$DUR_PLAN" -ge 1 ] 2>/dev/null; then DUR="$DUR_PLAN"; fi
  fi
  SECS="$(grep -o 'Audio: [0-9.]* s' "$RUN_LOG" 2>/dev/null \
          | tail -1 | sed -E 's/Audio: ([0-9.]+) s/\1/' | cut -d. -f1)"
  if [ -n "$SECS" ] && [ "$SECS" -gt 0 ] 2>/dev/null; then
    PCT=$(( 5 + 90 * SECS / DUR ))
    [ "$PCT" -gt 95 ] && PCT=95
    set_percent "$PCT" "正在写第 ${SECS} 秒 / 共 ${DUR} 秒" "边写边能听，写完就落盘"
  fi
  sleep 1
done

wait "$RUN_PID"
RC=$?
[ "$TIMEOUT" = "1" ] && RC=6

if [ "$RC" -ne 0 ]; then
  MSG="生成失败（退出码 ${RC}）"
  case "$RC" in
    6|15|143) MSG="等太久，已经中止（超过 ${WATCHDOG} 秒）"; RC=6 ;;
    *)        RC=5 ;;
  esac
  write_progress "$LAST_PERCENT" "failed" "$MSG" "null" "null" \
    "日志在 output 那一格的 .acm/ 里（run.log）"
  exit "$RC"
fi

# ------------------------------ 只出谱收尾（2026-12-19） -----------------------

if [ "$PLAN_ONLY" = "1" ]; then
  SCORE="$RUN_DIR/plan-score.abc"
  if [ ! -f "$SCORE" ]; then
    write_progress "$LAST_PERCENT" "failed" "跑完了，但没找到谱子文件" "null" "null" \
      "日志在 output 那一格的 .acm/ 里（run.log）"
    exit 5
  fi
  safe_stem() {
    local s="$1"
    s="${s//\//_}"; s="${s//:/_}"; s="${s//$'\n'/ }"
    printf '%s' "$s"
  }
  STEM="$(safe_stem "$TITLE")"
  [ -n "$STEM" ] || STEM="$(date +%Y%m%d-%H%M%S)"
  OUT_ABC="$OUT_DIR/$STEM.abc"
  cp -f "$SCORE" "$OUT_ABC" || { write_progress "$LAST_PERCENT" "failed" "谱子拷不过来"; exit 5; }
  ATTACH_LYRICS="$PROJECT_ROOT/scripts/attach_lyrics.py"
  if [ -n "$LYR_FILE" ] && [ -f "$ATTACH_LYRICS" ]; then
    "$PY" "$ATTACH_LYRICS" --abc-only "$OUT_ABC" "$PARAMS" >/dev/null 2>&1 || true
  fi
  ABC2XML="$PROJECT_ROOT/../yue2-local/tools/abc2xml/abc2xml_271/abc2xml.py"
  if [ -f "$ABC2XML" ]; then
    TMPX="$RUN_DIR/planxml"; mkdir -p "$TMPX"
    cp -f "$OUT_ABC" "$TMPX/$STEM.abc"
    if "$PY" "$ABC2XML" -o "$TMPX" "$TMPX/$STEM.abc" >/dev/null 2>&1 && [ -f "$TMPX/$STEM.xml" ]; then
      cp -f "$TMPX/$STEM.xml" "$OUT_DIR/$STEM.xml"
      VOICE_OCT="$PROJECT_ROOT/../yue2-local/tools/voice_octave.py"
      if [ -f "$VOICE_OCT" ]; then
        "$PY" "$VOICE_OCT" "$OUT_DIR/$STEM.xml" -1 --part vocal >/dev/null 2>&1 || true
      fi
    fi
  fi
  write_progress 100 "done" "谱子出好了，还没唱。按「生成」就照这一份唱" \
    "null" "\"$(json_escape "$OUT_ABC")\"" "这份谱子就在这次新建的文件夹里；改好之后按「生成」= 照谱重唱"
  echo "[ace_music_adapter] 谱子：$OUT_ABC"
  if [ "${ACE_MUSIC_OPEN_FOLDER:-1}" = "1" ]; then
    /usr/bin/open "$OUT_DIR" >/dev/null 2>&1 || true
  fi
  exit 0
fi

# ------------------------------ 收尾 ------------------------------------------

FILE="$("$PY" -c '
import json, sys
try:
    print(json.load(open(sys.argv[1])).get("file", "") or "")
except Exception:
    print("")' "$RESULT_JSON")"
SCORE_FILE="$("$PY" -c '
import json, sys
try:
    print(json.load(open(sys.argv[1])).get("score_file", "") or "")
except Exception:
    print("")' "$RESULT_JSON")"

[ -f "$FILE" ] || die "跑完了，但没找到音频文件（$FILE）" 5

safe_stem() {
  local s="$1"
  s="${s//\//_}"; s="${s//:/_}"; s="${s//$'\n'/ }"
  printf '%s' "$s"
}
STEM="$(safe_stem "$TITLE")"
[ -n "$STEM" ] || STEM="$(date +%Y%m%d-%H%M%S)"

OUT_AUDIO="$OUT_DIR/$STEM.flac"
cp -f "$FILE" "$OUT_AUDIO" || { write_progress "$LAST_PERCENT" "failed" "音频拷不过来"; exit 5; }

SCORE_JSON="null"
XML_NOTE=""
if [ -n "$SCORE_FILE" ] && [ -f "$SCORE_FILE" ]; then
  # ★ 2026-12-14 用户要的：**ABC 不用给他看，只给系统用**。
  #   ABC 留在隐藏目录 .acm/ 里（喂回引擎、贴词都要它），
  #   根目录只摆给人看的：音频 + MusicXML。
  SCORE_JSON="\"$(json_escape "$RUN_DIR/take.abc")\""

  # ── ABC → MusicXML（给 Dorico）────────────────────────────────────────────
  #
  # ★ 2026-12-14 校准：**不走 `abcxml to-xml`**。那条路会按 YuE2 的老规矩
  #   把人声和伴奏各降一个八度（abcxml 里写死 `voice_octave.py … -1 --part all`）——
  #   YuE2 是「谱面高八度、实音低八度」的记法，ACE Music 不是：它写下的音高
  #   就是谱面的音高。拿老规矩去降，等于给 Dorico 塞一份错谱。
  #   所以直接调底层的 abc2xml.py（同一个转换引擎、只是不搬八度），原样转。
  ABC2XML="$PROJECT_ROOT/../yue2-local/tools/abc2xml/abc2xml_271/abc2xml.py"
  if [ -f "$ABC2XML" ]; then
    if "$PY" "$ABC2XML" -o "$RUN_DIR" "$RUN_DIR/take.abc" >/dev/null 2>&1 \
       && [ -f "$RUN_DIR/take.xml" ]; then
      cp -f "$RUN_DIR/take.xml" "$OUT_DIR/$STEM.xml"
      XML_NOTE="yes"
      SCORE_JSON="\"$(json_escape "$OUT_DIR/$STEM.xml")\""

      # ★ 2026-12-14 用户看谱指出：**vocal 声部高了一个八度**。
      #   它的人声谱面也是高八度记法（与 YuE2 同），但伴奏不是 ——
      #   所以只降人声（voice_octave --part vocal），伴奏一个音都不动。
      VOICE_OCT="$PROJECT_ROOT/../yue2-local/tools/voice_octave.py"
      if [ -f "$VOICE_OCT" ]; then
        "$PY" "$VOICE_OCT" "$OUT_DIR/$STEM.xml" -1 --part vocal >/dev/null 2>&1 || true
      fi

      # ★ 2026-12-14 用户要的：**谱上要带词**。
      #   ACE Music 自己不写 `w:` 行（实测 0 条），但词是我们给它的，
      #   所以生成后用 MIR 现成的 scripts/attach_lyrics.py 把词贴进 XML ——
      #   它管着「一字一音、连音线不占新字、字多摊开、字少循环」这些规矩，
      #   而且 ACE Music 的谱一根圆滑线都没有，不存在该合并而猜错的地方。
      ATTACH_LYRICS="$PROJECT_ROOT/scripts/attach_lyrics.py"
      if [ -n "$LYR_FILE" ] && [ -f "$ATTACH_LYRICS" ]; then
        if "$PY" "$ATTACH_LYRICS" "$RUN_DIR/take.abc" "$OUT_DIR/$STEM.xml" "$LYR_FILE" >/dev/null 2>&1; then
          LYR_ON_SCORE="yes"
        fi
      fi
    fi
  fi
fi

# 跑完就退（可选）
if [ "${ACE_MUSIC_STOP_AFTER:-0}" = "1" ]; then
  "$ACEMUSIC" service stop >/dev/null 2>&1 || true
fi

DETAIL="音频、谱子（.abc，带和弦）都在这次新建的文件夹里"
[ -n "${XML_NOTE:-}" ] && DETAIL="${DETAIL}；给 Dorico 的 .xml 也在（音高原样，没有挪八度）"
[ -n "${LYR_ON_SCORE:-}" ] && DETAIL="${DETAIL}；谱上带词"
[ -n "$LYR_FILE" ] && DETAIL="${DETAIL}；照你给的词唱的"
[ "$COVER_MODE" = 1 ] && DETAIL="${DETAIL}；翻唱（录音先听写成谱，再按新风格重唱）"
if [ "$COVER_MODE" = 0 ] && [ -n "$SCORE_ABC" ]; then
  DETAIL="${DETAIL}；照你给的谱唱的"
fi

write_progress 100 "done" "出好了：${DUR} 秒" \
  "\"$(json_escape "$OUT_AUDIO")\"" "$SCORE_JSON" "$DETAIL"

echo "[ace_music_adapter] 音频：$OUT_AUDIO"
[ -n "$SCORE_FILE" ] && echo "[ace_music_adapter] 谱子：$OUT_DIR/$STEM.xml"

# ★ 2026-12-14 用户要的：生成完**自动把文件夹开下来**。
#   设 ACE_MUSIC_OPEN_FOLDER=0 可关掉（命令行批量跑的时候用）。
if [ "${ACE_MUSIC_OPEN_FOLDER:-1}" = "1" ]; then
  /usr/bin/open "$OUT_DIR" >/dev/null 2>&1 || true
fi
exit 0
