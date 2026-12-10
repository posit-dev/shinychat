"""Model/display coherence at response and model-only save boundaries."""

from typing import Any, cast

import pytest
from pydantic import JsonValue
from shinychat._chat_transcript import TranscriptEntry
from shinychat._history_client import TurnsAdapter
from shinychat._history_recorder import _ModelCaptureError
from shinychat._history_types import (
    SYSTEM_PROMPT_STATE_KEY,
    TURNS_STATE_KEY,
    VALUES_STATE_KEY,
    CapturedMessage,
    ConversationRecordV2,
    StateEntry,
    TurnDict,
    new_conversation_record_v2,
)
from test_history_controller import (
    _make_controller,
    _stored_message,
    part,
)
from test_history_stream_persistence import (
    _assistant_message,
    _Backend,
    _chunk,
    _end_stream,
    _live,
    _open_stream,
    _saved,
    _text,
)
from test_history_stream_persistence import backend as _backend_fixture

backend = _backend_fixture


@pytest.mark.anyio
@pytest.mark.parametrize("boundary", ["disconnect", "leave"])
async def test_completed_checkpoint_retains_latest_model_only_changes(
    backend: _Backend,
    boundary: str,
) -> None:
    calls: list[dict[str, Any]] = []
    writer, _ = _make_controller(
        store=backend.store, save_callbacks=[calls.append]
    )
    transcript, exchange_id = await _open_stream(writer)
    await _chunk(transcript, _assistant_message(_text("displayed answer")))
    await _end_stream(transcript)
    await writer.on_response()
    record = writer._exchange_recorder.record
    assert record is not None
    conv_id = record.id
    expected = [
        *writer.adapter.get_turns_json(),
        {"role": "assistant", "content": "model-only change"},
    ]
    writer.adapter.set_turns_json(expected)
    calls.clear()

    if boundary == "disconnect":
        assert await writer._exchange_recorder.flush_pending()
    else:
        await writer.new_chat()

    assert calls == []
    saved = await backend.reader.get(part(), conv_id)
    assert isinstance(saved, ConversationRecordV2)
    assert [
        m.as_stored_message().content for m in saved.nodes[exchange_id].messages
    ] == ["displayed answer"]
    viewer, _ = _make_controller(store=backend.reader)
    await viewer.switch_to(conv_id)
    assert viewer.adapter.get_turns_json() == expected
    assert not viewer._exchange_recorder.read_only


