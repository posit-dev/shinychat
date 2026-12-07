import { describe, it, expect, vi, beforeEach, afterEach } from "vitest"
import { ShinyTransport } from "../../src/transport/shiny-transport"
import {
  isValidEnvelope,
  type ChatAction,
  type ShinyChatEnvelope,
} from "../../src/transport/types"
import { installShinyWindowStub } from "../helpers/mocks"

function makeEnvelope(
  action: ChatAction,
  overrides: Partial<ShinyChatEnvelope> = {},
): ShinyChatEnvelope {
  return { id: "chat1", action, ...overrides }
}

// ---------------------------------------------------------------------------
// isValidEnvelope unit tests
// ---------------------------------------------------------------------------

describe("isValidEnvelope", () => {
  it("accepts a well-formed envelope", () => {
    expect(isValidEnvelope({ id: "chat1", action: { type: "clear" } })).toBe(
      true,
    )
  })

  it("rejects null", () => {
    expect(isValidEnvelope(null)).toBe(false)
  })

  it("rejects missing id", () => {
    expect(isValidEnvelope({ action: { type: "clear" } })).toBe(false)
  })

  it("rejects non-string id", () => {
    expect(isValidEnvelope({ id: 123, action: { type: "clear" } })).toBe(false)
  })

  it("rejects missing action", () => {
    expect(isValidEnvelope({ id: "chat1" })).toBe(false)
  })

  it("rejects action without type", () => {
    expect(isValidEnvelope({ id: "chat1", action: { content: "x" } })).toBe(
      false,
    )
  })

  it("rejects non-string action.type", () => {
    expect(isValidEnvelope({ id: "chat1", action: { type: 42 } })).toBe(false)
  })
})

// ---------------------------------------------------------------------------
// ShinyTransport integration tests
// ---------------------------------------------------------------------------

