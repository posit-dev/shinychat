from __future__ import annotations

import json
import re
import time
from typing import Any, Callable

import pytest
from playwright.sync_api import Page, WebSocketRoute, expect
from shiny.playwright import controller
from shiny.run import ShinyAppProc
from shinychat.playwright import ChatController


def _parse(message: str | bytes) -> dict[str, Any] | None:
    if not isinstance(message, str):
        return None
    try:
        payload = json.loads(message)
    except json.JSONDecodeError:
        return None
    return payload if isinstance(payload, dict) else None


def _sc_action(payload: dict[str, Any]) -> dict[str, Any] | None:
    try:
        return payload["custom"]["shinyChatMessage"]["action"]
    except (KeyError, TypeError):
        return None


def _cs_history_input(payload: dict[str, Any]) -> tuple[str, str | None] | None:
    """Return (input kind, requestId) for a history transition input update."""
    data = payload.get("data")
    if not isinstance(data, dict):
        return None
    for kind in ("chat_history_new", "chat_history_delete"):
        value = data.get(kind)
        if isinstance(value, dict):
            request_id = value.get("requestId")
            return kind, request_id if isinstance(request_id, str) else None
    return None


def _forged_update_input(value: str) -> str:
    """A server->client `update_input` action frame the proxy can inject.

    Used as an in-order barrier: once the composer shows the value, the
    client has processed every earlier frame on the connection.
    """
    return json.dumps(
        {
            "custom": {
                "shinyChatMessage": {
                    "id": "chat",
                    "action": {"type": "update_input", "value": value},
                }
            }
        }
    )


class _TransitionCompletionHold:
    """Playwright WebSocket proxy that holds history transition completions.

    Client->server `chat_history_new` / `chat_history_delete` inputs are
    recorded (with their requestId) as the provenance anchor of each real
    transition, and server->client `history_transition_complete` frames are
    held for later forwarding. From the first recorded transition request
    on, later `history_update` frames are held too (`hold_updates`) until
    the test releases them, so the store a remount binds can be initialized
    from a known snapshot instead of racing an in-flight update.
    """

    def __init__(self, page: Page) -> None:
        self.request_ids: list[tuple[str, str | None]] = []
        self.held: list[str | bytes] = []
        self.held_updates: list[str | bytes] = []
        self.hold_updates = False
        self._route: WebSocketRoute | None = None
        page.route_web_socket(re.compile(r".*"), self._handle)

    def _handle(self, route: WebSocketRoute) -> None:
        self._route = route
        server = route.connect_to_server()

        def from_client(message: str | bytes) -> None:
            payload = _parse(message)
            if payload is not None:
                hit = _cs_history_input(payload)
                if hit is not None:
                    self.request_ids.append(hit)
                    # From the transition request on, hold the history state
                    # the server publishes for it, so a store bound after a
                    # remount can be initialized from a known snapshot.
                    self.hold_updates = True
            server.send(message)

        def from_server(message: str | bytes) -> None:
            action = _sc_action(_parse(message) or {})
            action_type = action.get("type") if action is not None else None
            if action_type == "history_transition_complete":
                self.held.append(message)
                return
            if action_type == "history_update" and self.hold_updates:
                self.held_updates.append(message)
                return
            route.send(message)

        route.on_message(from_client)
        server.on_message(from_server)

    def await_request(
        self,
        page: Page,
        kind: str,
        occurrence: int = 1,
        *,
        timeout: float = 10.0,
    ) -> str:
        """Wait until the `occurrence`-th client->server `kind` input carries
        a requestId, and return it."""

        def probe() -> str | None:
            matches = [
                rid
                for recorded_kind, rid in self.request_ids
                if recorded_kind == kind and rid is not None
            ]
            return (
                matches[occurrence - 1] if len(matches) >= occurrence else None
            )

        return self._await(
            page,
            probe,
            f"client never sent {kind} #{occurrence} with a requestId",
            timeout,
        )

    def await_held(self, page: Page, count: int, *, timeout: float = 10.0):
        """Wait until `count` completion frames have been captured."""
        self._await(
            page,
            lambda: self.held if len(self.held) >= count else None,
            f"only {len(self.held)} held completion(s); wanted {count}",
            timeout,
        )

    def _await(
        self, page: Page, probe: Callable[[], Any], msg: str, timeout: float
    ) -> Any:
        deadline = time.monotonic() + timeout
        while True:
            result = probe()
            if result is not None:
                return result
            if time.monotonic() >= deadline:
                raise AssertionError(msg)
            page.wait_for_timeout(50)

    def held_request_id(self, index: int) -> str:
        action = _sc_action(_parse(self.held[index]) or {})
        assert action is not None
        request_id = action.get("requestId")
        assert isinstance(request_id, str)
        return request_id

    def forward_held(self, index: int) -> None:
        assert self._route is not None
        self._route.send(self.held[index])

    def release_updates(self) -> int:
        """Forward held history_update frames in order and stop holding."""
        assert self._route is not None
        self.hold_updates = False
        for message in self.held_updates:
            self._route.send(message)
        released = len(self.held_updates)
        self.held_updates.clear()
        return released

    def send(self, message: str) -> None:
        assert self._route is not None
        self._route.send(message)


def _remount_chat(page: Page) -> None:
    """Remove and re-append the chat container.

    The element's deferred teardown timer is queued first, so it fires before
    the re-append: the React root unmounts, the history store's registry
    entry is disposed, and the re-append mounts a fresh store.
    """
    page.locator("#chat").evaluate(
        """element => {
            const parent = element.parentElement;
            element.remove();
            setTimeout(() => parent?.appendChild(element), 0);
        }"""
    )
    expect(page.locator("#chat")).to_be_visible(timeout=10_000)


