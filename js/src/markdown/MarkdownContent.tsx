import React, {
  useMemo,
  type ReactElement,
  type ReactNode,
  type ComponentType,
} from "react"
import type { ContentType } from "../transport/types"
import { parseMarkdown, parseHtml, hastToReact } from "./markdownToReact"
import { hideTrailingPartialAsideTag } from "./hideTrailingPartialTag"
import { useStreamIdle } from "./useStreamIdle"
import {
  markdownProcessor,
  untrustedMarkdownProcessor,
  htmlProcessor,
  untrustedHtmlProcessor,
  userMarkdownProcessor,
} from "./processors"
import { CopyableCodeBlock } from "./components/CopyableCodeBlock"
import { BootstrapTable } from "./components/BootstrapTable"

const baseAssistantComponents: Record<string, ComponentType<unknown>> = {
  pre: CopyableCodeBlock as ComponentType<unknown>,
  table: BootstrapTable as ComponentType<unknown>,
}

const baseUserComponents: Record<string, ComponentType<unknown>> = {
  table: BootstrapTable as ComponentType<unknown>,
}

export interface MarkdownContentProps {
  content: string
  contentType: ContentType
  role?: "user" | "assistant"
  /**
   * Server-authored content keeps its raw HTML as-is. Anything else (the
   * default) is treated as model-authored and its raw HTML is sanitized.
   * User-role markdown always escapes raw HTML, regardless of this flag.
   */
  trusted?: boolean
  streaming?: boolean
  tagToComponentMap?: Record<string, ComponentType<unknown>>
  prefix?: ReactNode
}

/** Renders content as React elements. */
export function MarkdownContent({
  content,
  contentType,
  role,
  trusted = false,
  streaming = false,
  tagToComponentMap,
  prefix,
}: MarkdownContentProps): ReactElement {
  const isUser = role === "user"
  const isText = contentType === "text"
  const isHtml = contentType === "html"
  const processor = isHtml
    ? trusted
      ? htmlProcessor
      : untrustedHtmlProcessor
    : isUser
      ? userMarkdownProcessor
      : trusted
        ? markdownProcessor
        : untrustedMarkdownProcessor
  const resolvedTagToComponentMap = useMemo(
    () =>
      isUser
        ? { ...baseUserComponents, ...tagToComponentMap }
        : { ...baseAssistantComponents, ...tagToComponentMap },
    [isUser, tagToComponentMap],
  )

  const parseSource =
    streaming && !isText ? hideTrailingPartialAsideTag(content) : content

  // Stage 1 (expensive): parse markdown string → HAST. Cached by content+processor.
  const hast = useMemo(
    () =>
      isText
        ? null
        : isHtml
          ? parseHtml(parseSource, processor)
          : parseMarkdown(parseSource, processor),
    [parseSource, isText, isHtml, processor],
  )

  // The trailing dot signals a stalled stream, not an active one: while text
  // is arriving the growing text is signal enough, and a dot hopping along
  // with every update is distracting.
  const streamingDot = useStreamIdle(streaming && !isText, content)

  // Stage 2 (cheap): convert HAST → React elements. Re-runs when streaming toggles.
  const elements = useMemo(
    () =>
      hast
        ? hastToReact(hast, {
            tagToComponentMap: resolvedTagToComponentMap,
            streaming,
            streamingDot,
          })
        : null,
    [hast, streaming, streamingDot, resolvedTagToComponentMap],
  )

  if (isText) {
    return (
      <>
        {prefix}
        {prefix && " "}
        {content}
      </>
    )
  }
  const rendered =
    prefix && elements ? injectPrefix(elements, prefix) : elements
  // Untrusted raw HTML may carry classes or styles that position it (e.g. a
  // fixed, invisible full-screen overlay). The wrapper's CSS containment
  // confines such content to this segment's box.
  if (!trusted && !isUser) {
    return <div className="shiny-chat-untrusted-content">{rendered}</div>
  }
  return <>{rendered}</>
}

// Injects a React node (e.g. a CommandChip) into the first <p> of the rendered
// markdown output so it flows inline with the paragraph text. We do this via
// React tree manipulation because the remark pipeline doesn't support inline
// span syntax like `[text]{.class}`, and adding a plugin + sanitize whitelist
// isn't worth it for a single use case. If we later need chips or other inline
// elements at arbitrary positions in user messages, consider adding
// remark-bracketed-spans (or remark-directive) and reworking this.
function injectPrefix(elements: ReactElement, prefix: ReactNode): ReactNode {
  const children = React.Children.toArray(
    (elements.props as { children?: ReactNode }).children,
  )
  for (let i = 0; i < children.length; i++) {
    const child = children[i]
    if (React.isValidElement(child) && child.type === "p") {
      const pChildren = React.Children.toArray(
        (child.props as { children?: ReactNode }).children,
      )
      children[i] = React.cloneElement(
        child as ReactElement,
        { key: child.key },
        prefix,
        " ",
        ...pChildren,
      )
      return <>{children}</>
    }
  }
  return (
    <>
      {prefix} {elements}
    </>
  )
}
