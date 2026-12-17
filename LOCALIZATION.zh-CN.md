# Freefall 简体中文汉化说明

本分支（`zh-CN-v0.2.0`，基于上游 v0.2.0）把 Freefall 的用户可见文字译为简体中文。

## 已汉化

- macOS App 全部界面：首次设置、设置页、历史记录、菜单栏弹窗、菜单、按钮、提示、空状态、VoiceOver 标签；`Freefall-Info.plist` 的权限用途说明，开发区域改为 `zh_CN`。
- FreefallCore / FreefallClient 中显示给用户的错误、隐私披露、安全确认、更新提示、模型选项说明、权限提示；`freefall-client` CLI 的帮助与用户可见输出。
- Python 后台（`src/freefall`）用户可见的报错、CLI 帮助/提示、doctor 检查、任务失败/拒绝说明、安全门确认原因、更新文案。
- 模型回复语言：brain 规划器、Guide 与 Live 提示词各加入一条指令，要求默认用简体中文回复用户，除非用户要求其他语言、已有语言指令另有规定，或任务内容本身需要原文（如引用、填写英文表单）。系统提示词本体未整段翻译，以免改变模型行为。
- 术语统一：模式名显示为演练（Dry-run）/ 后台（Background）/ 操控（Drive）/ 引导（Guide）/ 私密模式（Private mode）；后台组件 brain 在用户文案中称「核心服务」。

## 故意保留英文

- 品牌与专名：Freefall、Live、Demo、ChatGPT、OpenAI、Gemini、Anthropic、Ollama、Whisper、Codex CLI 等供应商/模型名与模型 ID。
- 协议与逻辑字符串：JSON key、枚举 rawValue、协议 label（Listening/Thinking/Working 等，界面显示已另行中文化）、错误码、命令/子命令/参数名（如 `--brain`、`update brain`）、环境变量名、UserDefaults key、同意集合中的接收方名。
- 安全匹配逻辑：安全关键词词表、给模型看的反馈与内部指令、即时命令示例（如 `scroll down`，译了会失效）。
- 日志与调试输出、代码注释、文件路径、URL、快捷键表示。
- README、官网文档（`docs/`）、Windows/Linux 客户端（`clients/`）不在本次汉化范围内；界面中引用的 README 章节名保留英文以便查找。

## 说明

- 测试代码未整体翻译，仅同步了断言被译用户可见字符串的期望值。
- Swift 代码无法在 Linux 上编译验证；合并/发布前需在 macOS（或 GitHub Actions）上构建并实机检查界面布局与文案长度。

## 常见问题（实测踩坑记录）

- **重构建后报「没有捕获到画面」**：macOS 按签名认权限，重新构建的 App 和权限列表里的旧条目对不上，开关开着也没用。完全退出 Freefall，在「系统设置 → 隐私与安全性」的录屏与系统录音、辅助功能、麦克风三处删掉旧 Freefall 条目，点「+」重新添加当前 `app/build/Freefall.app` 并打开开关，再重开。以后构建用 `make app-stable`（固定签名），权限不会再掉；`make app-debug` 每次都会掉。
- **设置明明是对的，却报无法转写或开始任务**：多半是 8765 端口上还跑着旧核心服务（旧配置、没密钥），新 App 直接连了它。完全退出 Freefall，终端运行 `lsof -ti:8765 | xargs kill`，再 `make open`，让 App 用自己的设置启动核心服务。排查先跑 `make doctor`，它会报当前模型、密钥和语音配置对不对得上。
- **即时指令 0.0 秒失败**：模式停在「引导」时即时指令会被拒绝（引导从不真正操作），「演练」也只是模拟。切到「后台」或「操控」再试。
- **语音即时指令走了模型、要等十几秒**：本地 Whisper 转写常出繁体（如「向下滾動」）或带空格。本分支已兼容繁体、空格和「請」开头，更新到最新提交即可。
- **语音报需要 OpenAI 密钥**：云端语音只认 OpenAI 密钥。改本地：在「设置 → 语音识别」下载 Whisper Small（对中文支持好），无需密钥、语音不出本机。本地语音需要 Python 3.12 或 3.13；若当前是 3.11，先 `brew install python@3.13`，再删掉 `.venv` 重新 `make app-stable`。
- **模型一直 Thinking 不出结果**：默认模型可能太慢。实测 `gemini-3.5-flash-lite` 引导模式约 4 秒出结果；换模型在「设置」里改供应商和模型名。
- **私密模式只共享选定的 App**：没选中的应用它看不到，指令会失败或框错窗口；先在设置里确认共享列表包含你要操作的应用（如 Google Chrome），并把该应用放最前面。
