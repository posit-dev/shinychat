import { describe, it, expect, vi } from "vitest"
import { render, fireEvent } from "@testing-library/react"
import { ToolResult } from "../../src/chat/ToolResult"
import { ChatScrollContext } from "../../src/chat/context"

describe("ToolResult", () => {
  it("disengages the outer chat's stick-to-bottom before toggling the long tool-call preview", () => {
    // The "Tool call" argument preview collapses into a native <details> when
    // long. Opening it resizes the chat message list exactly like the card
    // itself, so it needs the same guard against the outer auto-scroll.
    const stopScroll = vi.fn()
    const requestCall = "line 1\nline 2\nline 3"
    const { container } = render(
      <ChatScrollContext.Provider value={stopScroll}>
        <ToolResult
          toolName="my_tool"
          status="success"
          value="result"
          valueType="text"
          requestCall={requestCall}
          showRequest={true}
        />
      </ChatScrollContext.Provider>,
    )
    const details = container.querySelector("details") as HTMLDetailsElement
    expect(details).toBeTruthy()
    fireEvent(details, new Event("toggle", { bubbles: false }))
    expect(stopScroll).toHaveBeenCalled()
  })

  it("renders the request call in the expanded card", () => {
    const { container } = render(
      <ToolResult
        toolName="my_tool"
        status="success"
        value="done"
        valueType="text"
        requestCall={"my_tool(x = 1)"}
        showRequest={true}
        initialExpanded={true}
      />,
    )
    expect(container.textContent).toContain("my_tool(x = 1)")
  })

  // Regression: a server once sent request_call as an array of wrapped lines;
  // requestCall.split() threw and the per-message boundary wiped the whole
  // chat message. The card body boundary must contain it instead.
  it("a malformed requestCall degrades the card body, not the card", () => {
    vi.spyOn(console, "warn").mockImplementation(() => {})
    vi.spyOn(console, "error").mockImplementation(() => {})

    const { container, getByRole } = render(
      <ToolResult
        toolName="my_tool"
        status="success"
        value="done"
        valueType="text"
        requestCall={["my_tool(", "  x = 1)"] as unknown as string}
        showRequest={true}
        initialExpanded={true}
      />,
    )

    const header = container.querySelector(".card-header")
    expect(header).toBeTruthy()
    expect(header!.textContent).toContain("my_tool")
    expect(getByRole("alert").textContent).toContain("couldn’t be displayed")
  })

  it("recovers when a malformed requestCall is corrected with an unchanged value", () => {
    vi.spyOn(console, "warn").mockImplementation(() => {})
    vi.spyOn(console, "error").mockImplementation(() => {})

    const props = {
      toolName: "my_tool",
      status: "success",
      value: "done",
      valueType: "text",
      showRequest: true,
      initialExpanded: true,
    }
    const { rerender, getByRole, queryByRole, container } = render(
      <ToolResult
        {...props}
        requestCall={["my_tool(", "  x = 1)"] as unknown as string}
      />,
    )
    expect(getByRole("alert")).toBeTruthy()

    // Same result value, corrected request call: the body must retry.
    rerender(<ToolResult {...props} requestCall={"my_tool(x = 1)"} />)
    expect(queryByRole("alert")).toBeNull()
    expect(container.textContent).toContain("my_tool(x = 1)")
  })

  it("renders the details slot as a collapsible disclosure above the result body", () => {
    const { container } = render(
      <ToolResult
        toolName="send"
        status="success"
        value="42"
        valueType="text"
        requestCall="my_tool(x = 1)"
        showRequest={true}
        initialExpanded={true}
        details="<pre><code>1 + 1</code></pre>"
        detailsSummary="Code"
        detailsOpen={false}
      />,
    )
    const wrapper = container.querySelector(".shiny-tool-result__details")
    expect(wrapper).toBeTruthy()
    const details = wrapper!.querySelector("details") as HTMLDetailsElement
    expect(details).toBeTruthy()
    expect(details.open).toBe(false)
    expect(details.querySelector("summary")?.textContent).toBe("Code")
    expect(details.textContent).toContain("1 + 1")

    // The slot sits above the result body (below the request section).
    const request = container.querySelector(".shiny-tool-result__request")
    const result = container.querySelector(".shiny-tool-result__result")
    expect(request).toBeTruthy()
    expect(result).toBeTruthy()
    expect(
      request!.compareDocumentPosition(wrapper!) &
        Node.DOCUMENT_POSITION_FOLLOWING,
    ).toBeTruthy()
    expect(
      wrapper!.compareDocumentPosition(result!) &
        Node.DOCUMENT_POSITION_FOLLOWING,
    ).toBeTruthy()
  })

  it("honors detailsOpen and defaults the summary label to 'Details'", () => {
    const { container } = render(
      <ToolResult
        toolName="send"
        status="success"
        value="42"
        valueType="text"
        details="<pre><code>1 + 1</code></pre>"
        detailsOpen={true}
      />,
    )
    const details = container.querySelector(
      ".shiny-tool-result__details details",
    ) as HTMLDetailsElement
    expect(details.open).toBe(true)
    expect(details.querySelector("summary")?.textContent).toBe("Details")
  })

  it("highlights language-tagged code blocks in the details slot", () => {
    const { container } = render(
      <ToolResult
        toolName="send"
        status="success"
        value="42"
        valueType="text"
        details='<pre><code class="language-r">plot(1:3)</code></pre>'
      />,
    )
    const code = container.querySelector(".shiny-tool-result__details code")
    expect(code?.className).toContain("hljs")
  })

  it("renders markdown-type details through the markdown pipeline", () => {
    const { container } = render(
      <ToolResult
        toolName="send"
        status="success"
        value="42"
        valueType="text"
        details="Some **bold** text"
        detailsType="markdown"
      />,
    )
    const slot = container.querySelector(".shiny-tool-result__details")
    expect(slot?.querySelector("strong")?.textContent).toBe("bold")
  })

  it("highlights language-tagged code blocks in html values", () => {
    const { container } = render(
      <ToolResult
        toolName="send"
        status="success"
        value='<pre><code class="language-r">plot(1:3)</code></pre>'
        valueType="html"
        showRequest={false}
        initialExpanded={true}
      />,
    )
    const code = container.querySelector("code")
    expect(code?.className).toContain("hljs")
    expect(code?.innerHTML).toMatch(/<span class="hljs-/)
  })

  it("does not re-parse html values without language classes", () => {
    // A re-serialization round-trip drops one leading newline inside <pre>,
    // and the DOM parser drops another on mount. If the value were re-parsed,
    // the rendered text would be "keep", not "\nkeep".
    const html =
      '<div class="author-widget"><b>custom</b></div><pre>\n\nkeep</pre>'
    const { container } = render(
      <ToolResult
        toolName="send"
        status="success"
        value={html}
        valueType="html"
        showRequest={false}
        initialExpanded={true}
      />,
    )
    expect(container.querySelector(".author-widget")?.innerHTML).toBe(
      "<b>custom</b>",
    )
    expect(container.querySelector("pre")?.textContent).toBe("\nkeep")
  })
})

describe("ToolResult raw HTML trust", () => {
  const payload =
    'Page text <iframe srcdoc="<script>parent.x=1</script>"></iframe><span class="kept" style="color: red">styled</span>'

  it("sanitizes auto-converted content_extra text parts", () => {
    const value = JSON.stringify([
      { type: "text", value: payload, value_type: "markdown" },
      { type: "image", src: "https://example.com/shot.png" },
    ])
    const { container } = render(
      <ToolResult
        toolName="mcp_tool"
        status="success"
        value={value}
        valueType="content_extra"
        initialExpanded={true}
      />,
    )
    expect(container.textContent).toContain("Page text")
    expect(container.querySelector("iframe")).toBeNull()
  })

  it("keeps developer-authored display markdown as trusted", () => {
    const { container } = render(
      <ToolResult
        toolName="my_tool"
        status="success"
        value={payload}
        valueType="markdown"
        initialExpanded={true}
      />,
    )
    expect(container.querySelector("iframe")).not.toBeNull()
    expect(container.querySelector(".kept")?.getAttribute("style")).toContain(
      "color",
    )
  })
})
