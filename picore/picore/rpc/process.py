"""单个 ``pi --mode rpc`` 子进程：JSONL 半行解析、stdin 背压队列、进程组回收。

B3 规范：
- 命令固定 ``pi --mode rpc``，``cwd`` = 项目路径，``start_new_session=True``；
- 就绪信号 = 首条合法 JSON 行或 ``agent_ready``；20s 未就绪记 ``PI_SPAWN_FAILED``；
- 退出码与 stderr 前 20 行写入日志，``kill`` 走 ``os.killpg``；
- stdout 行缓冲必须处理半行；stderr 单独采集，不混入协议流。
"""

from __future__ import annotations

import json
import os
import queue
import signal
import subprocess
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterable, Mapping

_STOP = b"__STOP__"

from ..envpolicy import build_child_env, describe_dropped
from ..errors import ErrorCode, PimacError
from ..security import redact

#: 就绪握手的请求 id。pi 的 rpc 模式启动后静默等命令，必须由我们主动要一帧；
#: 该 id 的响应在 ``_handle_line`` 里由本模块消费，不会作为事件外抛给上层。
READY_PROBE_ID = "picore-ready-probe"


@dataclass(slots=True)
class ProcessStats:
    lines_in: int = 0
    lines_out: int = 0
    invalid_lines: int = 0
    dropped_bytes: int = 0
    stdin_backpressure: int = 0


