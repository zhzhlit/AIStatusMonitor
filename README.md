# AIStatusMonitor

macOS 悬浮小窗，同时监控多个 AI 工具的会话状态：**Codex**（ChatGPT 桌面版 Codex 视图）、**Antigravity** 和 **Muse**。

并行开多个 AI 会话时，不用再来回切换窗口看谁跑完了、谁在等你批准。

## 状态一览

- 🟠 **等你处理** — 等待批准命令/文件修改，或等你回答问题
- 🔵 **运行中** — 正在思考或执行工具，行内显示当前动作（跑命令中 / 改文件中 / 搜索中…）
- 🟢 **已完成 · 未看** — 跑完了还没看，点击跳转后清除

收起时是带三色计数的胶囊，鼠标悬停展开，移开自动收起。点击 Codex 行直达对应会话。

## 特点

- **读原生状态，不猜**：直接只读各应用自己的本地数据库和日志（Codex `~/.codex/state_*.sqlite` + rollout 日志，Antigravity `conversation_summaries.db` + transcript），批准/提问/完成状态准确，子会话自动过滤
- **纯本地**：不联网、不上传，只读打开数据库，唯一写入的是自己的已读状态文件
- **单文件 Swift/AppKit**，无第三方依赖，浅色主题，始终置顶，可拖拽并记住位置
- **设置窗口**：显示哪些应用、行数、宽度、紧凑模式、悬停展开、提示音、消息预览、轮询间隔、开机自启等，改完立即生效

## 构建

需要 macOS 13+ 和 Xcode Command Line Tools。

```bash
./build-app.sh            # 编译组装 AIStatusMonitor.app
./build-app.sh --install  # 并安装到 /Applications
```

## 说明

- Muse 没有本地状态库，其状态由 Muse 主动上报到 `~/.ai-status-probe/muse-events.jsonl`；没有上报的会话不会显示。
- Antigravity 点击精确跳转到对应会话（通过辅助功能接口点击侧边栏，需在 系统设置 → 隐私与安全性 → 辅助功能 中授权本应用；未授权时点击只激活应用）。设置窗口里有状态显示和直达按钮。
- 普通 ChatGPT 对话不在监控范围，只覆盖 Codex 会话。

## 致谢

架构借鉴 [AITrafficLight](https://github.com/Wuyf5275/AITrafficLight)（MIT）：读取各应用原生本地状态而非 hook 事件。

## License

MIT
