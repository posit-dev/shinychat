from __future__ import annotations

import json
from typing import Any, cast

import pytest
from htmltools import tags
from shinychat._history_client import (
    TurnsAdapter,
    as_turns_adapter,
    turn_fallback_markdown,
)
from shinychat._history_types import TurnDict


class DictClient:
    def __init__(self):
        self._turns: list[dict[str, object]] = []

    def get_turns(self) -> list[dict[str, object]]:
        return list(self._turns)

    def set_turns(self, turns: list[dict[str, object]]) -> None:
        self._turns = list(turns)


def test_dict_client_round_trip():
    adapter = as_turns_adapter(DictClient())
    assert isinstance(adapter, TurnsAdapter)
    adapter.set_turns_json([{"role": "user", "content": "hi"}])
    assert adapter.get_turns_json() == [{"role": "user", "content": "hi"}]


def test_chatlas_adapter_round_trip():
    chatlas = pytest.importorskip("chatlas")
    client = chatlas.ChatOpenAI(api_key="fake")
    client.set_turns(
        [
            chatlas.Turn(role="user", contents="hi"),
            chatlas.Turn(role="assistant", contents="hello"),
        ]
    )
    adapter = as_turns_adapter(client)
    dumped = adapter.get_turns_json()
    assert [d.get("role") for d in dumped] == ["user", "assistant"]
    adapter.set_turns_json([])
    assert client.get_turns() == []
    adapter.set_turns_json(dumped)
    assert [t.role for t in client.get_turns()] == ["user", "assistant"]


def test_chatlas_adapter_includes_system_prompt_when_requested():
    chatlas = pytest.importorskip("chatlas")
    client = chatlas.ChatOpenAI(api_key="fake", system_prompt="be precise")
    client.set_turns([chatlas.Turn(role="user", contents="hi")])

    adapter = as_turns_adapter(client)
    assert [turn.get("role") for turn in adapter.get_turns_json()] == ["user"]
    assert [
        turn.get("role")
        for turn in adapter.get_turns_json(include_system_prompt=True)
    ] == [
        "system",
        "user",
    ]


def test_chatlas_adapter_serializes_dict_tool_result_display():
    chatlas = pytest.importorskip("chatlas")
    result = chatlas.ContentToolResult(
        value="done",
        extra={"display": {"html": tags.div("Widget output")}},
    )
    client = chatlas.ChatOpenAI(api_key="fake")
    client.set_turns([chatlas.Turn(role="user", contents=[result])])

    dumped = as_turns_adapter(client).get_turns_json()

    display = cast(dict[str, Any], dumped[0])["contents"][0]["extra"]["display"]
    assert display["html"]["html"] == "<div>Widget output</div>"
    assert isinstance(result.extra["display"], dict)


def test_client_info_for_chatlas():
    chatlas = pytest.importorskip("chatlas")
    client = chatlas.ChatOpenAI(api_key="fake")
    info = as_turns_adapter(client).client_info()
    assert info.get("provider") and info.get("model")


def test_client_info_for_plain_client_is_empty():
    assert as_turns_adapter(DictClient()).client_info() == {}


def test_rejects_clients_without_turns():
    class Opaque: ...

    with pytest.raises(ValueError, match="get_turns"):
        as_turns_adapter(Opaque())


def test_turn_fallback_markdown_chatlas_shape():
    # chatlas serializes text contents as {"content_type": "text", "text": "..."}
    turn: TurnDict = {
        "role": "assistant",
        "contents": [
            {"content_type": "text", "text": "Hello "},
            {
                "content_type": "tool_request",
                "id": "x",
                "name": "f",
                "arguments": {},
            },
            {"content_type": "text", "text": "world"},
        ],
    }

    assert turn_fallback_markdown(turn) == "Hello world"


def _user_turn_with_app_note() -> Any:
    chatlas = pytest.importorskip("chatlas")
    from chatlas.types import ContentText

    class AppNote(ContentText):
        """Model-facing text that an app adds to a user turn."""

    return chatlas.UserTurn(
        [
            ContentText(text="Largest moon?"),
            AppNote(text="<app-note>Answer in one sentence.</app-note>"),
        ]
    )


def test_turn_fallback_markdown_skips_content_text_subclass_after_restore():
    """Text that an app adds as a `ContentText` subclass must stay out of
    history titles, also after the turns are stored as JSON and restored."""
    chatlas = pytest.importorskip("chatlas")
    client = chatlas.ChatOpenAI(api_key="fake")
    client.set_turns([_user_turn_with_app_note()])

    stored = json.loads(json.dumps(as_turns_adapter(client).get_turns_json()))
    assert turn_fallback_markdown(stored[0]) == "Largest moon?"

    restored = chatlas.ChatOpenAI(api_key="fake")
    as_turns_adapter(restored).set_turns_json(stored)
    assert [c.text for c in restored.get_turns()[0].contents] == [
        "Largest moon?",
        "<app-note>Answer in one sentence.</app-note>",
    ]


