from __future__ import annotations

import copy
import inspect
from typing import (
    TYPE_CHECKING,
    Any,
    Callable,
    Literal,
)

if TYPE_CHECKING:
    import chatlas
    from htmltools import HTML, Tag, TagList
    from shiny import Session

    from ._chat import Chat
    from ._chat_types import ChatGreeting, ChatMessageDict

# Raised when new_chat() is rejected because the v2 initial history decision
# is still pending. Mirrors the stream-entry rejection (_STREAM_SUPPRESSED_MESSAGE
# in _chat.py, phase-5.6 D1): a new chat is an awaited conversation transition
# the app builds on, so it fails loudly instead of being silently dropped;
# nothing has been cleared when it raises.
_NEW_CHAT_SUPPRESSED_MESSAGE = (
    "Cannot start a new chat while chat history is still initializing. "
    "No conversation transition can start yet, so the new chat was rejected "
    "before anything was cleared; retry after the history restore decision "
    "completes."
)


class ChatClient:
    """
    Wraps a chatlas client bound to a :class:`~shinychat.Chat` instance.

    This class is created automatically when you pass a ``client=`` argument to
    :class:`~shinychat.Chat`. It holds the current client, handles deferred swaps
    during streaming, and wires up bookmarking.
    """

    def __init__(
        self,
        *,
        chat: "Chat",
        client: "chatlas.Chat[Any, Any]",
    ) -> None:
        self._chat = chat
        self._client = client
        # (new_client, sync) stored when a swap is requested mid-stream
        self._pending_swap: tuple["chatlas.Chat[Any, Any]", bool] | None = None
        self._cancel_bookmarking: Any = None

    @property
    def value(self) -> "chatlas.Chat[Any, Any]":
        """The underlying chatlas client."""
        return self._client

    def set(
        self,
        new_client: "chatlas.Chat[Any, Any]",
        *,
        sync: bool = True,
    ) -> None:
        """
        Replace the chatlas client.

        If a response stream is currently running the swap is deferred until
        the stream completes.

        Parameters
        ----------
        new_client
            The replacement chatlas client.
        sync
            When ``True`` (the default), copies turns, system_prompt, and tools
            from the old client to the new one before swapping.
        """
        status = self._chat.latest_message_stream.status()
        if status == "running":
            self._pending_swap = (new_client, sync)
        else:
            self._swap_client(new_client, sync=sync)

    def _swap_client(
        self,
        new_client: "chatlas.Chat[Any, Any]",
        *,
        sync: bool,
    ) -> None:
        """Perform the actual client replacement."""
        if sync:
            old = self._client
            new_client.set_turns(old.get_turns())
            old_sp = old.system_prompt
            if old_sp is not None:
                new_client.system_prompt = old_sp
            # get_tools() returns list[Tool | ToolBuiltIn]; set_tools() accepts
            # list[Callable | Tool] — the types overlap at runtime even though
            # pyright can't prove it through the invariant list parameter.
            new_client.set_tools(old.get_tools())  # type: ignore[arg-type]

        # A swapped-in client's tools (and any registered on it afterward)
        # need the same reactive-isolation wrapping the original client got
        # in `Chat._setup_client`. Tools carried over by `set_tools()` above
        # are already wrapped (they're the same `Tool` objects), so this
        # only does new work for a client that brought its own tools.
        from ._tool_isolation import isolate_client_tools

        isolate_client_tools(new_client)

        self._client = new_client

    async def clear(
        self,
        *,
        messages: "list[ChatMessageDict] | None" = None,
        greeting: bool = False,
        client_history: Literal["clear", "set", "append", "keep"] = "clear",
    ) -> None:
        """
        Clear the chat and optionally reset the client's turn history.

        This is a lower-level operation for chats without conversation
        history. ``client_history`` controls only the underlying client's
        turns. When conversation history is enabled, use :meth:`new_chat`
        instead so the rendered chat, client turns, and persisted conversation
        remain synchronized.

        Parameters
        ----------
        messages
            A list of messages to set or append on the client. Required when
            ``client_history`` is ``"set"`` or ``"append"``, and not allowed
            with ``"clear"`` or ``"keep"``.
        greeting
            Passed to :meth:`~shinychat.Chat.clear_messages`.
        client_history
            How to handle the client's turn history:

            * ``"clear"`` (default): removes all turns from the client.
            * ``"set"``: sets the client's turns to ``messages``.  Requires
              ``messages`` to be provided.
            * ``"append"``: appends ``messages`` to the client's existing turns.
              Requires ``messages`` to be provided.
            * ``"keep"``: leaves the client's turns untouched.

        Raises
        ------
        shiny.types.NotifyException
            If an assistant response is currently streaming. To avoid this
            error, guard the call by checking
            ``chat.latest_message_stream.status() != "running"`` before calling
            :meth:`clear`. The notification message is shown without
            sanitization because it is a fixed, user-safe string.
        """
        valid_history = ("clear", "set", "append", "keep")
        if client_history not in valid_history:
            raise ValueError(
                f"`client_history={client_history!r}` is not valid. Expected "
                'one of "clear", "set", "append", or "keep".'
            )
        history_controller = self._chat.history._controller
        if history_controller is not None:
            raise ValueError(
                "Can't clear a chat with conversation history enabled; use "
                "`await chat.client.new_chat()` to start a new conversation."
            )
        if client_history in ("set", "append") and messages is None:
            raise ValueError(
                f"`messages` must be provided when `client_history='{client_history}'`."
            )
        if client_history in ("clear", "keep") and messages is not None:
            raise ValueError(
                '`messages` is only valid with `client_history="set"` or '
                '`client_history="append"`.'
            )
        if self._chat.latest_message_stream.status() == "running":
            from shiny.types import NotifyException

            raise NotifyException(
                "Can't modify chat history while a response is still being "
                "generated. Please wait for it to finish or stop it first.",
                sanitize=False,
            )

        await self._chat.clear_messages(greeting=greeting)

        if messages is not None:
            for msg in messages:
                await self._chat.append_message(msg)

        if client_history == "clear":
            self._client.set_turns([])
        elif client_history == "set":
            assert messages is not None
            turns = messages_to_turns(messages)
            self._client.set_turns(turns)
        elif client_history == "append":
            assert messages is not None
            turns = self._client.get_turns() + messages_to_turns(messages)
            self._client.set_turns(turns)
        # "keep" → do nothing

    async def new_chat(self, *, greeting: bool = False) -> None:
        """
        Start a new conversation, preserving the current saved history.

        This method is available only when conversation history is enabled.
        It captures the latest model context, clears the client turns and
        rendered messages, resets the active conversation ID, and updates
        the history drawer. If model capture fails, it warns the developer,
        keeps the already-saved conversation, and proceeds with the reset.
        Storage and reset errors, cancellation, and fatal errors still
        propagate.

        Parameters
        ----------
        greeting
            When ``True``, also clears the greeting and resolves the
            configured greeting for the new conversation.

        Raises
        ------
        ValueError
            If conversation history is not enabled.
        RuntimeError
            If conversation history is still initializing (the initial
            restore decision is pending). The new chat is rejected before
            anything is cleared; retry after the history restore decision
            completes.
        shiny.types.NotifyException
            If an assistant response is currently streaming. To avoid this
            error, guard the call by checking
            ``chat.latest_message_stream.status() != "running"`` before
            calling :meth:`new_chat`.
        """
        history_controller = self._chat.history._controller
        if history_controller is None:
            raise ValueError(
                "Can't start a new chat without conversation history enabled; "
                "use `await chat.client.clear()` instead."
            )
        if not self._chat.history._history_action_admitted():
            raise RuntimeError(_NEW_CHAT_SUPPRESSED_MESSAGE)
        if self._chat.latest_message_stream.status() == "running":
            from shiny.types import NotifyException

            raise NotifyException(
                "Can't start a new chat while a response is still being "
                "generated. Please wait for it to finish or stop it first.",
                sanitize=False,
            )

        await history_controller.new_chat(greeting=greeting)


