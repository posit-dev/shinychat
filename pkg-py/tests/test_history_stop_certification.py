"""Stop certification: a cancelled checkpoint needs the accepted input.

Python captures a cancelled exchange's model context when the transcript
stream ends. chatlas records the user turn only once its producer has been
pulled far enough to start the request, so a Stop that lands before that
leaves a context holding the parent turns alone. Certifying it as a valid
checkpoint would let a follow-up silently omit the displayed, stopped input.

These tests drive the real auto-wired path (``Chat(client=chatlas.Chat)``
with history on) against a mocked HTTP transport. The behavioral reference is
R's ``stopped_tail_matches()``: the client turns after the admitted context
must open with the accepted input and end with an assistant turn.
"""

from __future__ import annotations

import asyncio
import json
from collections.abc import AsyncIterator, Awaitable, Callable
from typing import Any, cast

import httpx
import pytest
from shiny import reactive
from shiny.module import ResolvedId
from shiny.session import session_context
from shinychat import Chat
from shinychat._chat_types import ChatMessage
from shinychat._history import HistoryOptions
from shinychat._history_store import InMemoryConversationStore
from shinychat._history_types import TURNS_STATE_KEY, ConversationRecordV2
from test_history_controller import _RealHistorySession

chatlas = pytest.importorskip("chatlas")

CHAT_ID = "stop_certification"
# Markup, entities and a newline must survive the accepted-input match.
QUESTION = "stopped <b>question</b> & `code`\n  second line "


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


class _Transport:
    """A scripted chat-completions endpoint.

    Each request runs the next handler in ``script``. ``requests`` holds the
    JSON bodies, so a test can see exactly what the provider was sent.
    """

    def __init__(self) -> None:
        self.requests: list[dict[str, Any]] = []
        self.script: list[Callable[[], Awaitable[AsyncIterator[bytes]]]] = []
        self.entered = asyncio.Event()

    async def handler(self, request: httpx.Request) -> httpx.Response:
        self.requests.append(json.loads(request.content))
        self.entered.set()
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


async def _reply(text: str) -> AsyncIterator[bytes]:
    yield _sse(text)
    yield _sse("", finish=True)
    yield b"data: [DONE]\n\n"


def _complete(text: str) -> Callable[[], Awaitable[AsyncIterator[bytes]]]:
    async def respond() -> AsyncIterator[bytes]:
        return _reply(text)

    return respond


def _blocked_before_response(
    release: asyncio.Event,
) -> Callable[[], Awaitable[AsyncIterator[bytes]]]:
    """Hold the request before the provider answers, so chatlas has not yet
    recorded the user turn when the stream is cancelled."""

    async def respond() -> AsyncIterator[bytes]:
        await release.wait()
        return _reply("never delivered")

    return respond


def _partial_then_blocked(
    first_chunk_sent: asyncio.Event, release: asyncio.Event
) -> Callable[[], Awaitable[AsyncIterator[bytes]]]:
    async def body() -> AsyncIterator[bytes]:
        yield _sse("partial answer")
        first_chunk_sent.set()
        await release.wait()
        yield _sse(" and the rest")
        yield _sse("", finish=True)
        yield b"data: [DONE]\n\n"

    async def respond() -> AsyncIterator[bytes]:
        return body()

    return respond


