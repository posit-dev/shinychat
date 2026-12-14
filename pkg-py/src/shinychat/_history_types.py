from __future__ import annotations

import copy
import dataclasses
import secrets
import time
import unicodedata
from datetime import datetime, timezone
from typing import Any, Iterator, Literal, cast

from pydantic import (
    BaseModel,
    Field,
    JsonValue,
    SerializationInfo,
    SerializerFunctionWrapHandler,
    model_serializer,
    model_validator,
)

from ._attachments import Attachment
from ._chat_types import (
    ContentType,
    Role,
    SerializedDep,
    StoredMessage,
    StoredSegment,
    StructuredBlock,
)
from ._persisted_model import PersistedModel
from ._typing_extensions import NotRequired, TypedDict


@dataclasses.dataclass(frozen=True)
class HistoryReady:
    """
    Context passed to ``@chat.history.on_ready`` callbacks.

    Describes the initial restore-or-fresh decision that opened history for
    the session. It is never re-sent for later conversation switches, New
    chat, or deletions.

    Attributes
    ----------
    restored
        ``True`` when a saved conversation was restored at startup,
        ``False`` for a fresh chat, including a restore that failed and
        recovered to a fresh chat.
    read_only
        ``True`` when the active conversation cannot be continued (for
        example a restored conversation that is read-only because its app
        state could not be restored). Programmatic work is the callback's
        decision; history does not filter it.
    conversation_id
        The active conversation ID, or ``None`` for a fresh, empty chat.
    """

    restored: bool
    read_only: bool
    conversation_id: str | None


class TurnDict(TypedDict):
    """A JSON-serialized chat turn dict.

    Matches the shape of ``chatlas.Turn.model_dump(mode="json")`` and the
    plain dicts that non-chatlas clients return from ``get_turns()``. The
    keys this codebase reads are ``role`` (a string), ``contents``
    (chatlas content-item dicts), and ``content`` (plain-text content on
    generic dicts). Extra keys are allowed at runtime.
    """

    role: NotRequired[str]
    contents: NotRequired[list[Any]]
    content: NotRequired[Any]


TitleSource = Literal["llm", "user"]

# The blessed state-entry name for the turn-state capture/restore hooks.
TURNS_STATE_KEY = "shinychat:turns"
SYSTEM_PROMPT_STATE_KEY = "shinychat:system_prompt"
# The blessed state-entry name for per-exchange application values (the
# per-exchange form of what `on_save` callbacks write and `on_restore`
# callbacks read).
VALUES_STATE_KEY = "shinychat:values"
MAX_HISTORY_ERROR_MESSAGE = 256
HISTORY_ERROR_GENERIC = "The response could not be completed."
HISTORY_ERROR_STREAM_START = "The response stream could not be started."
HISTORY_ERROR_STREAM_TERMINAL = "The response stream could not be completed."
# The sanitized user-facing outcome for a submission that failed before
# acceptance. Technical detail stays in developer diagnostics; the record
# never invents a provider error for a message the provider never saw.
HISTORY_ERROR_NOT_SENT = "Message not sent."
HISTORY_ERROR_MESSAGES = frozenset(
    {
        HISTORY_ERROR_GENERIC,
        HISTORY_ERROR_STREAM_START,
        HISTORY_ERROR_STREAM_TERMINAL,
        HISTORY_ERROR_NOT_SENT,
    }
)


def normalize_history_error_message(message: str | None) -> str:
    value = unicodedata.normalize("NFC", message or "")
    value = "".join(
        " "
        if unicodedata.category(char) in {"Cc", "Cf"}
        or char in {"\u2028", "\u2029"}
        else char
        for char in value
    )
    value = " ".join(value.split()).strip()
    if not value:
        value = HISTORY_ERROR_GENERIC
    if len(value) > MAX_HISTORY_ERROR_MESSAGE:
        value = f"{value[: MAX_HISTORY_ERROR_MESSAGE - 3]}..."
    return value


def project_history_error_message(message: str | None) -> str:
    value = normalize_history_error_message(message)
    return value if value in HISTORY_ERROR_MESSAGES else HISTORY_ERROR_GENERIC


class StoredSegmentDict(TypedDict):
    """Serialized form of a ``StoredSegment`` (``model_dump(exclude_none=True)``)."""

    content: str
    content_type: ContentType
    html_deps: NotRequired[list[SerializedDep]]


