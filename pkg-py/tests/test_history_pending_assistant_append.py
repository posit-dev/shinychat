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
