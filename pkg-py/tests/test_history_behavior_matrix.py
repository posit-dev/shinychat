# Cross-language conversation-lifecycle behavior matrix for the v2
# exchange-tree history engine.
#
# The cases are defined once in tests/shared/history-behavior-matrix.json
# and consumed here plus the R port (via the vendored copy at
# pkg-r/tests/testthat/fixtures/, kept in sync by `make r-sync-fixtures`).
# Both runners consume identical bytes and pin the same vocabulary:
# each seed conversation is one settled exchange (the native admission of
# user message "hello", then the settled response "echo: hello",
# automatic titling off), `$active`/`$first` are the seeded ids,
# `$missing` is the literal id "does-not-exist", and no op may be
# refused or raise.
#
# Two cases from the v1 matrix retire here. The edit case is CHANGED for
# v2: node-first edits create siblings, which is covered natively by
# test_history_node_first*.py (R: test-chat_history_v2_edit.R). The
# navigate-without-siblings case is dropped: with no destination, the
# languages genuinely disagree (R refuses, Python returns or raises
# depending on the exchange state), and navigation is covered natively
# and inventoried by leaf F.
#
# The engine-independent rename/delete/switch/new guards are pinned
# natively in test_history_controller.py as fast direct pins; this matrix
# re-shares them across languages by driving the full v2 paths.

from __future__ import annotations

import copy
import json
from collections.abc import Callable
from pathlib import Path
from typing import Any, cast

import pytest
from shinychat._chat_transcript import ChatTranscript, TranscriptEntry
from shinychat._history_store import InMemoryConversationStore
from test_history_controller import (
    _FakeAdapter,
    _FakeChat,
    _make_controller,
    _sent,
    _stored_message,
    part,
)

MATRIX_PATH = (
    Path(__file__).resolve().parents[2]
    / "tests"
    / "shared"
    / "history-behavior-matrix.json"
)
MATRIX: dict[str, Any] = json.loads(MATRIX_PATH.read_text(encoding="utf-8"))

_KNOWN_OPS = ("rename", "delete", "select", "new")
_KNOWN_EXPECT = (
    "active",
    "active_unchanged",
    "active_matches_stored",
    "active_title",
    "active_title_source",
    "stored_ids",
    "stored",
)
_MISSING_ID = "does-not-exist"


def test_behavior_matrix_shape() -> None:
    """The fixture is the shared v2 matrix, well-formed on its face."""
    assert MATRIX["schema_version"] == 2
    names = [cast(str, case["name"]) for case in MATRIX["cases"]]
    assert len(names) == len(set(names)), "case names must be unique"
    for case in MATRIX["cases"]:
        assert case["operation"]["op"] in _KNOWN_OPS, case["name"]
        assert set(case["expect"]) <= set(_KNOWN_EXPECT), case["name"]


def _resolve_id(placeholder: Any, ids: dict[str, str]) -> str | None:
    """Map a fixture id placeholder to the run's concrete id."""
    if placeholder is None:
        return None
    if placeholder == "$active":
        return ids["active"]
    if placeholder == "$first":
        return ids["first"]
    if placeholder == "$missing":
        return _MISSING_ID
    return cast(str, placeholder)


async def _seed_one_exchange(
    controller: Any,
    adapter: _FakeAdapter,
    transcript: ChatTranscript,
    *,
    text: str,
    stream_seq: int,
) -> None:
    """Drive one full exchange through the production capture path."""
    adapter.set_turns_json([{"role": "user", "content": text}])
    exchange_id = await transcript.record_accepted_input_and_notify(
        _stored_message("user", text)
    )
    adapter.set_turns_json(
        [
            {"role": "user", "content": text},
            {"role": "assistant", "content": f"echo: {text}"},
        ]
    )
    stream_id = f"behavior-stream-{stream_seq}"
    await transcript.start_stream(
        stream_id=stream_id,
        entry=TranscriptEntry(
            message=_stored_message("assistant", f"echo: {text}")
        ),
        owner_task=None,
        exchange_id=exchange_id,
        send=_sent,
    )
    await transcript.end_stream(
        stream_id=stream_id, status=None, error=None, send=_sent
    )
    await controller.on_response()


async def _seed_conversations(
    case: dict[str, Any],
    controller: Any,
    adapter: _FakeAdapter,
    transcript: ChatTranscript,
) -> dict[str, str]:
    """Seed the case's conversations; return the seeded ids."""
    ids: dict[str, str] = {}
    count = cast(int, case["seed"]["conversations"])
    assert count in (1, 2), case["name"]
    for index in range(count):
        if index > 0:
            await controller.new_chat()
        await _seed_one_exchange(
            controller,
            adapter,
            transcript,
            text="hello",
            stream_seq=index,
        )
        record = controller._exchange_recorder.record
        assert record is not None, case["name"]
        if index == 0:
            ids["first"] = record.id
        ids["active"] = record.id
    return ids