class AttachmentDict(TypedDict):
    """Serialized form of an :class:`~shinychat._attachments.Attachment`."""

    mime: str
    name: str
    size: int
    data_url: str


class StoredUiMessage(TypedDict):
    """A serialized :class:`StoredMessage` persisted in a node's ``ui`` list.

    Matches ``StoredMessage.model_dump(exclude_none=True)`` plus the
    ``version`` marker. ``segments`` is interleaved: string segment dicts
    and structured blocks in content order. Empty ``attachments`` is
    dropped, so it is ``NotRequired``.
    """

    role: Role
    segments: list[StoredSegmentDict | StructuredBlock]
    version: int
    attachments: NotRequired[list[AttachmentDict]]
    attachment_content_stripped: NotRequired[bool]


def node_is_terminal_incomplete(node: "ExchangeNode") -> bool:
    """A terminal incomplete input is browsable, but not a checkpoint.

    Either admission failed (``error`` with ``not_sent``) or a cancelled
    exchange was settled without a continuation checkpoint (``cancelled``
    with an explicit ``invalid`` checkpoint, as R's Stop writes). A legacy
    ``cancelled`` node without a checkpoint derives ``valid`` and stays an
    ordinary checkpoint.
    """
    return (
        node.input is not None
        and node.checkpoint == "invalid"
        and (
            node.status == "cancelled"
            or (node.status == "error" and node.not_sent is True)
        )
    )


def node_is_restorable_invalid_terminal(node: "ExchangeNode") -> bool:
    """An input whose response finished (``ok`` or ``error``) but whose
    checkpoint is explicitly ``invalid`` (for example a failed ``on_save``
    or model capture). Overlaps :func:`node_is_terminal_incomplete` for
    admission failures, which is harmless. Restore treats it like a
    terminal incomplete position: it stays selected and visible in a
    fresh session, without source isolation and without ``on_restore``.
    Typed follow-up stays denied (:func:`node_denies_typed_followup`) and
    Retry/Edit go through the valid parent. It is not a sibling-navigation
    destination, and an isolated view keeps it only as an ancestor of a
    checkpoint.
    """
    return (
        node.input is not None
        and node.status in ("ok", "error")
        and node.checkpoint == "invalid"
    )


def node_is_restore_terminal(node: "ExchangeNode") -> bool:
    """A non-checkpoint leaf restore selects as-is (browse, never continue)."""
    return node_is_terminal_incomplete(
        node
    ) or node_is_restorable_invalid_terminal(node)


def node_denies_typed_followup(node: "ExchangeNode") -> bool:
    """Whether ordinary typed input may not continue from this position.

    True for any accepted input whose checkpoint is ``invalid``, whatever its
    ``status`` or ``not_sent`` marker. An ``invalid`` checkpoint means the
    live model is not known to hold the displayed exchange, so admitting a
    child would silently drop it from later model context. R refuses the
    same follow-up. An inputless invalid position has no displayed input to
    lose and stays continuable after live validation.

    This is a superset of :func:`node_is_terminal_incomplete`, which keeps
    its distinct "never sent / cancelled" meaning for browsing and Retry.
    """
    return node.input is not None and node.checkpoint_state == "invalid"


def new_conversation_record(
    *, title: str, id: str | None = None
) -> ConversationRecordV1:
    now = utcnow()
    return ConversationRecordV1(
        id=id if id is not None else new_conversation_id(),
        title=title,
        created_at=now,
        updated_at=now,
    )


class ConversationMeta(BaseModel):
    id: str
    title: str
    created_at: datetime
    updated_at: datetime
    # Backend-defined storage footprint (e.g. on-disk bytes, in-memory JSON
    # dump size) — required so ConversationStore.total_size() can be derived
    # by summing list() results instead of a separate per-backend sweep.
    size_bytes: int


class ConversationNode(BaseModel):
    parent: str | None = None
    children: list[str] = Field(default_factory=list)
    # One or more serialized turns forming a single exchange unit. A tool-call
    # exchange (assistant-request, user-result, ..., assistant-text) is stored
    # as one node so it maps 1:1 with the combined UI message from streaming.
    turns: list[dict[str, Any]]
    # Render cache: StoredMessage dicts produced during this exchange.
    # None => re-render from turns on restore (lossy but never broken).
    ui: list[dict[str, Any]] | None = None
    # Which child was last on the active path below this node. Lets
    # subtree_leaf() return to the descendant the user last viewed inside this
    # subtree when they navigate back into it, instead of the newest leaf.
    # None => never descended here (or leaf) => fall back to newest child.
    selected_child: str | None = None

    def ui_message_count(self) -> int:
        # Visible message count for this node: its cached UI messages when
        # present, else one message re-derived from the node's turns on
        # display — a node always occupies at least one client message
        # slot, so index math (node_id_for_message_index) stays aligned
        # with the replayed UI.
        return len(self.ui) if self.ui else 1


