"""Built-in updates: find, fetch and prove a newer Freefall release.

Nothing here runs on its own. The app (or `freefall update ...`) calls it only
after the user asked: "Check for Updates..." or the opt-in daily check.

What a check sends: one GET to the GitHub releases API with two headers,
`Accept` and `User-Agent: Freefall-update-check`. No cookies, no auth, no
body, no machine or user id. A download adds GETs for the signed manifest,
its signature and the installer, all from the same public release.

What makes an update trusted:
1. The release's `freefall-update.json` is signed with Ed25519 by a key
   that is NOT stored on GitHub, and verifies against a public key shipped
   in this build (`update_keys.json`). A hijacked release account alone
   cannot ship an update. No key in this build: no verified updates.
2. The manifest's version is strictly newer than the running one (never a
   downgrade) and its tag matches the release.
3. The installer's size is a hard cap while streaming, and its SHA-256 must
   match the manifest before the file is kept.
4. Every request and every redirect goes over HTTPS to a GitHub host only.

Shared by the Mac app and later the Windows and Linux clients.
"""

from __future__ import annotations

import base64
import binascii
import hashlib
import http.client
import ipaddress
import json
import os
import re
import ssl
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable
from urllib.parse import urljoin, urlsplit

# The public repo the releases come from. scripts/export_public.py rewrites
# it to the repo named by --repo-url.
FEED_REPO = "walidboulanouar/freefall"
USER_AGENT = "Freefall-update-check"
TIMEOUT = 10.0  # seconds per connect and per read
MANIFEST_NAME = "freefall-update.json"
SIGNATURE_NAME = MANIFEST_NAME + ".sig"
MAX_API_BYTES = 4 * 1024 * 1024
MAX_MANIFEST_BYTES = 64 * 1024
MAX_SIGNATURE_BYTES = 4 * 1024
MAX_ASSET_BYTES = 2 * 1024 * 1024 * 1024  # a manifest asking for more is refused
MAX_REDIRECTS = 5
GITHUB_HOSTS = frozenset(
    {"github.com", "api.github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com"}
)
PLATFORMS = ("macos-arm64", "windows-x64", "linux-x86_64")
KEYS_FILE = Path(__file__).with_name("update_keys.json")

# End to end tests only (app/scripts/e2e_update.sh): a fake GitHub on this
# machine. Honoured only for a loopback address, and only then is a test key
# file read; the real feed always uses the keys shipped in this build.
TEST_FEED_ENV = "FREEFALL_UPDATE_TEST_FEED"
TEST_KEYS_ENV = "FREEFALL_UPDATE_TEST_KEYS"

SEMVER = re.compile(r"(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})")
TAG = re.compile(r"v" + SEMVER.pattern)
ASSET_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}")
SHA256_HEX = re.compile(r"[0-9a-f]{64}")
TOP_KEYS = {"schema", "version", "tag", "published", "notes_url", "assets"}
ASSET_KEYS = {
    "macos-arm64": {"name", "sha256", "size", "team_id"},
    "windows-x64": {"name", "sha256", "size", "publisher"},
    "linux-x86_64": {"name", "sha256", "size"},
}


class UpdateError(Exception):
    """A refusal or failure, in plain words for the user."""


