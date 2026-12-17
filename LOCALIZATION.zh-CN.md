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
