"""freefall run | doctor | replay | bench | serve | mcp | update"""

from __future__ import annotations

import argparse
import asyncio
import errno
import json
import os
import sys
import time
from contextlib import aclosing
from pathlib import Path
from typing import TextIO

from . import __version__
from .config import Config, ConfigError, load_config, split_spec

DEFAULT_PING_MODELS = {
    "openai": "openai:gpt-6-luna",
    "anthropic": "anthropic:claude-haiku-5-5",
    "gemini": "gemini:gemini-3.1-flash-lite",
    "openrouter": "openrouter:google/gemini-3.1-flash-lite",
    "deepseek": "deepseek:deepseek-flash",
}


# --------------------------------------------------------------------- helpers
def _apply_key_envs(cfg: Config, pairs: list[str] | None) -> None:
    for pair in pairs or []:
        vendor, sep, env = pair.partition("=")
        if not sep or not env:
            raise SystemExit(f"--key-env 需要 VENDOR=ENV_NAME 形式，收到的是 {pair!r}")
        cfg.set_key_env(vendor.strip().lower(), env.strip())


def _config_from_args(args) -> Config:
    overrides = {
        "provider": getattr(args, "provider", None),
        "decider": getattr(args, "decider", None),
        "max_turns": getattr(args, "max_turns", None),
        "fps": getattr(args, "fps", None),
        "display": getattr(args, "display", None),
        "stt": getattr(args, "stt", None),
        "stt_language": getattr(args, "stt_language", None),
        "runs_dir": getattr(args, "runs_dir", None),
        "pointer": getattr(args, "pointer", None),
    }
    cfg = load_config(getattr(args, "config", None), overrides)
    from .audio.stt import normalize_language

    try:
        cfg.stt_language = normalize_language(cfg.stt_language)
    except ValueError as exc:
        raise SystemExit(str(exc)) from None
    if getattr(args, "exclude_app", None):
        cfg.exclude_bundle_ids = list(cfg.exclude_bundle_ids) + list(args.exclude_app)
    _apply_key_envs(cfg, getattr(args, "key_env", None))
    return cfg


def _key_vendor(spec: str) -> str | None:
    """The vendor whose key a spec needs (None = no key needed)."""
    vendor, rest = split_spec(spec)
    if vendor in {
        "local",
        "heuristic",
        "none",
        "fake",
        "ollama",
        "lmstudio",
        "vllm",
        "openai-compatible",
        "whisper-local",
        "chatgpt",
        "codex",
        "parakeet",
        "canary",
        "whisper",
    }:
        return None
    if vendor == "structured":
        return _key_vendor(rest)
    if vendor in {"jev", "typesafe"} and rest.startswith("openrouter:"):
        return "openrouter"
    return {
        "openai-decisions": "openai",
        "decisions": "openai",
        "jev": "typesafe",
        "claude": "anthropic",
        "google": "gemini",
        "gemini-live": "gemini",
        "gemini-computer-use": "gemini",
        "openai-realtime": "openai",
        "realtime": "openai",
    }.get(vendor, vendor)


def _vendor_has_key(cfg: Config, spec: str) -> bool:
    key_vendor = _key_vendor(spec)
    return key_vendor is None or cfg.api_key(key_vendor) is not None


# ---------------------------------------------------------------------- doctor
def _perm_checks_windows() -> list[tuple[str, str, str]]:
    """Windows has no TCC-style permission prompts; report what applies."""
    rows = []
    try:
        import ctypes

        elevated = bool(ctypes.windll.shell32.IsUserAnAdmin())
    except Exception:
        elevated = False
    rows.append(("屏幕捕获", "ok", "捕获（Windows 不弹权限提示）"))
    rows.append(
        (
            "输入注入",
            "ok" if elevated else "受限",
            "--live" + ("" if elevated else "（操作以管理员身份运行的目标时，本程序也要以管理员身份运行）"),
        )
    )
    try:
        import sounddevice  # noqa: F401

        rows.append(("麦克风", "ok", "--voice（可选扩展已安装）"))
    except Exception:
        rows.append(("麦克风", "未检查", "--voice 需要 pip install 'freefall[voice]'"))
    return rows


def _perm_checks_macos() -> list[tuple[str, str, str]]:
    rows = []
    try:
        import Quartz as Q

        rows.append(("屏幕录制", "ok" if Q.CGPreflightScreenCaptureAccess() else "缺失", "捕获"))
        rows.append(
            (
                "输入监控",
                "ok" if Q.CGPreflightListenEventAccess() else "缺失",
                "用户输入打断、连按两次 Esc",
            )
        )
        rows.append(("发送事件", "ok" if Q.CGPreflightPostEventAccess() else "缺失", "--live 注入"))
    except Exception as exc:
        rows.append(("Quartz", f"错误 {exc}", ""))
    from .act.ax import is_trusted

    rows.append(("辅助功能", "ok" if is_trusted() else "缺失", "AX 检查、--live 注入"))
    try:
        import AVFoundation as AV

        status = AV.AVCaptureDevice.authorizationStatusForMediaType_(AV.AVMediaTypeAudio)
        names = {0: "尚未询问", 1: "受限", 2: "已拒绝", 3: "ok"}
        rows.append(("麦克风", names.get(int(status), str(status)), "--voice"))
    except Exception as exc:
        rows.append(("麦克风", f"未知（{type(exc).__name__}）", "--voice"))
    return rows


def _perm_checks() -> list[tuple[str, str, str]]:
    if sys.platform == "win32":
        return _perm_checks_windows()
    return _perm_checks_macos()


async def _ping(spec: str, cfg: Config) -> str:
    from .providers import get_provider
    from .providers.base import Message

    try:
        p = get_provider(spec, cfg)
        t0 = time.perf_counter()
        first = None
        text = ""
        async for chunk in p.stream([Message("user", "Reply with the single word: ok")], max_tokens=20):
            if first is None:
                first = (time.perf_counter() - t0) * 1000
            text += chunk
        total = (time.perf_counter() - t0) * 1000
        return f"ok  首个 token {first or 0:.0f} ms，总计 {total:.0f} ms，回复 {text.strip()[:20]!r}"
    except Exception as exc:
        return f"FAIL {type(exc).__name__}: {str(exc)[:160]}"


def _is_loopback(url: str) -> bool:
    import ipaddress
    from urllib.parse import urlparse

    host = (urlparse(url).hostname or "").strip().lower()
    if host in {"localhost", "::1"} or host.endswith(".localhost"):
        return True
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return False


def _local_server_status(r, url: str) -> str:
    if r.status_code != 200:
        return f"HTTP {r.status_code} ({url})"
    try:
        payload = r.json()
    except Exception:
        return f"响应不符合预期（{url}）"
    if not isinstance(payload, dict) or "data" not in payload:
        return f"响应不符合预期（{url}）"
    data = payload["data"]
    if data is None:
        return f"可连接 {url}（0 个模型）"
    if not isinstance(data, list):
        return f"响应不符合预期（{url}）"
    return f"可连接 {url}（{len(data)} 个模型）"


async def _local_servers(cfg: Config, transport=None) -> list[tuple[str, str]]:
    import httpx

    out = []
    # Loopback servers skip HTTP(S)_PROXY: a proxy cannot reach this Mac's localhost.
    async with (
        httpx.AsyncClient(timeout=0.5, trust_env=False, transport=transport) as local_c,
        httpx.AsyncClient(timeout=0.5, transport=transport) as remote_c,
    ):
        for vendor in ("ollama", "lmstudio", "vllm"):
            try:
                url = cfg.base_url(vendor)
            except ValueError as exc:
                out.append((vendor, f"配置有误：{exc}"))
                continue
            c = local_c if _is_loopback(url) else remote_c
            try:
                r = await c.get(f"{url}/models")
                out.append((vendor, _local_server_status(r, url)))
            except Exception:
                out.append((vendor, f"未运行（{url}）"))
    return out


