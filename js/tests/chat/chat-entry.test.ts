import {
  describe,
  it,
  expect,
  beforeAll,
  beforeEach,
  afterEach,
  vi,
} from "vitest"
import { act, waitFor } from "@testing-library/react"
import { installShinyWindowStub } from "../helpers/mocks"
import {
  getHistoryStore,
  isHistorySubmissionBlocked,
  type HistorySnapshot,
} from "../../src/chat/historyStore"

let parseShowThinkingAfterS: (value: string | null) => number
// The shared transport registers one `shinyChatMessage` handler when the entry
// module loads; tests call it directly to deliver server messages.
let shinyChatMessage: (envelope: unknown) => Promise<void> | void

beforeAll(async () => {
  installShinyWindowStub()
  ;({ parseShowThinkingAfterS } = await import("../../src/chat/chat-entry"))
  const registered = vi
    .mocked(window.Shiny!.addCustomMessageHandler)
    .mock.calls.find(([name]) => name === "shinyChatMessage")?.[1]
  if (!registered) throw new Error("shinyChatMessage handler not registered")
  shinyChatMessage = registered as typeof shinyChatMessage
})

beforeEach(() => {
  installShinyWindowStub()
})

// Deliver a complete message to a mounted chat the way the server does.
async function deliverMessage(
  id: string,
  role: "assistant" | "user",
  content: string,
  contentType: string = "markdown",
) {
  await act(async () => {
    await shinyChatMessage({
      id,
      action: {
        type: "message",
        message: {
          role,
          segments: [{ content, content_type: contentType }],
        },
      },
    })
  })
}

afterEach(async () => {
  await act(async () => {
    document.body.replaceChildren()
    // ChatContainerElement defers React unmount to distinguish removal from a
    // DOM move, then Tiptap defers Editor.destroy() by another timer tick.
    // Keep jsdom alive until both teardown stages have completed.
    await new Promise((resolve) => setTimeout(resolve, 5))
  })
})