def test_turn_fallback_markdown_keeps_text_without_class_record():
    """Turns stored before content classes were recorded keep all text."""
    chatlas = pytest.importorskip("chatlas")
    client = chatlas.ChatOpenAI(api_key="fake")
    client.set_turns([_user_turn_with_app_note()])
    stored = as_turns_adapter(client).get_turns_json()[0]
    for content in cast(list[dict[str, Any]], stored.get("contents", [])):
        content.pop("content_class", None)

    assert turn_fallback_markdown(stored) == (
        "Largest moon?<app-note>Answer in one sentence.</app-note>"
    )


def test_turn_fallback_markdown_plain_shape():
    assert turn_fallback_markdown({"role": "user", "content": "hi"}) == "hi"


# --- get_turns_grouped --------------------------------------------------------


def test_grouped_no_tools_dict_client():
    """Non-chatlas client: every turn is its own group."""
    client = DictClient()
    client.set_turns(
        [
            {"role": "user", "content": "q"},
            {"role": "assistant", "content": "a"},
        ]
    )
    adapter = as_turns_adapter(client)
    groups = adapter.get_turns_grouped()
    assert groups == [
        [{"role": "user", "content": "q"}],
        [{"role": "assistant", "content": "a"}],
    ]


def test_grouped_no_tools_chatlas():
    """Chatlas client without tool calls: every turn is its own group."""
    chatlas = pytest.importorskip("chatlas")
    client = chatlas.ChatOpenAI(api_key="fake")
    client.set_turns(
        [
            chatlas.Turn(role="user", contents="q"),
            chatlas.Turn(role="assistant", contents="a"),
        ]
    )
    adapter = as_turns_adapter(client)
    groups = adapter.get_turns_grouped()
    assert len(groups) == 2
    assert groups[0][0].get("role") == "user"
    assert groups[1][0].get("role") == "assistant"
    # Each group is a single turn
    assert len(groups[0]) == 1
    assert len(groups[1]) == 1


def test_grouped_single_tool_call_chatlas():
    """Tool exchange collapses into one assistant group."""
    chatlas = pytest.importorskip("chatlas")
    from chatlas._content import (
        ContentText,
        ContentToolRequest,
        ContentToolResult,
    )
    from chatlas._turn import AssistantTurn

    request = ContentToolRequest(
        id="t1", name="get_weather", arguments={"city": "NYC"}
    )
    client = chatlas.ChatOpenAI(api_key="fake")
    client.set_turns(
        [
            chatlas.Turn(role="user", contents="weather?"),
            AssistantTurn(contents=[request]),
            chatlas.Turn(
                role="user",
                contents=[
                    ContentToolResult(value="Sunny, 75F", request=request)
                ],
            ),
            AssistantTurn(contents=[ContentText(text="It's sunny and 75F!")]),
        ]
    )
    adapter = as_turns_adapter(client)
    groups = adapter.get_turns_grouped()

    assert len(groups) == 2, "4 turns should produce 2 groups"
    # First group: the real user turn
    assert len(groups[0]) == 1
    assert groups[0][0].get("role") == "user"
    # Second group: the 3 tool-exchange turns
    assert len(groups[1]) == 3
    assert groups[1][0].get("role") == "assistant"  # tool request
    assert groups[1][1].get("role") == "user"  # tool result
    assert groups[1][2].get("role") == "assistant"  # final text

    # Flattened groups must equal the original turns (for API restoration)
    flat = [t for g in groups for t in g]
    assert flat == adapter.get_turns_json()


def test_grouped_multi_tool_call_chatlas():
    """Multiple sequential tool calls collapse into one group."""
    chatlas = pytest.importorskip("chatlas")
    from chatlas._content import (
        ContentText,
        ContentToolRequest,
        ContentToolResult,
    )
    from chatlas._turn import AssistantTurn

    request_a = ContentToolRequest(id="a", name="weather", arguments={})
    request_b = ContentToolRequest(id="b", name="hotels", arguments={})
    client = chatlas.ChatOpenAI(api_key="fake")
    client.set_turns(
        [
            chatlas.Turn(role="user", contents="plan a trip"),
            AssistantTurn(contents=[request_a]),
            chatlas.Turn(
                role="user",
                contents=[ContentToolResult(value="sunny", request=request_a)],
            ),
            AssistantTurn(contents=[request_b]),
            chatlas.Turn(
                role="user",
                contents=[ContentToolResult(value="Hilton", request=request_b)],
            ),
            AssistantTurn(
                contents=[ContentText(text="Here's your trip plan.")],
            ),
        ]
    )
    adapter = as_turns_adapter(client)
    groups = adapter.get_turns_grouped()

    assert len(groups) == 2, "6 turns should produce 2 groups"
    assert len(groups[0]) == 1  # user turn
    assert len(groups[1]) == 5  # entire tool exchange

    flat = [t for g in groups for t in g]
    assert flat == adapter.get_turns_json()


