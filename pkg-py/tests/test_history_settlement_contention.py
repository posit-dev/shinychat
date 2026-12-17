"""An accepted input waits for the response settlements it would pre-empt.

Under concurrent effects, ``on_flushed`` fires at round end rather than after
the round's effects finish, so the pump that settles exchange N can be queued
behind the ``_on_user_input`` capture that opens exchange N+1. Settling after
N+1 opened would act on N+1's pending leaf, so input acceptance first waits
for owed settlements: ``Chat`` waits on the settlement pump before its
admission checks, and the recorder rechecks under its lock (releasing it to
wait and retry) to close the time-of-check/time-of-use gap (shinychat#0764).

These tests hold the recorder lock while the input and the pump queue, release
it, and assert the persisted record is well formed and N's settlement was
recorded, not skipped, whichever contender started first.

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
from contextlib import asynccontextmanager
from typing import Any, Literal, cast

import httpx
import pytest
from shiny import reactive
from shiny.module import ResolvedId
from shiny.session import session_context
from shinychat import Chat
from shinychat._chat_types import ChatMessage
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
        self.on_save_fails = False
        self.receipts: list[tuple[str, Any]] = []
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
            {
                "text": text,
                "attachments": [],
                "seq": self._seq,
                "client_message_id": f"c-{self._seq}",
            }
        )
        await reactive.flush()

    async def slash(self, text: str) -> None:
        """Send ``/echo <text>`` (echoed, with no registered handler)."""
        cast(Any, self.session.input[self.chat._slash_command_id]).set(
            {
                "command": "echo",
                "userText": text,
                "echo": True,
                "client_message_id": "s-1",
                "seq": self._seq,
            }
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

    async def wait_for_runner(self) -> None:
        async def wait() -> None:
            while self.chat._response_settlement_runner is None:
                await asyncio.sleep(0)

        await asyncio.wait_for(wait(), timeout=5)

    async def idle(self, ticks: int = 20) -> None:
        for _ in range(ticks):
            await asyncio.sleep(0)

    async def contend(self, order: Order, next_input: str) -> None:
        """Settle the pending exchange and accept ``next_input`` in ``order``.

        The recorder lock is held while the contenders queue. An input waits
        for the pump before it opens N+1, so whichever contender starts
        first, exactly one lock waiter (the pump's consumer) forms, N stays
        the active leaf, and the input is still pending.
        """
        assert self.chat._pending_response_settlements, (
            "the finished reply should have a settlement pending"
        )
        settled_id = self.record.active_leaf

        async def settle() -> None:
            await self.chat._join_response_settlement_pump()

        async def accept_input() -> None:
            await self.submit(next_input)

        lock = self.recorder.lock
        await lock.acquire()
        tasks: list[asyncio.Task[None]] = []
        try:
            if order == "settle_first":
                tasks.append(asyncio.create_task(settle()))
                await self.wait_for_waiters(1)
                tasks.append(asyncio.create_task(accept_input()))
            else:
                tasks.append(asyncio.create_task(accept_input()))
                await self.wait_for_waiters(1)
            await self.wait_for_runner()
            await self.idle()
            assert len(lock._waiters or ()) == 1
            assert self.record.active_leaf == settled_id
            assert not tasks[-1].done()
        finally:
            lock.release()
        await asyncio.wait_for(asyncio.gather(*tasks), timeout=5)
        # Any pump work the contenders scheduled must drain too.
        await asyncio.wait_for(
            self.chat._join_response_settlement_pump(), timeout=5
        )


@asynccontextmanager
async def _open_harness(
    *, with_on_save: bool, history: bool = True
) -> AsyncIterator[_Harness]:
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
            )
            if history
            else False,
        )
    built = _Harness(chat, session)
    built.puts = puts

    if with_on_save:

        @chat.history.on_save
        def _(values: dict[str, Any]) -> None:
            built.saves += 1
            if built.on_save_fails:
                raise ValueError("app capture failed")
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

    original_received = chat._send_input_received
    original_rejected = chat._send_input_rejected

    async def received(client_message_id: Any) -> Any:
        built.receipts.append(("received", client_message_id))
        return await original_received(client_message_id)

    async def rejected(client_message_id: Any) -> Any:
        built.receipts.append(("rejected", client_message_id))
        return await original_rejected(client_message_id)

    chat._send_input_received = received  # type: ignore[method-assign]
    chat._send_input_rejected = rejected  # type: ignore[method-assign]
    try:
        yield built
    finally:
        with reactive.isolate():
            chat.latest_message_stream.cancel()
        await asyncio.sleep(0)
        chat.destroy()
        await http_client.aclose()


@pytest.fixture(params=["with_on_save", "without_on_save"])
async def harness(request: pytest.FixtureRequest):
    async with _open_harness(
        with_on_save=request.param == "with_on_save"
    ) as built:
        yield built


@pytest.fixture
async def harness_on_save():
    async with _open_harness(with_on_save=True) as built:
        yield built


@pytest.fixture
async def harness_no_history():
    async with _open_harness(with_on_save=False, history=False) as built:
        yield built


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
    _assert_settlement_recorded(
        harness, settled_id=settled_id, delivered=1, response_count_before=0
    )


@pytest.mark.anyio
async def test_settlement_recorded_when_input_wins_the_lock(
    harness: _Harness,
) -> None:
    """The shinychat#0764 regression: the input starts first, N still settles."""
    await harness.submit("question 0")
    settled_id = harness.record.active_leaf
    assert settled_id is not None
    await harness.stream_reply("reply 0")

    await harness.contend("input_first", "question 1")

    _assert_settlement_recorded(
        harness, settled_id=settled_id, delivered=1, response_count_before=0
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
            _assert_settlement_recorded(
                harness,
                settled_id=settled_id,
                delivered=turn + 1,
                response_count_before=count_before,
            )
    assert [str(w.message) for w in caught] == []


def _has_input(record: ConversationRecordV2, text: str) -> bool:
    return any(
        node.input is not None and node.input.content == text
        for node in record.nodes.values()
    )


async def _open_exchange(harness: _Harness, reply: str = "reply 0") -> str:
    """Submit question 0 and finish its reply, leaving N's settlement owed."""
    await harness.submit("question 0")
    settled_id = harness.record.active_leaf
    assert settled_id is not None
    await harness.stream_reply(reply)
    assert harness.chat._response_settlement_owed()
    return settled_id


@pytest.mark.anyio
async def test_stream_finish_queued_ahead_of_input_is_still_settled(
    harness: _Harness,
) -> None:
    """The recorder rechecks under its lock (the time-of-check gap).

    ``stream_finished`` is queued on the lock ahead of the input, and no
    settlement exists yet when Chat checks, so only the recorder's recheck
    under the lock sees that N's settlement became owed.
    """
    await harness.submit("question 0")
    settled_id = harness.record.active_leaf
    assert settled_id is not None
    finish = asyncio.Event()

    async def chunks() -> AsyncIterator[str]:
        yield "reply 0"
        await finish.wait()

    await harness.chat.append_message_stream(chunks())
    # Let the first chunk land; the stream then waits for ``finish``.
    await asyncio.sleep(0.05)

    lock = harness.recorder.lock
    await lock.acquire()
    try:
        finish.set()
        await harness.wait_for_waiters(1)  # the stream's stream_finished
        assert not harness.chat._response_settlement_owed()
        input_task = asyncio.create_task(harness.submit("question 1"))
        await harness.wait_for_waiters(2)  # ...with the input behind it
    finally:
        lock.release()
    await asyncio.wait_for(input_task, timeout=5)
    await asyncio.wait_for(
        harness.chat._join_response_settlement_pump(), timeout=5
    )

    _assert_well_formed(harness, settled_id=settled_id, next_input="question 1")
    _assert_settlement_recorded(
        harness, settled_id=settled_id, delivered=1, response_count_before=0
    )


@pytest.mark.anyio
@pytest.mark.parametrize("order", ["settle_first", "input_first"])
async def test_response_consumers_see_the_settled_leaf_not_the_next_input(
    harness: _Harness, order: Order
) -> None:
    """Bookmark consumers run before N+1 opens, so they point at N."""
    leaves: list[str | None] = []

    async def record_target() -> None:
        leaves.append(harness.recorder.record.active_leaf)

    harness.chat._on_response_settled(record_target)
    settled_id = await _open_exchange(harness)

    await harness.contend(order, "question 1")

    assert leaves == [settled_id]


@pytest.mark.anyio
async def test_slow_consumer_holds_the_input_until_it_finishes(
    harness: _Harness,
) -> None:
    gate = asyncio.Event()

    async def slow() -> None:
        await gate.wait()

    harness.chat._on_response_settled(slow)
    settled_id = await _open_exchange(harness)

    input_task = asyncio.create_task(harness.submit("question 1"))
    await harness.idle()
    assert not input_task.done()
    assert harness.receipts == [("received", "c-1")]
    assert harness.record.active_leaf == settled_id
    assert not _has_input(harness.record, "question 1")

    gate.set()
    await asyncio.wait_for(input_task, timeout=5)

    _assert_well_formed(harness, settled_id=settled_id, next_input="question 1")
    assert harness.receipts == [("received", "c-1"), ("received", "c-2")]


@pytest.mark.anyio
async def test_failing_consumer_warns_and_the_input_is_still_admitted(
    harness: _Harness,
) -> None:
    async def boom() -> None:
        raise RuntimeError("consumer exploded")

    harness.chat._on_response_settled(boom)
    settled_id = await _open_exchange(harness)

    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter("always")
        await asyncio.wait_for(harness.submit("question 1"), timeout=5)

    assert [str(w.message) for w in caught] == [
        "Chat response settlement callback failed: consumer exploded"
    ]
    _assert_well_formed(harness, settled_id=settled_id, next_input="question 1")
    assert harness.receipts[-1] == ("received", "c-2")


@pytest.mark.anyio
@pytest.mark.parametrize("order", ["settle_first", "input_first"])
async def test_failed_app_capture_at_settlement_rejects_the_next_input(
    harness_on_save: _Harness, order: Order
) -> None:
    """Admission is judged against the settled state, not the stale one."""
    harness = harness_on_save
    settled_id = await _open_exchange(harness)
    harness.on_save_fails = True

    with warnings.catch_warnings(record=True):
        warnings.simplefilter("always")
        await harness.contend(order, "question 1")

    record = harness.record
    assert record.nodes[settled_id].checkpoint_state == "invalid"
    assert record.active_leaf == settled_id
    assert not _has_input(record, "question 1")
    assert not any(_has_input(put, "question 1") for put in harness.puts)
    assert harness.receipts[-1] == ("rejected", "c-2")


@pytest.mark.anyio
async def test_destroy_while_input_waits_does_not_hang_or_admit(
    harness: _Harness,
) -> None:
    settled_id = await _open_exchange(harness)
    lock = harness.recorder.lock
    await lock.acquire()
    try:
        input_task = asyncio.create_task(harness.submit("question 1"))
        await harness.wait_for_waiters(1)
        harness.chat.destroy()
    finally:
        lock.release()

    await asyncio.wait_for(asyncio.wait({input_task}), timeout=5)
    assert not input_task.cancelled()
    assert harness.record.active_leaf == settled_id
    assert not _has_input(harness.record, "question 1")
    assert ("received", "c-2") not in harness.receipts


@pytest.mark.anyio
async def test_cancelled_input_wait_still_records_the_settlement(
    harness: _Harness,
) -> None:
    settled_id = await _open_exchange(harness)
    lock = harness.recorder.lock
    await lock.acquire()
    try:
        # Cancel the admission call itself: the reactive flush runs effects
        # in tasks of its own, so cancelling a submit would not reach it.
        input_task = asyncio.create_task(
            harness.chat._record_accepted_user_input_with_capture(
                ChatMessage(content="question 1", role="user")
            )
        )
        await harness.wait_for_waiters(1)
        await harness.wait_for_runner()
        input_task.cancel()
        await asyncio.wait({input_task}, timeout=5)
        assert input_task.done()
    finally:
        lock.release()

    # The pump survived its waiter's cancellation and finishes the delivery.
    await asyncio.wait_for(
        harness.chat._join_response_settlement_pump(), timeout=5
    )
    _assert_settlement_recorded(
        harness, settled_id=settled_id, delivered=1, response_count_before=0
    )
    assert harness.record.active_leaf == settled_id
    assert not _has_input(harness.record, "question 1")


@pytest.mark.anyio
async def test_input_recorded_from_a_settlement_consumer_fails_fast(
    harness: _Harness,
) -> None:
    """Waiting on the pump from inside the pump would wait on itself."""
    errors: list[BaseException] = []

    async def reenter() -> None:
        try:
            await harness.chat._record_accepted_user_input_with_capture(
                ChatMessage(content="from a consumer", role="user")
            )
        except RuntimeError as error:
            errors.append(error)

    harness.chat._on_response_settled(reenter)
    await _open_exchange(harness)

    await asyncio.wait_for(
        harness.chat._join_response_settlement_pump(), timeout=5
    )

    assert len(errors) == 1
    assert "response settlement is being delivered" in str(errors[0])
    assert not _has_input(harness.record, "from a consumer")


@pytest.mark.anyio
async def test_input_waits_for_settlement_with_history_off(
    harness_no_history: _Harness,
) -> None:
    """Chat's wait alone covers history off: bookmark consumers see N only."""
    harness = harness_no_history
    gate = asyncio.Event()
    seen: list[list[str]] = []

    async def snapshot_after_gate() -> None:
        await gate.wait()
        with reactive.isolate():
            seen.append([str(m["content"]) for m in harness.chat.messages()])

    harness.chat._on_response_settled(snapshot_after_gate)
    await harness.submit("question 0")
    await harness.stream_reply("reply 0")

    input_task = asyncio.create_task(harness.submit("question 1"))
    await harness.idle()
    assert not input_task.done()
    assert harness.receipts == [("received", "c-1")]

    gate.set()
    await asyncio.wait_for(input_task, timeout=5)

    assert seen == [["question 0", "reply 0"]]
    assert harness.receipts == [("received", "c-1"), ("received", "c-2")]


@pytest.mark.anyio
async def test_slash_command_echo_waits_for_the_settlement(
    harness: _Harness,
) -> None:
    gate = asyncio.Event()

    async def slow() -> None:
        await gate.wait()

    harness.chat._on_response_settled(slow)
    settled_id = await _open_exchange(harness)

    task = asyncio.create_task(harness.slash("question 1"))
    await harness.idle()
    assert not task.done()
    assert harness.record.active_leaf == settled_id
    assert harness.receipts == [("received", "c-1")]

    gate.set()
    await asyncio.wait_for(task, timeout=5)

    assert harness.settlements_delivered == 1
    assert harness.record.nodes[settled_id].checkpoint_state == "valid"
    assert _has_input(harness.record, "/echo question 1")
    assert harness.receipts[-1] == ("received", "s-1")


@pytest.mark.anyio
async def test_slash_command_echo_refused_after_failed_capture_is_not_acked(
    harness_on_save: _Harness,
) -> None:
    """The once-unreachable defensive branch: rejected, never acknowledged."""
    harness = harness_on_save
    settled_id = await _open_exchange(harness)
    harness.on_save_fails = True

    with warnings.catch_warnings(record=True):
        warnings.simplefilter("always")
        await asyncio.wait_for(harness.slash("question 1"), timeout=5)

    assert harness.record.nodes[settled_id].checkpoint_state == "invalid"
    assert not any(_has_input(put, "/echo question 1") for put in harness.puts)
    assert harness.receipts[-1] == ("rejected", "s-1")


@pytest.mark.anyio
async def test_staged_edit_does_not_wait_on_the_input_path(
    harness: _Harness,
) -> None:
    """A staged input skips the wait: the mutation already drained the pump."""
    settled_id = await _open_exchange(harness)
    waits = 0
    original = harness.chat._await_response_settlements_before_input

    async def counting() -> bool:
        nonlocal waits
        waits += 1
        return await original()

    harness.chat._await_response_settlements_before_input = counting  # type: ignore[method-assign]

    await asyncio.wait_for(
        harness.recorder._host.handle_edit(
            0, "question 0, edited", [], request_id="edit-1"
        ),
        timeout=5,
    )

    assert waits == 0
    assert harness.settlements_delivered == 1
    assert harness.record.nodes[settled_id].checkpoint_state == "valid"
    assert _has_input(harness.record, "question 0, edited")


async def _wait_until(predicate: Any) -> None:
    async def wait() -> None:
        while not predicate():
            await asyncio.sleep(0)

    await asyncio.wait_for(wait(), timeout=5)


@pytest.mark.anyio
async def test_switch_queued_with_a_waiting_input_refuses_the_input(
    harness: _Harness,
) -> None:
    """Both wake from the same pump; the input meets the switch's block."""
    await harness.submit("question 0")
    first_id = harness.record.id
    controller = harness.recorder._host
    await controller.new_chat()
    await harness.submit("other 0")
    other_id = harness.record.id
    assert other_id != first_id
    await harness.stream_reply("other reply")
    assert harness.chat._response_settlement_owed()

    lock = harness.recorder.lock
    await lock.acquire()
    try:
        input_task = asyncio.create_task(harness.submit("question 1"))
        await harness.wait_for_waiters(1)
        switch_task = asyncio.create_task(controller.switch_to(first_id))
        await _wait_until(
            lambda: harness.chat._destructive_history_blocks_input
        )
    finally:
        lock.release()

    with warnings.catch_warnings(record=True):
        warnings.simplefilter("always")
        await asyncio.wait_for(asyncio.wait({input_task}), timeout=5)
        await asyncio.wait_for(switch_task, timeout=5)

    assert harness.settlements_delivered == 1
    assert not any(_has_input(put, "question 1") for put in harness.puts)
    assert ("received", "c-3") not in harness.receipts
    assert harness.record.id == first_id
    assert not harness.chat._destructive_history_blocks_input


@pytest.mark.anyio
async def test_new_chat_queued_with_a_waiting_input_keeps_the_input_in_the_old_chat(
    harness: _Harness,
) -> None:
    """New chat does not block input: the settled chat keeps the input tail.

    Unlike a switch, New chat reserves no input block, so the waiting input
    wakes with the new chat from the same pump, is admitted after N settled,
    and then New chat resets to an empty conversation.
    """
    settled_id = await _open_exchange(harness)
    controller = harness.recorder._host
    lock = harness.recorder.lock
    await lock.acquire()
    try:
        input_task = asyncio.create_task(harness.submit("question 1"))
        await harness.wait_for_waiters(1)
        new_chat_task = asyncio.create_task(controller.new_chat())
        await harness.idle()
    finally:
        lock.release()
    await asyncio.wait_for(asyncio.gather(input_task, new_chat_task), timeout=5)

    saved = harness.puts[-1]
    assert saved.nodes[settled_id].checkpoint_state == "valid"
    assert saved.response_count == 1
    assert _has_input(saved, "question 1")
    assert harness.settlements_delivered == 1
    assert harness.receipts[-1] == ("received", "c-2")
    assert harness.recorder.record is None
