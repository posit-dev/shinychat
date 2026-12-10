"""A pre-reply assistant append stays in the pending exchange.

R keeps a notice appended before the real reply in the same pending node as
the accepted input and the reply, and the reply settles it once. Python's
``Chat.append_message()`` used to capture and settle the exchange on the
notice, so the real reply opened an inputless child, and the append's own
response-settlement wake-up ran history, bookmark and app-capture work for a
response that had not happened.

These tests drive the real auto-wired path (``Chat(client=chatlas.Chat)``)
with history on, ``on_save`` registered, and a bookmark callback standing in
for ``bookmark_on="response"``, so duplicate settlement is observable.
"""

from __future__ import annotations

import asyncio
from collections.abc import Awaitable, Callable
from typing import Any, cast

import httpx
import pytest
from shiny import reactive
from shiny.module import ResolvedId
from shiny.session import session_context
from shinychat import Chat
from shinychat._history import HistoryOptions
from shinychat._history_store import InMemoryConversationStore
from shinychat._history_types import TURNS_STATE_KEY, ConversationRecordV2
from test_history_controller import _RealHistorySession
from test_history_stop_certification import _complete, _Transport

chatlas = pytest.importorskip("chatlas")

CHAT_ID = "pending_append"


class _Harness:
    def __init__(self, chat: Chat, session: _RealHistorySession) -> None:
        self.chat = chat
        self.session = session
        self.transport = _Transport()
        self.store = InMemoryConversationStore()
        self.saves: list[dict[str, Any]] = []
        self.bookmarks = 0
        self.puts: list[ConversationRecordV2] = []
        self.with_on_save = False
        self._seq = 0

    @property
    def controller(self) -> Any:
        controller = self.chat.history._controller
        assert controller is not None
        return controller

    @property
    def record(self) -> ConversationRecordV2:
        record = self.controller._exchange_recorder.record
        assert record is not None
        return record

    async def submit(self, text: str) -> None:
        self._seq += 1
        cast(Any, self.session.input[self.chat.user_input_id]).set(
            {"text": text, "attachments": [], "seq": self._seq}
        )
        await reactive.flush()

    async def submit_slash(self, command: str, text: str = "") -> None:
        self._seq += 1
        cast(Any, self.session.input[self.chat._slash_command_id]).set(
            {
                "command": command,
                "userText": text,
                "echo": True,
                "seq": self._seq,
            }
        )
        await reactive.flush()

    def counters(self) -> dict[str, int]:
        record = self.controller._exchange_recorder.record
        return {
            "saves": len(self.saves),
            "bookmarks": self.bookmarks,
            "response_count": record.response_count if record else 0,
            "terminal_puts": self.terminal_puts(0),
        }

    async def settled(self) -> None:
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
        # Run the flush-scheduled response settlement, then anything it set
        # in motion.
        for _ in range(3):
            await reactive.flush()
            await asyncio.sleep(0.01)

    def displayed(self) -> list[tuple[str, str]]:
        return [
            (entry.message.role, entry.message.content)
            for entry in self.chat._transcript.read()
        ]

    def terminal_puts(self, since: int) -> int:
        """Store writes after ``since`` that persisted a settled leaf."""
        return sum(
            1
            for record in self.puts[since:]
            if record.nodes[record.active_leaf or ""].status != "pending"
        )


class _CountingStore(InMemoryConversationStore):
    def __init__(self, puts: list[ConversationRecordV2]) -> None:
        super().__init__()
        self._puts = puts

    async def put(self, partition: Any, record: Any) -> None:
        self._puts.append(record.model_copy(deep=True))
        await super().put(partition, record)


@pytest.fixture(params=["with_on_save", "without_on_save"])
async def harness(request: pytest.FixtureRequest):
    session = _RealHistorySession()
    session.input[ResolvedId(f"{CHAT_ID}_user_input")] = reactive.Value()
    session.input[ResolvedId(f"{CHAT_ID}_cancel")] = reactive.Value()
    session.input[ResolvedId(f"{CHAT_ID}_slash_command")] = reactive.Value()
    transport = _Transport()
    http_client = httpx.AsyncClient(
        transport=httpx.MockTransport(transport.handler)
    )
    client = chatlas.ChatOpenAICompletions(
        api_key="stub", model="stub", kwargs={"http_client": http_client}
    )
    puts: list[ConversationRecordV2] = []
    store = _CountingStore(puts)
    with session_context(cast(Any, session)):
        chat = Chat(
            CHAT_ID,
            client=client,
            history=HistoryOptions(
                restore_mode="none",
                scope="pending-append",
                store=store,
                title=None,
            ),
        )
    built = _Harness(chat, session)
    built.transport = transport
    built.store = store
    built.puts = puts
    built.with_on_save = request.param == "with_on_save"
    if built.with_on_save:

        @chat.history.on_save
        def _(values: dict[str, Any]) -> None:
            built.saves.append(dict(values))
            values["n"] = len(built.saves)

    async def count_bookmark() -> None:
        built.bookmarks += 1

    # The same private lifecycle `bookmark_on="response"` registers.
    chat._on_response_settled(count_bookmark)
    await reactive.flush()
    try:
        yield built
    finally:
        with reactive.isolate():
            chat.latest_message_stream.cancel()
        await asyncio.sleep(0)
        chat.destroy()
        await http_client.aclose()


