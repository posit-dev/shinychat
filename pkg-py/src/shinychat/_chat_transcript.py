from __future__ import annotations

from collections.abc import Awaitable, Callable, Sequence
from dataclasses import dataclass
from typing import Any, Literal

from . import _utils
from ._chat_segments import StreamSegment, copy_segments
from ._chat_types import StoredMessage, StoredSegment

AsyncCommitSend = Callable[[], Awaitable[bool]]
AsyncActionSend = Callable[[], Awaitable[None]]
ChangeCallback = Callable[[], None]
StreamTerminalCallback = Callable[[], None]
AcceptedInputCallback = Callable[
    [str, StoredMessage, Callable[[], None]], Awaitable[None]
]
MessageCommittedCallback = Callable[
    [str | None, "TranscriptEntry"], Awaitable[None]
]
StreamStartedCallback = Callable[
    [str, str | None, "TranscriptEntry"], Awaitable[None]
]
StreamUpdatedCallback = Callable[[str, "TranscriptEntry"], Awaitable[None]]
StreamFinishedCallback = Callable[
    [str, Literal["ok", "cancelled", "error"], str | None], Awaitable[None]
]
StreamStatus = Literal["cancelled", "error"]


@dataclass
class TranscriptEntry:
    """One committed message wire spec."""

    message: StoredMessage
    icon: str | None = None
    status: StreamStatus | None = None
    error: dict[str, str] | None = None
    exchange_id: str | None = None

    def copy(self) -> TranscriptEntry:
        return TranscriptEntry(
            message=self.message.model_copy(deep=True),
            icon=self.icon,
            status=self.status,
            error=dict(self.error) if self.error is not None else None,
            exchange_id=self.exchange_id,
        )


# Marker for a reserved-but-unclaimed stream: append_message_stream()
# reserves in the caller's task and its worker claims the stream when it
# starts. Distinct from None because asyncio.current_task() can itself
# return None in loop-callback contexts.
_STREAM_UNOWNED: Any = object()


class StagedInputAdmission:
    """The one owned capability to admit a staged input, for the current call.

    The history controller creates this object when it stages a submission
    and passes it through the guarded Chat seam to the transcript. It
    carries the staged exchange identity and the per-call outcome:
    ``consumed`` once this capability has entered the transcript exactly
    once, ``committed`` once this call ran the accepted-input commit. There
    is no registry of IDs: the capability itself is the ownership proof,
    and a reused or replayed capability is rejected before any capture,
    callback, or commit runs.
    """

    __slots__ = ("exchange_id", "_consumed", "_committed")

    def __init__(self, exchange_id: str) -> None:
        self.exchange_id = exchange_id
        self._consumed = False
        self._committed = False

    @property
    def committed(self) -> bool:
        """Whether the accepted-input commit ran for the current call."""
        return self._committed


@dataclass
class _InFlightStream:
    id: str
    entry: TranscriptEntry
    source_segments: list[StreamSegment]
    checkpoint: list[StreamSegment]
    owner_task: object | None


