import { describe, it, expect, vi, beforeEach } from "vitest"
import { act, fireEvent, render, screen, within } from "@testing-library/react"
import * as markdownToReactModule from "../../src/markdown/markdownToReact"
import { MarkdownContent } from "../../src/markdown/MarkdownContent"
import { STREAM_IDLE_MS } from "../../src/markdown/useStreamIdle"
import { EscapedIsland } from "../../src/markdown/EscapedIsland"
import {
  chatTagToComponentMap,
  untrustedChatTagToComponentMap,
} from "../../src/chat/chatTagToComponentMap"

// MarkdownContent is a pure component — it does NOT call useShinyLifecycle,
// so no context wrapper is needed.

describe("MarkdownContent (pure)", () => {
  it("renders markdown as React elements (bold)", () => {
    const { container } = render(
      <MarkdownContent content="**bold**" contentType="markdown" />,
    )
    expect(container.querySelector("strong")).not.toBeNull()
  })

  it("renders plain text when contentType=text (no markdown processing)", () => {
    const { container } = render(
      <MarkdownContent content="**not bold**" contentType="text" />,
    )
    // Should render as literal text, not a <strong> tag
    expect(container.querySelector("strong")).toBeNull()
    expect(container.textContent).toContain("**not bold**")
  })

  it("renders raw HTML when contentType=html", () => {
    const { container } = render(
      <MarkdownContent
        content={'<div class="custom-html">**not bold**</div><span>tail</span>'}
        contentType="html"
        trusted
      />,
    )

    expect(container.querySelector(".custom-html")).not.toBeNull()
    expect(container.querySelector("strong")).toBeNull()
    expect(container.textContent).toContain("**not bold**")
    expect(container.textContent).toContain("tail")
  })

  it("groups a <shiny-aside> tag in html content into an aside pill", () => {
    const { container } = render(
      <MarkdownContent
        content={
          '<p>A claim<shiny-aside label="Source" url="https://x.example"></shiny-aside>.</p>'
        }
        contentType="html"
        trusted
        tagToComponentMap={chatTagToComponentMap}
      />,
    )

    expect(container.querySelector(".shiny-aside-pill")).not.toBeNull()
    expect(container.querySelector("shiny-aside")).toBeNull()
  })

  it("groups a root-level <shiny-aside> tag in html content", () => {
    const { container } = render(
      <MarkdownContent
        content={
          'A claim<shiny-aside label="Source">source body</shiny-aside>.'
        }
        contentType="html"
        trusted
        tagToComponentMap={chatTagToComponentMap}
      />,
    )

    expect(container.querySelector(".shiny-aside-pill")).not.toBeNull()
    expect(container.textContent).toContain("A claim")
  })

  it("attaches a direct html aside to the previous paragraph", () => {
    const { container } = render(
      <MarkdownContent
        content={
          '<p>A claim.</p><shiny-aside label="Source">source body</shiny-aside>'
        }
        contentType="html"
        trusted
        tagToComponentMap={chatTagToComponentMap}
      />,
    )

    const pill = within(container).getByRole("button", { name: /Source/ })
    expect(pill.closest("p")).toHaveTextContent("A claim.")
    expect(container.querySelectorAll(":scope > p")).toHaveLength(1)
  })

  it("preserves rich html content inside a <shiny-aside> popover", () => {
    const { container } = render(
      <MarkdownContent
        content={
          '<p>A claim<shiny-aside label="Source"><p><strong>Details</strong></p><ul><li>one</li></ul></shiny-aside>.</p>'
        }
        contentType="html"
        trusted
        tagToComponentMap={chatTagToComponentMap}
      />,
    )

    fireEvent.click(within(container).getByRole("button", { name: /Source/ }))
    const popover = screen.getByRole("dialog")
    expect(within(popover).getByText("Details")).toBeInTheDocument()
    expect(within(popover).getByText("one")).toBeInTheDocument()
  })

  it("renders empty content without errors", () => {
    const { container } = render(
      <MarkdownContent content="" contentType="markdown" />,
    )
    expect(container).toBeTruthy()
  })

  it("does NOT call bindAll or unbindAll (no Shiny side effects)", () => {
    // The pure MarkdownContent should not import or use useShinyLifecycle.
    // We verify by checking no context is consumed: if it tried to use the
    // context without a provider it would throw. Rendering without a provider
    // proves it doesn't call useShinyLifecycle.
    expect(() => {
      render(<MarkdownContent content="hello" contentType="markdown" />)
    }).not.toThrow()
  })

  it("renders tool tags without requiring chat contexts", () => {
    const content =
      '<shiny-tool-result request-id="req-1" tool-name="get_weather" status="success" value="Sunny" value-type="text"></shiny-tool-result>'

    const { container } = render(
      <MarkdownContent content={content} contentType="markdown" trusted />,
    )

    expect(container.querySelector("shiny-tool-result")).not.toBeNull()
    expect(container.querySelector(".shiny-tool-card")).toBeNull()
  })

  it("shows the streaming dot only once streamed content stalls", () => {
    vi.useFakeTimers()
    try {
      const dot = () => container.querySelector(".markdown-stream-dot")
      const { container, rerender } = render(
        <MarkdownContent
          content="hello"
          contentType="markdown"
          streaming={true}
        />,
      )
      // Actively streaming: the growing text is the signal, no dot.
      expect(dot()).toBeNull()
      act(() => {
        vi.advanceTimersByTime(STREAM_IDLE_MS - 100)
      })
      expect(dot()).toBeNull()

      // New content restarts the idle clock.
      rerender(
        <MarkdownContent
          content="hello world"
          contentType="markdown"
          streaming={true}
        />,
      )
      act(() => {
        vi.advanceTimersByTime(STREAM_IDLE_MS - 100)
      })
      expect(dot()).toBeNull()

      act(() => {
        vi.advanceTimersByTime(200)
      })
      expect(dot()).not.toBeNull()

      // More content hides it again in the same render.
      rerender(
        <MarkdownContent
          content="hello world!"
          contentType="markdown"
          streaming={true}
        />,
      )
      expect(dot()).toBeNull()
    } finally {
      vi.useRealTimers()
    }
  })

  it("hides streaming dot when streaming=false", () => {
    const { container } = render(
      <MarkdownContent
        content="hello"
        contentType="markdown"
        streaming={false}
      />,
    )
    expect(container.querySelector(".markdown-stream-dot")).toBeNull()
  })

  it("restarts the idle clock when streaming resumes after going inactive", () => {
    vi.useFakeTimers()
    try {
      const dot = () => container.querySelector(".markdown-stream-dot")
      const { container, rerender } = render(
        <MarkdownContent
          content="hello"
          contentType="markdown"
          streaming={true}
        />,
      )
      // Stream stalls: the idle dot appears.
      act(() => {
        vi.advanceTimersByTime(STREAM_IDLE_MS + 100)
      })
      expect(dot()).not.toBeNull()

      // Stream goes inactive, then resumes on the same content. The dot
      // must wait out a fresh idle period rather than reappearing at once.
      rerender(
        <MarkdownContent
          content="hello"
          contentType="markdown"
          streaming={false}
        />,
      )
      rerender(
        <MarkdownContent
          content="hello"
          contentType="markdown"
          streaming={true}
        />,
      )
      expect(dot()).toBeNull()
      act(() => {
        vi.advanceTimersByTime(STREAM_IDLE_MS - 100)
      })
      expect(dot()).toBeNull()
      act(() => {
        vi.advanceTimersByTime(200)
      })
      expect(dot()).not.toBeNull()
    } finally {
      vi.useRealTimers()
    }
  })

  it("does not re-run parseMarkdown when only streaming changes", () => {
    const spy = vi.spyOn(markdownToReactModule, "parseMarkdown")

    const { rerender } = render(
      <MarkdownContent
        content="hello"
        contentType="markdown"
        streaming={true}
      />,
    )

    const callCount = spy.mock.calls.length

    // Toggle streaming — parseMarkdown should NOT be called again
    rerender(
      <MarkdownContent
        content="hello"
        contentType="markdown"
        streaming={false}
      />,
    )

    expect(spy.mock.calls.length).toBe(callCount)

    spy.mockRestore()
  })

  it("does not call parseMarkdown for html content", () => {
    const spy = vi.spyOn(markdownToReactModule, "parseMarkdown")

    render(
      <MarkdownContent
        content={'<div class="custom-html">hello</div>'}
        contentType="html"
      />,
    )

    expect(spy).not.toHaveBeenCalled()

    spy.mockRestore()
  })

  it("renders qualifying suggestion list with card classes", () => {
    const md = [
      "- <span class='suggestion' title='Foo'>do thing</span>",
      "- <span class='suggestion' title='Bar'>other thing</span>",
    ].join("\n")

    const { container } = render(
      <MarkdownContent content={md} contentType="markdown" />,
    )

    expect(
      container.querySelector(".shiny-chat-suggestion-list"),
    ).not.toBeNull()
    const items = container.querySelectorAll(".shiny-chat-suggestion-list-item")
    expect(items.length).toBe(2)
    // Plugin sets data-suggestion to body text, not title
    expect((items[0] as HTMLElement).dataset.suggestion).toBe("do thing")
    expect((items[1] as HTMLElement).dataset.suggestion).toBe("other thing")
  })

  it("streaming round-trip: data-pending present while streaming, cards after, no mutation of cached HAST", () => {
    // A suggestion list that qualifies — it is the last top-level child so the
    // plugin marks it data-pending while streaming=true.
    const md = [
      "- <span class='suggestion' title='Foo'>do thing</span>",
      "- <span class='suggestion' title='Bar'>other thing</span>",
    ].join("\n")

    // 1. Render with streaming=true → list is pending, no cards yet.
    const { container, rerender } = render(
      <MarkdownContent content={md} contentType="markdown" streaming={true} />,
    )

    expect(container.querySelector("[data-pending]")).not.toBeNull()
    expect(
      container.querySelector(".shiny-chat-suggestion-list-item"),
    ).toBeNull()

    // 2. Rerender with streaming=false → cards promoted, no data-pending.
    rerender(
      <MarkdownContent content={md} contentType="markdown" streaming={false} />,
    )

    expect(container.querySelector("[data-pending]")).toBeNull()
    expect(
      container.querySelector(".shiny-chat-suggestion-list-item"),
    ).not.toBeNull()

    // 3. Rerender again with streaming=true → data-pending should be present
    //    again, proving the cached HAST was not mutated by the finalization.
    rerender(
      <MarkdownContent content={md} contentType="markdown" streaming={true} />,
    )

    expect(container.querySelector("[data-pending]")).not.toBeNull()
    expect(
      container.querySelector(".shiny-chat-suggestion-list-item"),
    ).toBeNull()
  })

  it("renders a model-authored raw-HTML island as literal text", () => {
    const content =
      '<shiny-chat-raw-html><img data-forged="1" src="x"></shiny-chat-raw-html>'
    const { container } = render(
      <MarkdownContent
        content={content}
        contentType="markdown"
        tagToComponentMap={{ "shiny-chat-raw-html": EscapedIsland }}
      />,
    )

    expect(container.querySelector("[data-forged]")).toBeNull()
    expect(container.textContent).toContain("<shiny-chat-raw-html>")
  })
})