async def run_case(
    case: dict[str, Any],
    *,
    after_op: Callable[[Any], None] | None = None,
) -> None:
    """Run one matrix case through the production v2 code paths.

    `after_op` is a hook for the discrimination tests: it runs right after
    the op with the fake chat, so a test can simulate a refusal reaching the
    wire.

    The controller runs with the real exchange recorder and an
    InMemoryConversationStore, and the exchange is driven only through
    the transcript's production capture callbacks -- no test-side
    bypasses of capture or restore.
    """
    adapter = _FakeAdapter()
    adapter.turns = []  # fresh client context, like a real first exchange
    store = InMemoryConversationStore()
    controller, _ = _make_controller(store=store, adapter=adapter)
    recorder = controller._exchange_recorder
    transcript = ChatTranscript(
        on_accepted_input=recorder.accepted_input,
        on_stream_started=recorder.stream_started,
        on_stream_finished=recorder.stream_finished,
    )

    ids = await _seed_conversations(case, controller, adapter, transcript)

    # The op runs against a settled exchange, never an open stream.
    record = recorder.record
    assert record is not None, case["name"]
    assert record.active_leaf is not None, case["name"]
    assert record.nodes[record.active_leaf].status == "ok", case["name"]

    expected = case["expect"]
    before_dump = (
        record.model_dump(mode="json")
        if "active_unchanged" in expected
        else None
    )

    chat = cast(_FakeChat, controller.chat)
    # Only the op's own wire traffic belongs to the refusal check.
    chat.actions.clear()

    operation = case["operation"]
    op = operation["op"]
    target = _resolve_id(operation.get("target"), ids)
    if op == "rename":
        await controller.rename(cast(str, target), operation["title"])
    elif op == "delete":
        await controller.delete(cast(str, target))
    elif op == "select":
        await controller.switch_to(cast(str, target))
    elif op == "new":
        await controller.new_chat()
    else:
        raise AssertionError(f"{case['name']}: unknown op {op!r}")

    if after_op is not None:
        after_op(chat)
    # No op may be refused: the transition wire carries no rejection (R's
    # runner holds the same check). This runner calls the controller
    # directly, so a real refusal (`_ResubmitRejected`) would surface as an
    # exception above, not as a wire action: the check is a parity guard
    # against a controller that starts emitting rejections itself, not
    # proof that the input-effect skeleton never refuses.
    assert not [
        action
        for action in chat.actions
        if action.get("type") == "history_transition_rejected"
    ], f"{case['name']}: the op was refused"

    if "active" in expected:
        assert controller._active_id_now() == _resolve_id(
            expected["active"], ids
        ), f"{case['name']}: active id"
    if "active_unchanged" in expected:
        assert recorder.record is not None, case["name"]
        assert recorder.record.model_dump(mode="json") == before_dump, (
            f"{case['name']}: the active record changed"
        )
    if "active_matches_stored" in expected:
        active_id = controller._active_id_now()
        assert active_id is not None, case["name"]
        stored = await store.get(part(), cast(str, active_id))
        assert stored is not None, case["name"]
        assert recorder.record == stored, (
            f"{case['name']}: the active record drifted from its stored copy"
        )
    if "active_title" in expected:
        assert recorder.record is not None, case["name"]
        assert recorder.record.title == expected["active_title"], (
            f"{case['name']}: active title"
        )
    if "active_title_source" in expected:
        assert recorder.record is not None, case["name"]
        assert (
            recorder.record.title_source == expected["active_title_source"]
        ), f"{case['name']}: active title source"
    if "stored_ids" in expected:
        actual_ids = sorted(str(m.id) for m in await store.list(part()))
        expected_ids = sorted(
            cast(str, _resolve_id(conversation_id, ids))
            for conversation_id in expected["stored_ids"]
        )
        assert actual_ids == expected_ids, f"{case['name']}: stored ids"
    if "stored" in expected:
        for placeholder, fields in expected["stored"].items():
            stored = await store.get(
                part(), cast(str, _resolve_id(placeholder, ids))
            )
            assert stored is not None, f"{case['name']}: {placeholder} stored"
            assert stored.title == fields["title"], (
                f"{case['name']}: {placeholder} stored title"
            )
            assert stored.title_source == fields["title_source"], (
                f"{case['name']}: {placeholder} stored title source"
            )


@pytest.mark.anyio
@pytest.mark.parametrize(
    "case", MATRIX["cases"], ids=lambda case: cast(str, case["name"])
)
async def test_behavior_matrix_case(case: dict[str, Any]) -> None:
    await run_case(case)


@pytest.mark.anyio
async def test_behavior_matrix_runner_rejects_a_mutated_active_title() -> None:
    """Negative discrimination: a wrong expectation must fail the runner."""
    case = copy.deepcopy(MATRIX["cases"][0])
    assert "active_title" in case["expect"]
    case["expect"]["active_title"] = "mutated expectation"
    with pytest.raises(AssertionError, match="active title"):
        await run_case(case)


@pytest.mark.anyio
async def test_behavior_matrix_runner_rejects_a_refused_op() -> None:
    """Negative discrimination: a refusal on the wire must fail the runner."""
    case = copy.deepcopy(MATRIX["cases"][0])

    def refuse(chat: Any) -> None:
        chat.actions.append({"type": "history_transition_rejected"})

    with pytest.raises(AssertionError, match="was refused"):
        await run_case(case, after_op=refuse)
