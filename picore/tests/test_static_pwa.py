"""PWA 静态托管回归：内置自检页 ↔ 已装构建产物 的切换与边界。

覆盖本轮改动：
- ``/``、``/index.html``、``/manifest.webmanifest``、``/sw.js`` 在静态目录里有
  构建产物时优先送产物，没有时回落内置自检页（此前只能回落，PWA 装不上）；
- Vite ``base="."`` 生成的 index.html 用相对路径引用资源，从 ``/`` 打开会落到
  ``/assets/*`` 与 ``/icons/*``，故这两个前缀必须一并托管；
- 路径越界 403、``.svg`` 一律 404（PRD FR-504）。

夹具只改模块常量 ``STATIC_ROOT`` 指向 tmp_path，不碰仓库里真实的 static 目录。
"""

from __future__ import annotations

from pathlib import Path

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from picore.api import static as static_module


@pytest.fixture()
def static_root(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """空的静态目录（等价于「没装 PWA 产物」）。"""
    root = tmp_path / "static"
    monkeypatch.setattr(static_module, "STATIC_ROOT", root)
    return root


@pytest.fixture()
def client(static_root: Path) -> TestClient:
    app = FastAPI()
    app.include_router(static_module.create_static_router())
    return TestClient(app)


def _install_artifacts(root: Path) -> None:
    """铺一份最小构建产物，目录结构与 web/dist 一致。"""
    (root / "assets").mkdir(parents=True, exist_ok=True)
    (root / "icons").mkdir(parents=True, exist_ok=True)
    (root / "index.html").write_text(
        '<!doctype html><html><head><title>PiMac 手机端</title>'
        '<link rel="manifest" href="./manifest.webmanifest" />'
        '<script type="module" src="./assets/index-abc.js"></script></head>'
        "<body><div id=root></div></body></html>",
        encoding="utf-8",
    )
    (root / "manifest.webmanifest").write_text(
        '{"name":"PiMac 手机端","short_name":"PiMac","start_url":"./","display":"standalone"}',
        encoding="utf-8",
    )
    (root / "sw.js").write_text("self.addEventListener('install', () => {});", encoding="utf-8")
    (root / "assets" / "index-abc.js").write_text("console.log('pwa');", encoding="utf-8")
    (root / "assets" / "index-abc.css").write_text("#root{height:100%}", encoding="utf-8")
    (root / "icons" / "icon-192.png").write_bytes(b"\x89PNG\r\n\x1a\nfake")
    (root / "icons" / "icon.svg").write_text("<svg/>", encoding="utf-8")


# --------------------------------------------------------------------------
# 未安装产物：回落内置自检页
# --------------------------------------------------------------------------
def test_index_falls_back_to_builtin_page_when_no_artifacts(
    client: TestClient, static_root: Path
) -> None:
    assert not static_root.exists()
    response = client.get("/")
    assert response.status_code == 200
    assert "PiCore 自检" in response.text


def test_manifest_and_sw_fall_back_to_builtin(client: TestClient) -> None:
    manifest = client.get("/manifest.webmanifest")
    assert manifest.status_code == 200
    assert manifest.json()["name"] == "PiCore 自检"

    worker = client.get("/sw.js")
    assert worker.status_code == 200
    assert "addEventListener" in worker.text


def test_static_prefix_reports_not_installed(client: TestClient) -> None:
    response = client.get("/static/index.html")
    assert response.status_code == 404
    assert response.json()["error"]["code"] == "NOT_FOUND"


# --------------------------------------------------------------------------
# 已安装产物：优先送 PWA
# --------------------------------------------------------------------------
def test_index_serves_built_pwa(client: TestClient, static_root: Path) -> None:
    _install_artifacts(static_root)

    for path in ("/", "/index.html"):
        response = client.get(path)
        assert response.status_code == 200
        assert "PiMac 手机端" in response.text
        # 相对资源引用必须原样保留，否则 /assets/* 与 /icons/* 会 404
        assert "./assets/index-abc.js" in response.text
        assert "./manifest.webmanifest" in response.text


def test_manifest_and_sw_served_from_artifacts(client: TestClient, static_root: Path) -> None:
    _install_artifacts(static_root)

    manifest = client.get("/manifest.webmanifest")
    assert manifest.status_code == 200
    assert manifest.json()["short_name"] == "PiMac"
    assert manifest.headers["content-type"].startswith("application/manifest+json")

    worker = client.get("/sw.js")
    assert worker.status_code == 200
    assert "install" in worker.text


def test_assets_and_icons_are_mounted_at_root(client: TestClient, static_root: Path) -> None:
    _install_artifacts(static_root)

    js = client.get("/assets/index-abc.js")
    assert js.status_code == 200
    assert "console.log" in js.text
    assert js.headers["content-type"].startswith("text/javascript")

    css = client.get("/assets/index-abc.css")
    assert css.status_code == 200

    png = client.get("/icons/icon-192.png")
    assert png.status_code == 200
    assert png.content.startswith(b"\x89PNG")


def test_static_prefix_still_serves_artifacts(client: TestClient, static_root: Path) -> None:
    _install_artifacts(static_root)

    response = client.get("/static/assets/index-abc.js")
    assert response.status_code == 200
    assert "console.log" in response.text


def test_svg_is_rejected_even_when_present(client: TestClient, static_root: Path) -> None:
    _install_artifacts(static_root)

    assert (static_root / "icons" / "icon.svg").is_file()
    for path in ("/icons/icon.svg", "/static/icons/icon.svg"):
        response = client.get(path)
        assert response.status_code == 404, path
        assert response.json()["error"]["code"] == "NOT_FOUND"


def test_missing_artifact_is_404_not_500(client: TestClient, static_root: Path) -> None:
    _install_artifacts(static_root)

    response = client.get("/assets/nope.js")
    assert response.status_code == 404
    assert response.json()["error"]["code"] == "NOT_FOUND"


# --------------------------------------------------------------------------
# 路径安全：越界拒绝（函数级，避免 httpx 先规范化 URL）
# --------------------------------------------------------------------------
@pytest.mark.parametrize(
    "rel",
    ["../secret.txt", "../../etc/passwd", "assets/../../outside.txt"],
)
def test_resolve_rejects_escape(static_root: Path, rel: str) -> None:
    _install_artifacts(static_root)
    (static_root.parent / "outside.txt").write_text("leak", encoding="utf-8")

    target, error = static_module._resolve_under_static(rel)
    assert target is None
    assert error is not None
    assert error.status_code == 403
    assert b"PATH_ESCAPE" in error.body


def test_resolve_accepts_inside_path(static_root: Path) -> None:
    _install_artifacts(static_root)

    target, error = static_module._resolve_under_static("assets/index-abc.js")
    assert error is None
    assert target is not None
    assert target.name == "index-abc.js"


def test_no_artifacts_means_no_file_response(static_root: Path) -> None:
    assert static_module._file_response("index.html") is None
    assert static_module._file_response("manifest.webmanifest") is None
    assert static_module._file_response("sw.js") is None
