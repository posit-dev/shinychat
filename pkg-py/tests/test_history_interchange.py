"""Display-only interchange of schema-2 records between Python and R.

Schema 2 promises that either language can open the other's record and
display every exchange. It does not promise model continuation: chatlas and
ellmer store native turns differently, so foreign model state loads
read-only (``model_unavailable``), is never handed to the local client, and
survives browsing untouched.

The fixtures live in ``tests/shared/`` and were produced by each language's
real history path (``make r-sync-fixtures`` vendors them into pkg-r):

- ``history-interchange-python-origin.json``: written by this module's
  generator, a real ``Chat`` + ``chatlas`` client over a mocked transport.
  R opens it in ``test-chat_history_v2_interchange.R``.
- ``history-interchange-r-origin.json``: written by the R test's generator,
  a real ``chat_server()`` + ellmer client. Python opens it here.

Regenerate the Python-origin fixture with
``SHINYCHAT_WRITE_INTERCHANGE_FIXTURE=1 make py-check-unit FILTER=interchange``,
then ``make r-sync-fixtures``.
"""

from __future__ import annotations

import asyncio
import copy
import json
import os
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Any, cast

import httpx
import pytest
from shiny import reactive
from shiny.module import ResolvedId
from shiny.session import session_context
from shinychat import Chat
from shinychat._history import HistoryOptions
from shinychat._history_store import FileConversationStore
from shinychat._history_types import ConversationRecordV2
from test_history_controller import _RealHistorySession

chatlas = pytest.importorskip("chatlas")

SHARED = Path(__file__).resolve().parents[2] / "tests" / "shared"
PYTHON_ORIGIN = SHARED / "history-interchange-python-origin.json"
R_ORIGIN = SHARED / "history-interchange-r-origin.json"
CHAT_ID = "interchange"


def _sse(text: str, *, finish: bool = False) -> bytes:
    chunk = {
        "id": "chunk",
        "object": "chat.completion.chunk",
        "created": 0,
        "model": "stub",
        "choices": [
            {
                "index": 0,
                "delta": {"role": "assistant", "content": text},
                "finish_reason": "stop" if finish else None,
            }
        ],
    }
    return f"data: {json.dumps(chunk)}\n\n".encode()


class _Transport:
    """A chat-completions endpoint that answers `reply: <last user text>`."""

    def __init__(self) -> None:
        self.requests: list[dict[str, Any]] = []

    async def handler(self, request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content)
        self.requests.append(body)
        last = body["messages"][-1]["content"]
        if not isinstance(last, str):
            last = "".join(p["text"] for p in last if p["type"] == "text")

        async def stream() -> AsyncIterator[bytes]:
            yield _sse(f"reply: {last}")
            yield _sse("", finish=True)
            yield b"data: [DONE]\n\n"

        return httpx.Response(
            200,
            headers={"content-type": "text/event-stream"},
            content=stream(),
        )


class _Harness:
    def __init__(
        self,
        chat: Chat,
        session: _RealHistorySession,
        transport: _Transport,
        store: FileConversationStore,
    ) -> None:
        self.chat = chat
        self.session = session
        self.transport = transport
        self.store = store
        self.seq = 0
        self.values: dict[str, Any] = {}
        self.restored: list[dict[str, Any]] = []

    @property
    def client(self) -> Any:
        return self.chat.client.value  # type: ignore[union-attr]

    @property
    def controller(self) -> Any:
        controller = self.chat.history._controller
        assert controller is not None
        return controller

    @property
    def recorder(self) -> Any:
        return self.controller._exchange_recorder

    async def submit(self, text: str) -> None:
        self.seq += 1
        cast(Any, self.session.input[self.chat.user_input_id]).set(
            {"text": text, "attachments": [], "seq": self.seq}
        )
        await reactive.flush()
        await self.settled()

    async def settled(self) -> None:
        async def wait() -> None:
            while True:
                with reactive.isolate():
                    status = self.chat.latest_message_stream.status()
                if (
                    status != "running"
                    and self.chat._transcript.active_stream_id is None
                ):
                    return
                await asyncio.sleep(0.01)

        await asyncio.wait_for(wait(), timeout=5)
        await reactive.flush()
        await asyncio.sleep(0.01)
        await reactive.flush()


