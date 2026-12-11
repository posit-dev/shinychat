import { toJsxRuntime } from "hast-util-to-jsx-runtime"
import { fromParse5 } from "hast-util-from-parse5"
import { Fragment, jsx as reactJsx, jsxs as reactJsxs } from "react/jsx-runtime"
import { parseFragment } from "parse5"
import { VFile } from "vfile"
import type { Root } from "hast"
import type { ReactElement, ComponentType } from "react"
import type { Processor } from "unified"

import { sanitizeUrls } from "./urlSanitize"
import { withStreamingDot } from "./streamingDot"
import { finalizePendingSuggestionLists } from "./plugins/rehypeSuggestionCards"
import { finalizePendingAsides } from "./plugins/markTrailingAsides"
import {
  restoreAsideTemplates,
  rewriteAsideToTemplateHtml,
} from "./plugins/rewriteAsideTemplate"

/** React prop names → HTML attribute names (where they differ). */
const reactToHtmlAttr: Record<string, string> = {
  className: "class",
  htmlFor: "for",
  tabIndex: "tabindex",
  readOnly: "readonly",
  contentEditable: "contenteditable",
  colSpan: "colspan",
  rowSpan: "rowspan",
  autoComplete: "autocomplete",
  autoFocus: "autofocus",
  autoPlay: "autoplay",
  crossOrigin: "crossorigin",
  encType: "enctype",
  formAction: "formaction",
  formNoValidate: "formnovalidate",
  inputMode: "inputmode",
  maxLength: "maxlength",
  minLength: "minlength",
  noValidate: "novalidate",
  spellCheck: "spellcheck",
  srcDoc: "srcdoc",
  srcLang: "srclang",
  srcSet: "srcset",
}

/**
 * For custom elements (tag name contains "-"), convert React-ified property
 * names back to their HTML attribute equivalents. React 19 sets properties
 * (not attributes) on custom elements, and properties like `htmlFor` or
 * `readOnly` don't map to any attribute on a generic HTMLElement — only
 * `className` and `tabIndex` happen to work via property setting.
 *
 * Standard HTML elements are left untouched (React expects React names).
 */
export function fixCustomElementProps(
  type: string,
  props: Record<string, unknown>,
): Record<string, unknown> {
  if (!type.includes("-")) return props
  let patched: Record<string, unknown> | undefined
  for (const [reactName, htmlName] of Object.entries(reactToHtmlAttr)) {
    if (reactName in props) {
      if (!patched) patched = { ...props }
      patched[htmlName] = patched[reactName]
      delete patched[reactName]
    }
  }
  return patched ?? props
}

// eslint-disable-next-line @typescript-eslint/no-explicit-any
export const jsx: typeof reactJsx = (type: any, props: any, key: any) =>
  reactJsx(
    type,
    typeof type === "string" ? fixCustomElementProps(type, props) : props,
    key,
  )
// eslint-disable-next-line @typescript-eslint/no-explicit-any
export const jsxs: typeof reactJsxs = (type: any, props: any, key: any) =>
  reactJsxs(
    type,
    typeof type === "string" ? fixCustomElementProps(type, props) : props,
    key,
  )

/**
 * Stage 1 (expensive): Parse a markdown string to a HAST Root.
 *
 * Runs the full unified pipeline and sanitizes URLs. The returned tree is
 * clean — no streaming dot — and is safe to cache by content string.
 */
export function parseMarkdown(
  content: string,
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  processor: Processor<any, any, any, any, any>,
): Root {
  const file = new VFile(content)
  const hast = processor.runSync(processor.parse(file), file) as Root
  sanitizeUrls(hast)
  return hast
}

/**
 * Parse a raw HTML fragment to a HAST Root.
 *
 * Unlike parseMarkdown(), this preserves HTML fragment structure exactly
 * instead of running the markdown parser first.
 */
export function parseHtml(
  content: string,
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  processor: Processor<any, any, any, any, any>,
): Root {
  const hast = fromParse5(
    parseFragment(rewriteAsideToTemplateHtml(content)),
  ) as Root
  restoreAsideTemplates(hast)
  // Use the returned tree: rehype-sanitize replaces the root, not mutates it.
  const result = processor.runSync(hast) as Root
  sanitizeUrls(result)
  return result
}

/**
 * Stage 2 (cheap): Convert a HAST Root to React elements.
 *
 * When streaming (and streamingDot) is true, the streaming dot is appended
 * via an immutable path-copy (O(depth)) rather than a full structuredClone
 * (O(tree-size)). The original cached HAST is never mutated.
 *
 * When streaming=false, finalizePendingSuggestionLists returns a new tree
 * (or the original if nothing was pending) — the cached HAST is never mutated.
 */
export function hastToReact(
  hast: Root,
  options: {
    tagToComponentMap?: Record<string, ComponentType<unknown>>
    streaming?: boolean
    /** Append the streaming dot. Defaults to `streaming`; ignored when not streaming. */
    streamingDot?: boolean
  },
): ReactElement {
  const { tagToComponentMap, streaming } = options
  const streamingDot = streaming && (options.streamingDot ?? true)
  const finalized = streaming
    ? hast
    : finalizePendingAsides(finalizePendingSuggestionLists(hast))
  const tree = streamingDot ? withStreamingDot(finalized) : finalized

  return toJsxRuntime(tree, {
    Fragment,
    jsx,
    jsxs,
    components: tagToComponentMap as Record<string, ComponentType>,
    passKeys: true,
    passNode: true,
    ignoreInvalidStyle: true,
  }) as ReactElement
}