def _notice_before_reply(
    harness: _Harness, observed: list[dict[str, Any]]
) -> Callable[[], Awaitable[None]]:
    """Append a notice inside the handler's own ``stream_async`` call, before
    the reply stream opens, as the history_out_of_band app does."""
    client = harness.chat.client.value  # type: ignore[union-attr]
    original = client.stream_async

    async def stream_async(*args: Any, **kwargs: Any) -> Any:
        await harness.chat.append_message("notice")
        record = harness.record
        leaf = record.nodes[record.active_leaf or ""]
        observed.append(
            {
                "nodes": list(record.nodes),
                "status": leaf.status,
                "checkpoint": leaf.checkpoint_state,
                "saves": len(harness.saves),
                "terminal_puts": harness.terminal_puts(0),
                "response_count": record.response_count,
                "turns_captured": TURNS_STATE_KEY in leaf.state,
            }
        )
        return await original(*args, **kwargs)

    client.stream_async = stream_async
    return stream_async


@pytest.mark.anyio
async def test_pre_reply_assistant_append_shares_the_pending_exchange(
    harness: _Harness,
) -> None:
    # Controls: a plain first and second exchange fix what one completion
    # costs in on_save calls, bookmarks and store writes.
    harness.transport.script = [_complete("plain answer")]
    await harness.submit("plain question")
    await harness.settled()
    assert harness.bookmarks == 1
    assert harness.record.response_count == 1
    saves_before = len(harness.saves)
    puts_before = len(harness.puts)
    harness.transport.script = [_complete("plain answer 2")]
    await harness.submit("plain question 2")
    await harness.settled()
    control_saves = len(harness.saves) - saves_before
    control_puts = harness.terminal_puts(puts_before)
    assert control_puts >= 1
    control_bookmarks = harness.bookmarks - 1
    assert control_bookmarks == 1
    assert harness.record.response_count == 2
    bookmarks_before = harness.bookmarks

    observed: list[dict[str, Any]] = []
    _notice_before_reply(harness, observed)
    harness.transport.script = [_complete("real answer")]
    exchange_before = list(harness.record.nodes)
    saves_before = len(harness.saves)
    puts_before = len(harness.puts)
    terminal_before = harness.terminal_puts(0)
    await harness.submit("notice question")
    await harness.settled()

    record = harness.record
    (before_reply,) = observed
    exchange_id = before_reply["nodes"][-1]
    assert before_reply["nodes"] == [*exchange_before, exchange_id]
    # Before the reply: the notice left the exchange pending, with no
    # terminal capture, no on_save, and no settlement or persisted frame.
    assert before_reply["status"] == "pending"
    assert before_reply["checkpoint"] == "candidate"
    assert before_reply["turns_captured"] is False
    assert before_reply["response_count"] == 2
    # Admitting the second input captured app values once (when on_save is
    # registered); the notice added nothing.
    assert before_reply["saves"] - saves_before == (
        1 if harness.with_on_save else 0
    )

    # After the reply: one input-bearing node holds notice then reply, and
    # there is no inputless sibling.
    assert list(record.nodes) == [*exchange_before, exchange_id]
    node = record.nodes[exchange_id]
    assert node.input is not None and node.input.content == "notice question"
    assert [m.as_stored_message().content for m in node.messages] == [
        "notice",
        "real answer",
    ]
    assert [m.as_stored_message().role for m in node.messages] == [
        "assistant",
        "assistant",
    ]
    assert (node.status, node.checkpoint_state) == ("ok", "valid")
    assert record.active_leaf == exchange_id
    assert harness.displayed()[-3:] == [
        ("user", "notice question"),
        ("assistant", "notice"),
        ("assistant", "real answer"),
    ]

    # One completion's worth of side effects, same as the control.
    assert record.response_count == 3
    assert harness.bookmarks - bookmarks_before == control_bookmarks
    assert len(harness.saves) - saves_before == control_saves
    # Settled writes match one plain completion; the notice wrote none (it
    # may only retry a pending marker, which carries no display).
    assert harness.terminal_puts(puts_before) == control_puts
    assert before_reply["terminal_puts"] == terminal_before

    stored = await harness.store.get(harness.controller.partition, record.id)
    assert isinstance(stored, ConversationRecordV2)
    assert list(stored.nodes) == list(record.nodes)
    assert [
        m.as_stored_message().content
        for m in stored.nodes[exchange_id].messages
    ] == ["notice", "real answer"]
    assert stored.response_count == 3