async def _open_harness(store_dir: Path, system_prompt: str | None):
    session = _RealHistorySession()
    session.input[ResolvedId(f"{CHAT_ID}_user_input")] = reactive.Value()
    transport = _Transport()
    http_client = httpx.AsyncClient(
        transport=httpx.MockTransport(transport.handler)
    )
    client = chatlas.ChatOpenAICompletions(
        api_key="stub",
        model="stub",
        system_prompt=system_prompt,
        kwargs={"http_client": http_client},
    )
    store = FileConversationStore(store_dir)
    with session_context(cast(Any, session)):
        chat = Chat(
            CHAT_ID,
            client=client,
            history=HistoryOptions(
                restore_mode="none",
                scope="interchange",
                store=store,
                title=None,
            ),
        )
    await reactive.flush()
    harness = _Harness(chat, session, transport, store)
    chat.history.on_save(lambda values: values.update(harness.values))
    chat.history.on_restore(harness.restored.append)
    return harness, http_client


@pytest.fixture
async def harness(tmp_path: Path):
    built, http_client = await _open_harness(tmp_path, "Answer briefly.")
    try:
        yield built
    finally:
        with reactive.isolate():
            built.chat.latest_message_stream.cancel()
        await asyncio.sleep(0)
        built.chat.destroy()
        await http_client.aclose()


def _store_dir(harness: _Harness) -> Path:
    assert harness.store._dir is not None
    return Path(harness.store._dir)


def _display(record: ConversationRecordV2, leaf: str) -> list[list[str]]:
    """The selected path's replayed rows as `[role, text]` pairs."""
    probe = record.model_copy(deep=True)
    probe.active_leaf = leaf
    rows: list[list[str]] = []
    for node_id in probe.path_node_ids():
        node = probe.nodes[node_id]
        if node.input is not None:
            rows.append(["user", cast(Any, node.input.segments[0]).content])
        for message in node.messages:
            stored = message.as_stored_message()
            rows.append([stored.role, cast(Any, stored.segments[0]).content])
    return rows


# --- Python-origin fixture generator ---------------------------------------


