from __future__ import annotations

import asyncio
import json
import logging
import os
import shutil
import threading
import time
from datetime import timedelta
from pathlib import Path
from typing import Any, cast

import pytest
import shinychat._history_store as history_store_module
from htmltools import HTMLDependency, tags
from shinychat._chat_types import StoredMessage, StoredSegment
from shinychat._history_client import as_turns_adapter
from shinychat._history_store import (
    ConversationPartition,
    FileConversationStore,
    InMemoryConversationStore,
    _write_record_tmp,  # pyright: ignore[reportPrivateUsage]
    resolve_store,
    safe_conv_path,
    sanitize_scope,
)
from shinychat._history_types import (
    MAX_SCHEMA_VERSION,
    CapturedMessage,
    ConversationRecordV1,
    ConversationRecordV2,
    UnsupportedSchemaVersionError,
    new_conversation_record,
    new_conversation_record_v2,
)
from shinychat._history_v1 import import_v1_record


@pytest.fixture
def store(tmp_path: Path) -> FileConversationStore:
    return FileConversationStore(dir=tmp_path)


def part(chat_id: str = "chat", scope: str = "alice") -> ConversationPartition:
    return ConversationPartition(chat_id=chat_id, scope=scope)


STORE_MATRIX_PATH = (
    Path(__file__).resolve().parents[2]
    / "tests"
    / "shared"
    / "history-store-fixture-matrix.json"
)
STORE_MATRIX = {
    case["name"]: case
    for case in json.loads(STORE_MATRIX_PATH.read_text(encoding="utf-8"))
}
WORKED_EXAMPLE_PATH = (
    Path(__file__).resolve().parent
    / "fixtures"
    / "history-v2-worked-example.json"
)


def _conv_dir(tmp_path: Path, rec: ConversationRecordV1) -> Path:
    return tmp_path / sanitize_scope("chat") / sanitize_scope("alice") / rec.id


def _file_snapshot(path: Path) -> dict[str, bytes]:
    return {
        file.name: file.read_bytes()
        for file in path.iterdir()
        if file.is_file()
    }


class _ConversationRecordV2Subclass(ConversationRecordV2):
    pass


@pytest.mark.anyio
async def test_put_get_round_trip(store: FileConversationStore):
    rec = new_conversation_record(title="penguins")
    rec.append_linear([{"role": "user", "content": "hi"}])
    rec.append_linear(
        [{"role": "assistant", "content": "hello"}],
        ui=[
            {
                "role": "assistant",
                "segments": [{"content": "hello", "content_type": "markdown"}],
            }
        ],
    )
    await store.put(part(scope="alice"), rec)
    got = await store.get(part(scope="alice"), rec.id)
    assert got is not None
    assert isinstance(got, ConversationRecordV1)
    assert got.id == rec.id
    assert got.title == rec.title
    assert got.next_node_seq == rec.next_node_seq
    assert got.current_leaf == rec.current_leaf
    for nid in rec.nodes:
        assert got.nodes[nid].turns == rec.nodes[nid].turns
        assert got.nodes[nid].children == rec.nodes[nid].children
        assert got.nodes[nid].parent == rec.nodes[nid].parent
        assert got.nodes[nid].ui == rec.nodes[nid].ui


@pytest.mark.anyio
async def test_v2_put_get_round_trip_uses_one_atomic_document(
    store: FileConversationStore, tmp_path: Path
):
    input_message = StoredMessage(
        role="user",
        segments=[StoredSegment(content="hello", content_type="markdown")],
    )
    response = StoredMessage(
        role="assistant",
        segments=[StoredSegment(content="hi", content_type="markdown")],
    )
    rec = new_conversation_record_v2(
        title="hello",
        client_info={"kind": "test"},
    )
    rec.open_exchange("exchange-1", input_message)
    rec.append_message(
        "exchange-1",
        CapturedMessage.from_stored_message(response, icon=None),
    )

    await store.put(part(scope="alice"), rec)
    got = await FileConversationStore(dir=tmp_path).get(
        part(scope="alice"), rec.id
    )

    assert got == rec
    conv_dir = (
        tmp_path / sanitize_scope("chat") / sanitize_scope("alice") / rec.id
    )
    assert {path.name for path in conv_dir.iterdir()} == {"record.json"}


@pytest.mark.anyio
@pytest.mark.parametrize("backend", ["memory", "file"])
async def test_v2_worked_example_round_trips_through_each_store(
    backend: str, tmp_path: Path
):
    raw = json.loads(WORKED_EXAMPLE_PATH.read_text(encoding="utf-8"))
    record = ConversationRecordV2.model_validate(raw)
    partition = part(scope="worked-example")
    store = (
        InMemoryConversationStore()
        if backend == "memory"
        else FileConversationStore(dir=tmp_path)
    )

    await store.put(partition, record)
    reader = (
        store if backend == "memory" else FileConversationStore(dir=tmp_path)
    )
    loaded = await reader.get(partition, record.id)

    assert isinstance(loaded, ConversationRecordV2)
    assert loaded == record
    assert loaded.path_node_ids() == ["x_00", "x_01", "x_03", "x_04"]
    path_inputs = [
        loaded.nodes[node_id].input
        for node_id in loaded.path_node_ids()
        if loaded.nodes[node_id].input is not None
    ]
    assert all(message is not None for message in path_inputs)
    assert [
        message.content for message in path_inputs if message is not None
    ] == [
        "Summarize the attached CSV",
        "Now plot revenue by month",
    ]
    assert [
        message.as_stored_message().content
        for node_id in loaded.path_node_ids()
        for message in loaded.nodes[node_id].messages
        if message.role == "user"
    ] == []
    assert loaded.nodes["x_02"].status == "error"
    assert loaded.nodes["x_02"].error is not None
    assert loaded.nodes["x_02"].error.message == "Provider timeout"
    assert loaded.nodes["x_04"].input is None


@pytest.mark.anyio
async def test_v2_file_read_modify_write_preserves_unknown_fields(
    tmp_path: Path,
) -> None:
    raw = json.loads(WORKED_EXAMPLE_PATH.read_text(encoding="utf-8"))
    unknown = {
        "future_false": False,
        "future_zero": 0,
        "future_empty": {},
        "future_nested": {"items": [None, False, 0, {}, []]},
    }
    raw.update(unknown)
    raw["nodes"]["x_00"].update(unknown)
    raw["nodes"]["x_00"]["state"]["shinychat:values"].update(unknown)
    # Null and absent mean the same for optional fields, so a top-level null
    # is written like any other None: omitted.
    raw["future_null"] = None
    partition = part(scope="future-fields")
    record_file = (
        tmp_path
        / sanitize_scope("chat")
        / sanitize_scope("future-fields")
        / raw["id"]
        / "record.json"
    )
    record_file.parent.mkdir(parents=True)
    record_file.write_text(json.dumps(raw), encoding="utf-8")
    store = FileConversationStore(dir=tmp_path)

    loaded = await store.get(partition, raw["id"])
    assert isinstance(loaded, ConversationRecordV2)
    detached = loaded.model_copy(deep=True)
    loaded.title = "Renamed"
    await store.put(partition, loaded)

    written = json.loads(record_file.read_text(encoding="utf-8"))
    locations = [
        written,
        written["nodes"]["x_00"],
        written["nodes"]["x_00"]["state"]["shinychat:values"],
    ]
    for location in locations:
        assert {key: location[key] for key in unknown} == unknown
    # Deep copies at all three model boundaries must not alias the source.
    assert detached.__pydantic_extra__ is not None
    detached.__pydantic_extra__["future_nested"]["items"].append("changed")
    assert detached.nodes["x_00"].__pydantic_extra__ is not None
    detached.nodes["x_00"].__pydantic_extra__["future_nested"]["items"].append(
        "changed"
    )
    entry = detached.nodes["x_00"].state["shinychat:values"]
    assert entry.__pydantic_extra__ is not None
    entry.__pydantic_extra__["future_nested"]["items"].append("changed")
    dumped = json.loads(loaded.model_dump_json(exclude_none=True))
    for location in (
        dumped,
        dumped["nodes"]["x_00"],
        dumped["nodes"]["x_00"]["state"]["shinychat:values"],
    ):
        assert {key: location[key] for key in unknown} == unknown
    assert "future_null" not in written