# --- Handler-return conclusion (shinychat#hm13) -----------------------------
#
# A handler whose reply is only complete appends has no producer to settle
# its exchange. R's dispatch_slash() concludes it when the handler returns;
# Python does the same, unless a stream is active or just registered.


def _destroy_handlers(harness: _Harness) -> None:
    """Drop every on_user_submit handler, including the client's own."""
    for effect in list(harness.chat._effects):
        if effect._fn.__name__ == "handle_user_input":
            effect.destroy()


async def _streamed_control(harness: _Harness) -> dict[str, int]:
    """Counters one ordinary streamed completion adds, as the yardstick."""

    @harness.chat.on_user_submit
    async def _(text: str) -> None:
        async def reply():
            yield "control reply"

        await harness.chat.append_message_stream(reply())

    before = harness.counters()
    await harness.submit("control question")
    await harness.settled()
    after = harness.counters()
    assert after["response_count"] - before["response_count"] == 1
    assert after["bookmarks"] - before["bookmarks"] == 1
    return {key: after[key] - before[key] for key in after}


def _assert_one_settled_exchange(
    harness: _Harness,
    *,
    input_text: str,
    contents: list[str],
    before: dict[str, int],
    control: dict[str, int],
    pending_nodes_before: list[str],
) -> None:
    record = harness.record
    (exchange_id,) = [
        node_id
        for node_id in record.nodes
        if node_id not in pending_nodes_before
    ]
    node = record.nodes[exchange_id]
    assert node.input is not None and node.input.content == input_text
    assert [m.as_stored_message().content for m in node.messages] == contents
    assert (node.status, node.checkpoint_state) == ("ok", "valid")
    assert record.active_leaf == exchange_id
    after = harness.counters()
    # Exactly one completion's side effects, like a streamed reply.
    assert {key: after[key] - before[key] for key in after} == control


@pytest.mark.anyio
@pytest.mark.parametrize("entry_point", ["on_user_submit", "slash"])
async def test_append_only_handler_concludes_when_it_returns(
    harness: _Harness, entry_point: str
) -> None:
    _destroy_handlers(harness)
    control = await _streamed_control(harness)
    nodes_before = list(harness.record.nodes)
    before = harness.counters()

    if entry_point == "on_user_submit":
        # Replace the control handler, which would otherwise stream a
        # second reply into this exchange.
        for effect in list(harness.chat._effects):
            if effect._fn.__name__ == "handle_user_input":
                effect.destroy()

        @harness.chat.on_user_submit
        async def _(text: str) -> None:
            await harness.chat.append_message("append-only reply")

        await harness.submit("append question")
        input_text = "append question"
    else:

        @harness.chat.slash_command("echo", "Echo")
        async def echo(text: str) -> None:
            await harness.chat.append_message(f"echoed {text}")

        await harness.submit_slash("echo", "hi")
        input_text = "/echo hi"
    await harness.settled()

    _assert_one_settled_exchange(
        harness,
        input_text=input_text,
        contents=[
            "append-only reply"
            if entry_point == "on_user_submit"
            else "echoed hi"
        ],
        before=before,
        control=control,
        pending_nodes_before=nodes_before,
    )
    record = harness.record
    stored = await harness.store.get(harness.controller.partition, record.id)
    assert isinstance(stored, ConversationRecordV2)
    stored_node = stored.nodes[record.active_leaf or ""]
    assert stored_node.status == "ok"
    assert [m.as_stored_message().content for m in stored_node.messages] == [
        m.as_stored_message().content
        for m in record.nodes[record.active_leaf or ""].messages
    ]
    assert stored.response_count == record.response_count


@pytest.mark.anyio
@pytest.mark.parametrize("append_first", [False, True])
async def test_stream_registered_at_handler_return_suppresses_conclusion(
    harness: _Harness, append_first: bool
) -> None:
    _destroy_handlers(harness)
    control = await _streamed_control(harness)
    nodes_before = list(harness.record.nodes)
    before = harness.counters()
    _destroy_handlers(harness)
    at_return: list[str] = []

    @harness.chat.on_user_submit
    async def _(text: str) -> None:
        if append_first:
            await harness.chat.append_message("notice")

        async def reply():
            yield "streamed reply"

        # The stream is registered against the exchange here, but its task
        # has not run when the handler returns.
        await harness.chat.append_message_stream(reply())
        node = harness.record.nodes[harness.record.active_leaf or ""]
        at_return.append(node.status)

    await harness.submit("stream question")
    # Right after the handler: still pending until the stream finishes.
    assert at_return == ["pending"]
    await harness.settled()

    _assert_one_settled_exchange(
        harness,
        input_text="stream question",
        contents=(["notice"] if append_first else []) + ["streamed reply"],
        before=before,
        control=control,
        pending_nodes_before=nodes_before,
    )