MIN_SCHEMA_VERSION = 1
MAX_SCHEMA_VERSION = 2

# Version marker on stored UI message dicts. The marker's presence, not its
# value, is what counts. Old or absent markers are discarded and re-derived
# from turns at replay time.
STORED_UI_VERSION = 1


def is_stored_ui_versioned(ui: list[dict[str, Any]] | None) -> bool:
    """Whether a node's stored UI carries the version marker.

    Checks the first message only. Derived messages always lead a node's
    UI list. Unversioned entries after them are client-snapshot messages
    preserved from the save-time snapshot.
    """
    if not ui:
        return False
    first = ui[0]
    return isinstance(first, dict) and first.get("version") is not None


class UnsupportedSchemaVersionError(ValueError):
    def __init__(self, version: object) -> None:
        super().__init__(
            f"Unsupported conversation record schema version: {version!r} "
            f"(supported: {MIN_SCHEMA_VERSION}-{MAX_SCHEMA_VERSION})"
        )


def check_schema_version(version: object) -> int:
    # None means the record predates schema_version entirely; treat as 1.
    version = 1 if version is None else version
    if (
        type(version) is int
        and MIN_SCHEMA_VERSION <= version <= MAX_SCHEMA_VERSION
    ):
        return version
    raise UnsupportedSchemaVersionError(version)


class ConversationRecordV1(BaseModel):
    """The legacy v1 linear record (py 0.6.x-0.7.2, R 0.5.0).

    Kept as import input for the v1→v2 upgrade; the
    current record version is named by :class:`ConversationRecord`.
    """

    schema_version: Literal[1] = 1
    id: str
    title: str
    # None = timestamp-based title, no explicit source yet — either LLM
    # titling hasn't finished (or was never enabled) or nothing has renamed
    # it. Distinct from "llm"/"user", which are always explicit and final.
    title_source: TitleSource | None = None
    # Completed-response count for this conversation, incremented once per
    # genuinely-new on_response() call. Drives the "title after the second
    # response" trigger in HistoryController.on_response — not derived from
    # turn/node counts, since those vary by client and tool-call structure.
    response_count: int = 0
    created_at: datetime
    updated_at: datetime
    client_info: dict[str, str] = Field(default_factory=dict)
    nodes: dict[str, ConversationNode] = Field(default_factory=dict)
    next_node_seq: int = 1
    current_leaf: str | None = None
    values: dict[str, Any] = Field(default_factory=dict)
    bookmark_state_id: str | None = None
    # Never minted under v1: the v1→v2 import derives the node id from the
    # imported active leaf rather than trusting any stored value.
    bookmark_node_id: str | None = None

    def meta(self, *, size_bytes: int) -> ConversationMeta:
        return ConversationMeta(
            id=self.id,
            title=self.title,
            created_at=self.created_at,
            updated_at=self.updated_at,
            size_bytes=size_bytes,
        )

    def path_node_ids(self) -> list[str]:
        ids: list[str] = []
        visited: set[str] = set()
        cursor = self.current_leaf
        while cursor is not None:
            if cursor in visited:
                raise ValueError(
                    f"Cycle detected in conversation nodes at {cursor!r}"
                )
            node = self.nodes.get(cursor)
            if node is None:
                raise ValueError(f"Dangling parent reference at {cursor!r}")
            visited.add(cursor)
            ids.append(cursor)
            cursor = node.parent
        ids.reverse()
        return ids

    def path_turns(self) -> list[TurnDict]:
        return cast(
            list[TurnDict],
            [
                turn
                for node_id in self.path_node_ids()
                for turn in self.nodes[node_id].turns
            ],
        )

    def children_of(self, node_id: str | None) -> list[str]:
        if node_id is None:
            children = [
                nid for nid, node in self.nodes.items() if node.parent is None
            ]
            children.sort(key=lambda nid: int(nid.split("_")[1]))
            return children
        return list(self.nodes[node_id].children)

    def siblings_of(self, node_id: str) -> list[str]:
        parent = self.nodes[node_id].parent
        return self.children_of(parent)

    def set_current_leaf(self, node_id: str | None) -> None:
        self.current_leaf = node_id
        path = self.path_node_ids()
        for i, nid in enumerate(path):
            self.nodes[nid].selected_child = (
                path[i + 1] if i + 1 < len(path) else None
            )

    def subtree_leaf(self, node_id: str) -> str:
        children = self.children_of(node_id)
        if not children:
            return node_id
        selected = self.nodes[node_id].selected_child
        next_id = selected if selected in children else children[-1]
        return self.subtree_leaf(next_id)

    def path_sibling_metadata(self) -> dict[str, tuple[int, int]]:
        result: dict[str, tuple[int, int]] = {}
        for nid in self.path_node_ids():
            siblings = self.siblings_of(nid)
            if len(siblings) > 1:
                result[nid] = (siblings.index(nid), len(siblings))
        return result

    def node_id_for_message_index(self, index: int) -> tuple[str, int]:
        if index < 0:
            raise IndexError(f"Message index {index} out of range")
        path = self.path_node_ids()
        cumulative = 0
        for i, nid in enumerate(path):
            n_ui = self.nodes[nid].ui_message_count()
            if index < cumulative + n_ui:
                return nid, i
            cumulative += n_ui
        raise IndexError(f"Message index {index} out of range")

    def append_linear(
        self,
        turns: list[dict[str, Any]],
        ui: list[dict[str, Any]] | None = None,
    ) -> str:
        node_id = f"n_{self.next_node_seq:04d}"
        self.next_node_seq += 1
        node = ConversationNode(parent=self.current_leaf, turns=turns, ui=ui)
        self.nodes[node_id] = node
        if self.current_leaf is not None:
            self.nodes[self.current_leaf].children.append(node_id)
        self.set_current_leaf(node_id)
        self.updated_at = utcnow()
        return node_id


