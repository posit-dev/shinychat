from __future__ import annotations

import asyncio
import re
import threading
from typing import Any, cast

import pytest
from _session_api_contract import FakeSessionReactiveApi
from htmltools import HTML, tags
from shiny import Inputs, Session
from shiny.module import ResolvedId
from shiny.session import session_context
from shiny.types import NotifyException
from shinychat import Chat, chat_ui
from shinychat._chat_client import ChatClient, messages_to_turns
from shinychat._chat_types import ChatMessageDict
from shinychat.express import Chat as ExpressChat

# ---------------------------------------------------------------------------
# Test session / mock client helpers
# ---------------------------------------------------------------------------


class _MockSession(FakeSessionReactiveApi):
    ns: ResolvedId = ResolvedId("")
    app: object = None
    id: str = "mock-session"
    input: Inputs

    def __init__(self) -> None:
        self.input = Inputs({}, ns=ResolvedId)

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

    def is_stub_session(self) -> bool:
        return True


test_session = cast(Session, _MockSession())


def _run_async(coro_fn: Any) -> None:
    """Run an async function in a separate thread to avoid event loop conflicts."""
    exc: list[BaseException] = []

    def _target() -> None:
        try:
            asyncio.run(coro_fn())
        except BaseException as err:
            exc.append(err)

    thread = threading.Thread(target=_target)
    thread.start()
    thread.join()
    if exc:
        raise exc[0]


class MockClient:
    """Minimal chatlas-like client for unit testing."""

    def __init__(
        self,
        *,
        turns: list[Any] | None = None,
        system_prompt: str | None = None,
        tools: list[Any] | None = None,
    ) -> None:
        self._turns: list[Any] = turns if turns is not None else []
        self.system_prompt: str | None = system_prompt
        self._tools: list[Any] = tools if tools is not None else []

    def get_turns(self) -> list[Any]:
        return list(self._turns)

    def set_turns(self, turns: list[Any]) -> None:
        self._turns = list(turns)

    def get_tools(self) -> list[Any]:
        return list(self._tools)

    def set_tools(self, tools: list[Any]) -> None:
        self._tools = list(tools)


class _MockStreamTask:
    def __init__(self, status: str = "initial") -> None:
        self._status = status

    def status(self) -> str:
        return self._status


class _StubHistory:
    _controller: object | None = None


class _StubChat:
    def __init__(self, *, stream_status: str = "initial") -> None:
        self.latest_message_stream = _MockStreamTask(stream_status)
        self.clear_calls: list[bool] = []
        self.appended_messages: list[ChatMessageDict] = []
        self.history = _StubHistory()

    async def clear_messages(self, *, greeting: bool = False) -> None:
        self.clear_calls.append(greeting)

    async def append_message(self, message: ChatMessageDict) -> None:
        self.appended_messages.append(message)


def make_chat() -> tuple[Chat, MockClient]:
    """Return (Chat, MockClient) where Chat is wired up with client=."""
    mock = MockClient()
    with session_context(test_session):
        chat = Chat("test", client=cast(Any, mock))  # type: ignore[arg-type]
    return chat, mock


# ---------------------------------------------------------------------------
# ChatClient construction via Chat(client=)
# ---------------------------------------------------------------------------


def test_client_is_none_without_client():
    with session_context(test_session):
        chat = Chat("test_no_client")
    assert chat.client is None


def test_client_is_chat_client_with_client():
    chat, _ = make_chat()
    assert isinstance(chat.client, ChatClient)


def test_client_value_returns_raw_client():
    chat, mock = make_chat()
    assert chat.client is not None
    assert chat.client.value is mock


# ---------------------------------------------------------------------------
# ChatClient._swap_client — sync / no-sync
# ---------------------------------------------------------------------------


def test_set_sync_copies_state():
    mock_old = MockClient(
        turns=["turn1"],
        system_prompt="be helpful",
        tools=["tool_a"],
    )
    mock_new = MockClient()

    with session_context(test_session):
        chat = Chat("test_sync", client=cast(Any, mock_old))  # type: ignore[arg-type]

    assert chat.client is not None
    chat.client._swap_client(cast(Any, mock_new), sync=True)

    assert mock_new.get_turns() == ["turn1"]
    assert mock_new.system_prompt == "be helpful"
    assert mock_new.get_tools() == ["tool_a"]


