"""配置、路径约定与原子写的 state.json。

关键约束（IMPLEMENTATION_PLAN 第 2 节铁律）：
- 配置写入必须"临时文件 + 原子替换"，并保留 ``.bak`` 备份；
- ``state.json`` 内**永不**出现 token 明文与 provider key（评审修正 B8）；
- 目录布局遵循 PRD §7.6：``~/Library/Application Support/PiMac/``。
"""

from __future__ import annotations

import contextlib
import json
import os
import shutil
import sys
import tempfile
import threading
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterator, Mapping

from . import __version__ as _package_version
from .errors import ErrorCode, PimacError

#: 对外上报的服务端版本（``/health``、``server.hello``、``PIMAC_SERVER_VERSION`` 环境变量）。
#:
#: 唯一真源是 ``picore/picore/__init__.py`` 的 ``__version__``：打包脚本
#: ``deploy/make_app_bundle.sh`` 每次 patch +1 并写回那个文件。这里只做派生，不再写第二个
#: 字面量——历史上这里硬编码 ``"0.3.0"``，而真源早已走到 ``0.3.5``，客户端看到的版本
#: 与 ``pip show picore``、CHANGELOG、README badge 全对不上。
SERVER_VERSION = _package_version
PROTOCOL_VERSION = "1.0"

APP_DIRNAME = "PiMac"
DEFAULT_PORT = 8787
DEFAULT_HOST = "127.0.0.1"


#: state.json 里永不落盘的敏感键（B8：只存 Keychain 引用，不存明文）
SENSITIVE_STATE_KEYS = frozenset({"token", "deviceToken", "deviceTokens", "apiKey", "apiKeys"})


def default_base_dir() -> Path:
    """``~/Library/Application Support/PiMac/``（可用 PIMAC_BASE_DIR 覆盖，测试用）。"""
    return Path.home() / "Library" / "Application Support" / APP_DIRNAME


def atomic_write_text(path: Path, text: str, *, backup: bool = True) -> None:
    """临时文件 + ``os.replace`` 原子替换，写前保留 ``.bak``。"""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    if backup and path.exists():
        with contextlib.suppress(OSError):
            bak = path.with_suffix(path.suffix + ".bak")
            bak.write_text(path.read_text(encoding="utf-8"), encoding="utf-8")
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_name, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp_name)
        raise


