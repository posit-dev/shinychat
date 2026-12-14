from __future__ import annotations

import re
import time

from playwright.sync_api import Page, expect
from shiny.playwright import controller
from shiny.run import ShinyAppProc
from shinychat.playwright import ChatController


def open_drawer(page: Page) -> None:
    page.locator(".shiny-chat-history-trigger").click()
    expect(page.locator(".shiny-chat-history-drawer")).to_be_visible()


def start_conversation(page: Page, text: str) -> None:
    chat = ChatController(page, "chat")
    expect(chat.loc).to_be_visible(timeout=30_000)
    chat.set_user_input(text)
    expect(chat.loc_input_button).to_be_enabled(timeout=30_000)
    chat.send_user_input(method="enter")
    chat.expect_latest_message(f"echo: {text}", timeout=30_000)


def expect_filter_state(page: Page, value: str) -> None:
    expect(page.locator("#filter_state")).to_have_text(
        f"filter: {value}", timeout=30_000
    )


def current_state_id(page: Page) -> str | None:
    match = re.search(r"_state_id_=([A-Za-z0-9_-]+)", page.url)
    return match.group(1) if match else None


def wait_for_state_id(
    page: Page,
    *,
    different_from: str | None = None,
    timeout: float = 30_000,
) -> str:
    """Wait until the address bar carries a bookmark state id (a fresh one
    when `different_from` is given) and return it."""
    deadline = time.monotonic() + timeout / 1000
    while time.monotonic() < deadline:
        state_id = current_state_id(page)
        if state_id is not None and state_id != different_from:
            return state_id
        page.wait_for_timeout(200)
    raise AssertionError(
        f"No bookmark state id in {page.url!r}"
        + (f" different from {different_from!r}" if different_from else "")
    )


def edit_user_message(page: Page, index: int, text: str) -> None:
    """Edit the user message at `index` into a sibling branch."""
    user_message = page.locator(".shiny-chat-user-message").nth(index)
    user_message.hover()
    edit_button = user_message.locator(".shiny-chat-edit-btn")
    expect(edit_button).to_be_visible(timeout=5_000)
    edit_button.click()
    editor = user_message.get_by_role("textbox", name="Chat message")
    expect(editor).to_be_visible(timeout=5_000)
    editor.click()
    editor.press("ControlOrMeta+a")
    editor.press_sequentially(text)
    user_message.locator(".shiny-chat-btn-send").click()


def test_bookmark_mode_switch_restores_inputs(
    page: Page, local_app: ShinyAppProc
) -> None:
    """An in-session conversation switch restores the target's transcript
    and its saved input values in place (mechanism D5: a soft URL update,
    never a reload-per-switch). Auxiliary Shiny inputs come back through the
    conversation's captured `values` via @chat.history.on_restore."""
    page.goto(local_app.url)

    # Conversation A: set the input, then chat (the save captures the value
    # and mints a bookmark state id).
    controller.InputText(page, "filter_text").set("penguins")
    expect_filter_state(page, "penguins")
    start_conversation(page, "first question")
    page.wait_for_url(lambda url: "_state_id_=" in url, timeout=30_000)

    # Bookmark-mode New chat reloads at the bare app URL. Wait for the
    # new document before editing inputs; click() can return before the
    # server-triggered navigation starts.
    open_drawer(page)
    page.locator(".shiny-chat-history-new").click()
    page.wait_for_url(local_app.url, wait_until="load", timeout=30_000)

    # Conversation B, with a different filter value.
    controller.InputText(page, "filter_text").set("second value")
    expect_filter_state(page, "second value")
    start_conversation(page, "second question")

    # Switch back to A: in-place restore brings back A's transcript and A's
    # captured input value, and the URL soft-points at A's bookmark state id
    # (replaceState — no navigation, no reload).
    open_drawer(page)
    conversation = page.locator(
        ".shiny-chat-history-item", has_text="first question"
    )
    select = conversation.locator(".shiny-chat-history-item-select")
    expect(select).to_be_enabled(timeout=30_000)
    select.click()
    controller.InputText(page, "filter_text").expect_value(
        "penguins", timeout=30_000
    )
    ChatController(page, "chat").expect_latest_message(
        "echo: first question", timeout=30_000
    )
    assert "_state_id_=" in page.url


def test_bookmark_mode_reload_returns_to_conversation(
    page: Page, local_app: ShinyAppProc
) -> None:
    """The bookmark URL tracks the active conversation, so a plain reload
    restores transcript AND inputs."""
    page.goto(local_app.url)

    controller.InputText(page, "filter_text").set("gentoo")
    start_conversation(page, "reload me")
    # update_query_string has run by the time the response landed.
    page.wait_for_url(lambda url: "_state_id_=" in url, timeout=10_000)

    page.reload()

    controller.InputText(page, "filter_text").expect_value(
        "gentoo", timeout=30_000
    )
    ChatController(page, "chat").expect_latest_message(
        "echo: reload me", timeout=30_000
    )


def test_bookmark_mode_stale_state_id_falls_back_to_draft(
    page: Page, local_app: ShinyAppProc
) -> None:
    """A bogus _state_id_ must not break the app: history falls through to a
    fresh draft."""
    page.goto(local_app.url + "?_state_id_=doesnotexist")

    chat = ChatController(page, "chat")
    expect(chat.loc).to_be_visible(timeout=30_000)
    # App is functional: a new conversation can be started.
    start_conversation(page, "fresh start")


def test_bookmark_mode_sibling_navigation_remints_and_reload_keeps_branch(
    page: Page, local_app: ShinyAppProc
) -> None:
    """Sibling navigation re-mints the bookmark for the chosen branch, so a
    reload restores the branch the user navigated to, not the one saved
    last (ht4q)."""
    page.goto(local_app.url)
    chat = ChatController(page, "chat")

    start_conversation(page, "first question")
    s_first = wait_for_state_id(page)

    # Editing the first question into a sibling branch settles a new
    # response and mints a new bookmark for that branch.
    edit_user_message(page, 0, "second question")
    chat.expect_latest_message("echo: second question", timeout=30_000)
    s_second = wait_for_state_id(page, different_from=s_first)

    # Navigate to the previous sibling: the original branch. The bookmark
    # is re-minted for the restored selection.
    sibling_nav = page.locator(".shiny-chat-sibling-nav")
    expect(sibling_nav).to_be_visible(timeout=10_000)
    sibling_nav.locator("button").first.click()
    chat.expect_latest_message("echo: first question", timeout=30_000)
    s_reminted = wait_for_state_id(page, different_from=s_second)
    assert s_reminted != s_first

    # A reload restores the chosen branch, not the one saved last.
    page.reload()
    chat = ChatController(page, "chat")
    chat.expect_latest_message("echo: first question", timeout=30_000)
    expect(chat.loc_messages).not_to_contain_text("echo: second question")
    expect(page.locator("#filter_state")).to_have_text("filter: none")
    assert current_state_id(page) == s_reminted