def test_set_no_sync_skips_copy():
    mock_old = MockClient(
        turns=["turn1"],
        system_prompt="be helpful",
        tools=["tool_a"],
    )
    mock_new = MockClient()

    with session_context(test_session):
        chat = Chat("test_nosync", client=cast(Any, mock_old))  # type: ignore[arg-type]

    assert chat.client is not None
    chat.client._swap_client(cast(Any, mock_new), sync=False)

    assert mock_new.get_turns() == []
    assert mock_new.system_prompt is None
    assert mock_new.get_tools() == []


def test_set_skips_none_system_prompt():
    """A None system_prompt on the old client should not overwrite non-None on the new one."""
    mock_old = MockClient(system_prompt=None)
    mock_new = MockClient(system_prompt="keep me")

    with session_context(test_session):
        chat = Chat("test_sp", client=cast(Any, mock_old))  # type: ignore[arg-type]

    assert chat.client is not None
    chat.client._swap_client(cast(Any, mock_new), sync=True)

    # system_prompt should be untouched because old had None
    assert mock_new.system_prompt == "keep me"


# ---------------------------------------------------------------------------
# ChatClient.clear — validation
# ---------------------------------------------------------------------------


def test_clear_rejects_set_without_messages():
    chat, _ = make_chat()
    assert chat.client is not None

    with pytest.raises(ValueError, match="messages.*must be provided"):

        async def _run() -> None:
            assert chat.client is not None
            await chat.client.clear(client_history="set")

        _run_async(_run)


def test_clear_rejects_append_without_messages():
    chat, _ = make_chat()
    assert chat.client is not None

    with pytest.raises(ValueError, match="messages.*must be provided"):

        async def _run() -> None:
            assert chat.client is not None
            await chat.client.clear(client_history="append")

        _run_async(_run)


def test_clear_rejects_messages_with_clear():
    chat, _ = make_chat()
    assert chat.client is not None

    msgs: list[ChatMessageDict] = [{"content": "hi", "role": "user"}]
    with pytest.raises(
        ValueError, match='only valid with `client_history="set"'
    ):

        async def _run() -> None:
            assert chat.client is not None
            await chat.client.clear(messages=msgs, client_history="clear")

        _run_async(_run)


def test_clear_rejects_messages_with_keep():
    chat, _ = make_chat()
    assert chat.client is not None

    msgs: list[ChatMessageDict] = [{"content": "hi", "role": "user"}]
    with pytest.raises(
        ValueError, match='only valid with `client_history="set"'
    ):

        async def _run() -> None:
            assert chat.client is not None
            await chat.client.clear(messages=msgs, client_history="keep")

        _run_async(_run)


def test_clear_rejects_invalid_client_history():
    chat, _ = make_chat()
    assert chat.client is not None

    with pytest.raises(ValueError, match="not valid"):

        async def _run() -> None:
            assert chat.client is not None
            await chat.client.clear(client_history="bogus")  # type: ignore[arg-type]

        _run_async(_run)


def test_clear_rejects_when_stream_is_running():
    chat = _StubChat(stream_status="running")
    client = ChatClient(chat=cast(Any, chat), client=cast(Any, MockClient()))

    with pytest.raises(
        NotifyException,
        match="Can't modify chat history while a response is still being generated. Please wait for it to finish or stop it first.",
    ) as exc_info:

        async def _run() -> None:
            await client.clear()

        _run_async(_run)

    assert exc_info.value.sanitize is False
    assert chat.clear_calls == []
    assert chat.appended_messages == []


# ---------------------------------------------------------------------------
# messages_to_turns helper
# ---------------------------------------------------------------------------


def test_messages_to_turns_basic():
    msgs: list[ChatMessageDict] = [
        {"content": "hi", "role": "user"},
        {"content": "hello", "role": "assistant"},
    ]
    turns = messages_to_turns(msgs)
    assert len(turns) == 2
    assert turns[0].role == "user"
    assert turns[1].role == "assistant"


def test_messages_to_turns_empty():
    assert messages_to_turns([]) == []


def test_messages_to_turns_defaults_to_assistant():
    msgs: list[ChatMessageDict] = [{"content": "x", "role": "assistant"}]
    turns = messages_to_turns(msgs)
    assert turns[0].role == "assistant"


# ---------------------------------------------------------------------------
# chat_ui helpers
# ---------------------------------------------------------------------------


