/**
 * Read-only conversations (unavailable saved model context): the server sets
 * `active_read_only` on history_update; the client replaces the composer with
 * a status bar + New chat button, hides edit/retry (sibling nav unaffected),
 * guards the ordinary send path against same-tick forged submits, and
 * transfers focus between the composer and the bar.
 */
import { describe, it, expect, beforeEach, afterEach, vi } from "vitest"
import { render, screen, act, fireEvent, cleanup } from "@testing-library/react"
import { ChatApp } from "../../src/chat/ChatApp"
import type { ChatAction } from "../../src/transport/types"
import { resetHistoryStoreRegistryForTests } from "../../src/chat/historyStore"
import {
  createMockTransport,
  createMockShinyLifecycle,
  installShinyWindowStub,
} from "../helpers/mocks"

// The fake is textarea-based, so jsdom focus assertions (activeElement) work
// against it, unlike ProseMirror's no-op focus.
vi.mock("../../src/chat/TiptapInput", async () => {
  const { FakeTiptapInput } = await import("../helpers/fakeTiptapInput")
  return { TiptapInput: FakeTiptapInput }
})

const READ_ONLY_COPY =
  "This conversation can be viewed but not continued. Its saved model context couldn't be loaded."

let chatSeq = 0

function renderChat(
  transport: ReturnType<typeof createMockTransport>,
  toolbarEl?: HTMLElement,
) {
  // Unique ids per render: history stores are keyed by elementId and outlive
  // a component across tests within this file.
  const elementId = `readonly-chat-${++chatSeq}`
  render(
    <ChatApp
      transport={transport}
      shinyLifecycle={createMockShinyLifecycle()}
      elementId={elementId}
      inputId={`${elementId}-input`}
      uploadAccept={[]}
      maxUploadSize={null}
      toolbarEl={toolbarEl}
    />,
  )
  return elementId
}

function fireHistoryUpdate(
  transport: ReturnType<typeof createMockTransport>,
  elementId: string,
  extra: Partial<Extract<ChatAction, { type: "history_update" }>> = {},
) {
  act(() => {
    transport.fire(elementId, {
      type: "history_update",
      enabled: true,
      conversations: [],
      active_id: "conv-1",
      ...extra,
    })
  })
}

beforeEach(() => {
  installShinyWindowStub()
})

afterEach(() => {
  resetHistoryStoreRegistryForTests()
})