@dataclass(slots=True)
class Settings:
    """运行期配置。字段全部可通过环境变量覆盖，便于测试与 launchd 注入。"""

    base_dir: Path = field(default_factory=default_base_dir)
    host: str = DEFAULT_HOST
    port: int = DEFAULT_PORT
    #: "required" 表示必须有 token；"off" 表示降级为只读模式（PI_WEB_TOKEN=off）
    token_mode: str = "required"
    #: 本机模式下 PiCore 生成的固定 token（空表示首次启动随机生成并写入 state）
    token: str | None = None
    #: pi 可执行文件；None 表示按 PI_BIN → PATH 顺序探测
    pi_bin: str | None = None
    pi_args: tuple[str, ...] = ()
    spawn_timeout: float = 20.0
    rpc_timeout: float = 30.0
    stderr_lines_kept: int = 20
    stdin_queue_size: int = 256
    max_message_bytes: int = 8 * 1024 * 1024
    #: 流式合批：16–33ms 或累积 ≥20 字符触发
    stream_interval_ms: int = 24
    stream_max_chars: int = 20
    stream_ring_size: int = 8192
    #: 权限请求默认超时（秒），到点标为"已关闭"
    ui_request_timeout: float = 120.0
    #: 配对：一次性码 TTL 与手机提交后本机确认窗口
    pairing_ttl: float = 300.0
    pair_approve_window: float = 5.0
    #: 认定为"本机"的客户端地址
    local_hosts: tuple[str, ...] = ("127.0.0.1", "::1", "::ffff:127.0.0.1")
    #: 允许的 WS Origin（为空则只允许同端口本机来源）
    allowed_origins: tuple[str, ...] = ()
    max_file_bytes: int = 2 * 1024 * 1024
    max_diff_lines: int = 3000
    sessions_root: Path | None = None
    _env: Mapping[str, str] = field(default_factory=dict, repr=False)

    # ---- 派生路径 -------------------------------------------------------
    @property
    def state_path(self) -> Path:
        return self.base_dir / "state.json"

    @property
    def logs_dir(self) -> Path:
        return self.base_dir / "logs"

    @property
    def cache_dir(self) -> Path:
        return self.base_dir / "cache"

    @property
    def models_cache_dir(self) -> Path:
        return self.cache_dir / "models"

    @property
    def picore_log_path(self) -> Path:
        return self.logs_dir / "picore.log"

    @property
    def audit_log_path(self) -> Path:
        return self.logs_dir / "audit.log"

    def pi_log_path(self, project_hash: str) -> Path:
        return self.logs_dir / f"pi-{project_hash}.log"

    @property
    def readonly(self) -> bool:
        return self.token_mode == "off"

    @property
    def effective_sessions_root(self) -> Path:
        return self.sessions_root or (Path.home() / ".pi" / "agent" / "sessions")

    def resolve_pi_argv(self) -> list[str]:
        """B3：固定 ``pi --mode rpc``，cwd 由 supervisor 传入项目路径。

        ``PI_BIN`` 指向 ``.py`` 脚本时（开发/测试用的 ``fake_pi``）用当前解释器执行，
        以免依赖脚本的可执行位与 shebang。
        """
        binary = self.pi_bin or os.environ.get("PI_BIN") or "pi"
        if binary.endswith(".py"):
            if not Path(binary).expanduser().exists():
                raise PimacError(
                    ErrorCode.PI_NOT_FOUND,
                    "找不到 pi 可执行文件，请安装 pi 或通过 PI_BIN 指定路径。",
                    details={"piBin": binary},
                )
            argv = [sys.executable, str(Path(binary).expanduser())]
        else:
            resolved = shutil.which(binary) if not os.path.isabs(binary) else binary
            if not resolved or not Path(resolved).exists():
                raise PimacError(
                    ErrorCode.PI_NOT_FOUND,
                    "找不到 pi 可执行文件，请安装 pi 或通过 PI_BIN 指定路径。",
                    details={"piBin": binary},
                )
            argv = [resolved]
        return [*argv, *self.pi_args, "--mode", "rpc"]

    # ---- 构造 -----------------------------------------------------------
    @classmethod
    def from_env(cls, environ: Mapping[str, str] | None = None) -> "Settings":
        env = dict(os.environ if environ is None else environ)
        base = env.get("PIMAC_BASE_DIR")
        token_mode = "off" if env.get("PI_WEB_TOKEN", "").lower() == "off" else "required"
        sessions_root = env.get("PIMAC_SESSIONS_ROOT")
        host = env.get("PIMAC_HOST", DEFAULT_HOST)
        port = int(env.get("PIMAC_PORT", DEFAULT_PORT))
        # 形态 C（0.0.0.0 公网暴露）不提供配置入口，仅文档说明风险（IMPLEMENTATION_PLAN 第 5 节）
        if host not in {"127.0.0.1", "localhost", "::1"} and not env.get("PIMAC_ALLOW_REMOTE_BIND"):
            host = DEFAULT_HOST
        return cls(
            base_dir=Path(base).expanduser() if base else default_base_dir(),
            host=host,
            port=port,
            token_mode=token_mode,
            token=env.get("PIMAC_TOKEN") or None,
            pi_bin=env.get("PI_BIN") or None,
            sessions_root=Path(sessions_root).expanduser() if sessions_root else None,
            _env=env,
        )


class StateStore:
    """``state.json`` 读写。线程安全，采用原子替换 + .bak 备份。"""

    def __init__(self, path: Path) -> None:
        self.path = Path(path)
        self._lock = threading.RLock()
        self._data: dict[str, Any] = {}

    def load(self) -> dict[str, Any]:
        with self._lock:
            if self.path.exists():
                try:
                    self._data = json.loads(self.path.read_text(encoding="utf-8"))
                except (json.JSONDecodeError, OSError):
                    self._data = {}
            self._data.setdefault("version", 1)
            self._data.setdefault("devices", {})
            self._data.setdefault("projects", [])
            self._data.setdefault("settings", {})
            return self._data

    @property
    def data(self) -> dict[str, Any]:
        with self._lock:
            if not self._data:
                self.load()
            return self._data

    def save(self) -> None:
        with self._lock:
            payload = {key: value for key, value in self._data.items() if key not in SENSITIVE_STATE_KEYS}
            atomic_write_text(
                self.path,
                json.dumps(payload, indent=2, ensure_ascii=False, sort_keys=True),
            )

    def update(self, mutator) -> dict[str, Any]:
        with self._lock:
            data = self.data
            mutator(data)
            self.save()
            return data

    @contextlib.contextmanager
    def locked(self) -> Iterator[None]:
        with self._lock:
            yield


class InstanceLock:
    """单实例锁（Unix domain socket 风格的 flock 锁文件）。"""

    def __init__(self, path: Path) -> None:
        self.path = Path(path)
        self._handle = None

    def acquire(self) -> bool:
        import fcntl

        self.path.parent.mkdir(parents=True, exist_ok=True)
        self._handle = open(self.path, "a+", encoding="utf-8")
        try:
            fcntl.flock(self._handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            self._handle.close()
            self._handle = None
            return False
        self._handle.seek(0)
        self._handle.truncate()
        self._handle.write(str(os.getpid()))
        self._handle.flush()
        return True

    def release(self) -> None:
        if self._handle is None:
            return
        import fcntl

        with contextlib.suppress(OSError):
            fcntl.flock(self._handle.fileno(), fcntl.LOCK_UN)
        self._handle.close()
        self._handle = None
