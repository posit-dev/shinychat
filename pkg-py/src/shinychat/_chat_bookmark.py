from __future__ import annotations

import importlib.util
from typing import (
    TYPE_CHECKING,
    Any,
    Awaitable,
    Callable,
    Protocol,
    TypeGuard,
    runtime_checkable,
)

from ._htmltools_serialization import serialize_htmltools

if TYPE_CHECKING:
    from chatlas import Chat, Turn
    from htmltools import Tagified
    from shiny.types import Jsonifiable

chatlas_is_installed = importlib.util.find_spec("chatlas") is not None


def is_chatlas_chat_client(client: Any) -> TypeGuard["Chat"]:
    if not chatlas_is_installed:
        return False
    import chatlas

    return isinstance(client, chatlas.Chat)


# Key added to a serialized `ContentText` subclass, naming its class. Pydantic
# dumps a subclass as plain text, and chatlas ignores the key on validation.
CONTENT_CLASS_KEY = "content_class"


def serialize_chatlas_turn(turn: Turn[Any]) -> dict[str, Any]:
    from chatlas.types import ContentText

    dumped = turn.model_dump(mode="json", fallback=serialize_htmltools)
    for content, item in zip(turn.contents, dumped.get("contents", [])):
        cls = type(content)
        if isinstance(content, ContentText) and cls is not ContentText:
            item[CONTENT_CLASS_KEY] = f"{cls.__module__}.{cls.__qualname__}"
    return dumped


@runtime_checkable
class ClientWithState(Protocol):
    async def get_state(self) -> Jsonifiable: ...

    """
    Retrieve JSON-like representation of chat client state.

    This method is used to retrieve the state of the client object when saving a bookmark.

    Returns
    -------
    :
        A JSON-like representation of the current state of the client. It is not required to be a JSON string but something that can be serialized to JSON without further conversion.
    """

    async def set_state(self, state: Jsonifiable): ...

    """
    Method to set the chat client state.

    This method is used to restore the state of the client when the app is restored from
    a bookmark.

    Parameters
    ----------
    state
        The value to infer the state from. This value will be the JSON capable value
        returned by the `get_state()` method (after a round trip through JSON
        serialization and unserialization).
    """


CancelCallback = Callable[[], None]


class BookmarkCancelCallback:
    def __init__(self, cancel: CancelCallback):
        self.cancel = cancel

    def __call__(self):
        self.cancel()

    def tagify(self) -> Tagified:
        return ""


# Chatlas specific implementation
def get_chatlas_state(
    client: "Chat",
) -> Callable[[], Awaitable[Jsonifiable]]:
    from chatlas import Chat

    assert isinstance(client, Chat)

    async def get_state() -> Jsonifiable:
        turns: list[Turn[Any]] = client.get_turns()
        return {
            "version": 1,
            "turns": [serialize_chatlas_turn(turn) for turn in turns],
        }

    return get_state


def set_chatlas_state(
    client: "Chat",
) -> Callable[[Jsonifiable], Awaitable[None]]:
    from chatlas import Chat, Turn

    assert isinstance(client, Chat)

    # TODO-future: Use pydantic model for validation
    # instead of manual validation
    async def set_state(value: Jsonifiable) -> None:
        if not isinstance(value, dict):
            raise ValueError("Chatlas bookmark value was not a dictionary")

        version = value.get("version")
        if version != 1:
            raise ValueError(f"Unsupported Chatlas bookmark version: {version}")
        turns_arr = value.get("turns")

        if not isinstance(turns_arr, list):
            raise ValueError(
                "Chatlas bookmark value was not a list of chat message information"
            )

        turns: list[Turn[Any]] = [
            Turn.model_validate(turn_obj) for turn_obj in turns_arr
        ]
        client.set_turns(turns)  # pyright: ignore[reportUnknownMemberType]

    return set_state
