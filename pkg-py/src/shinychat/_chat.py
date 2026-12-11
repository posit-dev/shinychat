from __future__ import annotations

import asyncio
import inspect
import json
import logging
import math
import os
import re
import warnings
from collections import deque
from contextlib import asynccontextmanager
from contextvars import ContextVar
from dataclasses import dataclass
from typing import (
    TYPE_CHECKING,
    Any,
    AsyncIterable,
    Awaitable,
    Callable,
    Iterable,
    Literal,
    NamedTuple,
    Optional,
    Sequence,
    Union,
    cast,
    overload,
)
from weakref import WeakValueDictionary

from htmltools import (
    HTML,
    HTMLDependency,
    Tag,
    TagAttrValue,
    TagChild,
    TagList,
)
from pydantic import ValidationError

from . import _utils
from ._attachments import (
    Attachment,
    attachment_to_content,
    resolve_attachment_attrs,
    resolve_max_attachment_size,
)
from ._chat_bookmark import (
    BookmarkCancelCallback,
    CancelCallback,
    ClientWithState,
    get_chatlas_state,
    is_chatlas_chat_client,
    set_chatlas_state,
)
from ._chat_normalize import (
    normalize_message,
    normalize_message_chunk,
)
from ._chat_segments import (
    append_chunk_segments,
    has_mixed_content_types,
    segments_content,
    segments_deps,
)
from ._chat_transcript import (
    _STREAM_UNOWNED,
    ChatTranscript,
    StagedInputAdmission,
    TranscriptEntry,
)
from ._chat_types import (
    ChatAction,
    ChatGreeting,
    ChatMessage,
    ChatMessageDict,
    ClearAction,
    GreetingOptions,
    MessagePayload,
    SerializedDep,
    SlashCommandDef,
    StoredMessage,
    StoredSegment,
    StringSegment,
    _assemble_stored_message,
    chat_greeting,
    flatten_segments_content,
    initial_message_payload,
    is_structured_segment,
    serialize_html_deps,
)
from ._drawer import ChatDrawerController
from ._history import ChatHistory, HistoryOptions
from ._history_client import (
    TurnsAdapter,
    as_turns_adapter,
    normalize_turn_group,
)
from ._history_types import (
    HISTORY_ERROR_STREAM_START,
    HISTORY_ERROR_STREAM_TERMINAL,
)
from ._html_deps_py_shiny import shinychat_dependency
from ._page_chat import (
    ChatDrawer,
    chat_drawer,
    render_chat_drawer,
)
from ._utils_types import DEPRECATED, DEPRECATED_TYPE, MISSING, MISSING_TYPE

if TYPE_CHECKING:
    import chatlas
    from shiny.bookmark import BookmarkState, RestoreState
    from shiny.bookmark._types import BookmarkStore
    from shiny.reactive import ExtendedTask
    from shiny.reactive._reactives import Effect_
    from shiny.types import Jsonifiable
    from shiny.ui.css import CssUnit

    from ._chat_client import ChatClient
    from ._input_handler import UserInputValue


else:
    chatlas = object

__all__ = (
    "Chat",
    "ChatExpress",
    "ChatGreeting",
    "ChatMessage",
    "chat_greeting",
    "chat_ui",
    "ChatMessageDict",
    "UserInput",
)


# TODO: UserInput might need to be a list of dicts if we want to support multiple
# user input content types
TransformUserInput = Callable[[str], Union[str, None]]
TransformUserInputAsync = Callable[[str], Awaitable[Union[str, None]]]
TransformAssistantResponse = Callable[[str], Union[str, HTML, None]]
TransformAssistantResponseAsync = Callable[
    [str], Awaitable[Union[str, HTML, None]]
]
TransformAssistantResponseChunk = Callable[
    [str, str, bool], Union[str, HTML, None]
]
TransformAssistantResponseChunkAsync = Callable[
    [str, str, bool], Awaitable[Union[str, HTML, None]]
]
TransformAssistantResponseFunction = Union[
    TransformAssistantResponse,
    TransformAssistantResponseAsync,
    TransformAssistantResponseChunk,
    TransformAssistantResponseChunkAsync,
]
UserSubmitFunction0 = Union[
    Callable[[], None],
    Callable[[], Awaitable[None]],
]
UserSubmitFunction1 = Union[
    Callable[[str], None],
    Callable[[str], Awaitable[None]],
]
UserSubmitFunction2 = Union[
    Callable[[str, list["Attachment"]], None],
    Callable[[str, list["Attachment"]], Awaitable[None]],
]
UserSubmitFunction = Union[
    UserSubmitFunction0,
    UserSubmitFunction1,
    UserSubmitFunction2,
]
ResponseSettlementCallback = Callable[[], Awaitable[None]]


@dataclass(eq=False)
class _ResponseSettlementConsumer:
    callback: ResponseSettlementCallback
    cancelled: bool = False


_ResponseSettlementDelivery = tuple[
    "Chat", tuple[_ResponseSettlementConsumer, ...]
]

_ResponseSettlementDeliveries = tuple[_ResponseSettlementDelivery, ...]

_response_settlement_deliveries: ContextVar[_ResponseSettlementDeliveries] = (
    ContextVar("_response_settlement_deliveries", default=())
)


@dataclass(eq=False)
class _SubmitBarrier:
    """The ``on_user_submit`` handlers one submission waits for.

    ``pending`` holds the handlers that were live and not suspended when the
    input was published and have not finished; ``started`` the ones whose run
    for this submission began. The last participant to finish concludes
    ``exchange_id``, as an error if any participant raised.
    """

    exchange_id: str | None
    pending: "set[Effect_]"
    started: "set[Effect_]"
    failed: bool = False


def _consume_task_result(task: asyncio.Future[Any]) -> None:
    try:
        task.result()
    except BaseException:
        pass


@dataclass(frozen=True)
class SlashCommandRegistration:
    handler: UserSubmitFunction | None
    takes_args: bool
    definition: SlashCommandDef


class UserInput(NamedTuple):
    text: str
    attachments: list[Attachment]


ChunkOption = Literal["start", "end", True, False]

# Raised when a stream entry point is rejected because the v2 initial history
# decision is still pending. The message names the consequence for the caller:
# the producer was never consumed and nothing will be replayed later. Appends
# stay silent (they are already-realized content); a stream is an unconsumed,
# expensive producer, so it fails loudly instead (D1, phase-5.6 mechanism).
_STREAM_SUPPRESSED_MESSAGE = (
    "Cannot start a message stream while chat history is still initializing. "
    "No accepted-transcript work can start yet, so the stream was rejected "
    "before its message iterable was consumed; it will not be replayed."
)

# Warned when a programmatic append is suppressed during the v2 initial history
# decision window. The message is a module-level constant so callers can filter
# on it; it names the consequence: the append was ignored, not sent, and will
# not be replayed (D5, phase-5.6 mechanism).
_SUPPRESSED_APPEND_WARNING = (
    "The append was ignored because conversation history is still "
    "initializing; it was not sent and will not be replayed."
)