@pytest.mark.anyio
async def test_earlier_handler_does_not_conclude_for_a_later_streaming_handler(
    harness: _Harness,
) -> None:
    _destroy_handlers(harness)
    control = await _streamed_control(harness)
    nodes_before = list(harness.record.nodes)
    before = harness.counters()
    _destroy_handlers(harness)

    @harness.chat.on_user_submit
    async def notice(text: str) -> None:
        await harness.chat.append_message("notice")

    @harness.chat.on_user_submit
    async def answer(text: str) -> None:
        async def reply():
            yield "streamed reply"

        await harness.chat.append_message_stream(reply())

    await harness.submit("two handlers")
    await harness.settled()

    _assert_one_settled_exchange(
        harness,
        input_text="two handlers",
        contents=["notice", "streamed reply"],
        before=before,
        control=control,
        pending_nodes_before=nodes_before,
    )


@pytest.mark.anyio
async def test_handler_without_output_leaves_exchange_for_a_later_reply(
    harness: _Harness,
) -> None:
    _destroy_handlers(harness)

    @harness.chat.on_user_submit
    async def _(text: str) -> None:
        return None

    await harness.submit("answered later")
    await harness.settled()
    node = harness.record.nodes[harness.record.active_leaf or ""]
    assert node.status == "pending"
    assert harness.record.response_count == 0

    # A reply from outside the handler still lands in the same exchange.
    async def reply():
        yield "late reply"

    await harness.chat.append_message_stream(reply())
    await harness.settled()
    node = harness.record.nodes[harness.record.active_leaf or ""]
    assert node.status == "ok"
    assert [m.as_stored_message().content for m in node.messages] == [
        "late reply"
    ]


@pytest.mark.anyio
async def test_destroying_the_last_handler_hands_conclusion_to_the_previous_one(
    harness: _Harness,
) -> None:
    _destroy_handlers(harness)
    control = await _streamed_control(harness)
    nodes_before = list(harness.record.nodes)
    before = harness.counters()
    _destroy_handlers(harness)

    @harness.chat.on_user_submit
    async def first(text: str) -> None:
        await harness.chat.append_message("reply")

    @harness.chat.on_user_submit
    async def last(text: str) -> None:
        return None

    last.destroy()

    await harness.submit("one live handler")
    await harness.settled()

    _assert_one_settled_exchange(
        harness,
        input_text="one live handler",
        contents=["reply"],
        before=before,
        control=control,
        pending_nodes_before=nodes_before,
    )


# A handler that has finished must never leave its exchange pending, whether
# it raised after appending its reply or its conclusion-time capture failed
# (shinychat#rg2j). R concludes a failed slash handler as an error
# (`on_response_error`); a capture failure invalidates the checkpoint without
# relabeling an `ok` response.


def _nodes_before(harness: _Harness) -> list[str]:
    record = harness.controller._exchange_recorder.record
    return list(record.nodes) if record is not None else []


def _record_errors(harness: _Harness) -> list[BaseException]:
    """Collect the errors the app's error policy is asked to report."""
    harness.chat.on_error = "unhandled"
    errors: list[BaseException] = []
    original = harness.chat._raise_exception

    async def recording(e: BaseException) -> None:
        errors.append(e)
        # The effect machinery logs the re-raised error; keep that.
        await original(e)

    harness.chat._raise_exception = recording  # type: ignore[method-assign]
    return errors


def _record_actions(harness: _Harness) -> list[dict[str, Any]]:
    actions: list[dict[str, Any]] = []
    original_send = harness.chat._send_action

    async def recording_send(action: Any, *args: Any, **kwargs: Any) -> Any:
        actions.append(cast(dict[str, Any], action))
        return await original_send(action, *args, **kwargs)

    harness.chat._send_action = recording_send  # type: ignore[method-assign]
    return actions


async def _stored_leaf(harness: _Harness) -> Any:
    record = harness.record
    stored = await harness.store.get(harness.controller.partition, record.id)
    assert isinstance(stored, ConversationRecordV2)
    return stored.nodes[record.active_leaf or ""]


