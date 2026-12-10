"""Typed follow-up is denied from every input-bearing invalid terminal (shinychat#gvga).

A selected leaf with an accepted ``input`` and an ``invalid`` checkpoint is
a displayed exchange whose context the live model is not known to hold. That
holds whatever its ``status`` is (``ok``, ``error``) and whether or not it is
a ``not_sent`` position. Admitting a typed child would only prove that turns
serialize, so a client reset could silently drop the displayed exchange from
later model context. R refuses the same follow-up; Python now does too.

The recovery route is the valid parent: Retry or Edit restores it and creates
a new sibling. An inputless ``invalid`` position keeps its continuation after
live validation, and ``not_sent`` keeps its separate meaning.
"""

from __future__ import annotations

import asyncio
import json
from collections.abc import AsyncIterator, Awaitable, Callable
from contextlib import asynccontextmanager
from typing import Any, cast

import httpx
import pytest
from shiny import reactive
from shiny.input_handler import input_handlers
from shiny.module import ResolvedId
from shiny.session import session_context
from shinychat import Chat
from shinychat._history import HistoryOptions
from shinychat._history_controller import HistoryController
from shinychat._history_store import InMemoryConversationStore
from shinychat._history_types import (
    VALUES_STATE_KEY,
    ConversationRecordV2,
    new_conversation_record_v2,
    node_denies_typed_followup,
    node_is_restorable_invalid_terminal,
    node_is_terminal_incomplete,
)
from test_history_controller import _RealHistorySession, _stored_message

chatlas = pytest.importorskip("chatlas")

CHAT_ID = "invalid_terminal_denial"


class _Transport:
    """A scripted chat-completions endpoint (see test_history_stop_certification)."""

    def __init__(self) -> None:
        self.requests: list[dict[str, Any]] = []
        self.script: list[Callable[[], Awaitable[AsyncIterator[bytes]]]] = []

    async def handler(self, request: httpx.Request) -> httpx.Response:
        self.requests.append(json.loads(request.content))
        stream = await self.script.pop(0)()
        return httpx.Response(
            200,
            headers={"content-type": "text/event-stream"},
            content=stream,
        )

    def user_texts(self, index: int) -> list[str]:
        return [
            _text(message["content"])
            for message in self.requests[index]["messages"]
            if message["role"] == "user"
        ]


def _sse(text: str, *, finish: bool = False) -> bytes:
    chunk = {
        "id": "chunk",
        "object": "chat.completion.chunk",
        "created": 0,
        "model": "stub",
        "choices": [
            {
                "index": 0,
                "delta": {"role": "assistant", "content": text},
                "finish_reason": "stop" if finish else None,
            }
        ],
    }
    return f"data: {json.dumps(chunk)}\n\n".encode()


def _text(content: Any) -> str:
    if isinstance(content, str):
        return content
    return "".join(part["text"] for part in content if part["type"] == "text")


def _complete(text: str) -> Callable[[], Awaitable[AsyncIterator[bytes]]]:
    async def body() -> AsyncIterator[bytes]:
        # A provider is never instant: keep the stream in flight past the
        # first flush so a premature ``settled()`` shows up everywhere.
        await asyncio.sleep(0.01)
        yield _sse(text)
        yield _sse("", finish=True)
        yield b"data: [DONE]\n\n"

    async def respond() -> AsyncIterator[bytes]:
        return body()

    return respond


def _fails_midstream() -> Callable[[], Awaitable[AsyncIterator[bytes]]]:
    async def body() -> AsyncIterator[bytes]:
        yield _sse("partial before failure")
        raise RuntimeError("provider broke")

    async def respond() -> AsyncIterator[bytes]:
        return body()

    return respond


