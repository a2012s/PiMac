"""命令翻译查表（FR-403）：把 shell 命令翻译成一句人话，未识别命令原样展示。"""

from __future__ import annotations

from .translate import (
    RULES_PATH,
    load_rules,
    rule_count,
    summarize_for_permission,
    translate_command,
)

__all__ = [
    "RULES_PATH",
    "load_rules",
    "rule_count",
    "summarize_for_permission",
    "translate_command",
]