describe("chat-entry custom element boot", () => {
  it("reads the history attribute before React mounts and leaves unmarked markup unseeded", async () => {
    const seeded = document.createElement("shiny-chat-container")
    seeded.setAttribute("id", "seeded-entry")
    seeded.setAttribute("data-shinychat-history", "")
    seeded.innerHTML =
      "<shiny-chat-messages></shiny-chat-messages><shiny-chat-input></shiny-chat-input>"

    const unseeded = document.createElement("shiny-chat-container")
    unseeded.setAttribute("id", "unseeded-entry")
    unseeded.innerHTML =
      "<shiny-chat-messages></shiny-chat-messages><shiny-chat-input></shiny-chat-input>"

    const snapshotsAtUnbind = new Map<string, HistorySnapshot>()
    const unbindAll = window.Shiny!.unbindAll as ReturnType<typeof vi.fn>
    unbindAll.mockImplementation((element: HTMLElement) => {
      if (element === seeded || element === unseeded) {
        snapshotsAtUnbind.set(
          element.id,
          getHistoryStore(element.id).getSnapshot(),
        )
      }
    })

    await act(async () => {
      document.body.append(seeded, unseeded)
    })

    expect(snapshotsAtUnbind.get("seeded-entry")).toMatchObject({
      initialized: false,
      enabled: false,
      conversations: [],
      activeId: null,
      holdsInputForServer: true,
      historyTransitionPending: null,
    })
    expect(snapshotsAtUnbind.get("unseeded-entry")).toMatchObject({
      initialized: false,
      holdsInputForServer: false,
    })
  })

  it("warns through shiny:client-message when marked history never initializes", async () => {
    const events: Array<{ message: string; status?: string }> = []
    const listener = (event: Event) => {
      events.push((event as CustomEvent).detail)
    }
    document.addEventListener("shiny:client-message", listener)

    const marked = document.createElement("shiny-chat-container")
    marked.setAttribute("id", "marked-chat")
    marked.setAttribute("data-shinychat-history", "")
    marked.innerHTML =
      "<shiny-chat-messages></shiny-chat-messages><shiny-chat-input></shiny-chat-input>"

    const legacy = document.createElement("shiny-chat-container")
    legacy.setAttribute("id", "legacy-chat")
    legacy.innerHTML =
      "<shiny-chat-messages></shiny-chat-messages><shiny-chat-input></shiny-chat-input>"

    vi.useFakeTimers()
    try {
      await act(async () => {
        document.body.append(marked, legacy)
      })
      expect(marked.querySelector("[role=textbox]")).not.toBeNull()

      const store = getHistoryStore("marked-chat")
      const seeded = store.getSnapshot()
      expect(isHistorySubmissionBlocked(seeded)).toBe(true)
      // The draft stays editable: no read-only block is rendered.
      expect(marked.querySelector(".shiny-chat-readonly-message")).toBeNull()

      await act(async () => {
        vi.advanceTimersByTime(4999)
      })
      expect(events).toHaveLength(0)
      await act(async () => {
        vi.advanceTimersByTime(1)
      })

      // The warning payload goes through the real transport path that
      // Shiny's `shiny:client-message` listener consumes.
      expect(events).toHaveLength(1)
      expect(events[0]!.status).toBe("warning")
      expect(events[0]!.message).toContain('"marked-chat"')
      expect(events[0]!.message).toContain(
        "still waiting for the server to initialize chat history",
      )
      // The unmarked legacy chat never warns.
      expect(JSON.stringify(events)).not.toContain("legacy-chat")

      // Diagnostic only: no admission or composer state changed.
      expect(store.getSnapshot()).toBe(seeded)
      expect(isHistorySubmissionBlocked(store.getSnapshot())).toBe(true)
      expect(marked.querySelector(".shiny-chat-readonly-message")).toBeNull()

      // Element teardown cancels the pending diagnostic; nothing fires
      // afterwards and the store leaves the registry.
      await act(async () => {
        marked.remove()
        legacy.remove()
        // The deferred teardown timer, then Tiptap's destroy deferral.
        vi.advanceTimersByTime(100)
      })
      await act(async () => {
        await Promise.resolve()
      })
      await act(async () => {
        vi.advanceTimersByTime(60000)
      })
      expect(events).toHaveLength(1)
    } finally {
      document.removeEventListener("shiny:client-message", listener)
      vi.useRealTimers()
    }
  })

  it("caps raw thinking delays at one minute", () => {
    expect(parseShowThinkingAfterS("61")).toBe(60)
  })

  it.each([-1, 10])(
    "hides thinking with show-thinking-after-s=%i",
    async (showAfter) => {
      const host = document.createElement("shiny-chat-container")
      host.setAttribute("id", "thinking-entry")
      host.setAttribute("show-thinking-after-s", String(showAfter))
      host.innerHTML = `
        <shiny-chat-messages></shiny-chat-messages>
        <shiny-chat-input></shiny-chat-input>
      `

      await act(async () => {
        document.body.appendChild(host)
      })

      await waitFor(() => {
        expect(host.querySelector('[role="textbox"]')).not.toBeNull()
      })
      await deliverMessage(
        "thinking-entry",
        "assistant",
        "Reasoning",
        "thinking",
      )
      expect(host.querySelector(".shiny-chat-thinking")).toBeNull()
      expect(host.textContent).not.toContain("Reasoning")
    },
  )

  it("honors a live show-history preference from server markup", async () => {
    const host = document.createElement("shiny-chat-container")
    host.setAttribute("id", "history-entry")
    host.setAttribute("show-history", "false")
    host.innerHTML = `
      <shiny-chat-messages></shiny-chat-messages>
      <shiny-chat-input></shiny-chat-input>
    `

    await act(async () => {
      document.body.appendChild(host)
    })

    await waitFor(() => {
      expect(host.querySelector('[role="textbox"]')).not.toBeNull()
    })
    expect(host.querySelector(".shiny-chat-history-trigger")).toBeNull()

    await act(async () => {
      host.removeAttribute("show-history")
    })

    // History starts disabled until the server publishes its first snapshot,
    // but the live attribute update must retain a mounted chat without error.
    expect(host.querySelector('[role="textbox"]')).not.toBeNull()
  })

  it("boots from server-rendered HTML using child input attributes", async () => {
    const host = document.createElement("shiny-chat-container")
    host.setAttribute("id", "chat-entry-test")
    host.setAttribute(
      "icon-assistant",
      '<span class="assistant-icon">assistant</span>',
    )
    host.innerHTML = `
      <shiny-chat-messages></shiny-chat-messages>
      <shiny-chat-input
        id="server-input-id"
        placeholder="Server placeholder"
      ></shiny-chat-input>
    `

    await act(async () => {
      document.body.appendChild(host)
    })

    await waitFor(() => {
      expect(host.querySelector('[role="textbox"]')).not.toBeNull()
    })

    const editorWrapper = host.querySelector(
      "#server-input-id",
    ) as HTMLElement | null
    expect(editorWrapper).toBeTruthy()
    expect(editorWrapper?.id).toBe("server-input-id")
    const emptyParagraph = host.querySelector('[role="textbox"]')
    expect(emptyParagraph?.getAttribute("data-placeholder")).toBe(
      "Server placeholder",
    )

    await deliverMessage(
      "chat-entry-test",
      "assistant",
      "Hello from the server",
    )
    await deliverMessage("chat-entry-test", "user", "User reply")
    expect(host.textContent).toContain("Hello from the server")
    expect(host.textContent).toContain("User reply")
    expect(host.querySelector(".assistant-icon")).not.toBeNull()

    expect(window.Shiny?.unbindAll).toHaveBeenCalledWith(host)
  })

  it("seeds and preserves an initial artifact from server markup", async () => {
    const host = document.createElement("shiny-chat-container")
    host.setAttribute("id", "artifact-entry")
    host.innerHTML = `
      <shiny-chat-messages></shiny-chat-messages>
      <shiny-chat-input></shiny-chat-input>
      <shiny-chat-drawer title="Preview" width="32rem" open resizable="false">
        <input value="Preserved artifact">
        <script data-drawer-dependency>window.__artifact = true</script>
      </shiny-chat-drawer>
    `
    const initialInput = host.querySelector(
      "shiny-chat-drawer input",
    ) as HTMLInputElement
    const initialDependency = host.querySelector(
      "shiny-chat-drawer script",
    ) as HTMLScriptElement
    let artifactWasPresentAtUnbind = false
    const unbindAll = window.Shiny!.unbindAll as ReturnType<typeof vi.fn>
    unbindAll.mockImplementation((element: HTMLElement) => {
      if (element === host) {
        artifactWasPresentAtUnbind = element.contains(initialInput)
      }
    })

    await act(async () => {
      document.body.appendChild(host)
    })

    await waitFor(() => {
      expect(host.querySelector(".shiny-chat-drawer")).not.toBeNull()
    })

    const panel = host.querySelector(".shiny-chat-drawer") as HTMLElement | null
    expect(panel).not.toBeNull()
    expect(panel?.hidden).toBe(false)
    expect(panel?.style.getPropertyValue("--_drawer-width")).toBe("32rem")
    expect(
      host.querySelector("#artifact-entry-drawer-title")?.textContent,
    ).toBe("Preview")
    expect(host.querySelector(".shiny-chat-drawer input")).toBe(initialInput)
    expect(host.querySelector(".shiny-chat-drawer script")).toBe(
      initialDependency,
    )
    expect(artifactWasPresentAtUnbind).toBe(true)
    expect(host.querySelector('[role="separator"]')).toBeNull()
  })

  it("falls back to the conventional input id when no child input id is provided", async () => {
    const host = document.createElement("shiny-chat-container")
    host.setAttribute("id", "fallback-chat")
    host.innerHTML = `
      <shiny-chat-messages>
        <shiny-chat-message
          data-role="assistant"
          content="Hello"
        ></shiny-chat-message>
      </shiny-chat-messages>
      <shiny-chat-input placeholder="Fallback placeholder"></shiny-chat-input>
    `

    await act(async () => {
      document.body.appendChild(host)
    })

    await waitFor(() => {
      expect(host.querySelector('[role="textbox"]')).not.toBeNull()
    })

    const editorWrapper = host.querySelector(
      "#fallback-chat_user_input",
    ) as HTMLElement | null
    expect(editorWrapper).toBeTruthy()
    expect(editorWrapper?.id).toBe("fallback-chat_user_input")
    const emptyParagraph = host.querySelector('[role="textbox"]')
    expect(emptyParagraph?.getAttribute("data-placeholder")).toBe(
      "Fallback placeholder",
    )
  })

  it("unmounts cleanly when disconnected", async () => {
    const host = document.createElement("shiny-chat-container")
    host.setAttribute("id", "disconnect-chat")
    host.innerHTML = `
      <shiny-chat-messages></shiny-chat-messages>
      <shiny-chat-input></shiny-chat-input>
    `

    await act(async () => {
      document.body.appendChild(host)
    })

    await waitFor(() => {
      expect(host.querySelector('[role="textbox"]')).not.toBeNull()
    })

    await act(async () => {
      expect(() => {
        host.remove()
      }).not.toThrow()
    })
  })

  it("tears down when genuinely removed (not moved)", async () => {
    const host = document.createElement("shiny-chat-container")
    host.setAttribute("id", "remove-chat")
    host.innerHTML = `
      <shiny-chat-messages></shiny-chat-messages>
      <shiny-chat-input></shiny-chat-input>
    `

    await act(async () => {
      document.body.appendChild(host)
    })

    await waitFor(() => {
      expect(host.querySelector('[role="textbox"]')).not.toBeNull()
    })

    const unbindAll = window.Shiny!.unbindAll as ReturnType<typeof vi.fn>
    const callsForHost = () =>
      unbindAll.mock.calls.filter((args) => args[0] === host).length
    const before = callsForHost()

    await act(async () => {
      host.remove()
      // Let the deferred teardown timer fire (no reconnect cancels it).
      await new Promise((resolve) => setTimeout(resolve, 0))
    })

    expect(callsForHost()).toBeGreaterThan(before)
  })

  it("parses attachment-accept and max-attachment-size attributes", async () => {
    const host = document.createElement("shiny-chat-container")
    host.setAttribute("id", "upload-attr-chat")
    host.setAttribute("allow-attachments", "true")
    host.setAttribute("attachment-accept", "application/pdf")
    host.setAttribute("max-attachment-size", "1234")
    host.innerHTML = `
      <shiny-chat-messages></shiny-chat-messages>
      <shiny-chat-input></shiny-chat-input>
    `

    await act(async () => {
      document.body.appendChild(host)
    })

    await waitFor(() => {
      expect(host.querySelector('[role="textbox"]')).not.toBeNull()
    })

    // The parsed attachment-accept attribute feeds the file input's accept attr.
    const fileInput = host.querySelector(
      'input[type="file"]',
    ) as HTMLInputElement | null
    expect(fileInput).not.toBeNull()
    expect(fileInput?.accept).toBe("application/pdf")
  })

  it("does not render a derived aside favicon when aside-favicon is false", async () => {
    const host = document.createElement("shiny-chat-container")
    host.setAttribute("id", "aside-favicon-off")
    host.setAttribute("aside-favicon", "false")
    host.innerHTML = `
      <shiny-chat-messages></shiny-chat-messages>
      <shiny-chat-input></shiny-chat-input>
    `

    await act(async () => {
      document.body.appendChild(host)
    })
    await waitFor(() => {
      expect(host.querySelector('[role="textbox"]')).not.toBeNull()
    })
    await deliverMessage(
      "aside-favicon-off",
      "assistant",
      'A claim<shiny-aside label="Source" url="https://source.example"></shiny-aside>.',
    )

    await waitFor(() => {
      expect(host.querySelector(".shiny-aside-pill")).not.toBeNull()
    })

    expect(host.querySelector(".shiny-aside-pill img")).toBeNull()
    expect(host.innerHTML).not.toContain("icons.duckduckgo.com")
  })

  it("keeps an explicit aside icon when aside-favicon is false", async () => {
    const host = document.createElement("shiny-chat-container")
    host.setAttribute("id", "aside-explicit-icon")
    host.setAttribute("aside-favicon", "false")
    host.innerHTML = `
      <shiny-chat-messages></shiny-chat-messages>
      <shiny-chat-input></shiny-chat-input>
    `

    await act(async () => {
      document.body.appendChild(host)
    })
    await waitFor(() => {
      expect(host.querySelector('[role="textbox"]')).not.toBeNull()
    })
    await deliverMessage(
      "aside-explicit-icon",
      "assistant",
      'A claim<shiny-aside label="Source" url="https://source.example" icon="https://assets.example/source.svg"></shiny-aside>.',
    )

    await waitFor(() => {
      expect(host.querySelector(".shiny-aside-pill img")).not.toBeNull()
    })

    expect(
      host.querySelector(".shiny-aside-pill img")?.getAttribute("src"),
    ).toBe("https://assets.example/source.svg")
  })

  it("preserves the rendered conversation when moved to another container", async () => {
    const left = document.createElement("div")
    const right = document.createElement("div")
    document.body.append(left, right)

    const host = document.createElement("shiny-chat-container")
    host.setAttribute("id", "move-chat")
    host.innerHTML = `
      <shiny-chat-messages></shiny-chat-messages>
      <shiny-chat-input id="move-input"></shiny-chat-input>
    `

    await act(async () => {
      left.appendChild(host)
    })
    await waitFor(() => {
      expect(host.querySelector('[role="textbox"]')).not.toBeNull()
    })
    await deliverMessage("move-chat", "assistant", "Hello from the server")

    await waitFor(() => {
      expect(host.textContent).toContain("Hello from the server")
    })

    // Capture the rendered message element so we can prove it survives the
    // move intact rather than being torn down and rebuilt from scratch.
    const messageBefore = host.querySelector(".shiny-chat-message")
    expect(messageBefore).not.toBeNull()

    // Simulate the move: appendTo another container triggers
    // disconnectedCallback -> connectedCallback.
    await act(async () => {
      right.appendChild(host)
    })

    await waitFor(() => {
      expect(host.querySelector('[role="textbox"]')).not.toBeNull()
    })

    expect(host.textContent).toContain("Hello from the server")
    // Same DOM node => React state (including any streamed messages) preserved.
    expect(host.querySelector(".shiny-chat-message")).toBe(messageBefore)
  })
})

