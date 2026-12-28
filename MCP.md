# 灵感路由（MIR）MCP

灵感路由的 MCP 口子。任何 MCP 客户端（本地或云端智能体）都能用它：看状态、列作品、读一首的
描述/歌词/文件、看/等进度、让灵感路由出一首歌（acemusic / yue2）。

和 ACE MIR 的 MCP 是两套：ACE MIR 的在 `ace-music-local/MCP.md`（`http://127.0.0.1:23766/mcp`）。

## 两种接法（同一份 `my-songwriter/mir_mcp.py`）

### 1. stdio（本地客户端，DSH 现在用的就是这个）

已经加在 `~/.dsh/profiles/desktop/cordis.patch.yml`（2026-12-26）：

```yaml
- insert:
    - id: mcp-mir
      name: "@deepseek-ai/dsh-mcp-client"
      config:
        serverName: mir
        transport: stdio
        command: /usr/bin/python3
        args: ["-B", "/你的路径/music-inspiration-router/my-songwriter/mir_mcp.py"]  # 换成你自己的绝对路径
        toolCallTimeoutMs: 900000
        failOnStartupError: false
```

### 2. HTTP（别的本机/云端客户端用 URL 接）

```sh
python3 my-songwriter/mir_mcp.py --http 23768
```

然后连：`http://127.0.0.1:23768/mcp`（Streamable HTTP，JSON-RPC 2.0，无状态）。

- **只监听 `127.0.0.1`，没有鉴权** —— 不要直接开到公网。
- 想给真正的云端智能体用：走一条有鉴权的隧道/反向代理（本机还没配这条，别让它裸奔）。
- 没做成 launchd 常驻：launchd 的后台进程读不了「文稿」里的脚本（macOS 权限墙，`Operation not permitted`）。
  要用 HTTP 时手动起这一条命令。

## 工具（6 个）

- `mir_status` — 灵感路由 App 是否在跑、版本、作品目录与数量、ACE Music 引擎、进度
- `mir_list_songs` — 列作品（文件夹名 | 标题 | 引擎 | 秒 | 有声/有谱），可 `limit` / `q`
- `mir_get_song` — 读一首：路径、文件、prompt/歌词、参数键
- `mir_get_progress` — 现在出歌到哪了（百分比、状态、音频/谱路径）
- `mir_wait_progress` — 等当前的出歌到 done/failed（≤900 秒）
- `mir_generate` — 真起一首：`engine`（acemusic / yue2）、`prompt`、`lyrics`、`duration`、`title`、`seed`、`wait_seconds`

## 数据从哪来

- 作品目录：`defaults read com.jieda.composerstep outputFolderPath`（本机是 `/Volumes/REBIRTH/MI/Songs`）；
  环境变量 `MIR_SONGS_DIR` 可覆盖。元数据补自 `my-songwriter/mir-remote/state/songs.json`。
- 进度：`my-songwriter/output/progress.json`（App 出歌）与 `my-songwriter/output/mcp-progress.json`（MCP 自己的 `mir_generate`）。
- `mir_generate` 走 App 同一套适配器：在作品目录建 `<时间 标题>/params.json`，起 `ace_music_adapter.sh` / `yue2_adapter.sh`。
  它不抢 App 的 `progress.json`，用自己的 `mcp-progress.json` / `mcp-job.json`。

## 实测（2026-12-26）

- DSH 里 6 个 `mcp__mir__*` 工具都挂上了；`mir_status` / `mir_list_songs` 有返回。
- `mir_generate` 出了一首 15 秒钢琴小样（`/Volumes/REBIRTH/MI/Songs/20261226-114719 MCP smoke test`），
  跑到 done 100%，有声有谱，出现在 `mir_list_songs` 第一条。

## 豆包工作 · 自定义连接器（2026-12-26 定）

豆包工作（DoubaoWork）左侧「技能 · 连接器 · 伙伴」→ 右上「新建」→「新建自定义连接器」：

- 传输类型：选 **HTTP**（就是 Streamable HTTP）
- 服务器 URL：`http://127.0.0.1:23768/mcp`
- Headers 留空；保存后把开关打开。

豆包的自定义连接器只在**本机**能用（云电脑/云端任务访问不到 127.0.0.1）。

**谁来把它常驻**：DSH 的 local-tool-shelf 插件在 DSH 启动时顺带 `spawn` 这个 HTTP 服务
（2026-12-26 加的，代码在 `local-tool-shelf/lib/index.js` 的 `startMirMcp()`）；DSH 退它也退，
DSH 在它就一直在。**不要**再用 launchd 起它 —— launchd 的进程读不了「文稿」和外盘（TCC）。
