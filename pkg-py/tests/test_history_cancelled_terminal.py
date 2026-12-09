"""Reader support for an explicit cancelled + invalid terminal (shinychat#fd2d).

R's Stop settles the open exchange as ``cancelled`` with an explicit
``invalid`` checkpoint: the accepted input plus the display it actually
emitted (pending UI and a partial reply), no ``not_sent`` marker, no error
entry and no model or app state. Python's own live Stop captures a
``cancelled`` checkpoint when the client recorded the accepted input and an
assistant turn, and otherwise leaves this same terminal. These tests load that R-shaped
record in Python: it is a known terminal incomplete position, not an
unresolved producer, so it is browsable, reachable by sibling navigation,
renders its input and partial display without a failure footer, refuses
ordinary continuation, and offers Retry from its valid parent.
"""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import pytest
from shiny import reactive
from shinychat._chat_types import ChatMessage
from shinychat._history_controller import HistoryController
from shinychat._history_store import (
    ConversationStore,
    FileConversationStore,
    InMemoryConversationStore,
)
from shinychat._history_types import (
    TURNS_STATE_KEY,
    VALUES_STATE_KEY,
    CapturedMessage,
    ConversationRecordV2,
    StateEntry,
    new_conversation_record_v2,
    node_is_terminal_incomplete,
)
from test_chat_history import _history_updates
from test_history_controller import _stored_message
from test_history_node_first_review import (
    PARTITION,
    _assert_unaccepted,
    _contents,
    _stored,
    _view,
)

PARENT_VALUES: dict[str, Any] = {"region": "parent"}


@pytest.fixture(params=["file", "memory"])
def review_store(
    request: pytest.FixtureRequest, tmp_path: Path
) -> ConversationStore:
    if request.param == "file":
        return FileConversationStore(dir=tmp_path)
    return InMemoryConversationStore()


def _captured(role: str, text: str) -> CapturedMessage:
    return CapturedMessage.from_stored_message(
        _stored_message(role, text), icon=None
    )


def _record(*, legacy: bool = False) -> ConversationRecordV2:
    """root -> original (ok) -> {answered (ok), stopped (cancelled)}."""
    record = new_conversation_record_v2(
        id="c_review", title="Review", client_info={}
    )
    root = record.root_id
    record.nodes[root].state[TURNS_STATE_KEY] = StateEntry(
        kind="turns", version=1, mode="snapshot", data=[]
    )
    record.nodes[root].state[VALUES_STATE_KEY] = StateEntry(
        kind="values", version=1, mode="snapshot", data=PARENT_VALUES.copy()
    )
    record.open_exchange("original", _stored_message("user", "original"))
    record.append_message("original", _captured("assistant", "original reply"))
    record.finish_exchange("original", "ok", None)
    record.nodes["original"].checkpoint = "valid"
    record.nodes["original"].state[TURNS_STATE_KEY] = StateEntry(
        kind="turns",
        version=1,
        mode="delta",
        data=[
            {"role": "user", "content": "original"},
            {"role": "assistant", "content": "original reply"},
        ],
    )
    record.open_exchange("answered", _stored_message("user", "answered"))
    record.append_message("answered", _captured("assistant", "full reply"))
    record.finish_exchange("answered", "ok", None)
    record.nodes["answered"].checkpoint = "valid"
    record.nodes["answered"].state[TURNS_STATE_KEY] = StateEntry(
        kind="turns",
        version=1,
        mode="delta",
        data=[
            {"role": "user", "content": "answered"},
            {"role": "assistant", "content": "full reply"},
        ],
    )
    record.set_active_leaf("original")
    record.open_exchange("stopped", _stored_message("user", "stopped"))
    # What R's Stop writes: pending UI and the partial reply it emitted,
    # nothing captured, no error and no not-sent marker.
    record.nodes["stopped"].messages = [
        _captured("assistant", "notice"),
        _captured("assistant", "partial reply"),
    ]
    record.finish_exchange("stopped", "cancelled", None)
    record.nodes["stopped"].checkpoint = None if legacy else "invalid"
    return record


def _last_metadata(view: Any) -> dict[int, dict[str, Any]]:
    return [
        message["action"]["data"]
        for message in view.session.messages
        if message["action"]["type"] == "update_exchange_metadata"
    ][-1]


async def _reload(
    request: pytest.FixtureRequest,
    store: ConversationStore,
    record: ConversationRecordV2,
) -> tuple[Any, list[dict[str, Any]]]:
    await store.put(PARTITION, record)
    view = _view(request, store)
    observed: list[dict[str, Any]] = []
    view.chat.history.on_restore(lambda values: observed.append(dict(values)))
    await view.initialize()
    await view.controller._restore_initial_exchange_record(await _stored(store))
    return view, observed


def test_r_cancelled_record_is_terminal_not_unresolved() -> None:
    record = _record()
    stopped = record.nodes["stopped"]
    assert stopped.not_sent is None
    assert stopped.error is None
    assert stopped.state == {}
    assert node_is_terminal_incomplete(stopped)
    assert not stopped.is_checkpoint
    assert not HistoryController._unresolved_record(record)
    # A reachable sibling destination beside the answered branch.
    assert record.checkpoint_siblings("stopped") == ["answered", "stopped"]
    assert record.checkpoint_leaf("original") == "stopped"