class _Harness:
    def __init__(
        self, chat: Chat, session: _RealHistorySession, transport: _Transport
    ) -> None:
        self.chat = chat
        self.session = session
        self.transport = transport
        self.actions: list[dict[str, Any]] = []
        self.on_save_fails = False
        # Fail only captures after this many saves (keeps earlier ones valid).
        self.on_save_fails_after: int | None = None
        self.saves = 0
        self.restores: list[dict[str, Any]] = []
        self._seq = 0

    @property
    def controller(self) -> HistoryController:
        controller = self.chat.history._controller
        assert controller is not None
        return controller

    @property
    def recorder(self) -> Any:
        return self.controller._exchange_recorder

    @property
    def record(self) -> ConversationRecordV2:
        record = self.recorder.record
        assert record is not None
        return record

    @property
    def leaf(self) -> Any:
        return self.record.nodes[self.record.active_leaf or ""]

    def submit(self, text: str, client_message_id: str | None = None) -> None:
        self._seq += 1
        handler = cast(Any, input_handlers["shinychat.userInput"])
        payload = {
            "text": text,
            "attachments": [],
            "client_message_id": client_message_id or f"c-{self._seq}",
        }
        value = handler(payload, self.chat.user_input_id, self.session)
        cast(Any, self.session.input[self.chat.user_input_id])._set(value)

    async def say(self, text: str, client_message_id: str | None = None):
        self.submit(text, client_message_id)
        await reactive.flush()
        await self.settled()

    async def settled(self) -> None:
        # A submission publishes its accepted input without flushing, so the
        # handler that starts the provider stream has not run yet. Flush
        # first, or the wait below sees an idle chat and returns early.
        await reactive.flush()

        async def wait() -> None:
            while True:
                with reactive.isolate():
                    status = self.chat.latest_message_stream.status()
                if (
                    status != "running"
                    and self.chat._transcript.active_stream_id is None
                ):
                    return
                await asyncio.sleep(0.01)

        await asyncio.wait_for(wait(), timeout=5)
        await reactive.flush()
        # Deliver the response settlement the stream's end scheduled; the
        # production wake-up needs a real server flush.
        await asyncio.wait_for(
            self.chat._join_response_settlement_pump(), timeout=5
        )

    def client_user_texts(self) -> list[str]:
        client = cast(Any, self.chat.client).value
        return [
            content["text"]
            for turn in client.get_turns()
            if turn.role == "user"
            for content in turn.model_dump(mode="json")["contents"]
            if content["content_type"] == "text"
        ]

    def receipts(self) -> list[dict[str, Any]]:
        return [
            action
            for action in self.actions
            if action["type"] in ("input_received", "input_rejected")
        ]

    def last(self, kind: str) -> dict[str, Any]:
        return [a for a in self.actions if a["type"] == kind][-1]

    def row(self, text: str) -> dict[str, Any]:
        """The last published exchange metadata for the row showing ``text``."""
        return self.last("update_exchange_metadata")["data"][
            self.user_index(text)
        ]

    def user_index(self, text: str) -> int:
        record = self.record
        for node_id, index in record.iter_visible_inputs():
            node = record.nodes[node_id]
            if node.input is not None and node.input.content == text:
                return index
        raise AssertionError(text)