describe("read-only composer bar", () => {
  it("explains interrupted history and keeps New chat as the escape", () => {
    const transport = createMockTransport()
    const elementId = renderChat(transport)
    fireHistoryUpdate(transport, elementId, {
      active_read_only: true,
      active_read_only_reason: "interrupted",
    })
    expect(screen.getByRole("status")).toHaveTextContent(
      "This conversation was interrupted and can be viewed but not continued.",
    )
    expect(screen.queryByRole("textbox", { name: "Chat message" })).toBeNull()
    fireEvent.click(screen.getByRole("button", { name: "New chat" }))
    expect(transport.sendHistoryNew).toHaveBeenCalledExactlyOnceWith(
      elementId,
      expect.any(String),
    )
  })

  it("explains application restore failure persistently without claiming model failure", () => {
    const transport = createMockTransport()
    const elementId = renderChat(transport)
    fireHistoryUpdate(transport, elementId, { active_read_only: true })
    fireHistoryUpdate(transport, elementId, {
      active_read_only: true,
      active_read_only_reason: "app_restore_failed",
    })
    expect(screen.getByRole("status")).toHaveTextContent(
      "Its saved application state couldn't be restored.",
    )
    expect(screen.getByRole("status")).not.toHaveTextContent("model context")
    expect(screen.queryByRole("textbox", { name: "Chat message" })).toBeNull()
    expect(screen.getByRole("button", { name: "New chat" })).toBeVisible()
    fireHistoryUpdate(transport, elementId)
    expect(screen.queryByRole("status")).toBeNull()
    expect(screen.getByRole("textbox", { name: "Chat message" })).toBeVisible()
  })

  it("replaces the chat input with a status bar and restores it when writable again", () => {
    const transport = createMockTransport()
    const elementId = renderChat(transport)

    const editor = () => screen.queryByRole("textbox", { name: "Chat message" })
    expect(editor()).not.toBeNull()
    expect(screen.queryByRole("status")).toBeNull()

    fireHistoryUpdate(transport, elementId, { active_read_only: true })

    expect(editor()).toBeNull()
    const bar = screen.getByRole("status")
    expect(bar.textContent).toContain(READ_ONLY_COPY)
    const newChat = screen.getByRole("button", { name: "New chat" })
    expect(newChat).toBeInTheDocument()
    expect(bar).not.toContainElement(newChat)
    // The button is described by the bar text, so focused entry reads the
    // explanation even for AT that skips newly-mounted role=status content.
    const descriptionId = newChat.getAttribute("aria-describedby")
    expect(descriptionId).toBeTruthy()
    expect(document.getElementById(descriptionId!)?.textContent).toBe(
      READ_ONLY_COPY,
    )

    // Absent flag means writable (older servers never send it).
    fireHistoryUpdate(transport, elementId)
    expect(screen.queryByRole("status")).toBeNull()
    expect(editor()).not.toBeNull()
  })

  it("hides edit and retry but leaves sibling navigation usable", () => {
    const transport = createMockTransport()
    const elementId = renderChat(transport)

    fireHistoryUpdate(transport, elementId)
    act(() => {
      transport.fire(elementId, {
        type: "message",
        message: {
          role: "user",
          segments: [{ content: "hello", content_type: "markdown" }],
        },
      })
      transport.fire(elementId, {
        type: "update_siblings",
        data: { 0: { index: 0, total: 2 } },
      })
      transport.fire(elementId, {
        type: "update_exchange_metadata",
        data: {
          0: {
            status: "error",
            retryable: true,
            error_message: "The response stream could not be started.",
          },
        },
      })
    })

    expect(
      screen.getByRole("button", { name: "Edit message" }),
    ).toBeInTheDocument()
    expect(
      screen.getByRole("button", { name: "Retry message" }),
    ).toBeInTheDocument()
    expect(
      screen.getByText("The response stream could not be started."),
    ).toBeInTheDocument()

    fireHistoryUpdate(transport, elementId, {
      active_read_only: true,
    })

    expect(screen.queryByRole("button", { name: "Edit message" })).toBeNull()
    expect(screen.queryByRole("button", { name: "Retry message" })).toBeNull()
    // readOnly is not folded into the shared message `disabled` prop:
    // sibling navigation stays available.
    expect(screen.getByRole("button", { name: "Next version" })).toBeEnabled()
    expect(
      screen.queryByText("The response stream could not be started."),
    ).toBeNull()
    expect(
      document.querySelector(".shiny-chat-message-footer-error"),
    ).toBeNull()
  })

  it("sends history-new from the bar and disables the button while the transition is pending", () => {
    const transport = createMockTransport()
    const elementId = renderChat(transport)

    fireHistoryUpdate(transport, elementId, {
      active_read_only: true,
    })

    const newChat = screen.getByRole("button", { name: "New chat" })
    expect(newChat).toBeEnabled()
    fireEvent.click(newChat)

    expect(transport.sendHistoryNew).toHaveBeenCalledExactlyOnceWith(
      elementId,
      expect.any(String),
    )
    expect(newChat).toHaveAttribute("aria-disabled", "true")
    fireEvent.click(newChat)
    expect(transport.sendHistoryNew).toHaveBeenCalledTimes(1)
  })
})