@pytest.mark.anyio
@pytest.mark.parametrize("entry_point", ["on_user_submit", "slash"])
async def test_handler_that_raises_after_appending_settles_its_exchange(
    harness: _Harness, entry_point: str
) -> None:
    _destroy_handlers(harness)
    errors = _record_errors(harness)
    nodes_before = _nodes_before(harness)
    before = harness.counters()

    if entry_point == "on_user_submit":

        @harness.chat.on_user_submit
        async def _(text: str) -> None:
            await harness.chat.append_message("reply before failure")
            raise RuntimeError("logging failed")

        input_text = "raise question"
        await harness.submit(input_text)
        assert [str(e) for e in errors] == ["logging failed"]
    else:

        @harness.chat.slash_command("boom", "Boom")
        async def boom(text: str) -> None:
            await harness.chat.append_message("reply before failure")
            raise RuntimeError("logging failed")

        input_text = "/boom hi"
        await harness.submit_slash("boom", "hi")
        assert [str(e) for e in errors] == ["logging failed"]
    await harness.settled()

    record = harness.record
    exchange_id = record.active_leaf or ""
    assert exchange_id not in nodes_before
    node = record.nodes[exchange_id]
    assert node.input is not None and node.input.content == input_text
    # A handler error is an exchange error outcome that keeps the reply.
    assert node.status == "error"
    assert node.error is not None
    assert [m.as_stored_message().content for m in node.messages] == [
        "reply before failure"
    ]
    assert node.checkpoint_state in ("valid", "candidate")
    assert record.active_leaf == exchange_id
    # One response settlement: the usual completion side effects, once.
    after = harness.counters()
    assert after["response_count"] - before["response_count"] == 1
    assert after["bookmarks"] - before["bookmarks"] == 1

    # The reply survives a reload of the stored record.
    stored_node = await _stored_leaf(harness)
    assert stored_node.status == "error"
    assert [m.as_stored_message().content for m in stored_node.messages] == [
        "reply before failure"
    ]


@pytest.mark.anyio
async def test_failing_last_handler_settles_the_exchange_an_earlier_handler_answered(
    harness: _Harness,
) -> None:
    _destroy_handlers(harness)
    errors = _record_errors(harness)
    nodes_before = _nodes_before(harness)

    @harness.chat.on_user_submit
    async def first(text: str) -> None:
        await harness.chat.append_message("first reply")

    @harness.chat.on_user_submit
    async def last(text: str) -> None:
        raise RuntimeError("last failed")

    await harness.submit("two handlers, last fails")
    assert [str(e) for e in errors] == ["last failed"]
    await harness.settled()

    exchange_id = harness.record.active_leaf or ""
    assert exchange_id not in nodes_before
    node = harness.record.nodes[exchange_id]
    assert node.status == "error"
    assert [m.as_stored_message().content for m in node.messages] == [
        "first reply"
    ]


@pytest.mark.anyio
async def test_failing_earlier_handler_leaves_the_exchange_to_the_last_handler(
    harness: _Harness,
) -> None:
    _destroy_handlers(harness)
    errors = _record_errors(harness)
    nodes_before = _nodes_before(harness)
    observed: list[str] = []

    @harness.chat.on_user_submit
    async def first(text: str) -> None:
        raise RuntimeError("first failed")

    @harness.chat.on_user_submit
    async def last(text: str) -> None:
        node = harness.record.nodes[harness.record.active_leaf or ""]
        observed.append(node.status)
        await harness.chat.append_message("last reply")

    await harness.submit("first fails")
    assert [str(e) for e in errors] == ["first failed"]
    await harness.settled()

    # The failing earlier handler did not settle the exchange out from
    # under the handler still to answer; the last one concluded it, and
    # the earlier failure makes that an error outcome.
    assert observed == ["pending"]
    exchange_id = harness.record.active_leaf or ""
    assert exchange_id not in nodes_before
    node = harness.record.nodes[exchange_id]
    assert node.status == "error"
    assert [m.as_stored_message().content for m in node.messages] == [
        "last reply"
    ]


@pytest.mark.anyio
async def test_handler_that_raises_with_a_stream_registered_leaves_it_to_the_stream(
    harness: _Harness,
) -> None:
    _destroy_handlers(harness)
    errors = _record_errors(harness)
    nodes_before = _nodes_before(harness)
    before = harness.counters()
    at_raise: list[str] = []

    @harness.chat.on_user_submit
    async def _(text: str) -> None:
        async def reply():
            yield "streamed reply"

        await harness.chat.append_message_stream(reply())
        node = harness.record.nodes[harness.record.active_leaf or ""]
        at_raise.append(node.status)
        raise RuntimeError("after stream registered")

    await harness.submit("stream then raise")
    assert [str(e) for e in errors] == ["after stream registered"]
    # The stream, not the failing handler, settles the exchange.
    assert at_raise == ["pending"]
    await harness.settled()

    exchange_id = harness.record.active_leaf or ""
    assert exchange_id not in nodes_before
    node = harness.record.nodes[exchange_id]
    assert (node.status, node.checkpoint_state) == ("ok", "valid")
    after = harness.counters()
    assert after["response_count"] - before["response_count"] == 1
    assert after["bookmarks"] - before["bookmarks"] == 1