describe("current conversation id delivery", () => {
  it("sends stored current conversation id alongside browser token", async () => {
    localStorage.setItem("shinychat-current:current-id-chat", "conv-xyz")

    const host = document.createElement("shiny-chat-container")
    host.setAttribute("id", "current-id-chat")
    host.innerHTML = `
      <shiny-chat-messages></shiny-chat-messages>
      <shiny-chat-input></shiny-chat-input>
    `

    await act(async () => {
      document.body.appendChild(host)
    })

    await act(async () => {
      await Promise.resolve()
    })

    const setInputValue = window.Shiny!.setInputValue as ReturnType<
      typeof vi.fn
    >
    const currentIdCall = setInputValue.mock.calls.find((args) =>
      String(args[0]).endsWith("_history_current_id"),
    )
    expect(currentIdCall).toBeDefined()
    expect(currentIdCall![1]).toBe("conv-xyz")
  })

  it("sends empty string when no current conversation id is stored", async () => {
    localStorage.removeItem("shinychat-current:no-current-chat")

    const host = document.createElement("shiny-chat-container")
    host.setAttribute("id", "no-current-chat")
    host.innerHTML = `
      <shiny-chat-messages></shiny-chat-messages>
      <shiny-chat-input></shiny-chat-input>
    `

    await act(async () => {
      document.body.appendChild(host)
    })

    await act(async () => {
      await Promise.resolve()
    })

    const setInputValue = window.Shiny!.setInputValue as ReturnType<
      typeof vi.fn
    >
    const currentIdCall = setInputValue.mock.calls.find((args) =>
      String(args[0]).endsWith("_history_current_id"),
    )
    expect(currentIdCall).toBeDefined()
    expect(currentIdCall![1]).toBe("")
  })
})