def messages_to_turns(
    messages: "list[ChatMessageDict]",
) -> "list[chatlas.Turn[Any]]":
    """
    Convert a list of :class:`~shinychat.types.ChatMessageDict` dicts to
    a list of :class:`chatlas.Turn` objects.
    """
    from chatlas import Turn

    turns: list[Any] = []
    for msg in messages:
        role = msg.get("role", "assistant")
        content = msg.get("content", "")
        turns.append(Turn(content, role=role))
    return turns


async def resolve_greeting(
    chat: "Chat",
    greeting: "str | HTML | Tag | TagList | ChatGreeting | Callable[..., Any]",
) -> None:
    """Resolve `greeting` (static content or a callable) and set it on `chat`."""
    from htmltools import HTML, Tag, TagList

    from ._chat_types import ChatGreeting

    if isinstance(greeting, (str, HTML, Tag, TagList, ChatGreeting)):
        return await chat.set_greeting(greeting)

    sig = inspect.signature(greeting)
    if "client" in sig.parameters and chat.client is not None:
        client_copy = copy.deepcopy(chat.client.value)
        client_copy.set_turns([])
        result = greeting(client=client_copy)
    else:
        result = greeting()

    if inspect.isawaitable(result):
        result = await result

    await chat.set_greeting(result)  # type: ignore[arg-type]


def setup_greeting(
    chat: "Chat",
    greeting: "str | HTML | Tag | TagList | ChatGreeting | Callable[..., Any] | None",
    session: "Session",
) -> None:
    if greeting is None:
        return

    from shiny import reactive
    from shiny.module import ResolvedId
    from shiny.session import session_context

    with session_context(session):
        greeting_requested_id = ResolvedId(f"{chat.id}_greeting_requested")

        @reactive.effect
        @reactive.event(session.input[greeting_requested_id])
        async def _on_greeting_requested() -> None:
            await resolve_greeting(chat, greeting)

    chat._effects.append(_on_greeting_requested)
