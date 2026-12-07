# Shared displayed-history contract for exchange-tree records.
#
# Defined once in tests/shared/history-display-contract-matrix.json and
# consumed here and by pkg-r/tests/testthat/test-chat_history_display_contract.R
# (via the vendored copy kept in sync by `make r-sync-fixtures`).
#
# A node's `input` is the sole owner of the user's row and `messages` hold only
# what followed, so the replayed display is each path node's input (when
# present) then its messages, and an input row takes one display index. The
# fixture's display deliberately differs from its model turns.

from __future__ import annotations

import copy
import json
from pathlib import Path
from typing import Any

from shinychat._history_types import ConversationRecordV2

MATRIX_PATH = (
    Path(__file__).resolve().parents[2]
    / "tests"
    / "shared"
    / "history-display-contract-matrix.json"
)
MATRIX: dict[str, Any] = json.loads(MATRIX_PATH.read_text(encoding="utf-8"))


def _text(segment: Any) -> str:
    return segment["content"] if isinstance(segment, dict) else segment.content


def _observed(case: dict[str, Any]) -> dict[str, Any]:
    """Replay order and visible input indices, as the controller computes."""
    record = ConversationRecordV2.model_validate(case["record"])
    display: list[list[str]] = []
    for node_id in record.path_node_ids():
        node = record.nodes[node_id]
        if node.input is not None:
            display.append(["user", _text(node.input.segments[0])])
        for message in node.messages:
            stored = message.as_stored_message()
            display.append([stored.role, _text(stored.segments[0])])
    return {
        "display": display,
        "visible_inputs": dict(record.iter_visible_inputs()),
    }


def test_display_contract_matches_the_recorded_cases() -> None:
    assert len(MATRIX["cases"]) >= 2
    for case in MATRIX["cases"]:
        assert _observed(case) == case["expect"], case["name"]


def test_display_contract_negative_control_fails_on_a_mutated_display() -> None:
    control = MATRIX["negative_control"]
    case = next(c for c in MATRIX["cases"] if c["name"] == control["case"])
    mutated = copy.deepcopy(case["expect"])
    mutated["display"][control["mutation"]["display_index"]][1] = control[
        "mutation"
    ]["text"]
    assert _observed(case) != mutated
    # Restored, the same case passes.
    assert _observed(case) == case["expect"]