def _seed_exchange(
    page: Page, chat: ChatController, local_app: ShinyAppProc
) -> None:
    page.goto(local_app.url)
    expect(chat.loc).to_be_visible(timeout=30_000)
    chat.set_user_input("seed")
    expect(chat.loc_input_button).to_be_enabled(timeout=30_000)
    chat.send_user_input(method="enter")
    chat.expect_latest_message("echo: seed", timeout=30_000)


def _start_second_transition(page: Page, operation: str) -> None:
    if operation == "new":
        page.locator(".shiny-chat-history-new").click()
        return
    page.locator(
        ".shiny-chat-history-item.active .shiny-chat-history-itemmenu button"
    ).click()
    page.locator(".shiny-chat-history-menu").get_by_role(
        "button", name="Delete", exact=True
    ).click()
    page.locator(".shiny-chat-history-confirm").get_by_role(
        "button", name="Confirm delete"
    ).click()


@pytest.mark.parametrize("operation", ["new", "delete"])
def test_stale_completion_held_across_remount_cannot_release_new_marker(
    page: Page, local_app: ShinyAppProc, operation: str
) -> None:
    hold = _TransitionCompletionHold(page)
    chat = ChatController(page, "chat")

    _seed_exchange(page, chat, local_app)
    controller.OutputText(page, "submissions").expect_value("1")

    # Start a real New transition. The proxy records its requestId on the
    # wire and holds the production completion frame (sent from the
    # transition's `finally`) instead of delivering it.
    page.locator(".shiny-chat-history-trigger").click()
    page.locator(".shiny-chat-history-new").click()
    first_request_id = hold.await_request(page, "chat_history_new")
    hold.await_held(page, 1)
    assert hold.held_request_id(0) == first_request_id

    # The pending first marker locks the composer (submissionBlocked).
    chat.set_user_input("held draft")
    expect(chat.loc_input_button).to_be_disabled(timeout=10_000)

    # Remount the custom element after the server has run the transition to
    # completion -- its production completion frame is already held by the
    # proxy, so the remounted element can never receive it.
    _remount_chat(page)

    # Re-deliver the history state the server published after the first
    # transition, so the fresh store the remount binds is initialized from a
    # known snapshot rather than racing the in-flight update.
    hold.release_updates()

    # Hydrate the fresh store with a real submission. A retained pre-remount
    # store would still carry the pending first request and could never admit
    # this input, so the composer unlocking is the DOM-visible proof that the
    # remounted element bound a fresh store.
    chat.set_user_input("hydrate")
    expect(chat.loc_input_button).to_be_enabled(timeout=30_000)
    chat.send_user_input(method="enter")
    chat.expect_latest_message("echo: hydrate", timeout=30_000)
    controller.OutputText(page, "submissions").expect_value("2")

    # Let the hydration exchange settle and persist so the fresh store has
    # an active conversation: without it the second transition's action
    # carries no requestId.
    page.locator(".shiny-chat-history-trigger").click()
    expect(page.locator(".shiny-chat-history-drawer")).to_be_visible()
    expect(page.locator(".shiny-chat-history-item.active")).to_have_count(
        1, timeout=30_000
    )
    page.keyboard.press("Escape")

    # Start the second real transition and hold its completion (B) too.
    page.locator(".shiny-chat-history-trigger").click()
    _start_second_transition(page, operation)
    second_request_id = hold.await_request(
        page, f"chat_history_{operation}", 2 if operation == "new" else 1
    )
    hold.await_held(page, 2)
    assert hold.held_request_id(1) == second_request_id
    assert second_request_id != first_request_id

    # Forward only the stale first completion, then an in-order forged
    # update_input barrier: the composer showing its value proves the client
    # processed the stale completion before it.
    hold.forward_held(0)
    hold.send(_forged_update_input("stale-completion-processed"))
    expect(chat.loc_input).to_have_text(
        "stale-completion-processed", timeout=10_000
    )

    # The stale completion must not release the second marker: the composer
    # stays locked and a resubmit is retained client-side, uncounted.
    expect(chat.loc_input_button).to_be_disabled(timeout=10_000)
    chat.send_user_input(method="enter")
    controller.OutputText(page, "submissions").expect_value("2")
    expect(chat.loc_input).to_have_text("stale-completion-processed")

    # Forwarding the second transition's own completion releases the marker.
    hold.forward_held(1)
    expect(chat.loc_input_button).to_be_enabled(timeout=30_000)
    chat.send_user_input(method="enter")
    controller.OutputText(page, "submissions").expect_value("3", timeout=30_000)
    chat.expect_latest_message(
        "echo: stale-completion-processed", timeout=30_000
    )


def test_held_completion_forwarded_without_remount_unblocks(
    page: Page, local_app: ShinyAppProc
) -> None:
    """Control: the same hold, without a remount, unblocks when forwarded."""
    hold = _TransitionCompletionHold(page)
    chat = ChatController(page, "chat")

    _seed_exchange(page, chat, local_app)
    controller.OutputText(page, "submissions").expect_value("1")

    page.locator(".shiny-chat-history-trigger").click()
    page.locator(".shiny-chat-history-new").click()
    first_request_id = hold.await_request(page, "chat_history_new")
    hold.await_held(page, 1)
    assert hold.held_request_id(0) == first_request_id
    hold.release_updates()

    chat.set_user_input("held draft")
    expect(chat.loc_input_button).to_be_disabled(timeout=10_000)

    hold.forward_held(0)
    expect(chat.loc_input_button).to_be_enabled(timeout=30_000)
    chat.send_user_input(method="enter")
    controller.OutputText(page, "submissions").expect_value("2", timeout=30_000)
    chat.expect_latest_message("echo: held draft", timeout=30_000)
