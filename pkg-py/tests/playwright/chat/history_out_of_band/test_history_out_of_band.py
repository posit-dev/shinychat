from __future__ import annotations

import json
from typing import Any

from playwright.sync_api import Page, expect
from shiny.run import ShinyAppProc
from shinychat.playwright import ChatController


def open_drawer(page: Page) -> None:
    expect(page.locator(".shiny-chat-history-trigger")).to_be_visible(
        timeout=30_000
    )
    page.locator(".shiny-chat-history-trigger").click()
    expect(page.locator(".shiny-chat-history-drawer")).to_be_visible()


def read_probe(page: Page) -> dict[str, Any]:
    page.locator("#probe_refresh").click()
    probe = page.locator("#probe")
    expect(probe).not_to_have_text("", timeout=10_000)
    return json.loads(probe.inner_text())


def message_count(page: Page):
    return page.locator(".shiny-chat-message, .shiny-chat-user-message")


def test_out_of_band_message_survives_history_restore(
    page: Page, local_app: ShinyAppProc
) -> None:
    """
    A message appended out-of-band (a second, independent `append_message`
    call inside `on_user_submit`, not the "reply" to the user's turn) must be
    captured by the server-owned transcript and thus round-trip through a
    history save/restore, just like the primary assistant reply does.
    """
    page.goto(local_app.url)
    chat = ChatController(page, "chat")
    expect(chat.loc).to_be_visible(timeout=30_000)

    marker = page.locator("#oob-marker-content")

    # --- Conversation A: one exchange producing 3 messages (user, out-of-band
    # notice, streamed reply). ---
    chat.set_user_input("first question")
    expect(chat.loc_input_button).to_be_enabled(timeout=30_000)
    chat.send_user_input(method="enter")
    expect(marker).to_be_visible(timeout=10_000)
    expect(marker).to_have_text("out-of-band notice")
    expect(
        page.locator(
            ".shiny-chat-message-content", has_text="echo: first question"
        )
    ).to_be_visible(timeout=10_000)
    expect(message_count(page)).to_have_count(3, timeout=10_000)

    # --- Record shape and settlement counts: the notice and the streamed
    # reply share the one input-bearing exchange, and only the real reply
    # settled it (one on_save, one response-settled callback, one response). ---
    probe = {}
    for _ in range(50):
        probe = read_probe(page)
        if probe["response_count"] == 1 and probe["on_save"] >= 1:
            break
        page.wait_for_timeout(100)
    exchanges = [n for n in probe["nodes"] if n["has_input"]]
    assert len(exchanges) == 1
    assert len(probe["nodes"]) == 2  # empty root + the one exchange
    assert [n for n in probe["nodes"] if not n["has_input"]][0][
        "messages"
    ] == []
    assert exchanges[0]["messages"] == ["assistant", "assistant"]
    assert (exchanges[0]["status"], exchanges[0]["checkpoint"]) == (
        "ok",
        "valid",
    )
    assert probe["response_count"] == 1
    assert probe["response_settled"] == 1
    assert probe["on_save"] == 2  # first-input starting frame + response

    # --- Switch to a new conversation so there's something to restore from. ---
    open_drawer(page)
    page.locator(".shiny-chat-history-new").click()
    page.locator(".shiny-chat-history-drawer").wait_for(state="hidden")
    expect(marker).to_have_count(0)

    # --- Switch back to conversation A: both the out-of-band notice and the
    # streamed reply must still be present after restore, not just one of
    # them. ---
    open_drawer(page)
    conv_a = page.locator(".shiny-chat-history-item").filter(
        has_text="first question"
    )
    conv_a.click()
    page.locator(".shiny-chat-history-drawer").wait_for(state="hidden")

    expect(marker).to_be_visible(timeout=10_000)
    expect(marker).to_have_text("out-of-band notice")
    expect(
        page.locator(
            ".shiny-chat-message-content", has_text="echo: first question"
        )
    ).to_be_visible(timeout=10_000)
    expect(message_count(page)).to_have_count(3, timeout=10_000)
