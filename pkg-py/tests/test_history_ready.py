"""``@chat.history.on_ready``: dispatch after the initial history decision."""

from __future__ import annotations

import asyncio
import warnings
from typing import Any, Awaitable, Callable, cast
from unittest.mock import MagicMock, patch

import pytest
import shinychat._history_plan as history_plan_module
from _history_test_helpers import settle_chat
from shiny import reactive
from shiny.session import session_context
from shinychat import Chat
from shinychat._history_store import (
    ConversationPartition,
    InMemoryConversationStore,
)
from shinychat._history_types import new_conversation_record_v2
from shinychat.types import HistoryReady
from test_chat_history import (
    _build_initial_history_chat,
    _capture_history_effects,
    _history_updates,
    _LiveSession,
    _MockClient,
)


async def _noop_settled(restored: bool) -> None:
    return None


async def _seeded_store(chat_id: str) -> InMemoryConversationStore:
    store = InMemoryConversationStore()
    await store.put(
        ConversationPartition(chat_id=chat_id, scope="test"),
        new_conversation_record_v2(
            title="target", id="c_target", client_info={}
        ),
    )
    return store


async def _run_init(chat: Chat, session: Any, init: Any) -> None:
    with session_context(cast(Any, session)), reactive.isolate():
        await init()


def _ready_warnings(caught: "list[warnings.WarningMessage]") -> list[str]:
    return [
        str(w.message)
        for w in caught
        if "Could not run the history on_ready callback" in str(w.message)
    ]


@pytest.mark.anyio
async def test_ready_fresh_fires_once_after_admission_and_greeting() -> None:
    events: list[Any] = []

    async def settled(restored: bool) -> None:
        events.append(("settled", restored))

    chat, session, init = await _build_initial_history_chat(
        "ready_fresh",
        InMemoryConversationStore(),
        restore_mode="none",
        hook=settled,
    )
    restore_calls: list[Any] = []
    chat.history.on_restore(restore_calls.append)

    @chat.history.on_ready
    def first(ready: HistoryReady) -> None:
        events.append(
            ("first", ready, chat.history._initial_history_initialized)
        )

    @chat.history.on_ready
    async def second(ready: HistoryReady) -> None:
        events.append(("second", ready))

    await _run_init(chat, session, init)
    ready = HistoryReady(restored=False, read_only=False, conversation_id=None)
    # Registration order, after the greeting hook, and after admission opened.
    assert events == [
        ("settled", False),
        ("first", ready, True),
        ("second", ready),
    ]
    assert restore_calls == []
    # The initial decision only: the init effect never dispatches twice.
    await _run_init(chat, session, init)
    assert len(events) == 3


@pytest.mark.anyio
async def test_ready_registered_before_history_is_enabled() -> None:
    session = _LiveSession()
    handlers: dict[str, Callable[[], Awaitable[None]]] = {}
    with (
        patch.object(reactive, "effect", _capture_history_effects(handlers)),
        session_context(cast(Any, session)),
    ):
        chat = Chat(
            "ready_before_enable",
            client=cast(Any, _MockClient()),
            history=False,
        )
        calls: list[HistoryReady] = []
        # Registration is safe before history is enabled.
        chat.history.on_ready(calls.append)
        assert chat.history._controller is None
        chat.history._store = InMemoryConversationStore()
        chat.history._scope = "test"
        chat.history._restore_mode = "none"
        chat.history.enable()
    assert calls == []
    await _run_init(chat, session, handlers["_init_history"])
    assert calls == [
        HistoryReady(restored=False, read_only=False, conversation_id=None)
    ]


@pytest.mark.anyio
async def test_ready_restored_reports_conversation_id() -> None:
    chat_id = "ready_restored"
    chat, session, init = await _build_initial_history_chat(
        chat_id,
        await _seeded_store(chat_id),
        restore_mode="browser",
        hook=_noop_settled,
        current_id="c_target",
    )
    seen: list[HistoryReady] = []
    chat.history.on_ready(seen.append)
    await _run_init(chat, session, init)
    assert seen == [
        HistoryReady(restored=True, read_only=False, conversation_id="c_target")
    ]


@pytest.mark.anyio
async def test_ready_read_only_restore_fires_with_read_only() -> None:
    chat_id = "ready_read_only"
    chat, session, init = await _build_initial_history_chat(
        chat_id,
        await _seeded_store(chat_id),
        restore_mode="browser",
        hook=_noop_settled,
        current_id="c_target",
    )

    def failing_restore(values: dict[str, Any]) -> None:
        raise RuntimeError("app state is gone")

    chat.history.on_restore(failing_restore)
    seen: list[HistoryReady] = []
    chat.history.on_ready(seen.append)
    with warnings.catch_warnings():
        warnings.simplefilter("ignore")
        await _run_init(chat, session, init)
    assert seen == [
        HistoryReady(restored=True, read_only=True, conversation_id="c_target")
    ]
    updates = _history_updates(session)
    assert updates[-1]["active_read_only"] is True