class CapturedMessage(PersistedModel):
    role: Literal["user", "assistant"]
    segments: list[StoredSegment | StructuredBlock]
    icon: str | None = None
    attachments: list[Attachment] | None = None

    @classmethod
    def from_stored_message(
        cls, message: StoredMessage, *, icon: str | None
    ) -> CapturedMessage:
        if message.role not in ("user", "assistant"):
            raise ValueError(
                "Only user and assistant messages can be captured in an exchange."
            )
        return cls(
            role=message.role,
            segments=[copy.deepcopy(segment) for segment in message.segments],
            icon=icon,
            attachments=(
                [
                    attachment.model_copy(deep=True)
                    for attachment in message.attachments
                ]
                if message.attachments
                else None
            ),
        )

    def as_stored_message(self) -> StoredMessage:
        return StoredMessage(
            role=self.role,
            segments=[copy.deepcopy(segment) for segment in self.segments],
            attachments=(
                [
                    attachment.model_copy(deep=True)
                    for attachment in self.attachments
                ]
                if self.attachments is not None
                else []
            ),
        )


class StateEntry(PersistedModel):
    kind: str
    version: int
    mode: Literal["delta", "snapshot"]
    data: JsonValue

    @model_serializer(mode="wrap")
    def _serialize(
        self,
        handler: SerializerFunctionWrapHandler,
        info: SerializationInfo,
    ) -> dict[str, Any]:
        serialized = handler(self)
        # Null is a state value, not an absent entry. Compact file writes must
        # retain it, but explicit field selections still belong to the caller.
        if (
            self.data is None
            and info.exclude_none
            and "data" not in (info.exclude or {})
            and (info.include is None or "data" in info.include)
        ):
            serialized["data"] = None
        return serialized


class ErrorEntry(PersistedModel):
    message: str


class ExchangeNode(PersistedModel):
    parent_id: str | None = None
    children: list[str] = Field(default_factory=list)
    selected_child: str | None = None
    created_at: datetime
    status: Literal["pending", "ok", "error", "cancelled"]
    input: StoredMessage | None = None
    messages: list[CapturedMessage] = Field(default_factory=list)
    state: dict[str, StateEntry] = Field(default_factory=dict)
    error: ErrorEntry | None = None
    checkpoint: Literal["candidate", "valid", "invalid"] | None = None
    not_sent: bool | None = None

    @property
    def checkpoint_state(self) -> Literal["candidate", "valid", "invalid"]:
        if self.checkpoint is not None:
            return self.checkpoint
        if self.status != "pending":
            return "valid"
        if self.parent_id is None and self.input is None and not self.messages:
            return "valid"
        return "candidate"

    @property
    def is_checkpoint(self) -> bool:
        return self.checkpoint_state == "valid"


