"""The v2 exchange-tree capture owner for one history session.

``_ExchangeRecorder`` owns the v2 record, its single ``asyncio.Lock``, the
capture/restore/rewind hook registries, exact-prefix turn deltas with
snapshot fallback, record and root lifecycle, and persistence/bookmark
state. Restore/rewind
*planning* lives in ``_history_plan`` as pure functions; this class only
executes what those functions plan, and keeps ``_restore_turns`` because
it writes adapter turns.

``HistoryController`` (in ``_history``) re-enters the one lock via
``_exchange_mutation``.
"""

from __future__ import annotations

import asyncio
import inspect
import traceback
import warnings
from contextlib import contextmanager
from typing import (
    TYPE_CHECKING,
    Any,
    Callable,
    Literal,
    Mapping,
    Protocol,
    cast,
)

from pydantic import JsonValue

from ._chat_transcript import TranscriptEntry
from ._chat_types import ReadOnlyReason, StoredMessage
from ._history_client import TurnsAdapter
from ._history_plan import (
    CaptureContext,
    CaptureHook,
    CaptureReason,
    RestoreHook,
    RewindHook,
    StatePathContext,
    canonical_turns,
    canonical_values,
    latest_system_prompt,
    materialize_restore_turns,
    sparse_snapshot_entry,
    turn_entry_kind,
)
from ._history_store import ConversationPartition, ConversationStore
from ._history_title import fallback_title_from_text
from ._history_types import (
    HISTORY_ERROR_GENERIC,
    HISTORY_ERROR_NOT_SENT,
    SYSTEM_PROMPT_STATE_KEY,
    TURNS_STATE_KEY,
    VALUES_STATE_KEY,
    CapturedMessage,
    ConversationRecordV2,
    ExchangeNode,
    StateEntry,
    TurnDict,
    new_conversation_record_v2,
    node_denies_typed_followup,
    node_is_terminal_incomplete,
)

if TYPE_CHECKING:
    from ._chat import Chat


class _ModelCaptureError(RuntimeError):
    """Built-in model-state capture failed without committing state."""


def _warn_values_capture_failed(node_id: str, error: BaseException) -> None:
    # Developer diagnostics only: automatic capture failure warns but
    # completes, with no new user-notification policy.
    details = "".join(
        traceback.format_exception(type(error), error, error.__traceback__)
    )
    warnings.warn(
        "Automatic app-state values capture failed at exchange "
        f"{node_id!r}: a `@chat.history.on_save` callback raised. "
        "Previously recorded values for this exchange are kept if there "
        "are any; otherwise the position may not be restorable.\n"
        f"{details}",
        stacklevel=3,
    )


def _turn_text(turn: TurnDict) -> str:
    """The text a serialized turn carries, joined across its text parts.

    Reads chatlas ``contents`` (``content_type: "text"``), a plain string
    ``content``, and a ``content`` list of ``{"type": "text"}`` parts. A
    client whose turns spell text another way never matches, which leaves a
    Stop at that client uncertified rather than guessed.
    """

    def text_parts(parts: list[Any], kind_key: str) -> str:
        return "\n".join(
            str(part.get("text", ""))
            for part in parts
            if isinstance(part, dict) and part.get(kind_key) == "text"
        )

    contents = turn.get("contents")
    if isinstance(contents, list):
        return text_parts(contents, "content_type")
    content = turn.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return text_parts(content, "type")
    return ""


def _is_blank(text: str) -> bool:
    return text == "" or text.isspace()


def _has_children(record: ConversationRecordV2, node_id: str) -> bool:
    # State inherits via parent_id even when the stored reverse link is missing.
    return bool(record.nodes[node_id].children) or any(
        node.parent_id == node_id for node in record.nodes.values()
    )


class RecorderHost(Protocol):
    """The host surface ``_ExchangeRecorder`` reads from its controller.

    Declares exactly the members the recorder uses: the turns adapter, the
    active partition, the store, the chat (for capture-callback suspension
    during display replay), app-state save callbacks, active-id access and
    publish, conversation-id allocation, title publication, and
    ``send_history_update``. Any test double for the recorder's host must
    provide all of them; there are no optional fallbacks.
    """

    adapter: TurnsAdapter
    partition: ConversationPartition | None
    store: ConversationStore
    chat: Chat
    _save_callbacks: list[Callable[[dict[str, Any]], None]]

    def _active_id_now(self) -> str | None: ...

    def _set_title(self, title: str | None) -> None: ...

    def _allocate_conversation_id(self) -> str: ...

    async def _publish_active_id(
        self, record: ConversationRecordV2
    ) -> bool: ...

    async def send_history_update(self) -> None: ...


