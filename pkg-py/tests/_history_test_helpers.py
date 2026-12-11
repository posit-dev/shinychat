from __future__ import annotations

import asyncio
from typing import TYPE_CHECKING, Any

from shiny import reactive

if TYPE_CHECKING:
    from shinychat import Chat
    from shinychat._history_controller import HistoryController
from shinychat._history_types import (
    ConversationNode,
    ConversationRecordV1,
    ConversationRecordV2,
    utcnow,
)


def branch_from(
    record: ConversationRecordV1,
    fork_parent_id: str | None,
    turns: list[dict[str, Any]],
    ui: list[dict[str, Any]] | None = None,
) -> str:
    """Create a sibling node directly on a v1 `record` for fixtures.

    Production v1 code never branched this way, and the v2 exchange tree
    branches through resubmit/open_exchange instead. This exists solely to
    build branched v1 fixtures for tests.
    """
    node_id = f"n_{record.next_node_seq:04d}"
    record.next_node_seq += 1
    record.nodes[node_id] = ConversationNode(
        parent=fork_parent_id, turns=turns, ui=ui
    )
    if fork_parent_id is not None:
        record.nodes[fork_parent_id].children.append(node_id)
    record.current_leaf = node_id
    record.updated_at = utcnow()
    return node_id


async def replay_exchange_record(
    controller: HistoryController,
    record: ConversationRecordV2 | None = None,
) -> None:
    """Replay an exchange-tree record through the controller's restore path.

    Defaults to the recorder's live record; a no-op when there is none.
    """
    recorder = controller._exchange_recorder
    target = recorder.record if record is None else record
    if target is None:
        return
    node_ids, planned_state, source_isolated = (
        controller._prepare_exchange_restore(target)
    )
    async with controller._destructive_mutation():
        async with controller._exchange_mutation():
            await controller._restore_exchange_record_locked(
                target,
                node_ids=node_ids,
                planned_state=planned_state,
                source_isolated=source_isolated,
            )


async def complete_reply(
    transcript: Any,
    recorder: Any,
    exchange_id: str | None,
    message: Any,
    *,
    icon: str | None = None,
    stream_id: str = "reply",
) -> None:
    """Complete an open exchange with a streamed assistant reply.

    The real response stream is the only thing that settles a pending
    exchange: a complete assistant append before it is pre-reply UI that the
    exchange retains. Tests that need a finished response drive this instead
    of a complete append. It wires the recorder's stream callbacks onto
    ``transcript`` when the test built it without them.
    """
    from shinychat._chat_transcript import TranscriptEntry
    from shinychat._chat_types import StoredMessage

    if transcript._on_stream_started is None:
        transcript._on_stream_started = recorder.stream_started
    if transcript._on_stream_updated is None:
        transcript._on_stream_updated = recorder.stream_updated
    if transcript._on_stream_finished is None:
        transcript._on_stream_finished = recorder.stream_finished

    async def sent() -> bool:
        return True

    assert await transcript.start_stream(
        stream_id=stream_id,
        entry=TranscriptEntry(
            message=StoredMessage(role=message.role, segments=[]), icon=icon
        ),
        owner_task=None,
        exchange_id=exchange_id,
        send=sent,
    )
    assert await transcript.transition_stream(
        stream_id=stream_id,
        source_segments=[],
        message=message,
        operation="replace",
        send=sent,
    )
    assert await transcript.end_stream(
        stream_id=stream_id, status=None, error=None, send=sent
    )


async def append_reply(chat: Any, content: str) -> None:
    """Complete the open exchange with a streamed assistant reply on a ``Chat``.

    A complete ``append_message()`` before the reply is pre-reply UI that the
    pending exchange retains, so tests that need a finished response stream
    one, as the built-in client does, and wait for its terminal outcome.
    """
    import asyncio

    from shiny import reactive

    async def chunks():
        yield content

    await chat.append_message_stream(chunks())
    while True:
        with reactive.isolate():
            status = chat.latest_message_stream.status()
        if status != "running" and chat._transcript.active_stream_id is None:
            return
        await asyncio.sleep(0.005)


async def settle_chat(chat: Chat, *, timeout: float = 5) -> None:
    """Wait until `chat` has no stream running and its settlement is delivered.

    Shared by the harness `settled()` methods in the history tests.
    """
    # A submission or retry can publish its accepted input without flushing,
    # so the handler that starts the provider stream has not run yet. Flush
    # first, or the wait below sees an idle chat and returns early while the
    # new node is still pending.
    await reactive.flush()

    async def wait() -> None:
        while True:
            with reactive.isolate():
                status = chat.latest_message_stream.status()
            if (
                status != "running"
                and chat._transcript.active_stream_id is None
            ):
                return
            await asyncio.sleep(0.01)

    await asyncio.wait_for(wait(), timeout=timeout)
    await reactive.flush()
    # Deliver the response settlement the stream's end scheduled; the
    # production wake-up needs a real server flush.
    await asyncio.wait_for(
        chat._join_response_settlement_pump(), timeout=timeout
    )