@pytest.mark.anyio
async def test_v2_file_rewrite_preserves_unknown_message_fields(
    tmp_path: Path,
) -> None:
    raw = json.loads(WORKED_EXAMPLE_PATH.read_text(encoding="utf-8"))
    input_message = raw["nodes"]["x_01"]["input"]
    input_message["future_input"] = "kept"
    input_message["segments"][0]["future_segment"] = {"x": None}
    input_message["attachments"] = [
        {
            "mime": "text/plain",
            "name": "a.txt",
            "size": 1,
            "data_url": "data:text/plain;base64,YQ==",
            "future_attachment": "kept",
        }
    ]
    message = raw["nodes"]["x_01"]["messages"][0]
    message["future_message"] = "kept"
    message["segments"].append(
        {
            "type": "web_search_results",
            "version": 1,
            "future_block": "kept",
            "sources": [
                {"url": "https://example.com", "future_source": "kept"}
            ],
        }
    )
    raw["nodes"]["x_02"]["error"]["future_error"] = "kept"
    partition = part(scope="future-messages")
    record_file = (
        tmp_path
        / sanitize_scope("chat")
        / sanitize_scope("future-messages")
        / raw["id"]
        / "record.json"
    )
    record_file.parent.mkdir(parents=True)
    record_file.write_text(json.dumps(raw), encoding="utf-8")
    store = FileConversationStore(tmp_path)

    loaded = await store.get(partition, raw["id"])
    assert isinstance(loaded, ConversationRecordV2)
    loaded.title = "Renamed"
    await store.put(partition, loaded)

    written = json.loads(record_file.read_text(encoding="utf-8"))
    assert written["nodes"]["x_01"]["input"]["future_input"] == "kept"
    assert written["nodes"]["x_01"]["input"]["segments"][0][
        "future_segment"
    ] == {"x": None}
    assert (
        written["nodes"]["x_01"]["input"]["attachments"][0]["future_attachment"]
        == "kept"
    )
    saved_message = written["nodes"]["x_01"]["messages"][0]
    assert saved_message["future_message"] == "kept"
    assert saved_message["segments"][-1]["future_block"] == "kept"
    assert (
        saved_message["segments"][-1]["sources"][0]["future_source"] == "kept"
    )
    assert written["nodes"]["x_02"]["error"]["future_error"] == "kept"


@pytest.mark.anyio
async def test_v2_put_failure_keeps_previous_document(
    store: FileConversationStore,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
):
    input_message = StoredMessage(
        role="user",
        segments=[StoredSegment(content="hello", content_type="markdown")],
    )
    rec = new_conversation_record_v2(
        title="hello",
        client_info={"kind": "test"},
    )
    rec.open_exchange("exchange-1", input_message)
    await store.put(part(scope="alice"), rec)

    conv_dir = (
        tmp_path / sanitize_scope("chat") / sanitize_scope("alice") / rec.id
    )
    before = (conv_dir / "record.json").read_bytes()
    rec.nodes["exchange-1"].status = "ok"
    original_replace = os.replace

    monkeypatch.setattr(
        os,
        "replace",
        lambda *args: (_ for _ in ()).throw(
            OSError("injected replace failure")
        ),
    )
    with pytest.raises(OSError, match="injected replace failure"):
        await store.put(part(scope="alice"), rec)

    assert (conv_dir / "record.json").read_bytes() == before
    assert not list(conv_dir.glob(".record.*.tmp"))
    monkeypatch.setattr(os, "replace", original_replace)
    await store.put(part(scope="alice"), rec)

    reloaded = await FileConversationStore(tmp_path).get(
        part(scope="alice"), rec.id
    )
    assert reloaded is not None
    assert isinstance(reloaded, ConversationRecordV2)
    assert reloaded.nodes["exchange-1"].status == "ok"