class PiProcess:
    """管理一个 pi 子进程及其 JSONL 通道。"""

    def __init__(
        self,
        argv: Iterable[str],
        *,
        cwd: Path,
        env: Mapping[str, str] | None = None,
        log_path: Path | None = None,
        max_line_bytes: int = 8 * 1024 * 1024,
        queue_size: int = 256,
        ready_timeout: float = 20.0,
        stderr_lines: int = 20,
        on_message: Callable[[dict[str, Any]], None] | None = None,
        on_invalid: Callable[[str, str], None] | None = None,
        on_exit: Callable[[int | None], None] | None = None,
        secrets: Iterable[str] = (),
        clock: Callable[[], float] = time.time,
    ) -> None:
        self.argv = list(argv)
        self.cwd = Path(cwd)
        self.env = dict(env or {})
        self.log_path = Path(log_path) if log_path else None
        self.max_line_bytes = max_line_bytes
        self.ready_timeout = ready_timeout
        self.stderr_lines = stderr_lines
        self._on_message = on_message or (lambda message: None)
        self._on_invalid = on_invalid or (lambda raw, reason: None)
        self._on_exit = on_exit or (lambda code: None)
        self._secrets = list(secrets)
        self._clock = clock

        self.stats = ProcessStats()
        self.ready = threading.Event()
        self.stderr_tail: list[str] = []
        self.last_error: str | None = None
        self.returncode: int | None = None
        self._process: subprocess.Popen[bytes] | None = None
        self._queue: queue.Queue[bytes] = queue.Queue(maxsize=queue_size)
        self._reader: threading.Thread | None = None
        self._writer: threading.Thread | None = None
        self._stderr_reader: threading.Thread | None = None
        self._stopping = False
        self._lock = threading.RLock()

    # ---- 生命周期 -------------------------------------------------------
    def start(self) -> None:
        if self._process is not None:
            return
        self.cwd.mkdir(parents=True, exist_ok=True)
        # P0-1：父环境只透传白名单，凭据一律通过显式注入（injected_secrets）给子进程，
        # 不再 {**os.environ, **self.env} 全量继承，避免 pi 子进程拿到宿主的 AWS/GitHub 凭据。
        env, dropped = build_child_env(self.env)
        if dropped:
            self._log(f"env filtered: dropped {len(dropped)} parent vars ({describe_dropped(dropped)})")
        try:
            self._process = subprocess.Popen(
                self.argv,
                cwd=str(self.cwd),
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=env,
                start_new_session=True,
                bufsize=0,
            )
        except FileNotFoundError as exc:
            self._log(f"spawn failed: {self.argv[0]} not found")
            raise PimacError(
                ErrorCode.PI_NOT_FOUND,
                "找不到 pi 可执行文件，请设置 PI_BIN 或在设置里手动指定路径。",
                details={"argv": self.argv},
            ) from exc
        except OSError as exc:
            self._log(f"spawn failed: {exc}")
            raise PimacError(
                ErrorCode.PI_SPAWN_FAILED,
                f"pi 启动失败：{exc}",
                details={"argv": self.argv},
            ) from exc

        self._log(f"spawn pid={self._process.pid} argv={self.argv} cwd={self.cwd}")
        self._reader = threading.Thread(target=self._read_stdout, name="pi-stdout", daemon=True)
        self._writer = threading.Thread(target=self._write_stdin, name="pi-stdin", daemon=True)
        self._stderr_reader = threading.Thread(target=self._read_stderr, name="pi-stderr", daemon=True)
        self._reader.start()
        self._writer.start()
        self._stderr_reader.start()

        # 就绪握手：真实 pi 的 rpc 模式启动后**不主动输出任何帧**（纯 stdin 驱动），
        # 只有测试替身 fake_pi 会先发 agent_ready。若只等 stdout，双方会互等满
        # ready_timeout，然后误报 PI_SPAWN_FAILED。这里主动发一条只读 get_state
        # 把第一帧要出来；该响应在 _handle_line 里被本类消费，不外抛给上层。
        try:
            self.send({"type": "get_state", "id": READY_PROBE_ID})
        except PimacError:
            # 写不进去（管道已断）时不在这里报错：进程退出会让 wait_ready 直接失败
            pass

    def wait_ready(self, timeout: float | None = None) -> bool:
        timeout = self.ready_timeout if timeout is None else timeout
        return self.ready.wait(timeout)

    @property
    def pid(self) -> int | None:
        return self._process.pid if self._process else None

    @property
    def alive(self) -> bool:
        return self._process is not None and self._process.poll() is None

    # ---- stdout ---------------------------------------------------------
    def _read_stdout(self) -> None:
        assert self._process is not None and self._process.stdout is not None
        stream = self._process.stdout
        buffer = b""
        while True:
            try:
                # read1 只取当前可用字节，避免 read(n) 阻塞到凑满 n 字节
                chunk = _read_available(stream, 65536)
            except (OSError, ValueError):
                break
            if not chunk:
                break
            buffer += chunk
            while True:
                newline = buffer.find(b"\n")
                if newline < 0:
                    break
                line, buffer = buffer[:newline], buffer[newline + 1 :]
                self._handle_line(line)
            if len(buffer) > self.max_line_bytes:
                self.stats.dropped_bytes += len(buffer)
                self._on_invalid(buffer[:400].decode("utf-8", "replace"), "line too long")
                buffer = b""
        if buffer.strip():
            self._handle_line(buffer)
        code = self._process.wait() if self._process else None
        self.returncode = code
        self._log(f"exit code={code} stderr_tail={self.stderr_tail}")
        if not self._stopping:
            self.last_error = ErrorCode.PI_CRASHED.value
        self._on_exit(code)

    def _handle_line(self, raw: bytes) -> None:
        text = raw.decode("utf-8", "replace").strip()
        if not text:
            return
        self.stats.lines_in += 1
        try:
            payload = json.loads(text)
        except json.JSONDecodeError:
            self.stats.invalid_lines += 1
            self._log(f"invalid json line: {text[:200]}")
            self._on_invalid(text, "invalid json")
            return
        if not isinstance(payload, dict):
            self.stats.invalid_lines += 1
            self._on_invalid(text, "not an object")
            return
        if not self.ready.is_set():
            self.ready.set()
        if payload.get("id") == READY_PROBE_ID:
            # 握手响应：只用于置位 ready / 证明通道活着，不当事件上抛
            self._log(f"ready probe ok: {text[:200]}")
            return
        self._on_message(payload)

    # ---- stderr ---------------------------------------------------------
    def _read_stderr(self) -> None:
        assert self._process is not None and self._process.stderr is not None
        stream = self._process.stderr
        while True:
            try:
                line = stream.readline()
            except (OSError, ValueError):
                break
            if not line:
                break
            text = line.decode("utf-8", "replace").rstrip()
            if not text:
                continue
            self.stderr_tail.append(text)
            if len(self.stderr_tail) > self.stderr_lines:
                del self.stderr_tail[: len(self.stderr_tail) - self.stderr_lines]
            self._log(f"stderr: {text}")

    # ---- stdin（带背压）-------------------------------------------------
    def send(self, payload: Mapping[str, Any], *, block: bool = False, timeout: float = 5.0) -> None:
        data = (json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8")
        try:
            if block:
                self._queue.put(data, timeout=timeout)
            else:
                self._queue.put_nowait(data)
        except queue.Full as exc:
            self.stats.stdin_backpressure += 1
            raise PimacError(
                ErrorCode.RPC_BACKPRESSURE,
                "pi 输入管道已满（大段粘贴或模型过慢），请稍后重试。",
                details={"queue_size": self._queue.maxsize},
                retryable=True,
            ) from exc

    def _write_stdin(self) -> None:
        assert self._process is not None and self._process.stdin is not None
        stream = self._process.stdin
        while True:
            data = self._queue.get()
            if data == _STOP:
                break
            try:
                stream.write(data)
                stream.flush()
                self.stats.lines_out += 1
            except (BrokenPipeError, OSError):
                self._log("stdin closed unexpectedly")
                break

    # ---- 停止 -----------------------------------------------------------
    def stop(self, *, grace: float = 2.0) -> None:
        self._stopping = True
        with self._lock:
            process = self._process
            if process is None:
                return
            if process.poll() is not None:
                return
            try:
                self._queue.put_nowait(_STOP)
            except queue.Full:
                pass
            pid = process.pid
            try:
                os.killpg(os.getpgid(pid), signal.SIGTERM)
            except (ProcessLookupError, PermissionError):
                process.terminate()
            deadline = time.monotonic() + grace
            while time.monotonic() < deadline and process.poll() is None:
                time.sleep(0.02)
            if process.poll() is None:
                try:
                    os.killpg(os.getpgid(pid), signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    process.kill()
                process.wait(timeout=grace)
            self._log(f"stopped rc={process.returncode}")

    # ---- 日志 -----------------------------------------------------------
    def _log(self, message: str) -> None:
        if self.log_path is None:
            return
        try:
            self.log_path.parent.mkdir(parents=True, exist_ok=True)
            stamp = time.strftime("%Y-%m-%d %H:%M:%S")
            with self.log_path.open("a", encoding="utf-8") as handle:
                handle.write(redact(f"[{stamp}] {message}", self._secrets) + "\n")
        except OSError:
            pass


def _read_available(stream: Any, size: int) -> bytes:
    """读取管道当前可用字节（不等到凑满 ``size``）。

    ``Popen(bufsize=0)`` 下 stdout 是裸 ``FileIO``，没有 ``read1``；
    这里退到 ``RawIOBase.readinto``（单次 read 系统调用，语义与 ``read1`` 对齐），
    最后才用 ``read`` 兜底。缺了这层兜底，stdout 采集线程会直接抛
    AttributeError 静默死亡，表现为「pi 未在 20s 内就绪」。
    """
    read1 = getattr(stream, "read1", None)
    if callable(read1):
        return read1(size)
    readinto = getattr(stream, "readinto", None)
    if callable(readinto):
        buffer = bytearray(size)
        count = readinto(buffer)
        return bytes(buffer[:count]) if count else b""
    return stream.read(size)