@pytest.mark.anyio
@pytest.mark.parametrize("status", ["ok", "error", "cancelled"])
async def test_terminal_capture_failure_persists_display_as_invalid_terminal(
    backend: _Backend,
    status: Any,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # A displayed reply survives a failed model capture: the store keeps the
    # truthful outcome and the reply as an `invalid` terminal, never a
    # pending shell that drops what the user saw (shinychat#09s6).
    writer, _ = _make_controller(store=backend.store)
    transcript, exchange_id = await _open_stream(writer)
    record = writer._exchange_recorder.record
    assert record is not None
    await _chunk(transcript, _assistant_message(_text("live response")))
    original = writer.adapter.get_turns_json

    def unavailable() -> Any:
        raise ValueError("model capture unavailable")

    monkeypatch.setattr(writer.adapter, "get_turns_json", unavailable)
    with pytest.raises(_ModelCaptureError, match="model capture unavailable"):
        await writer._exchange_recorder.stream_finished("stream", status, None)

    saved = await _saved(backend, record.id)
    node = saved.nodes[exchange_id]
    assert (node.status, node.checkpoint) == (status, "invalid")
    assert node.input is not None
    assert [m.as_stored_message().content for m in node.messages] == [
        "live response"
    ]
    assert TURNS_STATE_KEY not in node.state
    assert writer._exchange_recorder._stream_exchanges == {}
    assert exchange_id not in writer._exchange_recorder._admitted_turns
    terminal = saved.model_dump_json()
    monkeypatch.setattr(writer.adapter, "get_turns_json", original)
    # Terminal delivery is not a retry queue. A duplicate notification after
    # the capture failure cannot publish a response from a stale association.
    await writer._exchange_recorder.stream_finished("stream", status, None)
    assert (await _saved(backend, record.id)).model_dump_json() == terminal


@pytest.mark.anyio
async def test_terminal_capture_error_survives_a_failed_terminal_write(
    backend: _Backend,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    writer, _ = _make_controller(store=backend.store)
    transcript, exchange_id = await _open_stream(writer)
    record = writer._exchange_recorder.record
    assert record is not None
    frozen = (await _saved(backend, record.id)).model_dump_json()
    await _chunk(transcript, _assistant_message(_text("live response")))

    def unavailable() -> Any:
        raise ValueError("model capture unavailable")

    monkeypatch.setattr(writer.adapter, "get_turns_json", unavailable)
    backend.control.failures.append(OSError("store unavailable"))
    with (
        pytest.warns(UserWarning, match="store unavailable"),
        pytest.raises(_ModelCaptureError, match="model capture unavailable"),
    ):
        await writer._exchange_recorder.stream_finished("stream", "ok", None)

    # The capture error wins and the checkpoint is never promoted.
    node = _live(writer._exchange_recorder).nodes[exchange_id]
    assert (node.status, node.checkpoint) == ("ok", "invalid")
    assert (await _saved(backend, record.id)).model_dump_json() == frozen


async def _completed_exchange(writer: Any) -> None:
    transcript, _ = await _open_stream(writer)
    await _chunk(transcript, _assistant_message(_text("answer")))
    await _end_stream(transcript)


@pytest.mark.anyio
@pytest.mark.parametrize("position", ["root", "child"])
async def test_standalone_capture_failure_persists_display_as_invalid_terminal(
    backend: _Backend,
    position: str,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    writer, _ = _make_controller(store=backend.store)
    recorder = writer._exchange_recorder
    if position == "child":
        await _completed_exchange(writer)

    def unavailable() -> Any:
        raise ValueError("model capture unavailable")

    monkeypatch.setattr(writer.adapter, "get_turns_json", unavailable)
    with pytest.raises(_ModelCaptureError, match="model capture unavailable"):
        await recorder.message_committed(
            None,
            TranscriptEntry(message=_stored_message("assistant", "a note")),
        )

    record = _live(recorder)
    leaf = record.active_leaf
    assert leaf is not None
    assert (leaf == record.root_id) == (position == "root")
    saved = await _saved(backend, record.id)
    node = saved.nodes[leaf]
    assert node.input is None
    assert (node.status, node.checkpoint) == ("ok", "invalid")
    assert [m.as_stored_message().content for m in node.messages] == ["a note"]
    if position == "root":
        # The first write created this conversation, so it is announced.
        updates = [
            action
            for action in cast(Any, writer.chat).actions
            if action["type"] == "history_update"
        ]
        assert updates
        assert updates[-1]["active_id"] == record.id


@pytest.mark.anyio
async def test_standalone_capture_error_survives_a_failed_terminal_write(
    backend: _Backend,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    writer, _ = _make_controller(store=backend.store)
    recorder = writer._exchange_recorder
    await _completed_exchange(writer)
    record = _live(recorder)
    frozen = (await _saved(backend, record.id)).model_dump_json()

    def unavailable() -> Any:
        raise ValueError("model capture unavailable")

    monkeypatch.setattr(writer.adapter, "get_turns_json", unavailable)
    backend.control.failures.append(OSError("store unavailable"))
    with (
        pytest.warns(UserWarning, match="store unavailable"),
        pytest.raises(_ModelCaptureError, match="model capture unavailable"),
    ):
        await recorder.message_committed(
            None,
            TranscriptEntry(message=_stored_message("assistant", "a note")),
        )

    node = record.nodes[record.active_leaf or ""]
    assert (node.status, node.checkpoint) == ("ok", "invalid")
    assert (await _saved(backend, record.id)).model_dump_json() == frozen


@pytest.mark.anyio
async def test_completed_leaf_with_pending_root_saves_latest_model_on_disconnect(
    backend: _Backend,
) -> None:
    # A terminal inputless descendant is a coherent checkpoint even if an
    # old root still has its original pending status. Do not "repair" that
    # fixture status: restore already admits this completed position.
    from shinychat._history_types import (
        CapturedMessage,
        StateEntry,
        new_conversation_record_v2,
    )
    from test_history_controller import _stored_message

    record = new_conversation_record_v2(
        title="Completed inputless descendant",
        id="c_pending_root",
        client_info={},
    )
    record.nodes[record.root_id].state["shinychat:turns"] = StateEntry(
        kind="turns", version=1, mode="snapshot", data=[]
    )
    leaf = record.open_inputless_exchange()
    record.append_message(
        leaf,
        CapturedMessage.from_stored_message(
            _stored_message("assistant", "completed"), icon=None
        ),
    )
    record.nodes[
        leaf
    ].checkpoint = None  # Legacy record predates classification.
    record.nodes[leaf].state["shinychat:turns"] = StateEntry(
        kind="turns",
        version=1,
        mode="snapshot",
        data=[{"role": "assistant", "content": "completed"}],
    )
    await backend.store.put(part(), record)
    writer, _ = _make_controller(store=backend.store)
    await writer.switch_to(record.id)
    assert not writer._exchange_recorder.source_isolated
    assert not writer._exchange_recorder.read_only
    latest: list[TurnDict] = [
        {"role": "assistant", "content": "completed"},
        {"role": "assistant", "content": "latest model-only change"},
    ]
    writer.adapter.set_turns_json(latest)

    assert await writer._exchange_recorder.flush_pending()

    viewer, _ = _make_controller(store=backend.reader)
    await viewer.switch_to(record.id)
    assert viewer.adapter.get_turns_json() == latest


PREFIX: list[TurnDict] = [
    {"role": "user", "content": "prefix question"},
    {"role": "assistant", "content": "prefix answer"},
]
SAVED_PROMPT = "saved prompt"


class _PromptClient:
    """A turn-level client with a chatlas-style `system_prompt` property."""

    def __init__(self) -> None:
        self.system_prompt: str | None = "live prompt"
        self.turns: list[dict[str, Any]] = []

    def get_turns(self) -> list[dict[str, Any]]:
        return [dict(turn) for turn in self.turns]

    def set_turns(self, turns: list[dict[str, Any]]) -> None:
        self.turns = [dict(turn) for turn in turns]


class _PromptAdapter(TurnsAdapter):
    """The real `TurnsAdapter` over a prompt-capable client.

    The recorder registers system-prompt hooks only for a `TurnsAdapter`
    whose client exposes a prompt, so a plain fake adapter would not exercise
    the prompt entries these tests assert.
    """

    def __init__(self) -> None:
        self.client = _PromptClient()
        super().__init__(self.client)


def _prompt_adapter() -> Any:
    """A `_PromptAdapter` typed as `Any`.

    `_make_controller` annotates its adapter as the turn-level fake. The real
    `TurnsAdapter` is what these tests need, so pass it through untyped.
    """
    return _PromptAdapter()


def _branch_turns(question: str, answer: str) -> list[TurnDict]:
    return [
        {"role": "user", "content": question},
        {"role": "assistant", "content": answer},
    ]


def _legacy_structural_record(conv_id: str) -> ConversationRecordV2:
    """A pending structural root holding the shared prefix and saved prompt.

    The root has no input and no messages, so it is a structural base rather
    than an accepted request. Two terminal children each own only their own
    turn delta. The active leaf is the first child.
    """
    record = new_conversation_record_v2(
        title="Legacy branches", id=conv_id, client_info={}
    )
    root = record.nodes[record.root_id]
    root.state[TURNS_STATE_KEY] = StateEntry(
        kind="turns", version=1, mode="snapshot", data=cast(JsonValue, PREFIX)
    )
    root.state[SYSTEM_PROMPT_STATE_KEY] = StateEntry(
        kind="system_prompt", version=1, mode="snapshot", data=SAVED_PROMPT
    )
    for exchange_id, label in (
        ("n_0001", "A"),
        ("n_0002", "B"),
    ):
        record.set_active_leaf(record.root_id)
        record.open_exchange(
            exchange_id, _stored_message("user", f"branch {label}")
        )
        record.nodes[exchange_id].state[TURNS_STATE_KEY] = StateEntry(
            kind="turns",
            version=1,
            mode="delta",
            data=cast(
                JsonValue, _branch_turns(f"branch {label}", f"answer {label}")
            ),
        )
        record.append_message(
            exchange_id,
            CapturedMessage.from_stored_message(
                _stored_message("assistant", f"answer {label}"), icon=None
            ),
        )
    record.set_active_leaf("n_0001")
    for node in record.nodes.values():
        node.checkpoint = (
            None  # This fixture represents pre-classification JSON.
        )
    return record


async def _select_leaf(backend: _Backend, conv_id: str, leaf: str) -> None:
    """Move the saved active pointer to ``leaf`` without touching any node."""
    record = await backend.reader.get(part(), conv_id)
    assert isinstance(record, ConversationRecordV2)
    record.set_active_leaf(leaf)
    await backend.store.put(part(), record)


def _assert_pending_nodes_store_no_model_state(
    record: ConversationRecordV2,
) -> None:
    pending = [
        node_id
        for node_id, node in record.nodes.items()
        if node.status == "pending"
    ]
    assert pending
    for node_id in pending:
        node = record.nodes[node_id]
        assert node.messages == []
        assert TURNS_STATE_KEY not in node.state
        assert SYSTEM_PROMPT_STATE_KEY not in node.state


@pytest.mark.anyio
async def test_legacy_structural_root_restores_one_terminal_sibling(
    backend: _Backend,
) -> None:
    conv_id = "c_legacy_siblings"
    await backend.store.put(part(), _legacy_structural_record(conv_id))

    viewer, _ = _make_controller(
        store=backend.reader, adapter=_prompt_adapter()
    )
    await viewer.switch_to(conv_id)

    assert viewer.adapter.get_turns_json() == [
        *PREFIX,
        *_branch_turns("branch A", "answer A"),
    ]
    assert viewer.adapter.get_system_prompt() == SAVED_PROMPT
    assert not viewer._exchange_recorder.read_only
    assert not viewer._exchange_recorder.source_isolated


@pytest.mark.anyio
async def test_model_only_disconnect_capture_serves_both_siblings(
    backend: _Backend,
) -> None:
    conv_id = "c_legacy_disconnect"
    await backend.store.put(part(), _legacy_structural_record(conv_id))
    writer, _ = _make_controller(store=backend.store, adapter=_prompt_adapter())
    await writer.switch_to(conv_id)
    branch_a = [*PREFIX, *_branch_turns("branch A", "answer A")]
    assert writer.adapter.get_turns_json() == branch_a
    assert writer.adapter.get_system_prompt() == SAVED_PROMPT

    latest = [
        *branch_a,
        {"role": "assistant", "content": "model-only update"},
    ]
    writer.adapter.set_turns_json(latest)
    assert await writer._exchange_recorder.flush_pending()

    saved = await _saved(backend, conv_id)
    updated = saved.nodes["n_0001"].state[TURNS_STATE_KEY]
    # The root's PREFIX is an exact prefix of the live turns, so the
    # model-only close stores only the appended suffix.
    assert updated.mode == "delta"
    assert updated.data == [
        *_branch_turns("branch A", "answer A"),
        {"role": "assistant", "content": "model-only update"},
    ]
    assert saved.nodes["n_0001"].state[SYSTEM_PROMPT_STATE_KEY].data == (
        SAVED_PROMPT
    )
    assert saved.nodes["n_0002"].state[TURNS_STATE_KEY].mode == "delta"
    assert saved.nodes[saved.root_id].state[TURNS_STATE_KEY].data == PREFIX

    await _select_leaf(backend, conv_id, "n_0002")
    old_sibling, _ = _make_controller(
        store=backend.reader, adapter=_prompt_adapter()
    )
    await old_sibling.switch_to(conv_id)
    assert old_sibling.adapter.get_turns_json() == [
        *PREFIX,
        *_branch_turns("branch B", "answer B"),
    ]
    assert old_sibling.adapter.get_system_prompt() == SAVED_PROMPT

    await _select_leaf(backend, conv_id, "n_0001")
    updated_branch, _ = _make_controller(
        store=backend.reader, adapter=_prompt_adapter()
    )
    await updated_branch.switch_to(conv_id)
    assert updated_branch.adapter.get_turns_json() == latest
    assert updated_branch.adapter.get_system_prompt() == SAVED_PROMPT


@pytest.mark.anyio
async def test_live_partial_response_then_new_input_preserves_untrusted_legacy_state(
    backend: _Backend,
) -> None:
    values = {"v": "old"}

    def save_values(out: dict[str, Any]) -> None:
        out["v"] = values["v"]

    writer, _ = _make_controller(
        store=backend.store,
        adapter=_prompt_adapter(),
        save_callbacks=[save_values],
    )
    transcript, old_id = await _open_stream(writer)
    conv_id = _live(writer._exchange_recorder).id
    # The client retains the partial assistant turn of the open response.
    writer.adapter.set_turns_json(
        [
            *writer.adapter.get_turns_json(),
            {"role": "assistant", "content": "partial old"},
        ]
    )
    await _chunk(transcript, _assistant_message(_text("partial old")))
    # A legacy writer may have left model entries on the unresolved node. No
    # save may store them: the old response has no coherent model state.
    legacy_old = _live(writer._exchange_recorder).nodes[old_id]
    legacy_old.state[TURNS_STATE_KEY] = StateEntry(
        kind="turns",
        version=1,
        mode="snapshot",
        data=[{"role": "assistant", "content": "legacy partial"}],
    )
    legacy_old.state[SYSTEM_PROMPT_STATE_KEY] = StateEntry(
        kind="system_prompt",
        version=1,
        mode="snapshot",
        data="legacy prompt",
    )

    values["v"] = "new"
    new_id = await transcript.record_accepted_input_and_notify(
        _stored_message("user", "second")
    )

    saved = await _saved(backend, conv_id)
    assert saved.nodes[old_id].checkpoint_state == "invalid"
    assert (
        saved.nodes[old_id].state[TURNS_STATE_KEY]
        == legacy_old.state[TURNS_STATE_KEY]
    )
    assert TURNS_STATE_KEY not in saved.nodes[new_id].state
    assert saved.active_leaf == new_id
    new_input = saved.nodes[new_id].input
    assert new_input is not None
    assert new_input.content == "second"
    # Sparse values: the old node inherits the root's "old" and records none.
    assert saved.nodes[new_id].state[VALUES_STATE_KEY].data == {"v": "new"}
    assert "partial old" not in saved.model_dump_json()
    # Recoverable state is retained, but neither unfinished position is selectable.
    viewer, _ = _make_controller(
        store=backend.reader, adapter=_prompt_adapter()
    )
    await viewer.switch_to(conv_id)
    assert viewer._exchange_recorder.read_only
    assert viewer._exchange_recorder.record is not None
    assert set(viewer._exchange_recorder.record.nodes) == {saved.root_id}

    await writer.rename(conv_id, "Renamed live")

    renamed = await _saved(backend, conv_id)
    assert renamed.title == "Renamed live"
    assert renamed.title_source == "user"
    assert renamed.nodes[old_id].checkpoint_state == "invalid"
    assert renamed.nodes[old_id].state == saved.nodes[old_id].state
    assert "partial old" not in renamed.model_dump_json()
    assert (
        renamed.nodes[old_id].state[SYSTEM_PROMPT_STATE_KEY].data
        == "legacy prompt"
    )

    # The older response may finish after another input was accepted. Its
    # display and outcome are saved, but its existing state is immutable.
    terminal_model: list[TurnDict] = [
        {"role": "user", "content": "question"},
        {"role": "assistant", "content": "finished old"},
    ]
    writer.adapter.set_turns_json(terminal_model)
    await _chunk(transcript, _assistant_message(_text("finished old")))
    await _end_stream(transcript)
    await writer.on_response()
    terminal = await _saved(backend, conv_id)
    assert terminal.active_leaf == new_id
    assert terminal.nodes[new_id].status == "pending"
    assert terminal.nodes[new_id].messages == []
    assert TURNS_STATE_KEY not in terminal.nodes[new_id].state
    assert terminal.nodes[old_id].status == "ok"
    assert terminal.nodes[old_id].checkpoint_state == "invalid"
    assert terminal.nodes[old_id].state == renamed.nodes[old_id].state
    assert (
        terminal.nodes[old_id].messages[-1].as_stored_message().content
        == "partial oldfinished old"
    )


@pytest.mark.anyio
@pytest.mark.parametrize(
    "unsupported",
    [float("nan"), object()],
    ids=["nonfinite", "non-json"],
)
async def test_unsupported_retained_client_turn_blocks_new_input_admission(
    backend: _Backend,
    unsupported: Any,
) -> None:
    writer, _ = _make_controller(store=backend.store, adapter=_prompt_adapter())
    transcript, old_id = await _open_stream(writer)
    recorder = writer._exchange_recorder
    conv_id = _live(recorder).id
    await _chunk(transcript, _assistant_message(_text("partial old")))
    supported = [
        *writer.adapter.get_turns_json(),
        {"role": "assistant", "content": "partial old"},
    ]
    writer.adapter.set_turns_json(
        [*supported, {"role": "assistant", "content": unsupported}]
    )
    before = (await _saved(backend, conv_id)).model_dump_json()

    with pytest.raises(_ModelCaptureError):
        await transcript.record_accepted_input_and_notify(
            _stored_message("user", "second")
        )

    live = _live(recorder)
    assert set(live.nodes) == {live.root_id, old_id}
    assert live.active_leaf == old_id
    assert (await _saved(backend, conv_id)).model_dump_json() == before

    # Once the client turns are supported again, the same input is admitted.
    writer.adapter.set_turns_json(supported)
    new_id = await transcript.record_accepted_input_and_notify(
        _stored_message("user", "second")
    )
    saved = await _saved(backend, conv_id)
    assert saved.active_leaf == new_id
    new_input = saved.nodes[new_id].input
    assert new_input is not None
    assert new_input.content == "second"
    _assert_pending_nodes_store_no_model_state(saved)


async def _complete_append(
    writer: Any, transcript: Any, exchange_id: str, text: str
) -> None:
    from shinychat._chat_transcript import TranscriptEntry
    from test_history_stream_persistence import _sent

    transcript.set_capture_callbacks(
        on_message_committed=writer._exchange_recorder.message_committed,
        on_accepted_input=writer._exchange_recorder.accepted_input,
        on_stream_started=writer._exchange_recorder.stream_started,
        on_stream_updated=writer._exchange_recorder.stream_updated,
        on_stream_finished=writer._exchange_recorder.stream_finished,
    )
    await transcript.append(
        TranscriptEntry(message=_stored_message("assistant", text)),
        exchange_id=exchange_id,
        send=_sent,
    )


async def _complete_reply(
    writer: Any, transcript: Any, exchange_id: str, text: str
) -> None:
    """Finish the pending exchange with a streamed reply, its only settler."""
    from _history_test_helpers import complete_reply

    await complete_reply(
        transcript,
        writer._exchange_recorder,
        exchange_id,
        _stored_message("assistant", text),
    )


@pytest.mark.anyio
async def test_streamed_reply_restores_full_model_and_settles(
    backend: _Backend,
) -> None:
    from test_history_stream_persistence import _open_input

    writer, _ = _make_controller(store=backend.store)
    transcript, exchange_id = await _open_input(writer)
    expected = [
        *writer.adapter.get_turns_json(),
        {"role": "assistant", "content": "complete"},
    ]
    writer.adapter.set_turns_json(expected)
    await _complete_reply(writer, transcript, exchange_id, "complete")
    recorder = writer._exchange_recorder
    assert await recorder.response_settled()
    record = _live(recorder)
    assert await recorder.settle_bookmark_state_id(
        record.id, exchange_id, "complete-bookmark"
    ) == (True, None)
    saved = await _saved(backend, record.id)
    assert saved.response_count == 1
    assert saved.bookmark_state_id == "complete-bookmark"
    assert saved.nodes[exchange_id].status == "ok"
    assert [
        m.as_stored_message().content for m in saved.nodes[exchange_id].messages
    ] == ["complete"]
    viewer, _ = _make_controller(store=backend.reader)
    await viewer.switch_to(record.id)
    assert viewer.adapter.get_turns_json() == expected
    assert not viewer._exchange_recorder.read_only


@pytest.mark.anyio
@pytest.mark.parametrize("second", ["append", "stream"])
async def test_independent_response_preserves_previous_checkpoint_and_isolates_reload(
    backend: _Backend,
    second: str,
) -> None:
    from test_history_stream_persistence import _open_input, _start_stream

    writer, _ = _make_controller(store=backend.store)
    transcript, exchange_id = await _open_input(writer)
    first_model = [
        *writer.adapter.get_turns_json(),
        {"role": "assistant", "content": "first"},
    ]
    writer.adapter.set_turns_json(first_model)
    await _complete_reply(writer, transcript, exchange_id, "first")
    recorder = writer._exchange_recorder
    record = _live(recorder)
    first = record.nodes[exchange_id].model_dump(
        exclude={"children", "selected_child"}
    )
    second_model = [*first_model, {"role": "assistant", "content": "second"}]
    writer.adapter.set_turns_json(second_model)
    if second == "append":
        await _complete_append(writer, transcript, exchange_id, "second")
    else:
        await _start_stream(transcript, exchange_id)
        await _chunk(transcript, _assistant_message(_text("second")))
        async with recorder.lock:
            await recorder.rename_active_locked(
                record.id, "metadata during response"
            )
        saved = await _saved(backend, record.id)
        assert (
            saved.nodes[exchange_id].model_dump(
                exclude={"children", "selected_child"}
            )
            == first
        )
        assert saved.active_leaf is not None
        assert saved.nodes[saved.active_leaf].status == "pending"
        viewer, _ = _make_controller(store=backend.reader)
        await viewer.switch_to(record.id)
        assert viewer._exchange_recorder.read_only
        assert viewer.adapter.get_turns_json() == first_model
        with pytest.raises(RuntimeError, match="read-only"):
            await viewer.rename(record.id, "viewer overwrite")
        with pytest.raises(RuntimeError, match="read-only"):
            await viewer.delete(record.id)
        assert not await viewer._exchange_recorder.flush_pending()
        await _end_stream(transcript)
    await writer.on_response()
    saved = await _saved(backend, record.id)
    assert (
        saved.nodes[exchange_id].model_dump(
            exclude={"children", "selected_child"}
        )
        == first
    )
    assert saved.active_leaf is not None
    assert saved.active_leaf != exchange_id
    assert saved.nodes[saved.active_leaf].input is None
    assert saved.nodes[saved.active_leaf].status == "ok"
    assert [
        m.as_stored_message().content
        for m in saved.nodes[saved.active_leaf].messages
    ] == ["second"]
    viewer, _ = _make_controller(store=backend.reader)
    await viewer.switch_to(record.id)
    assert viewer.adapter.get_turns_json() == second_model
    assert not viewer._exchange_recorder.read_only


@pytest.mark.anyio
@pytest.mark.parametrize(
    ("failure", "error"),
    [("capture", _ModelCaptureError), ("store", ValueError)],
)
async def test_streamed_reply_failure_keeps_live_display_and_safe_saved_checkpoint(
    backend: _Backend,
    failure: str,
    error: type[Exception],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    from test_history_stream_persistence import _open_input

    writer, _ = _make_controller(store=backend.store)
    transcript, exchange_id = await _open_input(writer)
    recorder = writer._exchange_recorder
    record = _live(recorder)
    before = (await _saved(backend, record.id)).model_dump_json()
    expected = [
        *writer.adapter.get_turns_json(),
        {"role": "assistant", "content": "live"},
    ]
    writer.adapter.set_turns_json(expected)
    if failure == "capture":

        def unavailable() -> Any:
            raise ValueError("capture failed")

        monkeypatch.setattr(writer.adapter, "get_turns_json", unavailable)
    else:
        backend.control.failures.append(ValueError("store failed"))
    with pytest.raises(error, match=f"{failure} failed"):
        await _complete_reply(writer, transcript, exchange_id, "live")
    assert [
        m.as_stored_message().content
        for m in record.nodes[exchange_id].messages
    ] == ["live"]
    assert record.nodes[exchange_id].status == "ok"
    assert record.nodes[exchange_id].checkpoint_state == (
        "invalid" if failure == "capture" else "valid"
    )
    assert transcript.read()[-1].message.content == "live"
    assert record.response_count == 0
    if failure == "capture":
        # The displayed reply is stored as the invalid terminal it is.
        terminal = (await _saved(backend, record.id)).nodes[exchange_id]
        assert (terminal.status, terminal.checkpoint) == ("ok", "invalid")
        assert [m.as_stored_message().content for m in terminal.messages] == [
            "live"
        ]
        assert TURNS_STATE_KEY not in terminal.state
    else:
        saved = await _saved(backend, record.id)
        assert saved.model_dump_json() == before
    if failure == "capture":
        assert not await recorder.response_settled()
        assert not await recorder.flush_pending()
        async with recorder.lock:
            await recorder.rename_active_locked(record.id, "metadata")
        saved = await _saved(backend, record.id)
        assert saved.nodes[exchange_id].status == "ok"
        assert saved.nodes[exchange_id].checkpoint_state == "invalid"
    else:
        entry = record.nodes[exchange_id].state[TURNS_STATE_KEY]
        # The exchange extends the starting checkpoint's exact prefix, so
        # only the appended turn is stored as a delta.
        assert entry.mode == "delta"
        assert entry.data == [{"role": "assistant", "content": "live"}]


async def _settled_exchange(
    backend: _Backend,
) -> tuple[Any, Any, Any, Any, str]:
    """A writer with one settled exchange: writer, transcript, recorder, record, id."""
    from test_history_stream_persistence import _open_input

    writer, _ = _make_controller(store=backend.store)
    transcript, exchange_id = await _open_input(writer)
    await _complete_reply(writer, transcript, exchange_id, "first")
    recorder = writer._exchange_recorder
    record = _live(recorder)
    assert record.nodes[exchange_id].status == "ok"
    return writer, transcript, recorder, record, exchange_id


@pytest.mark.anyio
async def test_standalone_user_append_after_settled_exchange_opens_inputless_position(
    backend: _Backend,
) -> None:
    from shinychat._chat_transcript import TranscriptEntry

    _, _, recorder, record, exchange_id = await _settled_exchange(backend)
    settled_before = record.nodes[exchange_id].model_dump_json(
        exclude={"children", "selected_child"}
    )
    before = set(record.nodes)

    await recorder.message_committed(
        exchange_id,
        TranscriptEntry(message=_stored_message("user", "display only")),
    )

    # Only chat-input submission creates an input-bearing node; programmatic
    # user content is generic UI at a new inputless child of the settled
    # exchange. It owns no model or app capture and finishes with inherited
    # state.
    (new_id,) = set(record.nodes) - before
    new_node = record.nodes[new_id]
    assert new_node.parent_id == exchange_id
    assert new_node.input is None
    assert [m.as_stored_message().content for m in new_node.messages] == [
        "display only"
    ]
    assert new_node.status == "ok"
    assert new_node.checkpoint_state == "valid"
    assert new_node.state == {}
    assert record.active_leaf == new_id
    assert record.nodes[exchange_id].children == [new_id]

    # The settled exchange is neither reopened nor given the content.
    settled = record.nodes[exchange_id]
    assert settled.status == "ok"
    assert settled.checkpoint_state == "valid"
    assert [m.as_stored_message().content for m in settled.messages] == [
        "first"
    ]
    assert (
        settled.model_dump_json(exclude={"children", "selected_child"})
        == settled_before
    )


@pytest.mark.anyio
async def test_complete_system_append_is_not_recorded_in_history(
    backend: _Backend,
) -> None:
    from shinychat._chat_transcript import TranscriptEntry

    _, _, recorder, record, exchange_id = await _settled_exchange(backend)
    before = record.model_dump_json()

    await recorder.message_committed(
        exchange_id,
        TranscriptEntry(message=_stored_message("system", "display only")),
    )

    # message_committed records only user and assistant content, so a
    # complete system append neither opens a position nor touches the
    # settled exchange.
    assert record.model_dump_json() == before
    assert record.active_leaf == exchange_id
    assert record.nodes[exchange_id].status == "ok"


@pytest.mark.anyio
async def test_initial_bookmark_into_unresolved_source_drops_uncheckpointed_siblings(
    backend: _Backend,
) -> None:
    writer, _ = _make_controller(store=backend.store, adapter=_prompt_adapter())
    writer.adapter.set_system_prompt(SAVED_PROMPT)
    transcript, coherent_id = await _open_stream(writer)
    coherent_model = [
        *writer.adapter.get_turns_json(),
        {"role": "assistant", "content": "coherent answer"},
    ]
    writer.adapter.set_turns_json(coherent_model)
    await _chunk(transcript, _assistant_message(_text("coherent answer")))
    await _end_stream(transcript)
    await writer.on_response()
    record = _live(writer._exchange_recorder)
    record.set_active_leaf(record.root_id)
    pending_id = await transcript.record_accepted_input_and_notify(
        _stored_message("user", "unfinished sibling")
    )
    from test_history_stream_persistence import _start_stream

    await _start_stream(transcript, pending_id)
    source = await _saved(backend, record.id)
    source.nodes[pending_id].messages.append(
        CapturedMessage.from_stored_message(
            _stored_message("assistant", "unsafe legacy partial"), icon=None
        )
    )
    source.nodes[pending_id].state[TURNS_STATE_KEY] = StateEntry(
        kind="turns",
        version=1,
        mode="snapshot",
        data=[{"role": "assistant", "content": "unsafe legacy model"}],
    )
    await backend.store.put(part(), source)
    frozen = source.model_dump_json()

    viewer, _ = _make_controller(
        store=backend.reader, adapter=_prompt_adapter()
    )
    await viewer._restore_initial_exchange_record(source, node_id=coherent_id)

    local = _live(viewer._exchange_recorder)
    assert viewer._exchange_recorder.source_isolated
    assert viewer._exchange_recorder.read_only
    assert local.active_leaf == coherent_id
    assert viewer.adapter.get_turns_json() == coherent_model
    assert viewer.adapter.get_system_prompt() == SAVED_PROMPT
    assert (
        local.nodes[coherent_id].messages == source.nodes[coherent_id].messages
    )
    assert pending_id not in local.nodes
    assert local.path_sibling_metadata() == {}
    await viewer.handle_navigate(0, "next", request_id="unsafe-sibling")
    assert local.active_leaf == coherent_id
    assert not await viewer._exchange_recorder.flush_pending()
    assert source.model_dump_json() == frozen
    assert (await _saved(backend, record.id)).model_dump_json() == frozen

    terminal_model: list[TurnDict] = [
        {"role": "assistant", "content": "writer finished"}
    ]
    writer.adapter.set_turns_json(terminal_model)
    await _chunk(transcript, _assistant_message(_text("writer finished")))
    await _end_stream(transcript)
    await writer.on_response()
    saved = await _saved(backend, record.id)
    assert saved.nodes[pending_id].status == "ok"
    assert saved.nodes[pending_id].state[TURNS_STATE_KEY].data == terminal_model
    assert source.model_dump_json() == frozen


@pytest.mark.anyio
@pytest.mark.parametrize("failure", [KeyboardInterrupt, BaseException])
async def test_ended_stream_drops_association_on_fatal_capture(
    backend: _Backend,
    failure: type[BaseException],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    writer, _ = _make_controller(store=backend.store)
    await _open_stream(writer)
    recorder = writer._exchange_recorder
    assert recorder._stream_exchanges

    def fatal() -> Any:
        raise failure("fatal model capture")

    monkeypatch.setattr(writer.adapter, "get_turns_json", fatal)
    with pytest.raises(failure, match="fatal model capture"):
        await recorder.stream_finished("stream", "ok", None)
    assert recorder._stream_exchanges == {}