@asynccontextmanager
async def _open_harness(
    store: InMemoryConversationStore,
) -> AsyncIterator[_Harness]:
    """A real chat over ``store``; a second one sharing it is a fresh session."""
    session = _RealHistorySession()
    session.input[ResolvedId(f"{CHAT_ID}_user_input")] = reactive.Value()
    session.input[ResolvedId(f"{CHAT_ID}_cancel")] = reactive.Value()
    transport = _Transport()
    http_client = httpx.AsyncClient(
        transport=httpx.MockTransport(transport.handler)
    )
    client = chatlas.ChatOpenAICompletions(
        api_key="stub", model="stub", kwargs={"http_client": http_client}
    )
    with session_context(cast(Any, session)):
        chat = Chat(
            CHAT_ID,
            client=client,
            history=HistoryOptions(
                restore_mode="none",
                scope="invalid-terminal-denial",
                store=store,
                title=None,
            ),
        )
    await reactive.flush()
    built = _Harness(chat, session, transport)

    def on_save(values: dict[str, Any]) -> None:
        built.saves += 1
        if built.on_save_fails or (
            built.on_save_fails_after is not None
            and built.saves > built.on_save_fails_after
        ):
            raise ValueError("app capture failed")
        values["marker"] = built.saves

    chat.history.on_save(on_save)
    chat.history.on_restore(lambda values: built.restores.append(dict(values)))

    original_send = chat._send_action

    async def recording_send(action: Any, *args: Any, **kwargs: Any) -> Any:
        built.actions.append(cast(dict[str, Any], action))
        return await original_send(action, *args, **kwargs)

    chat._send_action = recording_send  # type: ignore[method-assign]
    try:
        yield built
    finally:
        with reactive.isolate():
            chat.latest_message_stream.cancel()
        await asyncio.sleep(0)
        chat.destroy()
        await http_client.aclose()


@pytest.fixture
async def harness():
    async with _open_harness(InMemoryConversationStore()) as built:
        yield built


async def _denied_leaf(harness: _Harness, status: str) -> None:
    """A valid first exchange, then a second that ends ok/error + invalid.

    The second exchange's app-value capture fails at settlement, so its
    checkpoint is untrusted while its status stays truthful.
    """
    harness.transport.script = [_complete("first reply")]
    await harness.say("first")
    assert harness.leaf.checkpoint_state == "valid"
    harness.transport.script.append(
        _complete("second reply") if status == "ok" else _fails_midstream()
    )
    harness.on_save_fails = True
    with pytest.warns(UserWarning, match="app capture failed|capture"):
        await harness.say("second")
    harness.on_save_fails = False
    leaf = harness.leaf
    assert leaf.input is not None and leaf.input.content == "second"
    assert (leaf.status, leaf.checkpoint_state) == (status, "invalid")
    assert leaf.not_sent is None


def test_rule_covers_every_input_bearing_invalid_node_only() -> None:
    def node(
        *, input: bool = True, status: str = "ok", checkpoint: Any = "invalid"
    ) -> Any:
        record = new_conversation_record_v2(id="c", title="t", client_info={})
        if input:
            record.open_exchange("n", _stored_message("user", "q"))
        else:
            record.open_inputless_exchange()
        leaf = record.nodes[record.active_leaf or ""]
        leaf.status = cast(Any, status)
        leaf.checkpoint = checkpoint
        return leaf

    for status in ("ok", "error", "cancelled"):
        assert node_denies_typed_followup(node(status=status))
    ok_leaf = node()
    assert ok_leaf.not_sent is None
    assert not node_is_terminal_incomplete(ok_leaf)
    assert node_denies_typed_followup(ok_leaf)
    assert not node_denies_typed_followup(node(input=False))
    assert not node_denies_typed_followup(node(checkpoint="valid"))
    assert not node_denies_typed_followup(node(checkpoint="candidate"))
    assert not node_denies_typed_followup(node(checkpoint=None))


