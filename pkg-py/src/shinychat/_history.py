from __future__ import annotations

import asyncio
import dataclasses
import warnings
from typing import (
    TYPE_CHECKING,
    Any,
    Awaitable,
    Callable,
    Literal,
    NamedTuple,
    cast,
)

from ._history_bookmark import delete_bookmark_state, extract_state_id
from ._history_client import as_turns_adapter
from ._history_controller import (
    HistoryController,
    _restore_failure_was_notified,
    _ResubmitRejected,
)
from ._history_store import (
    ConversationPartition,
    ConversationStore,
    resolve_store,
)
from ._history_title import TitleFn

# NB: shiny is imported lazily inside methods throughout this module; a
# top-level import would be circular (shiny.ui._chat imports shinychat).
from ._history_types import ConversationRecordV2, HistoryReady

if TYPE_CHECKING:
    from htmltools import HTML, Tag, TagList
    from shiny.module import ResolvedId
    from shiny.reactive._reactives import Effect_

    from ._chat import Chat
    from ._chat_types import ChatGreeting


@dataclasses.dataclass(frozen=True)
class HistoryInputIds:
    """All Shiny input IDs owned by the history feature for a given chat."""

    browser_token: ResolvedId
    current_id: ResolvedId
    url_id: ResolvedId
    select: ResolvedId
    new: ResolvedId
    rename: ResolvedId
    delete: ResolvedId
    message_edit: ResolvedId
    message_navigate: ResolvedId
    message_resubmit: ResolvedId

    @classmethod
    def for_chat(cls, chat_id: ResolvedId) -> HistoryInputIds:
        from shiny.module import ResolvedId as RID

        return cls(
            browser_token=RID(f"{chat_id}_history_browser_token"),
            current_id=RID(f"{chat_id}_history_current_id"),
            url_id=RID(f"{chat_id}_history_url_id"),
            select=RID(f"{chat_id}_history_select"),
            new=RID(f"{chat_id}_history_new"),
            rename=RID(f"{chat_id}_history_rename"),
            delete=RID(f"{chat_id}_history_delete"),
            message_edit=RID(f"{chat_id}_message_edit"),
            message_navigate=RID(f"{chat_id}_message_navigate"),
            message_resubmit=RID(f"{chat_id}_message_resubmit"),
        )

    def all_ids(self) -> list[ResolvedId]:
        return [getattr(self, f.name) for f in dataclasses.fields(self)]


class HistoryOptions:
    """
    Configuration for :class:`~shinychat.Chat` conversation history.

    Pass an instance to ``Chat(history=...)``.

    Parameters
    ----------
    restore_mode
        How a previous conversation is reloaded when the page opens.
        ``"browser"`` (the default) stores the active conversation ID in
        localStorage so it survives page reloads without changing the URL.
        ``"url"`` keeps the active conversation ID as a plain
        ``?shinychat_conversation_id=<id>`` query parameter so users can
        bookmark or share a link to a specific conversation; no Shiny server
        bookmarking is required.
        ``"none"`` disables automatic restore entirely.
        ``"bookmark"`` participates in Shiny server bookmarking: after every
        LLM response — and again after browsing to a sibling branch — a
        fresh server bookmark is minted and the address bar updates to
        ``?_state_id_=...``. The address bar keeps pointing at a state id
        only while it was minted for the conversation's current selection;
        anything else (a conversation without one, one minted for another
        branch, or a failed bookmark save) clears the query instead.
        Requires ``bookmark_store="server"`` in the Shiny app. On
        in-session conversation switches, the switch happens in place (no
        page reload) and the address bar soft-updates to the target
        conversation's ``?_state_id_=...`` URL when it was minted for the
        restored selection. Use this mode when the app uses Shiny
        bookmarks to capture full input state alongside the chat.

        The ``values`` dict captured by ``@chat.history.on_save`` callbacks
        is recorded per exchange (the conversation's starting values are
        recorded on its initial checkpoint) and restored by
        ``@chat.history.on_restore`` in every restore mode, including ``"bookmark"``: the callbacks
        receive the values recorded at the selected position, after the
        target conversation becomes active. ``on_restore`` also runs when
        browsing to a sibling or another position and before an edit,
        retry, or regenerate starts replacement work from the retained parent, so each position
        shows its own saved values. Raw Shiny input values (sliders, text
        boxes, etc.) are not synced automatically; use ``on_restore`` to
        update them.
    store
        Where conversations are persisted. ``"auto"`` (the default) picks
        ``FileConversationStore`` in most environments and defers to the
        platform on Posit Connect. ``"memory"`` keeps conversations in
        process only (useful for testing). ``"file"`` always uses the file
        system. Pass a fully-constructed ``ConversationStore`` instance for
        custom back-ends.
    scope
        Storage namespace for conversations. A string or a callable that
        returns a string. When ``None`` (the default) the authenticated
        ``session.user`` is used; for unauthenticated sessions a
        per-browser localStorage token is used instead.

        Pass a shared string to allow multiple users to share history —
        for example ``session.groups[0]`` to scope by group, or a
        constant like ``"global"`` to share across all users.
    title
        Controls how a new conversation is named. ``"auto"`` (the default)
        generates a title from the first exchange using the LLM. Pass a
        ``TitleFn`` callable to use custom logic instead. Pass ``None`` to
        skip LLM titling entirely — the conversation keeps its initial
        timestamp-based name.
    """

    def __init__(
        self,
        restore_mode: "Literal['browser', 'url', 'none', 'bookmark']" = "browser",
        store: "ConversationStore | Literal['auto', 'memory', 'file']" = "auto",
        scope: "str | Callable[..., str] | None" = None,
        title: "TitleFn | Literal['auto'] | None" = "auto",
        max_store_mb: float | None = 100.0,
    ) -> None:
        self.restore_mode: "Literal['browser', 'url', 'none', 'bookmark']" = (
            restore_mode
        )
        self.store: "ConversationStore | Literal['auto', 'memory', 'file']" = (
            store
        )
        self.scope: "str | Callable[..., str] | None" = scope
        self.title: "TitleFn | Literal['auto'] | None" = title
        self.max_store_mb: float | None = max_store_mb