def _ancestor_path(
    nodes: dict[str, ExchangeNode], start: str | None
) -> list[str]:
    """Root-to-`start` node ids, following parent pointers.

    Raises on a cycle or a dangling parent reference.
    """
    path: list[str] = []
    visited: set[str] = set()
    cursor = start
    while cursor is not None:
        if cursor in visited:
            raise ValueError(
                f"Cycle detected in conversation nodes at {cursor!r}"
            )
        node = nodes.get(cursor)
        if node is None:
            raise ValueError(f"Dangling parent reference at {cursor!r}")
        visited.add(cursor)
        path.append(cursor)
        cursor = node.parent_id
    path.reverse()
    return path


class ConversationRecordV2(PersistedModel):
    """The v2 exchange-tree record, isolated from the released v1 model."""

    schema_version: Literal[2] = 2
    id: str
    title: str
    title_source: TitleSource | None = None
    response_count: int = 0
    created_at: datetime
    updated_at: datetime
    client_info: dict[str, str] = Field(default_factory=dict)
    nodes: dict[str, ExchangeNode] = Field(default_factory=dict)
    next_node_seq: int = 1
    active_leaf: str | None = None
    bookmark_state_id: str | None = None
    # The node the bookmark state id was minted for. A record with a state
    # id but no node id is unknown, so its state-id URL is cleared rather
    # than published: a stale pointer can never override the user's
    # selection.
    bookmark_node_id: str | None = None

    @property
    def root_id(self) -> str:
        """The unique node with no parent.

        Usually ``"n_0000"``, but an imported v1 record that already had a
        node named ``n_0000`` roots at a synthesized ``n_0000_<suffix>``
        instead — ask the record, never assume the literal.
        """
        roots = [
            node_id
            for node_id, node in self.nodes.items()
            if node.parent_id is None
        ]
        if len(roots) != 1:
            raise ValueError(
                "Conversation record must have exactly one root node; "
                f"found {len(roots)}"
            )
        return roots[0]

    def meta(self, *, size_bytes: int) -> ConversationMeta:
        return ConversationMeta(
            id=self.id,
            title=self.title,
            created_at=self.created_at,
            updated_at=self.updated_at,
            size_bytes=size_bytes,
        )

    def path_node_ids(self) -> list[str]:
        return _ancestor_path(self.nodes, self.active_leaf)

    def _children_by_id(self) -> dict[str, list[str]]:
        """Effective children, recovering omitted reverse links from parent ids."""
        children = {
            node_id: list(node.children) for node_id, node in self.nodes.items()
        }
        stored = {
            node_id: set(node.children) for node_id, node in self.nodes.items()
        }
        omitted = {node_id: [] for node_id in self.nodes}
        for child_id, node in self.nodes.items():
            parent_id = node.parent_id
            if (
                parent_id is not None
                and parent_id in children
                and child_id not in stored[parent_id]
            ):
                omitted[parent_id].append(child_id)
        for parent_id, child_ids in omitted.items():
            # Stable sorting preserves node insertion order for timestamp ties.
            child_ids.sort(key=lambda child_id: self.nodes[child_id].created_at)
            children[parent_id].extend(child_ids)
        return children

    def children_of(self, node_id: str | None) -> list[str]:
        if node_id is None:
            return [
                child_id
                for child_id, node in self.nodes.items()
                if node.parent_id is None
            ]
        if node_id not in self.nodes:
            raise ValueError(f"Unknown exchange id {node_id!r}")
        return self._children_by_id()[node_id]

    def siblings_of(self, node_id: str) -> list[str]:
        node = self.nodes.get(node_id)
        if node is None:
            raise ValueError(f"Unknown exchange id {node_id!r}")
        return self.children_of(node.parent_id)

    def require_checkpoint(self, node_id: str) -> ExchangeNode:
        node = self.nodes.get(node_id)
        if node is None:
            raise ValueError(f"Unknown exchange id {node_id!r}")
        if not node.is_checkpoint:
            raise ValueError(
                "The requested position is not a valid checkpoint."
            )
        return node

    def newest_child(self, children: list[str]) -> str | None:
        """Newest eligible child; insertion order breaks timestamp ties."""
        return (
            max(
                enumerate(children),
                key=lambda item: (self.nodes[item[1]].created_at, item[0]),
            )[1]
            if children
            else None
        )

    def _checkpoint_leaves(
        self,
        roots: list[str],
        children_by_id: dict[str, list[str]] | None = None,
    ) -> dict[str, str | None]:
        """Resolve coherent subtree destinations in one iterative postorder pass."""
        leaves: dict[str, str | None] = {}
        if children_by_id is None:
            children_by_id = self._children_by_id()
        visiting: set[str] = set()
        for root in roots:
            stack = [(root, False)]
            while stack:
                key, expanded = stack.pop()
                node = self.nodes.get(key)
                if node is None:
                    raise ValueError(f"Unknown exchange id {key!r}")
                if key in leaves:
                    continue
                if not expanded:
                    if key in visiting:
                        raise ValueError(
                            f"Cycle detected in conversation nodes at {key!r}"
                        )
                    visiting.add(key)
                    stack.append((key, True))
                    stack.extend(
                        (child, False)
                        for child in reversed(children_by_id[key])
                    )
                    continue
                eligible = [
                    child
                    for child in children_by_id[key]
                    if leaves[child] is not None
                ]
                selected = node.selected_child
                if selected not in eligible:
                    selected = self.newest_child(eligible)
                leaves[key] = (
                    leaves[selected]
                    if selected is not None
                    else (
                        key
                        # A known terminal incomplete leaf is an explicit
                        # display destination (browsable, never a
                        # continuation checkpoint); an unfinished producer
                        # stays ineligible.
                        if node.is_checkpoint
                        or node_is_terminal_incomplete(node)
                        else None
                    )
                )
                visiting.remove(key)
        return leaves

    def checkpoint_leaf(self, node_id: str) -> str | None:
        """Remembered coherent destination within a subtree, never its parent."""
        return self._checkpoint_leaves([node_id])[node_id]

    def checkpoint_siblings(self, node_id: str) -> list[str]:
        siblings = self.siblings_of(node_id)
        leaves = self._checkpoint_leaves(siblings)
        return [key for key in siblings if leaves[key] is not None]

    def set_active_leaf(self, node_id: str) -> None:
        if node_id not in self.nodes:
            raise ValueError(f"Unknown exchange id {node_id!r}")

        path = _ancestor_path(self.nodes, node_id)

        self.active_leaf = node_id
        for index, path_node_id in enumerate(path):
            self.nodes[path_node_id].selected_child = (
                path[index + 1] if index + 1 < len(path) else None
            )
        self.updated_at = utcnow()

    def subtree_leaf(self, node_id: str) -> str:
        if node_id not in self.nodes:
            raise ValueError(f"Unknown exchange id {node_id!r}")

        current = node_id
        children_by_id = self._children_by_id()
        visited: set[str] = set()
        while True:
            if current in visited:
                raise ValueError(
                    f"Cycle detected in selected-child pointers at {current!r}"
                )
            visited.add(current)
            children = children_by_id[current]
            if not children:
                return current

            selected = self.nodes[current].selected_child
            if selected in children:
                current = selected
                continue

            current = max(
                enumerate(children),
                key=lambda item: (self.nodes[item[1]].created_at, item[0]),
            )[1]

    def iter_visible_inputs(self) -> Iterator[tuple[str, int]]:
        """Yield ``(exchange id, display index)`` for each input-bearing
        exchange on the active path, in display order.

        The display index is the position of the exchange's input message
        in the rendered transcript: an input occupies one slot, and each
        of the exchange's messages occupies one.
        """
        displayed_index = 0
        for node_id in self.path_node_ids():
            node = self.nodes[node_id]
            if node.input is not None:
                yield node_id, displayed_index
                displayed_index += 1
            displayed_index += len(node.messages)

    def exchange_id_for_user_message_index(self, index: int) -> str:
        if index < 0:
            raise IndexError(f"Message index {index} out of range")

        for node_id, displayed_index in self.iter_visible_inputs():
            if displayed_index == index:
                return node_id
        raise IndexError(f"Message index {index} out of range")

    def path_sibling_metadata(self) -> dict[str, tuple[int, int]]:
        result: dict[str, tuple[int, int]] = {}
        root_id = self.root_id
        children_by_id = self._children_by_id()
        leaves = self._checkpoint_leaves([root_id], children_by_id)
        for node_id in self.path_node_ids():
            parent_id = self.nodes[node_id].parent_id
            sibling_ids = (
                [root_id] if parent_id is None else children_by_id[parent_id]
            )
            siblings = [key for key in sibling_ids if leaves[key] is not None]
            if node_id in siblings and len(siblings) > 1:
                result[node_id] = (siblings.index(node_id), len(siblings))
        return result

    def open_exchange(
        self,
        exchange_id: str,
        message: StoredMessage,
        *,
        parent_id: str | None = None,
    ) -> None:
        """Open one ordinary input-bearing exchange and select it.

        ``parent_id`` defaults to the active leaf (ordinary acceptance).
        A staged edit/retry passes its target's valid parent explicitly:
        the node is recorded and selected before any fallible
        preparation, so the attempt survives preparation failure and is
        never silently lost — while sharing this one construction and
        linking lifecycle with ordinary exchanges. Either way the whole
        ancestor path's selection pointers move to the new node, which
        for the default case is exactly the prior active path.
        """
        if exchange_id in self.nodes:
            raise ValueError(f"Duplicate exchange id {exchange_id!r}")
        if parent_id is None:
            parent_id = self.active_leaf
        elif parent_id not in self.nodes:
            raise ValueError(f"Unknown exchange id {parent_id!r}")
        self.nodes[exchange_id] = ExchangeNode(
            parent_id=parent_id,
            created_at=utcnow(),
            status="pending",
            checkpoint="candidate",
            input=message.model_copy(deep=True),
        )
        if parent_id is not None:
            self.nodes[parent_id].children.append(exchange_id)
        self.set_active_leaf(exchange_id)
        self.next_node_seq += 1
        self.updated_at = utcnow()

    def open_inputless_exchange(self) -> str:
        exchange_id = f"n_{self.next_node_seq:04d}"
        while exchange_id in self.nodes:
            self.next_node_seq += 1
            exchange_id = f"n_{self.next_node_seq:04d}"
        parent_id = self.active_leaf
        self.nodes[exchange_id] = ExchangeNode(
            parent_id=parent_id,
            created_at=utcnow(),
            status="pending",
            checkpoint="candidate",
        )
        if parent_id is not None:
            self.nodes[parent_id].children.append(exchange_id)
            self.nodes[parent_id].selected_child = exchange_id
        self.active_leaf = exchange_id
        self.next_node_seq += 1
        self.updated_at = utcnow()
        return exchange_id

    def append_message(
        self,
        exchange_id: str,
        message: CapturedMessage,
        *,
        settles: bool = True,
    ) -> None:
        """Append a complete message in commit order.

        A complete assistant message settles its node unless ``settles`` is
        false, which retains it as display inside a pending exchange that
        a later response will settle.
        """
        node = self.nodes.get(exchange_id)
        if node is None:
            raise ValueError(f"Unknown exchange id {exchange_id!r}")
        node.messages.append(message)
        if message.role == "assistant" and settles:
            node.checkpoint = "candidate"
            node.status = "ok"
            node.error = None
        self.updated_at = utcnow()

    def append_stream_message(
        self, exchange_id: str, message: CapturedMessage
    ) -> None:
        node = self.nodes.get(exchange_id)
        if node is None:
            raise ValueError(f"Unknown exchange id {exchange_id!r}")
        node.messages.append(message)
        node.status = "pending"
        node.checkpoint = "candidate"
        node.error = None
        self.updated_at = utcnow()

    def replace_stream_message(
        self, exchange_id: str, message: CapturedMessage
    ) -> None:
        node = self.nodes.get(exchange_id)
        if node is None:
            raise ValueError(f"Unknown exchange id {exchange_id!r}")
        if not node.messages:
            raise ValueError(
                f"Cannot replace missing stream message for exchange {exchange_id!r}"
            )
        node.messages[-1] = message
        self.updated_at = utcnow()

    def finish_exchange(
        self,
        exchange_id: str,
        status: Literal["ok", "error", "cancelled"],
        error: str | None,
    ) -> None:
        node = self.nodes.get(exchange_id)
        if node is None:
            raise ValueError(f"Unknown exchange id {exchange_id!r}")
        node.status = status
        node.error = (
            ErrorEntry(message=project_history_error_message(error))
            if status == "error"
            else None
        )
        self.updated_at = utcnow()