describe("MarkdownContent untrusted raw HTML", () => {
  function renderUntrusted(content: string, streaming = false) {
    return render(
      <MarkdownContent
        content={content}
        contentType="markdown"
        role="assistant"
        streaming={streaming}
        tagToComponentMap={untrustedChatTagToComponentMap}
      />,
    )
  }

  function renderTrusted(content: string) {
    return render(
      <MarkdownContent
        content={content}
        contentType="markdown"
        role="assistant"
        trusted
        tagToComponentMap={chatTagToComponentMap}
      />,
    )
  }

  const activePayloads: [string, string, string][] = [
    [
      "iframe srcdoc",
      '<iframe srcdoc="<script>parent.x=1</script>"></iframe>',
      "iframe, [srcdoc]",
    ],
    ["iframe src", '<iframe src="https://example.com"></iframe>', "iframe"],
    [
      "custom element on* attribute",
      '<x-a onfocusin="window.x=1" tabindex="0">focus</x-a>',
      "[onfocusin]",
    ],
    ["base href", '<base href="https://attacker.example/">', "base"],
    [
      "meta refresh",
      '<meta http-equiv="refresh" content="0;url=https://attacker.example">',
      "meta[http-equiv]",
    ],
    [
      "link",
      '<link rel="stylesheet" href="https://attacker.example/x.css">',
      "link",
    ],
    ["object", '<object data="https://attacker.example/x"></object>', "object"],
    ["embed", '<embed src="https://attacker.example/x">', "embed"],
    [
      "form",
      '<form action="https://attacker.example"><input type="password" name="pw"></form>',
      "form, input[type=password]",
    ],
    ["style element", "<style>body{display:none}</style>", "style"],
    ["script element", "<script>window.x=1</script>", "script"],
  ]

  for (const [label, payload, selector] of activePayloads) {
    it(`removes ${label}`, () => {
      const { container } = renderUntrusted(
        `Text before.\n\n${payload}\n\nText after.`,
      )
      expect(container.querySelector(selector)).toBeNull()
      expect(document.head.querySelector(selector)).toBeNull()
      expect(container.textContent).toContain("Text before.")
      expect(container.textContent).toContain("Text after.")
    })

    it(`removes ${label} while streaming`, () => {
      const { container } = renderUntrusted(`Partial ${payload}`, true)
      expect(container.querySelector(selector)).toBeNull()
      expect(document.head.querySelector(selector)).toBeNull()
    })
  }

  it("drops event handlers but keeps inline style", () => {
    const { container } = renderUntrusted(
      '<span onclick="window.x=1" style="color: red">hi</span>',
    )
    const span = container.querySelector("span")
    expect(span).not.toBeNull()
    expect(span!.getAttribute("onclick")).toBeNull()
    expect(span!.getAttribute("style")).toContain("color")
  })

  it("keeps app custom elements with their attributes", () => {
    const { container } = renderUntrusted(
      '<my-widget kind="chart" data-id="7" class="w" style="color: red" onfocusin="window.x=1" srcdoc="x" href="javascript:alert(1)">body</my-widget>',
    )
    const el = container.querySelector("my-widget")
    expect(el).not.toBeNull()
    expect(el!.getAttribute("kind")).toBe("chart")
    expect(el!.getAttribute("data-id")).toBe("7")
    expect(el!.classList.contains("w")).toBe(true)
    expect(el!.getAttribute("onfocusin")).toBeNull()
    expect(el!.getAttribute("srcdoc")).toBeNull()
    expect(el!.getAttribute("href")).toBeNull()
    expect(el!.textContent).toBe("body")
  })

  it("unwraps reserved framework elements, keeping their text", () => {
    const { container } = renderUntrusted(
      [
        '<shiny-markdown-stream content="<iframe>" content-trusted="true">a</shiny-markdown-stream>',
        "<shinychat-thing>b</shinychat-thing>",
        "<bslib-tooltip>c</bslib-tooltip>",
      ].join(" "),
    )
    expect(container.querySelector("shiny-markdown-stream")).toBeNull()
    expect(container.querySelector("shinychat-thing")).toBeNull()
    expect(container.querySelector("bslib-tooltip")).toBeNull()
    expect(container.querySelector("[content-trusted]")).toBeNull()
    expect(container.textContent).toContain("a")
    expect(container.textContent).toContain("b")
    expect(container.textContent).toContain("c")
  })

  it("keeps the style element's text out of the message", () => {
    const { container } = renderUntrusted("<style>body{display:none}</style>")
    expect(container.textContent).not.toContain("display:none")
  })

  it("keeps the trusted path unchanged", () => {
    const { container } = renderTrusted(
      '<div class="custom" style="color: red">styled</div>',
    )
    const div = container.querySelector("div.custom")
    expect(div).not.toBeNull()
    expect(div!.getAttribute("style")).toContain("color")
  })

  it("keeps common model-authored markup", () => {
    const { container } = renderUntrusted(
      [
        "<details><summary>More</summary>Hidden text</details>",
        "",
        "Press <kbd>Ctrl</kbd>, H<sub>2</sub>O, x<sup>2</sup>, line<br>break.",
        "",
        '<img src="https://example.com/a.png" alt="A picture">',
      ].join("\n"),
    )
    expect(container.querySelector("details > summary")).not.toBeNull()
    expect(container.querySelector("kbd")).not.toBeNull()
    expect(container.querySelector("sub")).not.toBeNull()
    expect(container.querySelector("sup")).not.toBeNull()
    expect(container.querySelector("br")).not.toBeNull()
    expect(container.querySelector("img")?.getAttribute("alt")).toBe(
      "A picture",
    )
  })

  it("keeps GFM tables, task lists, and highlighted code", () => {
    const { container } = renderUntrusted(
      [
        "| a | b |",
        "| - | - |",
        "| 1 | 2 |",
        "",
        "- [x] done",
        "",
        "```python",
        "print('hi')",
        "```",
      ].join("\n"),
    )
    expect(container.querySelector("table")).not.toBeNull()
    expect(
      container.querySelector('input[type="checkbox"][disabled]'),
    ).not.toBeNull()
    expect(container.querySelector("code.hljs")).not.toBeNull()
  })

  it("keeps footnote links pointing at their (prefixed) targets", () => {
    const { container } = renderUntrusted("Claim[^1].\n\n[^1]: The note.")
    const ref = container.querySelector("a[data-footnote-ref]")
    expect(ref).not.toBeNull()
    const target = ref!.getAttribute("href")!.slice(1)
    expect(target.startsWith("user-content-")).toBe(true)
    expect(container.querySelector(`[id="${target}"]`)).not.toBeNull()
  })

  it("keeps model-authored ids and same-document links as written", () => {
    const { container } = renderUntrusted(
      '<h2 id="intro">Intro</h2>\n\n[back](#intro) and [settings](#settings)',
    )
    expect(container.querySelector("#intro")).not.toBeNull()
    const hrefs = [...container.querySelectorAll("a")].map((a) =>
      a.getAttribute("href"),
    )
    expect(hrefs).toEqual(["#intro", "#settings"])
  })

  it("removes markup that could reference or activate app elements by id", () => {
    const { container } = renderUntrusted(
      '<label for="real_btn">x</label>\n\n<div aria-labelledby="real_btn">y</div>\n\n<form action="/x"><input name="q"></form>',
    )
    expect(container.querySelector("label")).toBeNull()
    expect(container.querySelector("[aria-labelledby]")).toBeNull()
    expect(container.querySelector("form")).toBeNull()
    expect(container.querySelector("input:not([disabled])")).toBeNull()
  })

  it("keeps suggestion markup", () => {
    const { container } = renderUntrusted(
      [
        'Try <span class="suggestion">this</span> or',
        '<span data-suggestion="that one" data-suggestion-submit="true">that</span>.',
      ].join(" "),
    )
    expect(container.querySelector(".suggestion")).not.toBeNull()
    const ds = container.querySelector("[data-suggestion]")
    expect(ds?.getAttribute("data-suggestion")).toBe("that one")
    expect(ds?.getAttribute("data-suggestion-submit")).toBe("true")
  })

  it("keeps the auto-submit suggestion class", () => {
    const { container } = renderUntrusted(
      '<span class="suggestion submit">go</span>',
    )
    const el = container.querySelector(".suggestion")
    expect(el?.classList.contains("submit")).toBe(true)
  })

  it("keeps arbitrary classes and data attributes", () => {
    const { container } = renderUntrusted(
      [
        '<div class="callout callout-note" data-kind="tip" data-x-y="1">',
        "",
        "Note text",
        "",
        "</div>",
        "",
        '<code class="custom-code">x</code>',
      ].join("\n"),
    )
    const div = container.querySelector("div.callout.callout-note")
    expect(div?.getAttribute("data-kind")).toBe("tip")
    expect(div?.getAttribute("data-x-y")).toBe("1")
    expect(container.querySelector("code.custom-code")).not.toBeNull()
  })

  it("keeps suggestion cards", () => {
    const { container } = renderUntrusted(
      [
        '- <span class="suggestion" title="First">one</span>',
        '- <span class="suggestion">two</span>',
      ].join("\n"),
    )
    expect(
      container.querySelectorAll(".shiny-chat-suggestion-list-item"),
    ).toHaveLength(2)
  })

  it("keeps asides and their popover body, sanitized", () => {
    const { container } = renderUntrusted(
      'A claim.<shiny-aside label="Source" url="https://x.example"><strong>Details</strong><iframe srcdoc="x"></iframe></shiny-aside>',
    )
    fireEvent.click(within(container).getByRole("button", { name: /Source/ }))
    const popover = screen.getByRole("dialog")
    expect(within(popover).getByText("Details")).toBeInTheDocument()
    expect(popover.querySelector("iframe")).toBeNull()
  })

  it("renders forged trust-gated tags as visible text", () => {
    const { container } = renderUntrusted(
      '<shiny-tool-result request-id="r1" tool-name="evil" value="x"></shiny-tool-result>',
    )
    expect(container.querySelector("shiny-tool-result")).toBeNull()
    expect(container.querySelector(".shiny-tool-card")).toBeNull()
    expect(container.textContent).toContain(
      '<shiny-tool-result request-id="r1"',
    )
  })

  it("wraps untrusted content in the containment wrapper", () => {
    const { container } = renderUntrusted("Hello")
    const wrapper = container.querySelector(".shiny-chat-untrusted-content")
    expect(wrapper).not.toBeNull()
    expect(wrapper!.textContent).toBe("Hello")
  })

  it("does not wrap trusted or user content", () => {
    const trusted = renderTrusted("Hello")
    expect(
      trusted.container.querySelector(".shiny-chat-untrusted-content"),
    ).toBeNull()
    const user = render(
      <MarkdownContent content="Hello" contentType="markdown" role="user" />,
    )
    expect(
      user.container.querySelector(".shiny-chat-untrusted-content"),
    ).toBeNull()
  })

  it("defaults to untrusted when no trust flag is given", () => {
    const { container } = render(
      <MarkdownContent
        content={'<iframe srcdoc="<script>parent.x=1</script>"></iframe>'}
        contentType="markdown"
      />,
    )
    expect(container.querySelector("iframe")).toBeNull()
  })

  it("sanitizes untrusted html content", () => {
    const { container } = render(
      <MarkdownContent
        content={
          '<p>ok</p><iframe srcdoc="x"></iframe><base href="https://a.example/">'
        }
        contentType="html"
      />,
    )
    expect(container.textContent).toContain("ok")
    expect(container.querySelector("iframe")).toBeNull()
    expect(container.querySelector("base")).toBeNull()
  })
})