@pytest.mark.anyio
@pytest.mark.parametrize("entry_point", ["on_user_submit", "slash"])
async def test_conclusion_capture_failure_settles_and_denies_follow_up(
    harness: _Harness, entry_point: str
) -> None:
    _destroy_handlers(harness)
    errors = _record_errors(harness)
    nodes_before = _nodes_before(harness)
    before = harness.counters()
    actions = _record_actions(harness)
    adapter = harness.controller.adapter
    original_turns_json = adapter.get_turns_json
    capture_broken = False

    def turns_json(*args: Any, **kwargs: Any) -> Any:
        if capture_broken:
            raise ValueError("turns cannot serialize")
        return original_turns_json(*args, **kwargs)

    adapter.get_turns_json = turns_json  # type: ignore[method-assign]

    async def reply() -> None:
        nonlocal capture_broken
        await harness.chat.append_message("reply")
        # Admission already validated the model state; only the capture at
        # handler return fails.
        capture_broken = True

    if entry_point == "on_user_submit":
        harness.chat.on_user_submit(reply)
        submit = harness.submit("capture fails")
    else:
        harness.chat.slash_command("cap", "Cap", reply)
        submit = harness.submit_slash("cap")
    await submit
    assert [str(e) for e in errors] == ["turns cannot serialize"]
    capture_broken = False
    await harness.settled()

    record = harness.record
    exchange_id = record.active_leaf or ""
    assert exchange_id not in nodes_before
    node = record.nodes[exchange_id]
    # Truthful: the response was ok; only its checkpoint is untrusted.
    assert (node.status, node.checkpoint_state) == ("ok", "invalid")
    assert [m.as_stored_message().content for m in node.messages] == ["reply"]
    # The settlement ran once and told the browser follow-up is denied here.
    update = [a for a in actions if a["type"] == "history_update"][-1]
    assert update["active_read_only"] is True
    assert update["active_can_resubmit"] is True
    metadata = [a for a in actions if a["type"] == "update_exchange_metadata"]
    rows = list(metadata[-1]["data"].values())
    assert [row.get("follow_up_denied") for row in rows] == [True]
    assert not harness.controller._exchange_recorder.continuation_allowed
    assert harness.counters()["bookmarks"] - before["bookmarks"] == 1

    # The store keeps the displayed reply as the invalid terminal, not a
    # pending shell whose messages persistence would drop (shinychat#09s6).
    stored_node = await _stored_leaf(harness)
    assert stored_node.input is not None
    assert stored_node.input.content == node.input.content  # type: ignore[union-attr]
    assert (stored_node.status, stored_node.checkpoint) == ("ok", "invalid")
    assert [m.as_stored_message().content for m in stored_node.messages] == [
        "reply"
    ]


@pytest.mark.anyio
@pytest.mark.parametrize("entry_point", ["on_user_submit", "slash"])
async def test_conclusion_capture_error_survives_a_failed_terminal_write(
    harness: _Harness, entry_point: str
) -> None:
    _destroy_handlers(harness)
    errors = _record_errors(harness)
    adapter = harness.controller.adapter
    original_turns_json = adapter.get_turns_json
    original_put = harness.store.put
    broken = False

    def turns_json(*args: Any, **kwargs: Any) -> Any:
        if broken:
            raise ValueError("turns cannot serialize")
        return original_turns_json(*args, **kwargs)

    async def put(partition: Any, record: Any) -> None:
        if broken:
            raise OSError("store unavailable")
        await original_put(partition, record)

    adapter.get_turns_json = turns_json  # type: ignore[method-assign]
    harness.store.put = put  # type: ignore[method-assign]

    async def reply() -> None:
        nonlocal broken
        await harness.chat.append_message("reply")
        broken = True

    if entry_point == "on_user_submit":
        harness.chat.on_user_submit(reply)
        submit = harness.submit("capture and write fail")
    else:
        harness.chat.slash_command("cap", "Cap", reply)
        submit = harness.submit_slash("cap")
    with pytest.warns(UserWarning, match="store unavailable"):
        await submit
    # The app's error policy sees the capture error, not the write error.
    assert [str(e) for e in errors] == ["turns cannot serialize"]
    broken = False
    await harness.settled()

    node = harness.record.nodes[harness.record.active_leaf or ""]
    assert (node.status, node.checkpoint_state) == ("ok", "invalid")
    assert not harness.controller._exchange_recorder.continuation_allowed
    # The failed terminal write left the durable marker pending.
    stored_node = await _stored_leaf(harness)
    assert stored_node.status == "pending"


@pytest.mark.anyio
async def test_earlier_handler_failure_settles_when_the_last_handler_is_silent(
    harness: _Harness,
) -> None:
    _destroy_handlers(harness)
    errors = _record_errors(harness)
    nodes_before = _nodes_before(harness)
    before = harness.counters()

    @harness.chat.on_user_submit
    async def first(text: str) -> None:
        raise RuntimeError("first failed")

    @harness.chat.on_user_submit
    async def last(text: str) -> None:
        return None

    await harness.submit("first fails, last silent")
    await harness.settled()

    assert [str(e) for e in errors] == ["first failed"]
    exchange_id = harness.record.active_leaf or ""
    assert exchange_id not in nodes_before
    node = harness.record.nodes[exchange_id]
    assert node.status == "error"
    assert node.messages == []
    after = harness.counters()
    assert after["response_count"] - before["response_count"] == 1
    assert after["bookmarks"] - before["bookmarks"] == 1