async def _run_failed_restore(
    chat_id: str,
    *,
    ready: Callable[[HistoryReady], Any],
    hook: Callable[[bool], Awaitable[None]] = _noop_settled,
    fail_update: bool = False,
) -> tuple[Chat, Any]:
    chat, session, init = await _build_initial_history_chat(
        chat_id,
        await _seeded_store(chat_id),
        restore_mode="browser",
        hook=hook,
        current_id="c_target",
    )
    chat.history.on_ready(ready)
    controller = chat.history._controller
    assert controller is not None

    def fail_preflight(*_args: Any, **_kwargs: Any) -> Any:
        raise ValueError("initial preflight failed")

    if fail_update:

        async def fail_history_update() -> None:
            raise RuntimeError("history update failed")

        controller.send_history_update = fail_history_update  # type: ignore[method-assign]

    with (
        patch.object(history_plan_module, "preflight_state", fail_preflight),
        patch("shiny.ui.notification_show", MagicMock()),
        warnings.catch_warnings(),
    ):
        warnings.simplefilter("ignore")
        await _run_init(chat, session, init)
    return chat, session


@pytest.mark.anyio
async def test_ready_failed_restore_recovers_and_fires_once() -> None:
    events: list[Any] = []

    async def settled(restored: bool) -> None:
        events.append(("settled", restored))

    chat, session = await _run_failed_restore(
        "ready_failed_restore",
        ready=lambda ready: events.append(("ready", ready)),
        hook=settled,
    )
    assert chat.history._initial_history_initialized
    assert events == [
        ("settled", False),
        (
            "ready",
            HistoryReady(restored=False, read_only=False, conversation_id=None),
        ),
    ]
    assert len(_history_updates(session)) == 1


@pytest.mark.anyio
async def test_ready_does_not_fire_when_failed_restore_never_admits() -> None:
    seen: list[HistoryReady] = []
    chat, _session = await _run_failed_restore(
        "ready_failed_unpublished", ready=seen.append, fail_update=True
    )
    assert not chat.history._initial_history_initialized
    assert seen == []


@pytest.mark.anyio
@pytest.mark.parametrize("failed_restore", [False, True])
async def test_ready_callback_error_warns_and_continues(
    failed_restore: bool,
) -> None:
    chat_id = f"ready_error_{failed_restore}"
    after: list[HistoryReady] = []

    def broken(ready: HistoryReady) -> None:
        raise RuntimeError("seeding failed")

    async def broken_async(ready: HistoryReady) -> None:
        raise ValueError("async seeding failed")

    chat, session, init = await _build_initial_history_chat(
        chat_id,
        await _seeded_store(chat_id),
        restore_mode="browser" if failed_restore else "none",
        hook=_noop_settled,
        current_id="c_target" if failed_restore else None,
    )
    chat.history.on_ready(broken)
    chat.history.on_ready(broken_async)
    chat.history.on_ready(after.append)

    def fail_preflight(*_args: Any, **_kwargs: Any) -> Any:
        raise ValueError("initial preflight failed")

    with (
        patch.object(history_plan_module, "preflight_state", fail_preflight),
        patch("shiny.ui.notification_show", MagicMock()),
        warnings.catch_warnings(record=True) as caught,
    ):
        warnings.simplefilter("always")
        # An ordinary failure must not escape the init effect.
        await _run_init(chat, session, init)

    messages = _ready_warnings(caught)
    assert len(messages) == 2
    assert "seeding failed" in messages[0]
    assert "async seeding failed" in messages[1]
    assert len(after) == 1
    assert chat.history._initial_history_initialized


@pytest.mark.anyio
@pytest.mark.parametrize("is_async", [False, True])
async def test_ready_callback_cancellation_propagates(is_async: bool) -> None:
    chat, session, init = await _build_initial_history_chat(
        f"ready_cancel_{is_async}",
        InMemoryConversationStore(),
        restore_mode="none",
        hook=_noop_settled,
    )
    later: list[HistoryReady] = []

    async def cancelled_async(ready: HistoryReady) -> None:
        raise asyncio.CancelledError()

    def cancelled_sync(ready: HistoryReady) -> None:
        raise asyncio.CancelledError()

    cancelled = cancelled_async if is_async else cancelled_sync
    chat.history.on_ready(cancelled)
    chat.history.on_ready(later.append)
    with pytest.raises(asyncio.CancelledError):
        await _run_init(chat, session, init)
    assert later == []


@pytest.mark.anyio
async def test_ready_callback_can_append_and_stream_after_admission() -> None:
    chat, session, init = await _build_initial_history_chat(
        "ready_work",
        InMemoryConversationStore(),
        restore_mode="none",
        hook=_noop_settled,
    )

    # Work dropped before the decision is not replayed afterwards.
    with pytest.warns(UserWarning, match="The append was ignored because"):
        await chat.append_message("too early")

    async def producer():
        yield "streamed "
        yield "seed"

    @chat.history.on_ready
    async def seed(ready: HistoryReady) -> None:
        await chat.append_message("seeded by ready")
        await chat.append_message_stream(producer())

    await _run_init(chat, session, init)

    await settle_chat(chat)
    # The callback's append and root stream were admitted; the earlier
    # dropped append was not replayed.
    assert [
        cast(Any, entry.message.segments[0]).content
        for entry in chat._transcript.read()
    ] == ["seeded by ready", "streamed seed"]


@pytest.mark.anyio
async def test_ready_not_fired_again_for_new_chat() -> None:
    chat, session, init = await _build_initial_history_chat(
        "ready_new_chat",
        InMemoryConversationStore(),
        restore_mode="none",
        hook=_noop_settled,
    )
    seen: list[HistoryReady] = []
    restore_calls: list[Any] = []
    chat.history.on_ready(seen.append)
    chat.history.on_restore(restore_calls.append)
    await _run_init(chat, session, init)
    controller = chat.history._controller
    assert controller is not None
    with session_context(cast(Any, session)), reactive.isolate():
        await controller.new_chat()
    assert len(seen) == 1
    assert restore_calls == []