class _Harness:
    def __init__(self, chat: Chat, session: _RealHistorySession) -> None:
        self.chat = chat
        self.session = session
        self.transport = _Transport()
        self.store = InMemoryConversationStore()
        self._seq = 0

    @property
    def client(self) -> Any:
        return self.chat.client.value  # type: ignore[union-attr]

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

    async def submit(self, text: str, attachments: list[Any] | None = None):
        self._seq += 1
        cast(Any, self.session.input[self.chat.user_input_id]).set(
            {"text": text, "attachments": attachments or [], "seq": self._seq}
        )
        await reactive.flush()

    async def stop(self) -> None:
        cast(Any, self.session.input[ResolvedId(f"{CHAT_ID}_cancel")]).set(
            self._seq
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
        await reactive.flush()

    def client_user_texts(self) -> list[str]:
        return [
            content["text"]
            for turn in self.client.get_turns()
            if turn.role == "user"
            for content in turn.model_dump(mode="json")["contents"]
            if content["content_type"] == "text"
        ]


@pytest.fixture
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
    store = InMemoryConversationStore()
    with session_context(cast(Any, session)):
        chat = Chat(
            CHAT_ID,
            client=client,
            history=HistoryOptions(
                restore_mode="none",
                scope="stop-certification",
                store=store,
                title=None,
            ),
        )
    await reactive.flush()
    built = _Harness(chat, session)
    built.transport = transport
    built.store = store
    try:
        yield built
    finally:
        with reactive.isolate():
            chat.latest_message_stream.cancel()
        await asyncio.sleep(0)
        chat.destroy()
        await http_client.aclose()


def _stopped_node(harness: _Harness):
    record = harness.record
    assert record.active_leaf is not None
    return record.nodes[record.active_leaf]


@pytest.mark.anyio
async def test_stop_before_the_producer_records_input_is_not_a_checkpoint(
    harness: _Harness,
) -> None:
    release = asyncio.Event()
    harness.transport.script = [
        _complete("first reply"),
        _blocked_before_response(release),
    ]
    await harness.submit("first question")
    await harness.settled()
    assert _stopped_node(harness).status == "ok"
    parent_id = harness.record.active_leaf

    # The second request is held at the transport: chatlas has not recorded
    # the user turn when the stream task is cancelled.
    harness.transport.entered.clear()
    await harness.submit("stopped question")
    await asyncio.wait_for(harness.transport.entered.wait(), timeout=5)
    with reactive.isolate():
        harness.chat.latest_message_stream.cancel()
    await harness.settled()

    node = _stopped_node(harness)
    assert node.parent_id == parent_id
    assert node.input is not None and node.input.content == "stopped question"
    assert (node.status, node.checkpoint_state) == ("cancelled", "invalid")
    # No new model/app checkpoint, and nothing fabricated for the client.
    assert node.state == {}
    assert harness.client_user_texts() == ["first question"]
    stored = await harness.store.get(
        harness.controller.partition, harness.record.id
    )
    assert isinstance(stored, ConversationRecordV2)
    assert stored.nodes[node.parent_id or ""].state[TURNS_STATE_KEY]
    assert stored.nodes[stored.active_leaf or ""].state == {}

    # The terminal stays browsable but refuses ordinary typed continuation.
    recorder = harness.controller._exchange_recorder
    assert recorder.selected_not_sent
    assert not recorder.continuation_allowed
    assert (
        await harness.chat._record_accepted_user_input_with_capture(
            ChatMessage(content="typed continuation", role="user")
        )
        is False
    )
    assert len(harness.transport.requests) == 2

    # Retry recovers through the valid parent and resends the stopped input.
    harness.transport.script = [_complete("recovered")]
    stopped_index = next(
        index
        for index, entry in enumerate(harness.chat._transcript.read())
        if entry.message.role == "user"
        and entry.message.content == "stopped question"
    )
    await harness.controller.handle_resubmit(
        stopped_index, "retry", request_id="retry"
    )
    await harness.settled()
    assert harness.transport.user_texts(2) == [
        "first question",
        "stopped question",
    ]
    assert harness.client_user_texts() == ["first question", "stopped question"]


@pytest.mark.anyio
async def test_ordinary_partial_stop_stays_a_continuable_checkpoint(
    harness: _Harness,
) -> None:
    first_chunk_sent = asyncio.Event()
    release = asyncio.Event()
    harness.transport.script = [
        _partial_then_blocked(first_chunk_sent, release),
        _complete("follow-up reply"),
    ]
    await harness.submit(QUESTION)
    await asyncio.wait_for(first_chunk_sent.wait(), timeout=5)
    await harness.stop()
    release.set()
    await harness.settled()

    node = _stopped_node(harness)
    assert (node.status, node.checkpoint_state) == ("cancelled", "valid")
    turns = node.state[TURNS_STATE_KEY]
    data = cast(list[dict[str, Any]], turns.data)
    assert [turn["role"] for turn in data] == ["user", "assistant"]
    assert harness.client_user_texts() == [QUESTION]

    # Continuation in the live session carries the stopped exchange.
    await harness.submit("follow-up")
    await harness.settled()
    assert harness.transport.user_texts(1) == [QUESTION, "follow-up"]
    assert any(
        message["role"] == "assistant"
        and "partial answer" in _text(message["content"])
        for message in harness.transport.requests[1]["messages"]
    )


@pytest.mark.anyio
async def test_attachment_only_partial_stop_stays_a_continuable_checkpoint(
    harness: _Harness,
) -> None:
    from shinychat._attachments import Attachment

    first_chunk_sent = asyncio.Event()
    release = asyncio.Event()
    harness.transport.script = [
        _partial_then_blocked(first_chunk_sent, release),
        _complete("follow-up reply"),
    ]
    # chatlas records blank text as a placeholder, not as the empty input.
    await harness.submit(
        "",
        [Attachment.from_data(b"notes", mime="text/plain", name="notes.txt")],
    )
    await asyncio.wait_for(first_chunk_sent.wait(), timeout=5)
    await harness.stop()
    release.set()
    await harness.settled()

    node = _stopped_node(harness)
    assert node.input is not None and node.input.content == ""
    assert (node.status, node.checkpoint_state) == ("cancelled", "valid")

    await harness.submit("follow-up")
    await harness.settled()
    assert len(harness.transport.requests) == 2


@pytest.mark.anyio
async def test_ordinary_partial_stop_continues_after_reload(
    harness: _Harness,
) -> None:
    first_chunk_sent = asyncio.Event()
    release = asyncio.Event()
    harness.transport.script = [
        _partial_then_blocked(first_chunk_sent, release),
        _complete("reloaded reply"),
    ]
    await harness.submit("stopped question")
    await asyncio.wait_for(first_chunk_sent.wait(), timeout=5)
    await harness.stop()
    release.set()
    await harness.settled()
    conversation_id = harness.record.id

    await harness.controller.new_chat()
    assert harness.client.get_turns() == []
    await harness.controller.switch_to(conversation_id)
    assert harness.client_user_texts() == ["stopped question"]

    await harness.submit("after reload")
    await harness.settled()
    assert harness.transport.user_texts(1) == [
        "stopped question",
        "after reload",
    ]


@pytest.mark.anyio
@pytest.mark.parametrize(
    ("tail", "certified"),
    [
        ([], False),
        ([{"role": "user", "content": "question"}], False),
        (
            [
                {"role": "user", "content": "another input"},
                {"role": "assistant", "content": "partial"},
            ],
            False,
        ),
        (
            [
                {"role": "assistant", "content": "partial"},
                {"role": "user", "content": "question"},
            ],
            False,
        ),
        (
            [
                {"role": "user", "content": "question"},
                {"role": "assistant", "content": "partial"},
            ],
            True,
        ),
        (
            [
                {
                    "role": "user",
                    "content": [{"type": "text", "text": "question"}],
                },
                {"role": "assistant", "content": "partial"},
            ],
            True,
        ),
        (
            [
                {"role": "user", "content": "question"},
                {"role": "assistant", "content": "tool request"},
                {"role": "user", "content": "tool result"},
                {"role": "assistant", "content": "partial"},
            ],
            True,
        ),
    ],
)
async def test_stop_is_certified_only_by_the_accepted_input_and_assistant_tail(
    tail: list[dict[str, Any]], certified: bool
) -> None:
    from shinychat._chat_transcript import ChatTranscript, TranscriptEntry
    from test_history_controller import (
        _FakeAdapter,
        _make_controller,
        _sent,
        _stored_message,
    )

    adapter = _FakeAdapter()
    controller, _ = _make_controller(adapter=adapter)
    recorder = controller._exchange_recorder
    assert recorder is not None
    transcript = ChatTranscript(
        on_accepted_input=recorder.accepted_input,
        on_stream_started=recorder.stream_started,
        on_stream_finished=recorder.stream_finished,
    )
    parent_turns = list(adapter.turns)
    exchange_id = await transcript.record_accepted_input_and_notify(
        _stored_message("user", "question")
    )
    adapter.turns = [*parent_turns, *tail]
    await transcript.start_stream(
        stream_id="stream",
        entry=TranscriptEntry(message=_stored_message("assistant", "")),
        owner_task=None,
        exchange_id=exchange_id,
        send=_sent,
    )
    await transcript.end_stream(
        stream_id="stream", status="cancelled", error=None, send=_sent
    )

    assert recorder.record is not None
    node = recorder.record.nodes[exchange_id]
    assert node.status == "cancelled"
    if certified:
        assert node.checkpoint_state == "valid"
        assert node.state[TURNS_STATE_KEY].data == tail
        assert recorder.continuation_allowed
    else:
        assert node.checkpoint_state == "invalid"
        assert node.state == {}
        assert recorder.selected_not_sent
        assert not recorder.continuation_allowed
        # Nothing is fabricated for the client.
        assert adapter.turns == [*parent_turns, *tail]