describe("read-only focus transfer", () => {
  it("moves focus from the focused composer to the New chat button on entry", () => {
    const transport = createMockTransport()
    const elementId = renderChat(transport)

    const editor = screen.getByRole("textbox", { name: "Chat message" })
    act(() => editor.focus())

    fireHistoryUpdate(transport, elementId, { active_read_only: true })

    expect(document.activeElement).toBe(
      screen.getByRole("button", { name: "New chat" }),
    )
  })

  it("does not steal focus from unrelated controls on entry", () => {
    const transport = createMockTransport()
    const elementId = renderChat(transport)

    fireHistoryUpdate(transport, elementId)
    const trigger = screen.getByRole("button", {
      name: /conversation history/i,
    })
    trigger.focus()
    expect(document.activeElement).toBe(trigger)

    fireHistoryUpdate(transport, elementId, { active_read_only: true })

    expect(document.activeElement).toBe(trigger)
  })

  it("keeps New chat focus while app output is streaming and rejects busy clicks", () => {
    const transport = createMockTransport()
    const elementId = renderChat(transport)
    fireHistoryUpdate(transport, elementId, { active_read_only: true })
    const newChat = screen.getByRole("button", { name: "New chat" })
    act(() => newChat.focus())

    act(() => {
      transport.fire(elementId, {
        type: "chunk_start",
        message: { role: "assistant", segments: [] },
      })
    })

    expect(newChat).toHaveAttribute("aria-disabled", "true")
    expect(newChat).not.toBeDisabled()
    expect(document.activeElement).toBe(newChat)
    fireEvent.click(newChat)
    expect(transport.sendHistoryNew).not.toHaveBeenCalled()

    act(() => transport.fire(elementId, { type: "chunk_end" }))
    expect(newChat).not.toHaveAttribute("aria-disabled")
    expect(document.activeElement).toBe(newChat)
  })

  it("does not steal focus from a toolbar control that remains mounted", () => {
    const transport = createMockTransport()
    const toolbar = document.createElement("div")
    const control = document.createElement("button")
    control.textContent = "Toolbar action"
    toolbar.append(control)
    const elementId = renderChat(transport, toolbar)
    const editor = screen.getByRole("textbox", { name: "Chat message" })
    act(() => editor.focus())
    act(() => control.focus())
    expect(document.activeElement).toBe(control)

    fireHistoryUpdate(transport, elementId, { active_read_only: true })

    expect(control).toBeInTheDocument()
    expect(document.activeElement).toBe(control)
  })

  it("returns focus to a usable input after New chat clears the read-only state", () => {
    const transport = createMockTransport()
    const elementId = renderChat(transport)

    const editor = screen.getByRole("textbox", { name: "Chat message" })
    act(() => editor.focus())
    fireHistoryUpdate(transport, elementId, { active_read_only: true })
    const newChat = screen.getByRole("button", { name: "New chat" })
    expect(document.activeElement).toBe(newChat)

    fireEvent.click(newChat)
    expect(transport.sendHistoryNew).toHaveBeenCalled()

    // Server completes the New chat: writable again, input restored. The
    // history owner also releases the correlated transition.
    const requestId = vi.mocked(transport.sendHistoryNew).mock.calls[0]![1]!
    fireHistoryUpdate(transport, elementId, { active_id: null })
    act(() => {
      transport.fire(elementId, {
        type: "history_transition_complete",
        requestId,
      })
    })

    const restored = screen.getByRole("textbox", { name: "Chat message" })
    expect(document.activeElement).toBe(restored)

    // And the restored input is actually usable.
    fireEvent.change(restored, { target: { value: "fresh start" } })
    fireEvent.keyDown(restored, { key: "Enter" })
    expect(transport.sendInput).toHaveBeenCalledWith(`${elementId}-input`, {
      text: "fresh start",
      attachments: [],
      client_message_id: expect.any(String),
    })
  })
})

describe("read-only send guards", () => {
  it("accepts an update_input submit while writable (control)", () => {
    const transport = createMockTransport()
    const elementId = renderChat(transport)

    act(() => {
      transport.fire(elementId, {
        type: "update_input",
        value: "hello",
        submit: true,
      })
    })

    expect(transport.sendInput).toHaveBeenCalledWith(`${elementId}-input`, {
      text: "hello",
      attachments: [],
      client_message_id: expect.any(String),
    })
    expect(screen.getByText("hello")).toBeInTheDocument()
  })

  it("rejects a same-tick update_input submit after readOnly without rendering phantom input", () => {
    const transport = createMockTransport()
    const elementId = renderChat(transport)

    act(() => {
      transport.fire(elementId, {
        type: "history_update",
        enabled: true,
        conversations: [],
        active_id: "conv-1",
        active_read_only: true,
      })
      // Arrives before React unmounts the input: the store-level guard in
      // the send path must stop it even though the composer is still mounted.
      transport.fire(elementId, {
        type: "update_input",
        value: "forged",
        submit: true,
      })
    })

    expect(transport.sendInput).not.toHaveBeenCalled()
    expect(screen.queryByText("forged")).toBeNull()
    expect(screen.getByRole("status").textContent).toContain(READ_ONLY_COPY)
  })

  it("does not send a submitting suggestion click while read-only", () => {
    const transport = createMockTransport()
    const elementId = renderChat(transport)

    act(() => {
      transport.fire(elementId, {
        type: "message",
        message: {
          role: "assistant",
          segments: [
            {
              content:
                "Try <span class='suggestion submit' data-suggestion='forged suggestion'>this</span>",
              content_type: "html",
            },
          ],
        },
      })
    })
    fireHistoryUpdate(transport, elementId, { active_read_only: true })

    fireEvent.click(document.querySelector(".suggestion")!)

    expect(transport.sendInput).not.toHaveBeenCalled()
    expect(screen.queryByText("forged suggestion")).toBeNull()
  })
})