# ------------------------------------------------------------------ the feed
@dataclass(frozen=True)
class Feed:
    """Where releases are listed and downloaded, and which hosts may answer."""

    repo: str = FEED_REPO
    api_base: str = "https://api.github.com"
    download_base: str = "https://github.com"
    allowed: frozenset = GITHUB_HOSTS
    scheme: str = "https"
    keys_file: Path | None = None  # None = the keys shipped in this build

    @property
    def releases_api(self) -> str:
        return f"{self.api_base}/repos/{self.repo}/releases?per_page=20"

    @property
    def releases_page(self) -> str:
        return f"{self.download_base}/{self.repo}/releases"

    def asset_url(self, tag: str, name: str) -> str:
        return f"{self.download_base}/{self.repo}/releases/download/{tag}/{name}"

    def check_url(self, url: str) -> None:
        parts = urlsplit(url)
        host = (parts.hostname or "").lower()
        netloc = host if parts.port is None else f"{host}:{parts.port}"
        if parts.scheme != self.scheme or netloc not in self.allowed or parts.username or parts.password:
            raise UpdateError(
                f"已拒绝从 {parts.scheme}://{netloc or '?'} 下载：更新只能通过 HTTPS 来自 GitHub。"
            )

    @classmethod
    def loopback(cls, base: str, keys_file: Path | None = None, repo: str = FEED_REPO) -> "Feed":
        """A fake GitHub on this machine (tests). Refuses any other address."""
        parts = urlsplit(base.rstrip("/"))
        host = (parts.hostname or "").lower()
        try:
            loop = host == "localhost" or ipaddress.ip_address(host).is_loopback
        except ValueError:
            loop = False
        if parts.scheme != "http" or not loop or parts.port is None:
            raise UpdateError(f"{TEST_FEED_ENV} 必须是 http://127.0.0.1:PORT 形式，收到的是 {base!r}")
        netloc = f"{host}:{parts.port}"
        root = f"http://{netloc}"
        return cls(
            repo=repo,
            api_base=root + "/api",
            download_base=root,
            allowed=frozenset({netloc}),
            scheme="http",
            keys_file=keys_file,
        )


def default_feed(environ: dict | None = None) -> Feed:
    env = os.environ if environ is None else environ
    test = env.get(TEST_FEED_ENV)
    if not test:
        return Feed()
    keys = env.get(TEST_KEYS_ENV)
    print(f"note: 更新源是本地测试源 {test}", file=sys.stderr)
    return Feed.loopback(test, keys_file=Path(keys) if keys else None)


# --------------------------------------------------------------------- HTTP
def _tls_context() -> ssl.SSLContext:
    try:
        import certifi

        return ssl.create_default_context(cafile=certifi.where())
    except ImportError:  # pragma: no cover - certifi is a pinned dependency
        return ssl.create_default_context()


def _open(feed: Feed, url: str, accept: str, timeout: float):
    """GET `url`, following redirects only to allowed hosts. Returns (conn, response)."""
    for _ in range(MAX_REDIRECTS + 1):
        feed.check_url(url)
        parts = urlsplit(url)
        if parts.scheme == "https":
            conn = http.client.HTTPSConnection(parts.hostname, parts.port, timeout=timeout, context=_tls_context())
        else:
            conn = http.client.HTTPConnection(parts.hostname, parts.port, timeout=timeout)
        path = parts.path or "/"
        if parts.query:
            path += "?" + parts.query
        try:
            # Exactly two headers of our own: no cookies, no auth, no body.
            conn.putrequest("GET", path, skip_accept_encoding=True)
            conn.putheader("Accept", accept)
            conn.putheader("User-Agent", USER_AGENT)
            conn.endheaders()
            resp = conn.getresponse()
        except (OSError, http.client.HTTPException) as exc:
            conn.close()
            raise UpdateError(_network_words(exc)) from None
        if resp.status in (301, 302, 303, 307, 308):
            location = resp.getheader("Location")
            conn.close()
            if not location:
                raise UpdateError("GitHub 发来了一个没有目标地址的重定向。")
            url = urljoin(url, location)
            continue
        if resp.status != 200:
            conn.close()
            if resp.status == 404:
                raise UpdateError("在 GitHub 上找不到该发布版或其某个文件。")
            if resp.status in (403, 429):
                raise UpdateError("GitHub 目前正在限制请求。请一小时后再试。")
            raise UpdateError(f"GitHub 返回 {resp.status}。请稍后再试。")
        return conn, resp
    raise UpdateError("GitHub 重定向次数过多。")


