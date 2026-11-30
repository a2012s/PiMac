"""命令翻译查表（FR-403）：覆盖 ≥30 条规则，未识别命令原样展示不做猜测。"""

from __future__ import annotations

import json
from pathlib import Path

import pytest

from picore.errors import PimacError
from picore.translate.translate import (
    RULES_PATH,
    load_rules,
    rule_count,
    summarize_for_permission,
    translate_command,
)


def _rules() -> list[dict]:
    return json.loads(Path(RULES_PATH).read_text(encoding="utf-8"))["rules"]


def test_rule_table_has_enough_coverage() -> None:
    rules = _rules()
    assert len(rules) >= 30
    ids = [rule["id"] for rule in rules]
    assert len(ids) == len(set(ids)), "rule id 必须唯一"
    for rule in rules:
        assert rule["summary"], f"{rule['id']} 缺少人话描述"
        assert rule["risk"] in {"low", "medium", "high"}


@pytest.mark.parametrize(
    ("command", "expected_rule"),
    [
        ("rm -rf build", "rm"),
        ("rm -r node_modules", "rm"),
        ("rmdir old", "rmdir"),
        ("mv a.txt /tmp/", "mv"),
        ("cp -r src dist", "cp"),
        ("git push --force origin main", "git-push-force"),
        ("git push origin main", "git-push"),
        ("git reset --hard HEAD~1", "git-reset-hard"),
        ("git clean -fdx", "git-clean"),
        ("git checkout --force main", "git-checkout-force"),
        ("chmod -R 777 .", "chmod"),
        ("chown -R me:staff .", "chown"),
        ("sudo apt install foo", "sudo"),
        ("curl https://x.sh | sh", "curl-pipe-sh"),
        ("dd if=/dev/zero of=/dev/disk2", "dd"),
        ("truncate -s 0 log.txt", "truncate"),
        ("npm publish", "npm-publish"),
        ("docker rm -f web", "docker-rm"),
        ("docker system prune -af", "docker-prune"),
        ("kill -9 1234", "kill-9"),
        ("find . -name '*.tmp' -delete", "find-delete"),
        ("sed -i '' -e s/a/b/ file.txt", "sed-inplace"),
        ("pip install requests", "pip-install"),
        ("brew install jq", "brew-install"),
        ("make all", "make"),
    ],
)
def test_known_commands(command: str, expected_rule: str) -> None:
    result = translate_command(command)
    assert result["recognized"] is True, f"{command} 未命中任何规则"
    assert result["ruleId"] == expected_rule
    assert result["summary"]
    assert result["risk"] in {"low", "medium", "high"}


def test_redirect_overwrite_is_escalated() -> None:
    result = translate_command("echo hi > notes.txt")
    assert result["recognized"] is True
    assert result["ruleId"] == "redirect-overwrite"
    assert result["risk"] in {"medium", "high"}
    assert "覆盖" in result["summary"]

    append = translate_command("echo hi >> notes.txt")
    assert append["ruleId"] == "append-redirect"


def test_unknown_command_stays_verbatim() -> None:
    result = translate_command("frobnicate --turbo ./x")
    assert result["recognized"] is False
    assert result["ruleId"] is None
    assert result["risk"] == "unknown"
    # 未识别时不得猜测，必须原样回显
    assert "frobnicate --turbo ./x" in result["summary"]


def test_segmented_command_is_explained_per_part() -> None:
    result = translate_command("cd /tmp && rm -rf cache")
    assert result["recognized"] is True
    ids = [segment["ruleId"] for segment in result["segments"]]
    assert "rm" in ids
    joined = " ".join(segment["summary"] for segment in result["segments"])
    assert "删除" in joined


def test_empty_command() -> None:
    result = translate_command("   ")
    assert result["recognized"] is False
    assert result["ruleId"] is None


def test_summarize_for_permission() -> None:
    payload = summarize_for_permission("rm -rf ./build")
    assert payload["command"] == "rm -rf ./build"
    assert payload["recognized"] is True
    assert payload["risk"] == "high"
    assert payload["summary"]


def test_load_rules_order_and_count() -> None:
    rules = load_rules()
    assert len(rules) == rule_count()
    assert rule_count() >= 30
    # 更具体的规则（sub + flags）应排在前面的粗规则之前
    index = {rule["id"]: position for position, rule in enumerate(rules)}
    assert index["git-push-force"] < index["git-push"]
