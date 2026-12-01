"""每项目一个 ``pi`` 子进程的 supervisor：生命周期、turn 状态、事件扇出。

一个项目同时只允许一个 pi 进程（避免两个进程写同一份会话 ``.jsonl``）。
"""

from __future__ import annotations

import threading
import time
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Mapping

from ..audit import AuditLog
from ..config import SERVER_VERSION, Settings
from ..errors import ErrorCode, PimacError
from ..permissions import PermissionCenter, PermissionRequest
from ..providers import KIND_SECRET, TIER_STANDARD, is_injectable, resolve
from ..secrets import SecretStore
from . import events as event_utils
from .commands import (
    RpcClient,
    build_abort,
    build_compact,
    build_get_messages,
    build_new_session,
    build_prompt,
    build_steer,
    build_switch_session,
    build_ui_response,
    prepare_images,
)
from .process import PiProcess
from ..stream import StreamAggregator
from ..translate import translate_command
from ..workspace import Project, project_id_for

STATE_STOPPED = "stopped"
STATE_STARTING = "starting"
STATE_READY = "ready"
STATE_BUSY = "busy"
STATE_CRASHED = "crashed"


@dataclass(slots=True)
class TurnState:
    turn_id: str
    message_id: str
    started_at: float
    prompt_preview: str = ""
    aborted: bool = False