LOCAL_SERVERS = {
    "ollama": ("Ollama", "ollama serve"),
    "lmstudio": ("LM Studio", "在 LM Studio 里启动服务器"),
    "vllm": ("vLLM", "vllm serve <model>"),
}


def _local_up(local: list[tuple[str, str]]) -> set[str]:
    """Local servers that answered with at least one model: a server with none cannot run a turn."""
    return {v for v, s in local if s.startswith("可连接") and not s.endswith("（0 个模型）")}


KEY_ENV_FOR = {
    "openai": "OPENAI_API_KEY",
    "anthropic": "ANTHROPIC_API_KEY",
    "gemini": "GEMINI_API_KEY",
    "openrouter": "OPENROUTER_API_KEY",
    "deepseek": "DEEPSEEK_API_KEY",
    "vercel": "AI_GATEWAY_API_KEY",
}

# Freefall.app: provider names in Settings -> brain vendor. Keys live in the
# login Keychain (service ai.freefall.app, account = env var name) and reach
# only the brain the app starts, as that process's environment.
APP_ID = "ai.freefall.app"
APP_PROVIDERS = {
    "openrouter": "openrouter",
    "openai": "openai",
    "anthropic": "anthropic",
    "gemini": "gemini",
    "deepseek": "deepseek",
    "vercel": "vercel",
    "vercel ai gateway": "vercel",
    "local": "ollama",
    "demo": "fake",
}
# Set by Freefall.app on the brain it starts: the key env var names it supplied
# from the Keychain (names only, never values). Present = the app started us.
APP_KEYS_ENV = "FREEFALL_APP_KEYS"


def app_keychain_service() -> str:
    return os.environ.get("FREEFALL_KEYCHAIN_SERVICE") or APP_ID


