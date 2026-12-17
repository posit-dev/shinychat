from __future__ import annotations

import asyncio
import inspect
import warnings
from contextlib import AsyncExitStack, asynccontextmanager, contextmanager
from typing import (
    TYPE_CHECKING,
    Any,
    Awaitable,
    Callable,
    Iterator,
    Literal,
)

from . import _history_plan, _utils
from ._attachments import (
    Attachment,
    validate_attachments,
)
from ._chat_transcript import StagedInputAdmission, TranscriptEntry
from ._chat_types import (
    ExchangeMetadata,
    HistoryEditProjectionAction,
    HistoryNavigateAction,
    HistoryUpdateAction,
    ReadOnlyReason,
    StoredMessage,
    StoredSegment,
    UpdateExchangeMetadataAction,
    UpdateSiblingsAction,
)
from ._history_client import TurnsAdapter
from ._history_plan import (
    RestorePlan,
    StatePlan,
)
from ._history_recorder import (
    _ExchangeRecorder,
    _has_children,
    _ModelCaptureError,
)
from ._history_store import (
    ConversationPartition,
    ConversationStore,
)
from ._history_title import (
    MAX_TITLE_LEN,
    TitleFn,
    generate_title,
)

# NB: shiny is imported lazily inside methods throughout this module; a
# top-level import would be circular (shiny.ui._chat imports shinychat).
from ._history_types import (
    SYSTEM_PROMPT_STATE_KEY,
    TURNS_STATE_KEY,
    ConversationRecordV1,
    ConversationRecordV2,
    ExchangeNode,
    HistoryReady,
    TurnDict,
    check_schema_version,
    new_conversation_id,
    node_denies_typed_followup,
    node_is_restore_terminal,
    node_is_terminal_incomplete,
    project_history_error_message,
)
from ._history_v1 import import_v1_record_with_warnings

if TYPE_CHECKING:
    from ._chat import Chat


# Exchange statuses from which a retry (or a fresh resubmit) is allowed.
_RETRYABLE_STATUSES = ("pending", "error", "cancelled")


# Display-only navigation skips builtin model-state hooks while retaining
# app-registered rewind hooks. Recovery can run the complete rewind plan.
_MODEL_STATE_KEYS = frozenset({TURNS_STATE_KEY, SYSTEM_PROMPT_STATE_KEY})

# Record restrictions recoverable after a compatible model and app restore.
# Interrupted/source-isolated and live-producer protections remain absolute.
_RESOLVABLE_RESUBMIT_REASONS: tuple[ReadOnlyReason, ...] = (
    "app_restore_failed",
    "model_unavailable",
)


def _attachment_projection(
    attachments: list[Attachment],
) -> list[dict[str, Any]]:
    """The wire shape for attachments on resubmit projection actions."""
    return [
        {
            "mime": attachment.mime,
            "data_url": attachment.data_url,
            "name": attachment.name,
            "size": attachment.size,
        }
        for attachment in attachments
    ]


# The in-flight restore step travels on the exception itself rather than a
# controller slot, so the mechanism stays stateless: an already-labeled
# exception is never relabeled (the innermost failing step wins), and the
# label is consumed when read, so a reused exception instance can't report
# a stale first-failure step. The label rides on a private attribute that
# only these helpers read and write; the matching PEP 678 note is pure
# traceback decoration for developers, and nothing parses it. Cancellation
# and other non-`Exception` failures stay unlabeled, matching
# `_history_plan.run_plan`.
_RESTORE_STEP_ATTR = "__shinychat_restore_step__"
_RESTORE_STEP_NOTE_PREFIX = "shinychat restore step: "


def _add_exception_note(error: BaseException, note: str) -> None:
    """`BaseException.add_note` that also works on Python 3.10.

    CI's floor is 3.10 and `add_note` arrived in 3.11; the fallback writes
    `__notes__` directly with the same shape `add_note` would produce.
    """
    add_note = getattr(error, "add_note", None)
    if add_note is not None:
        add_note(note)
        return
    notes: list[Any] = list(getattr(error, "__notes__", None) or ())
    notes.append(note)
    setattr(error, "__notes__", notes)


def _take_restore_step_label(failure: BaseException) -> str | None:
    """Consume the restore-step label carried by `failure`, if any.

    Like the controller slot this replaces, the label is read once: a
    second cleanup of the same failure, or the same exception instance
    failing again later, gets no stale step from the first failure.
    """
    step = getattr(failure, _RESTORE_STEP_ATTR, None)
    if step is not None:
        delattr(failure, _RESTORE_STEP_ATTR)
    return step


# A failure whose cleanup already showed the sanitized user notification
# carries this marker, so an outer action boundary (`_on_select`,
# `_run_history_transition`, ...) keeps its raw warning for developers but
# skips its own second toast, which would repeat the failure with raw
# exception text (app hook internals included). Like the step label, the
# marker rides on the exception itself and is consumed when read.
_RESTORE_NOTIFIED_ATTR = "__shinychat_restore_notified__"


def _mark_restore_failure_notified(failure: BaseException) -> None:
    """Record that cleanup already showed `failure`'s user notification."""
    setattr(failure, _RESTORE_NOTIFIED_ATTR, True)


def _restore_failure_was_notified(failure: BaseException) -> bool:
    """Consume the cleanup-notified marker carried by `failure`, if any.

    Read-once, matching the restore-step label: a boundary that suppresses
    its toast consumes the marker, so a reused exception instance can't
    suppress a later, genuinely unnotified failure.
    """
    notified = getattr(failure, _RESTORE_NOTIFIED_ATTR, False)
    if notified:
        delattr(failure, _RESTORE_NOTIFIED_ATTR)
    return bool(notified)


def _restore_failure_detail(failure: BaseException | None) -> str | None:
    """Name the failing hook or step for the restore-failure notification.

    The returned detail is safe for end users: it names the failing
    state entry (``StateHookError`` names its hook) or the labeled
    in-flight step, and never carries raw exception text, which can
    hold internal details from app hooks or the store.
    Cancellation keeps the generic message: its identity is the
    outcome, not a diagnostic.
    """
    if not isinstance(failure, Exception):
        return None
    # Consumed unconditionally, matching the old slot's reset-on-read: a
    # StateHookError's wording wins, but the label never leaks past this
    # failure's cleanup either way.
    step = _take_restore_step_label(failure)
    if isinstance(failure, _history_plan.StateHookError):
        return f"the {failure.entry_name!r} state entry failed to apply"
    if step is not None:
        return f"failed while {step}"
    return None


@contextmanager
def _restore_step(step: str) -> Iterator[None]:
    """Label the in-flight restore step on the failure for the detail.

    The step is remembered only when the wrapped block fails, so a later
    ``_clear_failed_restore`` can name where the restore broke; successful
    steps leave nothing behind. The label rides on a private exception
    attribute, and an already-labeled exception is never relabeled, so
    the innermost step wins. The PEP 678 note is added purely for
    developers reading tracebacks. Cancellation and other
    non-``Exception`` failures stay unlabeled, matching
    ``_history_plan.run_plan``.
    """
    try:
        yield
    except Exception as error:
        if getattr(error, _RESTORE_STEP_ATTR, None) is None:
            setattr(error, _RESTORE_STEP_ATTR, step)
            _add_exception_note(error, f"{_RESTORE_STEP_NOTE_PREFIX}{step}")
        raise


_RESUBMIT_REJECTION_REASONS = {
    "unavailable": "This message cannot be resubmitted right now. Please try again.",
    "target": "This message can no longer be resubmitted.",
    "parent": (
        "This message cannot be resubmitted because its previous state "
        "checkpoint is unavailable."
    ),
    "read_only": "This conversation is read-only, so this message cannot be resubmitted.",
}


class _ResubmitRejected(ValueError):
    """An expected, pre-staging refusal with a fixed browser-safe reason."""

    def __init__(
        self,
        reason: Literal["unavailable", "target", "parent", "read_only"],
        diagnostic: str,
    ) -> None:
        super().__init__(diagnostic)
        self.reason = _RESUBMIT_REJECTION_REASONS[reason]


class _ResubmitIndexRejected(_ResubmitRejected, IndexError):
    pass


class _ResubmitReadOnlyRejected(_ResubmitRejected, RuntimeError):
    pass