class Chat:
    """
    Create a chat interface.

    A UI component for building conversational interfaces. With it, end users can submit
    messages, which will cause a `.on_user_submit()` callback to run. That callback gets
    passed the user input message, which can be used to generate a response. The
    response can then be appended to the chat using `.append_message()` or
    `.append_message_stream()`.

    Here's a rough outline for how to implement a `Chat`:

    ```python
    from shiny.express import ui

    # Create and display chat instance
    chat = ui.Chat(id="my_chat")
    chat.ui()


    # Define a callback to run when the user submits a message
    @chat.on_user_submit
    async def handle_user_input(user_input: str):
        # Create a response message stream
        response = await my_model.generate_response(user_input, stream=True)
        # Append the response into the chat
        await chat.append_message_stream(response)
    ```

    In the outline above, `my_model.generate_response()` is a placeholder for
    the function that generates a response based on the chat's messages. This function
    will look different depending on the model you're using, but it will generally
    involve passing the messages to the model and getting a response back. Also, you'll
    typically have a choice to `stream=True` the response generation, and in that case,
    you'll use `.append_message_stream()` instead of `.append_message()` to append the
    response to the chat. Streaming is preferrable when available since it allows for
    more responsive and scalable chat interfaces.

    It is also highly recommended to use a package like
    [chatlas](https://posit-dev.github.io/chatlas/) to generate responses, especially
    when responses should be aware of the chat history, support tool calls, etc.
    See this [article](https://posit-dev.github.io/chatlas/web-apps.html) to learn more.

    Thinking display
    ----------------

    When a model produces reasoning or "thinking" tokens, shinychat renders them
    in a collapsible panel above the response. The panel streams the model's
    reasoning in real time, then auto-collapses when the response begins.

    Two paths are supported:

    1. **chatlas `ContentThinking` objects.** Models with a structured thinking
       API (e.g., Claude with extended thinking) emit `ContentThinking` objects
       during streaming. shinychat detects these and routes them to the thinking
       panel automatically.

    2. **Raw `<thinking>` tags.** Many open-source and local models (DeepSeek,
       QwQ, Qwen, etc.) emit `<thinking>...</thinking>` tags in their markdown
       output. shinychat detects these tags during streaming and renders the
       enclosed text in the thinking panel with no extra configuration.

    **Topic labels:** You can get labeled sub-sections within the thinking panel
    by asking the model to emit `<topic>...</topic>` tags in its reasoning.
    These show up as section headings inside the panel, and the current topic
    appears in the collapsed header as a live status indicator.

    To use topic labels, add something like this to your system prompt::

        When thinking through a problem, wrap brief topic labels in <topic> tags
        to indicate what you're currently reasoning about. For example:
        <topic>parsing the input</topic>

    Topic labels are optional. Without them, the thinking panel still works --
    it just won't have sub-section headings.

    Parameters
    ----------
    id
        A unique identifier for the chat session. In Shiny Core, make sure this id
        matches a corresponding :func:`~shiny.ui.chat_ui` call in the UI.
    client
        A chatlas client (e.g., ``chatlas.ChatOpenAI()``). When provided,
        streaming, cancellation, and conversation history are wired up
        automatically. This includes registering an
        :meth:`~shinychat.Chat.on_user_submit` callback that streams the
        client's response to each user message, so you don't need to write one
        yourself. Any additional ``@chat.on_user_submit`` handlers you register
        still run, in addition to (not in place of) this one.
        The resulting :attr:`chat.client` exposes a
        :class:`~shinychat.types.ChatClient` wrapper for swapping models
        (``.set()``) and resetting the conversation (``.clear()``).
    history
        Conversation history configuration. ``True`` (the default) enables
        history with default settings; ``False`` disables it; pass a
        :class:`~shinychat.types.HistoryOptions` instance to customise
        restore behaviour, storage, user identity, or titling. Only takes
        effect when a ``client=`` is also provided.
    greeting
        Content to display as a welcome message before any conversation. Can be
        a string, :class:`~htmltools.HTML`, :class:`~htmltools.Tag`,
        :class:`~htmltools.TagList`, :class:`~shinychat.chat_greeting`, or a
        callable that returns one of those types. A callable greeting is invoked
        when the chat is visible and empty; if the callable accepts a ``client``
        parameter (and ``client=`` was provided), a deep-copy of the chatlas
        client with empty turns is passed so the greeting can be LLM-generated
        without polluting conversation history. With conversation history
        enabled, the greeting resolves once the fresh-or-restore decision is
        made: when a chat starts fresh, after New chat, and after deleting the
        active conversation (which is a fresh chat). It does not resolve
        after a restore or after deleting a different conversation. If a
        callable greeting raises, shinychat emits a ``UserWarning`` and
        continues: the chat (or New chat, or delete) still completes, without
        a greeting.
    messages
        Deprecated. When non-empty startup messages are provided, they can't be
        recorded by the conversation-history feature, so ``messages`` requires
        ``history=False``. Use the ``greeting`` parameter for a startup
        message, use ``.append_message()`` to replay messages from the server, or
        set ``history=False`` if you're managing conversation state
        yourself.
    on_error
        How to handle errors that occur in response to user input. When `"unhandled"`,
        the app will stop running when an error occurs. Otherwise, a notification
        is displayed to the user and the app continues to run.

        * `"auto"`: Sanitize the error message if the app is set to sanitize errors,
          otherwise display the actual error message.
        * `"actual"`: Display the actual error message to the user.
        * `"sanitize"`: Sanitize the error message before displaying it to the user.
        * `"unhandled"`: Do not display any error message to the user.
    tokenizer
        Removed. Raises ``TypeError`` if provided. Use your LLM provider
        (e.g., chatlas, LangChain) to manage token limits instead.
    """

    def __init__(
        self,
        id: str,
        *,
        client: "chatlas.Chat[Any, Any] | None" = None,
        history: "bool | HistoryOptions" = True,
        greeting: "str | HTML | Tag | TagList | ChatGreeting | Callable[..., Any] | None" = None,
        messages: Sequence[Any] = (),
        on_error: Literal["auto", "actual", "sanitize", "unhandled"] = "auto",
        tokenizer: DEPRECATED_TYPE = DEPRECATED,
    ):
        from shiny._deprecated import warn_deprecated
        from shiny.module import ResolvedId, resolve_id
        from shiny.session import require_active_session

        if not isinstance(id, str):
            raise TypeError("`id` must be a string.")

        if messages:
            if history is not False:
                raise ValueError(
                    "`Chat(messages=...)` requires `history=False`: startup "
                    "messages can't be recorded by the conversation-history "
                    "feature. Use the `greeting` parameter for a startup "
                    "message, use `.append_message()` to replay messages from the "
                    "server, or set `history=False` if you're managing "
                    "conversation state yourself."
                )
            warn_deprecated(
                "`Chat(messages=...)` is deprecated and will be removed in a "
                "future release. Use `.append_message()` instead."
            )

        if not isinstance(tokenizer, DEPRECATED_TYPE):
            raise TypeError(
                "`Chat(tokenizer=...)` has been removed. "
                "Token counting and message trimming are no longer supported by shinychat. "
                "Use your LLM provider (e.g., chatlas, LangChain) to manage conversation context instead."
            )

        self.id = resolve_id(id)
        self.user_input_id = ResolvedId(f"{self.id}_user_input")
        self._slash_command_id = ResolvedId(f"{self.id}_slash_command")
        self._transform_user: TransformUserInputAsync | None = None
        self._transform_assistant: (
            TransformAssistantResponseChunkAsync | None
        ) = None

        # TODO: remove the `None` when this PR lands:
        # https://github.com/posit-dev/py-shiny/pull/793/files
        self._session = require_active_session(None)

        # Default to sanitizing until we know the app isn't sanitizing errors
        if on_error == "auto":
            on_error = "sanitize"
            app = self._session.app
            if app is not None and not app.sanitize_errors:  # type: ignore
                on_error = "actual"

        self.on_error = on_error

        # Keep track of effects so we can destroy them when the chat is destroyed
        self._effects: list["Effect_"] = []
        history_config = (
            history if isinstance(history, HistoryOptions) else None
        )
        self._history_enabled: bool = history is not False
        self.history: ChatHistory = ChatHistory(self, config=history_config)
        self.drawer: ChatDrawerController = ChatDrawerController(self)
        self._cancel_bookmarking_callbacks: CancelCallback | None = None
        self._greeting_content: str | None = None
        self._response_settlement_callbacks: list[
            _ResponseSettlementConsumer
        ] = []
        self._pending_response_settlements: deque[
            tuple[_ResponseSettlementConsumer, ...]
        ] = deque()
        self._response_settlement_runner: asyncio.Task[None] | None = None
        self._cancel_response_settlement_wakeup: CancelCallback | None = None
        self._response_settlement_destroyed = False
        self._destructive_history_transaction: object | None = None
        self._destructive_history_task: asyncio.Task[Any] | None = None
        self._destructive_history_depth = 0
        self._destructive_history_blocks_input = False

        # Initialize chat state and user input effect
        from shiny import reactive
        from shiny.session import session_context

        with session_context(self._session):
            self._transcript_revision: reactive.Value[int] = reactive.Value(0)

            def _notify_transcript_change() -> None:
                with reactive.isolate():
                    revision = self._transcript_revision()
                self._transcript_revision.set(revision + 1)

            self._transcript = ChatTranscript(
                on_change=_notify_transcript_change,
                on_stream_terminal=self._schedule_response_settlement,
            )

            # `None` until the first registration, which lets us skip the
            # redundant initial sync (the client already initializes to `[]`).
            # An empty dict, by contrast, is sent so that removing the last
            # command clears the client's palette.
            self._slash_commands: reactive.Value[
                dict[str, SlashCommandRegistration] | None
            ] = reactive.Value(None)

            self._latest_user_input: reactive.Value[StoredMessage | None] = (
                reactive.Value(None)
            )
            self._normal_user_submission: reactive.Value[
                tuple[int, StoredMessage] | None
            ] = reactive.Value(None)
            self._normal_user_submission_sequence = 0
            self._user_submit_effects: list[Effect_] = []
            # Keyed by submission sequence; an entry is removed when its
            # last participant finishes.
            self._submit_barriers: dict[int, _SubmitBarrier] = {}

            @reactive.extended_task
            async def _mock_task() -> str:
                return ""

            self._latest_stream: reactive.Value[
                reactive.ExtendedTask[[], str]
            ] = reactive.Value(_mock_task)

            # TODO: deprecate messages once we start promoting managing LLM message
            # state through other means
            async def _append_init_messages(
                transaction: object | None = None,
            ) -> None:
                for msg in messages:
                    await self._append_complete_message(
                        msg, settle=False, transaction=transaction
                    )

            @reactive.effect
            async def _init_chat():
                await _append_init_messages()
                if not self._history_enabled:
                    await self._send_action(
                        {
                            "type": "history_update",
                            "enabled": False,
                            "conversations": [],
                            "active_id": None,
                        }
                    )

            @reactive.effect
            async def _withdraw_unavailable_history_seed():
                if self._history_enabled and self.client is None:
                    await self._send_action(
                        {
                            "type": "history_update",
                            "enabled": False,
                            "conversations": [],
                            "active_id": None,
                        }
                    )

            self._append_init_messages = _append_init_messages
            self._init_chat = _init_chat

            # Record accepted raw input before effects that consume the
            # accepted-input signal. priority=9999 ensures those effects see
            # the committed latest input.
            @reactive.effect(priority=9999)
            @reactive.event(self._user_input)
            async def _on_user_input():
                data = self._session.input[self.user_input_id]()
                client_message_id = data.get("client_message_id")
                committed = False

                def mark_committed() -> None:
                    nonlocal committed
                    committed = True

                try:
                    text, attachments = self._user_input()
                    msg = ChatMessage(
                        content=text,
                        role="user",
                        attachments=attachments,
                    )
                    admitted = (
                        await self._record_accepted_user_input_with_capture(
                            msg, on_commit=mark_committed
                        )
                    )
                    if admitted:
                        await self._send_input_received(client_message_id)
                    else:
                        # Refused at admission: the browser must drop the
                        # held submission and keep the composer draft rather
                        # than wait for a response that will never come.
                        await self._send_input_rejected(client_message_id)
                except Exception as e:
                    if committed:
                        await self._send_input_received_after_failure(
                            client_message_id
                        )
                        await self._raise_exception(e)
                    else:
                        await self._handle_input_exception(e, client_message_id)

            @reactive.effect
            async def _sync_slash_commands():
                cmds = self._slash_commands()
                if cmds is None:
                    return
                await self._send_action(
                    {
                        "type": "update_slash_commands",
                        "commands": [reg.definition for reg in cmds.values()],
                    }
                )

            @reactive.effect
            @reactive.event(self._slash_command_input)
            async def _on_slash_command():
                data = self._slash_command_input()
                client_message_id = data.get("client_message_id")
                command = data.get("command", "")
                user_text = data.get("userText", "")
                echo = bool(data.get("echo", True))
                committed = False
                receipt_sent = False
                handler_exchange_id: str | None = None

                def mark_committed() -> None:
                    nonlocal committed
                    committed = True

                try:
                    if not self.history._history_submission_admitted():
                        # Client-triggered, not a programmatic append; direct
                        # user actions have their own rejection path (P5.4),
                        # so this stays silent apart from releasing the held
                        # echo: no notification, no resync.
                        if echo:
                            await self._send_input_rejected(client_message_id)
                        return
                    echoed_exchange_id: str | None = None
                    if echo:
                        full_text = f"/{command} {user_text}".rstrip()
                        msg = ChatMessage(content=full_text, role="user")
                        admitted = (
                            await self._record_accepted_user_input_with_capture(
                                msg,
                                dispatch_user_submit=False,
                                on_commit=mark_committed,
                            )
                        )
                        if not admitted:
                            # Defensive: the early admission check above
                            # currently intercepts every refusal before
                            # this call, with no await between, so this
                            # branch is unreachable today. Keep it so the
                            # echo is never acknowledged if that early
                            # check ever changes or moves.
                            await self._send_input_rejected(client_message_id)
                            return
                        echoed_exchange_id = self._transcript.open_exchange_id
                        await self._send_input_received(client_message_id)
                        receipt_sent = True
                    cmds = self._slash_commands()
                    reg = cmds.get(command) if cmds else None
                    handler_exchange_id = echoed_exchange_id
                    if reg is not None and reg.handler is not None:
                        if reg.takes_args:
                            await _utils.wrap_async(
                                cast(UserSubmitFunction1, reg.handler)
                            )(user_text)
                        else:
                            await _utils.wrap_async(
                                cast(UserSubmitFunction0, reg.handler)
                            )()
                    # R's dispatch_slash() concludes here too: a slash handler
                    # that returned with only complete appends has nothing
                    # left to wait for.
                    handler_exchange_id = None
                    await self._conclude_handler_exchange(echoed_exchange_id)
                except Exception as e:
                    if handler_exchange_id is not None:
                        # The handler raised: settle its exchange as an error
                        # (R's on_response_error) instead of leaving it
                        # pending. A conclusion failure is not a handler
                        # failure and never reaches here.
                        await self._conclude_failed_handler_exchange(
                            handler_exchange_id
                        )
                    if committed:
                        if not receipt_sent:
                            await self._send_input_received_after_failure(
                                client_message_id
                            )
                        await self._raise_exception(e)
                    elif echo:
                        # The held echo was never admitted: release it before
                        # the error policy runs, whatever the failure was.
                        await self._handle_input_exception(e, client_message_id)
                    else:
                        await self._raise_exception(e)
                finally:
                    await self._remove_loading_message()

            self._effects.append(_init_chat)
            self._effects.append(_withdraw_unavailable_history_seed)
            self._effects.append(_on_user_input)
            self._effects.append(_sync_slash_commands)
            self._effects.append(_on_slash_command)

        # Prevent repeated calls to Chat() with the same id from accumulating effects
        instance_id = self.id + "_session" + self._session.id
        instance = CHAT_INSTANCES.pop(instance_id, None)
        if instance is not None:
            instance.destroy()
        CHAT_INSTANCES[instance_id] = self
        self._cancel_session_end: CancelCallback | None = (
            self._session.on_ended(self._end_session)
        )

        self.client: "ChatClient | None" = None
        if client is not None:
            self._setup_client(client)

        if greeting is not None:
            if self.history._controller is not None:
                self.history.setup_greeting(greeting)
            else:
                from ._chat_client import setup_greeting

                setup_greeting(self, greeting, self._session)

    def _setup_client(
        self,
        client: "chatlas.Chat[Any, Any]",
    ) -> None:
        from chatlas import StreamController
        from shiny import reactive
        from shiny.module import ResolvedId
        from shiny.session import session_context

        from ._chat_client import ChatClient

        chat_client = ChatClient(
            chat=self,
            client=client,
        )
        self.client = chat_client

        controller = StreamController()
        cancel_input_id = ResolvedId(f"{self.id}_cancel")

        # Match the rest of `__init__`: create these effects under the chat's
        # own session so they attach correctly even when `Chat(...)` is
        # constructed outside that session's reactive context.
        with session_context(self._session):

            @self.on_user_submit
            async def _on_user_submit(
                user_input: str, attachments: list[Attachment]
            ) -> None:
                contents = [attachment_to_content(a) for a in attachments]

                # Resolve the ID before model work begins: later history
                # switches, new-chat actions, or client swaps must not
                # relabel in-flight work.
                history_controller = self.history._controller
                conversation_id = (
                    await history_controller.ensure_conversation_id()
                    if history_controller is not None
                    else None
                )
                # Older chatlas / non-chatlas clients lack this binding;
                # their telemetry simply goes without the ID. The scalar
                # handoff assumes one active stream per client; overlapping
                # submissions could cross-label spans.
                client = chat_client.value
                if hasattr(client, "conversation_id"):
                    client.conversation_id = conversation_id

                controller.reset()
                response = await chat_client.value.stream_async(
                    user_input,
                    *contents,
                    content="all",
                    controller=controller,
                )

                async def response_chunks():
                    async for chunk in response:
                        yield chunk
                    # chatlas returns normally when stopped cooperatively.
                    if controller.cancelled:
                        raise asyncio.CancelledError()

                await self.append_message_stream(response_chunks())

            # A `client=` wires up cancellation, so enable the stop button
            # without requiring `enable_cancel=True` in `chat_ui()`. It only
            # surfaces while streaming, so sending this once at session start
            # (the effect has no reactive dependencies) is enough.
            @reactive.effect
            async def _enable_cancel_ui() -> None:
                await self._send_action(
                    {"type": "update_cancel", "enable_cancel": True}
                )

            # A `client=` (chatlas) accepts image content, so enable the
            # attachment affordance without requiring `allow_attachments=True`
            # in `chat_ui()`.
            @reactive.effect
            async def _enable_upload_ui() -> None:
                await self._send_action(
                    {"type": "update_upload", "enable_upload": True}
                )

            @reactive.effect
            @reactive.event(self._session.input[cancel_input_id])
            async def _on_cancel() -> None:
                controller.cancel()

            @reactive.effect
            async def _on_stream_complete() -> None:
                status = self.latest_message_stream.status()
                if status == "running":
                    return

                swap = chat_client._pending_swap
                if swap is None:
                    return
                chat_client._pending_swap = None
                new_client, sync = swap
                chat_client._swap_client(new_client, sync=sync)

            self._effects.append(_enable_cancel_ui)
            self._effects.append(_enable_upload_ui)
            self._effects.append(_on_cancel)
            self._effects.append(_on_stream_complete)

            if self._history_enabled:
                self.history.enable()

    @overload
    def on_user_submit(self, fn: UserSubmitFunction) -> Effect_: ...

    @overload
    def on_user_submit(
        self,
    ) -> Callable[[UserSubmitFunction], Effect_]: ...

    def on_user_submit(
        self, fn: UserSubmitFunction | None = None
    ) -> Effect_ | Callable[[UserSubmitFunction], Effect_]:
        """
        Define a function to invoke when user input is submitted.

        Apply this method as a decorator to a function (`fn`) that should be invoked
        when the user submits a message. This function can take up to two optional
        arguments: the user input message (a `str`) and any attached files (a
        `list[Attachment]`, where each item exposes ``mime`` (MIME type),
        ``data_url`` (a ``data:<mime>;base64,...`` URL), and ``name``
        (the original filename) attributes).

        In many cases, the implementation of `fn` should also do the following:

        1. Generate a response based on the user input.
          * If the response should be aware of chat history, use a package
             like [chatlas](https://posit-dev.github.io/chatlas/) to manage the chat
             state, or use the `.messages()` method to get the chat history.
        2. Append that response to the chat component using `.append_message()` ( or
           `.append_message_stream()` if the response is streamed).

        Parameters
        ----------
        fn
            A function to invoke when user input is submitted.

        Note
        ----
        This method creates a reactive effect that only gets invalidated when the user
        submits a message. Thus, the function `fn` can read other reactive dependencies,
        but it will only be re-invoked when the user submits a message.
        """

        def create_effect(fn: UserSubmitFunction):
            from shiny import reactive

            fn_params = inspect.signature(fn).parameters

            @reactive.effect(priority=9998)
            @reactive.event(self._normal_user_submission)
            async def handle_user_input():
                participating: int | None = None
                try:
                    submission = self._normal_user_submission()
                    if submission is None:
                        return
                    sequence, stored = submission
                    if self._start_submit_handler(sequence, handle_user_input):
                        participating = sequence
                    user_input = UserInput(
                        text=str(stored.content),
                        attachments=stored.attachments,
                    )
                    if len(fn_params) > 2:
                        raise ValueError(
                            "An on_user_submit function should not take more than 2 arguments"
                        )
                    elif len(fn_params) == 2:
                        afunc = _utils.wrap_async(cast(UserSubmitFunction2, fn))
                        await afunc(*user_input)
                    elif len(fn_params) == 1:
                        text, _ = user_input
                        afunc = _utils.wrap_async(cast(UserSubmitFunction1, fn))
                        await afunc(text)
                    else:
                        afunc = _utils.wrap_async(cast(UserSubmitFunction0, fn))
                        await afunc()
                except Exception as e:
                    # A handler that raised has finished: its failure makes
                    # the exchange an error outcome (as R's
                    # on_response_error does), settled now if it was the last
                    # participant. A conclusion failure is not a handler
                    # failure and never replaces this error.
                    if participating is not None:
                        await self._finish_submit_handler(
                            participating,
                            handle_user_input,
                            interrupted=True,
                            failed=True,
                        )
                    await self._raise_exception(e)
                except BaseException:
                    # Cancelled (e.g. destroyed mid-run): it has finished too,
                    # so it must not leave the other participants' exchange
                    # pending.
                    if participating is not None:
                        await self._finish_submit_handler(
                            participating, handle_user_input, interrupted=True
                        )
                    raise
                else:
                    if participating is not None:
                        try:
                            await self._finish_submit_handler(
                                participating, handle_user_input
                            )
                        except Exception as e:
                            await self._raise_exception(e)

            self._effects.append(handle_user_input)
            self._user_submit_effects.append(handle_user_input)

            return handle_user_input

        if fn is None:
            return create_effect
        else:
            return create_effect(fn)

    @overload
    def slash_command(
        self,
        name: str,
        description: str,
        *,
        echo: bool | None = None,
        force: bool = False,
    ) -> Callable[[UserSubmitFunction], UserSubmitFunction]: ...

    @overload
    def slash_command(
        self,
        name: str,
        description: str,
        fn: UserSubmitFunction | None,
        *,
        echo: bool | None = None,
        force: bool = False,
    ) -> Callable[[], None]: ...

    def slash_command(
        self,
        name: str,
        description: str,
        fn: UserSubmitFunction | None | MISSING_TYPE = MISSING,
        *,
        echo: bool | None = None,
        force: bool = False,
    ) -> (
        Callable[[UserSubmitFunction], UserSubmitFunction] | Callable[[], None]
    ):
        """
        Register a slash command and its handler.

        Can be used as a decorator (handler supplied by decoration) or called
        directly with ``fn=``. Pass ``fn=None`` to register a *client-side*
        command — one with no server handler, handled in JavaScript via the
        ``shiny:chat-slash-command`` DOM event (see the docs).

        Parameters
        ----------
        name
            The slash command name (without the leading ``/``). Must contain only
            alphanumeric characters, underscores, or hyphens.
        description
            A short description shown in the command palette.
        fn
            The handler function (0 or 1 argument; one argument receives the text
            after the command name). Omit it to use ``slash_command`` as a
            decorator. Pass ``None`` explicitly to register a client-side command
            with no server handler.
        echo
            Whether invoking the command participates in the conversation: adds
            the ``/cmd user_input`` user message, shows a loading state, and stores the
            invocation in history. Defaults to ``True`` when a handler is provided
            and ``False`` otherwise. Set ``echo=False`` for a server handler that
            runs purely for its side effects (e.g. opening a modal).
        force
            Whether to overwrite an existing command with the same name.

        Returns
        -------
        :
            A decorator when ``fn`` is omitted; otherwise a callable that removes
            the command.
        """

        from shiny import reactive

        def _register(handler: UserSubmitFunction | None) -> None:
            if not re.fullmatch(r"[a-zA-Z0-9_-]+", name):
                raise ValueError(
                    f"Slash command name must contain only alphanumeric characters, underscores, or hyphens, got {name!r}"
                )
            with reactive.isolate():
                cmds = dict(self._slash_commands() or {})
            if not force and name in cmds:
                raise ValueError(
                    f"Slash command {name!r} is already registered. "
                    f"Use `force=True` to overwrite it."
                )
            resolved_echo = (handler is not None) if echo is None else echo
            cmd_def = SlashCommandDef(
                name=name, description=description, echo=resolved_echo
            )
            takes_args = False
            if handler is not None:
                n_params = len(inspect.signature(handler).parameters)
                if n_params > 1:
                    raise ValueError(
                        f"Slash command handler for {name!r} must accept 0 or 1 "
                        f"argument, got {n_params}"
                    )
                takes_args = n_params >= 1
            cmds[name] = SlashCommandRegistration(
                handler=handler,
                takes_args=takes_args,
                definition=cmd_def,
            )
            self._slash_commands.set(cmds)

        if isinstance(fn, MISSING_TYPE):

            def decorator(handler: UserSubmitFunction) -> UserSubmitFunction:
                _register(handler)
                return handler

            return decorator
        else:
            _register(fn)
            return self._remove_slash_command_fn(name)

    def remove_slash_command(self, name: str) -> None:
        """
        Remove a previously registered slash command by name.

        Parameters
        ----------
        name
            The name of the command to remove (without the leading ``/``).
        """
        from shiny import reactive

        with reactive.isolate():
            cmds = dict(self._slash_commands() or {})
        cmds.pop(name, None)
        self._slash_commands.set(cmds)

    def _remove_slash_command_fn(self, name: str) -> Callable[[], None]:
        def remove() -> None:
            self.remove_slash_command(name)

        return remove

    async def _send_input_received(self, client_message_id: object) -> None:
        # Releases the browser's composer lock for a submission that was not
        # rejected during admission.
        if isinstance(client_message_id, str):
            await self._send_action(
                {"type": "input_received", "id": client_message_id}
            )

    async def _send_input_rejected(self, client_message_id: object) -> None:
        # Admission refused the submission: the browser discards its held
        # copy, keeps the composer draft, and unlocks the composer. Nothing
        # was recorded, so there is no row to remove or position to refresh.
        if isinstance(client_message_id, str):
            await self._send_action(
                {"type": "input_rejected", "id": client_message_id}
            )

    async def _send_input_received_after_failure(
        self, client_message_id: object
    ) -> None:
        # The input was committed before a later step failed (for example
        # persistence), so it is accepted: the browser must show it rather
        # than drop a message the server transcript contains. A delivery
        # failure here must not replace the error being handled.
        try:
            await self._send_input_received(client_message_id)
        except Exception as e:
            warnings.warn(
                f"Could not acknowledge an accepted input: {e}", stacklevel=1
            )

    async def _handle_input_exception(
        self, e: Exception, client_message_id: str | None = None
    ) -> None:
        from ._history_recorder import _ModelCaptureError

        if isinstance(e, _ModelCaptureError):
            delivery_error: BaseException | None = None
            try:
                # The browser holds the submission out of its message list
                # until acceptance, so rejecting it needs no row removal
                # or positional refresh: it discards the held submission
                # and unlocks the composer, which still holds the input.
                await self._send_input_rejected(client_message_id)
            except BaseException as err:
                delivery_error = err
                raise
            finally:
                try:
                    try:
                        # Idempotent, including slash-command finally cleanup.
                        await self._remove_loading_message()
                    finally:
                        await self.history._notify_history_error(
                            "Message not sent. The saved checkpoint is unchanged. "
                            "Start a New chat to recover, or try again after the "
                            "app's model state has been corrected.",
                            e.__cause__
                            if isinstance(e.__cause__, Exception)
                            else e,
                        )
                except BaseException:
                    # Cleanup must not replace a delivery failure or cancellation.
                    if delivery_error is not None:
                        raise delivery_error
                    raise
            return
        # Any other failure before the input committed is still an unaccepted
        # submission: complete the admission protocol, then apply on_error.
        # Delivery failure must not replace the error being handled.
        try:
            await self._send_input_rejected(client_message_id)
        except Exception as err:
            warnings.warn(
                f"Could not reject an unaccepted input: {err}", stacklevel=1
            )
        await self._raise_exception(e)

    async def _raise_exception(
        self,
        e: BaseException,
    ) -> None:
        from shiny.types import NotifyException

        if self.on_error == "unhandled":
            raise e
        else:
            await self._remove_loading_message()
            sanitize = self.on_error == "sanitize"
            msg = f"Error in Chat('{self.id}'): {str(e)}"
            raise NotifyException(msg, sanitize=sanitize) from e

    def messages(
        self,
        *,
        format: DEPRECATED_TYPE = DEPRECATED,
        token_limits: DEPRECATED_TYPE = DEPRECATED,
    ) -> tuple[ChatMessageDict, ...]:
        """
        Reactively read chat messages

        Obtain chat messages within a reactive context.

        Parameters
        ----------
        format
            Removed. Raises ``TypeError`` if provided. Use your LLM provider
            (e.g., chatlas, LangChain) to manage message formatting instead.
        token_limits
            Removed. Raises ``TypeError`` if provided. Use your LLM provider
            (e.g., chatlas, LangChain) to manage token limits instead.

        Note
        ----
        Messages are listed in the order they were added. As a result, when this method
        is called in a `.on_user_submit()` callback (as it most often is), the last
        message will be the most recent one submitted by the user.

        Note
        ----
        This reflects accepted user input and messages successfully sent by the
        server. It updates synchronously after accepted input and successful
        appends; streamed messages are visible as their sent chunks accumulate.

        Returns
        -------
        tuple[ChatMessageDict, ...]
            A tuple of chat messages. The ``attachments`` field, when present,
            contains :class:`~shinychat.Attachment` objects. These are Pydantic
            models, so call ``.model_dump()`` on each one before passing them to
            ``json.dumps()`` or any other JSON serializer.
        """
        if not isinstance(format, DEPRECATED_TYPE):
            raise TypeError(
                "`.messages(format=...)` has been removed. "
                "Provider-specific message formatting is no longer supported by shinychat. "
                "Use your LLM provider (e.g., chatlas, LangChain) to manage conversation state instead."
            )

        if not isinstance(token_limits, DEPRECATED_TYPE):
            raise TypeError(
                "`.messages(token_limits=...)` has been removed. "
                "Token counting and message trimming are no longer supported by shinychat. "
                "Use your LLM provider (e.g., chatlas, LangChain) to manage conversation context instead."
            )

        try:
            self._transcript_revision()
        except RuntimeError as error:
            if str(error) != "No current reactive context":
                raise
            from shiny import reactive

            with reactive.isolate():
                self._transcript_revision()
        res: list[ChatMessageDict] = []
        for entry in self._transcript.read():
            m = entry.message
            chat_msg = ChatMessageDict(content=str(m.content), role=m.role)
            if m.html_deps:
                chat_msg["html_deps"] = m.html_deps
            if m.attachments:
                chat_msg["attachments"] = m.attachments
            if entry.status is not None:
                chat_msg["status"] = entry.status
            if entry.error is not None:
                chat_msg["error"] = entry.error
            res.append(chat_msg)

        return tuple(res)

    async def append_message(
        self,
        message: Any,
        *,
        icon: HTML | Tag | TagList | bool | None = None,
    ):
        """
        Append a message to the chat.

        App output in a restored read-only conversation is displayed but not
        saved to history. It disappears when the saved path is replayed or
        reloaded; appending does not recover the unavailable model context.

        Parameters
        ----------
        message
            A given message can be one of the following:

            * A string, which is interpreted as markdown and rendered to HTML on the
              client.
                * To prevent interpreting as markdown, mark the string as
                  :class:`~shiny.ui.HTML`.
            * A UI element (specifically, a :class:`~shiny.ui.TagChild`).
                * This includes :class:`~shiny.ui.TagList`, which takes UI elements
                  (including strings) as children. TagList content is treated as
                  HTML: strings inside it are literal text (HTML-escaped), not
                  markdown. Use :class:`~shiny.ui.HTML` for trusted raw HTML
                  strings.
            * A dictionary with `content` and `role` keys. The `content` key can contain
              content as described above, and the `role` key can be "assistant" or
              "user".
            * More generally, any type registered with :func:`shinychat.message_content`.

            **NOTE:** content may include specially formatted **input suggestion** links
            (see note below).
        icon
            An optional icon to display next to the message, currently only used for
            assistant messages. The icon can be any HTML element (e.g., an
            :func:`~shiny.ui.img` tag) or a string of HTML. Pass ``False`` to remove
            the icon for this message, or ``True`` to use the default icon.

        Note
        ----
        :::{.callout-note title="Input suggestions"}
        Input suggestions are special links that send text to the user input box when
        clicked (or accessed via keyboard). They can be created in the following ways:

        * `<span class='suggestion'>Suggestion text</span>`: An inline text link that
            places 'Suggestion text' in the user input box when clicked.
        * `<img data-suggestion='Suggestion text' src='image.jpg'>`: An image link with
            the same functionality as above.
        * `<span data-suggestion='Suggestion text'>Actual text</span>`: An inline text
            link that places 'Suggestion text' in the user input box when clicked.

        A suggestion can also be submitted automatically by doing one of the following:

        * Adding a `submit` CSS class or a `data-suggestion-submit="true"` attribute to
          the suggestion element.
        * Holding the `Ctrl/Cmd` key while clicking the suggestion link.

        Note that a user may also opt-out of submitting a suggestion by holding the
        `Alt/Option` key while clicking the suggestion link.

        A markdown list (`<ul>` or `<ol>`) in which every item contains a single
        suggestion element is automatically rendered as a grid of clickable cards instead
        of inline chips. Each suggestion accepts an optional `title` attribute (plain
        text), which becomes the card heading; the suggestion's body becomes the card
        description. For ordered lists (`<ol>`), the list-item number is included in the
        heading.
        :::

        :::{.callout-note title="Asides"}
        An aside is a small pill that appears at the end of the paragraph or
        list item it's attached to, showing a popover on hover, click, or
        keyboard focus. Create one by writing (or prompting an LLM to write) an
        inline `<shiny-aside>` tag anywhere in a block's markdown; the tag's
        content becomes the popover body:

        * `<shiny-aside label="a source name" url="https://...">markdown shown in the popover</shiny-aside>`

        `label` controls the text on the identity chip. A safe `url` makes the
        source heading in the popover a link. It also supplies a derived favicon
        unless `icon` overrides it. Without a `label`, the aside falls back to
        a plain numbered marker. The body is ordinary markdown: inline for a
        one-liner, or — by separating it with blank lines — a rich block body
        (paragraphs, lists, code) shown in the popover. Labeled asides in the
        same paragraph or list item collapse into one pill, with each aside kept
        as a separate popover page. Each unlabeled aside remains a separate
        numbered pill. The grouped pill shows a `+N` overflow count only when
        its labeled asides have different labels. Asides that share one label
        use a single face with no count.

        Set these CSS properties on the chat container to style aside markers:

        * `--shiny-chat-aside-marker-color`
        * `--shiny-chat-aside-marker-hover-color`
        * `--shiny-chat-aside-marker-bg`
        * `--shiny-chat-aside-marker-hover-bg`
        * `--shiny-chat-aside-marker-font-family`

        `grounded-span` identifies the answer text that is related to an aside.
        Its value must exactly match text before the tag in the same paragraph
        or list item. When the popover opens, shinychat highlights the most
        recent match. If the value does not match, no text is highlighted.

        Long content wraps and scrolls within the viewport. The popover keeps
        the nearest scoped Bootstrap theme. In a paged popover, page changes
        are announced to assistive technology without repeating the body.

        Set `display="compact"` to show a compact numbered reference in the
        message. The popover retains the source label. Compact asides in the
        same paragraph or list item share a marker, such as `[2, 3]`.
        To style only compact markers, set the CSS properties above on
        `[data-shinychat-aside-display="compact"]`.

        The favicon is fetched at render time from a third-party service
        (DuckDuckGo's icon service), which receives the cited site's hostname.
        To avoid that request — for privacy, or for offline/air-gapped
        deployments — set the ``SHINYCHAT_ASIDE_FAVICON`` environment variable
        to ``false``. You can still set `icon` to a URL you control; an
        explicit `icon` bypasses the lookup entirely.

        **Examples:**

        * A labeled aside with a grounded span and a one-line body:
          `Hub motors are cheaper<shiny-aside label="eBicycles" url="https://ebicycles.example/hub-vs-mid-drive" grounded-span="Hub motors are cheaper">[Hub Motor vs. Mid-Drive Motor Differences Explained](https://ebicycles.example/hub-vs-mid-drive)</shiny-aside>, and ideal for flatter terrain.`
        * Compact labeled asides that share one numbered marker:
          `'Revenue is recognized at shipment<shiny-aside display="compact" label="Revenue policy">Exact revenue policy.</shiny-aside> and records are retained for 30 days<shiny-aside display="compact" label="Retention policy">Exact retention policy.</shiny-aside>.'`
        * Two asides cited in the same sentence collapse into a single pill
          — the first source's label becomes the face, with a "+1" overflow:
          `...<shiny-aside label="eBicycles" url="https://ebicycles.example">...</shiny-aside><shiny-aside label="WIRED" url="https://wired.example">...</shiny-aside>...`
        * A label-less aside with a rich block body (a blank line starts a
          block body instead of an inline one), falling back to a plain
          numbered pill:
          `Battery quality matters more than raw power<shiny-aside>\n\n**Methodology**\n\n- 40 commuter e-bike models\n- released in 2024\n\n</shiny-aside>`
        :::

        :::{.callout-note title="Streamed messages"}
        Use `.append_message_stream()` instead of this method when `stream=True` (or
        similar) is specified in model's completion method.
        :::
        """
        if not self.history._history_action_admitted():
            # Warn here, at the public entry point, so stacklevel=2 names the
            # caller; internal callers of _append_complete_message (init
            # seeding, restore replay) stay silent.
            warnings.warn(_SUPPRESSED_APPEND_WARNING, stacklevel=2)
            return
        await self._append_complete_message(message, icon=icon, settle=True)

    async def _append_complete_message(
        self,
        message: Any,
        *,
        icon: HTML | Tag | TagList | bool | None = None,
        settle: bool,
        transaction: object | None = None,
    ) -> None:
        if not self.history._history_action_admitted():
            return
        exchange_id = self._transcript.open_exchange_id
        transaction, release = self._transcript._use_transaction(
            transaction, self._transcript._reserve_complete_append
        )
        try:
            msg = normalize_message(message)
            msg = await self._transform_message(msg)
            if msg is None:
                return
            stored = self._as_stored_message(msg)
            entry = TranscriptEntry(
                message=stored,
                icon=_resolve_icon_attr(icon),
            )

            async def send() -> bool:
                return await self._send_append_message(
                    message=stored,
                    chunk=False,
                    icon=icon,
                )

            committed = await self._transcript.append(
                entry,
                exchange_id=exchange_id,
                send=send,
                transaction=transaction,
            )
            if (
                committed
                and settle
                and stored.role == "assistant"
                # A pre-reply append is retained in its pending exchange; the
                # real response schedules the one settlement.
                and not self.history._append_awaits_response(exchange_id)
            ):
                self._schedule_response_settlement()
        finally:
            if release:
                self._transcript._release_transaction(transaction)

    @asynccontextmanager
    async def message_stream_context(self):
        """
        Message stream context manager.

        A context manager for appending streaming messages into the chat. This context
        manager can:

        1. Be used in isolation to append a new streaming message to the chat.
            * Compared to `.append_message_stream()` this method is more flexible but
              isn't non-blocking by default (i.e., it doesn't launch an extended task).
        2. Be nested within itself
            * Nesting is primarily useful for making checkpoints to `.replace()` back
              to (see the example below).
        3. Be used from within a `.append_message_stream()`
            * Useful for inserting additional content from another context into the
              stream (e.g., see the note about tool calls below).

        As with :meth:`append_message`, app output in a restored read-only
        conversation is displayed but not saved and does not recover its model
        context.

        Yields
        ------
        :
            A `MessageStream` class instance, which has a method for `.append()`ing
            message content chunks to as well as a `.replace()` method to reset the
            stream back to its initial state (via `.replace("")`). Note that
            `.append()` supports the same message content types as `.append_message()`.

        Example
        -------
        ```python
        import asyncio

        from shiny import reactive
        from shiny.express import ui

        chat = ui.Chat(id="my_chat")
        chat.ui()


        @reactive.effect
        async def _():
            async with chat.message_stream_context() as msg:
                await msg.append("Starting stream...\n\nProgress:")
                async with chat.message_stream_context() as progress:
                    for x in [0, 50, 100]:
                        await progress.append(f" {x}%")
                        await asyncio.sleep(1)
                        await progress.replace("")
                await msg.replace("")
                await msg.append("Completed stream")
        ```

        Note
        ----
        A useful pattern for displaying tool calls in a chatbot is for the tool to
        display using `.message_stream_context()` while the the response generation is
        happening through `.append_message_stream()`. This allows the tool to display
        things like progress updates (or other "ephemeral" content) and optionally
        `.replace("")` the stream back to it's initial state when ready to display the
        "final" content.

        Starting a root stream while conversation history is still initializing
        raises `RuntimeError` before any content is produced; nested streams are
        unaffected.

        Note
        ----
        `.replace()` resets the stream to the checkpoint captured when this context was
        entered. It raises `ValueError` if the stream's content since that checkpoint
        spans multiple content types (e.g. thinking followed by markdown), because the
        replace wire action carries a single content type. Open a fresh
        `.message_stream_context()` before the mixed content if you need a clean
        checkpoint to replace back to.
        """
        stream_id = self._transcript.active_stream_id
        is_root_stream = stream_id is None
        started = False
        if is_root_stream:
            if not self.history._history_action_admitted():
                raise RuntimeError(_STREAM_SUPPRESSED_MESSAGE)
            stream_id = _utils.private_random_id()
            try:
                started = await self._append_message_chunk(
                    "", chunk="start", stream_id=stream_id
                )
            except BaseException:
                if self._transcript.active_stream_id == stream_id:
                    try:
                        await self._append_message_chunk(
                            "",
                            chunk="end",
                            stream_id=stream_id,
                            status="error",
                            error=HISTORY_ERROR_STREAM_START,
                        )
                    except BaseException:
                        if self._transcript.active_stream_id == stream_id:
                            try:
                                await self._transcript.abort_stream(
                                    stream_id,
                                    status="error",
                                    error=HISTORY_ERROR_STREAM_START,
                                )
                            except BaseException:
                                pass
                raise
            if not started:
                raise RuntimeError("Could not start a message stream.")
        elif not self._transcript.stream_is_owned_by(asyncio.current_task()):
            raise RuntimeError(
                "Cannot start a second message stream while a message stream is active."
            )

        old_checkpoint = self._transcript.stream_checkpoint(stream_id)
        self._transcript.set_stream_checkpoint(
            stream_id, self._transcript.stream_segments(stream_id)
        )
        status: Literal["cancelled", "error"] | None = None
        error: str | None = None

        try:
            yield MessageStream(self, stream_id)
        except asyncio.CancelledError:
            status = "cancelled"
            raise
        except BaseException as e:
            status = "error"
            error = str(e)
            raise
        finally:
            self._transcript.set_stream_checkpoint(stream_id, old_checkpoint)

            # If this was the root stream, end it
            if is_root_stream and started:
                try:
                    await self._append_message_chunk(
                        "",
                        chunk="end",
                        stream_id=stream_id,
                        status=status,
                        error=error,
                    )
                except BaseException as terminal_error:
                    await self._recover_failed_stream_end(
                        stream_id,
                        status=status,
                        error=error,
                        terminal_error=terminal_error,
                    )

    async def _append_message_chunk(
        self,
        message: Any,
        *,
        chunk: Literal[True, "start", "end"] = True,
        stream_id: str,
        operation: Literal["append", "replace"] = "append",
        icon: HTML | Tag | TagList | bool | None = None,
        status: Literal["cancelled", "error"] | None = None,
        error: str | None = None,
    ) -> bool:
        # Normalize various message types into a ChatMessage()
        if chunk == "start":
            if not self.history._history_action_admitted():
                # Defense in depth: the public stream entry points raise
                # before reaching this, so only private misuse lands here —
                # make it loud like the public paths.
                raise RuntimeError(_STREAM_SUPPRESSED_MESSAGE)
            exchange_id = self._transcript.open_exchange_id
            transaction = self._transcript._reserve_stream_start()
            try:
                msg = normalize_message_chunk(message)
                if self._needs_transform(msg):
                    msg = await self._transform_message(msg, chunk=chunk)
                    if msg is None:
                        return False
                stored = self._as_stored_message(msg)
                entry = TranscriptEntry(
                    message=stored,
                    icon=_resolve_icon_attr(icon),
                )

                async def send_start() -> bool:
                    return await self._send_append_message(
                        message=stored,
                        chunk=chunk,
                        operation=operation,
                        icon=icon,
                    )

                return await self._transcript.start_stream(
                    stream_id=stream_id,
                    entry=entry,
                    owner_task=asyncio.current_task(),
                    exchange_id=exchange_id,
                    send=send_start,
                    transaction=transaction,
                )
            finally:
                self._transcript._release_transaction(transaction)

        msg = normalize_message_chunk(message)
        current_segments = self._transcript.stream_segments(stream_id)

        if operation == "replace":
            if has_mixed_content_types(
                self._transcript.stream_checkpoint(stream_id)
            ):
                raise ValueError(
                    "Cannot `.replace()` a stream whose checkpoint spans multiple "
                    "content types (e.g. thinking followed by markdown). The replace "
                    "wire action carries a single content type, so a mixed checkpoint "
                    "cannot be restored. Open a `.message_stream_context()` before the "
                    "mixed content to get a clean checkpoint, or use `.append()`."
                )
            current_segments = self._transcript.stream_checkpoint(stream_id)

        append_chunk_segments(current_segments, msg, self._serialize_html_deps)

        stream_content = segments_content(current_segments)

        if operation == "replace":
            msg.content = stream_content

        if self._needs_transform(msg):
            # Transforming may change the meaning of msg.content to be a *replace*
            # not *append*. So, update msg.content and the operation accordingly.
            chunk_content = msg.content
            msg.content = stream_content
            operation = "replace"
            msg = await self._transform_message(
                msg, chunk=chunk, chunk_content=chunk_content
            )
            # A suppressed terminal transform still needs to close the stream.
            if msg is None:
                self._transcript.commit_stream_source(
                    stream_id, current_segments
                )
                if chunk == "end":

                    async def send_end() -> bool:
                        await self._send_action({"type": "chunk_end"})
                        return True

                    return await self._transcript.end_stream(
                        stream_id=stream_id,
                        status=status,
                        error=error,
                        send=send_end,
                    )
                return True
            stream_deps = segments_deps(current_segments)
            serialized_deps = self._serialize_html_deps(stream_deps)
            # A transformed chunk replaces the visible stream content, so its
            # wire spec owns every dependency accumulated by the source stream.
            string_segments = [
                segment
                for segment in msg.segments
                if isinstance(segment, StoredSegment)
            ]
            if serialized_deps and string_segments:
                transformed_deps = msg.html_deps or []
                merged_deps = [
                    *serialized_deps,
                    *(
                        dep
                        for dep in transformed_deps
                        if dep not in serialized_deps
                    ),
                ]
                for segment in string_segments:
                    segment.html_deps = None
                string_segments[0].html_deps = merged_deps

        stored = self._as_stored_message(msg)

        async def send_transition() -> bool:
            return await self._send_append_message(
                message=stored,
                chunk=True,
                operation=operation,
                icon=icon,
            )

        if chunk == "end":
            # A terminal transformed message is a separate observable chunk
            # send. Commit it before sending chunk_end so a failed close cannot
            # erase content that reached the browser.
            if any(
                isinstance(segment, dict) or segment.content
                for segment in stored.segments
            ):
                await self._transcript.transition_stream(
                    stream_id=stream_id,
                    source_segments=current_segments,
                    message=stored,
                    operation=operation,
                    send=send_transition,
                )

            async def send_end() -> bool:
                await self._send_action({"type": "chunk_end"})
                return True

            return await self._transcript.end_stream(
                stream_id=stream_id,
                status=status,
                error=error,
                send=send_end,
            )

        return await self._transcript.transition_stream(
            stream_id=stream_id,
            source_segments=current_segments,
            message=stored,
            operation=operation,
            send=send_transition,
        )

    async def append_message_stream(
        self,
        message: Iterable[Any] | AsyncIterable[Any],
        *,
        icon: HTML | Tag | bool | None = None,
    ):
        """
        Append a message as a stream of message chunks.

        Awaiting this method starts a background
        :class:`~shiny.reactive.ExtendedTask`; it does not wait for the response
        to finish. The returned task and :attr:`latest_message_stream` are not
        awaitable. In a reactive effect, read the task's ``status()`` and run
        follow-up appends only on ``"success"``; ``"initial"`` and
        ``"running"`` have no completed response, and ``"error"`` or
        ``"cancelled"`` require an explicit failure/cancellation decision.

        As with :meth:`append_message`, app output in a restored read-only
        conversation is displayed but not saved and does not recover its model
        context.

        Parameters
        ----------
        message
            An (async) iterable of message chunks. Each chunk can be one of the
            following:

            * A string, which is interpreted as markdown and rendered to HTML on the
              client.
                * To prevent interpreting as markdown, mark the string as
                  :class:`~shiny.ui.HTML`.
            * A UI element (specifically, a :class:`~shiny.ui.TagChild`).
                * This includes :class:`~shiny.ui.TagList`, which takes UI elements
                  (including strings) as children. TagList content is treated as
                  HTML: strings inside it are literal text (HTML-escaped), not
                  markdown. Use :class:`~shiny.ui.HTML` for trusted raw HTML
                  strings.
            * A dictionary with `content` and `role` keys. The `content` key can contain
              content as described above, and the `role` key can be "assistant" or
              "user".
            * More generally, any type registered with :func:`shinychat.message_content_chunk`.

            **NOTE:** content may include specially formatted **input suggestion** links
            (see note below).
        icon
            An optional icon to display next to the message, currently only used for
            assistant messages. The icon can be any HTML element (e.g., an
            :func:`~shiny.ui.img` tag) or a string of HTML. Pass ``False`` to remove
            the icon for this message, or ``True`` to use the default icon.

        Note
        ----
        ```{.callout-note title="Input suggestions"}
        Input suggestions are special links that send text to the user input box when
        clicked (or accessed via keyboard). They can be created in the following ways:

        * `<span class='suggestion'>Suggestion text</span>`: An inline text link that
            places 'Suggestion text' in the user input box when clicked.
        * `<img data-suggestion='Suggestion text' src='image.jpg'>`: An image link with
            the same functionality as above.
        * `<span data-suggestion='Suggestion text'>Actual text</span>`: An inline text
            link that places 'Suggestion text' in the user input box when clicked.

        A suggestion can also be submitted automatically by doing one of the following:

        * Adding a `submit` CSS class or a `data-suggestion-submit="true"` attribute to
          the suggestion element.
        * Holding the `Ctrl/Cmd` key while clicking the suggestion link.

        Note that a user may also opt-out of submitting a suggestion by holding the
        `Alt/Option` key while clicking the suggestion link.

        A markdown list (`<ul>` or `<ol>`) in which every item contains a single
        suggestion element is automatically rendered as a grid of clickable cards instead
        of inline chips. Each suggestion accepts an optional `title` attribute (plain
        text), which becomes the card heading; the suggestion's body becomes the card
        description. For ordered lists (`<ol>`), the list-item number is included in the
        heading.
        ```

        ```{.callout-note title="Asides"}
        An aside is a small pill that appears at the end of the paragraph or
        list item it's attached to, showing a popover on hover, click, or
        keyboard focus. Create one by writing (or prompting an LLM to write) an
        inline `<shiny-aside>` tag anywhere in a block's markdown; the tag's
        content becomes the popover body:

        * `<shiny-aside label="a source name" url="https://...">markdown shown in the popover</shiny-aside>`

        `label` controls the text on the identity chip. A safe `url` makes the
        source heading in the popover a link. It also supplies a derived favicon
        unless `icon` overrides it. Without a `label`, the aside falls back to
        a plain numbered marker. The body is ordinary markdown: inline for a
        one-liner, or — by separating it with blank lines — a rich block body
        (paragraphs, lists, code) shown in the popover. Labeled asides in the
        same paragraph or list item collapse into one pill, with each aside kept
        as a separate popover page. Each unlabeled aside remains a separate
        numbered pill. The grouped pill shows a `+N` overflow count only when
        its labeled asides have different labels. Asides that share one label
        use a single face with no count.

        Set these CSS properties on the chat container to style aside markers:

        * `--shiny-chat-aside-marker-color`
        * `--shiny-chat-aside-marker-hover-color`
        * `--shiny-chat-aside-marker-bg`
        * `--shiny-chat-aside-marker-hover-bg`
        * `--shiny-chat-aside-marker-font-family`

        `grounded-span` identifies the answer text that is related to an aside.
        Its value must exactly match text before the tag in the same paragraph
        or list item. When the popover opens, shinychat highlights the most
        recent match. If the value does not match, no text is highlighted.

        Long content wraps and scrolls within the viewport. The popover keeps
        the nearest scoped Bootstrap theme. In a paged popover, page changes
        are announced to assistive technology without repeating the body.

        Set `display="compact"` to show a compact numbered reference in the
        message. The popover retains the source label. Compact asides in the
        same paragraph or list item share a marker, such as `[2, 3]`.
        To style only compact markers, set the CSS properties above on
        `[data-shinychat-aside-display="compact"]`.

        The favicon is fetched at render time from a third-party service
        (DuckDuckGo's icon service), which receives the cited site's hostname.
        To avoid that request — for privacy, or for offline/air-gapped
        deployments — set the ``SHINYCHAT_ASIDE_FAVICON`` environment variable
        to ``false``. You can still set `icon` to a URL you control; an
        explicit `icon` bypasses the lookup entirely.

        **Examples:**

        * A labeled aside with a grounded span and a one-line body:
          `Hub motors are cheaper<shiny-aside label="eBicycles" url="https://ebicycles.example/hub-vs-mid-drive" grounded-span="Hub motors are cheaper">[Hub Motor vs. Mid-Drive Motor Differences Explained](https://ebicycles.example/hub-vs-mid-drive)</shiny-aside>, and ideal for flatter terrain.`
        * Compact labeled asides that share one numbered marker:
          `'Revenue is recognized at shipment<shiny-aside display="compact" label="Revenue policy">Exact revenue policy.</shiny-aside> and records are retained for 30 days<shiny-aside display="compact" label="Retention policy">Exact retention policy.</shiny-aside>.'`
        * Two asides cited in the same sentence collapse into a single pill
          — the first source's label becomes the face, with a "+1" overflow:
          `...<shiny-aside label="eBicycles" url="https://ebicycles.example">...</shiny-aside><shiny-aside label="WIRED" url="https://wired.example">...</shiny-aside>...`
        * A label-less aside with a rich block body (a blank line starts a
          block body instead of an inline one), falling back to a plain
          numbered pill:
          `Battery quality matters more than raw power<shiny-aside>\n\n**Methodology**\n\n- 40 commuter e-bike models\n- released in 2024\n\n</shiny-aside>`
        ```

        ```{.callout-note title="Streamed messages"}
        Use this method (over `.append_message()`) when `stream=True` (or similar) is
        specified in model's completion method.
        ```

        Raises
        ------
        :
            `RuntimeError` if conversation history is still initializing: the
            stream is rejected before the message iterable is consumed and it
            will not be replayed. `RuntimeError` if another message stream is
            active (this package rejects a second stream at the call site
            rather than queueing it). Errors from starting the stream (a
            message-transform failure, or a send/persist failure on the start
            chunk) propagate from this call rather than surfacing through the
            returned task.

        Returns
        -------
        :
            An extended task that represents the streaming task. The `.result()` method
            of the task can be called in a reactive context to get the final state of the
            stream. The result is an empty string when the stream produced no
            content, including when the reserved stream was closed before the
            task's first step (the transcript's terminal status carries the
            reason; the task itself completes successfully).
        """
        from shiny import reactive

        if not self.history._history_action_admitted():
            # Rejected before the message iterable is wrapped or touched, so
            # zero chunks are pulled and the caller keeps ownership of the
            # (possibly expensive) producer to close or gate it.
            raise RuntimeError(_STREAM_SUPPRESSED_MESSAGE)

        message = _utils.wrap_async_iterable(message)

        # Start the stream now, not when the task runs, so any work started
        # after this call (e.g. an append_message()) cannot overtake the
        # stream (#417).
        stream_id = _utils.private_random_id()
        started = await self._start_message_stream(stream_id, icon=icon)

        body_started = False

        # Run the stream in the background to get non-blocking behavior
        @reactive.extended_task
        async def _stream_task():
            nonlocal body_started
            body_started = True
            if not started:
                return ""
            return await self._append_message_stream(message, stream_id)

        _stream_task()

        self._latest_stream.set(_stream_task)

        @reactive.effect
        async def _handle_done():
            status = _stream_task.status()
            if status == "running":
                return
            _handle_done.destroy()  # type: ignore
            # Since the task runs in the background (outside/beyond the current
            # context, if any), we need to manually raise any exceptions that
            # occur
            if status == "error":
                e = _stream_task.error()
                if e:
                    await self._raise_exception(e)
            elif status == "cancelled" and not body_started and started:
                # Cancelled before the body's first step, so the worker's
                # `finally` never ran: the stream this method opened
                # synchronously is still reserved. Close the producer — in
                # the auto-wired path it may hold an open upstream request
                # — then end the stream through the
                # transcript's end/abort path so later work is not stuck
                # behind a dead stream.
                aclose = getattr(message, "aclose", None)
                if aclose is not None:
                    await aclose()
                empty = ChatMessageDict(content="", role="assistant")
                try:
                    await self._append_message_chunk(
                        empty,
                        chunk="end",
                        stream_id=stream_id,
                        status="cancelled",
                    )
                except BaseException as terminal_error:
                    await self._recover_failed_stream_end(
                        stream_id,
                        status="cancelled",
                        error=None,
                        terminal_error=terminal_error,
                    )

        return _stream_task

    @property
    def latest_message_stream(self) -> ExtendedTask[[], str]:
        """
        React to changes in the latest message stream.

        Reactively reads for the :class:`~shiny.reactive.ExtendedTask` behind an
        `.append_message_stream()`.

        From the return value (i.e., the extended task), you can then:

        1. Reactively read for the final `.result()`.
        2. `.cancel()` the stream.
        3. Check the `.status()` of the stream.

        Returns
        -------
        :
            An extended task that represents the streaming task. The `.result()` method
            of the task can be called in a reactive context to get the final state of the
            stream.

        Note
        ----
        This property returns a task, not an awaitable. Calling
        ``await chat.append_message_stream(...)`` starts that task without
        awaiting its completion. Observe ``status()`` or ``result()`` in a
        reactive context instead; a complete append or independent stream
        while the current stream is active raises ``RuntimeError`` rather
        than joining a queue.

        If no stream has yet been started when this method is called, then it returns an
        extended task with `.status()` of `"initial"` and that it status doesn't change
        state until a message is streamed.
        """
        return self._latest_stream()

    async def _recover_failed_stream_end(
        self,
        stream_id: str,
        *,
        status: Literal["cancelled", "error"] | None,
        error: str | None,
        terminal_error: BaseException,
    ) -> None:
        """Close a stream whose ``chunk="end"`` send failed.

        Sends a best-effort raw ``chunk_end`` action, then settles the stream
        through ``ChatTranscript.abort_stream``, so capture and response
        settlement still observe a finished stream. Re-raises ``terminal_error``
        when the stream body itself had completed normally (``status is None``)
        so the terminal failure is not swallowed; when the body already failed
        or was cancelled, the in-flight exception keeps propagating.
        """
        if self._transcript.active_stream_id == stream_id:
            try:
                await self._send_action({"type": "chunk_end"})
            except BaseException:
                pass
            terminal_status = (
                "cancelled"
                if status is None
                and isinstance(terminal_error, asyncio.CancelledError)
                else status or "error"
            )
            await self._transcript.abort_stream(
                stream_id,
                status=terminal_status,
                error=(
                    None
                    if terminal_status == "cancelled"
                    else (
                        error
                        if error is not None
                        else HISTORY_ERROR_STREAM_TERMINAL
                    )
                ),
            )
        if status is None:
            raise terminal_error

    async def _start_message_stream(
        self,
        stream_id: str,
        *,
        icon: HTML | Tag | bool | None = None,
    ) -> bool:
        """Open a stream synchronously: send the start chunk, reserving the
        stream before any task runs so work started after this call cannot
        overtake it (#417).

        A failed start is classified as a stream-start failure
        (``HISTORY_ERROR_STREAM_START``) and, when the transcript still holds
        the reserved stream, closed through the end/abort path before
        re-raising. Returns whether the stream started; ``False`` means the
        start chunk was dropped (e.g. by a message transform) and no stream
        is open.
        """
        empty = ChatMessageDict(content="", role="assistant")
        started = False
        status: Literal["cancelled", "error"] | None = None
        error: str | None = None
        try:
            started = await self._append_message_chunk(
                empty, chunk="start", stream_id=stream_id, icon=icon
            )
            if started:
                # The start ran in the caller's task, but the caller does not
                # consume the stream — the worker task does (it claims the
                # stream when it starts). Leave no owner until then, so a
                # message_stream_context() entered here before the worker
                # runs deterministically raises instead of being misread as
                # a nested stream.
                self._transcript.claim_stream(stream_id, _STREAM_UNOWNED)
            return started
        except asyncio.CancelledError:
            status = "cancelled"
            raise
        except BaseException:
            status = "error"
            error = HISTORY_ERROR_STREAM_START
            raise
        finally:
            if status is not None:
                started = (
                    started or self._transcript.active_stream_id == stream_id
                )
                if started:
                    try:
                        await self._append_message_chunk(
                            empty,
                            chunk="end",
                            stream_id=stream_id,
                            status=status,
                            error=error,
                        )
                    except BaseException as terminal_error:
                        await self._recover_failed_stream_end(
                            stream_id,
                            status=status,
                            error=error,
                            terminal_error=terminal_error,
                        )

    async def _append_message_stream(
        self,
        message: AsyncIterable[Any],
        stream_id: str,
    ):
        """Send a stream's content chunks, then its end chunk.

        The caller must have opened the stream with ``_start_message_stream()``
        before invoking this worker; ``append_message_stream()`` does so
        synchronously in its prologue.
        """
        # The stream was reserved in the caller's task (unowned); this
        # worker consumes it, so nested message_stream_context() checks must
        # see this task as the owner. If the stream was already closed or
        # replaced in flight, don't pull from a producer whose output can no
        # longer be sent — close it and settle empty.
        if self._transcript.active_stream_id != stream_id:
            aclose = getattr(message, "aclose", None)
            if aclose is not None:
                await aclose()
            return ""
        self._transcript.claim_stream(stream_id, asyncio.current_task())
        empty = ChatMessageDict(content="", role="assistant")
        # The stream was open when this worker started. Keep the end chunk
        # flowing even if an in-flight transition somehow closed it first.
        started = True
        status: Literal["cancelled", "error"] | None = None
        error: str | None = None
        try:
            async for msg in message:
                await self._append_message_chunk(
                    msg, chunk=True, stream_id=stream_id
                )
            # Same string spelling as the stored message's .content
            return flatten_segments_content(
                self._transcript.stream_segments(stream_id)
            )
        except asyncio.CancelledError:
            status = "cancelled"
            raise
        except BaseException as e:
            status = "error"
            if error is None:
                error = str(e)
            raise
        finally:
            if started:
                try:
                    await self._append_message_chunk(
                        empty,
                        chunk="end",
                        stream_id=stream_id,
                        status=status,
                        error=error,
                    )
                except BaseException as terminal_error:
                    await self._recover_failed_stream_end(
                        stream_id,
                        status=status,
                        error=error,
                        terminal_error=terminal_error,
                    )

    # Send a message to the UI
    async def _send_append_message(
        self,
        message: StoredMessage | ChatMessage,
        chunk: ChunkOption = False,
        operation: Literal["append", "replace"] = "append",
        icon: HTML | Tag | TagList | bool | str | None = None,
    ) -> bool:
        message = self._as_stored_message(message)

        if message.role == "system":
            return False

        msg_payload: MessagePayload = {
            "role": message.role,
            "segments": message.wire_segments(),
        }
        if message.attachments:
            msg_payload["attachments"] = [
                a.model_dump() for a in message.attachments
            ]
        icon_attr = _resolve_icon_attr(icon)
        if icon_attr is not None:
            msg_payload["icon"] = icon_attr

        if chunk == "start":
            action: ChatAction = {"type": "chunk_start", "message": msg_payload}
            await self._send_action(action, message.html_deps)
        elif chunk == "end":
            await self._send_wire_segment_actions(message, operation)
            await self._send_action({"type": "chunk_end"})
        elif chunk is True:
            await self._send_wire_segment_actions(message, operation)
        else:
            action = {"type": "message", "message": msg_payload}
            await self._send_action(action, message.html_deps)
        return True

    async def _send_block_inserts(self, message: StoredMessage) -> None:
        """Send one ``block_insert`` action per structured block in the message."""
        for block in message.blocks:
            action: ChatAction = {"type": "block_insert", "block": block}
            await self._send_action(action, message.html_deps)

    async def _send_wire_segment_actions(
        self,
        message: StoredMessage,
        operation: Literal["append", "replace"],
    ) -> None:
        """Send a message's wire segments as ordered actions.

        String segments go as ``chunk`` actions, structured blocks as
        ``block_insert`` actions. Segments are never collapsed into one
        chunk: mixed content types must keep per-segment types, since one
        chunk would stamp the whole concatenation with a single type.

        Under replace semantics, a replace chunk supersedes the whole
        in-flight message, so a leading empty replace chunk (the wipe) is
        sent before all segments are emitted as appends."""
        if operation == "replace":
            wipe_action: ChatAction = {
                "type": "chunk",
                "content": "",
                "operation": "replace",
                "content_type": "markdown",
            }
            await self._send_action(wipe_action, message.html_deps)
            operation = "append"
        for seg in message.wire_segments():
            if is_structured_segment(seg):
                block_action: ChatAction = {
                    "type": "block_insert",
                    "block": seg,
                }
                await self._send_action(block_action, message.html_deps)
            else:
                string_seg = cast(StringSegment, seg)
                if string_seg["content"]:
                    chunk_action: ChatAction = {
                        "type": "chunk",
                        "content": string_seg["content"],
                        "operation": operation,
                        "content_type": string_seg["content_type"],
                    }
                    await self._send_action(chunk_action, message.html_deps)

    def _messages_for_bookmark(self) -> list[dict[str, Any]]:
        """Return server-owned message specs for bookmark persistence."""
        dumps: list[dict[str, Any]] = []
        for entry in self._transcript.read():
            message = entry.message.model_dump(exclude_none=True)
            if not message.get("attachments"):
                message.pop("attachments", None)
            dumps.append(message)
        return dumps

    def _on_response_settled(
        self, callback: ResponseSettlementCallback
    ) -> CancelCallback:
        """Register a private callback for a completed response lifecycle."""
        consumer = _ResponseSettlementConsumer(callback)
        self._response_settlement_callbacks.append(consumer)

        def cancel() -> None:
            consumer.cancelled = True
            try:
                self._response_settlement_callbacks.remove(consumer)
            except ValueError:
                pass

        return cancel

    def _schedule_response_settlement(self) -> None:
        if self._response_settlement_destroyed:
            return

        consumers = tuple(self._response_settlement_callbacks)
        if not consumers:
            return

        self._pending_response_settlements.append(consumers)
        self._schedule_response_settlement_wakeup()

    async def _conclude_handler_exchange(
        self, exchange_id: str | None, *, failed: bool = False
    ) -> None:
        """Conclude a handler's exchange when it finished with no producer.

        A stream opened by ``append_message_stream()`` is reserved in the
        transcript synchronously, before the handler can return, so an active
        stream means the real response will settle the exchange. Otherwise
        the retained complete appends are the reply: settle the exchange now
        and run the one response settlement it owes. ``failed`` settles the
        exchange of a handler that raised, as an error outcome.

        A failed model capture still leaves the exchange finished (its
        checkpoint invalid), so the settlement runs and publishes the denial
        before the capture error propagates.
        """
        if exchange_id is None or self._transcript.active_stream_id is not None:
            return
        was_pending = self.history._append_awaits_response(exchange_id)
        try:
            concluded = await self.history._conclude_handler_exchange(
                exchange_id, failed=failed
            )
        except BaseException:
            if was_pending and not self.history._append_awaits_response(
                exchange_id
            ):
                self._schedule_response_settlement()
            raise
        if concluded:
            self._schedule_response_settlement()

    async def _conclude_failed_handler_exchange(
        self, exchange_id: str | None, *, failed: bool = True
    ) -> None:
        """Conclude an exchange for a handler that raised or was cancelled.

        Never raises: a conclusion failure only warns, so the caller's
        own error (which the app's error policy reports) or cancellation is
        what propagates. ``failed`` carries whether any participant raised;
        a cancelled run with no failed participant concludes ``ok``.
        """
        try:
            await self._conclude_handler_exchange(exchange_id, failed=failed)
        except Exception as error:
            warnings.warn(
                f"Could not settle the exchange of a failed handler: {error}",
                stacklevel=2,
            )

    def _open_submit_barrier(self, sequence: int) -> None:
        """Record which ``on_user_submit`` handlers submission ``sequence``
        waits for, before it is published.

        Only handlers live and not suspended now are participants; a
        handler resumed later runs as a non-participant: it never concludes
        the exchange, so a reply it streams settles the exchange like any
        later reply, and complete appends it makes after the participants
        settled the exchange are not part of it.
        """
        participants = {
            effect
            for effect in self._user_submit_effects
            if not effect._destroyed and not effect._suspended
        }
        if not participants:
            return
        self._submit_barriers[sequence] = _SubmitBarrier(
            exchange_id=self._transcript.open_exchange_id,
            pending=participants,
            started=set(),
        )

    def _start_submit_handler(self, sequence: int, handler: Effect_) -> bool:
        """Mark ``handler``'s run as started for submission ``sequence``;
        return whether it is a participant.
        """
        barrier = self._submit_barriers.get(sequence)
        if barrier is None or handler not in barrier.pending:
            return False
        barrier.started.add(handler)
        return True

    async def _finish_submit_handler(
        self,
        sequence: int,
        handler: Effect_,
        *,
        failed: bool = False,
        interrupted: bool = False,
    ) -> None:
        """Record that a participating handler finished, and conclude the
        exchange once no participant is left.

        Concluding waits for every participant, whatever order Shiny ran or
        finished them in, so an earlier notice-only handler cannot settle
        the exchange ahead of a later streaming one. A participant destroyed
        before its run started never runs, so it is not waited for. Any
        participant's failure makes the conclusion an error outcome.
        ``interrupted`` (the handler raised or was cancelled) keeps a
        conclusion failure from replacing the handler's own error.
        """
        barrier = self._submit_barriers.get(sequence)
        if barrier is None or handler not in barrier.pending:
            return
        barrier.pending.discard(handler)
        barrier.failed = barrier.failed or failed
        barrier.pending = {
            effect
            for effect in barrier.pending
            if not (effect._destroyed and effect not in barrier.started)
        }
        if barrier.pending:
            return
        del self._submit_barriers[sequence]
        if self._response_settlement_destroyed:
            # destroy() sets this before cancelling the handler runs and
            # tears down history, so a run cancelled by teardown must not
            # conclude into it.
            return
        if interrupted:
            await self._conclude_failed_handler_exchange(
                barrier.exchange_id, failed=barrier.failed
            )
        else:
            await self._conclude_handler_exchange(
                barrier.exchange_id, failed=barrier.failed
            )

    def _schedule_response_settlement_wakeup(self) -> None:
        if self._cancel_response_settlement_wakeup is not None:
            return

        from shiny import reactive

        async def deliver_on_flushed() -> None:
            self._cancel_response_settlement_wakeup = None
            if self._response_settlement_destroyed:
                return
            await self._join_response_settlement_pump()

        self._cancel_response_settlement_wakeup = reactive.on_flushed(
            deliver_on_flushed, once=True
        )

    def _start_response_settlement_pump(self) -> asyncio.Task[None] | None:
        if self._response_settlement_destroyed:
            return None

        task = self._response_settlement_runner
        if task is not None:
            return task

        if not self._pending_response_settlements:
            return None

        task = asyncio.create_task(self._run_response_settlement_pump())
        task.add_done_callback(_consume_task_result)
        self._response_settlement_runner = task
        return task

    async def _join_response_settlement_pump(self) -> None:
        task = self._start_response_settlement_pump()
        if task is not None:
            await asyncio.shield(task)

    async def _run_response_settlement_pump(self) -> None:
        try:
            while self._pending_response_settlements:
                consumers = self._pending_response_settlements[0]
                await self._run_response_settlement(consumers)
                self._pending_response_settlements.popleft()
        finally:
            self._response_settlement_runner = None

    async def _run_response_settlement(
        self, consumers: tuple[_ResponseSettlementConsumer, ...]
    ) -> None:
        from shiny import reactive
        from shiny.session import session_context

        context = reactive.Context()
        with session_context(self._session), context():
            for consumer in consumers:
                if consumer.cancelled:
                    continue
                delivery_token = _response_settlement_deliveries.set(
                    _response_settlement_deliveries.get() + ((self, consumers),)
                )
                try:
                    await self._deliver_response_settlement_consumer(consumer)
                finally:
                    _response_settlement_deliveries.reset(delivery_token)

    async def _deliver_response_settlement_consumer(
        self, consumer: _ResponseSettlementConsumer
    ) -> None:
        """Deliver one consumer while keeping cancellation ownership explicit."""
        try:
            consumer_task = asyncio.ensure_future(consumer.callback())
        except BaseException as error:
            try:
                warnings.warn(
                    f"Chat response settlement callback failed: {error}",
                    stacklevel=2,
                )
            except BaseException:
                pass
            return
        consumer_task.add_done_callback(_consume_task_result)

        try:
            await asyncio.wait((consumer_task,))
        except asyncio.CancelledError:
            consumer_task.cancel()
            try:
                await asyncio.wait((consumer_task,))
            except BaseException:
                pass
            try:
                consumer_task.result()
            except BaseException:
                pass
            raise

        try:
            consumer_task.result()
        except BaseException as error:
            try:
                warnings.warn(
                    f"Chat response settlement callback failed: {error}",
                    stacklevel=2,
                )
            except BaseException:
                pass

    @asynccontextmanager
    async def _destructive_history_mutation(self, *, block_input: bool = False):
        """Reserve destructive transcript admission through settlement and mutation."""
        task = asyncio.current_task()
        deliveries = _response_settlement_deliveries.get()
        if any(
            delivered_consumers is consumers
            for source_chat, delivered_consumers in deliveries
            for consumers in source_chat._pending_response_settlements
        ):
            raise RuntimeError(
                "Cannot clear or restore messages while response settlement is being delivered."
            )

        transaction = self._destructive_history_transaction
        if transaction is not None and self._destructive_history_task is task:
            self._destructive_history_depth += 1
            try:
                yield transaction
            finally:
                self._destructive_history_depth -= 1
            return

        transaction = self._transcript._reserve_clear_or_restore()
        self._destructive_history_transaction = transaction
        self._destructive_history_task = task
        self._destructive_history_depth = 1
        self._destructive_history_blocks_input = block_input
        try:
            cancel_wakeup = self._cancel_response_settlement_wakeup
            self._cancel_response_settlement_wakeup = None
            if cancel_wakeup is not None:
                cancel_wakeup()
            await self._join_response_settlement_pump()
            yield transaction
        finally:
            self._destructive_history_depth -= 1
            if self._destructive_history_depth == 0:
                self._transcript._release_transaction(transaction)
                self._destructive_history_transaction = None
                self._destructive_history_task = None
                self._destructive_history_blocks_input = False

    async def _restore_bookmark_message(
        self,
        message_dict: Any,
        *,
        icon: str | None = None,
    ) -> None:
        try:
            stored = StoredMessage.model_validate(message_dict, extra="ignore")
        except ValidationError as e:
            # Skip rather than raise: raising here would abort the caller's
            # restore loop, silently dropping every message after this one
            # too (Shiny's on_restore error handling only shows a banner, it
            # doesn't resume the loop).
            #
            # include_input=False: the default error string embeds the
            # offending value, which for a chat message is arbitrary (and
            # possibly sensitive) message content -- keep the warning to
            # locations/reasons only.
            details = "; ".join(
                f"{'.'.join(str(p) for p in err['loc'])}: {err['msg']}"
                for err in e.errors(include_input=False)
            )
            warnings.warn(
                "Skipping malformed bookmarked chat message: invalid or "
                "missing fields (bookmark likely written by an incompatible "
                f"shinychat version). {details}",
                stacklevel=2,
            )
            return

        async with self._destructive_history_mutation() as transaction:
            entry = TranscriptEntry(message=stored, icon=icon)

            async def send() -> bool:
                return await self._send_append_message(stored, icon=icon)

            await self._transcript.append(
                entry,
                exchange_id=self._transcript.open_exchange_id,
                send=send,
                transaction=transaction,
            )

    async def _restore_turns_ui(self, adapter: "TurnsAdapter") -> None:
        """Re-derive and append UI messages from the client's current turns.

        Each turn group is merged and run through ``normalize_message``, so
        structured blocks are reconstructed from the turns rather than
        re-parsed from persisted UI markup. ``transform_assistant_response``
        does not run on restore.
        """
        for group in adapter.get_turns_grouped():
            msg = normalize_turn_group(group)
            if msg is None:
                continue
            stored = self._as_stored_message(msg)
            async with self._destructive_history_mutation() as transaction:
                entry = TranscriptEntry(message=stored)

                async def send(stored: StoredMessage = stored) -> bool:
                    return await self._send_append_message(stored)

                await self._transcript.append(
                    entry,
                    exchange_id=self._transcript.open_exchange_id,
                    send=send,
                    transaction=transaction,
                )

    def transform_user_input(self, *args: object, **kwargs: object) -> object:
        raise TypeError(
            "`.transform_user_input()` has been removed. "
            "Instead, transform user input manually before passing it to your "
            "LLM provider (e.g., chatlas, LangChain)."
        )

    @overload
    def transform_assistant_response(
        self, fn: TransformAssistantResponseFunction
    ) -> None: ...

    @overload
    def transform_assistant_response(
        self,
    ) -> Callable[[TransformAssistantResponseFunction], None]: ...

    def transform_assistant_response(
        self,
        fn: TransformAssistantResponseFunction | None = None,
    ) -> None | Callable[[TransformAssistantResponseFunction], None]:
        """
        Deprecated. Assistant response transformation features will be removed in a future version.
        """
        from shiny._deprecated import warn_deprecated

        warn_deprecated(
            "The `.transform_assistant_response` decorator is deprecated. "
            "Assistant response transformation features will be removed in a future version. "
            "See here for more details: https://github.com/posit-dev/shinychat/pull/91"
        )

        def _set_transform(
            fn: TransformAssistantResponseFunction,
        ):
            nparams = len(inspect.signature(fn).parameters)
            if nparams == 1:
                fn = cast(
                    Union[
                        TransformAssistantResponse,
                        TransformAssistantResponseAsync,
                    ],
                    fn,
                )
                fn = _utils.wrap_async(fn)

                async def _transform_wrapper(
                    content: str, chunk: str, done: bool
                ):
                    return await fn(content)

                self._transform_assistant = _transform_wrapper

            elif nparams == 3:
                fn = cast(
                    Union[
                        TransformAssistantResponseChunk,
                        TransformAssistantResponseChunkAsync,
                    ],
                    fn,
                )
                self._transform_assistant = _utils.wrap_async(fn)
            else:
                raise Exception(
                    "A @transform_assistant_response function must take 1 or 3 arguments"
                )

        if fn is None:
            return _set_transform
        else:
            return _set_transform(fn)

    async def _transform_message(
        self,
        message: ChatMessage,
        chunk: ChunkOption = False,
        chunk_content: str = "",
    ) -> StoredMessage | None:
        res = self._as_stored_message(message)

        if (
            message.role == "assistant"
            and self._transform_assistant is not None
        ):
            content = await self._transform_assistant(
                message.content,
                chunk_content,
                chunk == "end" or chunk is False,
            )
        else:
            return res

        if content is None:
            return None

        # Reuse res.blocks: its html_deps are already session-processed,
        # unlike message.blocks (raw as_dict() deps).
        return StoredMessage.from_chat_message(
            ChatMessage(
                content=content,
                role=res.role,
                attachments=message.attachments,
                blocks=list(res.blocks),
            ),
            html_deps=res.html_deps,
        )

    def _needs_transform(self, message: ChatMessage) -> bool:
        return (
            message.role == "assistant"
            and self._transform_assistant is not None
        )

    def _serialize_html_deps(
        self, deps: list[HTMLDependency] | None
    ) -> list[SerializedDep] | None:
        return serialize_html_deps(deps, self._session)

    def _as_stored_message(
        self,
        message: StoredMessage | ChatMessage,
    ) -> StoredMessage:
        if isinstance(message, StoredMessage):
            return message

        return _assemble_stored_message(message, self._serialize_html_deps)

    async def _record_accepted_user_input_with_capture(
        self,
        message: ChatMessage | StoredMessage,
        *,
        dispatch_user_submit: bool = True,
        staged_admission: "StagedInputAdmission | None" = None,
        transaction: object | None = None,
        on_commit: Callable[[], None] | None = None,
    ) -> bool:
        """Record user input that admission accepted.

        Returns whether the input was admitted: ``False`` only for the
        silent non-staged refusal (nothing was recorded), ``True`` once the
        input is recorded. Staged refusals raise instead.
        """
        if staged_admission is not None:
            # A server-staged submission is admitted by the history
            # controller while it owns the destructive mutation, so browser
            # input stays blocked without blocking the owner's one
            # admission. The guard is never lowered: a staged admission
            # always requires the active transaction owned by the current
            # task.
            owns_transaction = (
                transaction is not None
                and transaction is self._destructive_history_transaction
                and self._destructive_history_task is asyncio.current_task()
            )
            if not owns_transaction:
                raise RuntimeError(
                    "A staged input admission requires the owned history "
                    "transaction in the current task."
                )
        elif self._destructive_history_blocks_input:
            raise RuntimeError(
                "Cannot accept user input while switching conversations."
            )
        if not self.history._history_submission_admitted():
            if staged_admission is not None:
                # A staged submission must never be silently dropped: its
                # node was already recorded, so the controller attaches the
                # failure outcome to it instead.
                raise RuntimeError(
                    "Cannot admit a staged input while submissions are not admitted."
                )
            return False
        stored = self._as_stored_message(message)
        if staged_admission is not None:
            await self._transcript.record_staged_input_and_notify(
                staged_admission, stored
            )
        else:
            await self._transcript.record_accepted_input_and_notify(
                stored, on_commit=on_commit
            )
        self._publish_accepted_user_input(
            stored, dispatch_user_submit=dispatch_user_submit
        )
        return True

    def _publish_accepted_user_input(
        self,
        stored: StoredMessage,
        *,
        dispatch_user_submit: bool = True,
    ) -> None:
        self._latest_user_input.set(stored)
        if dispatch_user_submit:
            self._normal_user_submission_sequence += 1
            self._open_submit_barrier(self._normal_user_submission_sequence)
            self._normal_user_submission.set(
                (self._normal_user_submission_sequence, stored)
            )

    def user_input(self) -> "UserInput | None":
        """
        Reactively read the user's latest submission.

        Returns
        -------
        UserInput | None
            ``None`` before the first user submission; otherwise a named tuple
            of the submitted text and any attached files. The ``attachments``
            list is empty unless ``allow_attachments`` was enabled in
            :func:`~shinychat.chat_ui`. Supports destructuring after a
            ``None`` check::

                result = chat.user_input()
                if result is not None:
                    text, attachments = result

        Note
        ----
        Most users shouldn't need to use this method directly since the last item in
        `.messages()` contains the most recent user input. It can be useful for:

          1. Taking a reactive dependency on the user's input outside of a `.on_user_submit()` callback.
          2. Maintaining message state separately from `.messages()`.

        """
        msg = self._latest_user_input()
        if msg is None:
            return None
        return UserInput(text=str(msg.content), attachments=msg.attachments)

    def _user_input(self) -> "tuple[str, list[Attachment]]":
        val = cast("UserInputValue", self._session.input[self.user_input_id]())
        return val["text"], val["attachments"]

    def _slash_command_input(self) -> dict[str, Any]:
        return self._session.input[self._slash_command_id]()

    def update_user_input(
        self,
        *,
        value: str | None = None,
        placeholder: str | None = None,
        submit: bool = False,
        focus: bool = False,
        attachments: "list[Attachment] | None" = None,
        attachment_mode: "Literal['append', 'set']" = "append",
    ):
        """
        Update the user input.

        Parameters
        ----------
        value
            The value to set the user input to.
        placeholder
            The placeholder text for the user input.
        submit
            Whether to automatically submit the text for the user. Requires ``value``.
        focus
            Whether to move focus to the input element. Requires ``value`` or
            ``attachments``.
        attachments
            Attachments to stage in the input. Pass an empty list to clear any
            currently staged attachments. When ``submit=True`` the attachments are
            sent alongside ``value`` and then cleared from the input.
        attachment_mode
            How to combine ``attachments`` with any already-staged attachments.
            ``"append"`` (default) adds to the existing set; ``"set"`` replaces it.
            Pass ``attachment_mode="set"`` with ``attachments=[]`` to clear all staged
            attachments.

        Notes
        -----
        When the chat's conversation history is owned by the server, a
        submitted message stays in the locked message box until the server
        accepts it. Calls containing ``value`` or ``attachments`` that reach the
        browser during that time
        are held and applied in order once the message is accepted, after it
        leaves the message box. If the server rejects the message, or the wait
        ends without acceptance (for example, because of an error), the
        user's text and attachments stay in the message box and the held calls
        are discarded, including any with ``submit=True``, and a warning is logged
        in the browser console. Calls that only update ``placeholder`` apply
        immediately.

        ``submit=True`` has no effect while a response is in progress, so a held
        submit applied after acceptance usually has no effect either.
        """

        if submit and value is None:
            raise ValueError(
                "An input `value` must be provided when `submit=True`."
            )
        if focus and value is None and not attachments:
            raise ValueError(
                "An input `value` or `attachments` must be provided when `focus=True`."
            )

        action: ChatAction = {"type": "update_input"}
        if value is not None:
            action["value"] = value
        if placeholder is not None:
            action["placeholder"] = placeholder
        if submit:
            action["submit"] = submit
        if focus:
            action["focus"] = focus
        if attachments is not None:
            action["attachments"] = [
                {
                    "mime": a.mime,
                    "data_url": a.data_url,
                    "name": a.name,
                    "size": a.size,
                }
                for a in attachments
            ]
            if attachment_mode != "append":
                action["attachment_mode"] = attachment_mode

        msg: dict[str, object] = {"id": self.id, "action": action}
        self._session._send_message_sync({"custom": {"shinyChatMessage": msg}})

    def set_user_message(self, value: str):
        """
        Deprecated. Use `update_user_input(value=value)` instead.
        """
        from shiny._deprecated import warn_deprecated

        warn_deprecated(
            "set_user_message() is deprecated. Use update_user_input(value=value) instead."
        )

        self.update_user_input(value=value)

    async def clear_messages(self, *, greeting: bool = False):
        """
        Clear all rendered chat messages.

        This is a UI-level primitive for chats without conversation history.
        It does not reset the underlying client's turns or the saved
        conversation-history record, so it is rejected while conversation
        history is enabled: clearing only the screen would desynchronize the
        rendered chat from the recorded exchanges used by edit, retry, and
        navigation. Use ``await chat.client.new_chat()`` for a coordinated
        new-conversation reset instead.

        Parameters
        ----------
        greeting
            If ``True``, also clears the greeting in addition to conversation
            messages. Clearing the greeting causes the ``{id}_greeting_requested``
            input to fire again (if the chat is visible with no greeting and no
            messages), enabling a regenerate pattern: clear the greeting, then
            react to the request to generate a new one via
            :meth:`~shinychat.Chat.set_greeting`.

        Raises
        ------
        ValueError
            If conversation history is enabled (the chat was created with a
            client and history). Use ``await chat.client.new_chat()`` to
            start a new conversation instead.
        """
        if self.history._controller is not None:
            raise ValueError(
                "Can't clear messages while conversation history is enabled; "
                "use `await chat.client.new_chat()` to start a new "
                "conversation."
            )
        await self._clear_messages_screen_only(greeting=greeting)

    async def _clear_messages_screen_only(self, *, greeting: bool = False):
        """
        Clear the rendered chat messages without touching history state.

        This internal primitive backs coordinated history operations
        (restore/replay, new chat, conversation delete, and failed-restore
        cleanup) that reset the record and client turns themselves. It is
        unguarded; public callers go through
        :meth:`~shinychat.Chat.clear_messages`, which rejects while
        conversation history is enabled.
        """
        action: ClearAction = {"type": "clear"}
        if greeting:
            action["greeting"] = True

        async def send() -> None:
            await self._send_action(action)

        async with self._destructive_history_mutation() as transaction:
            await self._transcript.clear(send=send, transaction=transaction)
            if greeting:
                self._greeting_content = None

    def get_greeting(self) -> str | None:
        """
        Get the current greeting content.

        Returns
        -------
        str or None
            The current greeting content, or ``None`` if no greeting is set or
            has been cleared.
        """
        return self._greeting_content

    async def set_greeting(
        self,
        greeting: "str | HTML | Tag | TagList | ChatGreeting | None",
    ) -> None:
        """
        Set or clear the chat greeting.

        A greeting is displayed at the top of the chat before any conversation messages.
        It can be static content, streaming content from an async iterator, or ``None``
        to remove an existing greeting.

        If the greeting has already been dismissed, calling this method updates the
        greeting content but does not make it visible again. To show a new greeting
        after dismissal, start a new conversation with
        ``await chat.client.new_chat(greeting=True)`` when history is enabled.
        For chats without history, use ``await chat.clear_messages(greeting=True)``.

        Parameters
        ----------
        greeting
            The greeting content. Can be:

            * ``None``: clears the current greeting entirely (distinct from dismissal).
              Use this before setting a new greeting when implementing a regenerate
              pattern.
            * A markdown string, :class:`~htmltools.HTML`, :class:`~htmltools.Tag`, or
              :class:`~htmltools.TagList`: displayed as a stand-alone greeting.
            * A :func:`~shinychat.chat_greeting` object with options such as
              ``persistent``.
            * A :func:`~shinychat.chat_greeting` wrapping an
              :class:`~typing.AsyncIterable` of strings: streams the greeting content
              chunk-by-chunk.

        Notes
        -----
        When no greeting is set and the chat is visible with no messages, an input
        named ``{id}_greeting_requested`` fires (where ``{id}`` is the chat's ID).
        Use ``@reactive.event(input.{id}_greeting_requested)`` to generate a greeting
        on demand. This input fires on first load and again after clearing the
        greeting and messages with ``greeting=True``: use
        :meth:`~shinychat.ChatClient.new_chat` with history enabled, or
        :meth:`~shinychat.Chat.clear_messages` without history.
        When the user dismisses the greeting, ``{id}_greeting_dismissed`` fires with
        a ``Date.now()`` timestamp. If the greeting is later cleared after being dismissed,
        the input resets to ``None``.

        Examples
        --------
        Static greeting (stand-alone, dismissed on first message by default):

        ```python
        @reactive.effect
        async def _():
            await chat.set_greeting(
                "## Welcome!\\n\\nHow can I help you today?"
            )
        ```

        Static greeting with custom options:

        ```python
        from shinychat import chat_greeting


        @reactive.effect
        async def _():
            greeting = chat_greeting(
                "## Welcome!",
                persistent=True,
            )
            await chat.set_greeting(greeting)
        ```

        Streaming greeting from an async iterator:

        ```python
        @reactive.effect
        async def _():
            async def token_stream():
                for token in ["Hello", " there", "!"]:
                    yield token

            await chat.set_greeting(chat_greeting(token_stream()))
        ```

        LLM-generated greeting using ``greeting_requested``:

        ```python
        import chatlas
        from shinychat import Chat, chat_greeting

        chat_model = chatlas.ChatOpenAI(model="gpt-4o")
        chat = Chat(id="chat")


        @reactive.effect
        @reactive.event(input.chat_greeting_requested)
        async def _():
            response = await chat_model.stream_async(
                "Write a short, friendly welcome message."
            )
            await chat.set_greeting(chat_greeting(response))
        ```

        Regenerate pattern for the clientless chat above (clear and re-request):

        ```python
        @reactive.effect
        @reactive.event(input.regenerate)
        async def _():
            await chat.clear_messages(greeting=True)


        # greeting_requested fires again after clear_messages(greeting=True),
        # so the LLM-generated greeting handler above will run again.
        ```

        For a history-enabled chat, use
        ``await chat.client.new_chat(greeting=True)`` instead. This saves the
        current conversation and starts a new one, resolving any configured
        greeting again.

        Clear the greeting (e.g., before setting a new one):

        ```python
        await chat.set_greeting(None)
        ```
        """
        if greeting is None:
            self._greeting_content = None
            await self._send_action({"type": "greeting_clear"})
            return

        if not isinstance(greeting, ChatGreeting):
            greeting = chat_greeting(greeting)

        options: GreetingOptions = {"persistent": greeting.persistent}
        html_deps = (
            self._serialize_html_deps(greeting.html_deps)
            if greeting.html_deps
            else None
        )

        content = greeting.content
        if isinstance(content, AsyncIterable):
            start_action: ChatAction = {
                "type": "greeting_start",
                "content": "",
                "content_type": greeting.content_type,
                "options": options,
            }
            await self._send_action(start_action)
            chunks: list[str] = []
            try:
                async for chunk in content:
                    chunks.append(chunk)
                    chunk_action: ChatAction = {
                        "type": "greeting_chunk",
                        "content": chunk,
                        "operation": "append",
                    }
                    await self._send_action(chunk_action)
                self._greeting_content = "".join(chunks)
            finally:
                await self._send_action({"type": "greeting_end"})
        else:
            action: ChatAction = {
                "type": "greeting",
                "content": str(content),
                "content_type": greeting.content_type,
                "options": options,
            }
            self._greeting_content = str(content)
            await self._send_action(action, html_deps)

    async def _end_session(self) -> None:
        # This registration precedes history's synchronous cleanup. Complete
        # pending persistence before destroy() unregisters that cleanup.
        try:
            await self.history._flush_pending()
        except Exception:
            # Shiny stops its end-callback chain on an exception. Report
            # storage errors without skipping other Chats or user cleanup.
            logging.getLogger(__name__).exception(
                "Failed to flush captured history for chat %r before cleanup",
                self.id,
            )
        finally:
            self.destroy()

    def destroy(self):
        """
        Destroy the chat instance.
        """
        cancel_session_end = self._cancel_session_end
        self._cancel_session_end = None
        if cancel_session_end is not None:
            cancel_session_end()
        self._destroy_response_settlements()
        self._destroy_effects()
        self._destroy_bookmarking()
        self.history._teardown()

    def _destroy_response_settlements(self) -> None:
        self._response_settlement_destroyed = True
        self._response_settlement_callbacks.clear()
        cancel_wakeup = self._cancel_response_settlement_wakeup
        self._cancel_response_settlement_wakeup = None
        if cancel_wakeup is not None:
            cancel_wakeup()
        self._pending_response_settlements.clear()
        runner = self._response_settlement_runner
        if runner is not None and not runner.done():
            runner.cancel()

    def _destroy_effects(self):
        for x in self._effects:
            x.destroy()
        self._effects.clear()

    def _destroy_bookmarking(self):
        if not self._cancel_bookmarking_callbacks:
            return

        self._cancel_bookmarking_callbacks()
        self._cancel_bookmarking_callbacks = None

    async def _remove_loading_message(self):
        await self._send_action({"type": "remove_loading"})

    async def _send_action(
        self,
        action: ChatAction,
        html_deps: list[SerializedDep] | None = None,
    ):
        envelope: dict[str, object] = {
            "id": self.id,
            "action": action,
        }
        if html_deps is not None:
            envelope["html_deps"] = html_deps
        await self._session.send_custom_message("shinyChatMessage", envelope)

    def enable_bookmarking(
        self,
        client: "ClientWithState | chatlas.Chat[Any, Any]",
        /,
        *,
        bookmark_on: Optional[Literal["response"]] = "response",
    ) -> CancelCallback:
        """
        Enable bookmarking for the chat instance.

        This method registers `on_bookmark` and `on_restore` hooks on `session.bookmark`
        (:class:`shiny.bookmark.Bookmark`) to save/restore chat state on both the `Chat`
        and `client=` instances, including the current greeting content. This means
        dynamic greetings survive bookmark round-trips without any extra app-level
        plumbing. In order for this method to actually work correctly, a
        `bookmark_store=` must be specified in `shiny.App()`.

        Parameters
        ----------
        client
            The chat client instance to use for bookmarking. This can be a Chat model
            provider from [chatlas](https://posit-dev.github.io/chatlas/), or more
            generally, an instance following the `ClientWithState` protocol.
        bookmark_on
            The event to trigger the bookmarking on. Supported values include:

            - `"response"` (the default): a bookmark is triggered when the assistant is done responding.
            - `None`: no bookmark is triggered

            When this method triggers a bookmark, it also updates the URL query string to reflect the bookmarked state.


        Raises
        ------
        ValueError
            If the Shiny App does have bookmarking enabled.

        Returns
        -------
        :
            A callback to cancel the bookmarking hooks.
        """
        from shiny import reactive
        from shiny.session import get_current_session

        session = get_current_session()
        if session is None or session.is_stub_session():
            return BookmarkCancelCallback(lambda: None)

        resolved_bookmark_id_str = str(self.id)
        resolved_bookmark_id_msgs_str = resolved_bookmark_id_str + "--msgs"
        get_state: Callable[[], Awaitable[Jsonifiable]]
        set_state: Callable[[Jsonifiable], Awaitable[None]]

        # Retrieve get_state/set_state functions from the client
        if isinstance(client, ClientWithState):
            # Do client with state stuff here
            get_state = _utils.wrap_async(client.get_state)
            set_state = _utils.wrap_async(client.set_state)

        elif is_chatlas_chat_client(client):
            get_state = get_chatlas_state(client)
            set_state = set_chatlas_state(client)

        else:
            raise ValueError(
                "Bookmarking requires a client that supports "
                "`async def get_state(self) -> shiny.types.Jsonifiable` (which returns an object that can be used when bookmarking to save the state of the `client=`) and "
                "`async def set_state(self, value: Jsonifiable)` (which should restore the `client=`'s state given the `state=`)."
            )

        # Turns-capable clients re-derive the UI from the client's turns on
        # restore; persisted UI state in old bookmarks is ignored.
        turns_adapter: TurnsAdapter | None = None
        try:
            turns_adapter = as_turns_adapter(client)
        except ValueError:
            turns_adapter = None

        # Reset prior bookmarking hooks
        self._destroy_bookmarking()

        # Must use `root_session` as the id is already resolved. :-/
        # Using a proxy session would double-encode the proxy-prefix
        root_session = session.root_scope()
        for suffix in (
            "_user_input",
            "_cancel",
            "_slash_command",
            "_greeting_requested",
            "_greeting_dismissed",
        ):
            root_session.bookmark.exclude.append(self.id + suffix)

        # ###########
        # Bookmarking

        cancel_on_bookmarked: CancelCallback | None = None
        if bookmark_on is not None:
            # When ever the bookmark is requested, update the query string (indep of store type)
            async def _update_query_string_on_bookmarked(url: str) -> None:
                await session.bookmark.update_query_string(url)

            cancel_on_bookmarked = root_session.bookmark.on_bookmarked(
                _update_query_string_on_bookmarked
            )

        cancel_response_settlement = None
        if bookmark_on == "response":

            async def _auto_bookmark() -> None:
                await session.bookmark()

            cancel_response_settlement = self._on_response_settled(
                _auto_bookmark
            )

        ###############
        # Client Bookmarking

        @root_session.bookmark.on_bookmark
        async def _on_bookmark_client(state: BookmarkState):
            if resolved_bookmark_id_str in state.values:
                raise ValueError(
                    f'Bookmark value with id (`"{resolved_bookmark_id_str}"`) already exists.'
                )

            with reactive.isolate():
                state.values[resolved_bookmark_id_str] = await get_state()

        @root_session.bookmark.on_restore
        async def _on_restore_client(state: RestoreState):
            if resolved_bookmark_id_str not in state.values:
                return

            # Retrieve the chat turns from the bookmark state
            info = state.values[resolved_bookmark_id_str]
            await set_state(info)

        ###############
        # UI Bookmarking

        @root_session.bookmark.on_bookmark
        def _on_bookmark_ui(state: BookmarkState):
            if turns_adapter is not None:
                # UI is re-derived from the client's turns on restore.
                return
            if resolved_bookmark_id_msgs_str in state.values:
                raise ValueError(
                    f'Bookmark value with id (`"{resolved_bookmark_id_msgs_str}"`) already exists.'
                )

            with reactive.isolate():
                # This does NOT contain the `chat.ui(messages=)` values.
                # When restoring, the `chat.ui(messages=)` values will need to be kept
                # and the `ui.Chat(messages=)` values will need to be reset
                state.values[resolved_bookmark_id_msgs_str] = (
                    self._messages_for_bookmark()
                )

        resolved_greeting_key = resolved_bookmark_id_str + "--greeting"

        @root_session.bookmark.on_bookmark
        def _on_bookmark_greeting(state: BookmarkState):
            if self._greeting_content is not None:
                state.values[resolved_greeting_key] = {
                    "content": self._greeting_content
                }

        # Attempt to stop the initialization of the `ui.Chat(messages=)` messages
        self._init_chat.destroy()

        @root_session.bookmark.on_restore
        async def _on_restore_ui(state: RestoreState):
            # Do not call `self.clear_messages()` as it will clear the
            # `chat.ui(messages=)` in addition to the `self.messages()`
            # (which is not what we want).

            # We always want to keep the `chat.ui(messages=)` values
            # and `self.messages()` are never initialized due to
            # calling `self._init_chat.destroy()` above

            async with self._destructive_history_mutation() as transaction:
                if turns_adapter is not None:
                    # Re-derive the UI from the client's turns.
                    if resolved_bookmark_id_str not in state.values:
                        await self._append_init_messages(transaction)
                        return
                    await self._restore_turns_ui(turns_adapter)
                    return

                if resolved_bookmark_id_msgs_str not in state.values:
                    # If no messages to restore, display the `__init__(messages=)` messages
                    await self._append_init_messages(transaction)
                    return

                msgs: list[Any] = state.values[resolved_bookmark_id_msgs_str]
                if not isinstance(msgs, list):
                    raise ValueError(
                        f"Bookmark value with id (`{resolved_bookmark_id_msgs_str}`) must be a list of messages."
                    )

                for message_dict in msgs:
                    await self._restore_bookmark_message(message_dict)

        @root_session.bookmark.on_restore
        async def _on_restore_greeting(state: RestoreState):
            if resolved_greeting_key not in state.values:
                return
            g = state.values[resolved_greeting_key]
            if isinstance(g, dict) and isinstance(g.get("content"), str):
                await self.set_greeting(g["content"])

        def _cancel_bookmarking():
            if cancel_on_bookmarked is not None:
                cancel_on_bookmarked()
            if cancel_response_settlement is not None:
                cancel_response_settlement()
            _on_bookmark_client()
            _on_bookmark_ui()
            _on_bookmark_greeting()
            _on_restore_client()
            _on_restore_ui()
            _on_restore_greeting()

        # Store the callbacks to be able to destroy them later
        self._cancel_bookmarking_callbacks = _cancel_bookmarking

        return BookmarkCancelCallback(_cancel_bookmarking)