class ChatTranscript:
    """Private owner for committed, server-authoritative chat messages."""

    def __init__(
        self,
        *,
        on_change: ChangeCallback | None = None,
        on_stream_terminal: StreamTerminalCallback | None = None,
        on_accepted_input: AcceptedInputCallback | None = None,
        on_message_committed: MessageCommittedCallback | None = None,
        on_stream_started: StreamStartedCallback | None = None,
        on_stream_updated: StreamUpdatedCallback | None = None,
        on_stream_finished: StreamFinishedCallback | None = None,
    ) -> None:
        self._on_change = on_change
        self._on_stream_terminal = on_stream_terminal
        self._on_accepted_input = on_accepted_input
        self._on_message_committed = on_message_committed
        self._on_stream_started = on_stream_started
        self._on_stream_updated = on_stream_updated
        self._on_stream_finished = on_stream_finished
        self._entries: tuple[TranscriptEntry, ...] = ()
        self._open_exchange_id: str | None = None
        self._stream: _InFlightStream | None = None
        self._transaction: object | None = None

    def read(self) -> tuple[TranscriptEntry, ...]:
        """Return a defensive projection of the committed transcript."""
        return tuple(entry.copy() for entry in self._entries)

    @property
    def open_exchange_id(self) -> str | None:
        return self._open_exchange_id

    @property
    def active_stream_id(self) -> str | None:
        stream = self._stream
        return stream.id if stream is not None else None

    def stream_is_owned_by(self, owner_task: object | None) -> bool:
        stream = self._require_stream()
        return stream.owner_task is owner_task

    def claim_stream(self, stream_id: str, owner_task: object | None) -> None:
        """Transfer stream ownership to the task consuming the stream.

        `append_message_stream()` reserves the stream in the caller's task
        (so later work cannot overtake it), but the consuming worker runs in
        a different task; the worker claims the stream when it starts so
        nested `message_stream_context()` checks see the true consumer.
        """
        stream = self._require_stream(stream_id)
        stream.owner_task = owner_task

    async def append(
        self,
        entry: TranscriptEntry,
        *,
        exchange_id: str | None,
        send: AsyncCommitSend,
        transaction: object | None = None,
    ) -> bool:
        """Send a complete message, then commit its normalized wire spec."""
        transaction, release = self._use_transaction(
            transaction, self._reserve_complete_append
        )
        prepared = entry.copy()
        prepared.exchange_id = exchange_id
        try:
            if not await send():
                return False
            self._entries = (*self._entries, prepared)
            self._notify_change()
            await self._notify_message_committed(exchange_id, prepared)
            return True
        finally:
            if release:
                self._release_transaction(transaction)

    def _commit_accepted_input(self, prepared: TranscriptEntry) -> str:
        assert prepared.exchange_id is not None
        self._entries = (*self._entries, prepared)
        self._open_exchange_id = prepared.exchange_id
        self._notify_change()
        return prepared.exchange_id

    def record_accepted_input(self, message: StoredMessage) -> str:
        """Commit an accepted user message and open its exchange."""
        return self._commit_accepted_input(
            TranscriptEntry(
                message=message.model_copy(deep=True),
                exchange_id=_utils.private_random_id(),
            )
        )

    async def record_staged_input_and_notify(
        self, admission: StagedInputAdmission, message: StoredMessage
    ) -> str:
        """Commit a server-staged input under its pre-recorded exchange ID.

        Same observer contract as :meth:`record_accepted_input_and_notify`,
        but the exchange identity was assigned when the submission was
        staged in the history record and arrives as an owned
        :class:`StagedInputAdmission` capability. The capability is
        consumed before the fallible observer runs, and a committed entry
        or open exchange with the same ID also rejects re-admission, so one
        staged submission is admitted exactly once. When the observer fails
        after this call's commit ran, ``admission.committed`` tells the
        caller to keep the post-commit storage/delivery failure policy
        rather than relabeling an accepted input as not sent.
        """
        exchange_id = admission.exchange_id
        if (
            admission._consumed
            or exchange_id == self._open_exchange_id
            or any(entry.exchange_id == exchange_id for entry in self._entries)
        ):
            raise RuntimeError(
                f"Staged exchange {exchange_id!r} was already admitted."
            )
        admission._consumed = True
        prepared = TranscriptEntry(
            message=message.model_copy(deep=True),
            exchange_id=exchange_id,
        )

        def commit() -> None:
            self._commit_accepted_input(prepared)
            admission._committed = True

        if self._on_accepted_input is None:
            commit()
        else:
            await self._on_accepted_input(
                exchange_id,
                prepared.message.model_copy(deep=True),
                commit,
            )
        return exchange_id

    async def record_accepted_input_and_notify(
        self,
        message: StoredMessage,
        *,
        on_commit: Callable[[], None] | None = None,
    ) -> str:
        """Let the observer commit after capture, before persistence/UI awaits.

        A registered observer owns the single synchronous commit call. With
        no observer, commit directly. The prepared entry is detached before
        awaiting either capture or persistence.
        """
        prepared = TranscriptEntry(
            message=message.model_copy(deep=True),
            exchange_id=_utils.private_random_id(),
        )
        assert prepared.exchange_id is not None

        def commit() -> None:
            self._commit_accepted_input(prepared)
            if on_commit is not None:
                on_commit()

        if self._on_accepted_input is None:
            commit()
        else:
            await self._on_accepted_input(
                prepared.exchange_id,
                prepared.message.model_copy(deep=True),
                commit,
            )
        return prepared.exchange_id

    def set_capture_callbacks(
        self,
        *,
        on_accepted_input: AcceptedInputCallback | None,
        on_message_committed: MessageCommittedCallback | None,
        on_stream_started: StreamStartedCallback | None,
        on_stream_updated: StreamUpdatedCallback | None,
        on_stream_finished: StreamFinishedCallback | None,
    ) -> None:
        self._on_accepted_input = on_accepted_input
        self._on_message_committed = on_message_committed
        self._on_stream_started = on_stream_started
        self._on_stream_updated = on_stream_updated
        self._on_stream_finished = on_stream_finished

    async def start_stream(
        self,
        *,
        stream_id: str,
        entry: TranscriptEntry,
        owner_task: object | None,
        exchange_id: str | None,
        send: AsyncCommitSend,
        transaction: object | None = None,
    ) -> bool:
        """Reserve, send, then commit a stream start."""
        transaction, release = self._use_transaction(
            transaction, self._reserve_stream_start
        )
        prepared = entry.copy()
        prepared.exchange_id = exchange_id
        reserved = _InFlightStream(
            id=stream_id,
            entry=prepared,
            source_segments=[],
            checkpoint=[],
            owner_task=owner_task,
        )
        # Reserve before awaiting transport so another stream cannot pass the
        # admission check while this start is in flight.
        self._stream = reserved
        try:
            try:
                sent = await send()
            except BaseException:
                if self._stream is reserved:
                    self._stream = None
                raise
            if not sent:
                self._stream = None
                return False
            self._entries = (*self._entries, prepared)
            self._notify_change()
            await self._notify_stream_started(stream_id, exchange_id, prepared)
            return True
        finally:
            if release:
                self._release_transaction(transaction)

    def stream_segments(self, stream_id: str) -> list[StreamSegment]:
        """Return a defensive source-segment snapshot for an active stream."""
        stream = self._require_stream(stream_id)
        return copy_segments(stream.source_segments)

    def stream_checkpoint(self, stream_id: str) -> list[StreamSegment]:
        """Return a defensive replacement checkpoint for an active stream."""
        stream = self._require_stream(stream_id)
        return copy_segments(stream.checkpoint)

    def set_stream_checkpoint(
        self, stream_id: str, checkpoint: Sequence[StreamSegment]
    ) -> None:
        """Set the replacement checkpoint for an active stream context."""
        stream = self._require_stream(stream_id)
        self._assert_no_transaction(
            "Cannot update a message stream while another transcript operation is active."
        )
        stream.checkpoint = copy_segments(checkpoint)

    async def transition_stream(
        self,
        *,
        stream_id: str,
        source_segments: Sequence[StreamSegment],
        message: StoredMessage,
        operation: Literal["append", "replace"],
        send: AsyncCommitSend,
    ) -> bool:
        """Send a stream chunk, then commit its accumulated source and display."""
        stream, transaction = self._admit_stream_transition(stream_id)
        try:
            prepared_segments = copy_segments(source_segments)
            prepared_message = message.model_copy(deep=True)
            if not await send():
                return False

            stream.source_segments = prepared_segments
            self._apply_stream_message(
                stream.entry, prepared_message, operation
            )
            self._notify_change()
            await self._notify_stream_updated(stream_id, stream.entry)
            return True
        finally:
            self._release_transaction(transaction)

    def commit_stream_source(
        self, stream_id: str, source_segments: Sequence[StreamSegment]
    ) -> None:
        """Commit transformed-away source without changing the displayed entry."""
        stream = self._require_stream(stream_id)
        self._assert_no_transaction(
            "Cannot update a message stream while another transcript operation is active."
        )
        stream.source_segments = copy_segments(source_segments)

    async def end_stream(
        self,
        *,
        stream_id: str,
        status: StreamStatus | None,
        error: str | None,
        send: AsyncCommitSend,
        source_segments: Sequence[StreamSegment] | None = None,
        message: StoredMessage | None = None,
        operation: Literal["append", "replace"] = "append",
    ) -> bool:
        """Send a stream end, then commit optional terminal display and status."""
        stream, transaction = self._admit_stream_transition(stream_id)
        try:
            prepared_segments = (
                copy_segments(source_segments)
                if source_segments is not None
                else None
            )
            prepared_message = (
                message.model_copy(deep=True) if message is not None else None
            )
            if not await send():
                # The resolved terminal status outranks the cleanup failure:
                # a cancelled stream stays cancelled, and only an otherwise
                # unresolved stream becomes an error.
                resolved_status = status or "error"
                resolved_error = error or "Could not send message stream end."
                self._set_stream_status(
                    stream.entry, resolved_status, resolved_error
                )
                self._stream = None
                self._notify_change()
                try:
                    await self._notify_stream_finished(
                        stream_id,
                        resolved_status,
                        resolved_error if resolved_status == "error" else error,
                    )
                finally:
                    self._notify_stream_terminal()
                return False

            if prepared_segments is not None:
                stream.source_segments = prepared_segments
            if prepared_message is not None:
                self._apply_stream_message(
                    stream.entry, prepared_message, operation
                )
            self._set_stream_status(stream.entry, status, error)
            self._stream = None
            self._notify_change()
            try:
                await self._notify_stream_finished(
                    stream_id, status or "ok", error
                )
            finally:
                self._notify_stream_terminal()
            return True
        finally:
            self._release_transaction(transaction)

    async def abort_stream(
        self,
        stream_id: str,
        *,
        status: StreamStatus,
        error: str | None = None,
    ) -> None:
        """Retain successfully sent stream content after an interrupted end."""
        self._assert_no_transaction(
            "Cannot abort a message stream while another transcript operation is active."
        )
        stream = self._require_stream(stream_id)
        self._set_stream_status(stream.entry, status, error)
        self._stream = None
        self._notify_change()
        try:
            await self._notify_stream_finished(stream_id, status, error)
        finally:
            self._notify_stream_terminal()

    async def clear(
        self, *, send: AsyncActionSend, transaction: object | None = None
    ) -> None:
        """Send the clear action, then discard the committed transcript."""
        transaction, release = self._use_transaction(
            transaction, self._reserve_clear_or_restore
        )
        retained_from = len(self._entries)
        try:
            await send()
            # Input is already optimistic on the client and remains admissible
            # while a clear transport send is in flight. Keep that new tail.
            retained_entries = self._entries[retained_from:]
            self._entries = retained_entries
            self._open_exchange_id = (
                retained_entries[-1].exchange_id if retained_entries else None
            )
            self._notify_change()
        finally:
            if release:
                self._release_transaction(transaction)

    def replace(
        self,
        entries: Sequence[TranscriptEntry],
        *,
        transaction: object | None = None,
    ) -> None:
        """Replace the committed transcript after a caller has restored it."""
        transaction, release = self._use_transaction(
            transaction, self._reserve_clear_or_restore
        )
        try:
            self._entries = tuple(entry.copy() for entry in entries)
            self._open_exchange_id = None
            self._notify_change()
        finally:
            if release:
                self._release_transaction(transaction)

    def assert_no_active_stream(self) -> None:
        """Reject destructive operations while a stream owns the transcript."""
        if self._stream is not None:
            raise RuntimeError(
                "Cannot clear or restore messages while a message stream is active."
            )

    def assert_can_clear_or_restore(self) -> None:
        """Check whether a destructive mutation can proceed without reserving it."""
        self._assert_can_clear_or_restore()

    def _reserve_complete_append(self) -> object:
        if self._stream is not None:
            raise RuntimeError(
                "Cannot append a complete message while a message stream is active."
            )
        self._assert_no_transaction(
            "Cannot append a complete message while another transcript operation is active."
        )
        return self._reserve_transaction()

    def _reserve_stream_start(self) -> object:
        if self._stream is not None:
            raise RuntimeError(
                "Cannot start a second message stream while a message stream is active."
            )
        self._assert_no_transaction(
            "Cannot start a message stream while another transcript operation is active."
        )
        return self._reserve_transaction()

    def _admit_stream_transition(
        self, stream_id: str
    ) -> tuple[_InFlightStream, object]:
        stream = self._require_stream(stream_id)
        self._assert_no_transaction(
            "Cannot transition a message stream while another transcript operation is active."
        )
        return stream, self._reserve_transaction()

    def _reserve_clear_or_restore(self) -> object:
        self._assert_can_clear_or_restore()
        return self._reserve_transaction()

    def _use_transaction(
        self,
        transaction: object | None,
        reserve: Callable[[], object],
    ) -> tuple[object, bool]:
        if transaction is None:
            return reserve(), True
        if self._transaction is not transaction:
            raise RuntimeError("Transcript admission was not reserved.")
        return transaction, False

    def _assert_can_clear_or_restore(self) -> None:
        self.assert_no_active_stream()
        self._assert_no_transaction(
            "Cannot clear or restore messages while another transcript operation is active."
        )

    def _assert_no_transaction(self, message: str) -> None:
        if self._transaction is not None:
            raise RuntimeError(message)

    def _reserve_transaction(self) -> object:
        transaction = object()
        self._transaction = transaction
        return transaction

    def _release_transaction(self, transaction: object) -> None:
        if self._transaction is transaction:
            self._transaction = None

    def _require_stream(self, stream_id: str | None = None) -> _InFlightStream:
        stream = self._stream
        if stream is None:
            raise RuntimeError("No message stream is active.")
        if stream_id is not None and stream.id != stream_id:
            raise RuntimeError(
                "Cannot transition a message stream other than the active stream."
            )
        return stream

    @staticmethod
    def _apply_stream_message(
        entry: TranscriptEntry,
        message: StoredMessage,
        operation: Literal["append", "replace"],
    ) -> None:
        if operation == "replace":
            prior_deps = entry.message.html_deps or []
            replacement_deps = message.html_deps or []
            merged_deps = [
                *prior_deps,
                *(dep for dep in replacement_deps if dep not in prior_deps),
            ]
            string_segments = [
                segment
                for segment in message.segments
                if isinstance(segment, StoredSegment)
            ]
            if merged_deps and string_segments:
                for segment in string_segments:
                    segment.html_deps = None
                string_segments[0].html_deps = merged_deps
            entry.message = message
            return

        target = entry.message
        first = target.segments[0] if target.segments else None
        if (
            len(target.segments) == 1
            and isinstance(first, StoredSegment)
            and first.content == ""
            and not target.attachments
        ):
            target.segments = []
        for segment in message.segments:
            last = target.segments[-1] if target.segments else None
            if not isinstance(segment, StoredSegment):
                target.segments.append(segment)
            elif (
                isinstance(last, StoredSegment)
                and last.content_type == segment.content_type
                and last.html_deps == segment.html_deps
            ):
                last.content += segment.content
            else:
                target.segments.append(
                    StoredSegment(
                        content=segment.content,
                        content_type=segment.content_type,
                        html_deps=(
                            list(segment.html_deps)
                            if segment.html_deps is not None
                            else None
                        ),
                    )
                )

    @staticmethod
    def _set_stream_status(
        entry: TranscriptEntry,
        status: StreamStatus | None,
        error: str | None,
    ) -> None:
        entry.status = status
        entry.error = (
            {"message": error if error is not None else ""}
            if status == "error"
            else None
        )

    def _notify_change(self) -> None:
        if self._on_change is not None:
            self._on_change()

    def _notify_stream_terminal(self) -> None:
        if self._on_stream_terminal is not None:
            self._on_stream_terminal()

    async def _notify_message_committed(
        self, exchange_id: str | None, entry: TranscriptEntry
    ) -> None:
        if self._on_message_committed is not None:
            await self._on_message_committed(exchange_id, entry.copy())

    async def _notify_stream_started(
        self, stream_id: str, exchange_id: str | None, entry: TranscriptEntry
    ) -> None:
        if self._on_stream_started is not None:
            await self._on_stream_started(stream_id, exchange_id, entry.copy())

    async def _notify_stream_updated(
        self, stream_id: str, entry: TranscriptEntry
    ) -> None:
        if self._on_stream_updated is not None:
            await self._on_stream_updated(stream_id, entry.copy())

    async def _notify_stream_finished(
        self,
        stream_id: str,
        status: Literal["ok", "cancelled", "error"],
        error: str | None,
    ) -> None:
        if self._on_stream_finished is not None:
            await self._on_stream_finished(stream_id, status, error)
