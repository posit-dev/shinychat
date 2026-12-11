from __future__ import annotations

from typing import Any, cast

import pytest
from _session_api_contract import FakeSessionReactiveApi
from shiny import Inputs, Session
from shiny.module import ResolvedId
from shiny.session import session_context
from shinychat import Chat, chat_ui
from shinychat.express import Chat as ChatExpress


class _MockSession(FakeSessionReactiveApi):
    ns: ResolvedId = ResolvedId("")
    app: object = None
    id: str = "mock-session"
    input: Any

    def __init__(self) -> None:
        self.input = Inputs({}, ns=ResolvedId(""))

    def on_ended(self, callback: object) -> None:
        pass

    def on_destroy(self, callback: object) -> None:
        pass

    def _increment_busy_count(self) -> None:
        pass

    def _decrement_busy_count(self) -> None:
        pass

    async def _unhandled_error(self, e: Exception) -> None:
        # py-shiny 1.7.0 routes effect errors here instead of killing the
        # flush; swallow in the mock (a real session logs and closes).
        pass

    async def send_custom_message(self, type: str, message: Any) -> None:
        pass


test_session = cast(Session, _MockSession())


def test_chat_messages_removed():
    with session_context(test_session):
        with pytest.raises(
            TypeError, match=r"`Chat\(messages=\.\.\.\)` has been removed"
        ):
            Chat(id="chat", messages=["Hello"])  # type: ignore[arg-type]


def test_chat_messages_removed_with_history_false():
    with session_context(test_session):
        with pytest.raises(
            TypeError, match=r"`Chat\(messages=\.\.\.\)` has been removed"
        ):
            Chat(id="chat", messages=["Hello"], history=False)  # type: ignore[arg-type]


def test_chat_ui_messages_removed():
    with pytest.raises(
        TypeError, match=r"`chat_ui\(messages=\.\.\.\)` has been removed"
    ):
        chat_ui("chat", messages=["Hello"])  # type: ignore[arg-type]


def test_chat_dot_ui_messages_removed():
    with session_context(test_session):
        chat = ChatExpress(id="chat")
        with pytest.raises(
            TypeError, match=r"`chat_ui\(messages=\.\.\.\)` has been removed"
        ):
            chat.ui(messages=["Hello"])  # type: ignore[arg-type]