def test_concurrent_puts_of_one_conversation_use_distinct_temp_files(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    store = FileConversationStore(dir=tmp_path)
    rec = new_conversation_record_v2(title="race", client_info={})
    conv_dir = (
        tmp_path / sanitize_scope("chat") / sanitize_scope("alice") / rec.id
    )

    # Hold both puts between "temp file written" and "temp file renamed" so a
    # shared temp name would be overwritten/renamed out from under one of them.
    barrier = threading.Barrier(2, timeout=10)
    seen_tmps: list[str] = []
    original_replace = os.replace

    def replace_after_both_wrote(src: Any, dst: Any) -> None:
        seen_tmps.append(Path(src).name)
        barrier.wait()
        original_replace(src, dst)

    monkeypatch.setattr(os, "replace", replace_after_both_wrote)

    errors: list[BaseException] = []

    def run_put() -> None:
        try:
            asyncio.run(store.put(part(scope="alice"), rec))
        except BaseException as e:
            errors.append(e)

    threads = [threading.Thread(target=run_put) for _ in range(2)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=20)

    assert not errors
    assert len(set(seen_tmps)) == 2
    assert not list(conv_dir.glob(".record.*.tmp"))
    on_disk = json.loads((conv_dir / "record.json").read_text(encoding="utf-8"))
    assert on_disk["id"] == rec.id

    monkeypatch.setattr(os, "replace", original_replace)
    got = asyncio.run(
        FileConversationStore(dir=tmp_path).get(part(scope="alice"), rec.id)
    )
    assert got is not None
    assert got.id == rec.id


@pytest.mark.anyio
@pytest.mark.parametrize("make_v2", [True, False])
async def test_leftover_temp_file_is_not_counted_in_size_bytes(
    tmp_path: Path, make_v2: bool
):
    store = FileConversationStore(dir=tmp_path)
    if make_v2:
        rec = new_conversation_record_v2(title="size", client_info={})
    else:
        rec = new_conversation_record(title="size")
        rec.append_linear([{"role": "user", "content": "hi"}])
    await store.put(part(scope="alice"), rec)
    conv_dir = (
        tmp_path / sanitize_scope("chat") / sanitize_scope("alice") / rec.id
    )
    expected = sum(f.stat().st_size for f in conv_dir.iterdir() if f.is_file())

    # A crash mid-put leaves a uniquely named temp file behind.
    (conv_dir / ".record.deadbeef.json.tmp").write_bytes(b"x" * 4096)

    cold = await FileConversationStore(dir=tmp_path).list(part(scope="alice"))
    assert [m.size_bytes for m in cold] == [expected]

    # Warm-cache path: a put after list() recomputes size from the directory.
    await store.list(part(scope="alice"))
    await store.put(part(scope="alice"), rec)
    warm = await store.list(part(scope="alice"))
    assert warm[0].size_bytes == sum(
        f.stat().st_size
        for f in conv_dir.iterdir()
        if f.is_file() and not f.name.endswith(".tmp")
    )


@pytest.mark.anyio
async def test_v2_overwrites_a_v1_record(tmp_path: Path):
    """Lazy conversion write half (plan section 7.5, mechanism D4).

    A v2 record overwrites the v1 record it upgraded from on read: the
    record becomes v2 on disk, and the v1 append-only side files -- dead
    under a v2 record -- are removed so the directory holds exactly the v2
    record.
    """
    store = FileConversationStore(dir=tmp_path)
    v1 = new_conversation_record(title="v1")
    v1.append_linear([{"role": "user", "content": "hi"}])
    await store.put(part(scope="alice"), v1)
    conv_dir = _conv_dir(tmp_path, v1)
    assert (conv_dir / "turns.jsonl").is_file()

    upgraded = import_v1_record(
        cast(ConversationRecordV1, await store.get(part(scope="alice"), v1.id))
    )
    await store.put(part(scope="alice"), upgraded)

    reloaded = await FileConversationStore(tmp_path).get(
        part(scope="alice"), v1.id
    )
    assert isinstance(reloaded, ConversationRecordV2)
    assert reloaded.id == v1.id
    raw = json.loads((conv_dir / "record.json").read_text(encoding="utf-8"))
    assert raw["schema_version"] == 2
    assert not (conv_dir / "turns.jsonl").exists()
    assert not (conv_dir / "ui.jsonl").exists()


@pytest.mark.anyio
async def test_v1_cannot_overwrite_a_v2_record(store: FileConversationStore):
    """Only the v1-to-v2 direction is allowed; downgrades stay refused."""
    v2 = new_conversation_record_v2(title="v2", client_info={"kind": "test"})
    await store.put(part(scope="alice"), v2)
    v1 = new_conversation_record(title="v1")
    v1.id = v2.id

    with pytest.raises(ValueError, match="different schema version"):
        await store.put(part(scope="alice"), v1)


@pytest.mark.anyio
async def test_file_store_rejects_a_v1_model_labeled_as_v2(
    store: FileConversationStore,
):
    record = new_conversation_record(title="v1")
    cast(Any, record).schema_version = 2

    with pytest.raises(ValueError, match="model does not match"):
        await store.put(part(scope="alice"), record)


@pytest.mark.anyio
async def test_memory_store_allows_v2_to_overwrite_a_v1_record():
    store = InMemoryConversationStore()
    v1 = new_conversation_record(title="v1")
    await store.put(part(scope="alice"), v1)
    v2 = new_conversation_record_v2(title="v2", client_info={"kind": "test"})
    v2.id = v1.id

    await store.put(part(scope="alice"), v2)

    assert await store.get(part(scope="alice"), v1.id) is v2


@pytest.mark.anyio
async def test_memory_store_refuses_v1_overwriting_a_v2_record():
    store = InMemoryConversationStore()
    v2 = new_conversation_record_v2(title="v2", client_info={"kind": "test"})
    await store.put(part(scope="alice"), v2)
    v1 = new_conversation_record(title="v1")
    v1.id = v2.id

    with pytest.raises(ValueError, match="different schema version"):
        await store.put(part(scope="alice"), v1)

    assert await store.get(part(scope="alice"), v2.id) is v2


@pytest.mark.anyio
async def test_memory_store_allows_same_schema_record_subclass_overwrite():
    store = InMemoryConversationStore()
    record = new_conversation_record_v2(
        title="v2", client_info={"kind": "test"}
    )
    await store.put(part(scope="alice"), record)
    replacement = _ConversationRecordV2Subclass.model_validate(
        record.model_dump()
    )

    await store.put(part(scope="alice"), replacement)

    assert await store.get(part(scope="alice"), record.id) is replacement


@pytest.mark.anyio
async def test_memory_store_rejects_a_mutated_resident_v1_record():
    store = InMemoryConversationStore()
    v1 = new_conversation_record(title="v1")
    await store.put(part(scope="alice"), v1)
    cast(Any, v1).schema_version = 2
    v2 = new_conversation_record_v2(title="v2", client_info={"kind": "test"})
    v2.id = v1.id

    with pytest.raises(ValueError, match="model does not match"):
        await store.put(part(scope="alice"), v2)


@pytest.mark.anyio
@pytest.mark.parametrize("backend", ["file", "memory"])
async def test_stores_reject_records_built_with_a_mismatched_schema_version(
    backend: str, tmp_path: Path
):
    """A v1-flagged model never reaches the v2 write path, and vice versa.

    The ``Literal`` schema_version fields stop mismatches at validation
    time, but ``model_construct()`` and ``model_copy(update=...)`` skip
    validation -- ``_check_record_for_store`` exists for exactly these
    tampered shapes (issue 8ec9 finding a): a record whose model and
    schema version disagree is rejected before any write in both stores.
    """
    store = (
        FileConversationStore(dir=tmp_path)
        if backend == "file"
        else InMemoryConversationStore()
    )
    v2 = new_conversation_record_v2(title="v2", client_info={"kind": "test"})
    v1 = new_conversation_record(title="v1")

    chimera_attempts = [
        # A v2 model flagged v1 -- a v1-flagged record in v2's
        # single-document layout.
        ConversationRecordV2.model_construct(
            **{**v2.__dict__, "schema_version": 1}
        ),
        v2.model_copy(update={"schema_version": 1}),
        # A v1 model flagged v2 -- a v2-flagged record in v1's split
        # layout.
        ConversationRecordV1.model_construct(
            **{**v1.__dict__, "schema_version": 2}
        ),
        v1.model_copy(update={"schema_version": 2}),
    ]

    for chimera in chimera_attempts:
        with pytest.raises(ValueError, match="model does not match"):
            await store.put(part(scope="alice"), chimera)

    # No chimera was persisted by either backend: the partition stays
    # empty (a raise-after-mutate regression would fail this).
    assert await store.list(part(scope="alice")) == []


@pytest.mark.anyio
async def test_failed_v2_overwrite_of_v1_leaves_the_v1_record_intact(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    """Lazy-conversion cleanup is consumed only after the write succeeds.

    Mechanism D4: a failed record.json replacement during a v2-over-v1
    overwrite must leave the v1 record whole -- record.json, both
    append-only side files, and the v1 write state a retry needs -- while
    a successful overwrite removes the dead side files and drops the v1
    write state. The removals happen strictly after the atomic replace,
    never before it.
    """
    store = FileConversationStore(dir=tmp_path)
    v1 = new_conversation_record(title="v1")
    v1.append_linear([{"role": "user", "content": "hi"}])
    await store.put(part(scope="alice"), v1)
    conv_dir = _conv_dir(tmp_path, v1)
    before = _file_snapshot(conv_dir)
    ws_key = (part(scope="alice"), v1.id)
    assert ws_key in store._write_state

    upgraded = import_v1_record(
        cast(ConversationRecordV1, await store.get(part(scope="alice"), v1.id))
    )
    monkeypatch.setattr(
        os,
        "replace",
        lambda *args: (_ for _ in ()).throw(
            OSError("injected replace failure")
        ),
    )
    with pytest.raises(OSError, match="injected replace failure"):
        await store.put(part(scope="alice"), upgraded)
    monkeypatch.undo()

    assert _file_snapshot(conv_dir) == before
    assert not list(conv_dir.glob(".record.*.tmp"))
    assert ws_key in store._write_state

    await store.put(part(scope="alice"), upgraded)

    raw = json.loads((conv_dir / "record.json").read_text(encoding="utf-8"))
    assert raw["schema_version"] == 2
    assert not (conv_dir / "turns.jsonl").exists()
    assert not (conv_dir / "ui.jsonl").exists()
    assert ws_key not in store._write_state


@pytest.mark.anyio
async def test_file_store_round_trips_dict_tool_result_display(
    store: FileConversationStore,
):
    chatlas = pytest.importorskip("chatlas")

    result = chatlas.ContentToolResult(
        value="done",
        extra={
            "display": {
                "html": tags.div(
                    "Widget output",
                    HTMLDependency("my-dep", "1.0", source={"subdir": "."}),
                ),
            }
        },
    )
    client = chatlas.ChatOpenAI(api_key="fake")
    client.set_turns([chatlas.Turn(role="user", contents=[result])])
    adapter = as_turns_adapter(client)

    rec = new_conversation_record(title="Widget")
    # The record model persists turns as plain dicts; TurnDicts are dicts
    # at runtime.
    rec.append_linear(cast(list[dict[str, Any]], adapter.get_turns_json()))

    await store.put(part(), rec)
    restored = await store.get(part(), rec.id)

    assert restored is not None
    assert isinstance(restored, ConversationRecordV1)
    adapter.set_turns_json(restored.path_turns())
    restored_turn = cast(dict[str, Any], adapter.get_turns_json()[0])
    display = restored_turn["contents"][0]["extra"]["display"]
    assert display["html"]["html"] == "<div>Widget output</div>"
    assert display["html"]["dependencies"][0]["name"] == "my-dep"


@pytest.mark.anyio
async def test_put_get_round_trip_preserves_response_count(
    store: FileConversationStore,
):
    rec = new_conversation_record(title="t")
    rec.response_count = 2
    await store.put(part(scope="alice"), rec)
    got = await store.get(part(scope="alice"), rec.id)
    assert got is not None
    assert got.response_count == 2


@pytest.mark.anyio
async def test_get_defaults_response_count_when_missing_from_disk(
    store: FileConversationStore,
    tmp_path: Path,
):
    rec = new_conversation_record(title="t")
    await store.put(part(scope="alice"), rec)
    scope_dir = tmp_path / sanitize_scope("chat") / sanitize_scope("alice")
    record_file = scope_dir / rec.id / "record.json"
    data = json.loads(record_file.read_text())
    del data["response_count"]
    record_file.write_text(json.dumps(data))

    got = await store.get(part(scope="alice"), rec.id)
    assert got is not None
    assert got.response_count == 0


@pytest.mark.anyio
async def test_get_defaults_schema_version_when_missing_from_disk(
    store: FileConversationStore,
    tmp_path: Path,
):
    rec = new_conversation_record(title="t")
    await store.put(part(scope="alice"), rec)
    scope_dir = tmp_path / sanitize_scope("chat") / sanitize_scope("alice")
    record_file = scope_dir / rec.id / "record.json"
    data = json.loads(record_file.read_text())
    del data["schema_version"]
    record_file.write_text(json.dumps(data))

    got = await store.get(part(scope="alice"), rec.id)
    assert got is not None
    assert got.schema_version == 1


@pytest.mark.anyio
async def test_put_creates_directory_with_three_files(
    store: FileConversationStore,
    tmp_path: Path,
):
    rec = new_conversation_record(title="t")
    rec.append_linear([{"role": "user", "content": "hi"}])
    await store.put(part(scope="alice"), rec)
    scope_dir = tmp_path / sanitize_scope("chat") / sanitize_scope("alice")
    conv_dir = scope_dir / rec.id
    assert conv_dir.is_dir()
    assert (conv_dir / "record.json").is_file()
    assert (conv_dir / "turns.jsonl").is_file()
    assert (conv_dir / "ui.jsonl").is_file()


@pytest.mark.anyio
async def test_turns_jsonl_is_append_only(
    store: FileConversationStore,
    tmp_path: Path,
):
    rec = new_conversation_record(title="t")
    rec.append_linear([{"role": "user", "content": "q1"}])
    rec.append_linear([{"role": "assistant", "content": "a1"}])
    await store.put(part(scope="alice"), rec)

    scope_dir = tmp_path / sanitize_scope("chat") / sanitize_scope("alice")
    turns_file = scope_dir / rec.id / "turns.jsonl"
    lines_after_first = turns_file.read_text().strip().splitlines()
    assert len(lines_after_first) == 2

    rec.append_linear([{"role": "user", "content": "q2"}])
    rec.append_linear([{"role": "assistant", "content": "a2"}])
    await store.put(part(scope="alice"), rec)

    lines_after_second = turns_file.read_text().strip().splitlines()
    assert len(lines_after_second) == 4
    # First two lines must be identical (append-only)
    assert lines_after_second[:2] == lines_after_first


@pytest.mark.anyio
async def test_ui_jsonl_is_append_only(
    store: FileConversationStore,
    tmp_path: Path,
):
    rec = new_conversation_record(title="t")
    rec.append_linear(
        [{"role": "user", "content": "q1"}],
        ui=[{"role": "user", "segments": []}],
    )
    await store.put(part(scope="alice"), rec)

    scope_dir = tmp_path / sanitize_scope("chat") / sanitize_scope("alice")
    ui_file = scope_dir / rec.id / "ui.jsonl"
    lines_after_first = ui_file.read_text().strip().splitlines()
    assert len(lines_after_first) == 1

    rec.append_linear(
        [{"role": "assistant", "content": "a1"}],
        ui=[{"role": "assistant", "segments": []}],
    )
    await store.put(part(scope="alice"), rec)

    lines_after_second = ui_file.read_text().strip().splitlines()
    assert len(lines_after_second) == 2
    assert lines_after_second[0] == lines_after_first[0]


@pytest.mark.anyio
async def test_cold_start_recovery(
    tmp_path: Path,
):
    store1 = FileConversationStore(dir=tmp_path)
    rec = new_conversation_record(title="t")
    rec.append_linear([{"role": "user", "content": "q1"}])
    rec.append_linear([{"role": "assistant", "content": "a1"}])
    await store1.put(part(scope="alice"), rec)

    # Fresh store instance (cold start) reads existing files
    store2 = FileConversationStore(dir=tmp_path)
    rec.append_linear([{"role": "user", "content": "q2"}])
    rec.append_linear([{"role": "assistant", "content": "a2"}])
    await store2.put(part(scope="alice"), rec)

    # Verify only new turns were appended
    scope_dir = tmp_path / sanitize_scope("chat") / sanitize_scope("alice")
    turns_file = scope_dir / rec.id / "turns.jsonl"
    lines = turns_file.read_text().strip().splitlines()
    assert len(lines) == 4
    seqs = [json.loads(line)["seq"] for line in lines]
    assert seqs == [0, 1, 2, 3]


@pytest.mark.anyio
async def test_missing_ui_jsonl_returns_nodes_with_none_ui(
    tmp_path: Path,
):
    store = FileConversationStore(dir=tmp_path)
    rec = new_conversation_record(title="t")
    rec.append_linear(
        [{"role": "user", "content": "hi"}],
        ui=[{"role": "user", "segments": []}],
    )
    await store.put(part(scope="alice"), rec)

    # Delete ui.jsonl
    scope_dir = tmp_path / sanitize_scope("chat") / sanitize_scope("alice")
    (scope_dir / rec.id / "ui.jsonl").unlink()

    got = await store.get(part(scope="alice"), rec.id)
    assert got is not None
    assert isinstance(got, ConversationRecordV1)
    for node in got.nodes.values():
        assert node.ui is None


@pytest.mark.anyio
async def test_node_with_no_ui_has_no_entry_in_ui_jsonl(
    store: FileConversationStore,
    tmp_path: Path,
):
    rec = new_conversation_record(title="t")
    rec.append_linear([{"role": "user", "content": "q1"}])  # no ui
    await store.put(part(scope="alice"), rec)

    scope_dir = tmp_path / sanitize_scope("chat") / sanitize_scope("alice")
    ui_file = scope_dir / rec.id / "ui.jsonl"
    content = ui_file.read_text().strip()
    assert content == ""


@pytest.mark.anyio
async def test_ui_growth_across_saves_is_repersisted(
    store: FileConversationStore,
    tmp_path: Path,
):
    # A node's `ui` can grow across saves (a streamed reply arriving after
    # a synchronous side-channel append attaches to an already-persisted
    # node). The store must re-persist the node's full UI when it grows,
    # not just the first time it sees the node.
    rec = new_conversation_record(title="t")
    msg1 = {
        "role": "assistant",
        "segments": [{"content": "hello", "content_type": "markdown"}],
    }
    nid = rec.append_linear(
        [{"role": "assistant", "content": "hello"}], ui=[msg1]
    )
    await store.put(part(), rec)

    msg2 = {
        "role": "assistant",
        "segments": [{"content": "world", "content_type": "markdown"}],
    }
    rec.nodes[nid].ui = [msg1, msg2]
    await store.put(part(), rec)

    got = await store.get(part(), rec.id)
    assert got is not None
    assert isinstance(got, ConversationRecordV1)
    assert got.nodes[nid].ui == [msg1, msg2]

    # Fresh store instance forces a re-read from disk, proving the growth
    # was actually persisted (not just reflected via in-memory write-state).
    store2 = FileConversationStore(dir=tmp_path)
    got2 = await store2.get(part(), rec.id)
    assert got2 is not None
    assert isinstance(got2, ConversationRecordV1)
    assert got2.nodes[nid].ui == [msg1, msg2]


@pytest.mark.anyio
async def test_store_fixture_matrix_doubles_round_trip(
    store: FileConversationStore,
):
    rec = new_conversation_record(title="doubles")
    value = STORE_MATRIX["doubles_round_trip"]["value"]
    rec.values = {"pi": value}

    await store.put(part(), rec)

    got = await store.get(part(), rec.id)
    assert isinstance(got, ConversationRecordV1)
    assert got.values["pi"] == value


@pytest.mark.anyio
async def test_store_fixture_matrix_unreplayable_turn_value_persists(
    store: FileConversationStore,
    tmp_path: Path,
):
    value = STORE_MATRIX["unreplayable_turn_value"]["value"]
    rec = new_conversation_record(title="opaque turn")
    rec.append_linear([{"role": "assistant", "value": value}])

    await store.put(part(), rec)

    got = await FileConversationStore(dir=tmp_path).get(part(), rec.id)
    assert got is not None
    assert isinstance(got, ConversationRecordV1)
    assert got.path_turns() == [{"role": "assistant", "value": value}]


@pytest.mark.anyio
async def test_store_fixture_matrix_malformed_jsonl_line_warns(
    store: FileConversationStore,
    tmp_path: Path,
    caplog: pytest.LogCaptureFixture,
):
    rec = new_conversation_record(title="malformed")
    rec.append_linear([{"role": "user", "content": "preserved"}])
    await store.put(part(), rec)
    turns_file = _conv_dir(tmp_path, rec) / "turns.jsonl"
    turns_file.write_text(
        turns_file.read_text(encoding="utf-8")
        + STORE_MATRIX["malformed_jsonl_line"]["line"]
        + "\n",
        encoding="utf-8",
    )

    with caplog.at_level(logging.WARNING):
        got = await store.get(part(), rec.id)

    assert got is not None
    assert isinstance(got, ConversationRecordV1)
    assert got.path_turns() == [{"role": "user", "content": "preserved"}]
    assert f"{turns_file}:2" in caplog.text


@pytest.mark.anyio
async def test_store_fixture_matrix_grown_content_same_count_is_repersisted(
    store: FileConversationStore,
    tmp_path: Path,
):
    case = STORE_MATRIX["grown_content_same_count"]
    rec = new_conversation_record(title="same count")
    nid = rec.append_linear(
        [{"role": "assistant", "content": case["initial"]}],
        ui=[
            {
                "role": "assistant",
                "segments": [
                    {"content": case["initial"], "content_type": "markdown"}
                ],
            }
        ],
    )
    await store.put(part(), rec)

    rec.nodes[nid].ui = [
        {
            "role": "assistant",
            "segments": [
                {"content": case["updated"], "content_type": "markdown"}
            ],
        }
    ]
    await store.put(part(), rec)

    got = await FileConversationStore(dir=tmp_path).get(part(), rec.id)
    assert got is not None
    assert isinstance(got, ConversationRecordV1)
    assert got.nodes[nid].ui == rec.nodes[nid].ui


@pytest.mark.anyio
@pytest.mark.parametrize("failure_step", ["serialize", "append", "rename"])
async def test_put_failure_leaves_files_unchanged(
    store: FileConversationStore,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    failure_step: str,
):
    rec = new_conversation_record(title="rollback")
    rec.append_linear(
        [{"role": "user", "content": "first"}],
        ui=[{"role": "user", "segments": []}],
    )
    await store.put(part(), rec)
    conv_dir = _conv_dir(tmp_path, rec)
    before = _file_snapshot(conv_dir)

    rec.append_linear(
        [{"role": "assistant", "content": "second"}],
        ui=[{"role": "assistant", "segments": []}],
    )

    with monkeypatch.context() as patch:
        if failure_step == "serialize":
            patch.setattr(
                "shinychat._history_store.json.dumps",
                lambda *args, **kwargs: (_ for _ in ()).throw(
                    TypeError("injected serialization failure")
                ),
            )
        elif failure_step == "append":
            original_append = history_store_module._append_jsonl
            call_count = 0

            def fail_after_append(path: Path, lines: list[str]) -> None:
                nonlocal call_count
                call_count += 1
                original_append(path, lines)
                if call_count == 2:
                    raise OSError("injected append failure")

            patch.setattr(
                history_store_module, "_append_jsonl", fail_after_append
            )
        else:
            patch.setattr(
                "shinychat._history_store.os.replace",
                lambda *args, **kwargs: (_ for _ in ()).throw(
                    OSError("injected rename failure")
                ),
            )

        with pytest.raises((TypeError, OSError)):
            await store.put(part(), rec)

    assert _file_snapshot(conv_dir) == before

    await FileConversationStore(dir=tmp_path).put(part(), rec)
    got = await FileConversationStore(dir=tmp_path).get(part(), rec.id)
    assert got is not None
    assert len(got.nodes) == 2


@pytest.mark.anyio
async def test_failed_rollback_still_removes_the_temp_record_file(
    store: FileConversationStore,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
):
    """A journal that can't be rolled back must not strand the temp file."""
    rec = new_conversation_record(title="rollback failure")
    rec.append_linear(
        [{"role": "user", "content": "first"}],
        ui=[{"role": "user", "segments": []}],
    )
    await store.put(part(), rec)
    conv_dir = _conv_dir(tmp_path, rec)

    rec.append_linear(
        [{"role": "assistant", "content": "second"}],
        ui=[{"role": "assistant", "segments": []}],
    )

    def fail_append(path: Path, lines: list[str]) -> None:
        raise OSError("injected append failure")

    def fail_rollback(path: Path, *, existed: bool, size: int) -> None:
        raise OSError("injected rollback failure")

    monkeypatch.setattr(history_store_module, "_append_jsonl", fail_append)
    monkeypatch.setattr(history_store_module, "_rollback_jsonl", fail_rollback)

    with pytest.raises(OSError, match="rollback failure"):
        await store.put(part(), rec)

    assert not list(conv_dir.glob(".record.*.tmp"))


@pytest.mark.anyio
@pytest.mark.parametrize("make_v2", [True, False])
async def test_save_removes_abandoned_temp_files_but_not_fresh_ones(
    tmp_path: Path, make_v2: bool
):
    """A crash can strand a temp record; a later save reclaims it."""
    store = FileConversationStore(dir=tmp_path)
    if make_v2:
        rec = new_conversation_record_v2(title="stale tmp", client_info={})
    else:
        rec = new_conversation_record(title="stale tmp")
        rec.append_linear([{"role": "user", "content": "hi"}])
    await store.put(part(scope="alice"), rec)
    conv_dir = (
        tmp_path / sanitize_scope("chat") / sanitize_scope("alice") / rec.id
    )

    stale = conv_dir / ".record.abandoned.json.tmp"
    fresh = conv_dir / ".record.inflight.json.tmp"
    stale.write_text("{}", encoding="utf-8")
    fresh.write_text("{}", encoding="utf-8")
    two_hours_ago = time.time() - 2 * 3600
    os.utime(stale, (two_hours_ago, two_hours_ago))

    await store.put(part(scope="alice"), rec)

    assert not stale.exists()
    assert fresh.exists()
    assert (conv_dir / "record.json").exists()


@pytest.mark.anyio
async def test_get_missing_returns_none(store: FileConversationStore):
    assert await store.get(part(scope="alice"), "c_nope") is None


@pytest.mark.anyio
async def test_list_returns_metadata_newest_first(store: FileConversationStore):
    a = new_conversation_record(title="older")
    b = new_conversation_record(title="newer")
    await store.put(part(scope="alice"), a)
    # Force b.created_at to be strictly after a.created_at since
    # utcnow() has second resolution and both may share the same timestamp.
    b.created_at = b.created_at + timedelta(seconds=1)
    await store.put(part(scope="alice"), b)
    metas = await store.list(part(scope="alice"))
    assert [m.title for m in metas] == ["newer", "older"]


@pytest.mark.anyio
async def test_list_order_stable_after_update(store: FileConversationStore):
    a = new_conversation_record(title="older")
    b = new_conversation_record(title="newer")
    b.created_at = b.created_at + timedelta(seconds=1)
    await store.put(part(scope="alice"), a)
    await store.put(part(scope="alice"), b)
    a.updated_at = a.updated_at + timedelta(seconds=10)
    await store.put(part(scope="alice"), a)
    metas = await store.list(part(scope="alice"))
    assert [m.title for m in metas] == ["newer", "older"]


@pytest.mark.anyio
async def test_v2_list_order_stable_after_warm_cache_update(
    store: FileConversationStore,
):
    """v2 writes keep list()'s created_at-newest-first contract (#372).

    ``_put_v2`` once re-sorted the warm meta cache by ``updated_at``, so a
    freshly-saved old conversation jumped the queue while a cold ``list()``
    still read ``created_at`` order — two different orderings for one
    store. ``list()``'s documented contract (newest-first by
    ``created_at``) wins on every cache/write path.
    """
    a = new_conversation_record_v2(title="older", client_info={})
    b = new_conversation_record_v2(title="newer", client_info={})
    b.created_at = b.created_at + timedelta(seconds=1)
    await store.put(part(scope="alice"), a)
    await store.put(part(scope="alice"), b)
    await store.list(part(scope="alice"))  # warm the meta cache
    # Re-save the older conversation with a much newer updated_at.
    a.updated_at = a.updated_at + timedelta(seconds=10)
    await store.put(part(scope="alice"), a)
    metas = await store.list(part(scope="alice"))
    assert [m.title for m in metas] == ["newer", "older"]


@pytest.mark.anyio
async def test_memory_v2_list_order_stable_after_warm_cache_update(
    mem_store: InMemoryConversationStore,
):
    """InMemoryConversationStore keeps the same contract on v2 writes."""
    a = new_conversation_record_v2(title="older", client_info={})
    b = new_conversation_record_v2(title="newer", client_info={})
    b.created_at = b.created_at + timedelta(seconds=1)
    await mem_store.put(part(scope="alice"), a)
    await mem_store.put(part(scope="alice"), b)
    await mem_store.list(part(scope="alice"))  # warm the meta cache
    a.updated_at = a.updated_at + timedelta(seconds=10)
    await mem_store.put(part(scope="alice"), a)
    metas = await mem_store.list(part(scope="alice"))
    assert [m.title for m in metas] == ["newer", "older"]


@pytest.mark.anyio
async def test_scopes_are_isolated(store: FileConversationStore):
    rec = new_conversation_record(title="private")
    await store.put(part(scope="alice"), rec)
    assert await store.list(part(scope="bob")) == []
    assert await store.get(part(scope="bob"), rec.id) is None


@pytest.mark.anyio
async def test_file_store_partitions_by_chat_id_on_disk(tmp_path: Path):
    store = FileConversationStore(dir=tmp_path)
    chat_a = ConversationPartition(chat_id="chat-a", scope="browser-1")
    chat_b = ConversationPartition(chat_id="chat-b", scope="browser-1")
    rec = new_conversation_record(title="private to chat a")

    await store.put(chat_a, rec)

    assert await store.get(chat_a, rec.id) is not None
    assert await store.get(chat_b, rec.id) is None
    assert await store.list(chat_b) == []
    assert len(list(tmp_path.iterdir())) == 1


@pytest.mark.anyio
async def test_file_store_write_state_keys_partition_without_delimiter_collision(
    tmp_path: Path,
):
    store = FileConversationStore(dir=tmp_path)
    partition_a = ConversationPartition(chat_id="a:b", scope="c")
    partition_b = ConversationPartition(chat_id="a", scope="b:c")
    conv_id = "c_collision"

    rec_a = new_conversation_record(title="a")
    rec_a.id = conv_id
    rec_a.append_linear([{"role": "user", "content": "from a"}])
    rec_b = new_conversation_record(title="b")
    rec_b.id = conv_id
    rec_b.append_linear([{"role": "user", "content": "from b"}])

    await store.put(partition_a, rec_a)
    await store.put(partition_b, rec_b)

    got_a = await store.get(partition_a, conv_id)
    got_b = await store.get(partition_b, conv_id)

    assert got_a is not None
    assert isinstance(got_a, ConversationRecordV1)
    assert got_b is not None
    assert isinstance(got_b, ConversationRecordV1)
    assert got_a.path_turns() == [{"role": "user", "content": "from a"}]
    assert got_b.path_turns() == [{"role": "user", "content": "from b"}]


@pytest.mark.anyio
async def test_delete(store: FileConversationStore):
    rec = new_conversation_record(title="t")
    await store.put(part(scope="alice"), rec)
    await store.delete(part(scope="alice"), rec.id)
    assert await store.list(part(scope="alice")) == []
    # deleting again is a no-op, not an error
    await store.delete(part(scope="alice"), rec.id)


@pytest.mark.anyio
async def test_default_search_is_substring_over_titles(
    store: FileConversationStore,
):
    a = new_conversation_record(title="Q1 churn analysis")
    b = new_conversation_record(title="Penguin bills")
    await store.put(part(scope="alice"), a)
    await store.put(part(scope="alice"), b)
    hits = await store.search(part(scope="alice"), "CHURN")
    assert [m.id for m in hits] == [a.id]


def test_sanitize_scope_is_filesystem_safe_and_stable():
    s1 = sanitize_scope("alice@example.com/../etc")
    assert "/" not in s1 and ".." not in s1
    assert s1 == sanitize_scope("alice@example.com/../etc")
    assert sanitize_scope("alice") != sanitize_scope("bob")


def test_safe_conv_path_rejects_traversal(tmp_path: Path):
    with pytest.raises(ValueError, match="Invalid conversation id"):
        safe_conv_path(tmp_path, "../escape")


def test_safe_conv_path_rejects_slash(tmp_path: Path):
    with pytest.raises(ValueError, match="Invalid conversation id"):
        safe_conv_path(tmp_path, "foo/bar")


def test_safe_conv_path_accepts_valid_id(tmp_path: Path):
    result = safe_conv_path(tmp_path, "c_abc123-XYZ_456")
    assert result == tmp_path / "c_abc123-XYZ_456"


@pytest.mark.anyio
async def test_get_with_traversal_id_raises(store: FileConversationStore):
    with pytest.raises(ValueError, match="Invalid conversation id"):
        await store.get(part(scope="alice"), "../escape")


@pytest.mark.anyio
async def test_delete_with_traversal_id_raises(store: FileConversationStore):
    with pytest.raises(ValueError, match="Invalid conversation id"):
        await store.delete(part(scope="alice"), "../escape")


# ---------------------------------------------------------------------------
# FileConversationStore — meta cache
# ---------------------------------------------------------------------------


@pytest.mark.anyio
async def test_list_returns_from_cache_without_disk_read(
    store: FileConversationStore, tmp_path: Path
):
    rec = new_conversation_record(title="cached")
    await store.put(part(scope="alice"), rec)
    await store.list(part(scope="alice"))  # warms cache

    # Delete the conversation directory underneath — cache should still serve
    scope_dir = tmp_path / sanitize_scope("chat") / sanitize_scope("alice")
    for d in scope_dir.iterdir():
        if d.is_dir():
            shutil.rmtree(d)

    metas = await store.list(part(scope="alice"))
    assert len(metas) == 1
    assert metas[0].id == rec.id


@pytest.mark.anyio
async def test_get_missing_after_cached_list_invalidates_cache(
    store: FileConversationStore, tmp_path: Path
):
    rec = new_conversation_record(title="t")
    await store.put(part(scope="alice"), rec)
    await store.list(part(scope="alice"))  # warms cache

    # Simulate another worker deleting the conversation directly on disk
    scope_dir = tmp_path / sanitize_scope("chat") / sanitize_scope("alice")
    for d in scope_dir.iterdir():
        if d.is_dir():
            shutil.rmtree(d)

    got = await store.get(part(scope="alice"), rec.id)
    assert got is None

    metas = await store.list(part(scope="alice"))
    assert metas == []


@pytest.mark.anyio
async def test_put_updates_warm_cache(store: FileConversationStore):
    a = new_conversation_record(title="first")
    await store.put(part(scope="alice"), a)
    await store.list(part(scope="alice"))  # warm

    b = new_conversation_record(title="second")
    await store.put(part(scope="alice"), b)

    metas = await store.list(part(scope="alice"))
    assert {meta.id for meta in metas} == {a.id, b.id}


@pytest.mark.anyio
async def test_delete_updates_warm_cache(store: FileConversationStore):
    rec = new_conversation_record(title="t")
    await store.put(part(scope="alice"), rec)
    await store.list(part(scope="alice"))  # warm
    await store.delete(part(scope="alice"), rec.id)

    assert await store.list(part(scope="alice")) == []


@pytest.mark.anyio
async def test_list_returns_independent_copy(store: FileConversationStore):
    rec = new_conversation_record(title="t")
    await store.put(part(scope="alice"), rec)
    result = await store.list(part(scope="alice"))
    result.clear()
    assert [meta.id for meta in await store.list(part(scope="alice"))] == [
        rec.id
    ]


# ---------------------------------------------------------------------------
# schema_version rejection (issue #312)
# ---------------------------------------------------------------------------


def _corrupt_schema_version_on_disk(
    tmp_path: Path, chat_id: str, scope: str, conv_id: str, version: int
) -> None:
    scope_dir = tmp_path / sanitize_scope(chat_id) / sanitize_scope(scope)
    record_file = scope_dir / conv_id / "record.json"
    data = json.loads(record_file.read_text())
    data["schema_version"] = version
    record_file.write_text(json.dumps(data))


@pytest.mark.anyio
async def test_get_raises_on_unsupported_schema_version_on_disk(
    store: FileConversationStore,
    tmp_path: Path,
):
    rec = new_conversation_record(title="t")
    await store.put(part(scope="alice"), rec)
    _corrupt_schema_version_on_disk(
        tmp_path, "chat", "alice", rec.id, MAX_SCHEMA_VERSION + 1
    )

    with pytest.raises(UnsupportedSchemaVersionError):
        await store.get(part(scope="alice"), rec.id)


@pytest.mark.anyio
async def test_list_skips_unsupported_schema_version_on_disk(
    store: FileConversationStore,
    tmp_path: Path,
    caplog: pytest.LogCaptureFixture,
):
    good = new_conversation_record(title="good")
    bad = new_conversation_record(title="bad")
    await store.put(part(scope="alice"), good)
    await store.put(part(scope="alice"), bad)
    _corrupt_schema_version_on_disk(
        tmp_path, "chat", "alice", bad.id, MAX_SCHEMA_VERSION + 1
    )

    with caplog.at_level(logging.WARNING):
        metas = await store.list(part(scope="alice"))

    assert [m.id for m in metas] == [good.id]
    assert "Unreadable conversation" in caplog.text


@pytest.mark.anyio
async def test_list_skips_record_with_unsupported_schema_version_before_decoding(
    store: FileConversationStore,
    tmp_path: Path,
    caplog: pytest.LogCaptureFixture,
):
    rec = new_conversation_record(title="future")
    await store.put(part(scope="alice"), rec)
    scope_dir = tmp_path / sanitize_scope("chat") / sanitize_scope("alice")
    record_file = scope_dir / rec.id / "record.json"
    data = json.loads(record_file.read_text())
    data["schema_version"] = MAX_SCHEMA_VERSION + 1
    data["nodes"] = []
    record_file.write_text(json.dumps(data))

    with caplog.at_level(logging.WARNING):
        metas = await store.list(part(scope="alice"))

    assert metas == []
    assert "Unreadable conversation" in caplog.text


@pytest.mark.anyio
async def test_put_rejects_unsupported_schema_version_into_empty_store(
    store: FileConversationStore,
    tmp_path: Path,
):
    rec = new_conversation_record(title="t")
    cast(Any, rec).schema_version = MAX_SCHEMA_VERSION + 1

    with pytest.raises(UnsupportedSchemaVersionError):
        await store.put(part(scope="alice"), rec)

    scope_dir = tmp_path / sanitize_scope("chat") / sanitize_scope("alice")
    assert not (scope_dir / rec.id).exists()


@pytest.mark.anyio
async def test_put_rejects_valid_record_over_unsupported_on_disk_record(
    store: FileConversationStore,
    tmp_path: Path,
):
    rec = new_conversation_record(title="t")
    rec.append_linear(
        [{"role": "user", "content": "hi"}],
        ui=[{"role": "user", "segments": []}],
    )
    await store.put(part(scope="alice"), rec)
    _corrupt_schema_version_on_disk(
        tmp_path, "chat", "alice", rec.id, MAX_SCHEMA_VERSION + 1
    )

    scope_dir = tmp_path / sanitize_scope("chat") / sanitize_scope("alice")
    conv_dir = scope_dir / rec.id
    before = {f.name: f.read_bytes() for f in conv_dir.iterdir() if f.is_file()}

    rec.append_linear([{"role": "assistant", "content": "hello"}])
    with pytest.raises(UnsupportedSchemaVersionError):
        await store.put(part(scope="alice"), rec)

    after = {f.name: f.read_bytes() for f in conv_dir.iterdir() if f.is_file()}
    assert after == before


@pytest.mark.anyio
async def test_memory_put_rejects_unsupported_schema_version(
    mem_store: InMemoryConversationStore,
):
    rec = new_conversation_record(title="t")
    cast(Any, rec).schema_version = MAX_SCHEMA_VERSION + 1

    with pytest.raises(UnsupportedSchemaVersionError):
        await mem_store.put(part(scope="alice"), rec)

    assert await mem_store.get(part(scope="alice"), rec.id) is None


# ---------------------------------------------------------------------------
# InMemoryConversationStore
# ---------------------------------------------------------------------------


@pytest.fixture
def mem_store() -> InMemoryConversationStore:
    return InMemoryConversationStore()


@pytest.mark.anyio
async def test_memory_put_get_round_trip(mem_store: InMemoryConversationStore):
    rec = new_conversation_record(title="penguins")
    rec.append_linear([{"role": "user", "content": "hi"}])
    await mem_store.put(part(scope="alice"), rec)
    got = await mem_store.get(part(scope="alice"), rec.id)
    assert got == rec


@pytest.mark.anyio
async def test_memory_get_missing_returns_none(
    mem_store: InMemoryConversationStore,
):
    assert await mem_store.get(part(scope="alice"), "c_nope") is None


@pytest.mark.anyio
async def test_memory_list_newest_first(mem_store: InMemoryConversationStore):
    a = new_conversation_record(title="older")
    b = new_conversation_record(title="newer")
    await mem_store.put(part(scope="alice"), a)
    b.created_at = b.created_at + timedelta(seconds=1)
    await mem_store.put(part(scope="alice"), b)
    metas = await mem_store.list(part(scope="alice"))
    assert [m.title for m in metas] == ["newer", "older"]


@pytest.mark.anyio
async def test_memory_list_order_stable_after_update(
    mem_store: InMemoryConversationStore,
):
    a = new_conversation_record(title="older")
    b = new_conversation_record(title="newer")
    b.created_at = b.created_at + timedelta(seconds=1)
    await mem_store.put(part(scope="alice"), a)
    await mem_store.put(part(scope="alice"), b)
    a.updated_at = a.updated_at + timedelta(seconds=10)
    await mem_store.put(part(scope="alice"), a)
    metas = await mem_store.list(part(scope="alice"))
    assert [m.title for m in metas] == ["newer", "older"]


@pytest.mark.anyio
async def test_memory_scopes_are_isolated(mem_store: InMemoryConversationStore):
    rec = new_conversation_record(title="private")
    await mem_store.put(part(scope="alice"), rec)
    assert await mem_store.list(part(scope="bob")) == []
    assert await mem_store.get(part(scope="bob"), rec.id) is None


@pytest.mark.anyio
async def test_memory_store_partitions_by_chat_id_with_same_scope():
    store = InMemoryConversationStore()
    chat_a = ConversationPartition(chat_id="chat-a", scope="browser-1")
    chat_b = ConversationPartition(chat_id="chat-b", scope="browser-1")
    rec = new_conversation_record(title="private to chat a")

    await store.put(chat_a, rec)

    assert await store.get(chat_a, rec.id) is rec
    assert await store.get(chat_b, rec.id) is None
    assert await store.list(chat_b) == []


@pytest.mark.anyio
async def test_memory_store_partitions_by_scope_with_same_chat_id():
    store = InMemoryConversationStore()
    alice = ConversationPartition(chat_id="chat", scope="alice")
    bob = ConversationPartition(chat_id="chat", scope="bob")
    rec = new_conversation_record(title="alice only")

    await store.put(alice, rec)

    assert await store.get(alice, rec.id) is rec
    assert await store.get(bob, rec.id) is None
    assert await store.list(bob) == []


@pytest.mark.anyio
async def test_memory_delete(mem_store: InMemoryConversationStore):
    rec = new_conversation_record(title="t")
    await mem_store.put(part(scope="alice"), rec)
    await mem_store.delete(part(scope="alice"), rec.id)
    assert await mem_store.list(part(scope="alice")) == []
    await mem_store.delete(part(scope="alice"), rec.id)  # no-op


@pytest.mark.anyio
async def test_memory_search(mem_store: InMemoryConversationStore):
    a = new_conversation_record(title="Q1 churn analysis")
    b = new_conversation_record(title="Penguin bills")
    await mem_store.put(part(scope="alice"), a)
    await mem_store.put(part(scope="alice"), b)
    hits = await mem_store.search(part(scope="alice"), "CHURN")
    assert [m.id for m in hits] == [a.id]


@pytest.mark.anyio
async def test_memory_put_updates_warm_cache(
    mem_store: InMemoryConversationStore,
):
    a = new_conversation_record(title="first")
    await mem_store.put(part(scope="alice"), a)
    await mem_store.list(part(scope="alice"))  # warm

    b = new_conversation_record(title="second")
    await mem_store.put(part(scope="alice"), b)

    metas = await mem_store.list(part(scope="alice"))
    assert {meta.id for meta in metas} == {a.id, b.id}


@pytest.mark.anyio
async def test_memory_delete_updates_warm_cache(
    mem_store: InMemoryConversationStore,
):
    rec = new_conversation_record(title="t")
    await mem_store.put(part(scope="alice"), rec)
    await mem_store.list(part(scope="alice"))  # warm
    await mem_store.delete(part(scope="alice"), rec.id)

    assert await mem_store.list(part(scope="alice")) == []


# ---------------------------------------------------------------------------
# resolve_store
# ---------------------------------------------------------------------------


def test_resolve_store_memory_returns_in_memory_store():
    assert isinstance(resolve_store("memory"), InMemoryConversationStore)


def test_resolve_store_memory_returns_fresh_store():
    store1 = resolve_store("memory")
    store2 = resolve_store("memory")
    assert isinstance(store1, InMemoryConversationStore)
    assert isinstance(store2, InMemoryConversationStore)
    assert store1 is not store2


def test_resolve_store_file_returns_file_store():
    assert isinstance(resolve_store("file"), FileConversationStore)


def test_resolve_store_auto_dev_mode_returns_in_memory(
    monkeypatch: pytest.MonkeyPatch,
):
    monkeypatch.setenv("SHINY_DEV_MODE", "1")
    assert isinstance(resolve_store("auto"), InMemoryConversationStore)


def test_resolve_store_auto_dev_mode_reuses_process_memory_store(
    monkeypatch: pytest.MonkeyPatch,
):
    monkeypatch.setenv("SHINY_DEV_MODE", "1")
    store1 = resolve_store("auto")
    store2 = resolve_store("auto")
    assert isinstance(store1, InMemoryConversationStore)
    assert store1 is store2


def test_resolve_store_auto_no_dev_mode_returns_file(
    monkeypatch: pytest.MonkeyPatch,
):
    monkeypatch.delenv("SHINY_DEV_MODE", raising=False)
    assert isinstance(resolve_store("auto"), FileConversationStore)


def test_resolve_store_passthrough_custom_store(
    mem_store: InMemoryConversationStore,
):
    assert resolve_store(mem_store) is mem_store


# ---------------------------------------------------------------------------
# total_size
# ---------------------------------------------------------------------------


@pytest.mark.anyio
async def test_file_store_total_size_zero_for_missing_scope(tmp_path: Path):
    store = FileConversationStore(dir=tmp_path)
    assert await store.total_size(part(scope="alice")) == 0


@pytest.mark.anyio
async def test_file_store_total_size_grows_with_put(tmp_path: Path):
    store = FileConversationStore(dir=tmp_path)
    rec = new_conversation_record(title="t")
    rec.append_linear([{"role": "user", "content": "hello world"}])
    await store.put(part(scope="alice"), rec)
    size1 = await store.total_size(part(scope="alice"))
    assert size1 > 0

    rec2 = new_conversation_record(title="t2")
    await store.put(part(scope="alice"), rec2)
    assert await store.total_size(part(scope="alice")) > size1


@pytest.mark.anyio
async def test_file_store_total_size_shrinks_with_delete(tmp_path: Path):
    store = FileConversationStore(dir=tmp_path)
    rec1 = new_conversation_record(title="a")
    rec2 = new_conversation_record(title="b")
    await store.put(part(scope="alice"), rec1)
    await store.put(part(scope="alice"), rec2)
    total = await store.total_size(part(scope="alice"))
    await store.delete(part(scope="alice"), rec1.id)
    assert await store.total_size(part(scope="alice")) < total


@pytest.mark.anyio
async def test_memory_total_size_zero_for_missing_scope(
    mem_store: InMemoryConversationStore,
):
    assert await mem_store.total_size(part(scope="alice")) == 0


@pytest.mark.anyio
async def test_memory_total_size_grows_with_put(
    mem_store: InMemoryConversationStore,
):
    rec = new_conversation_record(title="t")
    rec.append_linear([{"role": "user", "content": "hello world"}])
    await mem_store.put(part(scope="alice"), rec)
    size1 = await mem_store.total_size(part(scope="alice"))
    assert size1 > 0

    rec2 = new_conversation_record(title="t2")
    await mem_store.put(part(scope="alice"), rec2)
    assert await mem_store.total_size(part(scope="alice")) > size1


@pytest.mark.anyio
async def test_memory_total_size_shrinks_with_delete(
    mem_store: InMemoryConversationStore,
):
    rec1 = new_conversation_record(title="a")
    rec2 = new_conversation_record(title="b")
    await mem_store.put(part(scope="alice"), rec1)
    await mem_store.put(part(scope="alice"), rec2)
    total = await mem_store.total_size(part(scope="alice"))
    await mem_store.delete(part(scope="alice"), rec1.id)
    assert await mem_store.total_size(part(scope="alice")) < total


def test_failing_close_while_writing_a_record_leaves_no_temp_file(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Closing flushes buffered data, so a full disk can fail on close."""
    real_named_temporary_file = history_store_module.tempfile.NamedTemporaryFile

    class _FailsOnClose:
        def __init__(self, *args: Any, **kwargs: Any) -> None:
            self._real = real_named_temporary_file(*args, **kwargs)
            self.name = self._real.name

        def write(self, text: str) -> int:
            return self._real.write(text)

        def __enter__(self) -> _FailsOnClose:
            return self

        def __exit__(self, *exc_info: object) -> None:
            self._real.close()
            raise OSError("no space left on device")

    monkeypatch.setattr(
        history_store_module.tempfile, "NamedTemporaryFile", _FailsOnClose
    )

    with pytest.raises(OSError, match="no space left"):
        _write_record_tmp(tmp_path, "{}")

    assert list(tmp_path.iterdir()) == []