describe("browser token delivery", () => {
  it("sends browser token immediately when Shiny is already initialized", async () => {
    // Default stub has initializedPromise pre-resolved.
    const host = document.createElement("shiny-chat-container")
    host.setAttribute("id", "token-ready-chat")
    host.innerHTML = `
      <shiny-chat-messages></shiny-chat-messages>
      <shiny-chat-input></shiny-chat-input>
    `

    await act(async () => {
      document.body.appendChild(host)
    })

    // Flush microtasks so the .then() callback has run.
    await act(async () => {
      await Promise.resolve()
    })

    const setInputValue = window.Shiny!.setInputValue as ReturnType<
      typeof vi.fn
    >
    const tokenCall = setInputValue.mock.calls.find((args) =>
      String(args[0]).endsWith("_history_browser_token"),
    )
    expect(tokenCall).toBeDefined()
    expect(typeof tokenCall![1]).toBe("string")
    expect((tokenCall![1] as string).length).toBeGreaterThan(0)
  })

  it("defers browser token until Shiny initializes on page load", async () => {
    // Install a stub whose initializedPromise starts unresolved.
    const { resolveShinyInit } = installShinyWindowStub({
      initializedPromiseResolved: false,
    })

    const host = document.createElement("shiny-chat-container")
    host.setAttribute("id", "token-deferred-chat")
    host.innerHTML = `
      <shiny-chat-messages></shiny-chat-messages>
      <shiny-chat-input></shiny-chat-input>
    `

    await act(async () => {
      document.body.appendChild(host)
    })

    // Flush microtasks — promise is still pending, so no token yet.
    await act(async () => {
      await Promise.resolve()
    })

    const setInputValue = window.Shiny!.setInputValue as ReturnType<
      typeof vi.fn
    >
    const tokenCallsBefore = setInputValue.mock.calls.filter((args) =>
      String(args[0]).endsWith("_history_browser_token"),
    )
    expect(tokenCallsBefore).toHaveLength(0)

    // Simulate Shiny finishing initialization.
    await act(async () => {
      resolveShinyInit()
      await Promise.resolve()
    })

    const tokenCallsAfter = setInputValue.mock.calls.filter((args) =>
      String(args[0]).endsWith("_history_browser_token"),
    )
    expect(tokenCallsAfter).toHaveLength(1)
    expect(typeof tokenCallsAfter[0]![1]).toBe("string")
  })
})
