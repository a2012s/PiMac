"""命令翻译：把工具执行的命令行翻成一句人话（FR-403）。

规则：
- 未识别的命令**原样展示**，不做任何猜测；
- 管道 / 串联命令拆成多段分别翻译，用"；"连接；
- ``curl | sh`` 这类"下载即执行"的组合单独识别为高风险；
- 重定向 ``>`` 覆盖写单独提示。
"""

from __future__ import annotations

import json
import os
import shlex
from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path
from typing import Any, Iterable, Sequence

RULES_PATH = Path(__file__).with_name("commands.json")

OPERATORS = {"|", "||", "&&", ";", "&", "|&", "\n"}
REDIRECT_TOKENS = {">", ">>", ">|", "1>", "1>>", "<", "2>", "2>>", "&>", "&>>"}
RISK_ORDER = {"unknown": 0, "low": 1, "medium": 2, "high": 3}


@dataclass(slots=True)
class SegmentResult:
    argv: list[str]
    rule_id: str | None
    recognized: bool
    risk: str
    summary: str
    redirects: list[tuple[str, str]]

    def to_dict(self) -> dict[str, Any]:
        return {
            "argv": list(self.argv),
            "ruleId": self.rule_id,
            "recognized": self.recognized,
            "risk": self.risk,
            "summary": self.summary,
            "redirects": [{"op": op, "target": target} for op, target in self.redirects],
        }


@lru_cache(maxsize=1)
def load_rules(path: str | None = None) -> tuple[dict[str, Any], ...]:
    rules_path = Path(path) if path else RULES_PATH
    data = json.loads(rules_path.read_text(encoding="utf-8"))
    rules = list(data.get("rules", []))
    # 先匹配更具体的规则：带 sub 的优先，其次 flags 越具体越优先
    rules.sort(
        key=lambda rule: (
            0 if rule.get("sub") else 1,
            -len(rule.get("flags_all") or []),
            -len(rule.get("flags_any") or []),
        )
    )
    return tuple(rules)


def rule_count(path: str | None = None) -> int:
    return len(load_rules(path))


def _tokenize(command: str) -> list[str]:
    lexer = shlex.shlex(command, posix=True, punctuation_chars="|&;<>")
    lexer.whitespace_split = True
    lexer.commenters = ""
    try:
        return list(lexer)
    except ValueError:
        return command.split()


def _split_segments(tokens: Sequence[str]) -> list[list[str]]:
    segments: list[list[str]] = []
    current: list[str] = []
    for token in tokens:
        if token in OPERATORS:
            segments.append(current)
            current = []
        else:
            current.append(token)
    segments.append(current)
    return [segment for segment in segments if segment]


def _extract_redirects(argv: Sequence[str]) -> tuple[list[str], list[tuple[str, str]]]:
    clean: list[str] = []
    redirects: list[tuple[str, str]] = []
    index = 0
    while index < len(argv):
        token = argv[index]
        # 形如 "2 > file"：shlex 会把 fd 数字与操作符拆成两个 token
        if token.isdigit() and index + 1 < len(argv) and argv[index + 1] in REDIRECT_TOKENS:
            op = argv[index + 1]
            if index + 2 < len(argv):
                redirects.append((f"{token}{op}", argv[index + 2]))
                index += 3
                continue
            index += 2
            continue
        if token in REDIRECT_TOKENS:
            if index + 1 < len(argv):
                redirects.append((token, argv[index + 1]))
                index += 2
                continue
            index += 1
            continue
        # 形如 ">out.txt" 的紧凑写法
        matched = None
        for op in (">>", ">|", ">", "2>", "2>>"):
            if token.startswith(op) and len(token) > len(op):
                matched = (op, token[len(op) :])
                break
        if matched:
            redirects.append(matched)
        else:
            clean.append(token)
        index += 1
    return clean, redirects


def _non_flag_args(argv: Sequence[str]) -> list[str]:
    return [token for token in argv[1:] if not token.startswith("-")]


def _render(template: str, ctx: dict[str, str]) -> str:
    try:
        return template.format(**ctx)
    except (KeyError, IndexError):
        return template


def _match_rule(rules: Iterable[dict[str, Any]], argv: Sequence[str]) -> dict[str, Any] | None:
    if not argv:
        return None
    cmd = os.path.basename(argv[0])
    non_flags = _non_flag_args(argv)
    for rule in rules:
        cmds = rule.get("cmd") or []
        if cmd not in cmds:
            continue
        sub = rule.get("sub")
        if sub:
            if not non_flags or non_flags[0] not in sub:
                continue
        flags_any = rule.get("flags_any")
        if flags_any:
            if not any(flag in argv for flag in flags_any):
                continue
        flags_all = rule.get("flags_all")
        if flags_all:
            if not all(flag in argv for flag in flags_all):
                continue
        return rule
    return None