def test_chat_ui_with_enable_cancel():
    tag = chat_ui("myid", enable_cancel=True)
    html = tag.get_html_string()
    assert 'enable-cancel="true"' in html


def test_chat_ui_enable_cancel_false_is_explicit():
    # Explicit False must be distinguishable from "unset" in the DOM so the
    # client can veto a `client=` auto-enable.
    tag = chat_ui("myid", enable_cancel=False)
    html = tag.get_html_string()
    assert 'enable-cancel="false"' in html


def test_chat_ui_enable_cancel_unset_omits_attribute():
    # Unset (the default) renders no attribute, signalling "no preference".
    tag = chat_ui("myid")
    html = tag.get_html_string()
    assert "enable-cancel" not in html


_HISTORY_ATTR = "data-shinychat-history"


def _history_attr_count(html: str) -> int:
    # htmltools serializes the bare boolean attribute as `name=""`; match the
    # exact name, not longer attributes sharing the prefix.
    return len(re.findall(rf"{_HISTORY_ATTR}(?![\w-])", html))


def test_chat_ui_seeds_history_owner_attribute():
    html = chat_ui("myid").get_html_string()
    assert _history_attr_count(html) == 1
    assert f'{_HISTORY_ATTR}="' not in html.replace(f'{_HISTORY_ATTR}=""', "")
    assert "completion-v2" not in html


def test_chat_ui_history_default_keeps_history_owner_mark():
    html = chat_ui("myid").get_html_string()
    assert _history_attr_count(html) == 1


def test_chat_ui_history_true_keeps_history_owner_mark():
    html = chat_ui("myid", history=True).get_html_string()
    assert _history_attr_count(html) == 1


def test_chat_ui_history_false_omits_history_owner_mark():
    html = chat_ui("myid", history=False).get_html_string()
    assert _HISTORY_ATTR not in html


def test_chat_ui_history_false_leaves_show_history_alone():
    html = chat_ui("myid", history=False).get_html_string()
    assert "show-history" not in html
    html = chat_ui("myid", history=False, show_history=False).get_html_string()
    assert 'show-history="false"' in html


@pytest.mark.parametrize("value", [None, 0, 1, "false"])
def test_chat_ui_history_rejects_non_bool(value: object):
    with pytest.raises(TypeError, match="`history` must be a bool"):
        chat_ui("myid", history=value)  # type: ignore[arg-type]


def _express_chat(**kwargs: Any) -> ExpressChat:
    with session_context(test_session):
        return ExpressChat("myid", **kwargs)


def test_express_chat_ui_default_keeps_history_owner_mark():
    html = _express_chat().ui().get_html_string()
    assert _history_attr_count(html) == 1


@pytest.mark.parametrize("history", [True, False])
def test_express_chat_ui_forwards_history(history: bool):
    html = _express_chat().ui(history=history).get_html_string()
    assert (_HISTORY_ATTR in html) is history


def test_express_chat_ui_rejects_non_bool_history():
    chat = _express_chat()
    with pytest.raises(TypeError, match="`history` must be a bool"):
        chat.ui(history="no")  # type: ignore[arg-type]


@pytest.mark.parametrize("server_history", [True, False])
def test_server_history_does_not_change_ui_history_owner_mark(
    server_history: bool,
):
    # The server-side `Chat(history=)` flag and the UI-side `ui(history=)`
    # flag are independent: only the UI argument controls the mark.
    chat = _express_chat(history=server_history)
    assert _HISTORY_ATTR in chat.ui().get_html_string()
    assert _HISTORY_ATTR not in chat.ui(history=False).get_html_string()


def test_chat_ui_show_thinking_after_s_attribute():
    assert "show-thinking-after-s" not in chat_ui("myid").get_html_string()
    assert (
        'show-thinking-after-s="10"'
        in chat_ui("myid", show_thinking_after_s=10).get_html_string()
    )
    assert (
        'show-thinking-after-s="-1"'
        in chat_ui("myid", show_thinking_after_s=-1).get_html_string()
    )


@pytest.mark.parametrize("value", [True, "10", float("nan"), float("inf")])
def test_chat_ui_show_thinking_after_s_rejects_invalid_values(value: object):
    with pytest.raises(TypeError, match="show_thinking_after_s"):
        chat_ui("myid", show_thinking_after_s=value)  # type: ignore[arg-type]


def test_chat_ui_show_thinking_after_s_rejects_values_above_one_minute():
    with pytest.raises(ValueError, match="must not exceed 60"):
        chat_ui("myid", show_thinking_after_s=61)


