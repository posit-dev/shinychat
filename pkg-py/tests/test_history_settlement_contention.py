"""The response-settlement pump and an accepted input contend for the recorder.

Under concurrent effects, ``on_flushed`` fires at round end rather than after
the round's effects finish, so the pump that settles exchange N can overlap the
``_on_user_input`` capture that opens exchange N+1. Both serialize on the
recorder lock, and whichever acquires it first runs first. These tests hold
the lock, queue the two contenders in a chosen order, release, and assert the
persisted record is well formed either way: N is settled and a valid
checkpoint, N+1 is the pending leaf with its input exactly once, and the
settlement the pump owed N is not lost.

They drive the real auto-wired path (``Chat(client=chatlas.Chat)``) with
history on, with and without ``on_save`` (app capture changes what
settlement owes), and a bookmark callback standing in for
``bookmark_on="response"`` so each delivered settlement is countable.
"""

from __future__ import annotations

import asyncio
import random
import warnings
from collections.abc import AsyncIterator
from typing import Any, Literal, cast

import httpx
import pytest
from shiny import reactive
from shiny.module import ResolvedId
from shiny.session import session_context
from shinychat import Chat
from shinychat._history import HistoryOptions
from shinychat._history_store import InMemoryConversationStore
from shinychat._history_types import ConversationRecordV2
from test_history_controller import _RealHistorySession
from test_history_stop_certification import _Transport

chatlas = pytest.importorskip("chatlas")

CHAT_ID = "settlement_contention"

Order = Literal["settle_first", "input_first"]


class _CountingStore(InMemoryConversationStore):
    def __init__(self, puts: list[ConversationRecordV2]) -> None:
        super().__init__()
        self._puts = puts

    async def put(self, partition: Any, record: Any) -> None:
        self._puts.append(record.model_copy(deep=True))
        await super().put(partition, record)


class _Harness:
    def __init__(self, chat: Chat, session: _RealHistorySession) -> None:
        self.chat = chat
        self.session = session
        self.puts: list[ConversationRecordV2] = []
        self.saves = 0
        self.settlements_delivered = 0
        self._seq = 0

    @property
    def recorder(self) -> Any:
        controller = self.chat.history._controller
        assert controller is not None
        return controller._exchange_recorder

    @property
    def record(self) -> ConversationRecordV2:
        record = self.recorder.record
        assert record is not None
        return record

    async def submit(self, text: str) -> None:
        self._seq += 1
        cast(Any, self.session.input[self.chat.user_input_id]).set(
            {"text": text, "attachments": [], "seq": self._seq}
        )
        await reactive.flush()

    async def stream_reply(self, text: str) -> None:
        """Finish a reply stream without delivering its settlement.

        The stream's end schedules a settlement; the pump only runs on a
        server flush, which these tests never trigger, so the settlement
        stays pending for the test to deliver under its own lock order.
        """

        async def chunks() -> AsyncIterator[str]:
            yield text

        await self.chat.append_message_stream(chunks())
        while True:
            with reactive.isolate():
                status = self.chat.latest_message_stream.status()
            if (
                status != "running"
                and self.chat._transcript.active_stream_id is None
            ):
                return
            await asyncio.sleep(0.005)

    async def wait_for_waiters(self, count: int) -> None:
        lock = self.recorder.lock

        async def wait() -> None:
            while len(lock._waiters or ()) < count:
                await asyncio.sleep(0)

        await asyncio.wait_for(wait(), timeout=5)

    async def contend(self, order: Order, next_input: str) -> None:
        """Settle the pending exchange and accept ``next_input`` in ``order``.

        The recorder lock is held while the contenders queue, and a contender
        is queued before the next starts (asyncio locks wake waiters FIFO),
        so ``order`` is the order they acquire the lock.
        """
        assert self.chat._pending_response_settlements, (
            "the finished reply should have a settlement pending"
        )

        async def settle() -> None:
            await self.chat._join_response_settlement_pump()

        async def accept_input() -> None:
            await self.submit(next_input)

        starters = {"settle_first": settle, "input_first": accept_input}
        first, second = (
            ("settle_first", "input_first")
            if order == "settle_first"
            else ("input_first", "settle_first")
        )
        lock = self.recorder.lock
        await lock.acquire()
        tasks: list[asyncio.Task[None]] = []
        try:
            tasks.append(asyncio.create_task(starters[first]()))
            await self.wait_for_waiters(1)
            tasks.append(asyncio.create_task(starters[second]()))
            await self.wait_for_waiters(2)
        finally:
            lock.release()
        await asyncio.wait_for(asyncio.gather(*tasks), timeout=5)
        # Any pump work the contenders scheduled must drain too.
        await asyncio.wait_for(
            self.chat._join_response_settlement_pump(), timeout=5
        )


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
    with session_context(cast(Any, session)):
        chat = Chat(
            CHAT_ID,
            client=client,
            history=HistoryOptions(
                restore_mode="none",
                scope="settlement-contention",
                store=_CountingStore(puts),
                title=None,
            ),
        )
    built = _Harness(chat, session)
    built.puts = puts
    if request.param == "with_on_save":

        @chat.history.on_save
        def _(values: dict[str, Any]) -> None:
            built.saves += 1
            values["n"] = built.saves

    async def count_settlement() -> None:
        built.settlements_delivered += 1

    # The same private lifecycle `bookmark_on="response"` registers.
    chat._on_response_settled(count_settlement)
    await reactive.flush()
    # The test owns the pump wake-up. In production it fires at the end of a
    # reactive round, while a later input's effect may still be in flight;
    # here each test fires it under the lock order it is exercising.
    cast(Any, chat)._schedule_response_settlement_wakeup = lambda: None
    # The provider is never called: no handler answers, tests stream replies.
    for effect in list(chat._effects):
        if effect._fn.__name__ == "handle_user_input":
            effect.destroy()
    try:
        yield built
    finally:
        with reactive.isolate():
            chat.latest_message_stream.cancel()
        await asyncio.sleep(0)
        chat.destroy()
        await http_client.aclose()


