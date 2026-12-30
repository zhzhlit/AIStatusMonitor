---
type: manual
created: "2026-12-29"
updated: "2026-12-29"
project:
topics: []
tags:
  - macos
  - ai工具
---

# AIStatusMonitor 多 AI 会话状态悬浮窗

自研 macOS 悬浮小窗，一个窗口看 ChatGPT（Codex 会话）、Antigravity、Muse 三个桌面应用各会话的运行 / 等你处理 / 已完成未看状态，不用来回切换。源码：`~/Document/github/AIStatusMonitor/`，GitHub：zhzhlit/AIStatusMonitor（MIT）。单文件 Swift + AppKit，浅色主题，常驻置顶，可拖动、可收起成胶囊（红/蓝/绿计数）。

## 数据源（只读本地状态，不猜）

- Codex：只读 `~/.codex/state_5.sqlite` + rollout 日志尾部，判断运行、等批准、等回答、完成，带会话标题和最后一条消息预览、当前工具。
- Antigravity：只读 `~/.gemini/antigravity/conversation_summaries.db` + brain transcript，含等批准的明确标记，自动过滤子会话。
- Muse：没有 hook、没有本地状态库。靠 Muse 自报事件文件 `~/.ai-status-probe/muse-events.jsonl`，加每 2 分钟一次的定时同步兜底（只读会话时间戳，不读消息内容）。这是三者里最不可靠的一路，可能延迟或漏报。
- 轮询 1.5 秒；已读/已清除状态持久化在 `~/.ai-status-probe/v2-state.json`，重启不复活已清除行。全部本地，不联网。

## 点击跳转

- Codex：深链接 `codex://threads/<id>`，直达会话。
- Antigravity：无深链接。用辅助功能（Accessibility）定位侧边栏里 `AXURL` 含 `/c/<conversation_id>` 的链接，给它设 `AXFocused=true` 再向进程投递回车键激活，不动鼠标。需在 系统设置 → Privacy & Security → Accessibility 授权一次。
- Muse：只能激活应用（`hatch://` 深链接在 Mac 上实测打不开会话）。

### 经验：AXPress 对 Chromium 网页内容是空操作

Antigravity 侧边栏是网页内容。实测 `AXPress`、`AXOpen`、投递到进程的模拟点击（postToPid）全部返回成功但不跳转——这是 Chromium/Electron 无障碍桥的已知问题，网页元素的 AX 动作被吞却报成功，原生窗口控件则正常。真实 HID 点击能跳但会移动鼠标；最终方案是上面的聚焦+回车。借鉴的开源项目 AITrafficLight 用的正是 AXPress，在当前版本 Antigravity 上大概率同样失效。

## 更新与签名

- 自动更新：新版 `main.swift` 写入 `~/.ai-status-probe/app/incoming/`，launchd 监听后自动重编重启，编译失败保留旧版，日志在 `~/.ai-status-probe/app/auto-update.log`。不用手动下载解压。
- 固定签名：临时签名每次重编都会变，辅助功能授权随之失效。`auto-update.sh` 首次运行在本机生成自签名证书（专用钥匙串 `~/.ai-status-probe/app/signing.keychain-db`），之后每次重编用同一证书签名，授权一次长期有效。
- 设置：右键菜单或标题栏齿轮打开，可调显示哪些应用、行数、宽度、紧凑/悬停展开、声音、预览、轮询间隔、已完成保留时长、开机自启、辅助功能授权状态。

## 已知限制

- 普通 ChatGPT 对话不覆盖，只看 Codex 会话。
- Muse 状态靠自报+同步，Mac 睡眠/离线时可能残留旧行。
- 开机自启若注册失败，需正式安装到 /Applications 一次。