class ChatExpress(Chat):
    def ui(
        self,
        *,
        greeting: Optional[Union[str, HTML, Tag, TagList, ChatGreeting]] = None,
        placeholder: str = "Enter a message...",
        drawer: bool | ChatDrawer = True,
        footer: Optional[TagChild] = None,
        toolbar_input: Optional[TagChild] = None,
        show_history: bool = True,
        history: bool = True,
        show_thinking_after_s: float = 0,
        width: "CssUnit" = "min(clamp(680px, 50vw, 760px), 100%)",
        height: "CssUnit" = "auto",
        fill: bool = True,
        icon_assistant: HTML | Tag | TagList | bool | None = None,
        icon_send: HTML | Tag | TagList | bool | None = None,
        enable_cancel: "bool | MISSING_TYPE" = MISSING,
        submit_key: 'Literal["enter", "enter+modifier"]' = "enter",
        allow_attachments: "bool | list[str] | MISSING_TYPE" = MISSING,
        tool_grouping: 'Literal["none", "tool", "all"]' = "tool",
        messages: Optional[
            Iterable[str | TagChild | ChatMessageDict | ChatMessage | Any]
        ] = None,
        **kwargs: TagAttrValue,
    ) -> Tag:
        """
        Create a UI element for this `Chat`.

        Parameters
        ----------
        messages
            Deprecated.
        greeting
            An optional greeting to display at the top of the chat before any conversation
            messages. Can be a markdown string or a :func:`~shinychat.chat_greeting`
            object.
        placeholder
            Placeholder text for the chat input.
        width
            The width of the UI element.
        height
            The height of the UI element.
        fill
            Whether the chat should vertically take available space inside a fillable
            container.
        icon_assistant
            The icon to use for the assistant chat messages. Can be a HTML or a tag in
            the form of :class:`~htmltools.HTML` or :class:`~htmltools.Tag`. `None`
            (the default) or `False` omits the assistant icon entirely. Pass `True`
            to use the built-in robot icon (individual messages can still opt in to
            a different icon via the `icon` argument of `.append_message()`).
        icon_send
            The icon to use for the chat input's ready-state submit button. Can be a
            HTML or a tag in the form of :class:`~htmltools.HTML` or
            :class:`~htmltools.Tag`. If `None` (the default) or `False`, a
            default arrow icon is used. The button provides a filled circular surface
            (state-colored background, white icon); the supplied icon replaces only
            the glyph inside it. See :func:`~shinychat.chat_ui` for the CSS
            variables that control the button's appearance.
        enable_cancel
            Whether to show a stop button during streaming that allows the user to
            cancel the in-progress response. When ``True``, the chat UI shows a stop
            button in place of the send button while streaming. You must observe
            ``input.<id>_cancel`` on the server and call ``ctrl.cancel()`` on a
            chatlas ``StreamController`` to actually stop the stream. Defaults to
            ``True`` when a ``client=`` was provided to :class:`~shinychat.Chat`,
            ``False`` otherwise.
        submit_key
            Controls which key combination submits the chat message:

            - ``"enter"`` (default): Enter submits, Shift+Enter adds a newline.
            - ``"enter+modifier"``: Ctrl+Enter (Cmd+Enter on Mac) submits,
              plain Enter adds a newline.
        allow_attachments
            Controls the file-attachment affordance (an attach button, plus clipboard
            paste and drag-and-drop) in the chat input. Pass ``True`` to accept all
            supported types (PNG, JPEG, GIF, WebP, PDF, and common text/code files
            such as Markdown, plain text, CSV, JSON, and source files), ``False`` to
            disable, or a list of MIME types to restrict what is accepted (each must
            be one of the supported types). Attachments are delivered to your
            ``.on_user_submit()`` handler's second argument as a
            ``list[Attachment]``, where each item exposes ``mime``, ``name``,
            ``size``, and ``data_url`` attributes (and forwarded to a ``client=``
            automatically). When left unset (the default), a chat driven by a
            ``client=`` enables attachments automatically; otherwise it stays
            hidden.

            The maximum combined size of all attachments in a single message is
            controlled globally by the ``SHINYCHAT_MAX_ATTACHMENT_SIZE`` environment
            variable (a raw byte count; defaults to approximately 30 MB). Files that
            would push the total over this cap are rejected in the browser with a notice.

            When bookmarking is enabled, prefer ``bookmark_store="server"``:
            attachment data is saved in the bookmark and can exceed URL length
            limits with ``bookmark_store="url"``.
        toolbar_input
            Optional HTML content displayed directly below the chat input.
            Use :func:`shiny.ui.toolbar` to group toolbar controls.
        footer
            Optional HTML content displayed in a bottom-pinned, full-width chat
            region.
            This can be any HTML content (tags, tag lists, or strings).
            Useful for adding disclaimers, attribution, or other information.
            The footer text is styled slightly smaller and lighter than body text
            by default. Customize with CSS properties ``--shiny-chat-footer-font-size``
            and ``--shiny-chat-footer-color`` on the chat container or footer element.
        tool_grouping
            Controls how tool calls are grouped together in the UI:

            - ``"tool"`` (default): calls to the *same* tool within a
              tool-calling loop are grouped into a single activity row.
              This groups by tool name across the whole loop, not just
              consecutive calls -- e.g. calls to tools ``X``, ``Y``, ``Z``,
              ``X``, ``Y`` (in that order) are grouped into ``X`` (2 calls),
              ``Y`` (2 calls), and ``Z`` (1 call).
            - ``"all"``: every tool call within a tool-calling loop is
              grouped into a single activity row, regardless of tool name.
            - ``"none"``: each tool call is shown in its own activity row.

            Prose or thinking between calls starts a new tool-calling loop, so
            grouping never crosses those transcript boundaries.

            Individual tools can override this via a ``grouping`` tool
            annotation. For chatlas tools, prefer
            ``annotations={"extra": {"grouping": ...}}``: a top-level
            ``grouping`` key is also read, but it isn't part of chatlas'
            ``ToolAnnotations``, so type checkers reject it. Chat-level
            ``"none"`` always disables grouping, even when a tool annotation
            requests ``"tool"`` or ``"all"``.
        drawer
            Whether the artifact panel is available. Pass a
            :class:`~shinychat.types.ChatDrawer` to supply its initial content and
            configuration.
        show_history
            Whether to render the chat's built-in history selector.
        history
            Whether a history-enabled :class:`~shinychat.Chat` server will
            drive this chat. When ``True`` (the default), the message box stays
            locked until the server says history is ready. Use ``False`` when
            you write the chat loop yourself, without conversation history.
            This does not change what a server-side ``Chat(history=False)``
            sends, and ``show_history`` still only controls the history
            selector.
        show_thinking_after_s
            Minimum seconds a contiguous thinking block must run before it is
            displayed. ``0`` (the default) displays thinking immediately;
            positive values hide shorter blocks, and negative values always
            hide thinking. Values must not exceed 60 seconds.
        kwargs
            Additional attributes for the chat container element.
        """

        # Don't resolve a default here: when `enable_cancel` is unset, a
        # `client=` enables the stop button at runtime via `update_cancel`
        # (see `_setup_client`). Forward the tri-state and let the client decide.
        return chat_ui(
            id=self.id,
            greeting=greeting,
            placeholder=placeholder,
            drawer=drawer,
            footer=footer,
            toolbar_input=toolbar_input,
            show_history=show_history,
            history=history,
            show_thinking_after_s=show_thinking_after_s,
            width=width,
            height=height,
            fill=fill,
            icon_assistant=icon_assistant,
            icon_send=icon_send,
            enable_cancel=enable_cancel,
            submit_key=submit_key,
            allow_attachments=allow_attachments,
            tool_grouping=tool_grouping,
            messages=messages,
            **kwargs,
        )

    def enable_bookmarking(
        self,
        client: "ClientWithState | chatlas.Chat[Any, Any]",
        /,
        *,
        bookmark_store: "Optional[BookmarkStore]" = None,
        bookmark_on: Optional[Literal["response"]] = "response",
    ) -> CancelCallback:
        """
        Enable bookmarking for the chat instance.

        This method registers `on_bookmark` and `on_restore` hooks on `session.bookmark`
        (:class:`shiny.bookmark.Bookmark`) to save/restore chat state on both the `Chat`
        and `client=` instances. In order for this method to actually work correctly, a
        `bookmark_store=` must be specified in `shiny.express.app_opts()`.

        Parameters
        ----------
        client
            The chat client instance to use for bookmarking. This can be a Chat model
            provider from [chatlas](https://posit-dev.github.io/chatlas/), or more
            generally, an instance following the `ClientWithState` protocol.
        bookmark_store
            A convenience parameter to set the `shiny.express.app_opts(bookmark_store=)`
            which is required for bookmarking (and `.enable_bookmarking()`). If `None`,
            no value will be set.
        bookmark_on
            The event to trigger the bookmarking on. Supported values include:

            - `"response"` (the default): a bookmark is triggered when the assistant is done responding.
            - `None`: no bookmark is triggered

            When this method triggers a bookmark, it also updates the URL query string to reflect the bookmarked state.

        Raises
        ------
        ValueError
            If the Shiny App does have bookmarking enabled.

        Returns
        -------
        :
            A callback to cancel the bookmarking hooks.
        """

        if bookmark_store is not None:
            from shiny.express import app_opts

            app_opts(bookmark_store=bookmark_store)

        return super().enable_bookmarking(client, bookmark_on=bookmark_on)