class ProjectRuntime:
    """单个项目的 pi 进程与 turn 状态机。"""

    def __init__(
        self,
        project: Project,
        *,
        settings: Settings,
        audit: AuditLog,
        stream: StreamAggregator,
        permissions: PermissionCenter,
        publish: Callable[[dict[str, Any]], None],
        secrets: SecretStore | None = None,
        clock: Callable[[], float] = time.time,
    ) -> None:
        self.project = project
        self.settings = settings
        self._audit = audit
        self._stream = stream
        self._permissions = permissions
        self._publish = publish
        self._secrets_store = secrets
        self._clock = clock

        self._lock = threading.RLock()
        self._process: PiProcess | None = None
        self._rpc: RpcClient | None = None
        self.state = STATE_STOPPED
        self.session_id: str | None = None
        self.turn: TurnState | None = None
        self.last_error: str | None = None
        self.pending_tools: dict[str, dict[str, Any]] = {}
        self.spawn_count = 0

    # ---- 基本信息 -------------------------------------------------------
    @property
    def project_id(self) -> str:
        return self.project.project_id

    @property
    def rpc(self) -> RpcClient:
        if self._rpc is None:
            raise PimacError(ErrorCode.PI_SPAWN_FAILED, "pi 尚未启动。")
        return self._rpc

    def status(self) -> dict[str, Any]:
        process = self._process
        return {
            "projectId": self.project_id,
            "name": self.project.name,
            "path": str(self.project.path),
            "state": self.state,
            "pid": process.pid if process else None,
            "sessionId": self.session_id,
            "turnId": self.turn.turn_id if self.turn else None,
            "pendingPermissions": len(self._permissions.pending(self.project_id)),
            "stderrTail": list(process.stderr_tail) if process else [],
        }

    # ---- 进程生命周期 ---------------------------------------------------
    @staticmethod
    def _is_injectable(key: str) -> bool:
        """B8：键名必须落在 ``providers`` 注册表内（与 ``pi --help`` 对齐）。

        旧实现是两条硬编码前缀（``ANTHROPIC_API_KEY`` / ``OPENAI_API_KEY``），
        Azure / DeepSeek / Gemini 等 provider 的键全部进不去。现改为查表，
        但**注册表之外一律不加**——``PATH``、``DYLD_*`` 仍在 ``envpolicy`` 禁止项里。
        """
        return is_injectable(key)

    def injected_secrets(self) -> dict[str, str]:
        """本次 spawn 会注入子进程的密钥集合（键名 -> 明文，仅供内部使用）。

        优先级：环境变量基线 < 内存 SecretStore（客户端 Keychain 推送）。

        两个来源的收窄规则**不同**：
        - 宿主环境变量：只认 standard 档的 ``secret``。``config`` 类（端点）与
          ``cloud`` 档（AWS / Cloudflare）绝不从宿主 env 继承，否则宿主里塞一个
          ``AZURE_OPENAI_BASE_URL`` 就能把用户真金白银的 key 导流到任意网关；
        - SecretStore：用户显式推送的，secret 与 config 都放行。
        """
        env: dict[str, str] = {}
        for key, value in self.settings._env.items():  # noqa: SLF001 - 受限白名单
            resolved = resolve(key)
            if resolved is None or resolved.kind != KIND_SECRET or resolved.tier != TIER_STANDARD:
                continue
            env[resolved.name] = value
        store = self._secrets_store
        if store is not None:
            for key, value in store.env().items():
                if self._is_injectable(key):
                    env[key] = value
        return env

    def _env(self) -> dict[str, str]:
        env = {
            "PIMAC_PROJECT_PATH": str(self.project.path),
            "PIMAC_SERVER_VERSION": SERVER_VERSION,
        }
        # B8：只注入 API Key，不落盘、不进日志
        env.update(self.injected_secrets())
        return env

    def start(self, *, timeout: float | None = None) -> None:
        with self._lock:
            if self._process is not None and self._process.alive:
                return
            self.state = STATE_STARTING
            argv = self.settings.resolve_pi_argv()
            injected = self.injected_secrets()
            process = PiProcess(
                argv,
                cwd=self.project.path,
                env=self._env(),
                log_path=self.settings.pi_log_path(self.project_id),
                max_line_bytes=self.settings.max_message_bytes,
                queue_size=self.settings.stdin_queue_size,
                ready_timeout=self.settings.spawn_timeout,
                stderr_lines=self.settings.stderr_lines_kept,
                on_message=self._handle_message,
                on_invalid=self._handle_invalid,
                on_exit=self._handle_exit,
                secrets=list(injected.values()),
                clock=self._clock,
            )
            self._process = process
            self._rpc = RpcClient(process.send, timeout=self.settings.rpc_timeout)
            self.state = STATE_READY
            self.spawn_count += 1
        try:
            process.start()
        except PimacError as exc:
            with self._lock:
                self.state = STATE_CRASHED
                self.last_error = exc.code.value
            raise
        ready = process.wait_ready(self.settings.spawn_timeout if timeout is None else timeout)
        if not ready:
            tail = list(process.stderr_tail)
            process.stop()
            with self._lock:
                self.state = STATE_CRASHED
                self.last_error = ErrorCode.PI_SPAWN_FAILED.value
            raise PimacError(
                ErrorCode.PI_SPAWN_FAILED,
                f"pi 在 {self.settings.spawn_timeout:.0f}s 内未就绪。",
                details={"stderrTail": tail, "argv": argv},
            )
        self._audit.record(
            actor="picore",
            action="pi.spawn",
            argv=argv,
            project=self.project_id,
            result="ok",
            detail={"cwd": str(self.project.path), "pid": process.pid},
        )
        self._publish(
            {
                "type": "event",
                "event": "pi.ready",
                "projectId": self.project_id,
                "payload": {"pid": process.pid, "spawnCount": self.spawn_count},
            }
        )

    def ensure_started(self) -> None:
        process = self._process
        if process is None or not process.alive:
            self.start()

    def stop(self, *, reason: str = "requested") -> None:
        with self._lock:
            process = self._process
            rpc = self._rpc
        if rpc is not None:
            rpc.fail_all(ErrorCode.PI_CRASHED, "pi 已停止。")
        if process is not None:
            process.stop()
        with self._lock:
            self.state = STATE_STOPPED
            self.turn = None
            self.pending_tools.clear()
        self._audit.record(
            actor="picore",
            action="pi.stop",
            argv=["pi", "--mode", "rpc"],
            project=self.project_id,
            result="ok",
            detail={"reason": reason},
        )

    # ---- 命令 -----------------------------------------------------------
    def _require_writable(self) -> None:
        if self.settings.readonly:
            raise PimacError(
                ErrorCode.READ_ONLY_MODE,
                "当前为只读模式（PI_WEB_TOKEN=off），服务端拒绝执行类请求。",
            )

    def prompt(self, text: str, images: list[dict[str, Any]] | None = None) -> str:
        self._require_writable()
        self.ensure_started()
        with self._lock:
            if self.turn is not None:
                raise PimacError(
                    ErrorCode.AGENT_BUSY,
                    "当前 turn 尚未结束，请使用 steer 追加指令或先 abort。",
                    details={"turnId": self.turn.turn_id},
                )
            prepared = prepare_images(images)
            turn = TurnState(
                turn_id=uuid.uuid4().hex,
                message_id=uuid.uuid4().hex,
                started_at=self._clock(),
                prompt_preview=text[:200],
            )
            self.turn = turn
            self.state = STATE_BUSY
        payload = build_prompt(text, prepared["images"] or None)
        request_id = self.rpc.fire(payload)
        self._audit.record(
            actor="agent",
            action="pi.prompt",
            argv=["prompt"],
            project=self.project_id,
            result="ok",
            detail={"turnId": turn.turn_id, "requestId": request_id, "chars": len(text), "images": len(prepared["images"])},
        )
        self._publish(
            {
                "type": "turn.started",
                "id": uuid.uuid4().hex,
                "projectId": self.project_id,
                "turnId": turn.turn_id,
                "sessionId": self.session_id,
                "messageId": turn.message_id,
                "startedAt": turn.started_at,
                "warnings": prepared["warnings"],
            }
        )
        return turn.turn_id

    def steer(self, text: str, images: list[dict[str, Any]] | None = None) -> str:
        self._require_writable()
        self.ensure_started()
        with self._lock:
            if self.turn is None:
                raise PimacError(ErrorCode.AGENT_BUSY, "当前没有进行中的 turn，无法 steer。")
            turn_id = self.turn.turn_id
        prepared = prepare_images(images)
        request_id = self.rpc.fire(build_steer(text, prepared["images"] or None))
        self._audit.record(
            actor="agent",
            action="pi.steer",
            argv=["steer"],
            project=self.project_id,
            result="ok",
            detail={"turnId": turn_id, "requestId": request_id, "chars": len(text)},
        )
        return request_id

    def abort(self) -> str:
        self._require_writable()
        self.ensure_started()
        with self._lock:
            turn_id = self.turn.turn_id if self.turn else None
            if self.turn:
                self.turn.aborted = True
        request_id = self.rpc.fire(build_abort())
        self._audit.record(
            actor="agent",
            action="pi.abort",
            argv=["abort"],
            project=self.project_id,
            result="ok",
            detail={"turnId": turn_id},
        )
        return request_id

    def get_messages(self) -> dict[str, Any]:
        self.ensure_started()
        return self.rpc.request(build_get_messages())

    def new_session(self) -> dict[str, Any]:
        self._require_writable()
        self.ensure_started()
        response = self.rpc.request(build_new_session())
        session_id = _extract_session_id(response)
        with self._lock:
            if session_id:
                self.session_id = session_id
            self.turn = None
            self.state = STATE_READY
        self._stream.reset(self.project_id)
        self._publish(
            {"type": "session.created", "projectId": self.project_id, "sessionId": self.session_id or ""}
        )
        return response

    def switch_session(self, session_id: str) -> dict[str, Any]:
        self._require_writable()
        if not session_id:
            raise PimacError(ErrorCode.BAD_REQUEST, "必须提供 sessionId。")
        self.ensure_started()
        response = self.rpc.request(build_switch_session(session_id))
        with self._lock:
            self.session_id = session_id
            self.turn = None
            self.state = STATE_READY
        self._stream.reset(self.project_id)
        self._publish({"type": "session.switched", "projectId": self.project_id, "sessionId": session_id})
        return response

    def compact(self) -> dict[str, Any]:
        self._require_writable()
        self.ensure_started()
        response = self.rpc.request(build_compact())
        self._publish({"type": "session.compacted", "projectId": self.project_id, "sessionId": self.session_id or ""})
        return response

    # ---- 权限回传 -------------------------------------------------------
    def deliver_permission(self, request: PermissionRequest) -> None:
        if request.answer is None:
            raise PimacError(ErrorCode.UI_REQUEST_INVALID, "该权限请求没有有效答案。")
        self.ensure_started()
        self.rpc.fire(build_ui_response(request.permission_id, request.answer))
        self._audit.record(
            actor="user",
            action="ui.answer",
            argv=["extension_ui_response", request.kind],
            project=self.project_id,
            result="ok",
            detail={"permissionId": request.permission_id, "answer": request.answer},
        )
        # 作答只广播终态（ui.resolved）：同一 permissionId 绝不再发一次 ui.request，
        # 否则客户端会把它当成"新卡"重复弹卡/重复作答。
        self._publish(request.to_resolved())

    # ---- pi 事件 -------------------------------------------------------
    def _handle_invalid(self, raw: str, reason: str) -> None:
        self._audit.record(
            actor="picore",
            action="rpc.parse_error",
            argv=["stdout"],
            project=self.project_id,
            result="error",
            error=reason,
            detail={"raw": raw[:200]},
        )

    def _handle_exit(self, code: int | None) -> None:
        with self._lock:
            crashed = self.state in {STATE_BUSY, STATE_READY, STATE_STARTING}
            if crashed:
                self.state = STATE_CRASHED
                self.last_error = ErrorCode.PI_CRASHED.value
            rpc = self._rpc
            turn = self.turn
        if rpc is not None:
            rpc.fail_all(ErrorCode.PI_CRASHED, f"pi 进程退出（code={code}）。")
        if crashed:
            self._permissions.close_turn(self.project_id, turn.turn_id if turn else None, reason="pi-crashed")
            self._publish(
                {
                    "type": "event",
                    "event": "pi.exit",
                    "projectId": self.project_id,
                    "payload": {"code": code, "stderrTail": self._stderr_tail()},
                }
            )

    def _stderr_tail(self) -> list[str]:
        process = self._process
        return list(process.stderr_tail) if process else []

    def _handle_message(self, message: dict[str, Any]) -> None:
        rpc = self._rpc
        if rpc is not None and rpc.handle(message):
            return
        msg_type = str(message.get("type", ""))

        if msg_type == "agent_start":
            with self._lock:
                self.state = STATE_BUSY
            payload = {
                "type": "event",
                "event": "agent_start",
                "projectId": self.project_id,
                "payload": message,
            }
            self._publish(payload)
            return

        if msg_type == "message_update":
            delta = event_utils.extract_delta(message)
            if delta is None:
                return
            turn_id = self.turn.turn_id if self.turn else "outside-turn"
            batches = self._stream.feed(
                self.project_id, turn_id, delta["messageId"], delta["text"], delta["kind"]
            )
            for batch in batches:
                self._publish(batch)
            return

        if msg_type.startswith("tool_execution"):
            tool = event_utils.extract_tool_event(message)
            if tool is None:
                return
            if tool["phase"] == "start" and tool["toolCallId"]:
                with self._lock:
                    self.pending_tools[tool["toolCallId"]] = {"name": tool["name"], "args": tool["args"]}
            if tool["phase"] == "end":
                with self._lock:
                    self.pending_tools.pop(tool["toolCallId"], None)
            self._publish(
                {
                    "type": "event",
                    "event": f"tool_execution_{tool['phase']}",
                    "projectId": self.project_id,
                    "payload": {
                        "toolCallId": tool["toolCallId"],
                        "name": tool["name"],
                        "args": tool["args"],
                        "result": tool["result"],
                        "error": tool["error"],
                    },
                }
            )
            return

        if msg_type == "extension_ui_request":
            self._open_permission(message)
            return

        if msg_type in {"session_created", "session_switched"}:
            session_id = _extract_session_id(message)
            with self._lock:
                if session_id:
                    self.session_id = session_id
            self._publish(
                {
                    "type": "session.created" if msg_type == "session_created" else "session.switched",
                    "projectId": self.project_id,
                    "sessionId": session_id or (self.session_id or ""),
                }
            )
            return

        if msg_type == "agent_settled":
            self._finish_turn(reason="settled")
            return

        self._publish(event_utils.normalize_event({**message, "projectId": self.project_id}))

    def _finish_turn(self, *, reason: str) -> None:
        with self._lock:
            turn = self.turn
            self.turn = None
            self.state = STATE_READY
        for batch in self._stream.flush(project_id=self.project_id):
            self._publish(batch)
        if turn is not None:
            self._permissions.close_turn(self.project_id, turn.turn_id, reason="turn-ended")
            self._publish(
                {
                    "type": "turn.ended",
                    "projectId": self.project_id,
                    "turnId": turn.turn_id,
                    "messageId": turn.message_id,
                    "status": _turn_status(reason),
                    "reason": reason,
                    "endedAt": self._clock(),
                }
            )

    def _open_permission(self, message: Mapping[str, Any]) -> None:
        normalized = event_utils.normalize_ui_request(message)
        turn = self.turn
        if normalized is None:
            self._publish(
                {
                    "type": "event",
                    "event": "ui.unsupported",
                    "projectId": self.project_id,
                    "payload": dict(message),
                }
            )
            self._audit.record(
                actor="picore",
                action="ui.unsupported",
                argv=["extension_ui_request"],
                project=self.project_id,
                result="error",
                error=ErrorCode.UI_REQUEST_UNSUPPORTED.value,
                detail={"raw": dict(message)},
            )
            return
        command: str | None = None
        with self._lock:
            for tool in reversed(list(self.pending_tools.values())):
                command = event_utils.extract_command(tool["args"])
                if command:
                    break
        explain = translate_command(command) if command else None
        permission_id = normalized["permissionId"] or None
        if permission_id and self._permissions.find(permission_id) is not None:
            # 同一 permissionId 已在册：只投递一次，重复事件不再建卡、不再广播。
            return
        request = self._permissions.open(
            project_id=self.project_id,
            kind=normalized["kind"],
            payload=normalized["payload"],
            turn_id=turn.turn_id if turn else None,
            message_id=turn.message_id if turn else None,
            explain=explain,
            raw_event=normalized["raw"],
            permission_id=normalized["permissionId"] or None,
        )
        payload = request.to_dict()
        payload["projectId"] = self.project_id
        self._publish(payload)
        self._audit.record(
            actor="picore",
            action="ui.request",
            argv=["extension_ui_request", normalized["kind"]],
            project=self.project_id,
            result="ok",
            detail={"permissionId": request.permission_id, "command": command},
        )

    def tick(self) -> None:
        for batch in self._stream.tick():
            if batch.get("projectId") == self.project_id:
                self._publish(batch)