def _network_words(exc: BaseException) -> str:
    if isinstance(exc, TimeoutError) or "timed out" in str(exc):
        return "GitHub 在 10 秒内没有响应。请检查网络连接后重试。"
    if isinstance(exc, ssl.SSLError):
        return "与 GitHub 的安全连接失败，因此没有下载任何内容。"
    return "无法连接 GitHub。请检查网络连接后重试。"


def fetch(feed: Feed, url: str, cap: int, accept: str = "application/octet-stream", timeout: float = TIMEOUT) -> bytes:
    conn, resp = _open(feed, url, accept, timeout)
    try:
        out = bytearray()
        while True:
            try:
                chunk = resp.read(65536)
            except (OSError, http.client.HTTPException) as exc:
                raise UpdateError(_network_words(exc)) from None
            if not chunk:
                return bytes(out)
            out += chunk
            if len(out) > cap:
                raise UpdateError("GitHub 上的某个文件超过允许大小，已拒绝。")
    finally:
        conn.close()


# ---------------------------------------------------------------- versions
def parse_version(text: str) -> tuple[int, int, int]:
    m = SEMVER.fullmatch(text.strip())
    if not m:
        raise UpdateError(f"{text!r} 不是 1.2.3 这样的版本号。")
    return tuple(int(g) for g in m.groups())  # type: ignore[return-value]


def tag_version(tag: str) -> tuple[int, int, int] | None:
    m = TAG.fullmatch(tag or "")
    return tuple(int(g) for g in m.groups()) if m else None  # type: ignore[return-value]


def platform_id(system: str | None = None, machine: str | None = None) -> str:
    import platform

    system = (system or platform.system()).lower()
    machine = (machine or platform.machine()).lower()
    if system == "darwin" and machine in ("arm64", "aarch64"):
        return "macos-arm64"
    if system == "windows" and machine in ("amd64", "x86_64"):
        return "windows-x64"
    if system == "linux" and machine in ("x86_64", "amd64"):
        return "linux-x86_64"
    return f"{system}-{machine}"


# -------------------------------------------------------------------- keys
def load_keys(path: Path | None = None) -> list[bytes]:
    """Raw 32-byte Ed25519 public keys. Missing file or empty list: none.

    Format: {"schema": 1, "keys": [{"id": "2026-12", "ed25519": "<base64>"}]}"""
    path = path or KEYS_FILE
    try:
        data = json.loads(path.read_text())
    except FileNotFoundError:
        return []
    except (OSError, ValueError):
        raise UpdateError("此构建的更新密钥文件已损坏，无法验证任何更新。") from None
    entries = data.get("keys") if isinstance(data, dict) else None
    if not isinstance(entries, list):
        raise UpdateError("此构建的更新密钥文件已损坏，无法验证任何更新。")
    keys = []
    for e in entries:
        raw = e.get("ed25519") if isinstance(e, dict) else None
        try:
            key = base64.b64decode(raw or "", validate=True)
        except (binascii.Error, ValueError):
            key = b""
        if len(key) != 32:
            raise UpdateError("此构建的更新密钥文件中有不是 Ed25519 公钥的密钥。")
        keys.append(key)
    return keys


def verify_signature(manifest: bytes, signature_b64: bytes, keys: list[bytes]) -> None:
    from cryptography.exceptions import InvalidSignature
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

    if not keys:
        raise UpdateError("此构建没有更新密钥，无法验证任何更新。")
    try:
        sig = base64.b64decode(b"".join(signature_b64.split()), validate=True)
    except (binascii.Error, ValueError):
        raise UpdateError("更新的签名无法读取，已拒绝该更新。") from None
    if len(sig) != 64:
        raise UpdateError("更新的签名无法读取，已拒绝该更新。")
    for key in keys:
        try:
            Ed25519PublicKey.from_public_bytes(key).verify(sig, manifest)
            return
        except InvalidSignature:
            continue
    raise UpdateError("该更新不是用 Freefall 的更新密钥签名的，已拒绝。")