def _resolve_icon_attr(
    icon: "HTML | Tag | TagList | bool | str | None",
) -> "str | None":
    """Translate an icon value into its wire attribute.

    ``False`` removes the icon (wire ``""``, which the client reads as "no
    icon"); ``True``/``None`` defer to the default (attribute omitted);
    anything else is stringified HTML.
    """
    if icon is None or icon is True:
        return None
    if icon is False:
        return ""
    return str(icon)


def _resolve_send_icon_attr(
    icon: "HTML | Tag | TagList | bool | None",
) -> "str | None":
    """Translate an ``icon_send`` value into its wire attribute.

    Unlike ``_resolve_icon_attr()``, there's no blank state: ``False`` and
    ``None`` both defer to the default arrow icon (attribute omitted);
    anything else is stringified HTML.
    """
    if icon is True:
        raise ValueError(
            "`icon_send` does not accept `True`. Pass `None` for the "
            "default arrow icon or supply custom icon HTML."
        )
    if icon is None or icon is False:
        return None
    return str(icon)


def _container_style(width: "str | None", height: "str | None") -> "str | None":
    # `width` is emitted as a pseudo-private custom property consumed by
    # `.shiny-chat-wrapper` (as max-width), so the container itself stays
    # full-width and the drawer scrim can span it. Built by hand because
    # htmltools `css()` mangles the leading `--` of a custom property.
    parts: list[str] = []
    if width:
        parts.append(f"--_chat-width:{width}")
    if height:
        parts.append(f"height:{height}")
    return ";".join(parts) if parts else None


