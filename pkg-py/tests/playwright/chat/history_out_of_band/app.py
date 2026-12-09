from __future__ import annotations

import json
import tempfile
from typing import Any, AsyncGenerator
from unittest.mock import MagicMock

import chatlas
from chatlas import Turn
from chatlas._turn import AssistantTurn
from shiny import App, Inputs, Outputs, Session, reactive, render, ui
from shiny.ui import HTML
from shinychat import Chat, chat_ui
from shinychat.types import FileConversationStore, HistoryOptions

# Regression app for server-owned history + out-of-band content: a message
# appended outside the normal request/response turn (e.g. a side-channel
# notice) must be recorded by the server transcript, so it round-trips through
# history save/restore just like the "real" assistant reply.
#
# `Chat(client=...)` auto-registers its own `on_user_submit` handler (see
# `_setup_client` in `_chat.py`) that awaits `stream_async()` and appends the
# result via `append_message_stream()`. Adding a second, app-defined
# `on_user_submit` would fire independently and double-echo the reply, so the
# out-of-band message is appended as a side effect from inside
# `stream_async()` itself, which runs in the same on_user_submit invocation,
# before the streamed reply is appended.

OUT_OF_BAND_MARKER = "oob-marker-content"


class EchoChatClient(chatlas.Chat):
    def __init__(self) -> None:
        provider = MagicMock()
        provider.name = "echo"
        provider.model = "echo"
        super().__init__(provider)
        self.shinychat_chat: Chat | None = (
            None  # set once the Chat is constructed
        )

    async def stream_async(
        self, *args: Any, **kwargs: Any
    ) -> AsyncGenerator[str, None]:  # type: ignore[override]
        user_input = str(args[0]) if args else ""
        self._turns.extend(
            [
                Turn(role="user", contents=user_input),
                AssistantTurn(contents=f"echo: {user_input}"),
            ]
        )

        assert self.shinychat_chat is not None
        await self.shinychat_chat.append_message(
            HTML(f'<div id="{OUT_OF_BAND_MARKER}">out-of-band notice</div>')
        )

        async def _gen() -> AsyncGenerator[str, None]:
            yield f"echo: {user_input}"

        return _gen()


store_dir = tempfile.mkdtemp(prefix="shinychat-history-oob-")

app_ui = ui.page_fillable(
    chat_ui("chat"),
    ui.input_action_button("probe_refresh", "Refresh probe"),
    ui.output_text_verbatim("probe"),
)


def server(input: Inputs, output: Outputs, session: Session) -> None:
    client = EchoChatClient()
    chat = Chat(
        id="chat",
        client=client,
        history=HistoryOptions(
            store=FileConversationStore(dir=store_dir),
            scope="test-user",
            title=None,
        ),
    )
    client.shinychat_chat = chat

    # Observable settlement counts for the browser test. A duplicate
    # settlement (on_save, response-settled callbacks, response count) would
    # show here even when the visible replay text is identical.
    counts = {"on_save": 0, "response_settled": 0}

    @chat.history.on_save
    def _on_save(values: dict[str, Any]) -> None:
        counts["on_save"] += 1

    async def _count_response_settled() -> None:
        counts["response_settled"] += 1

    # The private lifecycle `bookmark_on="response"` registers.
    chat._on_response_settled(_count_response_settled)

    @render.text
    @reactive.event(input.probe_refresh)
    def probe() -> str:
        controller = chat.history._controller
        record = controller._exchange_recorder.record if controller else None
        nodes = []
        if record is not None:
            for node_id, node in record.nodes.items():
                nodes.append(
                    {
                        "id": node_id,
                        "has_input": node.input is not None,
                        "status": node.status,
                        "checkpoint": node.checkpoint_state,
                        "messages": [
                            m.as_stored_message().role for m in node.messages
                        ],
                    }
                )
        return json.dumps(
            {
                **counts,
                "response_count": record.response_count if record else None,
                "nodes": nodes,
            }
        )


app = App(app_ui, server)