def _turn_status(reason: str) -> str:
    """把内部结束原因映射到协议里的 ``status``（done / aborted / error）。"""
    normalized = (reason or "").lower()
    if "abort" in normalized or "cancel" in normalized:
        return "aborted"
    if any(token in normalized for token in ("error", "crash", "timeout", "fail")):
        return "error"
    return "done"


def _extract_session_id(message: Mapping[str, Any]) -> str | None:
    for key in ("sessionId", "session_id"):
        value = message.get(key)
        if isinstance(value, str) and value:
            return value
    for container in ("result", "session"):
        nested = message.get(container)
        if isinstance(nested, Mapping):
            for key in ("sessionId", "session_id", "id"):
                value = nested.get(key)
                if isinstance(value, str) and value:
                    return value
    return None


class Supervisor:
    """所有项目 runtime 的注册表与统一 tick / shutdown 入口。"""

    def __init__(
        self,
        *,
        settings: Settings,
        audit: AuditLog,
        stream: StreamAggregator,
        permissions: PermissionCenter,
        publish: Callable[[dict[str, Any]], None],
        secrets: SecretStore | None = None,
        clock: Callable[[], float] = time.time,
    ) -> None:
        self.settings = settings
        self.audit = audit
        self.stream = stream
        self.permissions = permissions
        self._publish_raw = publish
        self.secrets = secrets
        self._clock = clock
        self._lock = threading.RLock()
        self._runtimes: dict[str, ProjectRuntime] = {}

    def publish(self, message: dict[str, Any]) -> None:
        payload = dict(message)
        payload.setdefault("ts", self._clock())
        # Bridge 协议要求每条消息都带 id（见 protocol/bridge.schema.json）。
        payload.setdefault("id", uuid.uuid4().hex)
        self._publish_raw(payload)

    def register(self, path: str | Path) -> ProjectRuntime:
        resolved = Path(path).expanduser().resolve()
        if not resolved.is_dir():
            raise PimacError(ErrorCode.PROJECT_NOT_FOUND, "项目目录不存在。", details={"path": str(resolved)})
        project = Project(project_id=project_id_for(resolved), name=resolved.name, path=resolved)
        with self._lock:
            runtime = self._runtimes.get(project.project_id)
            if runtime is None:
                runtime = ProjectRuntime(
                    project,
                    settings=self.settings,
                    audit=self.audit,
                    stream=self.stream,
                    permissions=self.permissions,
                    publish=self.publish,
                    secrets=self.secrets,
                    clock=self._clock,
                )
                self._runtimes[project.project_id] = runtime
            return runtime

    def get(self, project_id: str) -> ProjectRuntime:
        with self._lock:
            runtime = self._runtimes.get(project_id)
        if runtime is None:
            raise PimacError(ErrorCode.PROJECT_NOT_FOUND, "项目未登记。", details={"projectId": project_id})
        return runtime

    def find(self, project_id: str) -> ProjectRuntime | None:
        with self._lock:
            return self._runtimes.get(project_id)

    def runtimes(self) -> list[ProjectRuntime]:
        with self._lock:
            return list(self._runtimes.values())

    def list(self) -> list[dict[str, Any]]:
        return [runtime.status() for runtime in self.runtimes()]

    def tick(self) -> None:
        for runtime in self.runtimes():
            runtime.tick()
        self.permissions.expire()

    def shutdown(self) -> None:
        for runtime in self.runtimes():
            runtime.stop(reason="shutdown")