def chat_ui(
    id: str,
    *,
    greeting: Optional[Union[str, HTML, Tag, TagList, ChatGreeting]] = None,
    placeholder: str = "Enter a message...",
    drawer: bool | ChatDrawer = True,
    footer: Optional[TagChild] = None,
    toolbar_input: Optional[TagChild] = None,
    show_history: bool = True,
    history: bool = True,
    show_thinking_after_s: float = 0,
    width: "CssUnit" = "min(clamp(680px, 50vw, 760px), 100%)",
    height: "CssUnit" = "auto",
    fill: bool = True,
    icon_assistant: Optional[HTML | Tag | TagList | bool] = None,
    icon_send: Optional[HTML | Tag | TagList | bool] = None,
    enable_cancel: "bool | MISSING_TYPE" = MISSING,
    submit_key: 'Literal["enter", "enter+modifier"]' = "enter",
    allow_attachments: "bool | list[str] | MISSING_TYPE" = MISSING,
    tool_grouping: 'Literal["none", "tool", "all"]' = "tool",
    messages: Optional[
        Iterable[str | TagChild | ChatMessageDict | ChatMessage | Any]
    ] = None,
    **kwargs: TagAttrValue,
) -> Tag:
    """
    UI container for a chat component (Shiny Core).

    This function is for locating a :class:`~shiny.ui.Chat` instance in a Shiny Core
    app. If you are using Shiny Express, use the :method:`~shiny.ui.Chat.ui` method
    instead.

    Parameters
    ----------
    id
        A unique identifier for the chat UI.
    messages
        Deprecated. Non-empty startup messages can't be recorded by the
        conversation-history feature. Use ``greeting`` for a startup message,
        use ``.append_message()`` to replay messages from the server, or set
        ``history=False`` on the server-side :class:`~shinychat.Chat` if
        you're managing conversation state yourself.

        A sequence of messages to display in the chat. A given message can be
        one of the following:

        * A string, which is interpreted as markdown and rendered to HTML on the client.
            * To prevent interpreting as markdown, mark the string as
              :class:`~shiny.ui.HTML`.
        * A UI element (specifically, a :class:`~shiny.ui.TagChild`).
            * This includes :class:`~shiny.ui.TagList`, which takes UI elements
              (including strings) as children. TagList content is treated as
              HTML: strings inside it are literal text (HTML-escaped), not
              markdown. Use :class:`~shiny.ui.HTML` for trusted raw HTML strings.
        * A dictionary with `content` and `role` keys. The `content` key can contain a
          content as described above, and the `role` key can be "assistant" or "user".
        * Advanced: to interleave markdown and UI in one message, construct a
          :class:`~shinychat.types.ChatMessage` with ``parts=[...]`` — an
          ordered list of bare strings (markdown segments) and structured
          block dicts. This segment API is provisional and may change in a
          future release.
        * More generally, any type registered with :func:`shinychat.message_content`.

        **NOTE:** content may include specially formatted **input suggestion** links
        (see :method:`~shiny.ui.Chat.append_message` for more info).
    greeting
        An optional greeting to display at the top of the chat before any conversation
        messages. Can be a markdown string or a :func:`~shinychat.chat_greeting` object.
        For a dynamic or streaming greeting, use :meth:`~shinychat.Chat.set_greeting`
        from the server instead.

        When no greeting is set and the chat is visible with no messages, an input
        named ``{id}_greeting_requested`` fires. Use this input with
        ``@reactive.event(input.{id}_greeting_requested)`` to generate a greeting
        on demand from the server. If no greeting is set, it fires again after
        clearing messages with ``greeting=True``: use
        :meth:`~shinychat.ChatClient.new_chat` with history enabled, or
        :meth:`~shinychat.Chat.clear_messages` without history.
    placeholder
        Placeholder text for the chat input.
    width
        The width of the chat container.
    height
        The height of the chat container.
    fill
        Whether the chat should vertically take available space inside a fillable container.
    icon_assistant
        The icon to use for the assistant chat messages. Can be a HTML or a tag in
        the form of :class:`~htmltools.HTML` or :class:`~htmltools.Tag`. `None`
        (the default) or `False` omits the assistant icon entirely. Pass `True`
        to use the built-in robot icon (individual messages can still opt in to
        a different icon via the `icon` argument of `.append_message()`).
    icon_send
        The icon to use for the chat input's ready-state submit button. Can be a
        HTML or a tag in the form of :class:`~htmltools.HTML` or
        :class:`~htmltools.Tag`. If `None` (the default) or `False`, a default
        arrow icon is used. The button provides a filled circular surface
        (state-colored background, white icon); the supplied icon replaces only
        the glyph inside it.

        The button's appearance is controlled by CSS variables set on the chat
        container or any ancestor:

        * ``--shiny-chat-btn-send-size`` -- button width and height (default ``24px``)
        * ``--shiny-chat-input-icon-size`` -- icon size, shared with the attach button (default ``22px``)
        * ``--shiny-chat-btn-send-bg`` -- button background (default: state color)
        * ``--shiny-chat-btn-send-color`` -- icon color (default: ``#fff``)
        * ``--shiny-chat-btn-send-border`` -- button border (default: ``none``)
        * ``--shiny-chat-btn-send-color-ready`` -- ready/pending state color (default: ``--bs-primary``)
        * ``--shiny-chat-btn-send-color-empty`` -- empty/disabled state color (default: ``--bs-gray-500``)
        * ``--shiny-chat-btn-send-color-cancel`` -- cancel/cancelling state color (default: ``--bs-danger``)

        For example, a ghost (outline) style that fills on hover:

        .. code-block:: css

            :root .shiny-chat-btn-send {
              --shiny-chat-btn-send-bg: transparent;
              --shiny-chat-btn-send-color: var(--_btn-send-state-color);
              --shiny-chat-btn-send-border: 1px solid var(--_btn-send-state-color);
              --shiny-chat-btn-send-color-hover: #fff;
              --shiny-chat-btn-send-bg-hover: var(--_btn-send-state-color);
            }

        (``--_btn-send-state-color`` is an internal variable that resolves on
        the button itself, so ghost-style rules must target the button element
        rather than an ancestor.)
    enable_cancel
        Whether to show a stop button during streaming that allows the user to
        cancel the in-progress response. When ``True``, the chat UI shows a stop
        button in place of the send button while streaming. You must observe
        ``input.<id>_cancel`` on the server and call ``ctrl.cancel()`` on a
        chatlas ``StreamController`` to actually stop the stream. When left
        unset (the default), a chat driven by a ``client=`` enables the stop
        button automatically; otherwise it stays hidden. Passing an explicit
        ``True``/``False`` always wins over that automatic behavior.
    submit_key
        Controls which key combination submits the chat message:

        - ``"enter"`` (default): Enter submits, Shift+Enter adds a newline.
        - ``"enter+modifier"``: Ctrl+Enter (Cmd+Enter on Mac) submits,
          plain Enter adds a newline.
    allow_attachments
        Controls the file-attachment affordance (an attach button, plus clipboard
        paste and drag-and-drop) in the chat input. Pass ``True`` to accept all
        supported types (PNG, JPEG, GIF, WebP, PDF, and common text/code files
        such as Markdown, plain text, CSV, JSON, and source files), ``False`` to
        disable, or a list of MIME types to restrict what is accepted (each must
        be one of the supported types). Attachments are delivered to your
        ``.on_user_submit()`` handler's second argument as a
        ``list[Attachment]``, where each item exposes ``mime``, ``name``,
        ``size``, and ``data_url`` attributes (and forwarded to a ``client=``
        automatically). When left unset (the default), a chat driven by a
        ``client=`` enables attachments automatically; otherwise it stays
        hidden.

        The maximum combined size of all attachments in a single message is
        controlled globally by the ``SHINYCHAT_MAX_ATTACHMENT_SIZE`` environment
        variable (a raw byte count; defaults to approximately 30 MB). Files that
        would push the total over this cap are rejected in the browser with a notice.

        When bookmarking is enabled, prefer ``bookmark_store="server"``:
        attachment data is saved in the bookmark and can exceed URL length
        limits with ``bookmark_store="url"``.
    toolbar_input
        Optional HTML content displayed directly below the chat input. Use
        :func:`shiny.ui.toolbar` to group toolbar controls.
    footer
        Optional HTML content displayed in a bottom-pinned, full-width chat
        region.
        This can be any HTML content (tags, tag lists, or strings).
        Useful for adding disclaimers, attribution, or other information.
        The footer text is styled slightly smaller and lighter than body text
        by default. Customize with CSS properties ``--shiny-chat-footer-font-size``
        and ``--shiny-chat-footer-color`` on the chat container or footer element.
    tool_grouping
        Controls how tool calls are grouped together in the UI:

        - ``"tool"`` (default): calls to the *same* tool within a tool-calling
          loop are grouped into a single activity row.
          This groups by tool name across the whole loop, not just
          consecutive calls -- e.g. calls to tools ``X``, ``Y``, ``Z``, ``X``,
          ``Y`` (in that order) are grouped into ``X`` (2 calls), ``Y``
          (2 calls), and ``Z`` (1 call).
        - ``"all"``: every tool call within a tool-calling loop is
          grouped into a single activity row, regardless of tool name.
        - ``"none"``: each tool call is shown in its own activity row.

        Prose or thinking between calls starts a new tool-calling loop, so
        grouping never crosses those transcript boundaries.

        Individual tools can override this via a ``grouping`` tool annotation.
        For chatlas tools, prefer ``annotations={"extra": {"grouping": ...}}``:
        a top-level ``grouping`` key is also read, but it isn't part of
        chatlas' ``ToolAnnotations``, so type checkers reject it. Chat-level
        ``"none"`` always disables grouping, even when a tool annotation
        requests ``"tool"`` or ``"all"``.
    drawer
        Whether the artifact panel is available. Pass a
        :class:`~shinychat.types.ChatDrawer` to supply its initial content and
        configuration.
    show_history
        Whether to render the chat's built-in history selector.
    history
        Whether a history-enabled :class:`~shinychat.Chat` server will drive
        this chat. When ``True`` (the default), the message box stays locked
        until the server says history is ready. Use ``False`` when you write
        the chat loop yourself, without conversation history. This does not
        change what a server-side ``Chat(history=False)`` sends, and
        ``show_history`` still only controls the history selector.
    show_thinking_after_s
        Minimum seconds a contiguous thinking block must run before it is
        displayed. ``0`` (the default) displays thinking immediately. A
        positive value delays display until the block reaches that duration;
        shorter blocks remain hidden. A negative value always hides thinking.
        Values must not exceed 60 seconds.

        The duration is measured in the browser while a response streams.
        Preloaded or restored thinking has no measured duration, so it is
        displayed only when this value is ``0``.
    kwargs
        Additional attributes for the chat container element.
    """
    from shiny._deprecated import warn_deprecated
    from shiny.module import resolve_id
    from shiny.ui.css import as_css_unit
    from shiny.ui.fill import as_fill_item, as_fillable_container

    if messages:
        warn_deprecated(
            "`chat_ui(messages=...)` is deprecated. Startup messages can't "
            "be recorded by the conversation-history feature. Use "
            "`greeting=` for a startup message, `Chat.append_message()` to replay "
            "messages from the server, or set `history=False` on "
            "the server-side `Chat` if you're managing conversation state "
            "yourself."
        )

    id = resolve_id(id)

    # The client silently falls back to "tool" for an unrecognized value, so
    # catch typos here instead of shipping the wrong grouping mode. (Also
    # covers `ChatExpress.ui()`, which delegates here.)
    if tool_grouping not in ("none", "tool", "all"):
        raise ValueError(
            '`tool_grouping` must be one of "none", "tool", or "all", '
            f"not {tool_grouping!r}."
        )
    if (
        isinstance(show_thinking_after_s, bool)
        or not isinstance(show_thinking_after_s, (int, float))
        or not math.isfinite(show_thinking_after_s)
    ):
        raise TypeError(
            "`show_thinking_after_s` must be a finite number of seconds, "
            f"not {show_thinking_after_s!r}."
        )
    if show_thinking_after_s > 60:
        raise ValueError(
            "`show_thinking_after_s` must not exceed 60 seconds, "
            f"not {show_thinking_after_s!r}."
        )

    if not isinstance(drawer, (bool, ChatDrawer)):
        raise TypeError(
            "`drawer` must be a bool or a shinychat `ChatDrawer`, "
            f"not {type(drawer).__name__}."
        )
    if not isinstance(show_history, bool):
        raise TypeError(
            f"`show_history` must be a bool, not {type(show_history).__name__}."
        )
    if not isinstance(history, bool):
        raise TypeError(
            f"`history` must be a bool, not {type(history).__name__}."
        )

    # `None` (the default) means no assistant icon; `True` opts back into the
    # built-in robot icon (see `_resolve_icon_attr()`).
    if icon_assistant is None:
        icon_assistant = False

    icon_attr = _resolve_icon_attr(icon_assistant)
    icon_send_attr = _resolve_send_icon_attr(icon_send)

    icon_deps = None
    if isinstance(icon_assistant, (Tag, TagList)):
        icon_deps = icon_assistant.get_dependencies()

    icon_send_deps = None
    if isinstance(icon_send, (Tag, TagList)):
        icon_send_deps = icon_send.get_dependencies()

    message_tags: list[Tag] = []
    initial_messages_attr: Optional[str] = None
    initial_message_deps: list[HTMLDependency] = []
    if messages is None:
        messages = []
    normalized_messages = [normalize_message(x) for x in messages]
    if any(msg.blocks for msg in normalized_messages):
        # Block-carrying messages can't use static <shiny-chat-message> tags;
        # embed the whole list as JSON in `data-initial-messages` so the
        # client replays it through the same path as server-sent messages.
        # Html deps attach to the container tag below, not the JSON.
        initial_entries: list[dict[str, Any]] = []
        for msg in normalized_messages:
            entry, deps = initial_message_payload(msg)
            # The assistant-icon default must not leak onto user messages.
            if msg.role != "user" and icon_attr is not None:
                entry["icon"] = icon_attr
            initial_entries.append(entry)
            initial_message_deps.extend(deps)
        initial_messages_attr = json.dumps(initial_entries)
    else:
        for msg in normalized_messages:
            message_tags.append(
                Tag(
                    "shiny-chat-message",
                    *msg.html_deps,
                    content=msg.content,
                    icon=icon_attr if msg.role != "user" else None,
                    data_role=msg.role,
                    content_type=msg.content_type,
                )
            )

    toolbar_tag = None
    if toolbar_input is not None:
        toolbar_tag = Tag("shiny-chat-input-toolbar", toolbar_input)

    footer_tag = None
    if footer is not None:
        footer_tag = Tag("shiny-chat-footer", footer)

    drawer_config: ChatDrawer | None
    if isinstance(drawer, ChatDrawer):
        drawer_config = drawer
    elif drawer:
        drawer_config = chat_drawer(open=False)
    else:
        drawer_config = None
    drawer_tag = (
        render_chat_drawer(drawer_config) if drawer_config is not None else None
    )

    # Tri-state attribute: omitted = "no explicit preference" (lets a `client=`
    # auto-enable the stop button at runtime), "true"/"false" = explicit choice
    # that the client honors over any `update_cancel` message.
    enable_cancel_attr: Optional[str] = (
        None
        if isinstance(enable_cancel, MISSING_TYPE)
        else ("true" if enable_cancel else "false")
    )

    # allow_attachments resolves to two attributes: the tri-state
    # `allow-attachments` gate (omitted defers to `client=` via `update_upload`)
    # and an optional `attachment-accept` CSV restricting accepted MIME types.
    allow_attachments_attr, attachment_accept_attr = resolve_attachment_attrs(
        allow_attachments
    )
    max_attachment_size_attr = str(resolve_max_attachment_size())
    aside_favicon_attr = None if resolve_aside_favicon() else "false"

    greeting_attr: Optional[str] = None
    greeting_deps: list[HTMLDependency] = []
    if greeting is not None:
        if not isinstance(greeting, ChatGreeting):
            greeting = chat_greeting(greeting)

        if hasattr(greeting.content, "__aiter__"):
            raise ValueError(
                "An async iterator is not valid as a static `greeting` in `chat_ui()`. "
                "Use `await chat.set_greeting()` from the server to stream a greeting."
            )

        greeting_payload: dict[str, object] = {
            "content": greeting.content,
            "content_type": greeting.content_type,
            "options": {"persistent": greeting.persistent},
        }
        greeting_attr = json.dumps(greeting_payload)
        greeting_deps = greeting.html_deps

    res = Tag(
        "shiny-chat-container",
        *greeting_deps,
        *initial_message_deps,
        Tag("shiny-chat-messages", *message_tags),
        Tag(
            "shiny-chat-input",
            id=f"{id}_user_input",
            placeholder=placeholder,
        ),
        toolbar_tag,
        footer_tag,
        drawer_tag,
        shinychat_dependency(),
        icon_deps,
        icon_send_deps,
        {"style": _container_style(as_css_unit(width), as_css_unit(height))},
        id=id,
        placeholder=placeholder,
        fill=fill,
        greeting=greeting_attr,
        data_initial_messages=initial_messages_attr,
        aside_favicon=aside_favicon_attr,
        enable_cancel=enable_cancel_attr,
        allow_attachments=allow_attachments_attr,
        attachment_accept=attachment_accept_attr,
        max_attachment_size=max_attachment_size_attr,
        # Boolean presence marks this chat as history-owned: the browser holds
        # a submission in the composer until the server accepts or rejects it.
        data_shinychat_history=(True if history else None),
        # Also include icon on the parent so that when messages are dynamically added,
        # we know the default icon has changed
        icon_assistant=icon_attr,
        icon_send=icon_send_attr,
        submit_key=submit_key if submit_key != "enter" else None,
        tool_grouping=tool_grouping if tool_grouping != "tool" else None,
        show_thinking_after_s=(
            str(show_thinking_after_s) if show_thinking_after_s != 0 else None
        ),
        show_history="false" if not show_history else None,
        **kwargs,
    )

    if fill:
        res = as_fillable_container(as_fill_item(res))

    return res


