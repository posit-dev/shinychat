import { afterEach, describe, expect, it, vi } from "vitest"
import type { ConversationMeta } from "../../src/transport/types"
import * as uuidUtils from "../../src/utils/uuid"
import {
  acquireHistoryStore,
  getHistoryStore,
  isHistorySubmissionBlocked,
  resetHistoryStoreRegistryForTests,
} from "../../src/chat/historyStore"
import { createMockTransport } from "../helpers/mocks"

const conversations: ConversationMeta[] = [
  {
    id: "first",
    title: "First conversation",
    created_at: "2026-08-18T09:00:00.000Z",
    updated_at: "2026-08-18T10:00:00.000Z",
  },
]

afterEach(() => {
  vi.useRealTimers()
  resetHistoryStoreRegistryForTests()
  vi.restoreAllMocks()
})

/** Records the `shiny:client-message` events Shiny's listener would see. */
function recordClientMessages() {
  const events: Array<{
    headline?: string
    message: string
    status?: string
  }> = []
  const listener = (event: Event) => {
    events.push((event as CustomEvent).detail)
  }
  document.addEventListener("shiny:client-message", listener)
  return {
    events,
    stop: () => document.removeEventListener("shiny:client-message", listener),
  }
}

describe("historyStore", () => {
  it("replays the latest snapshot to late readers", () => {
    const registration = acquireHistoryStore("chat", createMockTransport())
    registration.store.updateHistory({
      enabled: true,
      conversations,
      activeId: "first",
    })
    registration.store.setBusy(true)

    const lateStore = getHistoryStore("chat")

    expect(lateStore).toBe(registration.store)
    expect(lateStore.getSnapshot()).toMatchObject({
      initialized: true,
      enabled: true,
      conversations,
      activeId: "first",
      busy: true,
    })
  })

  it("notifies every subscriber only when its snapshot changes", () => {
    const store = getHistoryStore("chat")
    const first = vi.fn()
    const second = vi.fn()
    const unsubscribeFirst = store.subscribe(first)
    const unsubscribeSecond = store.subscribe(second)

    const before = store.getSnapshot()
    store.setBusy(false)
    expect(store.getSnapshot()).toBe(before)
    expect(first).not.toHaveBeenCalled()
    expect(second).not.toHaveBeenCalled()

    store.updateHistory({
      enabled: true,
      conversations,
      activeId: "first",
    })
    expect(first).toHaveBeenCalledTimes(1)
    expect(second).toHaveBeenCalledTimes(1)

    const afterHistory = store.getSnapshot()
    store.updateHistory({
      enabled: true,
      conversations: [{ ...conversations[0]! }],
      activeId: "first",
    })
    expect(store.getSnapshot()).toBe(afterHistory)
    expect(first).toHaveBeenCalledTimes(1)
    expect(second).toHaveBeenCalledTimes(1)

    store.setBusy(true)
    expect(first).toHaveBeenCalledTimes(2)
    expect(second).toHaveBeenCalledTimes(2)

    unsubscribeFirst()
    unsubscribeSecond()
  })

  it("tracks readOnly from history updates, defaulting to writable", () => {
    const store = getHistoryStore("chat")
    expect(store.getSnapshot().readOnly).toBe(false)

    store.updateHistory({
      enabled: true,
      conversations,
      activeId: "first",
      readOnly: true,
    })
    expect(store.getSnapshot().readOnly).toBe(true)

    // setBusy (streaming/transition state) never touches the flag.
    store.setBusy(true)
    expect(store.getSnapshot().readOnly).toBe(true)
    store.setBusy(false)

    // An update without the flag clears it (older servers stay writable).
    store.updateHistory({ enabled: true, conversations, activeId: "first" })
    expect(store.getSnapshot().readOnly).toBe(false)
  })

  it("publishes an explanation change while already read-only", () => {
    const store = getHistoryStore("chat")
    store.updateHistory({
      enabled: true,
      conversations,
      activeId: "first",
      readOnly: true,
      readOnlyReason: "model_unavailable",
    })
    const listener = vi.fn()
    store.subscribe(listener)
    store.updateHistory({
      enabled: true,
      conversations,
      activeId: "first",
      readOnly: true,
      readOnlyReason: "app_restore_failed",
    })
    expect(listener).toHaveBeenCalledOnce()
    expect(store.getSnapshot().readOnlyReason).toBe("app_restore_failed")
  })

  it("isolates histories by resolved chat id", () => {
    const one = getHistoryStore("one")
    const two = getHistoryStore("two")

    one.updateHistory({ enabled: true, conversations, activeId: "first" })

    expect(two.getSnapshot()).toMatchObject({
      initialized: false,
      enabled: false,
      conversations: [],
      activeId: null,
      busy: false,
      connected: false,
    })
  })

  it("expects a history owner until the first authoritative history update", () => {
    const store = getHistoryStore("chat")

    store.expectHistory()
    const seededSnapshot = store.getSnapshot()
    expect(seededSnapshot).toMatchObject({
      initialized: false,
      enabled: false,
      conversations: [],
      activeId: null,
      holdsInputForServer: true,
      historyTransitionPending: null,
    })
    expect(isHistorySubmissionBlocked(seededSnapshot)).toBe(true)

    store.expectHistory()
    expect(store.getSnapshot()).toBe(seededSnapshot)

    store.updateHistory({
      enabled: true,
      conversations,
      activeId: "first",
    })
    expect(store.getSnapshot()).toMatchObject({
      initialized: true,
      enabled: true,
      holdsInputForServer: true,
      historyTransitionPending: null,
    })
    expect(isHistorySubmissionBlocked(store.getSnapshot())).toBe(false)
  })

  it("withdraws the expected-owner seed and clears a pending transition on a runtime update", () => {
    const store = getHistoryStore("chat")
    vi.spyOn(uuidUtils, "uuid").mockReturnValue("seed-pending")

    store.expectHistory()
    expect(store.beginEditTransition()).toBe("seed-pending")
    expect(isHistorySubmissionBlocked(store.getSnapshot())).toBe(true)

    store.updateHistory({
      enabled: false,
      conversations: [],
      activeId: null,
    })

    expect(store.getSnapshot()).toMatchObject({
      initialized: true,
      enabled: false,
      conversations: [],
      activeId: null,
      holdsInputForServer: false,
      historyTransitionPending: null,
    })
    expect(isHistorySubmissionBlocked(store.getSnapshot())).toBe(false)
  })

  it("keeps busy state consistent and blocks unsafe actions", () => {
    const transport = createMockTransport()
    const registration = acquireHistoryStore("chat", transport)

    registration.store.actions.select("first")
    registration.store.actions.create()
    registration.store.actions.rename("first", "Renamed")
    registration.store.actions.delete("first")
    expect(transport.sendHistorySelect).toHaveBeenCalledWith("chat", "first")
    expect(transport.sendHistoryNew).toHaveBeenCalledWith("chat")
    expect(transport.sendHistoryRename).toHaveBeenCalledWith(
      "chat",
      "first",
      "Renamed",
    )
    expect(transport.sendHistoryDelete).toHaveBeenCalledWith("chat", "first")

    registration.store.setBusy(true)
    registration.store.actions.select("second")
    registration.store.actions.create()
    registration.store.actions.rename("second", "Nope")
    registration.store.actions.delete("second")
    expect(transport.sendHistorySelect).toHaveBeenCalledTimes(1)
    expect(transport.sendHistoryNew).toHaveBeenCalledTimes(1)
    expect(transport.sendHistoryRename).toHaveBeenCalledTimes(1)
    expect(transport.sendHistoryDelete).toHaveBeenCalledTimes(1)
  })

  it("clears pending transitions whenever history ownership is withdrawn", () => {
    const transport = createMockTransport()
    const registration = acquireHistoryStore("chat", transport)
    const requestId = vi
      .spyOn(uuidUtils, "uuid")
      .mockReturnValue("request-pending")

    registration.store.updateHistory({
      enabled: true,
      conversations,
      activeId: "first",
    })
    registration.store.actions.create()
    expect(requestId).toHaveBeenCalledOnce()
    expect(registration.store.getSnapshot().historyTransitionPending).toBe(
      "request-pending",
    )

    // A same-ownership update keeps the pending transition.
    registration.store.updateHistory({
      enabled: true,
      conversations,
      activeId: "first",
    })
    expect(registration.store.getSnapshot()).toMatchObject({
      holdsInputForServer: true,
      historyTransitionPending: "request-pending",
    })

    // Withdrawing history ownership releases it.
    registration.store.updateHistory({
      enabled: false,
      conversations,
      activeId: "first",
    })
    expect(registration.store.getSnapshot()).toMatchObject({
      holdsInputForServer: false,
      historyTransitionPending: null,
    })

    // Regaining ownership allows a fresh transition...
    registration.store.updateHistory({
      enabled: true,
      conversations,
      activeId: "first",
    })
    expect(registration.store.beginEditTransition()).toBe("request-pending")
    expect(registration.store.getSnapshot().historyTransitionPending).toBe(
      "request-pending",
    )

    // ...which a later withdrawal invalidates, including its projection.
    registration.store.updateHistory({
      enabled: false,
      conversations,
      activeId: "first",
    })
    expect(registration.store.getSnapshot()).toMatchObject({
      holdsInputForServer: false,
      historyTransitionPending: null,
    })
    expect(registration.store.acceptEditProjection("request-pending")).toBe(
      false,
    )

    // Without an owner, New/Delete take the legacy path with no transition.
    registration.store.actions.create()
    expect(transport.sendHistoryNew).toHaveBeenLastCalledWith("chat")
    expect(registration.store.getSnapshot().historyTransitionPending).toBeNull()
    expect(registration.store.beginEditTransition()).toBeNull()
  })

  it("uses a history owner for every New/Delete/edit/navigation transition", () => {
    const transport = createMockTransport()
    const registration = acquireHistoryStore("chat", transport)
    const requestIds = vi
      .spyOn(uuidUtils, "uuid")
      .mockReturnValueOnce("v2-new")
      .mockReturnValueOnce("v2-edit")
      .mockReturnValueOnce("v2-navigation")
      .mockReturnValueOnce("v2-delete")

    registration.store.updateHistory({
      enabled: true,
      conversations,
      activeId: "first",
    })
    registration.store.actions.create()
    expect(transport.sendHistoryNew).toHaveBeenCalledWith("chat", "v2-new")
    registration.store.completeHistoryTransition("v2-new")

    expect(registration.store.beginEditTransition()).toBe("v2-edit")
    expect(registration.store.getSnapshot().historyTransitionPending).toBe(
      "v2-edit",
    )
    registration.store.completeHistoryTransition("v2-edit")
    expect(registration.store.beginNavigationTransition()).toBe("v2-navigation")

    registration.store.actions.select("first")
    registration.store.actions.rename("first", "Blocked")
    registration.store.actions.create()
    registration.store.actions.delete("first")
    expect(transport.sendHistorySelect).not.toHaveBeenCalled()
    expect(transport.sendHistoryRename).not.toHaveBeenCalled()
    expect(transport.sendHistoryNew).toHaveBeenCalledTimes(1)
    expect(transport.sendHistoryDelete).not.toHaveBeenCalled()

    registration.store.completeHistoryTransition("v2-navigation")
    // Only the active conversation correlates its delete; any other
    // conversation is sent without a request ID and stores no marker.
    registration.store.actions.delete("other")
    expect(transport.sendHistoryDelete).toHaveBeenCalledWith("chat", "other")
    expect(registration.store.getSnapshot().historyTransitionPending).toBeNull()

    registration.store.actions.delete("first")
    expect(transport.sendHistoryDelete).toHaveBeenLastCalledWith(
      "chat",
      "first",
      "v2-delete",
    )
    expect(registration.store.getSnapshot().historyTransitionPending).toBe(
      "v2-delete",
    )
  })

  it("accepts only the matching edit projection and keeps mutation busy", () => {
    const registration = acquireHistoryStore("chat", createMockTransport())
    vi.spyOn(uuidUtils, "uuid").mockReturnValue("edit-request")
    registration.store.updateHistory({
      enabled: true,
      conversations,
      activeId: "first",
    })

    expect(registration.store.beginEditTransition()).toBe("edit-request")
    expect(registration.store.acceptEditProjection("stale")).toBe(false)
    expect(registration.store.getSnapshot().busy).toBe(false)
    expect(registration.store.acceptEditProjection("edit-request")).toBe(true)
    expect(registration.store.acceptEditProjection("edit-request")).toBe(false)
    expect(registration.store.getSnapshot().busy).toBe(true)

    registration.store.completeHistoryTransition("stale")
    expect(registration.store.getSnapshot().historyTransitionPending).toBe(
      "edit-request",
    )
    registration.store.completeHistoryTransition("edit-request")
    expect(registration.store.getSnapshot().historyTransitionPending).toBeNull()
  })

  it("withdraws incomplete-position recovery when the server omits the capability", () => {
    const store = getHistoryStore("chat")
    store.updateHistory({
      enabled: true,
      conversations,
      activeId: "first",
      readOnly: true,
      canResubmit: true,
    })
    expect(store.getSnapshot().canResubmit).toBe(true)
    store.updateHistory({
      enabled: true,
      conversations,
      activeId: "first",
      readOnly: true,
      readOnlyReason: "model_unavailable",
    })
    expect(store.getSnapshot().canResubmit).toBe(false)
  })

  it("uses remount-safe UUIDs so stale completions cannot release a new transition", async () => {
    const requestIds = vi
      .spyOn(uuidUtils, "uuid")
      .mockReturnValueOnce("request-before-remount")
      .mockReturnValueOnce("request-after-remount")
    const first = acquireHistoryStore("chat", createMockTransport())
    first.store.updateHistory({
      enabled: true,
      conversations,
      activeId: "first",
    })
    first.store.actions.create()
    expect(first.store.getSnapshot().historyTransitionPending).toBe(
      "request-before-remount",
    )

    first.release()
    await Promise.resolve()

    const second = acquireHistoryStore("chat", createMockTransport())
    expect(second.store).not.toBe(first.store)
    second.store.updateHistory({
      enabled: true,
      conversations,
      activeId: "first",
    })
    second.store.actions.create()
    expect(requestIds).toHaveBeenCalledTimes(2)

    second.store.completeHistoryTransition("request-before-remount")
    expect(second.store.getSnapshot().historyTransitionPending).toBe(
      "request-after-remount",
    )
  })

  it("replaces transport after release and rejects concurrent conflicts", () => {
    const firstTransport = createMockTransport()
    const secondTransport = createMockTransport()
    const first = acquireHistoryStore("chat", firstTransport)

    expect(() => acquireHistoryStore("chat", secondTransport)).toThrow(
      /different ChatTransport/,
    )

    first.release()
    const second = acquireHistoryStore("chat", secondTransport)
    second.store.actions.create()

    expect(secondTransport.sendHistoryNew).toHaveBeenCalledWith("chat")
  })

  it("retains replayed data with detached no-op actions until reacquisition", async () => {
    const firstTransport = createMockTransport()
    const registration = acquireHistoryStore("chat", firstTransport)
    registration.store.updateHistory({
      enabled: true,
      conversations,
      activeId: "first",
    })
    const subscriber = vi.fn()
    const unsubscribe = registration.store.subscribe(subscriber)

    registration.release()
    const retained = getHistoryStore("chat")
    expect(retained).toBe(registration.store)
    expect(retained.getSnapshot()).toMatchObject({
      initialized: true,
      enabled: true,
      conversations,
      activeId: "first",
      connected: false,
    })

    expect(() => {
      retained.actions.select("first")
      retained.actions.create()
      retained.actions.rename("first", "Renamed")
      retained.actions.delete("first")
    }).not.toThrow()
    expect(firstTransport.sendHistorySelect).not.toHaveBeenCalled()
    expect(firstTransport.sendHistoryNew).not.toHaveBeenCalled()
    expect(firstTransport.sendHistoryRename).not.toHaveBeenCalled()
    expect(firstTransport.sendHistoryDelete).not.toHaveBeenCalled()
    expect(subscriber).toHaveBeenCalledTimes(1)

    const secondTransport = createMockTransport()
    const replacement = acquireHistoryStore("chat", secondTransport)
    expect(replacement.store).toBe(retained)
    expect(retained.getSnapshot().connected).toBe(true)
    retained.actions.rename("first", "Renamed")
    expect(secondTransport.sendHistoryRename).toHaveBeenCalledWith(
      "chat",
      "first",
      "Renamed",
    )

    replacement.release()
    unsubscribe()
    await Promise.resolve()
    expect(getHistoryStore("chat")).not.toBe(retained)
  })

  describe("uninitialized-history diagnostic warning", () => {
    it("warns once through the client-message path after five seconds", () => {
      vi.useFakeTimers()
      const recorder = recordClientMessages()
      try {
        const store = getHistoryStore("my-chat")

        store.expectHistory()
        const seeded = store.getSnapshot()
        expect(isHistorySubmissionBlocked(seeded)).toBe(true)

        vi.advanceTimersByTime(4999)
        expect(recorder.events).toHaveLength(0)

        vi.advanceTimersByTime(1)
        expect(recorder.events).toHaveLength(1)
        const event = recorder.events[0]!
        expect(event.status).toBe("warning")
        expect(event.message).toContain('"my-chat"')
        expect(event.message).toContain(
          "still waiting for the server to initialize chat history",
        )
        // Suggestion is conditional on an app-managed loop, with both
        // language examples, and never claims the server is absent.
        expect(event.message).toContain("chat_ui(history = FALSE)")
        expect(event.message).toContain("chat_ui(history = False)")
        expect(event.message).toContain("may still be starting up")

        // One-shot: no repeat however long the chat keeps waiting.
        vi.advanceTimersByTime(60000)
        expect(recorder.events).toHaveLength(1)

        // Diagnostic only: the snapshot object is untouched, so neither
        // admission nor the composer state changed.
        expect(store.getSnapshot()).toBe(seeded)
        expect(isHistorySubmissionBlocked(store.getSnapshot())).toBe(true)
      } finally {
        recorder.stop()
        vi.useRealTimers()
      }
    })

    it("uses an unnamed-chat fallback when the element has no id", () => {
      vi.useFakeTimers()
      const recorder = recordClientMessages()
      try {
        const store = getHistoryStore("")
        store.expectHistory()
        vi.advanceTimersByTime(5000)
        expect(recorder.events).toHaveLength(1)
        expect(recorder.events[0]!.message).toMatch(/^This chat /)
      } finally {
        recorder.stop()
        vi.useRealTimers()
      }
    })

    it("cancels the warning on the first history_update, enabled or disabled", () => {
      vi.useFakeTimers()
      const recorder = recordClientMessages()
      try {
        const enabled = getHistoryStore("enabled-chat")
        enabled.expectHistory()
        enabled.updateHistory({
          enabled: true,
          conversations,
          activeId: "first",
        })

        const disabled = getHistoryStore("disabled-chat")
        disabled.expectHistory()
        disabled.updateHistory({
          enabled: false,
          conversations: [],
          activeId: null,
        })

        // A later re-seed cannot happen (initialized now stands), and the
        // cancelled timers never fire.
        vi.advanceTimersByTime(60000)
        expect(recorder.events).toHaveLength(0)
        expect(enabled.getSnapshot().initialized).toBe(true)
        expect(disabled.getSnapshot().initialized).toBe(true)
      } finally {
        recorder.stop()
        vi.useRealTimers()
      }
    })

    it("cancels the warning when the store is torn down with its element", async () => {
      vi.useFakeTimers()
      const recorder = recordClientMessages()
      try {
        const registration = acquireHistoryStore("chat", createMockTransport())
        registration.store.expectHistory()

        // Element unmount: ChatApp releases the owner and its subscription
        // leaves no listeners, so the registry deletes the store.
        registration.release()
        await Promise.resolve()

        vi.advanceTimersByTime(60000)
        expect(recorder.events).toHaveLength(0)
      } finally {
        recorder.stop()
        vi.useRealTimers()
      }
    })

    it("never arms the warning for a chat without the history expectation", () => {
      vi.useFakeTimers()
      const recorder = recordClientMessages()
      try {
        const store = getHistoryStore("legacy-chat")
        const before = store.getSnapshot()

        vi.advanceTimersByTime(60000)
        expect(recorder.events).toHaveLength(0)
        expect(store.getSnapshot()).toBe(before)
      } finally {
        recorder.stop()
        vi.useRealTimers()
      }
    })
  })
})