def _history_transition_request_id(value: Any) -> str | None:
    if not isinstance(value, dict):
        return None
    request_id = value.get("requestId")
    return request_id if isinstance(request_id, str) else None


async def _complete_history_transition(chat: "Chat", request_id: str) -> None:
    try:
        await chat._send_action(
            {
                "type": "history_transition_complete",
                "requestId": request_id,
            }
        )
    except (asyncio.CancelledError, Exception):
        # Completion is advisory and must not alter the transition outcome.
        pass


async def do_bookmark_with_cleanup(
    bookmark: Any, on_bookmarked: Callable[[str], Awaitable[None]]
) -> None:
    cancel = bookmark.on_bookmarked(on_bookmarked)
    try:
        await bookmark.do_bookmark()
    finally:
        cancel()


class _ParsedBookmarkPointer(NamedTuple):
    """Outcome of parsing bookmark values for a conversation pointer."""

    pointer: tuple[str, str | None] | None
    invalid: bool


def _parse_bookmark_pointer(
    values: dict[str, Any], stamp_key: str, legacy_key: str
) -> _ParsedBookmarkPointer:
    """Extract the conversation pointer from bookmark values.

    A v2 stamp is a ``{conversation_id, node_id}`` dict under ``stamp_key``;
    when it is absent, fall back to the legacy v1 conversation stamp under
    ``legacy_key`` (its pointer carries no node, resolved by the caller).
    A present-but-malformed value of either kind marks the outcome invalid
    instead of silently falling back.
    """
    raw_pointer = values.get(stamp_key)
    if raw_pointer is not None:
        if (
            isinstance(raw_pointer, dict)
            and set(raw_pointer) == {"conversation_id", "node_id"}
            and isinstance(raw_pointer["conversation_id"], str)
            and raw_pointer["conversation_id"]
            and isinstance(raw_pointer["node_id"], str)
            and raw_pointer["node_id"]
        ):
            return _ParsedBookmarkPointer(
                (raw_pointer["conversation_id"], raw_pointer["node_id"]),
                False,
            )
        return _ParsedBookmarkPointer(None, True)
    # A bookmark written by a v1 server carries only the legacy
    # conversation stamp. Fall back to it and open that conversation at
    # its active leaf. The v2 pointer above keeps precedence when both
    # keys exist; a present-but-invalid v2 pointer still fails loudly
    # rather than silently falling back.
    legacy_id = values.get(legacy_key)
    if legacy_id is not None:
        if isinstance(legacy_id, str) and legacy_id:
            return _ParsedBookmarkPointer((legacy_id, None), False)
        return _ParsedBookmarkPointer(None, True)
    return _ParsedBookmarkPointer(None, False)


@dataclasses.dataclass(frozen=True)
class _RestoreModeHooks:
    """The controller callback slots one restore mode wires up.

    ``HistoryController`` owns the slots; a restore mode's factory fills
    in the ones it needs, and ``apply`` installs them on the controller.
    """

    # Called with the new conversation id (or None) after any switch that
    # changes the active conversation.
    on_active_id_change: Callable[[str | None], Awaitable[None]] | None = None
    # Fired after every save with the v2 record the exchange recorder
    # owns; bookmark mode uses it to mint a fresh server bookmark.
    on_response_saved: (
        Callable[[ConversationRecordV2], Awaitable[None]] | None
    ) = None
    # Fired only after a v2 in-place switch_to restore succeeds; a failed
    # or blocked switch never fires it, so the URL keeps matching the
    # still-active conversation. Bookmark mode uses it to point the URL at
    # the restored conversation's bookmark state id without a reload (a
    # soft replaceState, the same mechanism the post-response-save mint
    # uses) — but only when that state id was minted for the restored
    # selection; otherwise it clears any stale query.
    on_switch_restored: (
        Callable[[ConversationRecordV2], Awaitable[None]] | None
    ) = None
    # Fired after sibling navigation applies and persists the new leaf.
    # Bookmark mode re-mints the bookmark for the navigated selection and
    # clears the address-bar query when the mint does not publish, so a
    # reload keeps the chosen branch. Never fails the navigation.
    on_navigated: Callable[[ConversationRecordV2], Awaitable[None]] | None = (
        None
    )
    # Fired by restore-failure cleanup INSTEAD of on_active_id_change(None)
    # when the mode's None-navigation is destructive. Bookmark mode clears
    # the stale ``?_state_id_=`` query with a soft navigation here; its
    # on_active_id_change(None) hard reload stays reserved for the
    # intentional New chat transition.
    on_failed_restore_cleared: Callable[[], Awaitable[None]] | None = None
    # Fired before a conversation is removed from the store.
    on_evict: Callable[[str], Awaitable[None]] | None = None

    def apply(self, controller: HistoryController) -> None:
        controller.on_active_id_change = self.on_active_id_change
        controller.on_response_saved = self.on_response_saved
        controller.on_switch_restored = self.on_switch_restored
        controller.on_navigated = self.on_navigated
        controller.on_failed_restore_cleared = self.on_failed_restore_cleared
        controller.on_evict = self.on_evict


def _url_restore_hooks(controller: HistoryController) -> _RestoreModeHooks:
    """url mode's slots: every switch that changes the active conversation
    rewrites the ``?shinychat_conversation_id=`` query parameter to match."""

    async def _update_url(conv_id: str | None) -> None:
        url = (
            f"?shinychat_conversation_id={conv_id}"
            if conv_id is not None
            else None
        )
        await controller.send_navigate(url, conv_id)

    return _RestoreModeHooks(on_active_id_change=_update_url)


