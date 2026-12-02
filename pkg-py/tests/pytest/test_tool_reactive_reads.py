"""A chatlas tool registered on a `Chat(client=...)` commonly reads current

app state from a Shiny reactive (an `input.*()`, a `reactive.Value`, a
`reactive.calc`, a shinywidgets `.selected_rows()`, etc.). That read happens
while `chat.append_message_stream()`'s `@reactive.extended_task` is consuming
chatlas's response stream, and py-shiny denies all reactive reads inside an
extended task (`shiny.reactive.ExtendedTask._execution_wrapper` runs under a
`DenialContext`). Without intervention, every such tool raises:

    RuntimeError: You're not allowed to read reactive sources from inside a
    Extended Task. ...

A tool call is a snapshot read, not a reactive dependency -- the model
decides when to call the tool, so there's no way to "pass the value in as an
argument" ahead of time. Tools registered through a `client=` should be able
to read reactive sources without each author having to remember to wrap the
read in `with reactive.isolate():`.
"""

from __future__ import annotations

import asyncio
from typing import Any, AsyncGenerator, Callable, cast
from unittest.mock import MagicMock

import chatlas
import pytest
from _session_api_contract import FakeSessionReactiveApi
from chatlas.types import ContentToolRequest
from shiny import Session, reactive
from shiny.module import ResolvedId
from shiny.session import session_context
from shinychat import Chat


class _MockSession(FakeSessionReactiveApi):
    ns: ResolvedId = ResolvedId("")
    app: object = None
    id: str = "mock-session"
    input: Any

    def __init__(self) -> None:
        from shiny import Inputs

        self.input = Inputs({}, ns=ResolvedId)
        self._unhandled_errors: list[BaseException] = []

    def on_ended(self, callback: object) -> Callable[[], None]:
        return lambda: None

    def on_destroy(self, callback: object) -> None:
        pass

    def is_stub_session(self) -> bool:
        return False

    def _increment_busy_count(self) -> None:
        pass

    def _decrement_busy_count(self) -> None:
        pass

    async def _unhandled_error(self, e: BaseException) -> None:
        self._unhandled_errors.append(e)

    async def send_custom_message(self, type: str, message: Any) -> None:
        pass


def _make_tool_calling_client(
    tool_name: str,
    tool_results: list[Any],
) -> "chatlas.Chat[Any, Any]":
    """A chatlas `Chat` whose streamed response invokes one registered tool.

    Real provider wire-format parsing is irrelevant to this bug, so
    `_chat_impl_async` (chatlas's internal turn-generation loop) is replaced
    with a minimal stand-in that still calls the *real*, unmodified
    `_invoke_tool_async()` -- the exact method that calls a registered tool's
    function -- so the test exercises chatlas's real tool-invocation code
    path. Every `ContentToolResult` it produces is also recorded into
    `tool_results` so the test can tell a successful read from a tool that
    silently swallowed a `RuntimeError` (chatlas turns a raised exception
    into an error result rather than propagating it).
    """
    provider = MagicMock()
    provider.name = "fake"
    provider.model = "fake"
    client = chatlas.Chat(provider)

    async def fake_chat_impl_async(
        *args: Any, **kwargs: Any
    ) -> AsyncGenerator[Any, None]:
        request = ContentToolRequest(id="t1", name=tool_name, arguments={})
        yield "Let me check.\n\n"
        async for result in client._invoke_tool_async(request):
            tool_results.append(result)
            yield result
        yield "\n\nDone."

    client._chat_impl_async = fake_chat_impl_async  # type: ignore[method-assign]
    return client


@pytest.mark.anyio
async def test_tool_reading_reactive_value_during_stream_does_not_raise() -> (
    None
):
    session = cast(Session, _MockSession())

    with session_context(session):
        selected = reactive.Value("alpha,beta")

        def get_selection() -> str:
            """The rows the user selected on the plot."""
            return selected.get()

        tool_results: list[Any] = []
        client = _make_tool_calling_client("get_selection", tool_results)
        client.register_tool(get_selection)

        errors: list[BaseException] = []

        async def capture_error(error: BaseException) -> None:
            errors.append(error)

        chat = Chat(
            "tool_reactive_reads", client=cast(Any, client), history=False
        )
        chat._raise_exception = capture_error  # type: ignore[method-assign]

        try:
            cast(Any, session.input[chat.user_input_id])._set(
                {"text": "what did I select?", "attachments": [], "seq": 1}
            )
            await reactive.flush()
            # Let the extended task (a real asyncio Task) run to completion,
            # then flush again so its completion effect runs.
            await asyncio.sleep(0)
            await reactive.flush()

            assert errors == [], [str(e) for e in errors]
            assert len(tool_results) == 1
            assert tool_results[0].error is None, str(tool_results[0].error)
            assert tool_results[0].value == "alpha,beta"
        finally:
            chat.destroy()