@pytest.mark.anyio
@pytest.mark.skipif(
    os.environ.get("SHINYCHAT_WRITE_INTERCHANGE_FIXTURE") != "1",
    reason="Set SHINYCHAT_WRITE_INTERCHANGE_FIXTURE=1 to regenerate.",
)
async def test_write_python_origin_interchange_fixture(
    harness: _Harness,
) -> None:
    harness.values = {"tab": "first"}
    await harness.submit("first question")
    harness.values = {"tab": "second"}
    await harness.submit("second question")
    harness.values = {"tab": "edited"}
    await harness.controller.handle_edit(
        2, "edited question", request_id="edit-1"
    )
    await harness.settled()

    record = harness.recorder.record
    assert record is not None
    raw = json.loads(
        next(_store_dir(harness).rglob("record.json")).read_text("utf-8")
    )
    edited = record.active_leaf
    # Fields a newer writer might add; every reader must carry them through.
    raw["x_future_record_field"] = "kept"
    raw["nodes"][edited]["x_future_node_field"] = {"kept": True}
    raw["nodes"][edited]["state"]["shinychat:turns"]["x_future_entry_field"] = [
        1,
        "two",
    ]
    original = next(
        key
        for key in record.nodes[record.nodes[edited].parent_id].children
        if key != edited
    )
    fixture = {
        "description": (
            "A schema-2 record written by Python's FileConversationStore "
            "from a real Chat + chatlas client (mocked transport). Opened "
            "by R as display-only interchange. Regenerate with "
            "SHINYCHAT_WRITE_INTERCHANGE_FIXTURE=1 make py-check-unit "
            "FILTER=interchange, then make r-sync-fixtures. The x_future_* "
            "fields stand in for fields a newer writer adds."
        ),
        "origin": "python",
        "record": raw,
        "expect": {
            "active_leaf": edited,
            "sibling_leaf": original,
            "display": {
                edited: _display(record, edited),
                original: _display(record, original),
            },
        },
    }
    PYTHON_ORIGIN.write_text(
        json.dumps(fixture, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )


# --- Readers ----------------------------------------------------------------


def _fixture(path: Path) -> dict[str, Any]:
    return json.loads(path.read_text(encoding="utf-8"))


class _Observed:
    """What the browser was shown and told while the harness ran."""

    def __init__(self, harness: _Harness) -> None:
        self.screen: list[list[str]] = []
        self.actions: list[dict[str, Any]] = []
        self.set_turns: list[list[Any]] = []
        chat = harness.chat
        restore_message = chat._restore_bookmark_message
        clear_screen = chat._clear_messages_screen_only
        send_action = chat._send_action
        client = harness.client
        set_turns = client.set_turns

        async def record_message(message: dict[str, Any], **kwargs: Any):
            self.screen.append(
                [message["role"], message["segments"][0]["content"]]
            )
            return await restore_message(message, **kwargs)

        async def record_clear() -> None:
            self.screen.clear()
            await clear_screen()

        async def record_action(action: dict[str, Any], *args: Any) -> None:
            self.actions.append(action)
            await send_action(cast(Any, action), *args)

        def record_set_turns(turns: list[Any]) -> None:
            self.set_turns.append(list(turns))
            set_turns(turns)

        chat._restore_bookmark_message = record_message  # type: ignore[method-assign]
        chat._clear_messages_screen_only = record_clear  # type: ignore[method-assign]
        chat._send_action = record_action  # type: ignore[method-assign]
        client.set_turns = record_set_turns

    def last(self, type_: str) -> dict[str, Any]:
        return next(a for a in reversed(self.actions) if a["type"] == type_)


async def _open_foreign(
    harness: _Harness, raw: dict[str, Any]
) -> tuple[ConversationRecordV2, _Observed]:
    """Store `raw` as the file store would read it, then switch to it."""
    controller = harness.controller
    record = ConversationRecordV2.model_validate(copy.deepcopy(raw))
    record_dir = _store_dir(harness) / "foreign" / record.id
    record_dir.mkdir(parents=True)
    (record_dir / "record.json").write_text(json.dumps(raw), "utf-8")
    observed = _Observed(harness)

    async def get(_partition: Any, conv_id: str) -> Any:
        assert conv_id == record.id
        text = (record_dir / "record.json").read_text("utf-8")
        return ConversationRecordV2.model_validate(json.loads(text))

    async def put(_partition: Any, stored: Any) -> None:
        if stored.id == record.id:
            (record_dir / "record.json").write_text(
                stored.model_dump_json(exclude_none=True), "utf-8"
            )

    harness.store.get = get  # type: ignore[method-assign]
    harness.store.put = put  # type: ignore[method-assign]
    await controller.switch_to(record.id)
    return record, observed


def _stored(harness: _Harness, conv_id: str) -> dict[str, Any]:
    path = _store_dir(harness) / "foreign" / conv_id / "record.json"
    return json.loads(path.read_text("utf-8"))


def _opaque(raw: dict[str, Any]) -> dict[str, Any]:
    """Everything browsing must leave untouched: the record without its
    selection pointers and write timestamp, with schema defaults filled."""
    out = copy.deepcopy(raw)
    out.pop("active_leaf", None)
    out.pop("updated_at", None)
    for node in out["nodes"].values():
        node.pop("selected_child", None)
        # Python's writer materializes the schema default for an input's
        # attachments; an absent list and `[]` mean the same thing.
        if node.get("input") is not None:
            node["input"].setdefault("attachments", [])
    return out


@pytest.mark.anyio
async def test_python_opens_an_r_origin_record_for_display_only(
    harness: _Harness,
) -> None:
    fixture = _fixture(R_ORIGIN)
    raw = fixture["record"]
    expect = fixture["expect"]
    active, sibling = expect["active_leaf"], expect["sibling_leaf"]
    # The fixture is real R output: ellmer turns as serialized strings and a
    # legacy input version marker.
    turns = raw["nodes"][active]["state"]["shinychat:turns"]
    assert turns["kind"] == "shinychat:turns"
    assert all(isinstance(t, str) for t in turns["data"])
    assert any(
        node.get("input", {}).get("version") == 1
        for node in raw["nodes"].values()
    )
    assert raw["x_future_record_field"] == "kept"
    assert "x_future_entry_field" in turns

    with pytest.warns(UserWarning, match="model context is unavailable"):
        record, observed = await _open_foreign(harness, raw)

    recorder = harness.recorder
    assert recorder.record.active_leaf == active
    assert observed.screen == expect["display"][active]
    assert recorder.read_only_reason == "model_unavailable"
    assert not recorder.source_isolated
    assert not recorder.continuation_allowed
    metadata = observed.last("history_update")
    assert metadata["active_read_only"] is True
    assert metadata["active_read_only_reason"] == "model_unavailable"
    # The local client never sees R's turns or prompt, and the app never
    # receives R's values.
    assert observed.set_turns in ([], [[]])
    assert harness.client.get_turns() == []
    assert harness.client.system_prompt == "Answer briefly."
    assert harness.restored == []
    assert harness.transport.requests == []

    # Typed follow-up is refused coherently: nothing reaches the provider or
    # the record.
    harness.seq += 1
    cast(Any, harness.session.input[harness.chat.user_input_id]).set(
        {
            "text": "follow up",
            "attachments": [],
            "seq": harness.seq,
            "client_message_id": "follow-up",
        }
    )
    await reactive.flush()
    assert observed.last("input_rejected")["id"] == "follow-up"
    assert harness.transport.requests == []
    assert set(recorder.record.nodes) == set(raw["nodes"])

    # Branch navigation replays the sibling without touching the client.
    with pytest.warns(UserWarning):
        await harness.controller.handle_navigate(2, "prev", request_id="nav-1")
    assert recorder.record.active_leaf == sibling
    assert observed.screen == expect["display"][sibling]
    assert recorder.read_only_reason == "model_unavailable"
    assert harness.client.get_turns() == []
    assert all(turns == [] for turns in observed.set_turns)
    assert harness.restored == []
    assert harness.transport.requests == []

    await harness.controller.handle_navigate(2, "next", request_id="nav-2")
    assert recorder.record.active_leaf == active
    assert observed.screen == expect["display"][active]

    # Browsing wrote the selection back without certifying or rewriting
    # R's native state, legacy marker, or any other field.
    stored = _stored(harness, record.id)
    assert _opaque(stored) == _opaque(raw)


@pytest.mark.anyio
async def test_python_reopens_its_own_interchange_fixture_writable(
    harness: _Harness,
) -> None:
    # Control: the classification above is about origin, not the fixture.
    fixture = _fixture(PYTHON_ORIGIN)
    record, observed = await _open_foreign(harness, fixture["record"])
    expect = fixture["expect"]
    recorder = harness.recorder
    assert observed.screen == expect["display"][expect["active_leaf"]]
    assert recorder.read_only_reason is None
    assert recorder.continuation_allowed
    assert harness.client.get_turns() != []
    assert harness.restored == [{"tab": "edited"}]


def test_unsupported_outer_schema_version_stays_fatal() -> None:
    for path in (R_ORIGIN, PYTHON_ORIGIN):
        raw = _fixture(path)["record"]
        raw["schema_version"] = 3
        with pytest.raises(ValueError):
            ConversationRecordV2.model_validate(raw)


@pytest.mark.anyio
async def test_foreign_values_alone_skip_on_restore_but_keep_display(
    harness: _Harness,
) -> None:
    # Compatible turns and prompt, but the selected position's values are
    # another language's: display replays and the model context restores,
    # yet the app never receives the values and the view is restricted.
    fixture = _fixture(PYTHON_ORIGIN)
    raw = copy.deepcopy(fixture["record"])
    expect = fixture["expect"]
    active = expect["active_leaf"]
    raw["nodes"][active]["state"]["shinychat:values"]["kind"] = (
        "shinychat:values"
    )

    with pytest.warns(UserWarning, match="another shinychat language"):
        _record, observed = await _open_foreign(harness, raw)

    recorder = harness.recorder
    assert observed.screen == expect["display"][active]
    assert harness.restored == []
    assert recorder.read_only_reason == "app_restore_failed"
    assert not recorder.continuation_allowed
    assert harness.client.get_turns() != []


def test_foreign_entries_validate_without_applying() -> None:
    from shinychat import _history_plan as plan

    record = ConversationRecordV2.model_validate(_fixture(R_ORIGIN)["record"])
    # R's serialized-string turns and its kinds are not malformed here.
    plan.validate_active_path_state(record)
    assert record.active_leaf is not None
    assert plan.resolve_path_values(record, record.active_leaf) is None
    prompt = tuple(
        (node_id, record.nodes[node_id].state["shinychat:system_prompt"])
        for node_id in record.path_node_ids()
    )

    class _PromptAdapter:
        def has_system_prompt(self) -> bool:
            return True

    assert "another shinychat language" in str(
        plan._system_prompt_capability_mismatch(
            prompt, adapter=cast(Any, _PromptAdapter())
        )
    )

    # Only the other language's exact kind is foreign; any other
    # unexpected kind of a builtin entry stays malformed.
    root = record.nodes[record.root_id]
    root.state["shinychat:values"].kind = "nonsense"
    with pytest.raises(ValueError, match="shinychat:values"):
        plan.validate_active_path_state(record)
