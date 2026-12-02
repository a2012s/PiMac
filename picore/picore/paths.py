"""路径安全校验的公共实现。

导出 HTML 的落点同时被 WS 控制面和 REST 端点使用（GUI 走 REST、CLI 走 WS），
两边必须用**同一套**校验，否则换个入口就能写到项目目录外。这里收一份。
"""

from __future__ import annotations

from pathlib import Path
from typing import Any

from .errors import ErrorCode, PimacError


def resolve_export_path(project_path: Path | str, raw: Any) -> str | None:
    """导出的 HTML 只允许落在项目目录内（FR-504 路径前缀校验）；不传则交给 pi 决定。"""
    if raw is None or str(raw).strip() == "":
        return None
    candidate = Path(str(raw)).expanduser()
    if not candidate.is_absolute():
        raise PimacError(ErrorCode.BAD_REQUEST, "导出路径必须是绝对路径。")
    root = Path(project_path).resolve()
    resolved = candidate.resolve()
    if resolved != root and root not in resolved.parents:
        raise PimacError(
            ErrorCode.BAD_REQUEST,
            "导出路径必须位于项目目录内。",
            details={"path": str(resolved), "project": str(root)},
        )
    if resolved.suffix.lower() not in {".html", ".htm"}:
        resolved = resolved.with_suffix(".html")
    return str(resolved)