@pytest.mark.anyio
async def test_r_cancelled_leaf_reloads_with_partial_display_and_retry(
    request: pytest.FixtureRequest, review_store: ConversationStore
) -> None:
    view, observed = await _reload(request, review_store, _record())
    recorder = view.controller._exchange_recorder
    assert recorder.record is not None
    assert recorder.record.active_leaf == "stopped"
    assert not recorder.source_isolated
    assert not recorder.read_only
    assert recorder.read_only_reason is None
    assert recorder.selected_not_sent
    assert not recorder.continuation_allowed
    # Display-only for app state: no on_restore at the cancelled position.
    assert observed == []
    # Input and partial display render once; no failure text is synthesized.
    assert _contents(view.chat) == [
        "original",
        "original reply",
        "stopped",
        "notice",
        "partial reply",
    ]
    metadata = _last_metadata(view)
    assert metadata[2]["status"] == "cancelled"
    assert "error_message" not in metadata[2]
    assert metadata[2]["preparation_failed"] is True
    assert metadata[2]["retryable"] is True
    update = _history_updates(view.session)[-1]
    assert update["active_read_only"] is True
    assert "active_read_only_reason" not in update
    assert update["active_can_resubmit"] is True
    assert view.controller.adapter.get_turns_json() == [
        {"role": "user", "content": "original"},
        {"role": "assistant", "content": "original reply"},
    ]

    # Ordinary continuation from the cancelled leaf stays refused.
    before = (await _stored(review_store)).model_dump()
    await view.chat._record_accepted_user_input_with_capture(
        ChatMessage(content="typed continuation", role="user")
    )
    assert (await _stored(review_store)).model_dump() == before
    _assert_unaccepted(view)

    # Retry restores the valid parent and opens a new sibling.
    stopped_before = recorder.record.nodes["stopped"].model_dump()
    await view.controller.handle_resubmit(2, "retry", request_id="retry")
    live = recorder.record
    assert live.active_leaf not in ("stopped", "answered", "original")
    assert live.nodes[live.active_leaf].parent_id == "original"
    assert live.nodes["stopped"].model_dump() == stopped_before
    assert observed == [PARENT_VALUES]
    assert recorder.continuation_allowed
    with reactive.isolate():
        user = view.chat.user_input()
        assert user is not None and user.text == "stopped"
    assert view.chat._transcript.open_exchange_id == live.active_leaf


@pytest.mark.anyio
async def test_r_cancelled_leaf_is_reachable_by_sibling_navigation(
    request: pytest.FixtureRequest, review_store: ConversationStore
) -> None:
    view, observed = await _reload(request, review_store, _record())
    recorder = view.controller._exchange_recorder
    assert recorder.record is not None

    await view.controller.handle_navigate(2, "prev", request_id="answered")
    assert recorder.record.active_leaf == "answered"
    assert recorder.continuation_allowed
    assert observed == [PARENT_VALUES]
    assert _contents(view.chat)[-2:] == ["answered", "full reply"]

    await view.controller.handle_navigate(2, "next", request_id="stopped")
    assert recorder.record.active_leaf == "stopped"
    assert recorder.selected_not_sent
    assert not recorder.continuation_allowed
    assert not recorder.source_isolated
    # Browsing to it never restores app values.
    assert observed == [PARENT_VALUES]
    assert _contents(view.chat)[-3:] == ["stopped", "notice", "partial reply"]
    assert (await _stored(review_store)).active_leaf == "stopped"


@pytest.mark.anyio
async def test_r_cancelled_file_record_round_trips_without_state(
    request: pytest.FixtureRequest, tmp_path: Path
) -> None:
    store = FileConversationStore(dir=tmp_path)
    view, _ = await _reload(request, store, _record())
    # Explicit save at the cancelled leaf declines to capture it.
    assert not await view.chat.history.save()
    files = list(tmp_path.rglob("record.json"))
    assert len(files) == 1
    saved = json.loads(files[0].read_text())["nodes"]["stopped"]
    assert saved["status"] == "cancelled"
    assert saved["checkpoint"] == "invalid"
    assert "state" not in saved or saved["state"] == {}
    assert "not_sent" not in saved
    assert "error" not in saved


@pytest.mark.anyio
async def test_legacy_cancelled_checkpoint_classification_is_unchanged(
    request: pytest.FixtureRequest, review_store: ConversationStore
) -> None:
    record = _record(legacy=True)
    stopped = record.nodes["stopped"]
    assert stopped.is_checkpoint
    assert not node_is_terminal_incomplete(stopped)
    view, _ = await _reload(request, review_store, record)
    recorder = view.controller._exchange_recorder
    assert recorder.record is not None
    assert recorder.record.active_leaf == "stopped"
    assert not recorder.selected_not_sent
    assert recorder.continuation_allowed
    metadata = _last_metadata(view)
    assert metadata[2]["status"] == "cancelled"
    assert "preparation_failed" not in metadata[2]
