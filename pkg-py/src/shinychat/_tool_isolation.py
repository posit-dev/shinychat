"""Make tools registered on a `client=` read reactive sources as a snapshot.

A chatlas tool commonly reads current app state from a Shiny reactive (an
`input.*()`, a `reactive.Value.get()`, a `reactive.calc()`, a shinywidgets
`.selected_rows()`...). `Chat.append_message_stream()` consumes the chatlas
response stream inside a `@reactive.extended_task`, and chatlas invokes tools
inline while streaming, so every such read runs under py-shiny's
`ExtendedTask` `DenialContext` and raises `RuntimeError`. A tool call is a
snapshot read, not a reactive dependency -- the model decides when to call
it, so there's no way to read the reactive source ahead of time and pass it
in as an argument, as the error suggests.

`isolate_client_tools()` wraps every tool registered on a `client=` (now and
in the future) so its body runs under `reactive.isolate()`, which installs a
plain, non-denying `Context` for the duration of the call and restores
whatever was active before -- including a `DenialContext` -- when it exits.
"""

from __future__ import annotations

import functools
import inspect
from typing import TYPE_CHECKING, Any, Callable

if TYPE_CHECKING:
    import chatlas

_ISOLATED_MARKER = "_shinychat_isolated_tool"


def isolate_client_tools(client: "chatlas.Chat[Any, Any]") -> None:
    """Wrap `client`'s tools, present and future, to isolate reactive reads.

    `client=` also accepts non-chatlas, turns-capable clients (see
    `ClientWithState`/`as_turns_adapter`) that may not expose
    `register_tool`/`get_tools`/`set_tools` at all, so every step here is
    feature-detected and a client missing a given method is simply left
    alone for that step.

    Wraps every already-registered tool's function in place, then patches
    the *instance's* ``register_tool``/``set_tools`` so tools registered
    later -- after ``Chat(...)`` is constructed, or on a client swapped in
    via ``chat.client.set()`` -- are wrapped too. Idempotent: calling it
    again on a client it has already patched (e.g. a client swapped back
    in) is a no-op.
    """
    from chatlas import Tool, ToolBuiltIn

    def wrap_tool(tool: Any) -> None:
        if isinstance(tool, Tool):
            tool.func = isolate_tool_func(tool.func)

    get_tools = getattr(client, "get_tools", None)
    if get_tools is not None:
        for tool in get_tools():
            wrap_tool(tool)

    original_register_tool = getattr(client, "register_tool", None)
    if original_register_tool is None:
        return
    if getattr(original_register_tool, _ISOLATED_MARKER, False):
        return

    @functools.wraps(original_register_tool)
    def register_tool(func: Any, **kwargs: Any) -> None:
        if isinstance(func, Tool):
            func.func = isolate_tool_func(func.func)
        elif not isinstance(func, ToolBuiltIn):
            func = isolate_tool_func(func)
        return original_register_tool(func, **kwargs)

    setattr(register_tool, _ISOLATED_MARKER, True)
    client.register_tool = register_tool  # type: ignore[method-assign]

    original_set_tools = getattr(client, "set_tools", None)
    if original_set_tools is not None and get_tools is not None:

        @functools.wraps(original_set_tools)
        def set_tools(tools: Any) -> None:
            original_set_tools(tools)
            for tool in get_tools():
                wrap_tool(tool)

        client.set_tools = set_tools  # type: ignore[method-assign]


def isolate_tool_func(func: Callable[..., Any]) -> Callable[..., Any]:
    """Wrap a tool function so its body runs under `reactive.isolate()`.

    Preserves the function's sync/async/generator "shape" (chatlas infers
    both the tool's JSON schema and whether to await it from the original
    function, so the wrapper must look the same way to `inspect`) and its
    signature/docstring (via `functools.wraps`, which `inspect.signature()`
    and `typing.get_type_hints()` both see through). A progress-reporting
    generator tool is isolated per step, matching how chatlas itself steps
    the generator, so the isolation doesn't leak into unrelated code that
    runs between two of the tool's yields.
    """
    if getattr(func, _ISOLATED_MARKER, False):
        return func

    from shiny import reactive

    if inspect.isasyncgenfunction(func):

        @functools.wraps(func)
        async def wrapped_asyncgen(*args: Any, **kwargs: Any) -> Any:
            agen = func(*args, **kwargs)
            while True:
                with reactive.isolate():
                    try:
                        item = await agen.__anext__()
                    except StopAsyncIteration:
                        return
                yield item

        setattr(wrapped_asyncgen, _ISOLATED_MARKER, True)
        return wrapped_asyncgen

    if inspect.iscoroutinefunction(func):

        @functools.wraps(func)
        async def wrapped_async(*args: Any, **kwargs: Any) -> Any:
            with reactive.isolate():
                return await func(*args, **kwargs)

        setattr(wrapped_async, _ISOLATED_MARKER, True)
        return wrapped_async

    if inspect.isgeneratorfunction(func):

        @functools.wraps(func)
        def wrapped_gen(*args: Any, **kwargs: Any) -> Any:
            gen = func(*args, **kwargs)
            while True:
                with reactive.isolate():
                    try:
                        item = next(gen)
                    except StopIteration:
                        return
                yield item

        setattr(wrapped_gen, _ISOLATED_MARKER, True)
        return wrapped_gen

    @functools.wraps(func)
    def wrapped_sync(*args: Any, **kwargs: Any) -> Any:
        with reactive.isolate():
            return func(*args, **kwargs)

    setattr(wrapped_sync, _ISOLATED_MARKER, True)
    return wrapped_sync