# Resubmit refusals for a view-only record, worded by the reason that made it
# view-only so the message never claims a cause that did not happen.
_READ_ONLY_RESUBMIT_MESSAGES: dict[ReadOnlyReason, str] = {
    "model_unavailable": (
        "Cannot resubmit an exchange in a read-only conversation: its saved "
        "model context is unavailable."
    ),
    "app_restore_failed": (
        "Cannot resubmit an exchange in a read-only conversation: its saved "
        "app state could not be fully restored."
    ),
    "interrupted": (
        "Cannot resubmit an exchange in an interrupted read-only conversation."
    ),
}


class HistoryController:
    """Session-scoped orchestrator for conversation history."""

    def __init__(
        self,
        *,
        chat: Chat,
        adapter: TurnsAdapter,
        store: ConversationStore,
        title_fn: TitleFn | None,
        title_enabled: bool,
        client: Any,
        save_callbacks: "list[Callable[[dict[str, Any]], None]] | None" = None,
        restore_callbacks: "list[Callable[[dict[str, Any]], None]] | None" = None,
        ready_callbacks: "list[Callable[[HistoryReady], Any]] | None" = None,
        max_store_bytes: int | None = None,
    ):
        self.chat = chat
        self.adapter = adapter
        self.store = store
        self.title_fn = title_fn
        self.title_enabled = title_enabled
        self.client = client
        self._save_callbacks: list[Callable[[dict[str, Any]], None]] = (
            save_callbacks if save_callbacks is not None else []
        )
        self._restore_callbacks: list[Callable[[dict[str, Any]], None]] = (
            restore_callbacks if restore_callbacks is not None else []
        )
        # Dedicated list for the public ``on_ready`` callbacks; the greeting
        # keeps its own internal ``on_settled`` slot.
        self._ready_callbacks: list[Callable[[HistoryReady], Any]] = (
            ready_callbacks if ready_callbacks is not None else []
        )

        # Conversation ids whose lossy v1-import warnings already surfaced
        # this session; the read-gate warns once per session per conversation.
        self._lossy_import_warned: set[str] = set()
        self.partition: ConversationPartition | None = None
        # Active conversation identity: an identified draft (submitted but
        # not yet saved) has an ID and no record. All identity mutations go
        # through _allocate_conversation_id(), clear_active(),
        # _set_active_id(), and _clear_failed_restore() so that the active
        # ID never moves independently of the recorder's record.
        from shiny import reactive

        self._active_id: "reactive.Value[str | None]" = reactive.Value(None)
        # The active record's persisted title; published via _set_title().
        self._title: "reactive.Value[str | None]" = reactive.Value(None)
        self.on_active_id_change: (
            Callable[[str | None], Awaitable[None]] | None
        ) = None
        self.on_response_saved: (
            Callable[[ConversationRecordV2], Awaitable[None]] | None
        ) = None
        self.on_switch_restored: (
            Callable[[ConversationRecordV2], Awaitable[None]] | None
        ) = None
        # Fired after sibling navigation applied and persisted the new leaf
        # (outside the recorder's lock, which the bookmark settle takes).
        # Bookmark mode re-mints the bookmark for the navigated selection
        # and clears the address-bar query when the mint does not publish;
        # other modes leave this unset. A failing hook warns and never
        # fails the already-committed navigation.
        self.on_navigated: (
            Callable[[ConversationRecordV2], Awaitable[None]] | None
        ) = None
        # Fired by failure cleanup INSTEAD of on_active_id_change(None)
        # when the restore mode's active-id callback navigates
        # destructively. Bookmark mode's active-id callback hard-reloads —
        # right for an intentional New chat, wrong for failure recovery,
        # where the reload would discard the recovered fresh draft and the
        # failure toast. Modes without destructive None-navigation leave
        # this unset and keep the fallback.
        self.on_failed_restore_cleared: Callable[[], Awaitable[None]] | None = (
            None
        )
        self.on_evict: Callable[[str], Awaitable[None]] | None = None
        self.on_settled: Callable[[bool], Awaitable[None]] | None = None
        self.max_store_bytes: int | None = max_store_bytes
        self._title_task: asyncio.Task[None] | None = None
        self._over_budget_warned: bool = False
        self._exchange_recorder = _ExchangeRecorder(self)

    def conversation_id(self) -> str | None:
        """
        Reactive read of the active conversation ID: ``None`` for an empty
        draft, otherwise the ID the eventual conversation record will (or
        already does) carry. Allocated at first user submission for
        ``chat_app()`` apps, or at first save for standalone history use.

        An allocated ID is a draft reservation, not evidence of a saved record.
        It is published to URL/bookmark consumers only after successful persistence.

        Like any reactive read, this requires a reactive context;
        non-reactive callers must wrap it in ``shiny.reactive.isolate()``.
        """
        return self._active_id()

    def _active_id_now(self) -> str | None:
        from shiny import reactive

        with reactive.isolate():
            return self._active_id()

    def title(self) -> str | None:
        """
        Reactive read of the persisted title of the active conversation.

        The title is published only after a successful store write, or when
        a stored record is loaded on restore. It is ``None`` for an empty
        chat or an identified-but-unsaved draft. Renaming or retitling a
        non-active conversation does not change it.

        Like any reactive read, this requires a reactive context;
        non-reactive callers must wrap it in ``shiny.reactive.isolate()``.
        """
        return self._title()

    def _title_now(self) -> str | None:
        from shiny import reactive

        with reactive.isolate():
            return self._title()

    def _set_title(self, title: str | None) -> None:
        """Single writer for the public title.

        Callers publish only after the title is persisted (or, for
        restore/switch, loaded from the store).
        """
        # Set only on change, like _set_active_id(), so re-persisting an
        # unchanged title does not invalidate observers.
        if self._title_now() != title:
            self._title.set(title)

    def _allocate_conversation_id(self) -> str:
        id = self._active_id_now()
        if id is None:
            id = new_conversation_id()
            self._active_id.set(id)
        return id

    async def ensure_conversation_id(self) -> str:
        """
        Return the active conversation ID, allocating one when the active
        conversation is an empty draft. Repeated calls for the same active
        conversation return the same ID.
        """
        return self._allocate_conversation_id()

    async def clear_active(self) -> None:
        if self._active_id_now() is not None:
            self._active_id.set(None)
        self._set_title(None)

    async def _set_active_id(self, id: str | None) -> None:
        if self._active_id_now() == id:
            return
        self._active_id.set(id)
        if self.on_active_id_change is not None:
            await self.on_active_id_change(id)

    async def _publish_active_id(self, record: ConversationRecordV2) -> bool:
        if self._active_id_now() != record.id:
            return False
        if self.on_active_id_change is not None:
            await self.on_active_id_change(record.id)
        recorder = self._exchange_recorder
        return recorder.record is record and self._active_id_now() == record.id

    async def _get_record(
        self, partition: ConversationPartition, conv_id: str
    ) -> ConversationRecordV2 | None:
        record = await self.store.get(partition, conv_id)
        if record is not None:
            check_schema_version(record.schema_version)
            if isinstance(record, ConversationRecordV1):
                # Lazy-conversion read-gate: a v1 record -- read from disk by
                # a built-in store or handed back by a custom store --
                # upgrades to v2 in memory here, and is written back as v2 on
                # its next save. Genuinely lossy upgrade steps surface as
                # warnings once per session per conversation; re-reads
                # re-import quietly. (Python's default warning filter also
                # coalesces an identical repeat process-wide, so a second
                # session in the same process may not re-see a warning a
                # previous session already emitted.)
                record, warns = import_v1_record_with_warnings(record)
                if warns and record.id not in self._lossy_import_warned:
                    self._lossy_import_warned.add(record.id)
                    for warning in warns:
                        warnings.warn(warning)
            if not isinstance(record, ConversationRecordV2):
                raise ValueError(
                    "Conversation record schema does not match the active history path."
                )
        return record.model_copy(deep=True) if record is not None else None

    @asynccontextmanager
    async def _destructive_mutation(self, *, block_input: bool = False):
        if block_input:
            async with self.chat._destructive_history_mutation(
                block_input=True
            ) as transaction:
                yield transaction
            return
        async with self.chat._destructive_history_mutation() as transaction:
            yield transaction

    @asynccontextmanager
    async def _exchange_mutation(self):
        async with self._exchange_recorder.lock:
            yield

    async def on_response(self) -> None:
        """Save trigger: a completed assistant response.

        A private response lifecycle callback is the only automatic caller.
        It fires after a completed assistant append or a stream terminal
        outcome, so replay, clear, accepted input, and partial chunks do not
        settle history.
        """
        recorder = self._exchange_recorder
        if not await recorder.response_settled():
            if recorder.selected_invalid_input:
                # The response ended at an untrusted checkpoint (for example,
                # its model capture failed). Nothing was settled, but the
                # browser must still learn that follow-up is denied here and
                # that Retry/Edit through the valid parent is available.
                await self._send_exchange_metadata()
                await self.send_history_update()
            return
        record = recorder.record
        assert record is not None
        leaf = record.active_leaf
        assert leaf is not None
        reliable = record.nodes[leaf].is_checkpoint
        await self._send_exchange_metadata()
        await self._after_persist(record, success_hook=reliable)
        if reliable:
            self._schedule_exchange_retitle(record)

    async def _after_persist(
        self, record: ConversationRecordV2, *, success_hook: bool = True
    ) -> None:
        """Shared post-save tail: eviction, save hook, and UI updates."""
        await self._evict_if_needed()
        if success_hook and self.on_response_saved is not None:
            await self.on_response_saved(record)
        await self.send_history_update()
        await self._send_sibling_metadata()

    def _schedule_exchange_retitle(self, record: ConversationRecordV2) -> None:
        """Launch the retitle task when the active path carries its second
        input exchange.

        The count covers exchanges carrying an ``input`` on the active
        path, so navigation/resubmit siblings don't inflate the count the
        way a session counter would; the task fires when that count
        reaches 2, giving the LLM/custom ``title_fn`` the same
        two-exchange context as classic titling and skipping conversations
        abandoned after one message. The retitle is skipped when titling
        is disabled (``title_enabled`` False) or the title is already set
        (``title_source`` non-None: a user rename or an earlier title).
        """
        input_exchanges = sum(
            1
            for node_id in record.path_node_ids()
            if record.nodes[node_id].input is not None
        )
        if (
            not self.title_enabled
            or record.title_source is not None
            or input_exchanges != 2
        ):
            return
        turns_flat = self.adapter.get_turns_json()
        self._title_task = asyncio.create_task(self.retitle(turns_flat, record))
        self._title_task.add_done_callback(title_task_done)

    async def retitle(
        self, turns: list[TurnDict], target: ConversationRecordV2
    ) -> None:
        """Retitle the settled record with the LLM or custom ``title_fn``.

        The slow title call targets the record passed by the scheduler, so
        it titles the conversation that was eligible when scheduling
        happened; bail when the conversation switched away or the user
        renamed mid-call, then write the new title through the recorder's
        normal persist path (store put under the recorder lock) and
        publish it via ``history_update``.
        """
        recorder = self._exchange_recorder
        if recorder.record is not target:
            return
        if target.title_source == "user":
            return
        title = await generate_title(self.title_fn, self.client, turns)
        if (
            title is None
            or recorder.record is not target
            or target.title_source == "user"
        ):
            return
        async with self._exchange_mutation():
            if not await recorder.retitle_active_locked(target, title):
                return
        await self.send_history_update()

    def cancel_pending(self) -> None:
        """Cancel in-flight background work (e.g. titling) at teardown.

        This does not cancel the response task: it may still publish its
        coherent terminal checkpoint after the original session disconnects.
        """
        if self._title_task is not None and not self._title_task.done():
            self._title_task.cancel()

    async def notify_settled(self, restored: bool) -> None:
        """Fires the ``on_settled`` hook.

        Called whenever it's known whether the active conversation is a
        restore (True) or a fresh/new one (False) - at the initial restore
        decision, and again on every ``new_chat()`` and every deletion of the
        active conversation (a fresh chat). The greeting wiring
        relies on this to defer greeting generation instead of racing the
        client's independent ``{id}_greeting_requested`` request.

        Settlement always follows a transition that has already completed
        (an initial decision, a reset, a delete), so a failing hook (for
        example an LLM greeting) must not make that transition fail or skip
        its remaining steps. As in R, an ordinary ``Exception`` from the hook
        becomes a warning carrying the original failure and the transition
        continues. Cancellation and other ``BaseException`` failures
        propagate.
        """
        hook = self.on_settled
        if hook is None:
            return
        try:
            await hook(restored)
        except Exception as error:
            warnings.warn(
                f"Could not run the history settled hook: {error!r}",
                stacklevel=2,
            )

    async def notify_ready(self, restored: bool) -> None:
        """Dispatch the public ``on_ready`` callbacks for the initial decision.

        Called once per session, after admission has opened and the
        ``on_settled`` greeting has resolved. Callbacks run in registration
        order and may be sync or async. As in ``notify_settled()``, an
        ordinary ``Exception`` from a callback becomes a warning and the
        remaining callbacks (and the rest of initialization) continue.
        Cancellation and other ``BaseException`` failures propagate.
        Nothing earlier is replayed, and the callback owns anything it
        starts; ``on_restore`` is never called here.
        """
        if not self._ready_callbacks:
            return
        recorder = self._exchange_recorder
        context = HistoryReady(
            restored=restored,
            read_only=not recorder.continuation_allowed,
            conversation_id=self._active_id_now(),
        )
        for callback in list(self._ready_callbacks):
            try:
                result = callback(context)
                if inspect.isawaitable(result):
                    await result
            except Exception as error:
                warnings.warn(
                    f"Could not run the history on_ready callback: {error!r}",
                    stacklevel=2,
                )

    async def _evict_one(self, conv_id: str) -> None:
        assert self.partition is not None
        if self.on_evict is not None:
            await self.on_evict(conv_id)
        await self.store.delete(self.partition, conv_id)

    async def _evict_if_needed(self) -> None:
        if self.max_store_bytes is None or self.partition is None:
            return
        active_record = self._exchange_recorder.record
        metas = await self.store.list(self.partition)
        total = sum(m.size_bytes for m in metas)
        if total <= self.max_store_bytes:
            return
        for meta in reversed(metas):
            if active_record is not None and meta.id == active_record.id:
                continue
            total -= meta.size_bytes
            await self._evict_one(meta.id)
            if total <= self.max_store_bytes:
                break
        if total > self.max_store_bytes and not self._over_budget_warned:
            self._over_budget_warned = True
            warnings.warn(
                "Chat history for this partition remains over the "
                f"{self.max_store_bytes}-byte limit after evicting all "
                "evictable conversations — the active conversation alone "
                "exceeds the limit.",
                stacklevel=1,
            )

    async def save(self) -> bool:
        """Persist the active conversation and run the post-save hooks."""
        if not await self.save_current():
            return False
        record = self._exchange_recorder.record
        assert record is not None
        await self._after_persist(record)
        return True

    async def save_current(self) -> bool:
        """Persist the active conversation if it has ever been saved."""
        return await self._exchange_recorder.save_current()

    def _restore_app_state(self, values: dict[str, Any] | None) -> bool:
        """Dispatch ``on_restore`` for a position recreation or change.

        The single dispatch point for load, switch, browse, and the
        retained-parent rewind. Callbacks run in registration order and
        stop at the first ordinary failure, so a later callback can never
        mask it. An ordinary ``Exception`` keeps the restored conversation
        displayed but view-only (``app_restore_failed``), warns the
        developer with the raw cause, and returns ``False``. Cancellation
        and other fatal exceptions propagate to the caller's full cleanup.

        ``values`` is ``None`` when the position's values were written by
        another shinychat language (display-only interchange): no callback
        runs, and the conversation is view-only the same way.
        """
        if values is None:
            warnings.warn(
                "Chat history did not restore the app state: the saved "
                "values were written by another shinychat language. The "
                "conversation is shown read-only.",
                stacklevel=3,
            )
            self._exchange_recorder.mark_read_only("app_restore_failed")
            return False
        try:
            with _restore_step("restoring the app state"):
                for cb in self._restore_callbacks:
                    cb(values)
        except Exception as error:
            detail = _restore_failure_detail(error)
            warnings.warn(
                "Chat history on_restore callback failed "
                f"({detail or 'no detail'}); the conversation is shown "
                "read-only and its app state was not fully restored: "
                f"{error!r}",
                stacklevel=3,
            )
            self._exchange_recorder.mark_read_only("app_restore_failed")
            return False
        return True

    async def _notify_edit_not_saved(self) -> None:
        """Tell the person a retained failed edit did not reach storage.

        Sanitized wording only (never raw exception detail); best-effort
        so a notification failure can never prevent transcript/metadata
        settlement.
        """
        from shiny import ui as shiny_ui
        from shiny.session import session_context

        try:
            with session_context(self.chat._session):
                shiny_ui.notification_show(
                    "This message was not sent and could not be saved. "
                    "It may not survive reload.",
                    type="error",
                )
        except BaseException:
            pass

    async def _notify_restore_failure(
        self, *, recovery_incomplete: bool, detail: str | None = None
    ) -> None:
        from shiny import ui as shiny_ui
        from shiny.session import session_context

        message = "Could not restore conversation."
        if detail:
            message = f"Could not restore conversation: {detail.rstrip('.')}."
        message += (
            " Recovery was incomplete; reload before starting a new chat."
            if recovery_incomplete
            else " A fresh chat is ready."
        )
        with session_context(self.chat._session):
            shiny_ui.notification_show(
                message,
                type="error",
            )

    async def _clear_failed_restore(
        self, failure: BaseException | None = None
    ) -> None:
        recorder = self._exchange_recorder

        detail = _restore_failure_detail(failure)
        if isinstance(failure, Exception):
            warnings.warn(
                f"Chat history restore failed ({detail or 'no detail'}): "
                f"{failure!r}",
                stacklevel=2,
            )

        recorder.reset()
        self._active_id.set(None)
        self._set_title(None)

        cleanup_failures: list[BaseException] = []

        async def best_effort(operation: Callable[[], Any]) -> None:
            try:
                result = operation()
                if inspect.isawaitable(result):
                    await result
            except BaseException as error:
                cleanup_failures.append(error)

        await best_effort(self.chat._clear_messages_screen_only)
        await best_effort(lambda: self.adapter.set_turns_json([]))
        await best_effort(lambda: self.chat.set_greeting(None))
        active_id_callback = self.on_active_id_change
        clear_callback = self.on_failed_restore_cleared
        if clear_callback is not None:
            await best_effort(clear_callback)
        elif active_id_callback is not None:
            await best_effort(lambda: active_id_callback(None))
        try:
            await self.send_history_update()
        except BaseException as error:
            cleanup_failures.append(error)
        else:
            history = getattr(self.chat, "history", None)
            if history is not None and not history._initial_history_initialized:
                history._initial_history_initialized = True
        try:
            await self._notify_restore_failure(
                recovery_incomplete=bool(cleanup_failures), detail=detail
            )
        except BaseException:
            pass
        else:
            if failure is not None:
                # Only a notification that actually went out marks the
                # failure; otherwise an outer boundary must still notify.
                _mark_restore_failure_notified(failure)

    @staticmethod
    def _unresolved_record(record: ConversationRecordV2) -> bool:
        leaf = record.active_leaf
        return (
            leaf is not None
            and leaf in record.nodes
            and not record.nodes[leaf].is_checkpoint
            # A restore terminal is resolvable (browse, explicit Retry),
            # never an unfinished producer to isolate.
            and not node_is_restore_terminal(record.nodes[leaf])
        )

    @staticmethod
    def _coherent_leaf(record: ConversationRecordV2, leaf: str) -> str:
        while not record.nodes[leaf].is_checkpoint:
            parent = record.nodes[leaf].parent_id
            if parent is None:
                return leaf
            leaf = parent
        return leaf

    def _prepare_exchange_restore(
        self,
        target: ConversationRecordV2,
        *,
        source_isolated: bool = False,
    ) -> tuple[tuple[str, ...], RestorePlan, bool]:
        recorder = self._exchange_recorder

        if not target.path_node_ids() or target.active_leaf is None:
            raise ValueError("Exchange-tree record has no active path.")
        source_isolated = source_isolated or self._unresolved_record(target)
        assert target.active_leaf is not None
        active_node = target.nodes.get(target.active_leaf)
        if active_node is None or not node_is_restore_terminal(active_node):
            # A restore-terminal leaf stays selected: it is the position
            # the person saved, browsable but never silently promoted to
            # a checkpoint ancestor.
            target.active_leaf = self._coherent_leaf(target, target.active_leaf)
        if source_isolated:
            # Keep safe display paths, including known terminal failures;
            # isolation still forbids writing the producer's source record.
            # Ancestors remain structural data for sparse state frames.
            keep = {target.root_id}
            for key, node in target.nodes.items():
                if node.is_checkpoint or node_is_terminal_incomplete(node):
                    cursor: str | None = key
                    while cursor is not None and cursor not in keep:
                        keep.add(cursor)
                        cursor = target.nodes[cursor].parent_id
            target.nodes = {
                key: node for key, node in target.nodes.items() if key in keep
            }
            for node in target.nodes.values():
                node.children = [key for key in node.children if key in keep]
                if (
                    node.selected_child is not None
                    and node.selected_child not in node.children
                ):
                    node.selected_child = target.newest_child(node.children)
                if node.status == "pending":
                    node.messages.clear()
            if target.active_leaf not in keep:
                target.active_leaf = target.root_id
            if (
                keep == {target.root_id}
                and not target.nodes[target.root_id].is_checkpoint
            ):
                target.nodes[target.root_id].input = None
                target.nodes[target.root_id].messages.clear()
        node_ids = tuple(target.path_node_ids())
        if not node_ids or target.active_leaf is None:
            raise ValueError("Exchange-tree record has no active path.")
        planned_state = _history_plan.preflight_state(
            target,
            node_ids,
            recorder.restore_hooks,
            adapter=self.adapter,
        )
        return node_ids, planned_state, source_isolated

    async def _restore_exchange_record_locked(
        self,
        target: ConversationRecordV2,
        *,
        node_ids: tuple[str, ...],
        planned_state: RestorePlan,
        persist_active_pointer: bool = False,
        source_isolated: bool = False,
    ) -> None:
        recorder = self._exchange_recorder
        unavailable_reason = _history_plan.turns_unavailable_reason(
            planned_state
        )
        active_leaf = target.active_leaf
        assert active_leaf is not None
        active_node = target.nodes[active_leaf]

        try:
            with _restore_step("replaying the conversation display"):
                await self._replay_exchange_display(target, node_ids)
            with _restore_step("applying the recorded state entries"):
                await _history_plan.run_plan(planned_state)
            with _restore_step("installing the restored record"):
                recorder.install_restored_record(
                    target,
                    read_only=unavailable_reason is not None or source_isolated,
                    source_isolated=source_isolated,
                    read_only_reason=(
                        "interrupted"
                        if source_isolated
                        else "model_unavailable"
                    ),
                )
                # install_restored_record already ran, so publish the title
                # before the awaited active-id callback: a flush running
                # during that await must not observe the new id with the
                # old title.
                self._set_title(target.title)
                await self._set_active_id(target.id)
                recorder.mark_active_id_published(target)
            with _restore_step("persisting the restored record"):
                if persist_active_pointer:
                    await recorder.persist_record_locked()
            # Position-specific: the restored conversation's callbacks
            # receive the values recorded at its selected leaf, not a
            # conversation-wide object. An ordinary failure marks the
            # record view-only inside the helper; the metadata below still
            # runs so the client learns the read-only state.
            # A restore terminal's checkpoint is not known to match its
            # display, so it is display-only for app state: on_restore
            # never runs.
            if not node_is_restore_terminal(active_node):
                self._restore_app_state(
                    _history_plan.resolve_path_values(target, active_leaf)
                )
            if unavailable_reason is not None:
                # Developer-facing classification only; the client learns
                # about the read-only view through ``active_read_only``.
                warnings.warn(
                    "Chat history restored a conversation read-only: its "
                    "saved model context is unavailable "
                    f"({unavailable_reason}). The conversation can be "
                    "viewed but not continued.",
                    stacklevel=2,
                )
            with _restore_step("sending the restored conversation metadata"):
                await self._send_exchange_metadata()
                await self._send_sibling_metadata()
                await self.send_history_update()
        except BaseException as error:
            await self._clear_failed_restore(error)
            raise

    async def _replay_exchange_display(
        self, record: ConversationRecordV2, node_ids: tuple[str, ...]
    ) -> None:
        recorder = self._exchange_recorder

        await self.chat._clear_messages_screen_only()
        await self.chat.set_greeting(None)
        with recorder.suspend_capture():
            for node_id in node_ids:
                node = record.nodes[node_id]
                if node.input is not None:
                    await self.chat._restore_bookmark_message(
                        node.input.model_dump(mode="json")
                    )
                for message in node.messages:
                    await self.chat._restore_bookmark_message(
                        message.as_stored_message().model_dump(mode="json"),
                        icon=message.icon,
                    )

    async def _restore_initial_exchange_record(
        self,
        target: ConversationRecordV2,
        *,
        node_id: str | None = None,
    ) -> None:
        """Restore an initial target, recovering only preflight failures."""
        selected = target.model_copy(deep=True)
        persist_active_pointer = False
        try:
            with _restore_step("validating the saved conversation"):
                if node_id is not None:
                    requested_node = selected.nodes.get(node_id)
                    # An unresolved source restores as an isolated view,
                    # which drops invalid-only branches; accept only what
                    # that view keeps, so a pointer lands on its node or
                    # raises, never silently falls back to the root.
                    selectable = (
                        node_is_terminal_incomplete
                        if self._unresolved_record(target)
                        else node_is_restore_terminal
                    )
                    if requested_node is None or not selectable(requested_node):
                        selected.require_checkpoint(node_id)
                    selected.set_active_leaf(node_id)
                    persist_active_pointer = target.active_leaf != node_id
                node_ids, planned_state, source_isolated = (
                    self._prepare_exchange_restore(
                        selected,
                        source_isolated=self._unresolved_record(target),
                    )
                )
        except BaseException as error:
            await self._clear_failed_restore(error)
            raise

        async with AsyncExitStack() as stack:
            try:
                with _restore_step("admitting the restored conversation"):
                    await stack.enter_async_context(
                        self._destructive_mutation()
                    )
                    await stack.enter_async_context(self._exchange_mutation())
            except BaseException as error:
                # Admission failed before the restore body ran: it has no
                # attribution or cleanup of its own yet, so recover here.
                await self._clear_failed_restore(error)
                raise
            # Admitted: the restore body does its own step attribution and
            # failure cleanup; its failures propagate through the stack.
            await self._restore_exchange_record_locked(
                selected,
                node_ids=node_ids,
                planned_state=planned_state,
                persist_active_pointer=persist_active_pointer,
                source_isolated=source_isolated,
            )

    async def switch_to(self, conv_id: str) -> None:
        if self.partition is None:
            raise RuntimeError("HistoryController not initialized")
        if self._active_id_now() == conv_id:
            return
        target = await self._get_record(self.partition, conv_id)
        if target is None:
            raise RuntimeError(f"Conversation {conv_id!r} no longer exists.")
        from shiny import reactive

        with reactive.isolate():
            stream_is_running = (
                self.chat.latest_message_stream.status() == "running"
            )
        if stream_is_running:
            raise RuntimeError(
                "Cannot switch conversations while a message stream is active."
            )
        recorder = self._exchange_recorder
        async with self._destructive_mutation(block_input=True):
            async with self._exchange_mutation():
                await recorder.save_current_locked()
                target = await self._get_record(self.partition, conv_id)
                if target is None:
                    raise RuntimeError(
                        f"Conversation {conv_id!r} no longer exists."
                    )
                node_ids, planned_state, source_isolated = (
                    self._prepare_exchange_restore(target)
                )
                await self._restore_exchange_record_locked(
                    target,
                    node_ids=node_ids,
                    planned_state=planned_state,
                    source_isolated=source_isolated,
                )
        if self.on_switch_restored is not None:
            try:
                await self.on_switch_restored(target)
            except Exception as exc:
                warnings.warn(
                    f"on_switch_restored hook failed: {exc}", stacklevel=1
                )

    async def new_chat(self, *, greeting: bool = False) -> None:
        """
        Start a new conversation.

        Latest model state is saved before the client turns, rendered
        messages, active ID, and history drawer state are reset. If model
        capture fails, the already-saved conversation is retained and the
        explicit reset proceeds with a developer warning. Storage, reset,
        cancellation, and fatal errors still propagate. ``greeting`` is
        forwarded to the chat's internal screen-only message clear; when
        ``True``, the greeting is cleared and the configured greeting is
        resolved again after the new-chat transition settles. A failing
        greeting (settled hook) only warns: the new chat stays valid, without
        a greeting, and the history update still goes out.
        """
        async with self._destructive_mutation():
            async with self._exchange_mutation():
                try:
                    await self._exchange_recorder.save_current_locked()
                except _ModelCaptureError as error:
                    cause = error.__cause__ or error
                    warnings.warn(
                        "Could not capture the latest model state before New chat; "
                        "keeping the saved conversation and starting fresh "
                        f"({type(cause).__name__}: {cause}).",
                        stacklevel=2,
                    )
                self.adapter.set_turns_json([])
                await self.chat._clear_messages_screen_only(greeting=greeting)
                self._exchange_recorder.reset()
                await self.clear_active()
                if self.on_active_id_change is not None:
                    await self.on_active_id_change(None)
                await self.notify_settled(False)
                await self.send_history_update()

    @staticmethod
    def _validate_resubmit_target(
        record: ConversationRecordV2, exchange_id: str, kind: str
    ) -> tuple[ExchangeNode, str]:
        """The validated resubmit target and its parent prefix id."""
        target = record.nodes.get(exchange_id)
        if target is None:
            raise _ResubmitRejected(
                "target", f"Unknown exchange id {exchange_id!r}"
            )
        if target.input is None:
            raise _ResubmitRejected(
                "target",
                f"Exchange {exchange_id!r} has no user input to resubmit.",
            )
        if exchange_id not in record.path_node_ids():
            raise _ResubmitRejected(
                "target", f"Exchange {exchange_id!r} is not on the active path."
            )
        if target.parent_id is None:
            raise _ResubmitRejected(
                "parent",
                f"Exchange {exchange_id!r} has no parent prefix to resubmit.",
            )
        if kind == "retry":
            if target.status not in _RETRYABLE_STATUSES and not (
                # Retry is the recovery from the selected denied terminal,
                # even when its response was ``ok``.
                record.active_leaf == exchange_id
                and node_denies_typed_followup(target)
            ):
                raise _ResubmitRejected(
                    "target",
                    "Only interrupted or failed exchanges can be retried.",
                )
        elif kind == "regenerate":
            if target.status != "ok":
                raise _ResubmitRejected(
                    "target", "Only completed exchanges can be regenerated."
                )
        elif kind != "edit":
            raise _ResubmitRejected(
                "target", f"Unknown exchange resubmit kind {kind!r}."
            )
        # The accepted input is causal data, not the rewind destination.
        parent = record.nodes.get(target.parent_id)
        if parent is None or not parent.is_checkpoint:
            raise _ResubmitRejected(
                "parent", "The requested position is not a valid checkpoint."
            )
        return target, target.parent_id

    @staticmethod
    def _normalize_resubmit_input(message: StoredMessage) -> StoredMessage:
        if message.role != "user":
            raise ValueError("Only user inputs can be resubmitted.")
        normalized = message.model_copy(deep=True)
        validate_attachments(normalized.attachments)
        return normalized

    @staticmethod
    def _replacement_resubmit_input(
        content: str,
        attachments: list[dict[str, Any]] | None,
    ) -> StoredMessage:
        if not isinstance(content, str):
            raise TypeError("Edited message content must be a string.")
        parsed = (
            [
                Attachment.model_validate(attachment, extra="ignore")
                for attachment in attachments
            ]
            if attachments is not None
            else []
        )
        validate_attachments(parsed)
        return StoredMessage(
            role="user",
            segments=[StoredSegment(content=content, content_type="markdown")],
            attachments=parsed,
        )

    async def resubmit(
        self,
        exchange_id: str,
        replacement_input: StoredMessage | None = None,
        *,
        kind: str,
        request_id: str,
        message_index: int,
    ) -> None:
        if not isinstance(request_id, str) or not request_id.strip():
            raise ValueError("Exchange-tree resubmits require a request ID.")
        if self.partition is None:
            raise RuntimeError("HistoryController not initialized")
        recorder = self._exchange_recorder
        record = recorder.record
        if record is None:
            raise _ResubmitRejected(
                "unavailable", "No exchange-tree conversation is active"
            )
        resolvable = (
            recorder.read_only
            and recorder.read_only_reason in _RESOLVABLE_RESUBMIT_REASONS
            and not recorder.source_isolated
            and (
                recorder.read_only_reason != "model_unavailable"
                or (
                    kind in ("retry", "edit")
                    and record.active_leaf == exchange_id
                    and recorder.selected_invalid_input
                )
            )
        )
        if recorder.read_only and not resolvable:
            # Authoritative guard for edit/retry/regenerate: a read-only
            # record must not be mutated or consume a model stream. The
            # message names the reason, never a cause it did not have.
            # An explicit resubmit may revalidate an app failure, or a
            # selected not-sent position's unavailable model, by restoring
            # its valid parent without close-capturing poisoned live state.
            raise _ResubmitReadOnlyRejected(
                "read_only",
                _READ_ONLY_RESUBMIT_MESSAGES.get(
                    recorder.read_only_reason or "model_unavailable",
                    "Cannot resubmit an exchange in a read-only conversation.",
                ),
            )

        target, parent_id = self._validate_resubmit_target(
            record, exchange_id, kind
        )
        # The rewind applies only the parent prefix, but malformed state
        # anywhere on the active path (the abandoned target included)
        # still fails before any mutation.
        _history_plan.validate_active_path_state(record)
        assert target.input is not None  # _validate_resubmit_target
        submitted_input = self._normalize_resubmit_input(
            target.input if replacement_input is None else replacement_input
        )

        prefix = record.model_copy(deep=True)
        prefix.set_active_leaf(parent_id)
        node_ids = tuple(prefix.path_node_ids())
        rewind_state = _history_plan.preflight_state(
            prefix,
            node_ids,
            recorder.rewind_hooks,
            adapter=self.adapter,
            previous_node_ids=tuple(record.path_node_ids()),
            reject_unavailable=True,
            phase="rewind",
        )

        # The target position's values come from the preflight copy,
        # before the destructive replay/rewind and before the replacement
        # exchange captures its own fresh values.
        target_values = _history_plan.resolve_path_values(prefix, parent_id)

        outgoing_leaf = record.active_leaf
        staged_id = _utils.private_random_id(bytes=16)

        async with self._destructive_mutation(block_input=True) as transaction:
            transcript_prefix = self._transcript_prefix_entries(
                record, node_ids
            )
            # Record the validated submission as one ordinary exchange
            # node under the target's valid parent — synchronous and
            # infallible — BEFORE the pending projection and BEFORE any
            # fallible work: the first durable put, the outgoing close
            # capture, the rewind, and the restore. The attempt stays the
            # selected position whatever preparation does; it is never
            # rolled back to the original.
            async with self._exchange_mutation():
                recorder.stage_input_locked(
                    staged_id, parent_id, submitted_input
                )
            admission = StagedInputAdmission(staged_id)
            try:
                projection: HistoryEditProjectionAction = {
                    "type": "history_edit_projection",
                    "requestId": request_id,
                    "index": message_index,
                    "content": str(submitted_input.content),
                    "attachments": _attachment_projection(
                        submitted_input.attachments
                    ),
                    "exchange_id": staged_id,
                }
                with _restore_step("sending the resubmission"):
                    await self.chat._send_action(projection)
                async with self._exchange_mutation():
                    # The first durable put of the staged node, after the
                    # pending projection: a storage failure here attaches
                    # to the same working node, with the browser already
                    # showing the right row.
                    await recorder.persist_record_locked()
                restored = await self._prepare_staged_resubmit_locked(
                    record,
                    rewind_state,
                    parent_id,
                    transcript_prefix=transcript_prefix,
                    transaction=transaction,
                    target_values=target_values,
                    outgoing_leaf=outgoing_leaf,
                )
            except Exception as error:
                await self._fail_staged_input(
                    staged_id,
                    error,
                    transcript_prefix=transcript_prefix,
                    transaction=transaction,
                )
                return
            except BaseException as error:
                # Cancellation and other fatal failures keep the usual full
                # restore cleanup; the stored staged node keeps its
                # documented interrupted-producer reading on reload.
                await self._clear_failed_restore(error)
                raise
            if not restored:
                # _restore_app_state already warned the developer and
                # marked the record app_restore_failed. The failure still
                # attaches to the staged node; the visible edit never
                # reverts to the original branch.
                await self._fail_staged_input(
                    staged_id,
                    None,
                    transcript_prefix=transcript_prefix,
                    transaction=transaction,
                )
                return
            # Preparation succeeded: a resolvable restriction that this
            # restore just revalidated clears here, and only here. Other
            # restrictions never reach this line.
            if resolvable:
                recorder.clear_read_only()
            try:
                await self.chat._record_accepted_user_input_with_capture(
                    submitted_input,
                    staged_admission=admission,
                    transaction=transaction,
                )
            except BaseException as error:
                if admission.committed:
                    # The accepted-input commit already ran: a storage or
                    # delivery failure after the shared commit keeps the
                    # existing callback policy and is never relabeled
                    # "not sent".
                    raise
                if isinstance(error, Exception):
                    await self._fail_staged_input(
                        staged_id,
                        error,
                        transcript_prefix=transcript_prefix,
                        transaction=transaction,
                    )
                    return
                # Cancellation and other fatal failures keep the usual full
                # restore cleanup; the stored staged node keeps its
                # documented interrupted-producer reading on reload.
                await self._clear_failed_restore(error)
                raise

    async def _prepare_staged_resubmit_locked(
        self,
        record: ConversationRecordV2,
        rewind_state: StatePlan,
        parent_id: str,
        *,
        transcript_prefix: tuple["TranscriptEntry", ...],
        transaction: object,
        target_values: dict[str, Any] | None,
        outgoing_leaf: str | None,
    ) -> bool:
        """Fallible edit-time preparation for one staged submission.

        Captures the outgoing position (unless its live model is poisoned
        by a known terminal failure), rewinds the model to the valid
        parent, and replaces the committed transcript with the parent's
        accepted prefix BEFORE ``on_restore`` runs: during edit-time
        restore, ``chat.messages()`` and the model both show the restored
        parent prefix, while the staged node is already the selected
        record position but not accepted input. Preparation failures raise
        for the caller to attach to the staged node.
        """
        recorder = self._exchange_recorder
        record.require_checkpoint(parent_id)
        async with self._exchange_mutation():
            if (
                outgoing_leaf is not None
                and not node_is_terminal_incomplete(record.nodes[outgoing_leaf])
                and not _has_children(record, outgoing_leaf)
            ):
                with _restore_step("capturing the outgoing position"):
                    await recorder.capture_state_locked(
                        outgoing_leaf, "node_close", model_only=True
                    )
            with _restore_step("saving the resubmission"):
                await _history_plan.run_plan(rewind_state)
            # Sync the append-only server transcript to the same parent
            # prefix the record/adapter rewound to, BEFORE the restore
            # callback observes it. Capture callbacks do not fire on
            # replace: the record was already rewound above.
            self.chat._transcript.replace(
                transcript_prefix, transaction=transaction
            )
            restored = self._restore_app_state(target_values)
            if restored and recorder.read_only:
                with _restore_step("validating the restored model context"):
                    recorder._validate_model_state()
            return restored

    async def _fail_staged_input(
        self,
        staged_id: str,
        error: Exception | None,
        *,
        transcript_prefix: tuple["TranscriptEntry", ...],
        transaction: object,
    ) -> None:
        """Attach a pre-admission failure to its own staged node.

        The staged node stays visible and selected as a known terminal
        incomplete position: a sanitized "message not sent" outcome, an
        explicitly invalid checkpoint, and ordinary node fields recording the
        failure and app snapshot availability. No accepted-input or provider
        callback runs for the failed attempt. The server transcript gains
        the failed row as a terminal display entry (never an accepted input,
        never an open exchange), so the same-session view matches a fresh load. The
        developer keeps the raw cause as a warning; the client settles
        through the metadata/history messages, and the transition wrapper
        sends the completion. The original branch is preserved.
        """
        recorder = self._exchange_recorder
        if error is not None:
            detail = _restore_failure_detail(error)
            warnings.warn(
                "Chat history edit preparation failed "
                f"({detail or 'no detail'}); the submitted message was "
                f"recorded but not sent: {error!r}",
                stacklevel=2,
            )
        async with self._exchange_mutation():
            persist_failed = False
            try:
                await recorder.fail_staged_input_locked(staged_id)
            except Exception as put_error:
                # The in-memory node still carries the failure outcome;
                # retain the visible edit, settle the client, and report
                # that it was not saved — never promise it survives reload.
                persist_failed = True
                warnings.warn(
                    "Chat history could not save the failed submission; "
                    "the message stays visible but may not survive a "
                    f"reload: {put_error!r}",
                    stacklevel=2,
                )
            record = recorder.record
            assert record is not None
            node = record.nodes[staged_id]
            assert node.input is not None
            tail = TranscriptEntry(
                message=node.input.model_copy(deep=True),
                exchange_id=staged_id,
            )
            self.chat._transcript.replace(
                (*transcript_prefix, tail), transaction=transaction
            )
        await self._send_sibling_metadata()
        await self._send_exchange_metadata()
        await self.send_history_update()
        if persist_failed:
            await self._notify_edit_not_saved()

    def _transcript_prefix_entries(
        self,
        record: ConversationRecordV2,
        node_ids: tuple[str, ...],
    ) -> tuple["TranscriptEntry", ...]:
        """The committed server transcript truncated to ``node_ids``.

        The transcript is append-only, so a resubmit's abandoned messages
        always trail the parent prefix: count the entries the prefix
        nodes own (one per input plus each captured message) and keep
        that leading slice, preserving the entries' rich data (icons,
        statuses, attachments) exactly as committed.
        """
        count = 0
        for node_id in node_ids:
            node = record.nodes[node_id]
            if node.input is not None:
                count += 1
            count += len(node.messages)
        return self.chat._transcript.read()[:count]

    async def _rewind_locked(
        self,
        record: ConversationRecordV2,
        rewind_state: StatePlan,
        leaf: str,
        *,
        save_step: str,
        send: Callable[[], Awaitable[None]],
        target_values: dict[str, Any] | None,
        terminal_leaf: bool = False,
        revalidate_model: bool = False,
        unavailable_model: bool = False,
    ) -> None:
        """Apply a navigation plan, restore app state, and replay the target."""
        recorder = self._exchange_recorder
        if not terminal_leaf:
            record.require_checkpoint(leaf)
        async with self._exchange_mutation():
            current_leaf = record.active_leaf
            if current_leaf is None:
                raise ValueError("Exchange-tree record has no active leaf.")
            outgoing = record.nodes[current_leaf]
            if not node_is_terminal_incomplete(outgoing) and not _has_children(
                record, current_leaf
            ):
                # The recorder suppresses capture for any record restriction;
                # never recapture an interior or selected not-sent position.
                await recorder.capture_state_locked(
                    current_leaf, "node_close", model_only=True
                )
            # Mark the target only after a trusted outgoing position has had
            # its model-only close capture. Read-only/poisoned views already
            # suppress that capture.
            if unavailable_model:
                recorder.mark_read_only("model_unavailable")
            try:
                with _restore_step(save_step):
                    await _history_plan.run_plan(rewind_state)
                    if terminal_leaf:
                        record.set_active_leaf(leaf)
                        await recorder.persist_record_locked()
                    else:
                        await recorder.persist_active_leaf_locked(record, leaf)
                skip_restore = node_is_terminal_incomplete(record.nodes[leaf])
                restored = (
                    False
                    if skip_restore
                    else self._restore_app_state(target_values)
                )
                if revalidate_model and restored:
                    # App and custom hooks can mutate the client after the
                    # target plan ran. Validate the actual context without
                    # capturing it over the selected checkpoint.
                    try:
                        with _restore_step(
                            "validating the restored model context"
                        ):
                            recorder._validate_model_state()
                    except _ModelCaptureError as error:
                        # Keep the selected display browsable, but never
                        # authorize continuation from an invalid live model.
                        recorder.mark_read_only("model_unavailable")
                        warnings.warn(
                            "Chat history could not validate the restored model; "
                            "the conversation remains read-only: "
                            f"{error!r}",
                            stacklevel=2,
                        )
                    else:
                        if (
                            recorder.read_only_reason
                            in _RESOLVABLE_RESUBMIT_REASONS
                        ):
                            recorder.clear_read_only()
                await send()
            except BaseException as error:
                await self._clear_failed_restore(error)
                raise

    async def rename(self, conv_id: str, title: str) -> None:
        if self.partition is None:
            raise RuntimeError("HistoryController not initialized")
        title = " ".join(title.split())[:MAX_TITLE_LEN]
        if not title:
            return
        recorder = self._exchange_recorder
        renamed = False
        async with self._exchange_mutation():
            if await recorder.rename_active_locked(conv_id, title):
                renamed = True
            else:
                record = await self._get_record(self.partition, conv_id)
                if record is not None:
                    if self._unresolved_record(record):
                        raise RuntimeError(
                            "Cannot rename an interrupted read-only conversation."
                        )
                    record.title = title
                    record.title_source = "user"
                    await self.store.put(self.partition, record)
                    renamed = True
        if renamed:
            await self.send_history_update()

    async def delete(self, conv_id: str) -> None:
        """
        Delete a conversation.

        Deleting the active conversation is a fresh chat, the same as
        :meth:`new_chat` without the save: the client turns, rendered
        messages, and active ID are reset, and the ``on_settled`` hook fires
        with ``restored=False`` so the configured greeting resolves again. A
        failing hook only warns; the delete still succeeds.
        Deleting any other conversation only removes it from the store and
        leaves the active chat untouched.
        """
        if self.partition is None:
            raise RuntimeError("HistoryController not initialized")
        async with self._destructive_mutation():
            async with self._exchange_mutation():
                recorder = self._exchange_recorder
                source = await self._get_record(self.partition, conv_id)
                if (
                    recorder.source_isolated
                    and recorder.record is not None
                    and recorder.record.id == conv_id
                ) or (source is not None and self._unresolved_record(source)):
                    raise RuntimeError(
                        "Cannot delete an interrupted read-only conversation."
                    )
                exchange_record = self._exchange_recorder.record
                if self.on_evict is not None:
                    await self.on_evict(conv_id)
                await self.store.delete(self.partition, conv_id)
                if (
                    exchange_record is not None
                    and exchange_record.id == conv_id
                ):
                    self._exchange_recorder.reset()
                    await self.clear_active()
                    self.adapter.set_turns_json([])
                    await self.chat._clear_messages_screen_only()
                    if self.on_active_id_change is not None:
                        await self.on_active_id_change(None)
                    # Deleting the active conversation is a fresh chat, like
                    # New chat: the hook (and so the greeting) fires after
                    # the reset. Deleting another conversation leaves the
                    # active chat untouched.
                    # The delete is already complete, so a failing hook
                    # (e.g. an LLM greeting) only warns, inside
                    # `notify_settled()`, and the history update still goes
                    # out below.
                    await self.notify_settled(False)
                await self.send_history_update()

    async def _send_sibling_metadata(self) -> None:
        record = self._exchange_recorder.record
        if record is None:
            return
        sibling_meta = record.path_sibling_metadata()
        if not sibling_meta:
            return
        data: dict[int, dict[str, int]] = {}
        for node_id, msg_idx in record.iter_visible_inputs():
            if node_id in sibling_meta:
                idx, total = sibling_meta[node_id]
                data[msg_idx] = {"index": idx, "total": total}
        if data:
            action: UpdateSiblingsAction = {
                "type": "update_siblings",
                "data": data,
            }
            await self.chat._send_action(action)

    async def _send_exchange_metadata(self) -> None:
        recorder = self._exchange_recorder
        if recorder.record is None:
            return

        data: dict[int, ExchangeMetadata] = {}
        for node_id, message_index in recorder.record.iter_visible_inputs():
            node = recorder.record.nodes[node_id]
            parent = (
                recorder.record.nodes.get(node.parent_id)
                if node.parent_id is not None
                else None
            )
            terminal = node_is_terminal_incomplete(node)
            # The selected input-bearing invalid terminal that is not already
            # a known terminal incomplete position (an ``ok`` or provider
            # ``error`` exchange whose checkpoint is untrusted). Retry is
            # offered whatever its status because Retry is the recovery.
            denied_leaf = (
                not terminal
                and node_id == recorder.record.active_leaf
                and node_denies_typed_followup(node)
            )
            metadata: ExchangeMetadata = {
                "status": node.status,
                "parent_editable": parent is not None and parent.is_checkpoint,
                "retryable": (
                    (node.status in _RETRYABLE_STATUSES or denied_leaf)
                    and parent is not None
                    and parent.is_checkpoint
                    and (
                        recorder.continuation_allowed
                        # A known terminal incomplete row, or the selected
                        # denied leaf, offers Retry/Edit while its
                        # restriction is one an explicit resubmit can
                        # revalidate; ordinary continuation stays blocked.
                        or (
                            (terminal or denied_leaf)
                            and self._can_resubmit_active()
                        )
                    )
                ),
            }
            if terminal:
                metadata["preparation_failed"] = True
            if denied_leaf:
                metadata["follow_up_denied"] = True
            if node.status == "error":
                metadata["error_message"] = project_history_error_message(
                    node.error.message if node.error is not None else None
                )
            data[message_index] = metadata
        if data:
            action: UpdateExchangeMetadataAction = {
                "type": "update_exchange_metadata",
                "data": data,
            }
            await self.chat._send_action(action)

    async def handle_resubmit(
        self,
        message_index: int,
        kind: str,
        *,
        request_id: str | None = None,
    ) -> None:
        recorder = self._exchange_recorder
        if request_id is None or not request_id:
            raise ValueError("Exchange-tree resubmits require a request ID.")
        record = recorder.record
        if record is None:
            raise _ResubmitRejected(
                "unavailable", "No exchange-tree conversation is active"
            )
        try:
            exchange_id = record.exchange_id_for_user_message_index(
                message_index
            )
        except IndexError as error:
            raise _ResubmitIndexRejected("target", str(error)) from error
        await self.resubmit(
            exchange_id,
            kind=kind,
            request_id=request_id,
            message_index=message_index,
        )

    async def handle_navigate(
        self,
        message_index: int,
        direction: str,
        *,
        request_id: str | None = None,
    ) -> None:
        if direction not in ("prev", "next"):
            return
        recorder = self._exchange_recorder
        if request_id is None or not request_id:
            raise ValueError("Exchange-tree navigation requires a request ID.")
        record = recorder.record
        if record is None:
            return

        node_id = record.exchange_id_for_user_message_index(message_index)
        siblings = record.checkpoint_siblings(node_id)
        if node_id not in siblings:
            raise ValueError("The requested position has no valid checkpoint.")
        current_pos = siblings.index(node_id)
        step = -1 if direction == "prev" else 1
        target_pos = current_pos + step
        if target_pos < 0 or target_pos >= len(siblings):
            return
        target = siblings[target_pos]

        leaf = record.checkpoint_leaf(target)
        if leaf is None:
            raise ValueError("The requested position has no valid checkpoint.")
        # A known terminal incomplete leaf is an explicit display
        # destination: browsable view-only, never a continuation checkpoint.
        terminal_leaf = node_is_terminal_incomplete(record.nodes[leaf])
        if not terminal_leaf:
            record.require_checkpoint(leaf)
        recover_model = (
            not terminal_leaf
            and not recorder.source_isolated
            and (
                (recorder.selected_not_sent and not recorder.read_only)
                or recorder.read_only_reason in _RESOLVABLE_RESUBMIT_REASONS
            )
        )
        display_only = terminal_leaf or (
            recorder.read_only and not recover_model
        )
        projection = record.model_copy(deep=True)
        projection.set_active_leaf(leaf)
        node_ids = tuple(projection.path_node_ids())
        rewind_state = _history_plan.preflight_state(
            projection,
            node_ids,
            recorder.rewind_hooks,
            adapter=self.adapter,
            previous_node_ids=tuple(record.path_node_ids()),
            # Every target can be classified before selection. Known
            # incompatible targets remain browsable without model rewind.
            reject_unavailable=False,
            phase="rewind",
        )
        unavailable_model = (
            _history_plan.turns_unavailable_reason(rewind_state) is not None
        )
        if unavailable_model:
            display_only = True
        revalidate_model = recover_model and not unavailable_model
        if display_only:
            # Display-only navigation persists and replays the selected leaf
            # without builtin model rewind. The recorder suppresses later
            # capture at that position; a trusted outgoing position still
            # gets its model-only close capture. App rewind hooks still run.
            rewind_state = tuple(
                planned
                for planned in rewind_state
                if planned[0] not in _MODEL_STATE_KEYS
            )

        # The target position's values come from the preflight copy,
        # before the destructive replay/rewind.
        target_values = _history_plan.resolve_path_values(projection, leaf)

        async with self._destructive_mutation(block_input=True):

            async def send_navigation() -> None:
                # The display replay reads only node content by id, so it
                # does not depend on the record's leaf pointer.
                with _restore_step("replaying the conversation display"):
                    await self._replay_exchange_display(record, node_ids)
                with _restore_step("sending the navigation update"):
                    await self._send_sibling_metadata()
                    await self._send_exchange_metadata()
                    await self.send_history_update()

            await self._rewind_locked(
                record,
                rewind_state,
                leaf,
                save_step="saving the navigation change",
                send=send_navigation,
                target_values=target_values,
                terminal_leaf=terminal_leaf,
                revalidate_model=revalidate_model,
                unavailable_model=unavailable_model,
            )

        if self.on_navigated is not None:
            try:
                await self.on_navigated(record)
            except Exception as exc:
                warnings.warn(f"on_navigated hook failed: {exc}", stacklevel=1)

    async def handle_edit(
        self,
        message_index: int,
        content: str,
        attachments: "list[dict[str, Any]] | None" = None,
        *,
        request_id: str | None = None,
    ) -> None:
        recorder = self._exchange_recorder
        record = recorder.record
        if record is None:
            raise _ResubmitRejected(
                "unavailable", "No exchange-tree conversation is active"
            )
        if request_id is None:
            raise ValueError("Exchange-tree edits require a request ID.")
        try:
            exchange_id = record.exchange_id_for_user_message_index(
                message_index
            )
        except IndexError as error:
            raise _ResubmitIndexRejected("target", str(error)) from error
        replacement = self._replacement_resubmit_input(content, attachments)
        await self.resubmit(
            exchange_id,
            replacement,
            kind="edit",
            request_id=request_id,
            message_index=message_index,
        )

    async def send_navigate(
        self,
        url: str | None,
        active_id: str | None,
        *,
        reload: bool = False,
    ) -> None:
        action: HistoryNavigateAction = {
            "type": "history_navigate",
            "url": url,
            "active_id": active_id,
        }
        if reload:
            action["reload"] = True
        await self.chat._send_action(action)

    async def send_history_update(self) -> None:
        if self.partition is None:
            raise RuntimeError("HistoryController not initialized")
        metas = await self.store.list(self.partition)
        action: HistoryUpdateAction = {
            "type": "history_update",
            "enabled": True,
            "conversations": [m.model_dump(mode="json") for m in metas],
            "active_id": self._active_id_now(),
        }
        if not self._exchange_recorder.continuation_allowed:
            # Emitted for either a record restriction or an ineligible
            # selected position. Only record restrictions carry a reason.
            action["active_read_only"] = True
            reason = self._exchange_recorder.read_only_reason
            if reason is not None:
                action["active_read_only_reason"] = reason
        if self._can_resubmit_active():
            action["active_can_resubmit"] = True
        await self.chat._send_action(action)

    def _can_resubmit_active(self) -> bool:
        """Whether an explicit Retry/Edit may revalidate the selected position.

        True only when the selected leaf is a known terminal incomplete
        submission, or any other input-bearing invalid terminal whose typed
        follow-up is denied, and its valid parent can still be restored: no source
        isolation, no live producer, and no interrupted restriction. A
        recoverable app/model restriction may be revalidated by restoring
        the selected not-sent position's parent.
        """
        recorder = self._exchange_recorder
        if recorder.source_isolated:
            return False
        if recorder.read_only and (
            recorder.read_only_reason not in _RESOLVABLE_RESUBMIT_REASONS
        ):
            return False
        record = recorder.record
        if record is None or record.active_leaf is None:
            return False
        leaf = record.nodes.get(record.active_leaf)
        if leaf is None or not node_denies_typed_followup(leaf):
            return False
        if self.chat._transcript.active_stream_id is not None:
            return False
        parent = (
            record.nodes.get(leaf.parent_id)
            if leaf.parent_id is not None
            else None
        )
        if leaf.parent_id is None or parent is None or not parent.is_checkpoint:
            return False
        try:
            _history_plan.validate_active_path_state(record)
            prefix = record.model_copy(deep=True)
            prefix.set_active_leaf(leaf.parent_id)
            plan = _history_plan.preflight_state(
                prefix,
                tuple(prefix.path_node_ids()),
                recorder.rewind_hooks,
                adapter=self.adapter,
                previous_node_ids=tuple(record.path_node_ids()),
                reject_unavailable=False,
                phase="rewind",
            )
            return _history_plan.turns_unavailable_reason(plan) is None
        except Exception:
            # Metadata must not advertise a parent that strict resubmit
            # preflight would reject; do not capture or alter live state.
            return False


def title_task_done(task: asyncio.Task[None]) -> None:
    if task.cancelled():
        return
    exc = task.exception()
    if exc is not None:
        warnings.warn(f"Background retitle failed: {exc}", stacklevel=1)