class _ExchangeRecorder:
    def __init__(self, host: RecorderHost) -> None:
        self._host = host
        self.record: ConversationRecordV2 | None = None
        self._stream_exchanges: dict[str, str] = {}
        # The producing role of each open stream, keyed like
        # ``_stream_exchanges``: ``stream_finished`` only receives the
        # stream id, and the node alone cannot identify the role, because
        # an out-of-band append can land after the stream shell in a
        # pending node's messages.
        self._stream_roles: dict[str, str] = {}
        # How many client turns the model held when each exchange's input was
        # admitted, keyed by exchange id. A cancelled exchange is certified
        # as a checkpoint only if the client's turns after this context open
        # with the accepted input (see ``_stopped_tail_matches``).
        self._admitted_turns: dict[str, int] = {}
        self.lock = asyncio.Lock()
        # The one staged submission slot for the active record: the
        # controller stages, prepares, and then either admits or finishes
        # it while owning the record lock, so at most one staged submission
        # is ever in flight. Admission/failure consumes the slot, so one
        # staged submission is admitted exactly once.
        self._staged_input: tuple[str, StoredMessage] | None = None
        self._capture_hooks: dict[str, CaptureHook] = {}
        self._restore_hooks: dict[str, RestoreHook] = {}
        self._rewind_hooks: dict[str, RewindHook] = {}
        self._active_id_published_for: ConversationRecordV2 | None = None
        self._source_isolated = False
        # Ephemeral flag for the loaded record (never a saved field): a
        # restored record whose saved model context is unavailable is
        # view-only. Captures and message mutations are suppressed so
        # close/switch/New cannot replace the saved context with cleared
        # live turns. An interrupted viewer also cannot write its source.
        self._read_only: bool = False
        self._read_only_reason: ReadOnlyReason | None = None
        if (
            isinstance(host.adapter, TurnsAdapter)
            and host.adapter.has_system_prompt()
        ):
            self._register_capture_hook(
                SYSTEM_PROMPT_STATE_KEY, self._capture_system_prompt
            )
            self._register_restore_hook(
                SYSTEM_PROMPT_STATE_KEY, self._restore_system_prompt
            )
            self._register_rewind_hook(
                SYSTEM_PROMPT_STATE_KEY, self._rewind_system_prompt
            )
        self._register_capture_hook(TURNS_STATE_KEY, self._capture_turns)
        self._register_restore_hook(TURNS_STATE_KEY, self._restore_turns)
        self._register_rewind_hook(TURNS_STATE_KEY, self._restore_turns)
        # Application values capture through the same state lifecycle, even
        # without a model client; they own no restore/rewind hook because
        # they are delivered to on_restore callbacks rather
        # than applied to the client.
        self._register_capture_hook(VALUES_STATE_KEY, self._capture_values)

    @property
    def read_only(self) -> bool:
        """Whether the record has a conversation-wide restriction.

        This is separate from the selected position's continuation eligibility.
        A verified model and app restore may resolve its corresponding
        restriction; source-isolated views stay restricted.
        """
        return self._read_only

    @property
    def selected_not_sent(self) -> bool:
        record = self.record
        if record is None or record.active_leaf is None:
            return False
        node = record.nodes.get(record.active_leaf)
        return node is not None and node_is_terminal_incomplete(node)

    @property
    def selected_invalid_input(self) -> bool:
        """Whether the selected leaf is an input-bearing invalid terminal.

        Independent of ``status`` and ``not_sent``: an accepted input with an
        ``invalid`` checkpoint is a displayed exchange the live model is not
        known to hold, so ordinary typed follow-up is denied (R's rule). An
        inputless invalid position is not covered. See
        :func:`node_denies_typed_followup`.
        """
        record = self.record
        if record is None or record.active_leaf is None:
            return False
        node = record.nodes.get(record.active_leaf)
        return node is not None and node_denies_typed_followup(node)

    @property
    def continuation_allowed(self) -> bool:
        """Whether the selected view may admit or capture new work."""
        return not (
            self._read_only
            or self._source_isolated
            or self.selected_not_sent
            or self.selected_invalid_input
        )

    @property
    def read_only_reason(self) -> ReadOnlyReason | None:
        """Why the loaded record is view-only; ``None`` while writable."""
        return self._read_only_reason

    @property
    def restore_hooks(self) -> Mapping[str, RestoreHook]:
        """The restore hook registry, exposed read-only for preflights."""
        return self._restore_hooks

    @property
    def rewind_hooks(self) -> Mapping[str, RewindHook]:
        """The rewind hook registry, exposed read-only for preflights."""
        return self._rewind_hooks

    def _register_capture_hook(self, name: str, hook: CaptureHook) -> None:
        self._capture_hooks[name] = hook

    def _register_restore_hook(self, name: str, hook: RestoreHook) -> None:
        self._restore_hooks[name] = hook

    def _register_rewind_hook(self, name: str, hook: RewindHook) -> None:
        self._rewind_hooks[name] = hook

    def _capture_system_prompt(self, _context: CaptureContext) -> StateEntry:
        prompt = self._host.adapter.get_system_prompt()
        if prompt is None:
            prompt = ""
        return StateEntry(
            kind="system_prompt", version=1, mode="snapshot", data=prompt
        )

    def _capture_values(
        self,
        context: CaptureContext,
        *,
        record: ConversationRecordV2 | None = None,
    ) -> StateEntry | None:
        """Run ``on_save`` and serialize a detached, sparse values entry."""
        record = self.record if record is None else record
        assert record is not None
        data = canonical_values(self._run_save_callbacks())
        return sparse_snapshot_entry(
            record,
            context.node_id,
            VALUES_STATE_KEY,
            data,
            is_effective=lambda entry: entry is not None,
            kind="values",
            # A path without any entry resolves to {}.
            default_entry=StateEntry(
                kind="values", version=1, mode="snapshot", data={}
            ),
        )

    def _run_save_callbacks(self) -> dict[str, Any]:
        from shiny import reactive

        values: dict[str, Any] = {}
        with reactive.isolate():
            for callback in self._host._save_callbacks:
                callback(values)
        return values

    def _restore_system_prompt(self, context: StatePathContext) -> None:
        entry = latest_system_prompt(context.entries)
        if entry is not None:
            self._host.adapter.set_system_prompt(cast(str, entry.data))

    def _rewind_system_prompt(self, context: StatePathContext) -> None:
        if context.previous_entries is None:
            raise RuntimeError(
                "The recorded source path is required before rewind."
            )
        target = latest_system_prompt(context.entries)
        # Compare saved paths, not the live prompt or the node-close capture:
        # an on_restore override must survive a same-prompt rewind.
        previous = latest_system_prompt(context.previous_entries)
        if target is not None and (
            previous is None or target.data != previous.data
        ):
            self._host.adapter.set_system_prompt(cast(str, target.data))

    def _turns_path_context(
        self, record: ConversationRecordV2, node_id: str
    ) -> StatePathContext:
        """The root-to-``node_id`` turn entries as a restore context."""
        path_ids = [node_id]
        parent_id = record.nodes[node_id].parent_id
        while parent_id is not None:
            path_ids.append(parent_id)
            parent_id = record.nodes[parent_id].parent_id
        path = tuple(reversed(path_ids))
        return StatePathContext(
            conversation_id=record.id,
            active_leaf=node_id,
            node_ids=path,
            entries=tuple(
                (path_id, record.nodes[path_id].state[TURNS_STATE_KEY])
                for path_id in path
                if TURNS_STATE_KEY in record.nodes[path_id].state
            ),
        )

    def _capture_turns(
        self,
        context: CaptureContext,
        *,
        record: ConversationRecordV2 | None = None,
    ) -> StateEntry:
        """Capture live turns as an exact-prefix delta or a full snapshot.

        The prefix baseline is the parent node's effective recorded
        context on this branch, compared per turn as canonical JSON. An
        unchanged context records an empty delta; a rewrite or a
        missing/incompatible baseline records a full snapshot.
        """
        adapter = self._host.adapter
        turns, turn_canonicals = canonical_turns(adapter.get_turns_json())
        record = self.record if record is None else record
        assert record is not None
        kind = turn_entry_kind(adapter)
        node = record.nodes[context.node_id]

        # The baseline is the parent's effective context on this branch.
        baseline: list[dict[str, Any]] | None = None
        if node.parent_id is not None:
            parent_context = self._turns_path_context(record, node.parent_id)
            if parent_context.entries:
                baseline_turns, baseline_unavailable = (
                    materialize_restore_turns(parent_context, adapter=adapter)
                )
                if baseline_unavailable is None:
                    baseline = baseline_turns

        mode: Literal["delta", "snapshot"] = "snapshot"
        data = cast(JsonValue, turns)
        if baseline is not None:
            _, baseline_canonicals = canonical_turns(baseline)
            prefix = len(baseline_canonicals)
            if turn_canonicals[:prefix] == baseline_canonicals:
                mode = "delta"
                data = cast(JsonValue, turns[prefix:])
        return StateEntry(kind=kind, version=1, mode=mode, data=data)

    def _validate_model_state(self) -> None:
        try:
            canonical_turns(self._host.adapter.get_turns_json())
            if SYSTEM_PROMPT_STATE_KEY in self._capture_hooks:
                self._host.adapter.get_system_prompt()
        except Exception as error:
            raise _ModelCaptureError(str(error)) from error

    def _builtin_capture(self, hook: CaptureHook) -> str | None:
        if not inspect.ismethod(hook) or hook.__self__ is not self:
            return None
        for key, function in (
            (TURNS_STATE_KEY, _ExchangeRecorder._capture_turns),
            (SYSTEM_PROMPT_STATE_KEY, _ExchangeRecorder._capture_system_prompt),
            (VALUES_STATE_KEY, _ExchangeRecorder._capture_values),
        ):
            if hook.__func__ is function:
                return key
        return None

    def _requires_app_capture(self) -> bool:
        return (
            bool(self._host._save_callbacks)
            or self._builtin_capture(self._capture_hooks[VALUES_STATE_KEY])
            != VALUES_STATE_KEY
        ) or any(
            key
            not in (TURNS_STATE_KEY, SYSTEM_PROMPT_STATE_KEY, VALUES_STATE_KEY)
            for key in self._capture_hooks
        )

    @staticmethod
    def _state_capture_target(
        record: ConversationRecordV2, node_id: str
    ) -> ExchangeNode:
        if _has_children(record, node_id):
            raise AssertionError(
                f"Cannot capture state on exchange {node_id!r} with children."
            )
        return record.nodes[node_id]

    def _note_admitted_context(self, exchange_id: str) -> None:
        """Remember the model context an exchange was admitted against.

        Without it, Stop cannot tell the producer's turns from the parent's,
        so the exchange is not certified (fail closed).
        """
        try:
            self._admitted_turns[exchange_id] = len(
                self._host.adapter.get_turns_json()
            )
        except Exception:
            self._admitted_turns.pop(exchange_id, None)

    def _stopped_tail_matches(
        self, exchange_id: str, node: ExchangeNode
    ) -> bool:
        """Whether a cancelled exchange's client tail proves its outcome.

        The turns after the admitted context must open with the accepted
        input and end with an assistant turn. A stream that was never pulled
        (the parent context alone) or a client the producer rewrote does not
        match; the node then stays display-only, which is not an error. The
        input is correlated with the stored exchange input, never inferred
        from the displayed content, and no turn is ever fabricated.
        """
        admitted = self._admitted_turns.get(exchange_id)
        if admitted is None or node.input is None:
            return False
        try:
            turns = self._host.adapter.get_turns_json()
        except Exception as error:
            raise _ModelCaptureError(str(error)) from error
        if len(turns) < admitted + 2:
            return False
        sent, last = turns[admitted], turns[-1]
        if sent.get("role") != "user" or last.get("role") != "assistant":
            return False
        sent_text, accepted = _turn_text(sent), node.input.content
        if _is_blank(accepted):
            # An attachment-only input: chatlas records blank text as a
            # placeholder, so only the blankness itself can be correlated.
            return _is_blank(sent_text) or sent_text == "[empty string]"
        return sent_text == accepted

    async def capture_state_locked(
        self,
        node_id: str,
        reason: CaptureReason,
        *,
        model_only: bool = False,
        app_only: bool = False,
        strict: bool = True,
        record: ConversationRecordV2 | None = None,
    ) -> bool:
        record = self.record if record is None else record
        assert record is not None
        if not self.continuation_allowed:
            return False
        node = self._state_capture_target(record, node_id)
        # Hooks build fresh entries; commit the frame only after all succeed.
        state = dict(node.state)
        context = CaptureContext(node_id=node_id, reason=reason)
        for name, hook in self._capture_hooks.items():
            is_model = name in (TURNS_STATE_KEY, SYSTEM_PROMPT_STATE_KEY)
            if (model_only and not is_model) or (app_only and is_model):
                continue
            builtin = self._builtin_capture(hook)
            try:
                if builtin == TURNS_STATE_KEY:
                    entry = self._capture_turns(context, record=record)
                elif builtin == VALUES_STATE_KEY:
                    entry = self._capture_values(context, record=record)
                else:
                    entry = hook(context)
            except Exception as error:
                if builtin in (TURNS_STATE_KEY, SYSTEM_PROMPT_STATE_KEY):
                    raise _ModelCaptureError(str(error)) from error
                if name != VALUES_STATE_KEY or strict:
                    raise
                _warn_values_capture_failed(node_id, error)
                return False
            if inspect.isawaitable(entry):
                entry = await entry
            if entry is None:
                state.pop(name, None)
            else:
                # Builtins already validate and detach their fresh payloads.
                # Overrides/wrappers/custom hooks cannot borrow that trust.
                state[name] = (
                    entry
                    if builtin is not None
                    else StateEntry.model_validate(
                        canonical_values(entry.model_dump(mode="python"))
                    )
                )
        node.state = state
        return True

    async def _restore_turns(self, context: StatePathContext) -> None:
        if context.prepared_turns is None:
            raise RuntimeError("Turns must be materialized before restore.")
        turns = context.prepared_turns
        adapter = self._host.adapter
        if context.turns_unavailable:
            adapter.set_turns_json([])
            return
        adapter.set_turns_json(cast(list[TurnDict], turns))

    def install_restored_record(
        self,
        record: ConversationRecordV2,
        *,
        read_only: bool = False,
        source_isolated: bool = False,
        read_only_reason: ReadOnlyReason = "model_unavailable",
    ) -> None:
        self.record = record
        self._source_isolated = source_isolated
        self._stream_exchanges.clear()
        self._stream_roles.clear()
        self._admitted_turns.clear()
        self._active_id_published_for = None
        self._read_only = read_only
        self._read_only_reason = read_only_reason if read_only else None

    def mark_read_only(self, reason: ReadOnlyReason) -> None:
        """Make the installed record view-only for a record-level reason."""
        assert self.record is not None
        if not self._read_only:
            self._read_only = True
            self._read_only_reason = reason

    def clear_read_only(self) -> None:
        """Clear a record restriction after a verified model and app restore.

        Source-isolated, interrupted, and live-producer protections are never
        cleared by browsing or explicit resubmission.
        """
        self._read_only = False
        self._read_only_reason = None

    async def _new_record(self, *, title: str) -> ConversationRecordV2:
        return new_conversation_record_v2(
            title=title,
            id=self._host._allocate_conversation_id(),
            client_info={
                str(key): str(value)
                for key, value in self._host.adapter.client_info().items()
            },
        )

    async def _content_exchange(
        self, exchange_id: str | None
    ) -> tuple[str | None, bool]:
        if self.record is None:
            if exchange_id is not None:
                return None, False
            self.record = await self._new_record(title="New chat")
            return self.record.active_leaf, True
        if exchange_id is not None:
            return (
                exchange_id if exchange_id in self.record.nodes else None,
                False,
            )
        return self.record.open_inputless_exchange(), False

    def stage_input_locked(
        self,
        exchange_id: str,
        parent_id: str,
        message: StoredMessage,
    ) -> None:
        """Record one valid edited/retried submission before preparation.

        Synchronous and infallible: the staged node becomes an ordinary
        exchange under the target's valid parent (and the selected
        position) as soon as the request is validated, before the pending
        projection and before any fallible work — the first durable put,
        the outgoing close capture, the rewind, and the restore. The same
        node is later either admitted exactly once through
        :meth:`accepted_input` or finished as a known terminal incomplete
        position by :meth:`fail_staged_input_locked`. Staging records
        intent; it runs no capture hook and is therefore allowed under a
        resolvable view-only restriction. The caller owns the first put
        explicitly, so a storage failure there is handled like any other
        preparation failure of the same staged node.
        """
        assert self.record is not None
        if self._staged_input is not None:
            raise RuntimeError(
                "A staged submission is already awaiting preparation."
            )
        self.record.open_exchange(exchange_id, message, parent_id=parent_id)
        self._staged_input = (exchange_id, message.model_copy(deep=True))

    async def fail_staged_input_locked(
        self,
        exchange_id: str,
    ) -> None:
        """Attach the safe pre-admission failure outcome to a staged node.

        The staged submission is finished as a sanitized "message not
        sent" error with an explicitly invalid checkpoint. The failed
        position is display-only for app state: it records no values of
        its own and never invokes ``on_restore``. The staged slot is
        consumed, so the failed attempt can never be re-admitted; an
        intentional Retry stages a new sibling.
        """
        record = self.record
        assert record is not None
        if self._staged_input is not None and self._staged_input[0] == (
            exchange_id
        ):
            self._staged_input = None
        record.finish_exchange(exchange_id, "error", HISTORY_ERROR_NOT_SENT)
        node = record.nodes[exchange_id]
        node.checkpoint = "invalid"
        node.not_sent = True
        await self.persist_record_locked()

    def reset(self) -> None:
        self.record = None
        self._stream_exchanges.clear()
        self._stream_roles.clear()
        self._staged_input = None
        self._active_id_published_for = None
        self._admitted_turns.clear()
        self._read_only = False
        self._source_isolated = False
        self._read_only_reason = None

    @contextmanager
    def suspend_capture(self):
        transcript = self._host.chat._transcript
        transcript.set_capture_callbacks(
            on_accepted_input=None,
            on_message_committed=None,
            on_stream_started=None,
            on_stream_updated=None,
            on_stream_finished=None,
        )
        try:
            yield
        finally:
            transcript.set_capture_callbacks(
                on_accepted_input=self.accepted_input,
                on_message_committed=self.message_committed,
                on_stream_started=self.stream_started,
                on_stream_updated=self.stream_updated,
                on_stream_finished=self.stream_finished,
            )

    @property
    def source_isolated(self) -> bool:
        return self._source_isolated

    async def flush_pending(self) -> bool:
        """Capture model-only changes at a coherent completed position."""
        async with self.lock:
            if self._stream_exchanges:
                return False
            return await self.save_current_locked()

    async def persist_record_locked(self) -> None:
        record = self.record
        assert record is not None
        record_id = record.id
        partition = self._host.partition
        assert partition is not None
        if self._source_isolated:
            return
        # A custom store may retain its argument. Never hand it the working
        # record: later chunks and metadata edits must not move a checkpoint.
        snapshot = record.model_copy(deep=True)
        if (
            snapshot.nodes[snapshot.root_id].status == "pending"
            and snapshot.root_id in self._stream_exchanges.values()
        ):
            return
        for node in snapshot.nodes.values():
            # Classify legacy data by the documented default when rewriting it.
            # State on unfinished ancestors remains structural/recoverable data,
            # never evidence that the ancestor is a selectable checkpoint.
            node.checkpoint = node.checkpoint_state
            if not self._read_only and node.status == "pending":
                node.messages.clear()
        await self._host.store.put(partition, snapshot)
        if self.record is record:
            for node in record.nodes.values():
                if node.checkpoint is None:
                    node.checkpoint = node.checkpoint_state
        # Publish the title only once the store write has succeeded, so a
        # failed first save leaves the public title unset.
        still_active = (
            self.record is record and self._host._active_id_now() == record_id
        )
        if still_active:
            self._host._set_title(record.title)
        if still_active and self._active_id_published_for is not record:
            published = await self._host._publish_active_id(record)
            if published:
                self._active_id_published_for = record

    def _capture_app_state(self) -> bool:
        """Capture the active exchange's values without partially changing state."""
        assert self.record is not None
        if not self.continuation_allowed:
            return False
        node_id = self.record.active_leaf
        assert node_id is not None
        node = self._state_capture_target(self.record, node_id)
        try:
            entry = self._capture_values(
                CaptureContext(node_id=node_id, reason="node_close")
            )
        except Exception as error:
            _warn_values_capture_failed(node_id, error)
            return False
        if entry is None:
            node.state.pop(VALUES_STATE_KEY, None)
        else:
            node.state[VALUES_STATE_KEY] = entry
        return True

    async def save_current(self) -> bool:
        # The public save is the explicit one: callback and payload
        # failures raise to the caller instead of warning.
        async with self.lock:
            return await self.save_current_locked(strict=True)

    async def save_current_locked(self, *, strict: bool = False) -> bool:
        if (
            self.record is None
            or self._host.partition is None
            or not self.continuation_allowed
        ):
            return False
        leaf = self.record.active_leaf
        assert leaf is not None
        if self.record.nodes[leaf].status == "pending":
            if (
                leaf != self.record.root_id
                or not self.record.nodes[leaf].is_checkpoint
                or leaf in self._stream_exchanges.values()
            ):
                return False
            # An empty draft root can be explicitly saved; unlike a streamed
            # inputless root it has no response in flight.
        node = self.record.nodes[leaf]
        if not node.is_checkpoint:
            return False
        if not _has_children(self.record, leaf):
            await self.capture_state_locked(
                leaf, "node_close", model_only=not strict
            )
        elif strict:
            # Explicit save still notifies the app, but persists this position
            # as recorded rather than storing any live state on it.
            self._run_save_callbacks()
        self._close_root_if_inactive()
        await self.persist_record_locked()
        return True

    async def _persist_invalid_terminal_locked(self, node_id: str) -> bool:
        """Best-effort write of a terminal whose model capture just failed.

        Any display already reached the browser, so the store keeps the
        finished outcome, the retained reply and the ``invalid`` checkpoint
        rather than a ``pending`` shell whose messages persistence drops.
        The caller re-raises its capture error afterwards: a failure here
        only warns, so it never replaces that error, and the checkpoint
        stays ``invalid``. Returns whether the write succeeded.
        """
        try:
            await self.persist_record_locked()
        except Exception as error:
            warnings.warn(
                "Chat history could not save the invalid terminal of "
                f"exchange {node_id!r} after its model capture failed; "
                "the displayed reply may be missing after a reload: "
                f"{type(error).__name__}: {error}",
                stacklevel=3,
            )
            return False
        return True

    def exchange_is_pending(self, exchange_id: str | None) -> bool:
        """Whether an exchange is still waiting for its real response.

        A complete assistant append that finds its exchange pending is
        retained display, not a response completion, so the chat must not
        schedule response settlement for it.
        """
        record = self.record
        if record is None or exchange_id is None:
            return False
        node = record.nodes.get(exchange_id)
        return node is not None and node.status == "pending"

    async def conclude_without_producer(
        self, exchange_id: str | None, *, failed: bool = False
    ) -> bool:
        """Settle a handler's pending exchange that no producer will answer.

        Python's counterpart of R's ``dispatch_slash()`` conclusion: the handler
        returned, nothing is streaming into the exchange, and the retained
        complete appends (in commit order) are the whole reply. Model state
        is captured as the pre-reply append used to, the node becomes a
        ``candidate``/``valid`` checkpoint, and the caller schedules the usual
        response settlement. Returns whether the exchange was concluded.

        An exchange that retained no message stays pending: a handler that
        answers later, outside its own run, keeps the exchange as that
        reply's home, as it did before handler-return conclusion existed.

        ``failed`` concludes the exchange of a handler that raised, as R's
        ``on_response_error`` does: an ``error`` outcome with the generic safe
        message and whatever complete appends the handler retained, even
        none, because a handler that failed will not answer later.

        A capture failure still finishes the exchange (``ok``, or ``error``
        for a failed handler) and marks its checkpoint ``invalid`` before
        re-raising, so the outcome stays truthful and the caller can publish
        the denial through the usual response settlement. A capture
        ``Exception`` (not cancellation) also persists that terminal with
        its retained display, best-effort, before it propagates.
        """
        async with self.lock:
            if (
                self.record is None
                or exchange_id is None
                or self._host.partition is None
                or not self.continuation_allowed
            ):
                return False
            node = self.record.nodes.get(exchange_id)
            if (
                node is None
                or node.status != "pending"
                or node.input is None
                or _has_children(self.record, exchange_id)
                # A producer registered against this exchange, even one
                # whose transcript stream just closed, settles it itself.
                or exchange_id in self._stream_exchanges.values()
                or (not failed and not node.messages)
            ):
                return False
            status: Literal["ok", "error"] = "error" if failed else "ok"
            error = HISTORY_ERROR_GENERIC if failed else None
            try:
                await self.capture_state_locked(
                    exchange_id, "node_close", model_only=True
                )
            except Exception:
                self.record.finish_exchange(exchange_id, status, error)
                node.checkpoint = "invalid"
                self._admitted_turns.pop(exchange_id, None)
                await self._persist_invalid_terminal_locked(exchange_id)
                raise
            except BaseException:
                # Cancellation: finish in memory only, adding no store work.
                self.record.finish_exchange(exchange_id, status, error)
                node.checkpoint = "invalid"
                raise
            self.record.finish_exchange(exchange_id, status, error)
            self._admitted_turns.pop(exchange_id, None)
            node.checkpoint = (
                "candidate" if self._requires_app_capture() else "valid"
            )
            await self.persist_record_locked()
            return True

    async def response_settled(self) -> bool:
        """Persist settlement and report whether a write occurred, not reliability."""
        async with self.lock:
            if (
                self.record is None
                or self._host.partition is None
                or not self.continuation_allowed
            ):
                return False
            leaf = self.record.active_leaf
            assert leaf is not None
            node = self.record.nodes[leaf]
            if node.status == "pending" or node.checkpoint_state == "invalid":
                return False
            if node.is_checkpoint and self._requires_app_capture():
                return False
            try:
                reliable = not self._requires_app_capture() or (
                    not _has_children(self.record, leaf)
                    and await self.capture_state_locked(
                        leaf, "node_close", app_only=True
                    )
                )
            except Exception as error:
                _warn_values_capture_failed(leaf, error)
                reliable = False
            node.checkpoint = "valid" if reliable else "invalid"
            self.record.response_count += 1
            await self.persist_record_locked()
            return True

    async def rename_active_locked(self, conv_id: str, title: str) -> bool:
        if (
            self.record is None
            or self.record.id != conv_id
            or self._host.partition is None
        ):
            return False
        if self._source_isolated:
            raise RuntimeError(
                "Cannot rename an interrupted read-only conversation."
            )
        self.record.title = title
        self.record.title_source = "user"
        await self.persist_record_locked()
        return True

    async def retitle_active_locked(
        self, target: ConversationRecordV2, title: str
    ) -> bool:
        """Apply an LLM-generated title to the active record.

        Returns False without mutating when the active record moved on,
        the user renamed mid-call, or there is no partition to persist
        into — the controller's under-lock re-check lives here, so the
        record mutation stays recorder-owned.
        """
        if (
            self._source_isolated
            or self.record is not target
            or target.title_source == "user"
            or self._host.partition is None
        ):
            return False
        target.title = title
        target.title_source = "llm"
        await self.persist_record_locked()
        return True

    async def persist_active_leaf_locked(
        self, record: ConversationRecordV2, leaf: str
    ) -> None:
        """Move the active leaf and persist, as one recorder-owned step."""
        assert record is self.record
        record.require_checkpoint(leaf)
        record.set_active_leaf(leaf)
        await self.persist_record_locked()

    async def bookmark_pointer(
        self, record: ConversationRecordV2 | None = None
    ) -> tuple[str, str] | None:
        """Return one atomic pointer snapshot for a live v2 record."""
        async with self.lock:
            active = self.record
            if (
                active is None
                or active.active_leaf is None
                or (record is not None and active is not record)
            ):
                return None
            return active.id, active.active_leaf

    async def settle_bookmark_state_id(
        self, conversation_id: str, node_id: str, state_id: str
    ) -> tuple[bool, str | None]:
        """Persist a bookmark URL only when its pointer is still active.

        The returned state id is safe to delete: it is either the replaced URL
        after a successful update or the newly minted stale URL.
        """
        async with self.lock:
            record = self.record
            if (
                self._source_isolated
                or record is None
                or record.id != conversation_id
                or record.active_leaf != node_id
            ):
                return False, state_id

            old_state_id = record.bookmark_state_id
            old_node_id = record.bookmark_node_id
            record.bookmark_state_id = state_id
            record.bookmark_node_id = node_id
            try:
                await self.persist_record_locked()
            except BaseException:
                record.bookmark_state_id = old_state_id
                record.bookmark_node_id = old_node_id
                raise
            return True, old_state_id if old_state_id != state_id else None

    def mark_active_id_published(self, record: ConversationRecordV2) -> None:
        if self.record is record and self._host._active_id_now() == record.id:
            self._active_id_published_for = record

    def _close_root_if_inactive(self) -> None:
        assert self.record is not None
        root_id = self.record.root_id
        if (
            self.record.nodes[root_id].status == "pending"
            and self.record.nodes[root_id].is_checkpoint
            and root_id not in self._stream_exchanges.values()
        ):
            self.record.finish_exchange(root_id, "ok", None)

    async def accepted_input(
        self,
        exchange_id: str,
        message: StoredMessage,
        commit: Callable[[], None],
    ) -> None:
        """Commit both input owners after model capture, before persistence."""
        if self._host.partition is None:
            commit()
            return
        chat = self._host.chat
        while True:
            async with self.lock:
                staged = (
                    self._staged_input is not None
                    and self._staged_input[0] == exchange_id
                )
                # Settlements are queued right after the hook that finishes
                # an exchange releases this lock, so an empty queue seen
                # under the lock means every finished exchange is already
                # settled. A staged input runs inside a destructive mutation
                # that drained the pump on entry.
                if staged or not chat._response_settlement_owed():
                    await self._accepted_input_locked(
                        exchange_id, message, commit
                    )
                    return
            # Wait with the lock released: the pump's consumers take it.
            if not await chat._await_response_settlements_before_input():
                raise RuntimeError(
                    "Cannot accept user input: the chat was destroyed."
                )
            if chat._destructive_history_blocks_input:
                raise RuntimeError(
                    "Cannot accept user input while switching conversations."
                )

    async def _accepted_input_locked(
        self,
        exchange_id: str,
        message: StoredMessage,
        commit: Callable[[], None],
    ) -> None:
        """Admit input with ``self.lock`` held and no settlement owed."""
        if not self.continuation_allowed:
            if self.selected_not_sent:
                # Selection may have changed after Chat's admission check.
                raise RuntimeError("Cannot admit input at a not-sent position.")
            if self.selected_invalid_input:
                raise RuntimeError(
                    "Cannot admit input at an invalid-checkpoint position."
                )
            if (
                self._staged_input is not None
                and self._staged_input[0] == exchange_id
            ):
                # Never commit only the transcript of a staged input.
                raise RuntimeError(
                    "Cannot admit a staged input into a read-only conversation."
                )
            commit()
            return
        staged = self._staged_input
        if staged is not None and staged[0] == exchange_id:
            self._staged_input = None
            await self._admit_staged_input_locked(
                exchange_id, staged[1], commit
            )
            return
        if self.record is not None and exchange_id in self.record.nodes:
            # A consumed staged ID (or any recorded node) must never be
            # admitted again: reject before any capture, commit, or
            # accepted-input signal.
            raise RuntimeError(
                f"Exchange {exchange_id!r} was already admitted."
            )
        created = False
        if self.record is None:
            title = fallback_title_from_text(message.content)
            self.record = await self._new_record(title=title)
            created = True
        record = self.record
        is_first_input = not any(
            node.input is not None for node in record.nodes.values()
        )
        start_id = record.active_leaf
        assert start_id is not None
        start = record.nodes[start_id]
        path_ids = record.path_node_ids()
        capture_on_child = _has_children(record, start_id)
        capture_start = (
            is_first_input
            and start.is_checkpoint
            and start_id not in self._stream_exchanges.values()
        )
        try:
            if capture_on_child:
                # Opening the child first changes tree links and selection.
                # Keep those changes off the live tree until capture succeeds.
                nodes = dict(record.nodes)
                for node_id in path_ids:
                    nodes[node_id] = nodes[node_id].model_copy()
                nodes[start_id].children = list(start.children)
                staged = record.model_copy(update={"nodes": nodes})
                staged.open_exchange(exchange_id, message)
                await self.capture_state_locked(
                    exchange_id,
                    "node_close",
                    model_only=not capture_start,
                    strict=not capture_start,
                    record=staged,
                )
                record.nodes = staged.nodes
                record.active_leaf = staged.active_leaf
                record.next_node_seq = staged.next_node_seq
                record.updated_at = staged.updated_at
            elif capture_start:
                # Capture model and app state together with one on_save.
                captured = await self.capture_state_locked(
                    start_id,
                    "root_close"
                    if start_id == record.root_id
                    else "node_close",
                    strict=False,
                )
                self._close_root_if_inactive()
                if not captured and not start.state:
                    # No saved starting frame: this position cannot serve
                    # as a rewind destination for editing/retrying input 1.
                    start.checkpoint = "invalid"
            elif not start.is_checkpoint:
                # Validate admission without promoting an unresolved predecessor.
                self._validate_model_state()
            else:
                await self.capture_state_locked(
                    start_id, "node_close", model_only=True
                )
        except BaseException:
            if created:
                self.record = None
            raise
        # Interior first-input capture didn't recapture the starting
        # checkpoint, but an eligible draft root can still be closed.
        if capture_start and capture_on_child:
            self._close_root_if_inactive()
        for node_id in path_ids:
            node = record.nodes[node_id]
            if node.checkpoint_state == "candidate":
                node.checkpoint = "invalid"
        if not capture_on_child:
            record.open_exchange(exchange_id, message)
        if not capture_start:
            self._capture_app_state()
        self._note_admitted_context(exchange_id)
        commit()
        await self.persist_record_locked()
        if created:
            await self._host.send_history_update()

    async def _admit_staged_input_locked(
        self,
        exchange_id: str,
        message: StoredMessage,
        commit: Callable[[], None],
    ) -> None:
        """Admit a staged submission through the ordinary acceptance steps.

        The staged node already records the input under its valid parent
        and is the active leaf, so there is no ``open_exchange``: the
        post-restore model capture must succeed on the staged node before
        app-value capture and the transcript commit. Unresolved predecessors
        on the parent prefix stay unpromoted. The accepted-input signal
        fires after the record persists and this returns,
        exactly as for an ordinary submission.
        """
        record = self.record
        assert record is not None
        if exchange_id not in record.nodes or record.active_leaf != exchange_id:
            raise RuntimeError(
                f"Staged exchange {exchange_id!r} is not the active submission."
            )
        await self.capture_state_locked(
            exchange_id, "node_close", model_only=True
        )
        for path_id in record.path_node_ids():
            if path_id == exchange_id:
                continue
            path_node = record.nodes[path_id]
            if path_node.checkpoint_state == "candidate":
                path_node.checkpoint = "invalid"
        self._capture_app_state()
        self._note_admitted_context(exchange_id)
        commit()
        await self.persist_record_locked()

    async def message_committed(
        self, exchange_id: str | None, entry: TranscriptEntry
    ) -> None:
        if entry.message.role not in ("user", "assistant"):
            return
        await self._commit_content(exchange_id, entry)

    async def stream_started(
        self,
        stream_id: str,
        exchange_id: str | None,
        entry: TranscriptEntry,
    ) -> None:
        await self._commit_content(exchange_id, entry, stream_id=stream_id)

    async def _commit_content(
        self,
        exchange_id: str | None,
        entry: TranscriptEntry,
        *,
        stream_id: str | None = None,
    ) -> None:
        if self._host.partition is None or not self.continuation_allowed:
            return

        async with self.lock:
            if not self.continuation_allowed:
                return
            if (
                entry.message.role in ("assistant", "user")
                and self.record is not None
                and exchange_id in self.record.nodes
                and self.record.nodes[exchange_id].status != "pending"
            ):
                # Independent content must not reopen a coherent checkpoint.
                # A concluded exchange — including the id the chat client
                # still attributes later appends and streams to — is never
                # the home for standalone content: assistant responses and
                # programmatic user UI alike go to a new inputless position.
                exchange_id = None
            previous_leaf = (
                self.record.active_leaf if self.record is not None else None
            )
            target, created = await self._content_exchange(exchange_id)
            if target is None:
                return
            assert self.record is not None
            if previous_leaf is not None and target != previous_leaf:
                previous = self.record.nodes[previous_leaf]
                if (
                    previous.status != "pending"
                    and previous.checkpoint_state == "candidate"
                ):
                    previous.checkpoint = "invalid"
            captured = CapturedMessage.from_stored_message(
                entry.message, icon=entry.icon
            )
            if stream_id is None:
                target_node = self.record.nodes[target]
                is_assistant = entry.message.role == "assistant"
                if (
                    is_assistant
                    and target_node.status == "pending"
                    and target_node.input is not None
                    and not _has_children(self.record, target)
                ):
                    # Programmatic UI before the real reply (a notice or a
                    # slash handler's output) belongs to the pending
                    # exchange, in commit order, like R's append_ui(). The
                    # response stream stays the only settler, so this runs
                    # no terminal capture and leaves the node pending and
                    # unresolved. Persistence drops a pending node's
                    # messages, so the save below only retries a pending
                    # marker and no partial UI becomes durable. A pending
                    # exchange that already has children is a late
                    # response, handled below.
                    self.record.append_message(target, captured, settles=False)
                    await self.persist_record_locked()
                    return
                has_children = is_assistant and _has_children(
                    self.record, target
                )
                if is_assistant and not has_children:
                    try:
                        await self.capture_state_locked(
                            target, "node_close", model_only=True
                        )
                    except Exception:
                        # The transcript has already committed this display.
                        # Keep it as an invalid terminal, durably when the
                        # store allows, without advancing settlement.
                        self.record.append_message(target, captured)
                        self.record.nodes[target].checkpoint = "invalid"
                        saved = await self._persist_invalid_terminal_locked(
                            target
                        )
                        if saved and created:
                            # Announce the conversation the write created,
                            # as the success path does, without replacing
                            # the capture error.
                            try:
                                await self._host.send_history_update()
                            except Exception as error:
                                warnings.warn(
                                    "Could not announce the saved "
                                    f"conversation: {error}",
                                    stacklevel=2,
                                )
                        raise
                self.record.append_message(target, captured)
                if is_assistant:
                    if has_children:
                        # A late response still belongs to its opening node,
                        # but cannot establish a new checkpoint there.
                        target_node.checkpoint = "invalid"
                    elif not self._requires_app_capture():
                        target_node.checkpoint = "valid"
                elif target_node.input is None:
                    # A complete user-role append on an inputless position
                    # (the fresh record's root or an inputless child) is
                    # standalone programmatic UI. It owns no model turn and
                    # no capture, so it finalizes itself with the state it
                    # inherits from its ancestors. A pending ordinary
                    # exchange keeps waiting for its real response.
                    target_node.status = "ok"
                    target_node.checkpoint = "valid"
            else:
                self._stream_exchanges[stream_id] = target
                self._stream_roles[stream_id] = entry.message.role
                self.record.append_stream_message(target, captured)
            if stream_id is None or (
                target != self.record.root_id
                and self.record.nodes[target].input is None
            ):
                # Publish an unresolved child marker, never streamed content.
                await self.persist_record_locked()
            if created:
                await self._host.send_history_update()

    async def stream_updated(
        self, stream_id: str, entry: TranscriptEntry
    ) -> None:
        if self._host.partition is None or not self.continuation_allowed:
            return

        async with self.lock:
            if not self.continuation_allowed:
                return
            exchange_id = self._stream_exchanges.get(stream_id)
            if exchange_id is None or self.record is None:
                return
            captured = CapturedMessage.from_stored_message(
                entry.message, icon=entry.icon
            )
            self.record.replace_stream_message(exchange_id, captured)

    async def stream_finished(
        self,
        stream_id: str,
        status: Literal["ok", "cancelled", "error"],
        error: str | None,
    ) -> None:
        try:
            if self._host.partition is None or not self.continuation_allowed:
                return

            async with self.lock:
                if not self.continuation_allowed:
                    return
                exchange_id = self._stream_exchanges.get(stream_id)
                if exchange_id is None or self.record is None:
                    return
                if self._stream_roles.get(stream_id) == "user":
                    # A user-role stream is programmatic UI, not a provider
                    # response: it never runs the assistant-only capture or
                    # on_save, and a pending ordinary exchange keeps
                    # waiting for its real response as the only settler. An
                    # inputless position finalizes as generic UI, so only
                    # the terminal content that already reached the node
                    # persists as a durable message.
                    if self.record.nodes[exchange_id].input is None:
                        self.record.finish_exchange(exchange_id, status, error)
                        if status == "ok":
                            self.record.nodes[exchange_id].checkpoint = "valid"
                    await self.persist_record_locked()
                    return
                node = self.record.nodes[exchange_id]
                has_children = _has_children(self.record, exchange_id)
                uncertified_stop = False
                try:
                    if not has_children:
                        # A Stop is continuable only if the client recorded
                        # the accepted input and an assistant outcome. Else
                        # the producer was never pulled that far: leave a
                        # display-only terminal and capture nothing.
                        uncertified_stop = (
                            status == "cancelled"
                            and node.input is not None
                            and not self._stopped_tail_matches(
                                exchange_id, node
                            )
                        )
                        if not uncertified_stop:
                            await self.capture_state_locked(
                                exchange_id, "stream_finish", model_only=True
                            )
                except Exception:
                    self.record.finish_exchange(exchange_id, status, error)
                    node.checkpoint = "invalid"
                    self._admitted_turns.pop(exchange_id, None)
                    await self._persist_invalid_terminal_locked(exchange_id)
                    raise
                except BaseException:
                    # Cancellation: finish in memory only, adding no store
                    # work.
                    self.record.finish_exchange(exchange_id, status, error)
                    node.checkpoint = "invalid"
                    raise
                self.record.finish_exchange(exchange_id, status, error)
                self._admitted_turns.pop(exchange_id, None)
                if has_children or uncertified_stop:
                    # A late finish records the outcome, not a new frame; an
                    # uncertified Stop is a display-only terminal.
                    node.checkpoint = "invalid"
                elif node.checkpoint_state != "invalid":
                    node.checkpoint = (
                        "candidate" if self._requires_app_capture() else "valid"
                    )
                await self.persist_record_locked()
        finally:
            # The provider stream has ended even if capture or persistence
            # fails. Durability retries operate on the record, not this map.
            self._stream_exchanges.pop(stream_id, None)
            self._stream_roles.pop(stream_id, None)