def _run_quiet(argv: list[str]):
    import subprocess

    try:
        return subprocess.run(argv, capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return None


def app_selection(run=_run_quiet) -> tuple[str | None, bool | None]:
    """(provider picked in Freefall.app, is its key saved in the Keychain).

    Reads the app's settings and asks the Keychain whether an item exists
    (`security find-generic-password` without -g/-w: attributes only, the key
    is never read or printed, and there is no prompt)."""
    r = run(["/usr/bin/defaults", "read", APP_ID, "provider"])
    if r is None or r.returncode != 0 or not r.stdout.strip():
        return None, None
    name = r.stdout.strip()
    account = KEY_ENV_FOR.get(APP_PROVIDERS.get(name.lower(), ""))
    if account is None:
        return name, None
    k = run(["/usr/bin/security", "find-generic-password", "-s", app_keychain_service(), "-a", account])
    return name, (None if k is None else k.returncode == 0)


def selected_key_report(cfg: Config, app_provider: str | None, app_key_saved: bool | None) -> list[str]:
    """Plain words: the selected model, and whether its key is available. Never a key value."""
    lines = []
    key_vendor = _key_vendor(cfg.provider)
    if key_vendor is None:
        lines.append(f"已选模型：{cfg.provider}（不需要密钥）")
    else:
        env = " 或 ".join(cfg.key_envs.get(key_vendor, [])) or f"{key_vendor} 密钥"
        src = cfg.api_key_source(key_vendor)
        lines.append(
            f"已选模型：{cfg.provider}。其密钥 {env} "
            + (f"在此可用（来自 ${src}）。" if src else "未在此终端中设置。")
        )
    if app_provider:
        account = KEY_ENV_FOR.get(APP_PROVIDERS.get(app_provider.lower(), ""))
        if account is None:
            lines.append(f"Freefall.app 使用 {app_provider}，不需要密钥。")
        elif app_key_saved:
            lines.append(
                f"Freefall.app 使用 {app_provider}。其密钥 {account} 已存入钥匙串，只会传给"
                "App 启动的核心服务；你在此手动启动的核心服务读取的是这个终端的环境。"
            )
        elif app_key_saved is False:
            lines.append(
                f"Freefall.app 使用 {app_provider}，但 App 里尚未保存 {account}。"
                "请在 Freefall > 设置 > 模型 中粘贴。"
            )
        else:
            lines.append(f"Freefall.app 使用 {app_provider}；无法检查钥匙串中的 {account}。")
    return lines


PERM_PANES = {
    "屏幕录制": (
        "Privacy_ScreenCapture",
        "屏幕与系统音频录制",
        "Freefall 看不到屏幕，模型拿不到画面。",
    ),
    "辅助功能": ("Privacy_Accessibility", "辅助功能", "Freefall 无法在实时模式下点按按钮或打字。"),
    "输入监控": (
        "Privacy_ListenEvent",
        "输入监控",
        "连按两次 Esc（停止键）和触碰即停都无法工作。",
    ),
    "发送事件": ("Privacy_Accessibility", "辅助功能", "实时模式无法发送点击或按键。"),
}


def _host_app() -> str:
    """Plain name of the app that owns this terminal's permissions."""
    term = os.environ.get("TERM_PROGRAM", "")
    return {
        "Apple_Terminal": "Terminal",
        "iTerm.app": "iTerm",
        "vscode": "Visual Studio Code (or Cursor)",
        "WezTerm": "WezTerm",
        "ghostty": "Ghostty",
        "WarpTerminal": "Warp",
    }.get(term, term or "你的终端 App")


def doctor_fixes(
    perms: list[tuple[str, str, str]],
    key_vendors: set[str],
    local_up: set[str],
    cfg: Config,
    host_app: str = "你的终端 App",
) -> list[str]:
    """Plain-word fixes for what `doctor` found. Empty list = nothing to fix."""
    fixes: list[str] = []
    for name, status, _why in perms:
        if name == "麦克风":
            if status == "已拒绝":
                fixes.append(
                    f"{host_app} 的麦克风权限被阻止（仅 --voice 需要）。请在"
                    "系统设置 > 隐私与安全性 > 麦克风 中开启，然后重启该 App。"
                )
            continue
        if status == "ok" or name not in PERM_PANES:
            continue
        pane, label, effect = PERM_PANES[name]
        fixes.append(
            f"{name}未开启，因此{effect}请打开系统设置 > 隐私与安全性 > {label}，开启 "
            f"{host_app}，然后退出并重新打开它。快捷方式："
            f"open 'x-apple.systempreferences:com.apple.preference.security?{pane}'"
        )
    vendor, _ = split_spec(cfg.provider)
    usable = bool(key_vendors) or bool(local_up)
    if not usable and sys.platform == "win32":
        fixes.append(
            "没有可用的模型。请在 PowerShell 中设置 $env:OPENROUTER_API_KEY，或启动 Ollama。"
            "离线演示可运行 freefall run --provider fake:demo --text hi"
        )
    elif not usable:
        fixes.append(
            "没有可用的模型：环境中没有 API 密钥，也没有本地服务器在运行。任选其一："
            "export OPENROUTER_API_KEY=...（一个密钥，多个模型）、启动 Ollama（ollama serve），或"
            "使用你的 ChatGPT 套餐：安装 Codex CLI、运行 codex login，然后用 --provider chatgpt:。"
            "改用 App？在 Freefall.app > 设置 > 模型 中粘贴密钥；App 只把密钥传给它启动的核心服务，"
            "不传给这个终端。完全不用模型先试试：freefall run --provider fake:demo --text hi"
        )
    elif not _vendor_has_key(cfg, cfg.provider):
        env = KEY_ENV_FOR.get(vendor, f"{vendor} 密钥")
        alt = next((DEFAULT_PING_MODELS[v] for v in DEFAULT_PING_MODELS if v in key_vendors), None)
        hint = f"，或改用你已有密钥的模型：--provider {alt}" if alt else ""
        fixes.append(
            f"已配置的模型 {cfg.provider} 需要 {env}，但尚未设置。请在环境中设置 {env}{hint}。"
        )
    elif vendor in LOCAL_SERVERS and vendor not in local_up:
        name, start = LOCAL_SERVERS[vendor]
        try:
            where = f"（{cfg.base_url(vendor)}）"
        except ValueError:
            where = ""
        alt = next((f"--provider {v}:<model>" for v in LOCAL_SERVERS if v in local_up), None)
        alt = alt or next(
            (f"--provider {DEFAULT_PING_MODELS[v]}" for v in DEFAULT_PING_MODELS if v in key_vendors), None
        )
        hint = f"，或改用已就绪的模型：{alt}" if alt else ""
        fixes.append(
            f"已配置的模型 {cfg.provider} 运行在 {name} 上，但它当前没有提供任何模型{where}。"
            f"请启动它（{start}）并加载一个模型{hint}。"
        )
    return fixes


def doctor_notes(cfg: Config) -> list[str]:
    """Things that work but could be better. Not problems."""
    notes = []
    if not _vendor_has_key(cfg, cfg.decider):
        notes.append(
            f"安全检查器 {cfg.decider} 没有密钥，Freefall 改用离线的 'local' 检查器。"
            "这样也能用；设置 OPENAI_API_KEY 可用更聪明的检查器。"
        )
    return notes


def pointer_check(cfg: Config, probe=None) -> tuple[str, str | None]:
    """(status line, fix or None) for the pointer lane. Sends no frames."""
    if not cfg.pointer or cfg.pointer.strip().lower() in ("off", "none"):
        return "关闭（可选：FREEFALL_POINTER=dexter 且 FREEFALL_DEXTER_URL=ws://host:port/ws）", None
    from .point import PointerError, pointer_url
    from .point.dexter import cleartext_remote
    from .point.dexter import probe as dexter_probe

    try:
        url = pointer_url(cfg.pointer, cfg)
    except PointerError as exc:
        return f"配置有误：{exc}", f"指针通道已开启，但{exc}。"
    try:
        status = asyncio.run((probe or dexter_probe)(url, cfg.api_key("dexter")))
    except PointerError as exc:
        return f"无法连接：{exc}", (
            f"指针通道已开启，但 {url} 没有 dexter-server 响应。请启动一个（Mac 上："
            "dexter-server serve --host 127.0.0.1 --port 8770 --device mlx）、修正 FREEFALL_DEXTER_URL，"
            "或取消设置 FREEFALL_POINTER。"
        )
    line = f"{url} ok, {status}"
    if cleartext_remote(url):
        line += "（警告：ws:// 连到其他主机时 App 画面不加密传输；请用 wss:// 或 SSH 隧道）"
    return line + "。画面只来自带目标 App 的客户端。", None


LOCAL_STT_START = (
    "whisper-server --host 127.0.0.1 --port 8178 --inference-path /v1/audio/transcriptions -l auto -m <model.bin>"
)


def voice_check(cfg: Config, probe=None) -> tuple[str, str | None]:
    """(status line, fix or None) for speech-to-text. Sends no audio."""
    from .audio.stt import LOCAL_VENDOR, language_name, probe_local

    vendor, _ = split_spec(cfg.stt)
    lang = f"，语言 {language_name(cfg.stt_language)}" if cfg.stt_language else "，语言自动"
    if vendor == "fake":
        return f"{cfg.stt}（脚本模拟，不向任何地方发送音频）{lang}", None
    if vendor != LOCAL_VENDOR:
        where = "发送到 " + (cfg.base_url(vendor) or vendor)
        key = _key_vendor(cfg.stt)
        missing = key is not None and cfg.api_key(key) is None
        line = f"{cfg.stt}，音频{where}{lang}" + ("（缺少密钥）" if missing else "")
        fix = None
        if missing:
            fix = (
                f"语音使用 {cfg.stt}，需要 {KEY_ENV_FOR.get(key, key + ' 密钥')}。请设置它，或用本地 Whisper "
                "服务器把语音留在这台 Mac 上：--stt whisper-local（README：Voice that stays on your Mac）。"
            )
        return line, fix
    base = cfg.base_url_unchecked(LOCAL_VENDOR)
    status = asyncio.run((probe or probe_local)(base))
    line = f"{cfg.stt}，音频留在这台 Mac 上：{status}{lang}"
    if "有响应" in status:
        return line, None
    if status.startswith("已拒绝"):
        return line, (
            f"本地语音转文字 URL 不在这台 Mac 上（{base}）。请设置 "
            "FREEFALL_WHISPER_LOCAL_BASE_URL=http://127.0.0.1:8178/v1。"
        )
    return line, (
        f"语音已设为留在这台 Mac 上，但 {base} 没有本地 Whisper 服务器响应。"
        f"请启动一个（README：Voice that stays on your Mac）：{LOCAL_STT_START}"
    )


def chatgpt_plan_check(cfg: Config, find=None, status=None) -> tuple[str, str | None]:
    """(status line, fix or None) for "Use my ChatGPT plan". Runs only
    `codex login status` and reports its category: never a token, never the
    CLI's own output, and Codex's credential files are never opened."""
    from .providers import chatgpt

    codex = (find or chatgpt.find_codex)(cfg)
    selected = split_spec(cfg.provider)[0] in ("chatgpt", "codex")
    if not codex:
        if chatgpt.ownership_issue():
            line = "已跳过 Codex CLI 查找（此平台无法做文件所有权检查）"
            fix = "Freefall 无法验证 Codex CLI 文件所有权。请选择其他供应商。"
            return line, fix if selected else None
        return (
            "未找到 Codex CLI（可选：可让 Freefall 使用你的 ChatGPT 套餐，供应商 chatgpt:）",
            chatgpt.INSTALL_HINT if selected else None,
        )
    state = (status or chatgpt.login_status)(codex)
    words = {
        "chatgpt": "已用 ChatGPT 登录",
        "api-key": "已用 API 密钥登录（不是 ChatGPT 套餐）",
        "signed-out": "未登录",
        "unknown": "登录状态未知",
    }[state]
    line = f"Codex CLI 位于 {codex}，{words}" + ("；已选中" if selected else "；可用 --provider chatgpt: 使用")
    fix = None
    if selected and state in ("signed-out", "unknown"):
        fix = f"已选中 ChatGPT 套餐，但 Codex CLI {words}。{chatgpt.SIGN_IN_HINT}"
    return line, fix


def _port_open(host: str, port: int) -> bool:
    import socket

    with socket.socket() as s:
        s.settimeout(0.3)
        return s.connect_ex((host, port)) == 0


def cmd_doctor(args) -> int:
    cfg = _config_from_args(args)
    print(f"freefall {__version__} doctor\n")
    print("权限（授予运行此终端的 App）：")
    perms = _perm_checks()
    for name, status, why in perms:
        print(f"  {name:<17} {status:<14} {why}")
    try:
        from .capture.displays import cursor_position, list_displays

        print("\n显示器：")
        unit = "px" if sys.platform == "win32" else "pt"
        for d in list_displays():
            main = " 主显示器" if d.is_main else ""
            print(
                f"  id {d.display_id}{main}: origin ({d.x:.0f},{d.y:.0f}) {d.width_pt:.0f}x{d.height_pt:.0f} {unit} @{d.scale:g}x"
            )
        cx, cy = cursor_position()
        print(f"  光标位于 ({cx:.0f},{cy:.0f})")
    except Exception as exc:
        print(f"\n显示器：错误 {exc}")
    print("\n供应商密钥（只显示环境变量名，绝不打印值）：")
    for vendor in (
        "openai",
        "anthropic",
        "gemini",
        "openrouter",
        "deepseek",
        "vercel",
        "openai-compatible",
        "typesafe",
        "deepgram",
    ):
        src = cfg.api_key_source(vendor)
        status = f"在 ${src} 中找到" if src else "缺失（" + " | ".join(cfg.key_envs.get(vendor, [])) + "）"
        print(f"  {vendor:<18} {status}")
    print("\n本地 OpenAI 兼容服务器：")
    local = asyncio.run(_local_servers(cfg))
    for vendor, status in local:
        print(f"  {vendor:<18} {status}")
    print(f"\n已配置：provider={cfg.provider} decider={cfg.decider} stt={cfg.stt}")
    selection = (None, None) if sys.platform == "win32" else app_selection()
    for line in selected_key_report(cfg, *selection):
        print(line)
    brain_up = _port_open("127.0.0.1", 8765)
    if sys.platform == "win32":
        how = "用 freefall serve 启动"
    else:
        how = "Freefall.app 会自行启动一个；手动启动：freefall serve"
    print("127.0.0.1:8765 上的核心服务：" + ("运行中" if brain_up else f"未运行（{how}）"))
    if args.ping:
        print("\nPing（极小的文本请求，每次花费不到一美分）：")
        specs = args.ping_spec or [s for v, s in DEFAULT_PING_MODELS.items() if cfg.api_key(v)]
        for spec in specs:
            print(f"  {spec:<40} {asyncio.run(_ping(spec, cfg))}")
    point_line, point_fix = pointer_check(cfg)
    print(f"指针通道：{point_line}")
    voice_line, voice_fix = voice_check(cfg)
    print(f"语音（语音转文字）：{voice_line}")
    plan_line, plan_fix = chatgpt_plan_check(cfg)
    print(f"ChatGPT 套餐：{plan_line}")
    keys = {v for v in KEY_ENV_FOR if cfg.api_key(v)}
    up = _local_up(local)
    if "已用 ChatGPT 登录" in plan_line:
        up.add("chatgpt")  # the user's ChatGPT plan is a usable model with no key
    fixes = doctor_fixes(perms, keys, up, cfg, _host_app())
    if point_fix:
        fixes.append(point_fix)
    if voice_fix:
        fixes.append(voice_fix)
    if plan_fix:
        fixes.append(plan_fix)
    for note in doctor_notes(cfg):
        print(f"\n注意：{note}")
    if not fixes:
        print('\n一切正常。试试安全的演练模式：freefall run --text "打开下载文件夹"')
    else:
        print(f"\n待修复（{len(fixes)}）：")
        for i, fix in enumerate(fixes, 1):
            print(f"  {i}. {fix}")
    return 0


# ------------------------------------------------------------------------- run
async def _run_async(args, cfg: Config) -> int:
    from .act.backend import make_input_backend
    from .act.executor import Executor
    from .brain import Brain, BrainConfig, Printer, timing_table
    from .capture.backends import make_backend
    from .capture.capturer import Capturer
    from .capture.displays import cursor_position, pick_display
    from .capture.gate import ChangeGate
    from .capture.ring import FrameRing
    from .clock import SessionClock
    from .decide import get_decider
    from .providers import get_provider
    from .providers._http import aclose_all
    from .safety import KillSwitch, SafetyGate, terminal_confirm
    from .tasks import TaskStore
    from .telemetry import Telemetry

    live = bool(args.live)
    clock = SessionClock()
    out = Printer(clock)
    tele = Telemetry(cfg.runs_dir, clock)
    mode = "LIVE（实时）" if live else "演练模式（不注入任何输入）"
    out(f"freefall {__version__} | 模式={mode} | 会话 {tele.session_id}")

    provider = get_provider(cfg.provider, cfg)
    decider_spec = cfg.decider
    if not _vendor_has_key(cfg, decider_spec):
        out(f"判定器 {decider_spec}：缺少密钥，改用离线 'local' 判定器")
        decider_spec = "local"
    decider = get_decider(decider_spec, cfg)
    out(f"provider={provider.name} decider={getattr(decider, 'name', decider_spec)}")
    tele.event(
        "session",
        version=__version__,
        live=live,
        provider=provider.name,
        decider=decider_spec,
        config={k: v for k, v in cfg.public_dict().items() if k not in {"key_envs", "base_urls"}},
    )

    try:
        display = pick_display(cfg.display)
        backend = make_backend(args.capture_backend, cfg.exclude_bundle_ids)
    except Exception as exc:
        out(f"捕获不可用：{exc}")
        tele.close()
        return 2
    killswitch = KillSwitch()
    exec_backend = make_input_backend(live)
    executor = Executor(exec_backend, clock, killswitch, live=live)
    call_soon = asyncio.get_running_loop().call_soon_threadsafe

    def capture_lost() -> None:
        # Block new input immediately. Release held input on the planner
        # thread even if the model never sends another token.
        killswitch.trigger("屏幕捕获失败")
        call_soon(executor.release_all)

    ring = FrameRing(cfg.ring_size)
    capturer = Capturer(
        backend,
        display,
        clock,
        ring,
        fps=cfg.fps,
        max_edge=cfg.max_edge,
        jpeg_quality=cfg.jpeg_quality,
        gate=ChangeGate(cfg.change_threshold, cfg.heartbeat_s),
        on_capture_lost=capture_lost,
    )
    unit = "px" if sys.platform == "win32" else "pt"
    out(
        f"捕获：{backend.name} 显示器 {display.display_id} {display.width_pt:.0f}x{display.height_pt:.0f} {unit} "
        f"@{display.scale:g}x，<= {cfg.max_edge} px，最高 {cfg.fps:g} fps，变化触发"
    )
    capturer.start()

    gate = SafetyGate(
        decider,
        threshold=cfg.risk_threshold,
        timeout_s=cfg.risk_timeout_s,
        mode=cfg.risk_check,
        confirm=terminal_confirm,
        live=live,
        confirmations=cfg.confirmations and not getattr(args, "no_confirm", False),
        fast_path=cfg.risk_fast_path,
    )
    tasks = TaskStore(Path(cfg.data_dir) / "tasks.sqlite", session=tele.session_id)
    from .act.ax import element_chain

    brain = Brain(
        provider=provider,
        decider=decider,
        ring=ring,
        executor=executor,
        gate=gate,
        clock=clock,
        telemetry=tele,
        tasks=tasks,
        killswitch=killswitch,
        printer=out,
        cursor=cursor_position,
        ax_chain=None if sys.platform == "win32" else element_chain,
        config=BrainConfig(
            max_turns=cfg.max_turns,
            max_seconds=cfg.max_seconds,
            max_tokens=cfg.max_tokens,
            frames_per_turn=cfg.frames_per_turn,
            app_response_timeout_s=cfg.app_response_timeout_s,
            coordinate_space=cfg.coordinate_space,
            language=cfg.stt_language,
            dry_run=not live,
            show_events=not args.quiet,
        ),
    )

    monitor = None
    if not args.no_tap:
        from .act.interrupt import UserInputMonitor

        loop = asyncio.get_running_loop()
        monitor = UserInputMonitor(
            killswitch,
            on_user_input=(lambda kind: loop.call_soon_threadsafe(brain.interrupt, f"user {kind}")) if live else None,
            on_kill=lambda: loop.call_soon_threadsafe(out, "紧急停止：连按两次 Esc，正在停止"),
        ).start()
        brain.user_idle = monitor.idle_for
        if monitor.error:
            out(f"警告：{monitor.error}；连按两次 Esc 与用户输入打断已关闭")
            if live:
                out("没有输入监控，拒绝 --live")
                monitor.stop()
                tasks.close()
                tele.close()
                await aclose_all()
                capturer.stop()
                return 2
        else:
            out(
                "输入监控已开启：1 秒内连按两次 Esc 停止一切"
                + ("；你的输入会暂停 agent" if live else "")
            )

    task_text = args.text
    voice_task = None
    try:
        if args.voice or args.voice_file:
            from .audio.voice import TranscriptionFailed, VoiceDecisionFailed

            try:
                task_text = await _voice_start(args, cfg, decider, brain, out)
            except TranscriptionFailed as exc:
                out(
                    f"语音转文字失败：{exc}；请检查语音转文字服务、其密钥和网络。无事可做"
                )
                return 3
            except VoiceDecisionFailed:
                out(
                    "语音判定失败。语音已转写，但模型无法判断你是否在对 Freefall 说话。"
                    "请检查 --decider 后重试。"
                )
                return 3
            except Exception as exc:
                out(f"语音输入不可用：{exc}")
                return 2
            if task_text is None:
                out("没有对 agent 说的话；无事可做")
                return 1
            voice_task = brain._voice_task  # type: ignore[attr-defined]
        if not task_text:
            out("无事可做：请传 --text 或 --voice/--voice-file")
            return 2
        out(f"任务：{task_text}")
        result = await brain.run(task_text)
    except KeyboardInterrupt:
        killswitch.trigger("Ctrl+C")
        raise
    finally:
        executor.release_all()
        capturer.stop()
        if monitor:
            monitor.stop()
        if voice_task:
            voice_task.cancel()
        await aclose_all()

    if result.status == "unverified":
        out(
            f"结果：{result.turns} 轮、{result.commands} 条命令后仍未验证；"
            f"模型声称：{result.summary}"
        )
        out(f"  原因：{result.error}")
    else:
        out(
            f"结果：{result.status}，共 {result.turns} 轮、{result.commands} 条命令"
            + (f": {result.summary}" if result.summary else "")
            + (f" [{result.error}]" if result.error else "")
        )
    print(
        "\n每步耗时（ms）：obs=观察 net=传输 inf=推理 line=写出该行 "
        "disp=分发 app=App 响应 fb=反馈"
    )
    print(timing_table(result.timings))
    cs = capturer.stats
    print(
        f"\n捕获：抓取 {cs['grabs']} 次，变化门保留 {cs['kept']} 次，上次抓取 {cs['grab_ms']} ms，"
        f"编码 {cs['encode_ms']} ms" + (f"，错误 {cs['errors']} 次（{capturer.last_error}）" if cs["errors"] else "")
    )
    print(f"日志：{tele.path}")
    tele.close()
    tasks.close()
    ok = {"done", "asked", "max_turns"} | ({"unverified"} if not live else set())  # dry-run cannot verify
    return 0 if result.status in ok else 1


async def _voice_start(args, cfg: Config, decider, brain, out):
    """Start the voice pipeline; return the first utterance addressed to us
    (possibly a partial, before the user finished speaking)."""
    from .audio import VoicePipeline, make_stt, mic_chunks, wav_chunks
    from .audio.voice import TranscriptionFailed, VoiceDecisionFailed

    try:
        stt = make_stt(cfg.stt, cfg)
    except ValueError as exc:  # unknown spec, or a local STT URL that is not loopback
        raise SystemExit(f"语音转文字：{exc}") from None
    first: asyncio.Future = asyncio.get_running_loop().create_future()

    def on_intent(text: str) -> None:
        out(f"语音意图：{text!r}")
        brain.task_from_partial = True
        if not first.done():
            first.set_result(text)

    def on_final(text: str) -> None:
        out(f"语音定稿：{text!r}")
        brain.add_utterance(text)

    pipe = VoicePipeline(stt, decider, partial_every_s=cfg.partial_every_s, on_intent=on_intent, on_final=on_final)
    source = wav_chunks(args.voice_file, realtime=True) if args.voice_file else mic_chunks()
    out(f"语音：{'文件 ' + args.voice_file if args.voice_file else '麦克风'} -> VAD -> {stt.name}")

    async def mic_with_feedback():
        # A microphone has no end of file. Report each kind of final failure
        # once while waiting for the first request, then let the user retry.
        warned_stt = warned_decision = False
        async for chunk in source:
            yield chunk
            if first.done():
                continue
            if not warned_stt and pipe.stt_failures:
                out(f"语音转文字失败（{pipe.stt_failures[-1]}）。请检查 --stt。仍在聆听。")
                warned_stt = True
            if not warned_decision and pipe.had_final_decision_failure:
                out(
                    "语音判定失败。Freefall 无法判断你是否在对它说话。"
                    "请检查 --decider。仍在聆听。"
                )
                warned_decision = True

    async def run_pipe() -> None:
        try:
            async with aclosing(source):
                await pipe.run(source if args.voice_file else mic_with_feedback())
        except asyncio.CancelledError:
            first.cancel()
            raise
        except Exception as exc:
            if not first.done():
                first.set_exception(exc)
            elif not first.cancelled():
                out(f"语音输入已停止：{exc}")
        else:
            if not first.done():
                if pipe.stt_failures:
                    # Speech was heard and could not be transcribed: not the
                    # same as silence (public issue #166).
                    n, reasons = len(pipe.stt_failures), ", ".join(dict.fromkeys(pipe.stt_failures))
                    first.set_exception(
                        TranscriptionFailed(
                            f"{stt.name} 无法转写 {n} 段语音（{reasons}）"
                        )
                    )
                elif pipe.had_final_decision_failure:
                    first.set_exception(VoiceDecisionFailed())
                else:
                    first.set_result(None)

    worker = asyncio.create_task(run_pipe())
    brain._voice_task = worker  # type: ignore[attr-defined]
    try:
        return await first
    except asyncio.CancelledError:
        worker.cancel()
        await asyncio.gather(worker, return_exceptions=True)
        raise


def cmd_run(args) -> int:
    cfg = _config_from_args(args)
    if args.voice or args.voice_file:
        from .audio import local_speech

        if local_speech.is_local(cfg.stt) and (why := local_speech.problem(cfg.stt)):
            print(f"错误：{why}", file=sys.stderr)
            return 2
    if args.live:
        if split_spec(cfg.provider)[0] == "fake":
            print(
                f"拒绝 --live：{cfg.provider} 是不看屏幕的脚本模型，"
                "只能演练。--live 请选真实模型。"
            )
            return 2
        if sys.platform == "win32" and args.no_tap:
            print("Windows 实时输入需要 Esc 与用户输入钩子。请去掉 --no-tap。")
            return 2
    # Before the live confirmation and before capture starts.
    if not (args.voice or args.voice_file or (args.text or "").strip()):
        print("无事可做：请传 --text 或 --voice/--voice-file")
        return 2
    if args.live:
        cfg.dry_run = False
        if not args.yes_live:
            print("LIVE 实时模式会移动你的鼠标并在这台电脑上打字。连按两次 Esc 停止。")
            try:
                answer = input("输入 'live' 继续：")
            except EOFError:
                print("已中止：没有可输入确认的终端；可用 --yes-live 跳过")
                return 2
            if answer.strip() != "live":
                print("已中止")
                return 2
    try:
        return asyncio.run(_run_async(args, cfg))
    except KeyboardInterrupt:
        print("\n已停止（Ctrl+C）；已释放按住的键")
        return 130


# ---------------------------------------------------------------------- replay
def cmd_replay(args) -> int:
    from .brain import timing_table
    from .clock import ActionTiming
    from .telemetry import RunRecordError, iter_run

    def emit(text: str, *, file: TextIO = sys.stdout) -> None:
        # Redirected Windows streams may use a code page that can't represent the log.
        try:
            print(text, file=file)
        except UnicodeEncodeError:
            safe = text.encode(file.encoding, errors="backslashreplace").decode(file.encoding)
            print(safe, file=file)

    path = Path(args.run)
    if path.is_dir():
        latest = max(
            (entry for entry in path.glob("*.jsonl") if entry.is_file()),
            key=lambda entry: (entry.stat().st_mtime_ns, entry.name),
            default=None,
        )
        if latest is None:
            emit(f"{path} 中没有运行记录")
            return 1
        path = latest
    events = []
    incomplete = False
    try:
        for event in iter_run(path):
            events.append(event)
    except RunRecordError as exc:
        if not exc.unterminated or not events:
            emit(f"无法回放 {path}：{exc}", file=sys.stderr)
            return 1
        incomplete = True
        emit(
            f"警告：{path}：日志末尾 {exc}；只显示完整记录",
            file=sys.stderr,
        )
    except OSError as exc:
        emit(f"无法回放 {path}：{exc.strerror}", file=sys.stderr)
        return 1
    timings = []
    emit(f"回放 {path}")
    for ev in events:
        kind = ev["type"]
        if kind == "session":
            emit(f"会话：provider={ev.get('provider')} decider={ev.get('decider')} live={ev.get('live')}")
        elif kind == "turn":
            emit(f"[{ev['t']:7.3f}] 第 {ev['turn']} 轮 帧 #{ev['frame_seq']}")
        elif kind == "turn_done":
            for line in (ev.get("text") or "").splitlines():
                if line.strip():
                    emit(f"           | {line}")
        elif kind == "timing":
            fields = {k: ev.get(k) for k in ActionTiming.__dataclass_fields__}
            timings.append(ActionTiming(**fields))
        elif kind == "run_done":
            emit(f"[{ev['t']:7.3f}] {ev['status']}: {ev.get('summary', '')}")
    if timings:
        emit("\n" + timing_table(timings))
    return 1 if incomplete else 0


# ----------------------------------------------------------------------- bench
def cmd_bench(args) -> int:
    if args.target == "live" and sys.platform == "win32":
        print("bench live 需要 macOS App", file=sys.stderr)
        return 2
    if args.target == "live":
        from .bench_live import bench_live

        cfg = _config_from_args(args)
        try:
            return asyncio.run(bench_live(args, cfg))
        except KeyboardInterrupt:
            return 130
    from .capture.backends import make_backend
    from .capture.displays import pick_display
    from .capture.gate import encode_jpeg

    cfg = _config_from_args(args)
    try:
        display = pick_display(cfg.display)
        backend = make_backend(args.capture_backend, cfg.exclude_bundle_ids)
    except Exception as exc:
        print(f"捕获不可用：{exc}", file=sys.stderr)
        return 2
    grabs, encs, sizes = [], [], []
    for _ in range(args.n):
        t0 = time.perf_counter()
        img = backend.grab(display, cfg.max_edge)
        t1 = time.perf_counter()
        jpeg = encode_jpeg(img, cfg.jpeg_quality)
        t2 = time.perf_counter()
        grabs.append((t1 - t0) * 1000)
        encs.append((t2 - t1) * 1000)
        sizes.append(len(jpeg))
    med = lambda xs: sorted(xs)[len(xs) // 2]  # noqa: E731
    print(
        f"捕获 {backend.name}：{img.width}x{img.height}，抓取中位数 {med(grabs):.1f} ms，"
        f"jpeg q{cfg.jpeg_quality} 中位数 {med(encs):.1f} ms，{med(sizes) // 1024} KB"
    )
    if args.provider:
        for _ in range(args.provider_n):
            print(f"{args.provider}: {asyncio.run(_ping(args.provider, cfg))}")
    return 0


# ---------------------------------------------------------------------- models
def cmd_models(args) -> int:
    """Public model list of OpenRouter or Vercel AI Gateway, no key sent."""
    from . import catalog

    cfg = _config_from_args(args)
    try:
        cat = catalog.load(args.catalog_vendor, cfg, refresh=args.refresh)
    except (catalog.CatalogError, ValueError) as exc:
        print(f"错误：{exc}", file=sys.stderr)
        return 1
    models = cat.filtered(vision=args.vision, tools=args.tools)
    if args.json:
        print(json.dumps(catalog.to_json(cat, models), indent=1))
        return 0
    wants = "且".join(w for w, on in (("支持图像", args.vision), ("支持工具调用", args.tools)) if on)
    print(
        f"{cat.vendor} 模型{wants}：{len(models)} / {len(cat.models)} "
        f"（目录日期 {cat.date}，{cat.source}）"
    )
    for m in models:
        mark = "  已用 Freefall 测试" if m.tested else ""
        caps = ",".join(c for c, on in (("图像", m.vision), ("工具", m.tools)) if on) or "-"
        print(f"  {cat.vendor}:{m.id:<48} {caps:<13}{mark}")
    if not args.vision or not args.tools:
        print(f"Freefall 两者都需要：freefall models --provider {cat.vendor} --vision --tools")
    return 0


# ------------------------------------------------------------------------ main
STT_LANGUAGE_HELP = (
    "口语语言的 ISO 639-1 代码（es、fr、de、pt-BR、ar、hi、zh、ja、ko、ru ...）"
    "或 auto（默认）：传给语音转文字，并在规划器提示词中指明"
)


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="freefall",
        description="面向 macOS 与 Windows 的语音+屏幕电脑操作 agent",
    )
    p.add_argument("--version", action="version", version=f"freefall {__version__}")
    sub = p.add_subparsers(dest="cmd", required=True)

    def common(sp):
        sp.add_argument("--config", help="TOML 配置文件路径")
        sp.add_argument(
            "--key-env",
            action="append",
            metavar="VENDOR=ENV",
            help="从环境变量 ENV 读取 VENDOR 的密钥（如 anthropic=MY_CLAUDE_KEY）",
        )
        sp.add_argument("--display", type=int, help="0 = 光标所在显示器（默认），N = 第 N 个显示器")
        sp.add_argument(
            "--exclude-app", action="append", metavar="BUNDLE_ID", help="捕获时隐藏某个 App（仅 macOS）"
        )
        sp.add_argument("--capture-backend", default="auto", choices=["auto", "sck", "mss"])

    r = sub.add_parser("run", help="运行 agent 循环")
    common(r)
    r.add_argument("--provider", help="vendor:model，如 openrouter:google/gemini-3.1-flash-lite")
    r.add_argument("--decider", help="local | openai:gpt-6-luna | structured:<provider> | jev")
    r.add_argument("--text", help="任务文本")
    r.add_argument("--voice", action="store_true", help="监听麦克风")
    r.add_argument("--voice-file", help="用 16 位 WAV 文件代替麦克风")
    r.add_argument(
        "--stt",
        help="语音转文字规格，如 openai:gpt-4o-mini-transcribe、deepseek:asr、parakeet:v3，或 "
        "whisper-local 把音频留在这台 Mac 上（设置见 README 的 Voice that stays on your Mac 一节）",
    )
    r.add_argument("--stt-language", metavar="CODE", help=STT_LANGUAGE_HELP)
    mode = r.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", action="store_true", default=True, help="只打印命令，不注入输入（默认）")
    mode.add_argument("--live", action="store_true", help="注入真实输入")
    r.add_argument("--yes-live", action="store_true", help="跳过实时模式的交互确认")
    r.add_argument("--max-turns", type=int)
    r.add_argument("--fps", type=float)
    r.add_argument("--runs-dir")
    r.add_argument("--no-tap", action="store_true", help="禁用输入监控（Windows 上只能演练）")
    r.add_argument(
        "--no-confirm", action="store_true", help="发送、删除、付款或输入凭据前从不询问"
    )
    r.add_argument("--quiet", action="store_true", help="隐藏映射后的系统事件")
    r.set_defaults(func=cmd_run)

    d = sub.add_parser("doctor", help="检查权限、密钥与供应商")
    common(d)
    d.add_argument("--ping", action="store_true", help="给每个有密钥的供应商发一个极小请求")
    d.add_argument("--ping-spec", action="append", help="要 ping 的供应商规格（可重复）")
    d.add_argument("--stt", help="检查这个语音转文字规格，而非已配置的那个（如 whisper-local）")
    d.add_argument("--stt-language", metavar="CODE", help=STT_LANGUAGE_HELP)
    d.set_defaults(func=cmd_doctor)

    m = sub.add_parser("models", help="列出供应商的公开模型（OpenRouter、Vercel AI Gateway）；不发送密钥")
    m.add_argument("--config", help="TOML 配置文件路径")
    m.add_argument("--provider", dest="catalog_vendor", required=True, choices=["openrouter", "vercel"])
    m.add_argument("--vision", action="store_true", help="只列支持图像的模型")
    m.add_argument("--tools", action="store_true", help="只列支持工具调用的模型")
    m.add_argument("--json", action="store_true", help="机器可读输出（供 App 的模型选择器用）")
    m.add_argument("--refresh", action="store_true", help="立即抓取，不用缓存（24 小时）")
    m.set_defaults(func=cmd_models)

    rp = sub.add_parser("replay", help="打印一次记录的运行（JSONL）及其耗时表")
    rp.add_argument("run", nargs="?", default="runs", help="运行文件或 runs/ 目录（取最新）")
    rp.set_defaults(func=cmd_replay)

    b = sub.add_parser("bench", help="测量捕获与供应商延迟，或 Live 模式与规划器对比（bench live）")
    common(b)
    b.add_argument("target", nargs="?", default="capture", choices=["capture", "live"])
    b.add_argument("-n", type=int, default=10)
    b.add_argument("--provider", help="同时 ping 这个供应商")
    b.add_argument("--provider-n", type=int, default=3)
    lb = b.add_argument_group("bench live（FixtureApp、后台模式、脚本 WAV 请求）")
    lb.add_argument("--runs", type=int, default=10)
    lb.add_argument("--modes", default="live,planner", help="逗号列表：live、planner")
    lb.add_argument(
        "--clients",
        default="headless",
        help="逗号列表：headless、overlay（带 App 悬浮层的客户端）",
    )
    lb.add_argument("--live-provider", default="gemini-live:gemini-4-live")
    lb.add_argument(
        "--planner", default="gemini-computer-use:gemini-3.5-flash-lite", help="规划器循环的供应商"
    )
    lb.add_argument("--decider", help="安全门与检查用的判定器（默认取配置）")
    lb.add_argument("--stt", help="规划器路径的语音转文字")
    lb.add_argument("--freefall", help="原生客户端路径（默认 app/build/freefall-client）")
    lb.add_argument("--fixture", help="FixtureApp.app 路径（默认 app/build/FixtureApp.app）")
    lb.add_argument("--wav", help="请求 WAV（16 位单声道）；默认用 `say` 生成")
    lb.add_argument("--timeout", type=float, default=40.0, help="每次运行的秒数")
    lb.add_argument("--pause", type=float, default=2.0, help="两次运行之间的秒数")
    lb.add_argument("--out-dir", help="日志与 results.json（默认：临时目录）")
    lb.add_argument("--json", help="同时把 results.json 复制到这里")
    b.set_defaults(func=cmd_bench)
    serve = sub.add_parser("serve", help="监听 v1 App 会话")
    serve.add_argument("--host", default="127.0.0.1")
    serve.add_argument("--port", type=int, default=8765)
    for key in ("provider", "decider", "stt", "config"):
        serve.add_argument("--" + key)
    serve.add_argument("--stt-language", metavar="CODE", help=STT_LANGUAGE_HELP)
    serve.add_argument("--runs-dir", help="把每个 App 会话的 JSONL 耗时日志写到这里（仅本地）")
    serve.add_argument("--pointer", help="`point` 行的指针通道：dexter 或 dexter:ws://host:port/ws")
    serve.set_defaults(func=cmd_serve)
    speech = sub.add_parser("speech-model", help="设备端语音转文字：下载、检查或删除模型")
    speech.add_argument("action", choices=["install", "status", "remove"])
    speech.add_argument(
        "model",
        nargs="?",
        default="parakeet:v3",
        choices=["parakeet:v3", "canary:180m-flash", "whisper:small", "whisper:turbo"],
    )
    speech.set_defaults(func=cmd_speech_model)
    mcp = sub.add_parser("mcp", help="通过 stdio 或 HTTP 暴露本地核心服务工具")
    mcp.add_argument("--http", metavar="127.0.0.1:8766")
    mcp.set_defaults(func=cmd_mcp)
    from .update import add_parser as add_update_parser

    add_update_parser(sub)  # freefall update check|download (design: src/freefall/update.py)

    notes = sub.add_parser("notes", help="按 App 的备注：模型只在某一个 App 里遵循的指示")
    notes.add_argument("--config", help="TOML 配置文件路径")
    notes.add_argument("--json", action="store_true", help="输出一个 JSON 对象（Freefall.app 读取）")
    nsub = notes.add_subparsers(dest="notes_cmd")
    nsub.add_parser("list", help="显示每个 App 的备注（默认）")
    na = nsub.add_parser("add", help='给某个 App 加备注：freefall notes add Mail "邮件末尾署 Best, Sam"')
    na.add_argument("app")
    na.add_argument("text")
    nr = nsub.add_parser("remove", help="删除某个 App 的全部备注")
    nr.add_argument("app")
    nsub.add_parser("clear", help="删除所有 App 的全部备注")
    notes.set_defaults(func=cmd_notes)
    return p


def _running_apps() -> list[tuple[str, str]]:
    """(bundle file name, name macOS shows) for each running app; empty off
    macOS or without AppKit."""
    if sys.platform != "darwin":
        return []
    try:
        from AppKit import NSWorkspace
    except Exception:
        return []
    out = []
    for running in NSWorkspace.sharedWorkspace().runningApplications():
        shown, url = running.localizedName(), running.bundleURL()
        if shown and url is not None:
            out.append((str(url.lastPathComponent()), str(shown)))
    return out


def cmd_notes(args) -> int:
    from .app_notes import MAX_APPS, MAX_CHARS, MAX_LINES, AppNotes, AppNotesError, shown_name_hint

    try:
        cfg = _config_from_args(args)
    except ConfigError as exc:
        if not getattr(args, "json", False):
            raise
        # Freefall.app shows this line in Settings instead of a silent failure.
        message = f"核心服务的配置文件有误，修复前无法读取或修改备注：{exc}"
        print(json.dumps({"ok": False, "error": message, "app": None, "apps": {}, "enabled": True}))
        return 2
    store = AppNotes.in_data_dir(cfg.data_dir)
    if getattr(args, "json", False):
        return _notes_json(args, cfg, store)
    try:
        match args.notes_cmd or "list":
            case "add":
                app, lines = store.add(args.app, args.text)
                print(f"{app}：{len(lines)} / {MAX_LINES} 条备注")
                if shown := shown_name_hint(app, _running_apps()):
                    print(
                        f'注意：macOS 在此把这个 App 显示为 "{shown}"，备注按该名称匹配，'
                        f'所以这些备注不会生效。请改加到它名下：freefall notes add "{shown}" "..."',
                        file=sys.stderr,
                    )
            case "remove":
                app = store.remove(args.app)
                if app is None:
                    print(f"{args.app.strip()} 没有备注")
                    return 1
                print(f"已删除 {app} 的备注")
            case "clear":
                store.clear()
                print("已删除全部 App 备注")
            case _:
                notes = store.all()
                if not notes:
                    print('还没有 App 备注：freefall notes add <App> "<备注>"')
                for app, lines in notes.items():
                    print(f"{app}:")
                    for line in lines:
                        print(f"  - {line}")
                print(
                    f"（最多 {MAX_APPS} 个 App，每个 {MAX_LINES} 条备注，每条 {MAX_CHARS} 个字符；"
                    f"存储于 {store.path}）"
                )
                if not cfg.app_notes:
                    print("注意：配置中 app_notes 已关闭，这些备注不会发给模型")
    except AppNotesError as exc:
        print(f"错误：{exc}", file=sys.stderr)
        return 2
    return 0


def _notes_json(args, cfg, store) -> int:
    """One JSON object for Freefall.app (Settings > Privacy): the outcome, the
    app name the notes are stored under, every app's notes, and whether notes
    are sent at all. Exit 0 when the action worked. ASCII only (\\u escapes,
    which Swift decodes): the output survives any locale's stdout encoding."""
    from .app_notes import AppNotesError

    out = {"ok": True, "error": None, "app": None, "apps": {}, "enabled": bool(cfg.app_notes)}
    try:
        match args.notes_cmd or "list":
            case "add":
                out["app"], _ = store.add(args.app, args.text)
            case "remove":
                out["app"] = store.remove(args.app)
                if out["app"] is None:
                    out.update(ok=False, error=f"{args.app.strip()} 没有备注")
            case "clear":
                store.clear()
    except AppNotesError as exc:
        out.update(ok=False, error=str(exc))
    try:
        out["apps"] = store.all()  # what is stored now, also after a refused change
    except AppNotesError as exc:
        out.update(ok=False, error=out["error"] or str(exc))
    print(json.dumps(out, ensure_ascii=True))
    return 0 if out["ok"] else 1


def serve_notes(cfg: Config) -> list[str]:
    """Adjust cfg for an unattended brain and say what changed, in plain words."""
    notes = []
    if not _vendor_has_key(cfg, cfg.decider):
        notes.append(f"安全检查器 {cfg.decider} 没有密钥，改用离线 'local' 检查器")
        cfg.decider = "local"
    if (
        not _vendor_has_key(cfg, cfg.stt)
        and _key_vendor(cfg.provider) == "deepseek"
        and _vendor_has_key(cfg, cfg.provider)
    ):
        # Only when DeepSeek is the planner: it already gets the screen, so
        # voice never goes to a company the app did not name.
        notes.append(f"语音转文字 {cfg.stt} 没有密钥，改用 deepseek:asr")
        cfg.stt = "deepseek:asr"
    from_app = os.environ.get(APP_KEYS_ENV)
    key_vendor = _key_vendor(cfg.provider)
    if not _vendor_has_key(cfg, cfg.provider):
        env = KEY_ENV_FOR.get(key_vendor or "", f"{key_vendor} 密钥")
        if from_app is not None:
            notes.append(
                f"模型 {cfg.provider} 需要 {env}，但 Freefall.app 中未保存：任务会失败，"
                "直到你在设置 > 模型中粘贴它或改选其他模型"
            )
        else:
            notes.append(
                f"模型 {cfg.provider} 需要 {env}，但尚未设置：任务会失败，直到你在启动此核心服务前 export "
                f"{env}=... 或改选其他模型。Freefall.app 中保存的密钥"
                "只会传给 App 启动的核心服务"
            )
    elif key_vendor is not None:
        src = cfg.api_key_source(key_vendor)
        supplied = set(filter(None, (from_app or "").split(",")))
        where = "来自 Freefall.app（钥匙串）" if src in supplied else "来自此环境"
        notes.append(f"模型 {cfg.provider} 使用 {src}，{where}")
    from .audio.stt import LOCAL_VENDOR, LocalURLError, language_name, loopback_url

    if split_spec(cfg.stt)[0] == LOCAL_VENDOR:
        try:
            notes.append(
                f"语音转文字 {cfg.stt} 位于 {loopback_url(cfg.base_url_unchecked(LOCAL_VENDOR))}："
                "音频留在这台 Mac 上"
            )
        except LocalURLError as exc:
            notes.append(f"语音转文字 {cfg.stt} 被拒绝：{exc}")
    if cfg.stt_language:
        notes.append(f"口语语言：{language_name(cfg.stt_language)}（{cfg.stt_language}）")
    return notes


def interpreter_line(executable: str | None = None, prefix: str | None = None, base_prefix: str | None = None) -> str:
    """One startup line naming the Python that runs this brain, so a log shows
    whether the app used its bundled runtime, a venv, or another Python."""
    import platform

    exe = executable or sys.executable
    prefix = prefix or sys.prefix
    base_prefix = base_prefix or sys.base_prefix
    p = Path(prefix)
    if p.name == "python" and p.parent.name == "brain" and (p.parent / "manifest.json").exists():
        origin = "Freefall.app 内置"
    elif prefix != base_prefix:
        origin = f"venv {prefix}"
    else:
        origin = "非内置"
    return f"brain python: {exe} (Python {platform.python_version()}, {origin})"


def exit_with_app(stdin=None) -> None:
    """Freefall.app keeps our stdin open; when the app goes away (even a crash
    or force quit) stdin closes and the brain it started exits with it, so a
    stale brain with old keys never outlives the app."""
    import signal
    import threading

    stream = stdin or sys.stdin.buffer

    def watch():
        try:
            while stream.read(4096):
                pass
        except (OSError, ValueError):
            pass
        os.kill(os.getpid(), signal.SIGTERM)

    threading.Thread(target=watch, name="exit-with-app", daemon=True).start()


def cmd_serve(args):
    from .server import serve

    cfg = _config_from_args(args)
    if getattr(args, "runs_dir", None):
        cfg.log_sessions = True
    print(interpreter_line(), flush=True)
    for note in serve_notes(cfg):
        print(f"note: {note}", flush=True)
    if os.environ.get("FREEFALL_EXIT_WITH_APP") == "1":
        exit_with_app()
    from .audio import local_speech

    if local_speech.is_local(cfg.stt):
        if why := local_speech.problem(cfg.stt):
            print(f"note: 按键说话暂时还不能用。{why}", flush=True)
        local_speech.preload(cfg.stt)
    if cfg.pointer and cfg.pointer.strip().lower() not in ("off", "none"):
        from .point import PointerError, pointer_url

        try:
            print(
                f"指针通道：{cfg.pointer} 位于 {pointer_url(cfg.pointer, cfg)} "
                "（仅带目标 App 的客户端使用）",
                flush=True,
            )
        except PointerError as exc:
            print(f"错误：{exc}", file=sys.stderr)
            return 2
    print(
        f"brain listening on ws://{args.host}:{args.port}/v1/session (provider={cfg.provider} decider={cfg.decider})",
        flush=True,
    )
    try:
        asyncio.run(serve(args.host, args.port, cfg))
    except OSError as exc:
        # 48 on macOS, 98 on Linux; Windows sockets report WSAEADDRINUSE (10048).
        if exc.errno in (errno.EADDRINUSE, getattr(errno, "WSAEADDRINUSE", None)):
            check = f"netstat -ano | findstr :{args.port}" if sys.platform == "win32" else f"lsof -i :{args.port}"
            print(
                f"错误：端口 {args.port} 已被占用。可能已有另一个核心服务在运行"
                f"（可用 {check} 检查），或传 --port。",
                file=sys.stderr,
            )
            return 2
        raise
    except KeyboardInterrupt:
        return 0


def cmd_speech_model(args):
    """Short lines Freefall.app reads. status: "unavailable" (wrong Python), or
    "needs-runtime" if the local-stt extra is missing, then "<spec>
    ready|missing" per model. install: "progress 0.42" lines, then "ready"
    or "error <why>". The local-stt extra ships with the brain; nothing here
    installs Python packages."""
    import signal
    import threading

    from .audio import local_speech

    if args.action == "remove":
        try:
            local_speech.remove(args.model)
        except local_speech.LocalSpeechError as exc:
            print(f"error {exc}", flush=True)
            return 1
        print("missing", flush=True)
        return 0
    runtime = local_speech.runtime_available()
    if args.action == "status":
        if not local_speech.python_supported():
            print("unavailable", flush=True)
            print(local_speech.UNSUPPORTED, file=sys.stderr)
            return 0
        if not runtime:
            print("needs-runtime", flush=True)
        for spec in local_speech.MODELS:
            print(spec, "ready" if runtime and local_speech.installed(spec) else "missing", flush=True)
        return 0
    # Cancel in the app is a SIGTERM: exit through the cleanup, which deletes
    # the partial file.
    if threading.current_thread() is threading.main_thread():
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    shown = -1

    def progress(p):
        nonlocal shown
        if int(p * 100) > shown:
            shown = int(p * 100)
            print(f"progress {p:.2f}", flush=True)

    try:
        if not local_speech.python_supported():
            raise local_speech.LocalSpeechError(local_speech.UNSUPPORTED)
        if not runtime:
            raise local_speech.LocalSpeechError(local_speech.NO_RUNTIME)
        local_speech.install(args.model, progress)
    except local_speech.LocalSpeechError as exc:
        print(f"error {exc}", flush=True)
        return 1
    print("ready", flush=True)
    return 0


def cmd_mcp(args):
    from .mcp import run

    run(args.http)


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        return int(args.func(args) or 0)
    except ConfigError as exc:
        print(f"错误：{exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
