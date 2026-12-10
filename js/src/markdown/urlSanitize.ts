import { SKIP, visit } from "unist-util-visit"
import type { Root, Element } from "hast"
import type { Plugin } from "unified"

/**
 * URL attributes that should be sanitized, mapped to the elements they apply to.
 * null means the attribute applies to any element.
 * Ported from react-markdown's defaultUrlTransform.
 */
const urlAttributes: Record<string, string[] | null> = {
  href: ["a", "area", "base", "link"],
  src: [
    "audio",
    "embed",
    "iframe",
    "img",
    "input",
    "script",
    "source",
    "track",
    "video",
  ],
  poster: ["video"],
  action: ["form"],
  formAction: ["button", "input"],
  cite: ["blockquote", "del", "ins", "q"],
  // Defense-in-depth: also scrub the `url`/`icon` attributes on our custom
  // elements in case they appear in the HAST tree before React rendering.
  url: ["shiny-aside", "shiny-web-fetch"],
  icon: ["shiny-aside"],
}

const safeProtocol = /^(https?|ircs?|mailto|xmpp)$/i

export function isSafeUrl(value: string): boolean {
  const colon = value.indexOf(":")
  const questionMark = value.indexOf("?")
  const numberSign = value.indexOf("#")
  const slash = value.indexOf("/")

  if (
    colon === -1 ||
    (slash !== -1 && colon > slash) ||
    (questionMark !== -1 && colon > questionMark) ||
    (numberSign !== -1 && colon > numberSign) ||
    safeProtocol.test(value.slice(0, colon))
  ) {
    return true
  }

  return false
}

/**
 * Sanitize URLs in a hast tree. Removes unsafe URLs (javascript:, data:, etc.)
 * from URL-bearing attributes. Call after all rehype plugins, before toJsxRuntime.
 */
export function sanitizeUrls(tree: Root): void {
  visit(tree, "element", (node: Element) => {
    for (const [attr, elements] of Object.entries(urlAttributes)) {
      if (elements !== null && !elements.includes(node.tagName)) continue
      const value = node.properties?.[attr]
      if (typeof value === "string" && !isSafeUrl(value)) {
        node.properties[attr] = ""
      }
    }
  })
}

// Elements that can run script, load a nested document, or change how the
// whole page resolves URLs or navigates. React does not neutralize these.
const activeTagNames = new Set([
  "applet",
  "base",
  "embed",
  "frame",
  "frameset",
  "iframe",
  "link",
  "meta",
  "noscript",
  "object",
  "portal",
  "script",
  "style",
  "template",
])

function isActiveProperty(name: string): boolean {
  return /^on/i.test(name) || name.toLowerCase() === "srcdoc"
}

/**
 * Final guard for untrusted content, run after every other rehype plugin.
 * The sanitizer schema already removes all of this; the guard keeps a later
 * plugin or a schema change from reintroducing it.
 */
export function stripActiveContent(tree: Root): void {
  visit(tree, "element", (node: Element, index, parent) => {
    if (activeTagNames.has(node.tagName)) {
      if (parent && index !== undefined) {
        parent.children.splice(index, 1)
        return [SKIP, index] as const
      }
      return
    }
    for (const name of Object.keys(node.properties ?? {})) {
      if (isActiveProperty(name)) delete node.properties[name]
    }
  })
}

export const rehypeStripActiveContent: Plugin<[], Root> = () =>
  stripActiveContent