# Keys that appear on v1 nodes but never on v2 exchange data. v2 nodes say
# `parent_id` where v1 says `parent`, and v1 carries `turns` (raw 0.6.x disk
# nodes say `turn_ids`) plus an optional `ui` render cache. `children` and
# `selected_child` exist in both, so they are not discriminative.
_V1_ONLY_NODE_KEYS = frozenset({"parent", "turns", "ui", "turn_ids"})


def _is_v1_shaped(data: dict[str, Any]) -> bool:
    """Whether a `schema_version`-less dict is v1-shaped.

    Records that predate the schema_version marker are v1
    (check_schema_version's None→1 convention), but so is markerless v2
    input built against the current model, so shape decides: `current_leaf`
    is the one v1-only top-level key (v2 says `active_leaf`), and v1 nodes
    carry the keys in _V1_ONLY_NODE_KEYS. Absent every v1 signal the dict
    is treated as v2 -- the current version, and the class validating it.
    """
    if "current_leaf" in data:
        return True
    nodes = data.get("nodes")
    if isinstance(nodes, dict):
        for node in nodes.values():
            if isinstance(node, ConversationNode):
                return True
            if isinstance(node, dict) and _V1_ONLY_NODE_KEYS & node.keys():
                return True
    return False


class ConversationRecord(ConversationRecordV2):
    """The CURRENT conversation record version (v2).

    This name always tracks the current schema; the released forms are
    named by their versions (`ConversationRecordV1`, `ConversationRecordV2`).
    It is the validation/construction entry point, not the runtime record
    type: the controller and recorder build plain `ConversationRecordV2`
    objects, which is the type stores receive in `put()` and should
    isinstance-check against. Validating v1-shaped input -- a v1 dict or
    model instance -- runs the v1→v2 import, so
    custom stores written against the v1 API that call
    `ConversationRecord.model_validate*` keep working and receive a v2
    record. Stores may also hand back a `ConversationRecordV1` instance
    directly; the controller upgrades it on read. Lossy-import warnings
    are discarded here (reads must not re-warn); use
    `import_v1_record_with_warnings` to collect them.
    """

    @model_validator(mode="before")
    @classmethod
    def _upgrade_v1(cls, data: Any) -> Any:
        # Deferred import: _history_v1 imports this module, so a
        # top-level import would be circular.
        from ._history_v1 import import_v1_record

        if isinstance(data, ConversationRecordV1):
            # The import yields a ConversationRecordV2, which pydantic will
            # not accept as model input for this subclass; hand validation a
            # dict re-built from the imported record.
            return import_v1_record(data).model_dump()
        if isinstance(data, ConversationRecordV2) and not isinstance(
            data, ConversationRecord
        ):
            # A plain v2 instance (built by the controller/recorder, or
            # cached by a store) is already current; pydantic refuses a
            # base-class instance as input for this subclass, so hand
            # validation an equal dict instead.
            return data.model_dump()
        if isinstance(data, dict):
            # An explicit `schema_version: 1` is always v1. A missing marker
            # means the record predates it (check_schema_version's None→1
            # convention) -- but only when the dict is v1-shaped, since v2
            # kwargs built without the marker are current-version input, not
            # v1. Invalid v1 input raises here as a ConversationRecordV1
            # error, the same shape the v1-era model gave.
            version = data.get("schema_version")
            if version == 1 or (version is None and _is_v1_shaped(data)):
                return import_v1_record(
                    ConversationRecordV1.model_validate(data)
                ).model_dump()
        return data


def new_conversation_record_v2(
    *,
    title: str,
    client_info: dict[str, str],
    id: str | None = None,
) -> ConversationRecordV2:
    now = utcnow()
    root_id = "n_0000"
    return ConversationRecordV2(
        id=id or new_conversation_id(),
        title=title,
        created_at=now,
        updated_at=now,
        client_info=client_info,
        nodes={
            root_id: ExchangeNode(
                parent_id=None,
                created_at=now,
                status="pending",
                checkpoint="valid",
            )
        },
        active_leaf=root_id,
    )


def new_conversation_id() -> str:
    # Time-prefixed for rough sortability; token for uniqueness.
    # (Avoids a ULID dependency. Ordering in the UI comes from the store
    # metadata timestamps, never from the id.)
    # Same-millisecond collisions are astronomically unlikely (40 bits of
    # token entropy) but not impossible; a collision would be last-writer-wins.
    return f"c_{int(time.time() * 1000):013x}{secrets.token_hex(5)}"


def utcnow() -> datetime:
    return datetime.now(timezone.utc).replace(microsecond=0)