@pytest.mark.anyio
@pytest.mark.parametrize("status", ["ok", "error"])
async def test_invalid_input_leaf_denies_typed_followup_and_composer_agrees(
    harness: _Harness, status: str
) -> None:
    await _denied_leaf(harness, status)
    recorder = harness.recorder
    # Not a not-sent position and not a record restriction: only the rule.
    assert not recorder.selected_not_sent
    assert recorder.selected_invalid_input
    assert not recorder.read_only
    assert not recorder.source_isolated
    assert not recorder.continuation_allowed
    # The server's outcome is truthful: nothing is relabeled as an error.
    assert harness.leaf.status == status

    # The browser was told, at settlement, without a reason and with a
    # resubmit route; the row names the rule but is not "not sent".
    update = harness.last("history_update")
    assert update["active_read_only"] is True
    assert "active_read_only_reason" not in update
    assert update["active_can_resubmit"] is True
    row = harness.row("second")
    assert row["status"] == status
    assert row["follow_up_denied"] is True
    assert "preparation_failed" not in row
    assert row["parent_editable"] is True
    assert row["retryable"] is True
    # Earlier valid rows are unmarked.
    assert "follow_up_denied" not in harness.row("first")

    record_before = harness.record.model_dump()
    transcript_before = harness.chat._transcript.read()
    open_before = harness.chat._transcript.open_exchange_id
    turns_before = harness.controller.adapter.get_turns_json()
    saves_before = harness.saves
    requests_before = len(harness.transport.requests)
    harness.actions.clear()

    harness.submit("typed follow-up", "held-1")
    await reactive.flush()
    await harness.settled()

    assert harness.receipts() == [{"type": "input_rejected", "id": "held-1"}]
    assert len(harness.transport.requests) == requests_before
    assert harness.saves == saves_before
    assert harness.restores == []
    assert harness.chat._transcript.read() == transcript_before
    assert harness.chat._transcript.open_exchange_id == open_before
    assert harness.record.model_dump() == record_before
    assert harness.controller.adapter.get_turns_json() == turns_before


@pytest.mark.anyio
async def test_followup_after_client_reset_is_not_admitted_with_missing_context(
    harness: _Harness,
) -> None:
    """The reported hazard: a reset client must not make a child look sound."""
    await _denied_leaf(harness, "error")
    # A client swap/reset leaves only an ancestor baseline.
    harness.controller.adapter.set_turns_json([])
    before = harness.record.model_dump()
    requests_before = len(harness.transport.requests)
    harness.actions.clear()

    harness.submit("typed follow-up", "held-reset")
    await reactive.flush()
    await harness.settled()

    assert harness.receipts() == [
        {"type": "input_rejected", "id": "held-reset"}
    ]
    assert len(harness.transport.requests) == requests_before
    assert harness.record.model_dump() == before


@pytest.mark.anyio
async def test_late_selection_change_cannot_admit_to_invalid_input_leaf(
    harness: _Harness,
) -> None:
    await _denied_leaf(harness, "ok")
    before = harness.record.model_dump()
    with pytest.raises(RuntimeError, match="Cannot admit input"):
        await harness.recorder.accepted_input(
            "late",
            _stored_message("user", "late"),
            lambda: pytest.fail("committed"),
        )
    assert harness.record.model_dump() == before


@pytest.mark.anyio
async def test_slash_echo_from_invalid_input_leaf_is_rejected(
    harness: _Harness,
) -> None:
    await _denied_leaf(harness, "ok")
    handled: list[str] = []

    @harness.chat.slash_command("send", "Send")
    async def slash(text: str) -> None:
        handled.append(text)

    before = harness.record.model_dump()
    harness.actions.clear()
    cast(Any, harness.session.input[harness.chat._slash_command_id])._set(
        {
            "command": "send",
            "userText": "held",
            "echo": True,
            "client_message_id": "slash-1",
        }
    )
    await reactive.flush()

    assert harness.receipts() == [{"type": "input_rejected", "id": "slash-1"}]
    assert handled == []
    assert harness.record.model_dump() == before


@pytest.mark.anyio
async def test_explicit_save_and_settlement_leave_invalid_input_leaf_untouched(
    harness: _Harness,
) -> None:
    await _denied_leaf(harness, "ok")
    before = harness.record.model_dump()
    saves_before = harness.saves

    assert not await harness.chat.history.save()
    await harness.controller.on_response()

    assert harness.saves == saves_before
    assert harness.record.model_dump() == before
    assert harness.leaf.checkpoint == "invalid"
    assert VALUES_STATE_KEY not in harness.leaf.state