@pytest.mark.anyio
@pytest.mark.parametrize("entry_point", ["on_user_submit", "slash"])
async def test_handler_that_raises_before_appending_settles_as_error(
    harness: _Harness, entry_point: str
) -> None:
    _destroy_handlers(harness)
    errors = _record_errors(harness)
    nodes_before = _nodes_before(harness)
    before = harness.counters()

    if entry_point == "on_user_submit":

        @harness.chat.on_user_submit
        async def _(text: str) -> None:
            raise RuntimeError("failed early")

        await harness.submit("fails first")
    else:

        @harness.chat.slash_command("early", "Early")
        async def early(text: str) -> None:
            raise RuntimeError("failed early")

        await harness.submit_slash("early")
    await harness.settled()

    assert [str(e) for e in errors] == ["failed early"]
    record = harness.record
    exchange_id = record.active_leaf or ""
    assert exchange_id not in nodes_before
    node = record.nodes[exchange_id]
    assert node.input is not None
    assert node.status == "error"
    assert node.error is not None
    assert node.messages == []
    after = harness.counters()
    assert after["response_count"] - before["response_count"] == 1
    assert after["bookmarks"] - before["bookmarks"] == 1


# --- Per-submission handler completion (shinychat#xyg4) ---------------------
#
# The exchange concludes once every handler that was live and not suspended
# when the input was published has finished, whatever order they finish in.
# Registration order does not decide it: a suspended handler does not run,
# set_priority() reorders runs, and async bodies finish in any order.
#
# A handler registered after an earlier submission runs once at
# registration with that stale submission (`reactive.event` without
# `ignore_init`). These tests let that run pass, with the handlers ignoring
# any text but their own question, before suspending or reordering them.


async def _measured_control(
    harness: _Harness,
) -> tuple[dict[str, int], list[str], dict[str, int]]:
    """Clear the handlers and measure one streamed completion's side effects."""
    _destroy_handlers(harness)
    control = await _streamed_control(harness)
    nodes_before = list(harness.record.nodes)
    before = harness.counters()
    _destroy_handlers(harness)
    return control, nodes_before, before


@pytest.mark.anyio
async def test_suspended_last_handler_does_not_strand_a_complete_append(
    harness: _Harness,
) -> None:
    control, nodes_before, before = await _measured_control(harness)
    question = "suspended last"

    @harness.chat.on_user_submit
    async def first(text: str) -> None:
        if text == question:
            await harness.chat.append_message("reply")

    @harness.chat.on_user_submit
    async def last(text: str) -> None:
        if text == question:
            await harness.chat.append_message("suspended reply")

    await reactive.flush()
    last.suspend()

    await harness.submit(question)
    await harness.settled()

    _assert_one_settled_exchange(
        harness,
        input_text=question,
        contents=["reply"],
        before=before,
        control=control,
        pending_nodes_before=nodes_before,
    )
    stored_node = await _stored_leaf(harness)
    assert stored_node.status == "ok"
    assert [m.as_stored_message().content for m in stored_node.messages] == [
        "reply"
    ]


@pytest.mark.anyio
async def test_slow_earlier_handler_concludes_after_a_fast_silent_last(
    harness: _Harness,
) -> None:
    control, nodes_before, before = await _measured_control(harness)
    last_finished = asyncio.Event()

    @harness.chat.on_user_submit
    async def first(text: str) -> None:
        # Shiny runs each async effect body in its own task, so the last
        # registered handler returns while this one is still working.
        await asyncio.wait_for(last_finished.wait(), timeout=5)
        await harness.chat.append_message("slow reply")

    @harness.chat.on_user_submit
    async def last(text: str) -> None:
        last_finished.set()

    await harness.submit("slow first")
    await harness.settled()

    _assert_one_settled_exchange(
        harness,
        input_text="slow first",
        contents=["slow reply"],
        before=before,
        control=control,
        pending_nodes_before=nodes_before,
    )
    stored_node = await _stored_leaf(harness)
    assert stored_node.status == "ok"
    assert [m.as_stored_message().content for m in stored_node.messages] == [
        "slow reply"
    ]