describe("read-only composer copy for a selected cancelled exchange", () => {
  const NOT_SENT_COPY =
    "This message was not sent. Retry or edit it after the application is ready, or start a New chat."
  const INTERRUPTED_COPY =
    "This conversation was interrupted and can be viewed but not continued. Start a New chat to continue chatting."
  const APP_RESTORE_COPY =
    "This conversation can be viewed but not continued. Its saved application state couldn't be restored."

  type ExchangeFacts = Extract<
    ChatAction,
    { type: "update_exchange_metadata" }
  >["data"][number]

  function renderSelectedExchange(
    exchange: ExchangeFacts,
    history: Partial<Extract<ChatAction, { type: "history_update" }>>,
  ) {
    const transport = createMockTransport()
    const elementId = renderChat(transport)
    act(() => {
      transport.fire(elementId, {
        type: "message",
        message: {
          role: "user",
          segments: [{ content: "question", content_type: "markdown" }],
        },
      })
      transport.fire(elementId, {
        type: "update_exchange_metadata",
        data: { 0: exchange },
      })
    })
    fireHistoryUpdate(transport, elementId, {
      active_read_only: true,
      ...history,
    })
    return { transport, elementId }
  }

  const cancelled: ExchangeFacts = {
    status: "cancelled",
    retryable: false,
    parent_editable: true,
    preparation_failed: true,
  }

  function composerCopy() {
    return screen.getByRole("status").textContent
  }

  it("says the response was cancelled when Retry/Edit is available", () => {
    renderSelectedExchange(
      { ...cancelled, retryable: true },
      { active_can_resubmit: true },
    )
    expect(composerCopy()).toBe(
      "This response was cancelled. Retry or edit your message, or start a New chat.",
    )
    expect(composerCopy()).not.toContain("not sent")
    expect(screen.getByRole("button", { name: "Retry message" })).toBeVisible()
    expect(screen.queryByText("This message was not sent.")).toBeNull()
  })

  it("says the response may still be stopping while the producer drains", () => {
    renderSelectedExchange(cancelled, {})
    expect(composerCopy()).toBe(
      "This response was cancelled and may still be stopping. If the conversation can be continued, Retry and Edit will appear when it finishes. Otherwise, start a New chat.",
    )
    expect(composerCopy()).not.toContain("model context")
    expect(screen.queryByRole("button", { name: "Retry message" })).toBeNull()
  })

  it("says it cannot be continued when no valid parent exists", () => {
    renderSelectedExchange({ ...cancelled, parent_editable: false }, {})
    expect(composerCopy()).toBe(
      "This response was cancelled and can be viewed but not continued. Start a New chat to continue chatting.",
    )
    expect(composerCopy()).not.toContain("Retry")
    expect(composerCopy()).not.toContain("model context")
  })

  it("treats an absent parent_editable flag as no promised recovery", () => {
    const { parent_editable: _omit, ...legacy } = cancelled
    renderSelectedExchange(legacy, {})
    expect(composerCopy()).toContain("viewed but not continued")
    expect(composerCopy()).not.toContain("stopping")
  })

  const denied: ExchangeFacts = {
    status: "ok",
    retryable: true,
    parent_editable: true,
    follow_up_denied: true,
  }

  it("never says not sent for a sent exchange whose follow-up is denied", () => {
    renderSelectedExchange(denied, { active_can_resubmit: true })
    expect(composerCopy()).toBe(
      "This conversation can't be continued from this response because its saved context couldn't be verified. Retry or edit your message, or start a New chat.",
    )
    expect(composerCopy()).not.toContain("not sent")
    expect(screen.queryByText("This message was not sent.")).toBeNull()
  })

  it("offers Retry and Edit on a denied ok leaf and sends the resubmit", () => {
    const { transport, elementId } = renderSelectedExchange(denied, {
      active_can_resubmit: true,
    })
    expect(screen.getByRole("button", { name: "Edit message" })).toBeVisible()
    fireEvent.click(screen.getByRole("button", { name: "Retry message" }))
    expect(transport.sendMessageResubmit).toHaveBeenCalledWith(
      elementId,
      0,
      "retry",
      expect.any(String),
    )
  })

  it("keeps a denied error leaf recoverable without calling it not sent", () => {
    renderSelectedExchange(
      { ...denied, status: "error", error_message: "boom" },
      { active_can_resubmit: true },
    )
    expect(composerCopy()).not.toContain("not sent")
    expect(screen.getByRole("button", { name: "Retry message" })).toBeVisible()
  })

  it("offers no recovery when the denied leaf cannot be resubmitted", () => {
    renderSelectedExchange(
      { ...denied, retryable: false, parent_editable: false },
      {},
    )
    expect(composerCopy()).toBe(
      "This conversation can be viewed but not continued from this response because its saved context couldn't be verified. Start a New chat to continue chatting.",
    )
    expect(screen.queryByRole("button", { name: "Retry message" })).toBeNull()
  })

  it("keeps explicit reasons authoritative over denied-leaf copy", () => {
    renderSelectedExchange(denied, { active_read_only_reason: "interrupted" })
    expect(composerCopy()).toBe(INTERRUPTED_COPY)
  })

  it("keeps not-sent copy for an error row that failed preparation", () => {
    renderSelectedExchange(
      {
        status: "error",
        retryable: true,
        parent_editable: true,
        preparation_failed: true,
        error_message: "Message not sent.",
      },
      { active_can_resubmit: true },
    )
    expect(composerCopy()).toBe(NOT_SENT_COPY)
    expect(screen.getByText("This message was not sent.")).toBeVisible()
  })

  it("keeps unavailable-model copy for an unreasoned non-cancelled row", () => {
    renderSelectedExchange(
      { status: "ok", retryable: false, parent_editable: true },
      {},
    )
    expect(composerCopy()).toBe(READ_ONLY_COPY)
  })

  it("keeps unavailable-model copy for an unreasoned error row while draining", () => {
    renderSelectedExchange(
      {
        status: "error",
        retryable: false,
        parent_editable: true,
        preparation_failed: true,
      },
      {},
    )
    expect(composerCopy()).toBe(READ_ONLY_COPY)
  })

  it("keeps explicit reasons authoritative even on a cancelled row", () => {
    renderSelectedExchange(cancelled, {
      active_read_only_reason: "interrupted",
    })
    expect(composerCopy()).toBe(INTERRUPTED_COPY)
    cleanup()
    renderSelectedExchange(cancelled, {
      active_read_only_reason: "app_restore_failed",
    })
    expect(composerCopy()).toBe(APP_RESTORE_COPY)
    cleanup()
    renderSelectedExchange(cancelled, {
      active_read_only_reason: "model_unavailable",
    })
    expect(composerCopy()).toBe(READ_ONLY_COPY)
  })

  it("does not apply a stale earlier cancelled row once a later row is selected", () => {
    const transport = createMockTransport()
    const elementId = renderChat(transport)
    act(() => {
      transport.fire(elementId, {
        type: "message",
        message: {
          role: "user",
          segments: [{ content: "first", content_type: "markdown" }],
        },
      })
      transport.fire(elementId, {
        type: "message",
        message: {
          role: "user",
          segments: [{ content: "second", content_type: "markdown" }],
        },
      })
      transport.fire(elementId, {
        type: "update_exchange_metadata",
        data: {
          0: cancelled,
          1: { status: "ok", retryable: false, parent_editable: true },
        },
      })
    })
    fireHistoryUpdate(transport, elementId, { active_read_only: true })
    expect(composerCopy()).toBe(READ_ONLY_COPY)
  })
})