@pytest.mark.anyio
@pytest.mark.parametrize("status", ["ok", "error"])
@pytest.mark.parametrize("kind", ["retry", "edit"])
async def test_recovery_through_valid_parent_then_continues(
    harness: _Harness, status: str, kind: str
) -> None:
    await _denied_leaf(harness, status)
    denied_id = harness.record.active_leaf
    assert denied_id is not None
    denied_before = harness.record.nodes[denied_id].model_dump()
    index = harness.user_index("second")
    sent = "second" if kind == "retry" else "second, edited"

    harness.transport.script = [_complete("recovered"), _complete("after")]
    if kind == "retry":
        await harness.controller.handle_resubmit(
            index, "retry", request_id="retry"
        )
    else:
        await harness.controller.handle_edit(index, sent, [], request_id="edit")
    await harness.settled()

    # A new sibling under the valid parent; the denied branch is preserved.
    attempt = harness.leaf
    assert attempt.parent_id is not None
    parent = harness.record.nodes[attempt.parent_id]
    assert parent.input is not None and parent.input.content == "first"
    assert attempt.input is not None and attempt.input.content == sent
    assert harness.record.nodes[denied_id].model_dump() == denied_before
    # The provider saw the parent context plus the input; the denied
    # exchange's reply (and any failure partial) never reached it.
    assert harness.transport.user_texts(2) == ["first", sent]
    assert harness.client_user_texts() == ["first", sent]
    assert attempt.status == "ok"
    assert harness.recorder.continuation_allowed

    # Ordinary typed continuation works again from the recovered position.
    await harness.say("after recovery")
    assert harness.transport.user_texts(3) == ["first", sent, "after recovery"]


@pytest.mark.anyio
async def test_invalid_ok_retry_is_scoped_to_the_selected_denied_leaf(
    harness: _Harness,
) -> None:
    harness.transport.script = [_complete("first reply"), _complete("second")]
    await harness.say("first")
    await harness.say("second")
    assert harness.recorder.continuation_allowed
    # ``ok`` exchanges are never retryable merely because a rule exists.
    assert harness.row("first")["retryable"] is False
    assert "follow_up_denied" not in harness.row("second")
    with pytest.raises(Exception, match="interrupted or failed"):
        await harness.controller.resubmit(
            harness.record.active_leaf or "",
            kind="retry",
            request_id="r",
            message_index=harness.user_index("second"),
        )


@pytest.mark.anyio
async def test_inputless_invalid_leaf_keeps_continuation_after_validation(
    harness: _Harness,
) -> None:
    harness.transport.script = [_complete("first reply")]
    await harness.say("first")
    harness.on_save_fails = True
    with pytest.warns(UserWarning):
        await harness.chat.append_message("standalone note")
        await harness.settled()
    harness.on_save_fails = False
    inputless = harness.leaf
    assert inputless.input is None
    assert inputless.checkpoint_state == "invalid"
    inputless_id = harness.record.active_leaf

    # The position has no displayed input to lose: continuation survives
    # live validation, as before, and the position is not promoted.
    assert not harness.recorder.selected_invalid_input
    assert harness.recorder.continuation_allowed
    assert "active_read_only" not in harness.last("history_update")

    harness.transport.script = [_complete("continued")]
    await harness.say("typed after note")
    assert harness.receipts()[-1]["type"] == "input_received"
    child = harness.leaf
    assert child.parent_id == inputless_id
    assert child.input is not None
    assert child.input.content == "typed after note"
    assert harness.record.nodes[inputless_id or ""].checkpoint == "invalid"