# ---------------------------------------------------------------- manifest
@dataclass
class Asset:
    platform: str
    name: str
    sha256: str
    size: int
    team_id: str | None = None
    publisher: str | None = None


@dataclass
class Manifest:
    version: str
    tag: str
    published: str
    notes_url: str
    assets: dict[str, Asset] = field(default_factory=dict)


def parse_manifest(raw: bytes) -> Manifest:
    """Schema 1 exactly (shared with the release workflow). Anything else is refused."""
    bad = "更新清单无效，已拒绝该更新"
    try:
        data = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        raise UpdateError(f"{bad}（不是 JSON）。") from None
    if not isinstance(data, dict) or set(data) != TOP_KEYS:
        raise UpdateError(f"{bad}（字段不符合预期）。")
    if data["schema"] != 1 or isinstance(data["schema"], bool):
        raise UpdateError(f"{bad}（schema {data['schema']!r}，此构建读取 1）。")
    version, tag = data["version"], data["tag"]
    if not isinstance(version, str) or not SEMVER.fullmatch(version) or tag != f"v{version}":
        raise UpdateError(f"{bad}（版本 {version!r}，标签 {tag!r}）。")
    for k in ("published", "notes_url"):
        if not isinstance(data[k], str):
            raise UpdateError(f"{bad} ({k}).")
    if not isinstance(data["assets"], dict):
        raise UpdateError(f"{bad}（assets）。")
    assets = {}
    for plat, a in data["assets"].items():
        if plat not in ASSET_KEYS or not isinstance(a, dict) or set(a) != ASSET_KEYS[plat]:
            raise UpdateError(f"{bad}（asset {plat!r}）。")
        name, digest, size = a["name"], a["sha256"], a["size"]
        if not isinstance(name, str) or not ASSET_NAME.fullmatch(name) or ".." in name:
            raise UpdateError(f"{bad}（asset 名称 {name!r}）。")
        if not isinstance(digest, str) or not SHA256_HEX.fullmatch(digest):
            raise UpdateError(f"{bad}（{name} 的 sha256）。")
        if not isinstance(size, int) or isinstance(size, bool) or not 0 < size <= MAX_ASSET_BYTES:
            raise UpdateError(f"{bad}（{name} 的大小）。")
        extra = {k: a[k] for k in ("team_id", "publisher") if k in a}
        for k, v in extra.items():
            if v is not None and not (isinstance(v, str) and 0 < len(v) <= 200):
                raise UpdateError(f"{bad}（{name} 的 {k}）。")
        if extra.get("team_id") is not None and not re.fullmatch(r"[A-Z0-9]{10}", extra["team_id"]):
            raise UpdateError(f"{bad}（{name} 的 team_id）。")
        assets[plat] = Asset(plat, name, digest, size, **extra)
    return Manifest(version, tag, data["published"], data["notes_url"], assets)


# ------------------------------------------------------------------- check
@dataclass
class Found:
    """A verified, newer release for this platform."""

    manifest: Manifest
    asset: Asset
    release_url: str

    def as_json(self, current: str, feed: Feed) -> dict:
        m, a = self.manifest, self.asset
        return {
            "status": "available",
            "current": current,
            "version": m.version,
            "tag": m.tag,
            "published": m.published,
            "notes_url": self.release_url,
            "releases_url": feed.releases_page,
            "platform": a.platform,
            "asset": {
                "name": a.name,
                "size": a.size,
                "sha256": a.sha256,
                "team_id": a.team_id,
                "publisher": a.publisher,
            },
        }