describe("ShinyTransport", () => {
  // Capture handlers registered via addCustomMessageHandler
  let handlers: Record<string, (payload: unknown) => void | Promise<void>>

  beforeEach(() => {
    installShinyWindowStub()
    handlers = {}
    ;(
      window.Shiny!.addCustomMessageHandler as ReturnType<typeof vi.fn>
    ).mockImplementation(
      (name: string, handler: (payload: unknown) => void) => {
        handlers[name] = handler
      },
    )
  })

  it("sends request IDs only for marked history transitions", () => {
    const transport = new ShinyTransport()
    const setInputValue = vi.mocked(window.Shiny!.setInputValue!)

    transport.sendHistoryNew("chat", "request-new")
    transport.sendHistoryDelete("chat", "active", "request-delete")

    expect(setInputValue).toHaveBeenNthCalledWith(
      1,
      "chat_history_new",
      expect.objectContaining({ requestId: "request-new" }),
      { priority: "event" },
    )
    expect(setInputValue).toHaveBeenNthCalledWith(
      2,
      "chat_history_delete",
      expect.objectContaining({ id: "active", requestId: "request-delete" }),
      { priority: "event" },
    )
  })

  afterEach(() => {
    delete (window as unknown as Record<string, unknown>).__shinyChatTransport
  })

  function fire(envelope: ShinyChatEnvelope): Promise<void> {
    return Promise.resolve(handlers["shinyChatMessage"]!(envelope))
  }

  // -------------------------------------------------------------------------
  // Pending-message queue
  // -------------------------------------------------------------------------

  describe("pending-message queue", () => {
    it("queues messages that arrive before a listener and flushes on registration", async () => {
      const transport = new ShinyTransport()
      const envelope = makeEnvelope({
        type: "message",
        message: {
          role: "assistant",
          segments: [{ content: "queued", content_type: "markdown" }],
        },
      })
      await fire(envelope)

      const received: unknown[] = []
      transport.onMessage("chat1", (action) => received.push(action))

      expect(received).toHaveLength(1)
      expect(received[0]).toMatchObject({ type: "message" })
    })

    it("delivers messages immediately when a listener is already registered", async () => {
      const transport = new ShinyTransport()
      const received: unknown[] = []
      transport.onMessage("chat1", (action) => received.push(action))

      const envelope = makeEnvelope({
        type: "message",
        message: {
          role: "assistant",
          segments: [{ content: "live", content_type: "markdown" }],
        },
      })
      await fire(envelope)

      expect(received).toHaveLength(1)
      expect(received[0]).toMatchObject({ type: "message" })
    })

    it("flushes queued messages to a replacement listener after unsubscribe", async () => {
      const transport = new ShinyTransport()

      // Register then immediately unsubscribe
      const unsub = transport.onMessage("chat1", () => {})
      unsub()

      // Fire a message — no active listener, so it goes to pending
      const envelope = makeEnvelope({
        type: "message",
        message: {
          role: "assistant",
          segments: [{ content: "stale", content_type: "markdown" }],
        },
      })
      await fire(envelope)

      // Register a new listener — should receive the queued message
      const received: unknown[] = []
      transport.onMessage("chat1", (action) => received.push(action))
      expect(received).toHaveLength(1)
      expect(received[0]).toMatchObject({ type: "message" })
    })
  })

  // -------------------------------------------------------------------------
  // Listener lifecycle
  // -------------------------------------------------------------------------

  describe("listener lifecycle", () => {
    it("routes messages to the correct listener by ID", async () => {
      const transport = new ShinyTransport()
      const receivedA: unknown[] = []
      const receivedB: unknown[] = []

      transport.onMessage("chatA", (a) => receivedA.push(a))
      transport.onMessage("chatB", (a) => receivedB.push(a))

      await fire({ id: "chatA", action: { type: "clear" } })

      expect(receivedA).toHaveLength(1)
      expect(receivedA[0]).toEqual({ type: "clear" })
      expect(receivedB).toHaveLength(0)
    })

    it("stops delivering messages after unsubscribe", async () => {
      const transport = new ShinyTransport()
      const received: unknown[] = []
      const unsub = transport.onMessage("chat1", (a) => received.push(a))

      unsub()

      await fire({ id: "chat1", action: { type: "clear" } })

      // Message went to pending (no active listeners); received stays empty
      expect(received).toHaveLength(0)
    })
  })

  describe("envelope validation", () => {
    // Helper that accepts unknown to test malformed envelopes
    function fireRaw(payload: unknown): Promise<void> {
      return Promise.resolve(handlers["shinyChatMessage"]!(payload))
    }

    it("drops envelope with missing id and logs warning", async () => {
      const transport = new ShinyTransport()
      const received: unknown[] = []
      transport.onMessage("chat1", (a) => received.push(a))

      const warnSpy = vi.spyOn(console, "warn").mockImplementation(() => {})
      await fireRaw({ action: { type: "clear" } })

      expect(warnSpy).toHaveBeenCalledWith(
        expect.stringContaining("shinychat"),
        expect.anything(),
      )
      expect(received).toHaveLength(0)
      warnSpy.mockRestore()
    })

    it("drops envelope with missing action and logs warning", async () => {
      const transport = new ShinyTransport()
      const received: unknown[] = []
      transport.onMessage("chat1", (a) => received.push(a))

      const warnSpy = vi.spyOn(console, "warn").mockImplementation(() => {})
      await fireRaw({ id: "chat1" })

      expect(warnSpy).toHaveBeenCalledWith(
        expect.stringContaining("shinychat"),
        expect.anything(),
      )
      expect(received).toHaveLength(0)
      warnSpy.mockRestore()
    })

    it("drops envelope where action has no type and logs warning", async () => {
      const transport = new ShinyTransport()
      const received: unknown[] = []
      transport.onMessage("chat1", (a) => received.push(a))

      const warnSpy = vi.spyOn(console, "warn").mockImplementation(() => {})
      await fireRaw({ id: "chat1", action: { content: "hello" } })

      expect(warnSpy).toHaveBeenCalledWith(
        expect.stringContaining("shinychat"),
        expect.anything(),
      )
      expect(received).toHaveLength(0)
      warnSpy.mockRestore()
    })

    it("drops null envelope and logs warning", async () => {
      const transport = new ShinyTransport()
      const received: unknown[] = []
      transport.onMessage("chat1", (a) => received.push(a))

      const warnSpy = vi.spyOn(console, "warn").mockImplementation(() => {})
      await fireRaw(null)

      expect(warnSpy).toHaveBeenCalledWith(
        expect.stringContaining("shinychat"),
        expect.anything(),
      )
      expect(received).toHaveLength(0)
      warnSpy.mockRestore()
    })
  })

  describe("sendSlashCommand", () => {
    it("carries the optimistic row ID for normal and slash inputs", () => {
      const transport = new ShinyTransport()
      transport.sendInput("chat1", {
        text: "hi",
        attachments: [],
        client_message_id: "normal-A",
      })
      expect(window.Shiny!.setInputValue).toHaveBeenLastCalledWith(
        "chat1:shinychat.userInput",
        expect.objectContaining({ client_message_id: "normal-A" }),
        { priority: "event" },
      )
      transport.sendSlashCommand("chat1", "help", "args", true, "slash-A")
      expect(window.Shiny!.setInputValue).toHaveBeenLastCalledWith(
        "chat1",
        {
          command: "help",
          userText: "args",
          echo: true,
          client_message_id: "slash-A",
        },
        { priority: "event" },
      )
    })

    it("calls setInputValue with id and { command, userText, echo } payload", () => {
      const transport = new ShinyTransport()
      transport.sendSlashCommand("chat1", "help", "some args", true)
      expect(window.Shiny?.setInputValue).toHaveBeenCalledWith(
        "chat1",
        { command: "help", userText: "some args", echo: true },
        { priority: "event" },
      )
    })

    it("does not throw when Shiny is unavailable", () => {
      const origShiny = window.Shiny
      delete (window as unknown as Record<string, unknown>).Shiny
      const transport = new ShinyTransport()
      expect(() =>
        transport.sendSlashCommand("chat1", "help", "", true),
      ).not.toThrow()
      ;(window as unknown as Record<string, unknown>).Shiny = origShiny
    })

    it("includes echo=false in the payload", () => {
      const transport = new ShinyTransport()
      transport.sendSlashCommand("chat1", "clear", "", false)
      expect(window.Shiny?.setInputValue).toHaveBeenCalledWith(
        "chat1",
        { command: "clear", userText: "", echo: false },
        { priority: "event" },
      )
    })
  })

  describe("sendInput", () => {
    it("sends a type-tagged composite to the user-input id", () => {
      const setInputValue = vi.fn()
      ;(window as unknown as Record<string, unknown>).Shiny = {
        setInputValue,
        addCustomMessageHandler: vi.fn(),
      }
      const transport = new ShinyTransport()

      transport.sendInput("chat_user_input", {
        text: "hello",
        attachments: [
          {
            mime: "image/png",
            data_url: "data:image/png;base64,AAA",
            name: "a.png",
            size: 0,
          },
        ],
      })

      // The composite passes through unchanged — size included, since the
      // server-side Attachment model carries it too. A seq nonce also rides
      // along.
      expect(setInputValue).toHaveBeenCalledWith(
        "chat_user_input:shinychat.userInput",
        expect.objectContaining({
          text: "hello",
          attachments: [
            {
              mime: "image/png",
              data_url: "data:image/png;base64,AAA",
              name: "a.png",
              size: 0,
            },
          ],
          seq: expect.any(Number),
        }),
        { priority: "event" },
      )
    })

    it("uses event priority and a changing nonce", () => {
      const transport = new ShinyTransport()

      transport.sendInput("chat", { text: "hi", attachments: [] })
      transport.sendInput("chat", { text: "hi", attachments: [] })

      const calls = (
        window.Shiny!.setInputValue as ReturnType<typeof vi.fn>
      ).mock.calls.filter((c: unknown[]) => c[0] === "chat:shinychat.userInput")

      expect(calls).toHaveLength(2)
      const [first, second] = calls as [unknown[], unknown[]]
      expect(first[2]).toEqual({ priority: "event" })
      expect(second[2]).toEqual({ priority: "event" })
      expect((first[1] as { seq: number }).seq).not.toEqual(
        (second[1] as { seq: number }).seq,
      )
    })
  })

  describe("sendMessageEdit", () => {
    it("calls setInputValue on `<id>_message_edit` with index and content", () => {
      const setInputValue = vi.fn()
      ;(window as unknown as Record<string, unknown>).Shiny = {
        setInputValue,
        addCustomMessageHandler: vi.fn(),
      }
      const transport = new ShinyTransport()

      transport.sendMessageEdit("chat1", 2, "edited text")

      expect(setInputValue).toHaveBeenCalledWith(
        "chat1_message_edit",
        expect.objectContaining({ index: 2, content: "edited text" }),
      )
    })

    it("does not throw when Shiny is unavailable", () => {
      const origShiny = window.Shiny
      delete (window as unknown as Record<string, unknown>).Shiny
      const transport = new ShinyTransport()
      expect(() => transport.sendMessageEdit("chat1", 0, "x")).not.toThrow()
      ;(window as unknown as Record<string, unknown>).Shiny = origShiny
    })

    it("includes attachments in the payload when provided", () => {
      const setInputValue = vi.fn()
      ;(window as unknown as Record<string, unknown>).Shiny = {
        setInputValue,
        addCustomMessageHandler: vi.fn(),
      }
      const transport = new ShinyTransport()

      transport.sendMessageEdit("chat1", 2, "edited text", [
        {
          mime: "image/png",
          data_url: "data:image/png;base64,AAA",
          name: "pic.png",
          size: 3,
        },
      ])

      expect(setInputValue).toHaveBeenCalledWith(
        "chat1_message_edit",
        expect.objectContaining({
          index: 2,
          content: "edited text",
          attachments: [
            {
              mime: "image/png",
              data_url: "data:image/png;base64,AAA",
              name: "pic.png",
              size: 3,
            },
          ],
        }),
      )
    })

    it("defaults attachments to an empty array when omitted", () => {
      const setInputValue = vi.fn()
      ;(window as unknown as Record<string, unknown>).Shiny = {
        setInputValue,
        addCustomMessageHandler: vi.fn(),
      }
      const transport = new ShinyTransport()

      transport.sendMessageEdit("chat1", 2, "edited text")

      expect(setInputValue).toHaveBeenCalledWith(
        "chat1_message_edit",
        expect.objectContaining({ attachments: [] }),
      )
    })

    it("includes an edit transition request ID when provided", () => {
      const setInputValue = vi.fn()
      ;(window as unknown as Record<string, unknown>).Shiny = {
        setInputValue,
        addCustomMessageHandler: vi.fn(),
      }
      const transport = new ShinyTransport()

      transport.sendMessageEdit("chat1", 2, "edited text", [], "request-id")

      expect(setInputValue).toHaveBeenCalledWith(
        "chat1_message_edit",
        expect.objectContaining({
          index: 2,
          content: "edited text",
          attachments: [],
          requestId: "request-id",
        }),
      )
    })
  })

  describe("sendMessageNavigate", () => {
    it("calls setInputValue on `<id>_message_navigate` with index and direction", () => {
      const setInputValue = vi.fn()
      ;(window as unknown as Record<string, unknown>).Shiny = {
        setInputValue,
        addCustomMessageHandler: vi.fn(),
      }
      const transport = new ShinyTransport()

      transport.sendMessageNavigate("chat1", 3, "next")

      expect(setInputValue).toHaveBeenCalledWith(
        "chat1_message_navigate",
        expect.objectContaining({ index: 3, direction: "next" }),
      )
    })

    it("includes a navigation transition request ID when provided", () => {
      const setInputValue = vi.fn()
      ;(window as unknown as Record<string, unknown>).Shiny = {
        setInputValue,
        addCustomMessageHandler: vi.fn(),
      }
      const transport = new ShinyTransport()

      transport.sendMessageNavigate("chat1", 3, "next", "request-id")

      expect(setInputValue).toHaveBeenCalledWith(
        "chat1_message_navigate",
        expect.objectContaining({
          index: 3,
          direction: "next",
          requestId: "request-id",
        }),
      )
    })

    it("does not throw when Shiny is unavailable", () => {
      const origShiny = window.Shiny
      delete (window as unknown as Record<string, unknown>).Shiny
      const transport = new ShinyTransport()
      expect(() =>
        transport.sendMessageNavigate("chat1", 0, "prev"),
      ).not.toThrow()
      ;(window as unknown as Record<string, unknown>).Shiny = origShiny
    })
  })

  describe("custom message handler contracts", () => {
    it("renders html dependencies before delivering a message action", async () => {
      const transport = new ShinyTransport()
      const received: unknown[] = []
      const order: string[] = []

      ;(
        window.Shiny!.renderDependenciesAsync as ReturnType<typeof vi.fn>
      ).mockImplementation(async () => {
        order.push("deps")
      })

      transport.onMessage("chat1", (action) => {
        order.push("listener")
        received.push(action)
      })

      await fire(
        makeEnvelope(
          {
            type: "message",
            message: {
              role: "assistant",
              segments: [{ content: "with deps", content_type: "markdown" }],
            },
          },
          { html_deps: [{ name: "x", version: "1.0.0", src: { href: "/" } }] },
        ),
      )

      expect(window.Shiny?.renderDependenciesAsync).toHaveBeenCalled()
      expect(received).toHaveLength(1)
      expect(order).toEqual(["deps", "listener"])
    })

    it("attaches artifact dependencies without rendering them in transport", async () => {
      const transport = new ShinyTransport()
      const received: ChatAction[] = []
      const deps = [{ name: "artifact-widget", version: "1.0.0" }]
      transport.onMessage("chat1", (action) => received.push(action))

      await fire(
        makeEnvelope(
          { type: "drawer_show", content: "<div>Artifact</div>" },
          { html_deps: deps },
        ),
      )
      await fire(
        makeEnvelope(
          { type: "drawer_update", content: "<div>Updated</div>" },
          { html_deps: deps },
        ),
      )

      expect(window.Shiny?.renderDependenciesAsync).not.toHaveBeenCalled()
      expect(received).toEqual([
        {
          type: "drawer_show",
          content: "<div>Artifact</div>",
          html_deps: deps,
        },
        {
          type: "drawer_update",
          content: "<div>Updated</div>",
          html_deps: deps,
        },
      ])
    })

    it("routes an action to the correct listener by ID", async () => {
      const transport = new ShinyTransport()
      const receivedA: unknown[] = []
      const receivedB: unknown[] = []

      transport.onMessage("chatA", (action) => receivedA.push(action))
      transport.onMessage("chatB", (action) => receivedB.push(action))

      await fire({ id: "chatA", action: { type: "remove_loading" } })

      expect(receivedA).toEqual([{ type: "remove_loading" }])
      expect(receivedB).toHaveLength(0)
    })
  })

  describe("showClientMessage", () => {
    it("delivers the payload to Shiny's window-level shiny:client-message listener", () => {
      // Shiny registers its listener on `window`; the event must bubble
      // out of `document` for Shiny to log it and feed the dev-mode
      // Shiny Client Console.
      const received: unknown[] = []
      const listener = (event: Event) => {
        received.push((event as CustomEvent).detail)
      }
      window.addEventListener("shiny:client-message", listener)
      try {
        new ShinyTransport().showClientMessage({
          status: "warning",
          message: "probe warning",
        })
      } finally {
        window.removeEventListener("shiny:client-message", listener)
      }

      expect(received).toEqual([
        { headline: "", message: "probe warning", status: "warning" },
      ])
    })
  })
})