def _bookmark_restore_hooks(
    controller: HistoryController, bookmark: Any
) -> _RestoreModeHooks:
    """bookmark mode's slots: after every save a fresh server bookmark is
    minted and the address bar updates to its ``?_state_id_=...`` URL; an
    in-session switch soft-updates the address bar to the restored
    conversation's bookmark state id without a reload — but only when that
    state id was minted for the restored selection (a target with none, or
    one minted for another node, gets url=None, clearing any stale query);
    sibling navigation re-mints for the new selection and clears the query
    when the mint does not publish and the selection is still the leaf the
    mint was for (a mint that loses a race to a newer navigation leaves the
    address bar to that navigation's own hook)."""

    async def _mint(record: ConversationRecordV2) -> bool:
        """Mint a fresh server bookmark for ``record``'s live pointer.

        Returns whether the mint published a new ``?_state_id_=`` URL to
        the address bar; callers that must keep the URL truthful on a
        silent mint clear the query instead.
        """
        recorder = controller._exchange_recorder
        pointer = await recorder.bookmark_pointer(
            cast(ConversationRecordV2, record)
        )
        if pointer is None:
            return False
        conversation_id, node_id = pointer
        published = False

        async def _on_bookmarked(url: str) -> None:
            nonlocal published
            new_state_id = extract_state_id(url)
            if new_state_id is None:
                return
            try:
                (
                    current,
                    cleanup_state_id,
                ) = await recorder.settle_bookmark_state_id(
                    conversation_id, node_id, new_state_id
                )
            except BaseException:
                await delete_bookmark_state(new_state_id)
                raise
            if cleanup_state_id is not None:
                await delete_bookmark_state(cleanup_state_id)
            if current:
                published = True
                await controller.send_navigate(
                    f"?_state_id_={new_state_id}", conversation_id
                )

        await do_bookmark_with_cleanup(bookmark, _on_bookmarked)
        return published

    async def _on_response_saved(record: ConversationRecordV2) -> None:
        await _mint(record)

    # Uses replaceState, never pushState (pushState would mutate
    # server-side clientdata mid-session).
    async def _on_switch_restored(record: ConversationRecordV2) -> None:
        # The live post-restore record decides: publish the stored state id
        # only when it was minted for the restored selection (a state id
        # with no recorded node is unknown). Anything else clears any
        # stale ``?_state_id_`` query rather than point at a node the user
        # did not choose.
        recorder = controller._exchange_recorder
        live_leaf = (
            recorder.record.active_leaf if recorder.record is not None else None
        )
        state_id = record.bookmark_state_id
        node_id = record.bookmark_node_id
        url = (
            f"?_state_id_={state_id}"
            if (
                state_id is not None
                and node_id is not None
                and live_leaf is not None
                and node_id == live_leaf
            )
            else None
        )
        await controller.send_navigate(url, record.id)

    async def _on_navigated(record: ConversationRecordV2) -> None:
        # Keep the address bar truthful after navigation moved the active
        # leaf: re-mint for the new selection and, when that does not
        # publish, clear the query rather than leave a pointer at the old
        # node. An isolated or read-only view has no pointer: leave the
        # URL exactly as it is. A failing mint (its settle rolls the
        # record back to the outgoing leaf's state id) publishes nothing,
        # so the query is cleared here too — like R's mint, which catches
        # the failure and reports it as a warning. The hook itself never
        # fails the already-committed navigation.
        recorder = controller._exchange_recorder
        pointer = await recorder.bookmark_pointer(record)
        # An isolated (interrupted-viewer) session has no bookmark pointer:
        # the settle would refuse the write, so leave the URL unchanged
        # rather than clear it.
        if pointer is None or recorder.source_isolated:
            return
        _conversation_id, minted_leaf = pointer
        try:
            published = await _mint(record)
        except Exception as exc:
            warnings.warn(
                "Could not bookmark the conversation after navigation: "
                f"{exc}",
                stacklevel=1,
            )
            published = False
        if published:
            return
        # Keep the address bar truthful only when it is still wrong. A
        # sibling navigation can start while this hook's mint is in flight
        # (handle_navigate runs hooks after releasing input); if its mint
        # already published a pointer for the newer selection, clearing here
        # would erase it. A failed settle rolls back to the minted leaf, so
        # the leaf still matches and the query is cleared as before.
        live = recorder.record
        if (
            live is not None
            and live.id == record.id
            and live.active_leaf == minted_leaf
        ):
            await controller.send_navigate(None, record.id)

    async def _on_evict(conv_id: str) -> None:
        if controller.partition is None:
            rec = None
        else:
            rec = await controller._get_record(controller.partition, conv_id)
        state_id = rec.bookmark_state_id if rec is not None else None
        if state_id is not None:
            await delete_bookmark_state(state_id)

    async def _update_url_bookmark(conv_id: str | None) -> None:
        if conv_id is None:
            await controller.send_navigate(None, None, reload=True)

    async def _on_failed_restore_cleared() -> None:
        # A failed restore recovered to a fresh draft in place; only the
        # stale ``?_state_id_=`` query needs clearing. A hard reload here
        # (the intentional New chat behavior above) would discard the
        # recovered draft and the failure toast.
        await controller.send_navigate(None, None)

    return _RestoreModeHooks(
        on_active_id_change=_update_url_bookmark,
        on_response_saved=_on_response_saved,
        on_switch_restored=_on_switch_restored,
        on_navigated=_on_navigated,
        on_failed_restore_cleared=_on_failed_restore_cleared,
        on_evict=_on_evict,
    )


