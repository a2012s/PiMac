"""把会话 HTML 上传成 GitHub **secret** gist —— pi ``/share`` 的等价实现。

pi 的 ``/share`` 走 ``gh gist create --public=false``，本模块只做同一件事：检查
``gh`` 是否可用、把导出文件交给它上传、从 stdout 里取回 gist URL。

调用边界：本模块只被 ``ProjectRuntime.share_session(..., upload=True)`` 使用。默认
路径（``upload=False``）只把 HTML 导出到本机，不上传任何东西——分享＝用户自己把
文件发出去，与「不引入第三方中继」的约束一致；macOS 客户端也因此不提供一键 gist
入口。本模块不做任何隐式调用。

安全边界：
- 只上传调用方已经导出到磁盘的**单个文件**，不接受任意命令串；
- ``gh`` 通过 ``shutil.which`` 定位，参数以列表形式传入（无 shell 解释）；
- 失败时把 ``gh`` 的 stderr 收敛成一句人类可读提示，不回传完整环境信息。
"""

from __future__ import annotations

import re
import shutil
import subprocess
from pathlib import Path
from typing import Any, Callable

from .errors import ErrorCode, PimacError

#: ``gh`` 单次上传的等待上限：大会话的 HTML 通常几百 KB，60s 足够。
GIST_TIMEOUT = 60.0
_GIST_URL_RE = re.compile(r"https://gist\.github\.com/[^\s]+")


def gh_available(which: Callable[[str], str | None] = shutil.which) -> bool:
    return which("gh") is not None


def create_gist(
    html_path: str | Path,
    *,
    description: str = "",
    timeout: float = GIST_TIMEOUT,
    which: Callable[[str], str | None] = shutil.which,
    runner: Callable[..., Any] | None = None,
) -> dict[str, Any]:
    """把 ``html_path`` 上传为 secret gist，返回 ``{"url", "id", "path"}``。"""
    path = Path(html_path).expanduser()
    if not path.is_file():
        raise PimacError(
            ErrorCode.BAD_REQUEST,
            "导出文件不存在，无法分享。",
            details={"path": str(path)},
        )
    binary = which("gh")
    if not binary:
        raise PimacError(
            ErrorCode.BAD_REQUEST,
            "未安装 GitHub CLI（gh），无法创建 Gist 分享链接。",
            details={"hint": "brew install gh && gh auth login"},
        )
    argv = [binary, "gist", "create", "--public=false"]
    if description:
        argv += ["--desc", description]
    argv.append(str(path))
    run = runner or subprocess.run
    try:
        completed = run(argv, capture_output=True, text=True, timeout=timeout, check=False)
    except subprocess.TimeoutExpired as exc:
        raise PimacError(
            ErrorCode.RPC_TIMEOUT,
            f"gh gist create 在 {timeout:.0f}s 内没有完成。",
            details={"path": str(path)},
        ) from exc
    except OSError as exc:
        raise PimacError(
            ErrorCode.INTERNAL_ERROR,
            f"无法执行 gh：{exc}",
            details={"path": str(path)},
        ) from exc

    stdout = getattr(completed, "stdout", "") or ""
    stderr = getattr(completed, "stderr", "") or ""
    returncode = int(getattr(completed, "returncode", 1) or 0)
    match = _GIST_URL_RE.search(stdout)
    if returncode != 0 or not match:
        detail = " ".join(stderr.split())[:300] or " ".join(stdout.split())[:300]
        raise PimacError(
            ErrorCode.INTERNAL_ERROR,
            f"gh gist create 失败：{detail or '未知错误'}",
            details={"exitCode": returncode, "path": str(path)},
        )
    url = match.group(0)
    return {"url": url, "id": url.rstrip("/").rsplit("/", 1)[-1], "path": str(path)}