def test_chat_ui_aside_favicon_env_unset_omits_attribute(
    monkeypatch: pytest.MonkeyPatch,
):
    monkeypatch.delenv("SHINYCHAT_ASIDE_FAVICON", raising=False)
    assert "aside-favicon" not in chat_ui("myid").get_html_string()


def test_chat_ui_aside_favicon_env_false_disables_derived_icons(
    monkeypatch: pytest.MonkeyPatch,
):
    monkeypatch.setenv("SHINYCHAT_ASIDE_FAVICON", "false")
    assert 'aside-favicon="false"' in chat_ui("myid").get_html_string()


@pytest.mark.parametrize("value", ["true", "TRUE", "TrUe"])
def test_chat_ui_aside_favicon_env_true_is_case_insensitive(
    monkeypatch: pytest.MonkeyPatch,
    value: str,
):
    monkeypatch.setenv("SHINYCHAT_ASIDE_FAVICON", value)
    assert "aside-favicon" not in chat_ui("myid").get_html_string()


def test_chat_ui_aside_favicon_env_rejects_invalid_value(
    monkeypatch: pytest.MonkeyPatch,
):
    monkeypatch.setenv("SHINYCHAT_ASIDE_FAVICON", "sometimes")
    with pytest.raises(ValueError, match="SHINYCHAT_ASIDE_FAVICON"):
        chat_ui("myid")


def test_chat_ui_forwards_kwargs():
    icon = tags.span("🤖")
    tag = chat_ui(
        "myid",
        placeholder="Ask me anything",
        height="400px",
        greeting="Hello!",
        toolbar_input=tags.p("toolbar input text"),
        footer=tags.p("footer text"),
        icon_assistant=icon,
    )
    html = tag.get_html_string()
    assert "Ask me anything" in html
    assert "400px" in html
    assert "Hello!" in html
    assert "toolbar input text" in html
    assert "footer text" in html


def test_chat_ui_icon_assistant_false_removes_icon():
    # False removes the icon: the container and each message carry icon="".
    tag = chat_ui("myid", messages=["Hello there"], icon_assistant=False)
    html = tag.get_html_string()
    assert 'icon-assistant=""' in html
    assert 'icon=""' in html


def test_chat_ui_icon_assistant_true_omits_attribute():
    # True opts into the default robot icon: no icon attribute emitted.
    tag = chat_ui("myid", messages=["Hello there"], icon_assistant=True)
    html = tag.get_html_string()
    assert "icon-assistant" not in html
    assert "icon=" not in html


def test_chat_ui_icon_assistant_none_removes_icon():
    # None (the default) removes the icon, same as False.
    tag = chat_ui("myid", messages=["Hello there"])
    html = tag.get_html_string()
    assert 'icon-assistant=""' in html
    assert 'icon=""' in html


def test_chat_ui_icon_assistant_skips_user_messages():
    # User messages render `icon` directly, so the assistant default must not
    # be copied onto them (it would misattribute who said what).
    tag = chat_ui(
        "myid",
        messages=[
            {"role": "user", "content": "Hi"},
            {"role": "assistant", "content": "Hello"},
        ],
        icon_assistant=HTML("<span>ROBOT</span>"),
    )
    html = tag.get_html_string()
    user_msg, assistant_msg = html.split("<shiny-chat-message ")[1:3]
    assert 'data-role="user"' in user_msg
    assert "ROBOT" not in user_msg
    assert 'data-role="assistant"' in assistant_msg
    assert "ROBOT" in assistant_msg


def test_chat_ui_icon_send_sets_attribute():
    tag = chat_ui("myid", icon_send=HTML("<span>UP</span>"))
    html = tag.get_html_string()
    assert "icon-send=" in html
    assert "UP" in html


def test_chat_ui_icon_send_false_none_omit_attribute():
    for icon_send in (None, False):
        tag = chat_ui("myid", icon_send=icon_send)
        html = tag.get_html_string()
        assert "icon-send" not in html


def test_chat_ui_icon_send_true_raises():
    with pytest.raises(ValueError, match="does not accept `True`"):
        chat_ui("myid", icon_send=True)


# ---------------------------------------------------------------------------
# Public exports
# ---------------------------------------------------------------------------


def test_public_exports() -> None:
    from shinychat.types import ChatClient as CC

    assert CC is ChatClient
