"""项目工作区：文件浏览、git changes/diff、worktree 管理、直接命令审计（B9）。

铁律：
- 所有路径在 PiCore 侧用 ``realpath`` + 项目根前缀校验（FR-504）；
- 直接执行的本地命令**不经过 shell**（argv 数组直传），并逐条写审计日志；
- 不列出 ``.git`` / ``node_modules`` / ``__pycache__`` / ``.venv`` / ``venv`` /
  ``.build`` / ``DerivedData``；不渲染 SVG。
"""

from __future__ import annotations

import hashlib
import mimetypes
import os
import shutil
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable, Sequence

from .audit import AuditLog
from .errors import ErrorCode, PimacError
from .security import ensure_within, resolve_project_relative, to_posix_relative

EXCLUDED_DIRS = {
    ".git",
    "node_modules",
    "__pycache__",
    ".venv",
    "venv",
    ".build",
    "DerivedData",
    ".mypy_cache",
    ".pytest_cache",
    ".ruff_cache",
}

#: 文件服务白名单 MIME；SVG 一律不渲染（避免脚本注入）
ALLOWED_MIME = {
    "text/plain",
    "text/markdown",
    "text/csv",
    "text/css",
    "text/html",
    "application/json",
    "application/javascript",
    "application/xml",
    "application/pdf",
    "image/png",
    "image/jpeg",
    "image/gif",
    "image/webp",
}

MIME_OVERRIDES = {
    ".md": "text/markdown",
    ".markdown": "text/markdown",
    ".py": "text/plain",
    ".ts": "text/plain",
    ".tsx": "text/plain",
    ".js": "text/plain",
    ".json": "application/json",
    ".log": "text/plain",
    ".yml": "text/plain",
    ".yaml": "text/plain",
    ".toml": "text/plain",
    ".sh": "text/plain",
}

STATUS_LETTERS = ("M", "A", "U", "D", "R", "!")


def project_id_for(path: Path) -> str:
    return hashlib.sha256(str(path.resolve()).encode("utf-8")).hexdigest()[:16]


@dataclass(slots=True)
class Project:
    project_id: str
    name: str
    path: Path

    def to_dict(self) -> dict[str, Any]:
        return {
            "projectId": self.project_id,
            "name": self.name,
            "path": str(self.path),
        }


def _run(argv: Sequence[str], cwd: Path, timeout: float = 30.0) -> subprocess.CompletedProcess[str]:
    """argv 直传、不经过 shell（B9）。"""
    return subprocess.run(
        list(argv),
        cwd=str(cwd),
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )


class WorkspaceService:
    def __init__(self, audit: AuditLog, *, max_file_bytes: int = 2 * 1024 * 1024, max_diff_lines: int = 3000) -> None:
        self._audit = audit
        self._projects: dict[str, Project] = {}
        self._max_file_bytes = max_file_bytes
        self._max_diff_lines = max_diff_lines

    # ---- 项目登记 -------------------------------------------------------
    def register(self, path: str | Path) -> Project:
        resolved = Path(os.path.realpath(Path(path).expanduser()))
        if not resolved.is_dir():
            raise PimacError(ErrorCode.PROJECT_NOT_FOUND, "项目目录不存在。", details={"path": str(resolved)})
        project = Project(project_id=project_id_for(resolved), name=resolved.name, path=resolved)
        self._projects[project.project_id] = project
        return project

    def get(self, project_id: str) -> Project:
        project = self._projects.get(project_id)
        if project is None:
            raise PimacError(ErrorCode.PROJECT_NOT_FOUND, "项目未登记。", details={"projectId": project_id})
        return project

    def list(self) -> list[dict[str, Any]]:
        return [project.to_dict() for project in self._projects.values()]

    def projects(self) -> Iterable[Project]:
        return list(self._projects.values())

    # ---- 文件浏览 -------------------------------------------------------
    def list_files(self, project_id: str, relative: str = "", *, limit: int = 500) -> dict[str, Any]:
        project = self.get(project_id)
        directory = resolve_project_relative(project.path, relative)
        if not directory.is_dir():
            raise PimacError(ErrorCode.BAD_REQUEST, "目标不是目录。", details={"path": relative})
        entries: list[dict[str, Any]] = []
        try:
            children = sorted(directory.iterdir(), key=lambda item: (item.is_file(), item.name.lower()))
        except OSError as exc:
            raise PimacError(ErrorCode.INTERNAL_ERROR, f"目录不可读：{exc}") from exc
        for child in children:
            if child.name in EXCLUDED_DIRS or child.name.startswith("."):
                continue
            try:
                stat = child.stat()
            except OSError:
                continue
            is_dir = child.is_dir()
            entries.append(
                {
                    "name": child.name,
                    "path": to_posix_relative(project.path, child),
                    "type": "directory" if is_dir else "file",
                    "size": 0 if is_dir else stat.st_size,
                    "modifiedAt": stat.st_mtime,
                }
            )
            if len(entries) >= limit:
                break
        return {
            "projectId": project_id,
            "path": to_posix_relative(project.path, directory) if directory != project.path else "",
            "entries": entries,
        }

    def read_file(self, project_id: str, relative: str) -> dict[str, Any]:
        project = self.get(project_id)
        target = resolve_project_relative(project.path, relative)
        if not target.is_file():
            raise PimacError(ErrorCode.BAD_REQUEST, "目标不是文件。", details={"path": relative})
        size = target.stat().st_size
        if size > self._max_file_bytes:
            raise PimacError(
                ErrorCode.FILE_TOO_LARGE,
                "文件超过大小上限，已拒绝下发。",
                details={"size": size, "limit": self._max_file_bytes},
            )
        mime = MIME_OVERRIDES.get(target.suffix.lower()) or mimetypes.guess_type(target.name)[0] or "application/octet-stream"
        if mime not in ALLOWED_MIME:
            raise PimacError(
                ErrorCode.EXTENSION_UNSUPPORTED,
                "该文件类型不在白名单内，不下发。",
                details={"mime": mime, "path": relative},
            )
        data = target.read_bytes()
        self._audit.record(
            actor="picore",
            action="fs.read",
            argv=["fs.read", str(target)],
            project=project_id,
            result="ok",
            detail={"size": size, "mime": mime},
        )
        return {
            "projectId": project_id,
            "path": to_posix_relative(project.path, target),
            "mime": mime,
            "size": size,
            "data": data,
        }

    # ---- git ------------------------------------------------------------
    def _git(self, project: Project, args: Sequence[str], *, actor: str = "picore") -> subprocess.CompletedProcess[str]:
        argv = ["git", *args]
        try:
            result = _run(argv, project.path)
        except FileNotFoundError as exc:
            self._audit.record(
                actor=actor,
                action="git",
                argv=argv,
                project=project.project_id,
                result="error",
                error="git not installed",
            )
            raise PimacError(ErrorCode.INTERNAL_ERROR, "git 不可用。") from exc
        except subprocess.TimeoutExpired as exc:
            self._audit.record(
                actor=actor, action="git", argv=argv, project=project.project_id, result="error", error="timeout"
            )
            raise PimacError(ErrorCode.RPC_TIMEOUT, "git 命令超时。") from exc
        self._audit.record(
            actor=actor,
            action="git",
            argv=argv,
            project=project.project_id,
            result="ok" if result.returncode == 0 else "error",
            error=None if result.returncode == 0 else result.stderr.strip()[:400],
            detail={"returncode": result.returncode},
        )
        return result

    def is_git_repo(self, project_id: str) -> bool:
        project = self.get(project_id)
        result = self._git(project, ["rev-parse", "--is-inside-work-tree"])
        return result.returncode == 0 and result.stdout.strip() == "true"

    def git_changes(self, project_id: str) -> dict[str, Any]:
        project = self.get(project_id)
        if not self.is_git_repo(project_id):
            raise PimacError(ErrorCode.GIT_NOT_REPO, "该项目不是 git 仓库。", details={"projectId": project_id})
        result = self._git(project, ["status", "--porcelain=v2", "-z"])
        entries = self._parse_status_v2(result.stdout)
        numstat = self._numstat(project)
        for entry in entries:
            stats = numstat.get(entry["path"])
            entry["additions"] = stats[0] if stats else 0
            entry["deletions"] = stats[1] if stats else 0
            entry["directory"] = str(Path(entry["path"]).parent.as_posix()) if "/" in entry["path"] else ""
        return {
            "projectId": project_id,
            "count": len(entries),
            "files": entries,
        }

    @staticmethod
    def _parse_status_v2(output: str) -> list[dict[str, Any]]:
        entries: list[dict[str, Any]] = []
        records = output.split("\0")
        index = 0
        while index < len(records):
            record = records[index]
            index += 1
            if not record:
                continue
            kind = record[0]
            if kind in {"1", "2"}:
                parts = record.split(" ")
                if len(parts) < 9:
                    continue
                xy = parts[1]
                path = parts[8]
                if kind == "2" and index < len(records):
                    original = records[index]
                    index += 1
                    entry_status = "R"
                    entries.append({"path": path, "status": entry_status, "originalPath": original})
                    continue
                entries.append({"path": path, "status": WorkspaceService._status_letter(xy)})
            elif kind == "u":
                parts = record.split(" ")
                if len(parts) >= 11:
                    entries.append({"path": parts[10], "status": "!"})
            elif kind == "?":
                path = record[2:]
                entries.append({"path": path, "status": "U"})
        return entries

    @staticmethod
    def _status_letter(xy: str) -> str:
        if "R" in xy or "C" in xy:
            return "R"
        if "D" in xy:
            return "D"
        if "A" in xy:
            return "A"
        if "U" in xy:
            return "!"
        return "M"

    def _numstat(self, project: Project) -> dict[str, tuple[int, int]]:
        result = self._git(project, ["diff", "--numstat", "-z", "HEAD"])
        if result.returncode != 0:
            result = self._git(project, ["diff", "--numstat", "-z"])
        stats: dict[str, tuple[int, int]] = {}
        chunks = result.stdout.split("\0")
        index = 0
        while index < len(chunks):
            chunk = chunks[index]
            index += 1
            if not chunk:
                continue
            parts = chunk.split("\t")
            if len(parts) < 3:
                continue
            added, removed, path = parts[0], parts[1], parts[2]
            if path == "" and index < len(chunks):
                path = chunks[index]
                index += 1
            try:
                stats[path] = (int(added), int(removed))
            except ValueError:
                stats[path] = (0, 0)
        return stats

    def git_diff(self, project_id: str, path: str | None = None, *, staged: bool = False) -> dict[str, Any]:
        project = self.get(project_id)
        if not self.is_git_repo(project_id):
            raise PimacError(ErrorCode.GIT_NOT_REPO, "该项目不是 git 仓库。", details={"projectId": project_id})
        args = ["diff", "--no-color"]
        if staged:
            args.append("--cached")
        if path:
            target = resolve_project_relative(project.path, path)
            args.extend(["--", to_posix_relative(project.path, target)])
        result = self._git(project, args)
        lines = result.stdout.splitlines()
        truncated = len(lines) > self._max_diff_lines
        if truncated:
            lines = lines[: self._max_diff_lines]
        return {
            "projectId": project_id,
            "path": path or "",
            "staged": staged,
            "truncated": truncated,
            "lineCount": len(lines),
            "diff": "\n".join(lines),
        }

    # ---- worktree -------------------------------------------------------
    def worktree_list(self, project_id: str) -> dict[str, Any]:
        project = self.get(project_id)
        result = self._git(project, ["worktree", "list", "--porcelain"])
        if result.returncode != 0:
            raise PimacError(ErrorCode.GIT_NOT_REPO, "该项目不是 git 仓库。", details={"projectId": project_id})
        items: list[dict[str, Any]] = []
        current: dict[str, Any] = {}
        for line in result.stdout.splitlines():
            if not line.strip():
                if current:
                    items.append(current)
                    current = {}
                continue
            key, _, value = line.partition(" ")
            if key == "worktree":
                current["path"] = value
            elif key == "HEAD":
                current["head"] = value
            elif key == "branch":
                current["branch"] = value
            elif key == "bare":
                current["bare"] = True
            elif key == "detached":
                current["detached"] = True
        if current:
            items.append(current)
        return {"projectId": project_id, "worktrees": items}

    def worktree_remove(self, project_id: str, target: str, *, actor: str = "picore") -> dict[str, Any]:
        project = self.get(project_id)
        if not target:
            raise PimacError(ErrorCode.BAD_REQUEST, "必须指定要移除的 worktree 路径。")
        resolved = Path(os.path.realpath(Path(target).expanduser()))
        # 只允许移除本项目之外的 worktree（不含 --force，避免丢弃未提交改动）
        if resolved == project.path:
            raise PimacError(ErrorCode.BAD_REQUEST, "不能移除当前项目主工作树。")
        result = self._git(project, ["worktree", "remove", str(resolved)], actor=actor)
        if result.returncode != 0:
            stderr = result.stderr.strip()
            if "modified or untracked" in stderr or "contains modified" in stderr:
                raise PimacError(
                    ErrorCode.GIT_WORKTREE_DIRTY,
                    "该 worktree 存在未提交改动，已拒绝移除（不加 --force）。",
                    details={"path": str(resolved)},
                )
            raise PimacError(ErrorCode.INTERNAL_ERROR, f"移除失败：{stderr[:300]}")
        return {"projectId": project_id, "removed": str(resolved)}

    # ---- 直接命令（白名单）---------------------------------------------
    def run_readonly_git(self, project_id: str, args: Sequence[str], *, actor: str) -> dict[str, Any]:
        """只读 git 命令的受控入口：仅允许固定子命令形态，argv 直传。"""
        allowed_prefixes = (
            ("status",),
            ("diff",),
            ("log",),
            ("worktree", "list"),
            ("rev-parse",),
        )
        args = list(args)
        if not any(tuple(args[: len(prefix)]) == prefix for prefix in allowed_prefixes):
            raise PimacError(
                ErrorCode.BAD_REQUEST,
                "该 git 子命令不在 PiCore 只读白名单内。",
                details={"args": args},
            )
        project = self.get(project_id)
        result = self._git(project, args, actor=actor)
        return {"returncode": result.returncode, "stdout": result.stdout, "stderr": result.stderr}


def ensure_git_available() -> bool:
    return shutil.which("git") is not None