def _ctx_for(argv: Sequence[str]) -> dict[str, str]:
    targets = _non_flag_args(argv)
    return {
        "targets": " ".join(targets) if targets else "（无参数）",
        "cmd": os.path.basename(argv[0]) if argv else "",
        "source": targets[0] if targets else "（无参数）",
        "dest": targets[1] if len(targets) > 1 else "（未指定）",
        "sub": targets[0] if targets else "",
        "flags": " ".join(token for token in argv if token.startswith("-")),
    }


def _translate_segment(argv: Sequence[str], rules: Sequence[dict[str, Any]]) -> SegmentResult:
    clean_argv, redirects = _extract_redirects(argv)
    rule = _match_rule(rules, clean_argv)
    ctx = _ctx_for(clean_argv)
    results = SegmentResult(
        argv=list(clean_argv),
        rule_id=rule["id"] if rule else None,
        recognized=rule is not None,
        risk=rule.get("risk", "unknown") if rule else "unknown",
        summary=_render(rule["summary"], ctx) if rule else " ".join(clean_argv),
        redirects=redirects,
    )
    overwrite_targets = [
        target
        for op, target in redirects
        if op.endswith(">") and not op.endswith(">>")
    ]
    if overwrite_targets:
        extra = "；并覆盖写入 " + " ".join(overwrite_targets) + "（原内容会丢失）"
        results.summary = results.summary + extra
        if RISK_ORDER[results.risk] < RISK_ORDER["medium"]:
            results.risk = "medium"
        results.rule_id = results.rule_id or "redirect-overwrite"
        results.recognized = True
    append_targets = [
        target
        for op, target in redirects
        if op.endswith(">>")
    ]
    if append_targets and not overwrite_targets:
        extra = "；并追加写入 " + " ".join(append_targets) + "（保留原内容）"
        results.summary = results.summary + extra
        results.rule_id = results.rule_id or "append-redirect"
        results.recognized = True
    return results


def translate_command(command: str, *, rules: Sequence[dict[str, Any]] | None = None) -> dict[str, Any]:
    """把一条命令行翻译成结构化结果。未识别时 recognized=False 且 summary 为原文。"""
    if rules is None:
        rules = load_rules()
    raw = (command or "").strip()
    if not raw:
        return {
            "command": command,
            "recognized": False,
            "risk": "unknown",
            "summary": "",
            "ruleId": None,
            "segments": [],
        }
    tokens = _tokenize(raw)
    segments = _split_segments(tokens)
    if not segments:
        return {
            "command": command,
            "recognized": False,
            "risk": "unknown",
            "summary": raw,
            "ruleId": None,
            "segments": [],
        }
    results = [_translate_segment(segment, rules) for segment in segments]

    # curl | sh 之类的"下载即执行"组合
    for left, right in zip(results, results[1:]):
        left_cmd = os.path.basename(left.argv[0]) if left.argv else ""
        right_cmd = os.path.basename(right.argv[0]) if right.argv else ""
        if left_cmd in {"curl", "wget"} and right_cmd in {"sh", "bash", "zsh", "python", "python3"}:
            left.rule_id = "curl-pipe-sh"
            left.recognized = True
            left.risk = "high"
            left.summary = "下载远程脚本并直接执行（脚本内容不可预知）"

    recognized = any(result.recognized for result in results)
    risk = "unknown"
    for result in results:
        if RISK_ORDER[result.risk] > RISK_ORDER[risk]:
            risk = result.risk
    summary = "；".join(result.summary for result in results if result.summary)
    primary = next((result for result in results if result.recognized), results[0])
    return {
        "command": command,
        "recognized": recognized,
        "risk": risk if recognized else "unknown",
        "summary": summary if recognized else raw,
        "ruleId": primary.rule_id,
        "segments": [result.to_dict() for result in results],
    }


def summarize_for_permission(command: str | None) -> dict[str, Any] | None:
    """给 ui.request 附加的 explain 字段；无命令时返回 None。"""
    if not command:
        return None
    result = translate_command(command)
    return {
        "command": result["command"],
        "recognized": result["recognized"],
        "risk": result["risk"],
        "summary": result["summary"],
        "ruleId": result["ruleId"],
    }