@pytest.mark.anyio
async def test_failed_model_capture_at_stream_end_publishes_the_denial(
    harness: _Harness, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Model capture failing at stream end invalidates the leaf at once.

    Settlement writes nothing then, but the composer must still be told:
    the server denies follow-up and offers Retry/Edit, so the browser
    must not keep an enabled composer.
    """
    harness.transport.script = [_complete("first reply")]
    await harness.say("first")
    adapter = harness.controller.adapter
    real_get_turns_json = adapter.get_turns_json
    failing = {"on": False}

    def get_turns_json() -> Any:
        if failing["on"]:
            raise RuntimeError("cannot serialize turns")
        return real_get_turns_json()

    monkeypatch.setattr(adapter, "get_turns_json", get_turns_json)

    def reply_then_break_capture() -> Awaitable[AsyncIterator[bytes]]:
        # Admission already validated the model; break it before the end.
        failing["on"] = True
        return _complete("second reply")()

    harness.transport.script = [reply_then_break_capture]
    harness.actions.clear()
    with pytest.warns(Warning, match="cannot serialize turns"):
        harness.submit("second")
        await reactive.flush()
        await harness.settled()
    failing["on"] = False

    leaf = harness.leaf
    assert leaf.input is not None and leaf.input.content == "second"
    # The outcome stays truthful: the response was fine, only capture failed.
    assert (leaf.status, leaf.checkpoint_state) == ("ok", "invalid")
    assert not harness.recorder.continuation_allowed
    update = harness.last("history_update")
    assert update["active_read_only"] is True
    assert update["active_can_resubmit"] is True
    row = harness.row("second")
    assert row["follow_up_denied"] is True
    assert row["retryable"] is True


_DENIED_REPLY = {"ok": "denied reply", "error": "partial before failure"}


async def _stored_denied_leaf(
    store: InMemoryConversationStore, parent: str, status: str = "ok"
) -> tuple[str, str, dict[str, Any]]:
    """Persist an input-bearing ``ok``/``error`` + ``invalid`` leaf.

    The denied exchange's app-value capture fails at settlement, so the
    stored leaf keeps its displayed reply with an untrusted checkpoint: a
    completed reply (``ok``) or a partial one that ended in a provider
    error (``error``). With ``parent="root"`` it is the first exchange (its
    parent is the empty root); otherwise it follows a valid first exchange.
    """
    denied_text = "first" if parent == "root" else "second"
    async with _open_harness(store) as writer:
        if parent == "exchange":
            writer.transport.script = [_complete("first reply")]
            await writer.say("first")
        writer.transport.script = [
            _complete("denied reply") if status == "ok" else _fails_midstream()
        ]
        # Only the denied exchange's own capture fails: a first exchange
        # keeps its empty root parent valid.
        writer.on_save_fails_after = writer.saves + (
            1 if parent == "root" else 0
        )
        with pytest.warns(UserWarning, match="app capture failed|capture"):
            await writer.say(denied_text)
        writer.on_save_fails_after = None
        conv_id = writer.record.id
        denied_id = writer.record.active_leaf
        assert denied_id is not None
        partition = writer.controller.partition
        assert partition is not None

    stored = await store.get(partition, conv_id)
    assert isinstance(stored, ConversationRecordV2)
    assert stored.active_leaf == denied_id
    denied = stored.nodes[denied_id]
    assert denied.input is not None and denied.input.content == denied_text
    assert (denied.status, denied.checkpoint) == (status, "invalid")
    assert denied.not_sent is None
    assert [m.as_stored_message().content for m in denied.messages] == [
        _DENIED_REPLY[status]
    ]
    return conv_id, denied_id, denied.model_dump()


async def _assert_restored_denied_position(
    fresh: _Harness, denied_id: str, denied_text: str, status: str = "ok"
) -> None:
    """A fresh view selects the denied leaf as a browsable recovery point."""
    assert fresh.record.active_leaf == denied_id
    assert denied_id in fresh.record.nodes
    recorder = fresh.recorder
    assert not recorder.source_isolated
    assert recorder.read_only_reason is None
    assert recorder.selected_invalid_input
    assert not recorder.continuation_allowed
    # The displayed reply is replayed, not hidden by an isolated projection.
    reply = _DENIED_REPLY[status]
    assert [m.as_stored_message().content for m in fresh.leaf.messages] == [
        reply
    ]
    assert fresh.chat.messages()[-1]["content"] == reply
    # Restoring the invalid leaf never delivers its values to on_restore.
    assert fresh.restores == []
    update = fresh.last("history_update")
    assert update["active_read_only"] is True
    assert "active_read_only_reason" not in update
    assert update["active_can_resubmit"] is True
    row = fresh.row(denied_text)
    assert row["follow_up_denied"] is True
    assert row["retryable"] is True
    assert row["parent_editable"] is True


@pytest.mark.anyio
@pytest.mark.parametrize("status", ["ok", "error"])
@pytest.mark.parametrize("parent", ["root", "exchange"])
async def test_stored_invalid_leaf_restores_selectable_and_retries_from_parent(
    parent: str, status: str
) -> None:
    """An input-bearing ``ok``/``error`` + ``invalid`` leaf survives a restore.

    It restores as a selectable, non-isolated position (like a terminal
    incomplete leaf): the reply is visible, typed follow-up is denied,
    Retry is offered and creates a sibling from the valid parent (the empty
    root for a first exchange), and ``on_restore`` never fires for it
    (shinychat#5c5j, widened to ``error`` by shinychat#wsxa).
    """
    store = InMemoryConversationStore()
    denied_text = "first" if parent == "root" else "second"
    conv_id, denied_id, denied_before = await _stored_denied_leaf(
        store, parent, status
    )

    async with _open_harness(store) as fresh:
        await fresh.controller.switch_to(conv_id)
        await _assert_restored_denied_position(
            fresh, denied_id, denied_text, status
        )

        # Ordinary typed follow-up from the restored invalid leaf is denied.
        fresh.actions.clear()
        fresh.submit("typed follow-up", "held-fresh")
        await reactive.flush()
        await fresh.settled()
        assert fresh.receipts() == [
            {"type": "input_rejected", "id": "held-fresh"}
        ]
        assert fresh.transport.requests == []

        fresh.transport.script = [_complete("recovered")]
        await fresh.controller.handle_resubmit(
            fresh.user_index(denied_text), "retry", request_id="retry"
        )
        await fresh.settled()

        attempt = fresh.leaf
        attempt_id = fresh.record.active_leaf
        assert attempt_id != denied_id
        assert attempt.parent_id == fresh.record.nodes[denied_id].parent_id
        if parent == "root":
            assert attempt.parent_id == fresh.record.root_id
        else:
            parent_node = fresh.record.nodes[attempt.parent_id or ""]
            assert parent_node.input is not None
            assert parent_node.input.content == "first"
        assert attempt.input is not None
        assert attempt.input.content == denied_text
        assert (attempt.status, attempt.checkpoint_state) == ("ok", "valid")
        assert fresh.record.nodes[denied_id].model_dump() == denied_before
        expected = [denied_text] if parent == "root" else ["first", denied_text]
        assert fresh.transport.user_texts(0) == expected
        assert fresh.recorder.continuation_allowed

    # The source record now holds both siblings; the denied branch is kept.
    partition = fresh.controller.partition
    assert partition is not None
    stored = await store.get(partition, conv_id)
    assert isinstance(stored, ConversationRecordV2)
    assert stored.nodes[denied_id].model_dump() == denied_before
    assert stored.active_leaf == attempt_id


@pytest.mark.anyio
@pytest.mark.parametrize("status", ["ok", "error"])
async def test_bookmark_to_stored_invalid_leaf_restores_it_selectable(
    status: str,
) -> None:
    """A bookmark pointer to the denied leaf restores that position too."""
    store = InMemoryConversationStore()
    conv_id, denied_id, _ = await _stored_denied_leaf(store, "exchange", status)

    async with _open_harness(store) as fresh:
        partition = fresh.controller.partition
        assert partition is not None
        target = await store.get(partition, conv_id)
        assert isinstance(target, ConversationRecordV2)
        await fresh.controller._restore_initial_exchange_record(
            target, node_id=denied_id
        )
        await _assert_restored_denied_position(
            fresh, denied_id, "second", status
        )


@pytest.mark.anyio
@pytest.mark.parametrize("with_child", [False, True])
@pytest.mark.parametrize("status", ["ok", "error"])
async def test_bookmark_to_denied_leaf_in_unresolved_record_is_refused(
    status: str, with_child: bool
) -> None:
    """A bookmark must land on its node or raise, never fall back to root.

    When the source record's own selection is unresolved (here a pending
    sibling), the restore is an isolated view, and an isolated view drops
    invalid-only branches. A pointer naming the stored ``invalid`` leaf is
    then not a restorable position: it raises, as R's
    ``shinychat_error_invalid_record`` does, instead of silently selecting
    the root. This also holds when the denied leaf survives in the view as
    the ancestor of a checkpoint (``with_child``).
    """
    store = InMemoryConversationStore()
    conv_id, denied_id, _ = await _stored_denied_leaf(store, "exchange", status)
    async with _open_harness(store) as fresh:
        partition = fresh.controller.partition
        assert partition is not None
        target = await store.get(partition, conv_id)
        assert isinstance(target, ConversationRecordV2)
        parent_id = target.nodes[denied_id].parent_id
        target.open_exchange(
            "unresolved", _stored_message("user", "typed"), parent_id=parent_id
        )
        assert target.active_leaf == "unresolved"
        assert not target.nodes["unresolved"].is_checkpoint
        if with_child:
            # A valid child keeps the denied node in the isolated view.
            target.open_exchange(
                "child", _stored_message("user", "next"), parent_id=denied_id
            )
            target.nodes["child"].status = "ok"
            target.nodes["child"].checkpoint = "valid"
            target.set_active_leaf("unresolved")

        with pytest.raises(ValueError, match="not a valid checkpoint"):
            await fresh.controller._restore_initial_exchange_record(
                target, node_id=denied_id
            )


def test_restorable_invalid_terminal_is_only_a_finished_input() -> None:
    """The fresh-restore widening is narrow (shinychat#5c5j, #wsxa)."""

    def node(
        *, input: bool = True, status: str = "ok", checkpoint: Any = "invalid"
    ) -> Any:
        record = new_conversation_record_v2(id="c", title="t", client_info={})
        if input:
            record.open_exchange("n", _stored_message("user", "q"))
        else:
            record.open_inputless_exchange()
        leaf = record.nodes[record.active_leaf or ""]
        leaf.status = cast(Any, status)
        leaf.checkpoint = checkpoint
        return leaf

    for status in ("ok", "error"):
        assert node_is_restorable_invalid_terminal(node(status=status))
        assert not node_is_restorable_invalid_terminal(
            node(input=False, status=status)
        )
    for status in ("cancelled", "pending"):
        assert not node_is_restorable_invalid_terminal(node(status=status))
    for status in ("ok", "error"):
        for checkpoint in ("valid", "candidate", None):
            assert not node_is_restorable_invalid_terminal(
                node(status=status, checkpoint=checkpoint)
            )


@pytest.mark.anyio
async def test_stored_inputless_invalid_leaf_still_restores_isolated() -> None:
    """Only input-bearing finished leaves widened: the rest still isolate."""
    store = InMemoryConversationStore()
    async with _open_harness(store) as writer:
        writer.transport.script = [_complete("first reply")]
        await writer.say("first")
        conv_id = writer.record.id
        partition = writer.controller.partition
        assert partition is not None
    stored = await store.get(partition, conv_id)
    assert isinstance(stored, ConversationRecordV2)
    stored.open_exchange("unresolved", _stored_message("user", "typed"))
    unresolved = stored.nodes["unresolved"]
    unresolved.status = "error"
    unresolved.checkpoint = "invalid"
    unresolved.input = None
    await store.put(partition, stored)

    async with _open_harness(store) as fresh:
        await fresh.controller.switch_to(conv_id)
        assert fresh.recorder.source_isolated
        assert "unresolved" not in fresh.record.nodes