@pytest.mark.anyio
async def test_tool_registered_after_chat_construction_is_isolated() -> None:
    """Tools registered on `chat.client.value` after `Chat(...)` still get
    wrapped -- isolation isn't limited to tools present at construction
    time."""
    session = cast(Session, _MockSession())

    with session_context(session):
        selected = reactive.Value("late-registered")
        tool_results: list[Any] = []
        client = _make_tool_calling_client("get_selection", tool_results)

        chat = Chat(
            "tool_registered_late", client=cast(Any, client), history=False
        )
        assert chat.client is not None

        # Registered *after* `Chat(client=...)` ran, via the public
        # `chat.client.value` handle -- not through the constructor.
        def get_selection() -> str:
            return selected.get()

        chat.client.value.register_tool(get_selection)

        try:
            cast(Any, session.input[chat.user_input_id])._set(
                {"text": "what did I select?", "attachments": [], "seq": 1}
            )
            await reactive.flush()
            await asyncio.sleep(0)
            await reactive.flush()

            assert len(tool_results) == 1
            assert tool_results[0].error is None, str(tool_results[0].error)
            assert tool_results[0].value == "late-registered"
        finally:
            chat.destroy()


@pytest.mark.anyio
async def test_tool_on_swapped_client_is_isolated() -> None:
    """A client swapped in via `chat.client.set()` -- with its own,
    not-yet-isolated tool -- is isolated too."""
    session = cast(Session, _MockSession())

    with session_context(session):
        selected = reactive.Value("after-swap")
        tool_results: list[Any] = []

        original_client = _make_tool_calling_client("noop", [])
        chat = Chat(
            "tool_client_swap", client=cast(Any, original_client), history=False
        )
        assert chat.client is not None

        new_client = _make_tool_calling_client("get_selection", tool_results)

        def get_selection() -> str:
            return selected.get()

        new_client.register_tool(get_selection)

        # `sync=False`: the new client brings its own tool, registered
        # before the swap and without going through the wrapped
        # `register_tool` the original client got.
        with reactive.isolate():
            chat.client.set(new_client, sync=False)

        try:
            cast(Any, session.input[chat.user_input_id])._set(
                {"text": "what did I select?", "attachments": [], "seq": 1}
            )
            await reactive.flush()
            await asyncio.sleep(0)
            await reactive.flush()

            assert len(tool_results) == 1
            assert tool_results[0].error is None, str(tool_results[0].error)
            assert tool_results[0].value == "after-swap"
        finally:
            chat.destroy()


def test_isolate_tool_func_isolates_sync_tool_under_denial_context() -> None:
    from shiny.reactive._extended_task import DenialContext
    from shinychat._tool_isolation import isolate_tool_func

    session = cast(Session, _MockSession())
    with session_context(session):
        selected = reactive.Value("x")
        wrapped = isolate_tool_func(selected.get)

        with DenialContext()():
            assert wrapped() == "x"


@pytest.mark.anyio
async def test_isolate_tool_func_isolates_async_tool_under_denial_context() -> (
    None
):
    from shiny.reactive._extended_task import DenialContext
    from shinychat._tool_isolation import isolate_tool_func

    session = cast(Session, _MockSession())
    with session_context(session):
        selected = reactive.Value("async-x")

        async def get_selection() -> str:
            return selected.get()

        wrapped = isolate_tool_func(get_selection)

        with DenialContext()():
            assert await wrapped() == "async-x"


def test_isolate_tool_func_generator_does_not_leak_isolation_across_yields() -> (
    None
):
    """Each step of a progress-reporting generator tool is isolated on its
    own -- the isolation must not still be active in between two `next()`
    calls, since unrelated code (chatlas's result callbacks, shinychat's own
    streaming) runs there too."""
    from shiny.reactive._core import get_current_context
    from shiny.reactive._extended_task import DenialContext
    from shinychat._tool_isolation import isolate_tool_func

    session = cast(Session, _MockSession())
    with session_context(session):
        selected = reactive.Value("progress-value")

        def progress():
            yield selected.get()
            yield "done"

        wrapped = isolate_tool_func(progress)

        with DenialContext()():
            gen = wrapped()
            assert next(gen) == "progress-value"
            # Isolation must already be torn down by the time control
            # returns to the caller, between the generator's two yields.
            assert isinstance(get_current_context(), DenialContext)
            assert next(gen) == "done"
            with pytest.raises(StopIteration):
                next(gen)


def test_isolate_tool_func_is_idempotent() -> None:
    from shinychat._tool_isolation import isolate_tool_func

    def get_x() -> str:
        return "x"

    once = isolate_tool_func(get_x)
    twice = isolate_tool_func(once)
    assert once is twice