def test_turn_round_trip_preserves_tool_result_value_with_display():
    """A ContentToolResult with a ToolResultDisplay extra must keep its value
    across a turn JSON round trip (bookmark/history restore path).

    Regression: None display fields must round-trip as None, not empty-HTML
    dicts.
    """
    chatlas = pytest.importorskip("chatlas")
    from chatlas._content import ContentToolRequest, ContentToolResult
    from chatlas._turn import AssistantTurn
    from shinychat._history_client import normalize_turn_group
    from shinychat.types import ToolResultDisplay

    request = ContentToolRequest(id="t1", name="data_tool", arguments={})
    result = ContentToolResult(
        value="the tool output",
        request=request,
        extra={"display": ToolResultDisplay(title="Looked up data", open=True)},
    )
    turn_dicts = [
        AssistantTurn(contents=[request]).model_dump(mode="json"),
        chatlas.Turn(role="user", contents=[result]).model_dump(mode="json"),
    ]

    msg = normalize_turn_group(turn_dicts)
    assert msg is not None
    result_blocks = [b for b in msg.blocks if b["type"] == "tool_result"]
    assert len(result_blocks) == 1
    block = result_blocks[0]
    assert block.get("value") == "the tool output"
    assert block.get("title") == "Looked up data"
    assert block.get("expanded") is True


@pytest.mark.parametrize(
    ("value", "expected"),
    [
        ({2023: {False: 100}}, {"2023": {"false": 100}}),
        ({1: "integer", "1": "string"}, {"1": "string"}),
    ],
)
def test_chatlas_tool_values_use_supported_json_key_conversion(value, expected):
    import chatlas

    client = chatlas.ChatOpenAI(api_key="fake")
    result = chatlas.ContentToolResult(value=value)
    client.set_turns([chatlas.Turn(role="user", contents=[result])])
    adapter = as_turns_adapter(client)

    dumped = adapter.get_turns_json()

    assert cast(dict[str, Any], dumped[0])["contents"][0]["value"] == expected
    adapter.set_turns_json(dumped)
    restored = client.get_turns()[0].contents[0]
    assert isinstance(restored, chatlas.ContentToolResult)
    assert restored.value == expected
    assert result.value == value


class ModelTurnClient:
    def __init__(self, turn: Any):
        self.turns = [turn]

    def get_turns(self) -> list[Any]:
        return self.turns

    def set_turns(self, turns: list[Any]) -> None:
        self.turns = turns


@pytest.mark.parametrize(
    ("value", "expected"),
    [
        ({2023: {False: 100}}, {"2023": {"false": 100}}),
        ({1: "integer", "1": "string"}, {"1": "string"}),
    ],
)
def test_generic_model_turns_use_supported_json_key_conversion(value, expected):
    from pydantic import BaseModel

    class ModelTurn(BaseModel):
        role: str = "user"
        value: Any

    client = ModelTurnClient(ModelTurn(value=value))
    adapter = as_turns_adapter(client)

    dumped = adapter.get_turns_json()

    assert dumped == [{"role": "user", "value": expected}]
    adapter.set_turns_json(dumped)
    assert client.turns == [{"role": "user", "value": expected}]


def test_generic_model_turn_uses_json_mode_without_python_preflight():
    class JsonOnlyTurn:
        def model_dump(self, *, mode: str) -> dict[str, Any]:
            if mode != "json":
                raise AssertionError(
                    "Only the JSON representation is supported"
                )
            return {"role": "user", "value": {"2023": 100}}

    dumped = as_turns_adapter(ModelTurnClient(JsonOnlyTurn())).get_turns_json()

    assert dumped == [{"role": "user", "value": {"2023": 100}}]


@pytest.mark.parametrize("chatlas_client", [False, True])
@pytest.mark.parametrize("value", [object(), {object(): 100}])
def test_model_turn_serializer_rejects_unsupported_objects(
    chatlas_client, value
):
    import chatlas
    from pydantic import BaseModel
    from pydantic_core import PydanticSerializationError

    class ModelTurn(BaseModel):
        value: Any

    if chatlas_client:
        client = chatlas.ChatOpenAI(api_key="fake")
        client.set_turns(
            [
                chatlas.Turn(
                    role="user",
                    contents=[chatlas.ContentToolResult(value=value)],
                )
            ]
        )
    else:
        client = ModelTurnClient(ModelTurn(value=value))

    with pytest.raises(
        PydanticSerializationError, match="Unable to serialize unknown type"
    ):
        as_turns_adapter(client).get_turns_json()