def pick_release(releases: list, current: tuple[int, int, int]) -> dict | None:
    """The newest published (not draft, not prerelease) release whose tag is
    vX.Y.Z strictly newer than `current` and that carries the manifest and its
    signature. Never an older or equal one."""
    best, best_v = None, current
    for r in releases if isinstance(releases, list) else []:
        if not isinstance(r, dict) or r.get("draft") is not False or r.get("prerelease") is not False:
            continue
        v = tag_version(r.get("tag_name") if isinstance(r.get("tag_name"), str) else "")
        if v is None or v <= best_v:
            continue
        names = {a.get("name") for a in r.get("assets") or [] if isinstance(a, dict)}
        if MANIFEST_NAME in names and SIGNATURE_NAME in names:
            best, best_v = r, v
    return best


def check(
    current_version: str, platform: str | None = None, feed: Feed | None = None, timeout: float = TIMEOUT
) -> dict:
    """Ask GitHub once and say whether a verified newer release exists.

    Returns a JSON-able dict with `status`: available | up_to_date | no_key |
    no_build. Raises UpdateError for anything refused or failed."""
    feed = feed or default_feed()
    current = parse_version(current_version)
    platform = platform or platform_id()
    base = {"current": current_version, "platform": platform, "releases_url": feed.releases_page}
    keys = load_keys(feed.keys_file)
    if not keys:
        # Nothing could be verified, so nothing is asked.
        return {
            **base,
            "status": "no_key",
            "message": "此构建没有更新密钥，无法验证更新。请从发布页面"
            "下载新版本。",
        }
    found = _find(feed, current, platform, keys, timeout)
    if isinstance(found, dict):
        return {**base, **found}
    return found.as_json(current_version, feed)


def _find(feed: Feed, current: tuple[int, int, int], platform: str, keys: list[bytes], timeout: float):
    raw = fetch(feed, feed.releases_api, MAX_API_BYTES, accept="application/vnd.github+json", timeout=timeout)
    try:
        releases = json.loads(raw)
    except ValueError:
        raise UpdateError("GitHub 的响应无法读取。请稍后再试。") from None
    rel = pick_release(releases, current)
    if rel is None:
        return {"status": "up_to_date", "message": "Freefall 已是最新版本。"}
    tag = rel["tag_name"]
    manifest_raw = fetch(feed, feed.asset_url(tag, MANIFEST_NAME), MAX_MANIFEST_BYTES, timeout=timeout)
    sig = fetch(feed, feed.asset_url(tag, SIGNATURE_NAME), MAX_SIGNATURE_BYTES, timeout=timeout)
    verify_signature(manifest_raw, sig, keys)  # before anything in it is trusted
    m = parse_manifest(manifest_raw)
    if m.tag != tag:
        raise UpdateError(f"已签名的清单对应 {m.tag}，不是 {tag}，已拒绝该更新。")
    if parse_version(m.version) <= current:
        raise UpdateError("该更新会回退到旧版本，已拒绝。")
    asset = m.assets.get(platform)
    if asset is None:
        return {
            "status": "no_build",
            "version": m.version,
            "message": f"Freefall {m.version} 没有适用于这台电脑（{platform}）的构建。",
        }
    return Found(m, asset, feed.download_base + f"/{feed.repo}/releases/tag/{tag}")