@pytest.mark.anyio
async def test_set_priority_reorder_concludes_after_the_handler_that_runs_last(
    harness: _Harness,
) -> None:
    control, nodes_before, before = await _measured_control(harness)
    question = "reordered"
    ran: list[str] = []

    @harness.chat.on_user_submit
    async def first(text: str) -> None:
        if text == question:
            ran.append("first")
            await harness.chat.append_message("reply")

    @harness.chat.on_user_submit
    async def last(text: str) -> None:
        if text == question:
            ran.append("last")

    await reactive.flush()
    first.set_priority(0)

    await harness.submit(question)
    await harness.settled()

    assert ran == ["last", "first"]
    _assert_one_settled_exchange(
        harness,
        input_text=question,
        contents=["reply"],
        before=before,
        control=control,
        pending_nodes_before=nodes_before,
    )


@pytest.mark.anyio
async def test_earlier_failure_concludes_as_error_when_the_last_is_suspended(
    harness: _Harness,
) -> None:
    _destroy_handlers(harness)
    errors = _record_errors(harness)
    question = "fails, last suspended"

    @harness.chat.on_user_submit
    async def first(text: str) -> None:
        if text == question:
            await harness.chat.append_message("reply before failure")
            raise RuntimeError("first failed")

    @harness.chat.on_user_submit
    async def last(text: str) -> None:
        if text == question:
            await harness.chat.append_message("suspended reply")

    await reactive.flush()
    last.suspend()
    nodes_before = _nodes_before(harness)
    before = harness.counters()

    await harness.submit(question)
    await harness.settled()

    assert [str(e) for e in errors] == ["first failed"]
    exchange_id = harness.record.active_leaf or ""
    assert exchange_id not in nodes_before
    node = harness.record.nodes[exchange_id]
    assert node.status == "error"
    assert [m.as_stored_message().content for m in node.messages] == [
        "reply before failure"
    ]
    after = harness.counters()
    assert after["response_count"] - before["response_count"] == 1
    assert after["bookmarks"] - before["bookmarks"] == 1
    stored_node = await _stored_leaf(harness)
    assert stored_node.status == "error"


@pytest.mark.anyio
async def test_handler_destroyed_mid_run_does_not_strand_the_exchange(
    harness: _Harness,
) -> None:
    control, nodes_before, before = await _measured_control(harness)
    last_started = asyncio.Event()
    cancelled: list[bool] = []

    @harness.chat.on_user_submit
    async def first(text: str) -> None:
        await harness.chat.append_message("reply")

    @harness.chat.on_user_submit
    async def last(text: str) -> None:
        last_started.set()
        try:
            await asyncio.Event().wait()
        except asyncio.CancelledError:
            cancelled.append(True)
            raise

    async def destroy_when_started() -> None:
        await asyncio.wait_for(last_started.wait(), timeout=5)
        last.destroy()

    destroyer = asyncio.create_task(destroy_when_started())
    await harness.submit("destroyed mid-run")
    await destroyer
    await harness.settled()

    assert cancelled == [True]
    _assert_one_settled_exchange(
        harness,
        input_text="destroyed mid-run",
        contents=["reply"],
        before=before,
        control=control,
        pending_nodes_before=nodes_before,
    )


@pytest.mark.anyio
async def test_handler_destroyed_before_its_run_does_not_strand_the_exchange(
    harness: _Harness,
) -> None:
    control, nodes_before, before = await _measured_control(harness)
    ran: list[str] = []

    @harness.chat.on_user_submit
    async def first(text: str) -> None:
        ran.append("first")
        # Queued for this submission but not yet started.
        last.destroy()
        await harness.chat.append_message("reply")

    @harness.chat.on_user_submit
    async def last(text: str) -> None:
        ran.append("last")

    await harness.submit("destroyed before run")
    await harness.settled()

    assert ran == ["first"]
    _assert_one_settled_exchange(
        harness,
        input_text="destroyed before run",
        contents=["reply"],
        before=before,
        control=control,
        pending_nodes_before=nodes_before,
    )


@pytest.mark.anyio
async def test_resumed_handler_stream_settles_an_exchange_left_pending(
    harness: _Harness,
) -> None:
    control, nodes_before, before = await _measured_control(harness)
    question = "resumed later"

    @harness.chat.on_user_submit
    async def first(text: str) -> None:
        return None

    @harness.chat.on_user_submit
    async def last(text: str) -> None:
        if text != question:
            return

        async def reply():
            yield "resumed reply"

        await harness.chat.append_message_stream(reply())

    await reactive.flush()
    last.suspend()

    await harness.submit(question)
    await harness.settled()
    node = harness.record.nodes[harness.record.active_leaf or ""]
    # The only participant answered nothing, so the exchange waits.
    assert node.status == "pending"

    # The resumed handler is not a participant; its stream settles the
    # exchange as any later reply does.
    last.resume()
    await reactive.flush()
    await harness.settled()

    _assert_one_settled_exchange(
        harness,
        input_text=question,
        contents=["resumed reply"],
        before=before,
        control=control,
        pending_nodes_before=nodes_before,
    )