def _assert_well_formed(
    harness: _Harness, *, settled_id: str, next_input: str
) -> None:
    """The persisted record is structurally sound, whichever contender won."""
    record = harness.record
    nodes = record.nodes

    # Tree shape: every link is mutual and the active path is connected.
    assert record.active_leaf in nodes
    path = record.path_node_ids()
    assert path[0] == record.root_id
    assert path[-1] == record.active_leaf
    for node_id, node in nodes.items():
        if node.parent_id is not None:
            assert node_id in nodes[node.parent_id].children
        for child in node.children:
            assert nodes[child].parent_id == node_id
        assert len(set(node.children)) == len(node.children)
        if node.selected_child is not None:
            assert node.selected_child in node.children

    # N finished with its reply; N+1 is the pending leaf holding the input,
    # and the input is recorded exactly once.
    assert nodes[settled_id].status == "ok"
    leaf = nodes[record.active_leaf or ""]
    assert record.active_leaf != settled_id
    assert leaf.parent_id == settled_id
    assert leaf.status == "pending"
    assert leaf.input is not None and leaf.input.content == next_input
    assert (
        sum(
            1
            for node in nodes.values()
            if node.input is not None and node.input.content == next_input
        )
        == 1
    )

    # The store holds exactly the live record.
    stored = harness.puts[-1]
    assert stored.model_dump(mode="json") == record.model_dump(mode="json")


def _assert_settlement_recorded(
    harness: _Harness,
    *,
    settled_id: str,
    delivered: int,
    response_count_before: int,
) -> None:
    """The settlement N owed was delivered and recorded, not skipped."""
    assert harness.settlements_delivered == delivered
    assert harness.record.response_count == response_count_before + 1
    assert harness.record.nodes[settled_id].checkpoint_state == "valid"


@pytest.mark.anyio
@pytest.mark.parametrize("order", ["settle_first", "input_first"])
async def test_settlement_pump_vs_accepted_input_lock_orders(
    harness: _Harness, order: Order
) -> None:
    await harness.submit("question 0")
    settled_id = harness.record.active_leaf
    assert settled_id is not None
    await harness.stream_reply("reply 0")

    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter("always")
        await harness.contend(order, "question 1")

    assert [str(w.message) for w in caught] == []
    _assert_well_formed(harness, settled_id=settled_id, next_input="question 1")
    # Delivery happens in both orders; only what it recorded differs.
    assert harness.settlements_delivered == 1
    if order == "settle_first":
        _assert_settlement_recorded(
            harness,
            settled_id=settled_id,
            delivered=1,
            response_count_before=0,
        )


@pytest.mark.anyio
@pytest.mark.xfail(
    strict=True,
    raises=AssertionError,
    reason=(
        "shinychat#0764: response_settled() settles the active leaf, which "
        "an input that won the lock first has already moved to the pending "
        "N+1, so N's settlement is skipped"
    ),
)
async def test_settlement_recorded_when_input_wins_the_lock(
    harness: _Harness,
) -> None:
    await harness.submit("question 0")
    settled_id = harness.record.active_leaf
    assert settled_id is not None
    await harness.stream_reply("reply 0")

    await harness.contend("input_first", "question 1")

    _assert_settlement_recorded(
        harness,
        settled_id=settled_id,
        delivered=1,
        response_count_before=0,
    )


@pytest.mark.anyio
async def test_settlement_vs_accepted_input_soak_random_lock_orders(
    harness: _Harness,
) -> None:
    turns = 20
    rng = random.Random(20260614)
    orders: list[Order] = ["settle_first", "input_first"] * (turns // 2)
    rng.shuffle(orders)
    await harness.submit("question 0")
    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter("always")
        for turn, order in enumerate(orders):
            settled_id = harness.record.active_leaf
            assert settled_id is not None
            count_before = harness.record.response_count
            await harness.stream_reply(f"reply {turn}")
            await harness.contend(order, f"question {turn + 1}")
            _assert_well_formed(
                harness,
                settled_id=settled_id,
                next_input=f"question {turn + 1}",
            )
            assert harness.settlements_delivered == turn + 1
            if order == "settle_first":
                _assert_settlement_recorded(
                    harness,
                    settled_id=settled_id,
                    delivered=turn + 1,
                    response_count_before=count_before,
                )
    assert [str(w.message) for w in caught] == []