class ChatHistory:
    """Namespace for chat history configuration and lifecycle on a `Chat` instance."""

    def __init__(
        self, chat: "Chat", config: HistoryOptions | None = None
    ) -> None:
        self._chat = chat
        self._started: bool = False
        self._controller: HistoryController | None = None
        self._save_callbacks: "list[Callable[[dict[str, Any]], None]]" = []
        self._restore_callbacks: "list[Callable[[dict[str, Any]], None]]" = []
        self._ready_callbacks: "list[Callable[[HistoryReady], Any]]" = []
        self._effects: "list[Effect_]" = []
        self._session_end_cancel: "Callable[[], None] | None" = None
        self._on_session_end: "Callable[[], None] | None" = None
        cfg = config if config is not None else HistoryOptions()
        self._store: "ConversationStore | Literal['auto', 'memory', 'file']" = (
            cfg.store
        )
        self._scope: "str | Callable[..., str] | None" = cfg.scope
        self._title: "TitleFn | Literal['auto'] | None" = cfg.title
        self._restore_mode: "Literal['browser', 'url', 'none', 'bookmark']" = (
            cfg.restore_mode
        )
        self._max_store_mb: float | None = cfg.max_store_mb
        self._initial_history_initialized = False

    def enable(self) -> None:
        """Enable chat history for the current session. No-op if already started."""
        if not self._started:
            self._start()

    def _history_action_admitted(self) -> bool:
        controller = self._controller
        return controller is None or self._initial_history_initialized

    def _append_awaits_response(self, exchange_id: str | None) -> bool:
        """Whether a just-committed assistant append left its exchange pending.

        Such an append is programmatic UI ahead of the real response, which
        remains the only settler of the exchange.
        """
        controller = self._controller
        return controller is not None and (
            controller._exchange_recorder.exchange_is_pending(exchange_id)
        )

    async def _conclude_handler_exchange(
        self, exchange_id: str | None, *, failed: bool = False
    ) -> bool:
        """Settle a handler's exchange that finished with no producer."""
        controller = self._controller
        if controller is None:
            return False
        return await controller._exchange_recorder.conclude_without_producer(
            exchange_id, failed=failed
        )

    def _history_submission_admitted(self) -> bool:
        controller = self._controller
        return self._history_action_admitted() and (
            controller is None
            or controller._exchange_recorder.continuation_allowed
        )

    async def _flush_pending(self) -> None:
        """Save model-only changes at a coherent position before cleanup."""
        if self._controller is not None:
            await self._controller._exchange_recorder.flush_pending()

    def _teardown(self) -> None:
        """
        Release session-level registrations when the owning `Chat` is destroyed
        or replaced by a same-id reconstruction.

        Destroys the history input effects — which otherwise keep answering the
        shared input ids and retain the old controller for the rest of the
        session — unregisters the session-end callback, and releases pending
        work. Actual session end captures coherent model-only changes before
        this cleanup; unfinished streams have no intermediate checkpoint.
        No-op if history never started; safe to call more than once.
        """
        for effect in self._effects:
            effect.destroy()
        self._effects.clear()
        cancel = self._session_end_cancel
        self._session_end_cancel = None
        if cancel is not None:
            cancel()
        on_end = self._on_session_end
        if on_end is not None:
            on_end()
        self._on_session_end = None

    def conversation_id(self) -> str | None:
        """
        Reactive read of the active conversation ID.

        Returns ``None`` when history is disabled (or hasn't started for this
        session) or the active conversation is an empty draft; otherwise the
        ID allocated at the first user submission, which the saved
        conversation record carries. The ID is stable across client swaps
        (``chat.client.set()``) and is retained when a response fails or is
        cancelled, so a retry keeps the same identity.

        Like any reactive read, this must be called inside a reactive context
        (e.g. a ``@reactive.effect`` or ``@render.*`` function); non-reactive
        callers must wrap it in ``shiny.reactive.isolate()``.
        """
        controller = self._controller
        if controller is None:
            return None
        return controller.conversation_id()

    def title(self) -> str | None:
        """
        Reactive read of the active conversation's title.

        Returns ``None`` when history is disabled (or hasn't started for
        this session) or the active conversation hasn't been saved yet
        (an empty chat or an identified-but-unsaved draft). Once the
        conversation is first saved — which happens when the first user
        message is admitted, before the response finishes — it is the
        fallback title derived from that message, even with
        ``HistoryOptions(title=None)``; it then updates when the active
        conversation is renamed or automatically retitled, and follows
        restores and conversation switches. It is ``None`` again after a
        new chat or after deleting the active conversation. The title is
        stable across client swaps (``chat.client.set()``).

        Like any reactive read, this must be called inside a reactive
        context (e.g. a ``@reactive.effect`` or ``@render.*`` function);
        non-reactive callers must wrap it in ``shiny.reactive.isolate()``.
        """
        controller = self._controller
        if controller is None:
            return None
        return controller.title()

    async def save(self) -> bool:
        """
        Persist the active conversation.

        At a checkpoint with no children, save captures the current model
        and app state. At a checkpoint with children, it persists the
        conversation with its recorded state unchanged. The ``on_save``
        callbacks still run, but their values are discarded without being
        serialized.

        Returns ``False`` if the active position cannot be saved, such as
        before history has started or while its response is pending.
        Callback, storage, and bookmark errors propagate to the caller.
        """
        controller = self._controller
        if controller is None:
            return False
        return await controller.save()

    def on_save(
        self, fn: "Callable[[dict[str, Any]], None]"
    ) -> "Callable[[dict[str, Any]], None]":
        """
        Decorator. Register a callback that records app state at conversation checkpoints.

        The callback receives a mutable ``values`` dict; write any app
        state for the exchange you want to persist into it::

            @chat.history.on_save
            def _(values):
                values["selected_tab"] = current_tab()

        When the first input is accepted from a checkpoint, history captures
        the starting app values and model state together. It writes them to
        that checkpoint if it has no children, or to the new exchange
        otherwise. Later accepted inputs, including edits, retries, and
        regenerations, capture values on the new exchange. Eligible responses
        capture values after reactive settlement, including cancelled and
        failed responses. An explicit ``await chat.history.save()`` also
        runs these callbacks at a checkpoint, but discards their values
        when that checkpoint has children.

        Browsing, switching or loading conversations, starting a new chat,
        and renaming never capture values. Successful captures store only
        changes from the inherited values along the branch. An empty dict
        explicitly clears a previously saved object.
        Values use Pydantic's JSON encoding: dates and UUIDs become strings,
        and tuples and sets become arrays. Serializer-supported keys become
        strings (for example, ``1`` becomes ``"1"`` and ``None`` becomes
        ``"None"``); restore returns that JSON representation. When keys
        normalize to the same string, the later dictionary entry wins.
        Authors own those conversions; no separate collision check is added.
        ``NaN`` and infinite floating-point values are rejected.

        If an automatic capture callback or serialization fails, history
        warns the developer and retains the previously recorded values so
        the response can finish. An explicit ``await chat.history.save()``
        raises callback errors and, when capturing values, serialization
        errors.

        Multiple callbacks can be registered and run in registration order.
        Safe to call before ``enabled = True``.
        """
        self._save_callbacks.append(fn)
        return fn

    def on_restore(
        self, fn: "Callable[[dict[str, Any]], None]"
    ) -> "Callable[[dict[str, Any]], None]":
        """
        Decorator. Register a callback fired whenever the selected conversation position changes.

        Fires on page-load restores in every ``restore_mode``, including
        ``"bookmark"``; on in-session conversation switches; when browsing to
        a sibling or another position; and before an edit, retry, or
        regenerate starts replacement work from the retained parent. Callbacks
        receive the target values; for writable in-session changes, model
        state has already been rewound. Browsing still shows the outgoing
        branch in ``chat.messages()``; edit, retry, and regenerate instead
        show the restored parent's accepted transcript prefix (and the
        rewound parent model context), while the attempted replacement is
        already recorded as the selected node without being presented as
        accepted input. Load and switch instead replay the target display
        before callbacks run. Use it to sync auxiliary UI state (active tabs,
        model selectors, etc.) to match the selected position. Raw Shiny
        input values are not synced automatically; call the appropriate
        ``ui.update_*()`` functions here.

        The callback receives the ``values`` dict that was captured by
        ``on_save`` at the selected position (a detached copy; mutating it
        changes nothing stored)::

            @chat.history.on_restore
            def _(values):
                ui.update_navs("tabs", selected=values.get("selected_tab"))

        Values are stored as ``on_save`` returned them and are never
        migrated. Older conversations can lack keys a later deploy added, so
        handle known differences here (for example with ``values.get(key,
        default)``) rather than letting the callback raise: an exception
        means the app could not be restored.

        Editing or retrying the first message restores the values recorded
        on the starting checkpoint: the first accepted input captured app
        state there, so callbacks normally receive those values. A failed
        starting capture preserves any previously saved root values; without
        recorded values, the starting position becomes invalid, so editing,
        retrying, or regenerating the first message is refused rather than
        restoring an empty state. An explicit save at the root can replace
        its values. The author callback
        decides whether to supply defaults or fail; history does not
        automatically reset application state. An unhandled ordinary failure
        keeps the submitted message recorded and selected as a terminal
        "message not sent" position, read-only, as described below.

        Starting a new chat does not fire ``on_restore``: the new chat has
        no saved target, and authors set up its state themselves.

        Callbacks run in registration order and stop at the first ordinary
        exception, so later callbacks never mask it. The conversation stays
        visible but becomes read-only (the composer explains that its app
        state could not be fully restored), and the error is warned to the
        developer. A failed edit, retry, or regenerate keeps the submitted
        message recorded and selected as its own node: it shows a sanitized
        "message not sent" outcome, holds an explicitly invalid checkpoint,
        and never reverts the visible conversation to the original branch
        (the original and its descendants are preserved as navigable
        siblings). A selected not-sent position is display-only for app
        state: loading it or browsing to it never calls ``on_restore``.
        While it is selected, ``chat.messages()`` includes the unsent
        message as displayed, although the model never received it.
        Failed browsing retains the selected target. After failed
        resubmit preparation, the live model client may hold the parent
        prefix or a partially restored state rather than the displayed
        branch. The selected not-sent position blocks continuation and
        state capture; an explicit Retry or Edit after the underlying
        problem is fixed restores the valid parent and creates a new
        sibling — it never rewrites the failed node or the original.
        Callbacks that can recover from a known case should handle it
        themselves. Cancellation and other fatal errors take the usual
        full restore cleanup. A later browse to a compatible checkpoint
        clears an earlier app/model restriction only after restoring its
        model context and app values, then validating the live model.
        Display-only browsing, skipped app values and an invalid live model
        do not clear that restriction. Incompatible targets
        remain browsable without a model rewind; sending stays disabled
        if no compatible target can safely restore both model and app
        state. Explicit Retry/Edit of a selected not-sent leaf can recover
        through its valid compatible parent; Retry/Edit is offered only
        when that saved parent can be preflighted. Source-isolated, interrupted and active-producer
        protections are never cleared by that recovery.
        Starting a new chat resets the active view.

        Restores faithfully reapply the conversation's saved system prompt
        (the one captured while the conversation was live) before callbacks
        run. History encodes a cleared prompt as an empty string. For chatlas,
        restoring it sets ``system_prompt`` to ``None`` to remove the system
        turn. Generic prompt-capable clients receive the empty string unchanged
        and must treat it as no system prompt. Null or absent saved prompt
        entries inherit earlier recorded values;
        when none exists, history leaves the live prompt unchanged.

        To keep the app's *current* prompt instead, e.g. when the
        prompt is generated per session, override it here::

            @chat.history.on_restore
            def use_current_prompt(values):
                chat_client.system_prompt = CURRENT_PROMPT

        In-session rewinds (resubmits, edits, and sibling navigation)
        reapply only *recorded* prompt changes. Moving between positions
        with the same recorded prompt leaves the live override untouched.

        Multiple callbacks can be registered and run in registration order.
        Safe to call before ``enabled = True``.

        """
        self._restore_callbacks.append(fn)
        return fn

    def on_ready(
        self, fn: "Callable[[HistoryReady], Any]"
    ) -> "Callable[[HistoryReady], Any]":
        """
        Decorator. Register a callback that runs once the initial history
        decision is made and the chat accepts programmatic work.

        While history decides whether to restore a saved conversation or
        start a fresh one, ``Chat.append_message()`` and the message stream
        methods are rejected, so startup work such as seeding a model
        conversation cannot run on its own schedule. Register a callback
        here instead::

            @chat.history.on_ready
            async def _(ready):
                if not ready.restored:
                    await chat.append_message("Ready when you are.")

        The callback receives a :class:`~shinychat.types.HistoryReady` with
        three fields:

        * ``restored``: ``True`` if a saved conversation was restored,
          ``False`` for a fresh chat. A restore that failed and recovered to
          a fresh chat reports ``False``, and the callback runs once.
        * ``read_only``: ``True`` if the active conversation can't be
          continued, such as a restored conversation whose app state could
          not be restored. The callback runs for read-only restores and
          decides what to do.
        * ``conversation_id``: the active conversation ID, or ``None`` for a
          fresh chat.

        The callback may be sync or async. It runs after the chat accepts
        programmatic work and after a configured ``greeting`` resolves.
        (Welcome text belongs in ``greeting``; it is not recorded in the
        conversation.) It runs for the initial decision only, not for later
        New chat, deletion, or conversation switches, and it is never a
        replacement for ``on_restore``: starting it never calls
        ``on_restore``, and a fresh chat has nothing to restore. History does
        not replay any append that was dropped before this point and does
        not own what the callback starts, so a callback that starts a stream
        is responsible for it.

        If a callback raises an ordinary ``Exception``, history warns and
        continues with the remaining callbacks. Cancellation and other
        ``BaseException`` failures propagate.

        Multiple callbacks can be registered and run in registration order.
        Safe to call before ``enabled = True``.
        """
        self._ready_callbacks.append(fn)
        return fn

    def setup_greeting(
        self,
        greeting: "str | HTML | Tag | TagList | ChatGreeting | Callable[..., Any]",
    ) -> None:
        """
        Wire `greeting` resolution to fire once history's restore decision is
        settled (at startup, and again on every `new_chat()` and on deleting
        the active conversation, which is a fresh chat), instead of
        racing the client's independent `{id}_greeting_requested` request.

        Only call this when `self._controller is not None` (i.e. history has
        actually started for this session).
        """
        from ._chat_client import resolve_greeting

        chat = self._chat
        controller = self._controller
        assert controller is not None

        async def _on_settled(restored: bool) -> None:
            if not restored:
                await resolve_greeting(chat, greeting)

        controller.on_settled = _on_settled

    def _start(self) -> None:
        chat = self._chat
        chat_client = chat.client
        if chat_client is None:
            raise ValueError(
                "Chat history requires a client. Pass one to Chat(client=...)."
            )

        from shiny import reactive, req
        from shiny.session import get_current_session, session_context

        session = get_current_session()
        if session is None or session.is_stub_session():
            return

        root_session = session.root_scope()
        restore_mode = self._restore_mode

        ids = HistoryInputIds.for_chat(chat.id)
        root_session.bookmark.exclude.extend(ids.all_ids())

        adapter = as_turns_adapter(chat_client)
        resolved_store = resolve_store(self._store)
        title = self._title
        scope_key = self._scope
        max_store_bytes = (
            int(self._max_store_mb * 1024 * 1024)
            if self._max_store_mb is not None
            else None
        )
        controller = HistoryController(
            chat=chat,
            adapter=adapter,
            store=resolved_store,
            title_fn=title if callable(title) else None,
            title_enabled=title is not None,
            client=chat_client,
            save_callbacks=self._save_callbacks,
            restore_callbacks=self._restore_callbacks,
            ready_callbacks=self._ready_callbacks,
            max_store_bytes=max_store_bytes,
        )
        self._controller = controller

        recorder = controller._exchange_recorder
        chat._transcript.set_capture_callbacks(
            on_accepted_input=recorder.accepted_input,
            on_message_committed=recorder.message_committed,
            on_stream_started=recorder.stream_started,
            on_stream_updated=recorder.stream_updated,
            on_stream_finished=recorder.stream_finished,
        )

        if restore_mode == "url":
            _url_restore_hooks(controller).apply(controller)

        if restore_mode == "bookmark":
            if root_session.bookmark.store != "server":
                raise ValueError(
                    "restore_mode='bookmark' requires bookmark_store='server' in the Shiny app."
                )
            _bookmark_restore_hooks(controller, root_session.bookmark).apply(
                controller
            )

        stamp_key = f"{chat.id}_history_exchange_pointer"
        # Legacy v1 bookmark stamp: a v1 server stamped only the conversation
        # id here. When the v2 pointer above is absent, restoring a bookmark
        # written by a v1 server reads this key instead. Nothing writes it
        # anymore — the v1 write site died with the v1 runtime — but the
        # read-gate below must stay as long as v1-written bookmarks exist in
        # the wild.
        legacy_stamp_key = f"{chat.id}_history_conversation_id"
        stamp_cancel: Callable[[], None] | None = None
        if root_session.bookmark.store == "server":
            recorder = controller._exchange_recorder

            async def stamp_exchange_pointer(state: Any) -> None:
                pointer = await recorder.bookmark_pointer()
                if pointer is None:
                    return
                conversation_id, node_id = pointer
                state.values[stamp_key] = {
                    "conversation_id": conversation_id,
                    "node_id": node_id,
                }

            stamp_cancel = root_session.bookmark.on_bookmark(
                stamp_exchange_pointer
            )

        @reactive.calc
        def scope() -> str:
            # For restore_mode "browser"/"url", the active conversation id
            # arrives from the client only after Shiny's first reactive flush
            # (dispatched inside initializedPromise.then(), same microtask as
            # browser_token). If scope resolved immediately (session.user or
            # a caller scope_key), the init effect would run on that first
            # flush and read current_id/url_id as None permanently.
            # Requiring browser_token here — even when unused for the
            # returned value — forces scope() to wait for the second flush,
            # by which point all three inputs have arrived.
            # Temporary: some session types raise AttributeError on .user;
            # remove this getattr once the pending py-shiny PR lands.
            user = getattr(chat._session, "user", None)
            if restore_mode in ("browser", "url") and (
                scope_key is not None or user is not None
            ):
                token = chat._session.input[ids.browser_token]()
                req(token)
            if isinstance(scope_key, str):
                return scope_key
            if callable(scope_key):
                return scope_key(chat._session)
            if user is not None:
                # session.user is expected to be a stable, per-identity
                # string by Shiny convention; two users whose str(user)
                # values collide would share a history scope.
                return str(user)
            token = chat._session.input[ids.browser_token]()
            return str(req(token))

        async def notify_error(prefix: str, e: Exception) -> None:
            import warnings

            from shiny import ui as shiny_ui

            # History notifications are safe regardless of app.sanitize_errors;
            # Chat.on_error only governs live input/response failures.
            # The raw exception text stays in the warning (developer
            # diagnostics) either way.
            warnings.warn(f"{prefix}: {e}", stacklevel=1)
            if _restore_failure_was_notified(e):
                # Restore cleanup already showed this failure's one
                # sanitized toast; don't duplicate it at the action boundary.
                return
            with session_context(session):
                shiny_ui.notification_show(prefix, type="error")

        self._notify_history_error = notify_error

        async def _run_history_transition(
            input_id: ResolvedId,
            error_prefix: str,
            action: Callable[[Any, str | None], Awaitable[None]],
            *,
            require_admission: bool = True,
            reject_resubmit: bool = False,
        ) -> None:
            """The one skeleton shared by the transition input effects.

            A request landing before the initial history decision would
            race the pending restore (and publish a history_update that
            releases client-side admission early), so unadmitted requests
            are dropped; delete is the one effect that skips the gate.
            `action` owns the per-effect payload validation and controller
            call.
            """
            payload = chat._session.input[input_id]()
            request_id = _history_transition_request_id(payload)
            try:
                if require_admission and not self._history_action_admitted():
                    if reject_resubmit:
                        raise _ResubmitRejected(
                            "unavailable", "History is not ready"
                        )
                    return
                if controller.partition is None:
                    if reject_resubmit:
                        raise _ResubmitRejected(
                            "unavailable", "History is not initialized"
                        )
                    return
                await action(payload, request_id)
            except _ResubmitRejected as e:
                if not reject_resubmit:
                    await notify_error(error_prefix, e)
                else:
                    import warnings

                    from shiny import ui as shiny_ui

                    warnings.warn(f"{error_prefix}: {e}", stacklevel=1)
                    if request_id is not None:
                        try:
                            await chat._send_action(
                                {
                                    "type": "history_transition_rejected",
                                    "requestId": request_id,
                                    "reason": e.reason,
                                }
                            )
                        except Exception:
                            # The completion remains independent of delivery.
                            pass
                    with session_context(session):
                        shiny_ui.notification_show(e.reason, type="error")
            except Exception as e:
                await notify_error(error_prefix, e)
            finally:
                if request_id is not None:
                    await _complete_history_transition(chat, request_id)

        async def finish_initial(
            restored: bool, *, send_update: bool = False
        ) -> None:
            if send_update:
                await controller.send_history_update()
            self._initial_history_initialized = True
            await controller.notify_settled(restored)
            await controller.notify_ready(restored)

        @reactive.effect(priority=10_000)
        async def _init_history():
            if self._initial_history_initialized:
                return

            async def restore_initial_v2(
                target: ConversationRecordV2,
                *,
                node_id: str | None = None,
            ) -> bool:
                try:
                    await controller._restore_initial_exchange_record(
                        target, node_id=node_id
                    )
                except BaseException as error:
                    # The one settlement for a failed restore. A failing hook
                    # only warns (inside `notify_settled()`); a cancellation
                    # or other fatal failure from it propagates.
                    await controller.notify_settled(False)
                    if not isinstance(error, Exception):
                        # Cancellation and other fatal failures keep their
                        # identity and propagate.
                        raise
                    # A recoverable failure was already handled by the
                    # controller's `_clear_failed_restore`: it recovered a
                    # fresh chat, warned, showed the one sanitized toast,
                    # and released admission iff its authoritative
                    # history_update send succeeded. Swallow it here — an
                    # exception escaping this effect reaches Shiny's
                    # session-closing unhandled-error path — and skip
                    # finish_initial so admission is never released
                    # unconditionally and settled isn't notified twice.
                    # This is the final notification boundary for initial
                    # recovery; do not leave a marker on a reused exception.
                    _restore_failure_was_notified(error)
                    # The recovered fresh chat is the initial decision. Ready
                    # fires here, once, but only if the cleanup released
                    # admission; otherwise nothing is ready yet.
                    if self._initial_history_initialized:
                        await controller.notify_ready(False)
                    return False
                return True

            owner_scope = scope()
            controller.partition = ConversationPartition(
                chat_id=str(chat.id), scope=owner_scope
            )

            restore_ctx = root_session.bookmark._restore_context
            # node_id is None only for a legacy v1 stamp (conversation id
            # without a leaf); the open block resolves it to the record's
            # active leaf after fetching the record.
            bookmark_pointer: tuple[str, str | None] | None = None
            bookmark_pointer_invalid = False
            if restore_ctx is not None and restore_ctx.active:
                parsed = _parse_bookmark_pointer(
                    restore_ctx.values, stamp_key, legacy_stamp_key
                )
                bookmark_pointer = parsed.pointer
                bookmark_pointer_invalid = parsed.invalid

            if bookmark_pointer_invalid:
                await notify_error(
                    "Could not load conversation",
                    ValueError("Bookmark pointer is invalid."),
                )
                await finish_initial(False, send_update=True)
                return

            if bookmark_pointer is not None:
                conversation_id, node_id = bookmark_pointer
                try:
                    target = await controller._get_record(
                        controller.partition, conversation_id
                    )
                    if target is None:
                        raise ValueError(
                            "Bookmark conversation is unavailable."
                        )
                    if node_id is None:
                        # Legacy v1 stamp: no node was stored. Synthesize the
                        # pointer with the record's active leaf so the restore
                        # runs through the exact same open path as a v2
                        # pointer. A v1 record upgrades on read — never a
                        # silent no-restore.
                        node_id = target.active_leaf
                    if node_id not in target.nodes:
                        raise ValueError("Bookmark node is unavailable.")
                except Exception as e:
                    await notify_error(
                        f"Could not load conversation {conversation_id!r}", e
                    )
                    await finish_initial(False, send_update=True)
                    return

                if await restore_initial_v2(target, node_id=node_id):
                    await finish_initial(True)
                return

            # Reading these inputs may raise SilentException if the browser
            # hasn't sent them yet (they're delivered after Shiny's
            # initializedPromise resolves, which is after the first flush).
            if restore_mode == "url":
                raw = chat._session.input[ids.url_id]()
                current_id: str | None = str(raw) if raw else None
            elif restore_mode == "browser":
                raw = chat._session.input[ids.current_id]()
                current_id = str(raw) if raw else None
            else:
                current_id = None

            if current_id:
                try:
                    pointed = await controller._get_record(
                        controller.partition, current_id
                    )
                except Exception as e:
                    await notify_error("Could not load conversation", e)
                    pointed = None
                if pointed is not None:
                    if await restore_initial_v2(pointed):
                        await finish_initial(True)
                    return
            await finish_initial(
                controller._active_id_now() is not None,
                send_update=True,
            )

        async def _save_on_response():
            if controller.partition is None:
                return
            try:
                await controller.on_response()
            except Exception as e:
                await notify_error("Could not save conversation", e)

        cancel_response_settlement = chat._on_response_settled(
            _save_on_response
        )

        @reactive.effect
        @reactive.event(chat._session.input[ids.select])
        async def _on_select():
            if controller.partition is None:
                return
            payload = chat._session.input[ids.select]()
            try:
                await controller.switch_to(str(payload["id"]))
            except Exception as e:
                await notify_error("Could not open conversation", e)

        async def _apply_new(payload: Any, request_id: str | None) -> None:
            await controller.new_chat()

        @reactive.effect
        @reactive.event(chat._session.input[ids.new])
        async def _on_new():
            await _run_history_transition(
                ids.new,
                "Could not start a new chat",
                _apply_new,
            )

        @reactive.effect
        @reactive.event(chat._session.input[ids.rename])
        async def _on_rename():
            if controller.partition is None:
                return
            payload = chat._session.input[ids.rename]()
            try:
                await controller.rename(
                    str(payload["id"]), str(payload["title"])
                )
            except Exception as e:
                await notify_error("Could not rename conversation", e)

        async def _apply_delete(payload: Any, request_id: str | None) -> None:
            await controller.delete(str(payload["id"]))

        @reactive.effect
        @reactive.event(chat._session.input[ids.delete])
        async def _on_delete():
            await _run_history_transition(
                ids.delete,
                "Could not delete conversation",
                _apply_delete,
                require_admission=False,
            )

        async def _apply_edit(payload: Any, request_id: str | None) -> None:
            if not isinstance(payload, dict):
                raise _ResubmitRejected(
                    "target", "Edited message payload must be an object."
                )
            index = payload.get("index")
            content = payload.get("content")
            if not isinstance(index, int) or isinstance(index, bool):
                raise _ResubmitRejected(
                    "target", "Edited message index must be an integer."
                )
            if not isinstance(content, str):
                raise _ResubmitRejected(
                    "target", "Edited message content must be a string."
                )
            await controller.handle_edit(
                index,
                content,
                payload.get("attachments"),
                request_id=request_id,
            )

        @reactive.effect
        @reactive.event(chat._session.input[ids.message_edit])
        async def _on_edit():
            await _run_history_transition(
                ids.message_edit,
                "Could not edit message",
                _apply_edit,
                reject_resubmit=True,
            )

        async def _apply_navigate(payload: Any, request_id: str | None) -> None:
            if not isinstance(payload, dict):
                raise TypeError("Navigation payload must be an object.")
            index = payload.get("index")
            direction = payload.get("direction")
            if not isinstance(index, int):
                raise TypeError("Navigation index must be an integer.")
            if not isinstance(direction, str):
                raise TypeError("Navigation direction must be a string.")
            await controller.handle_navigate(
                index,
                direction,
                request_id=request_id,
            )

        @reactive.effect
        @reactive.event(chat._session.input[ids.message_navigate])
        async def _on_navigate():
            await _run_history_transition(
                ids.message_navigate,
                "Could not navigate messages",
                _apply_navigate,
            )

        async def _apply_resubmit(payload: Any, request_id: str | None) -> None:
            if not isinstance(payload, dict):
                raise _ResubmitRejected(
                    "target", "Resubmit payload must be an object."
                )
            index = payload.get("index")
            kind = payload.get("kind")
            if not isinstance(index, int) or isinstance(index, bool):
                raise _ResubmitRejected(
                    "target", "Resubmit message index must be an integer."
                )
            if not isinstance(kind, str):
                raise _ResubmitRejected(
                    "target", "Resubmit kind must be a string."
                )
            await controller.handle_resubmit(index, kind, request_id=request_id)

        @reactive.effect
        @reactive.event(chat._session.input[ids.message_resubmit])
        async def _on_resubmit():
            await _run_history_transition(
                ids.message_resubmit,
                "Could not retry message",
                _apply_resubmit,
                reject_resubmit=True,
            )

        def _on_session_end() -> None:
            if self._on_session_end is None:
                return
            self._session_end_cancel = None
            self._on_session_end = None
            if stamp_cancel is not None:
                stamp_cancel()
            cancel_response_settlement()
            controller.cancel_pending()

        self._effects.extend(
            [
                _init_history,
                _on_select,
                _on_new,
                _on_rename,
                _on_delete,
                _on_edit,
                _on_navigate,
                _on_resubmit,
            ]
        )
        self._on_session_end = _on_session_end
        self._session_end_cancel = session.on_ended(_on_session_end)
        self._started = True