# ---------------------------------------------------------------- download
def download(
    current_version: str,
    to_dir: str | Path,
    platform: str | None = None,
    feed: Feed | None = None,
    timeout: float = TIMEOUT,
    progress: Callable[[int, int], None] | None = None,
) -> dict:
    """Check again, then stream the installer into `to_dir` with the
    manifest's size as a hard cap and keep it only when its SHA-256 matches.
    Writes nothing outside `to_dir`; a failed download leaves no file."""
    feed = feed or default_feed()
    current = parse_version(current_version)
    platform = platform or platform_id()
    keys = load_keys(feed.keys_file)
    if not keys:
        raise UpdateError("此构建没有更新密钥，无法验证更新。")
    found = _find(feed, current, platform, keys, timeout)
    if isinstance(found, dict):
        raise UpdateError(found["message"])
    a = found.asset
    out_dir = Path(to_dir)
    out_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    final = out_dir / a.name
    fd, part = tempfile.mkstemp(prefix=".download-", suffix=".part", dir=out_dir)
    ok = False
    try:
        digest = hashlib.sha256()
        got = 0
        conn, resp = _open(feed, feed.asset_url(found.manifest.tag, a.name), "application/octet-stream", timeout)
        try:
            with os.fdopen(fd, "wb") as fh:
                fd = -1
                while True:
                    try:
                        chunk = resp.read(1 << 20)
                    except (OSError, http.client.HTTPException) as exc:
                        raise UpdateError(_network_words(exc)) from None
                    if not chunk:
                        break
                    got += len(chunk)
                    if got > a.size:
                        raise UpdateError(
                            "下载内容比已签名清单所说的更大，已拒绝并删除。"
                        )
                    digest.update(chunk)
                    fh.write(chunk)
                    if progress:
                        progress(got, a.size)
        finally:
            conn.close()
        if got != a.size:
            raise UpdateError("下载提前中断。请重试。")
        if digest.hexdigest() != a.sha256:
            raise UpdateError(
                "下载内容与已签名清单不符（SHA-256），已拒绝并删除。"
            )
        os.replace(part, final)
        ok = True
    finally:
        if fd >= 0:
            os.close(fd)
        if not ok:
            try:
                os.unlink(part)
            except FileNotFoundError:
                pass
    return {**found.as_json(current_version, feed), "status": "downloaded", "path": str(final)}


# --------------------------------------------------------------------- CLI
def cmd_update(args) -> int:
    """`freefall update check|download --json`: one JSON object on stdout. Exit 0
    for an answer (any status), 1 for a refusal or failure (status error)."""
    as_json = getattr(args, "json", False)
    current = args.current or _own_version()
    try:
        if args.update_cmd == "check":
            out = check(current, args.platform)
        else:
            report = None
            if getattr(args, "progress", False):
                step = {"last": -1}

                def report(got: int, total: int) -> None:
                    pct = got * 100 // max(total, 1)
                    if pct != step["last"]:
                        step["last"] = pct
                        print(json.dumps({"progress": got, "total": total}), file=sys.stderr, flush=True)

            out = download(current, args.to, args.platform, progress=report)
    except UpdateError as exc:
        # The releases page, so the app can offer "View releases".
        out = {"status": "error", "current": current, "error": str(exc), "releases_url": Feed().releases_page}
    if as_json:
        print(json.dumps(out, sort_keys=True))
    else:
        print(out.get("error") or out.get("message") or _sentence(out))
    return 1 if out["status"] == "error" else 0


def _sentence(out: dict) -> str:
    if out["status"] == "downloaded":
        return f"Freefall {out['version']} 已下载并验证：{out['path']}"
    return f"Freefall {out['version']} 已可用（你当前是 {out['current']}）。说明：{out['notes_url']}"


def _own_version() -> str:
    from . import __version__

    return __version__


def add_parser(sub) -> None:
    u = sub.add_parser("update", help="在 GitHub 上检查已签名的新版本，或下载并验证它")
    usub = u.add_subparsers(dest="update_cmd", required=True)
    for name, text in (
        ("check", "查看是否有已验证的新版本（一次 GET）"),
        ("download", "下载安装程序并验证；打印其路径"),
    ):
        sp = usub.add_parser(name, help=text)
        sp.add_argument("--json", action="store_true", help="打印一个 JSON 对象")
        sp.add_argument("--current", help="已安装的版本（默认：此核心服务的版本）")
        sp.add_argument("--platform", choices=PLATFORMS, help="默认：这台电脑")
        if name == "download":
            sp.add_argument("--to", required=True, metavar="DIR", help="存放已验证文件的文件夹（以 0700 创建）")
            sp.add_argument("--progress", action="store_true", help="在 stderr 输出 JSON 进度行")
        sp.set_defaults(func=cmd_update)