ASIDE_FAVICON_ENV_VAR = "SHINYCHAT_ASIDE_FAVICON"


def resolve_aside_favicon() -> bool:
    value = os.environ.get(ASIDE_FAVICON_ENV_VAR, "true").lower()
    if value == "true":
        return True
    if value == "false":
        return False
    raise ValueError(
        f'{ASIDE_FAVICON_ENV_VAR} must be "true" or "false", got {value!r}.'
    )


class MessageStream:
    """
    An object to yield from a `.message_stream_context()` context manager.
    """

    def __init__(self, chat: Chat, stream_id: str | None):
        self._chat = chat
        self._stream_id = stream_id

    async def replace(self, message_chunk: Any):
        """
        Replace the content of the stream with new content.

        Parameters
        -----------
        message_chunk
            The new content to replace the current content.
        """
        stream_id = self._stream_id
        if stream_id is None:
            return
        await self._chat._append_message_chunk(
            message_chunk,
            operation="replace",
            stream_id=stream_id,
        )

    async def append(self, message_chunk: Any):
        """
        Append a message chunk to the stream.

        Parameters
        -----------
        message_chunk
            A message chunk to append to this stream
        """
        stream_id = self._stream_id
        if stream_id is None:
            return
        await self._chat._append_message_chunk(
            message_chunk,
            stream_id=stream_id,
        )


CHAT_INSTANCES: WeakValueDictionary[str, Chat] = WeakValueDictionary()
