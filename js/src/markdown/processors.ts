import { unified, type Plugin, type PluggableList } from "unified"
import { visit } from "unist-util-visit"
import type { Element, Root } from "hast"
import remarkParse from "remark-parse"
import remarkGfm from "remark-gfm"
import remarkRehype from "remark-rehype"
import rehypeRaw from "rehype-raw"
import rehypeSanitize, {
  defaultSchema,
  type Options as SanitizeSchema,
} from "rehype-sanitize"
import rehypeHighlight from "rehype-highlight"

import { remarkGfmOptions } from "./remarkGfmOptions"
import { rehypeStripActiveContent } from "./urlSanitize"

import { rehypeAccessibleSuggestions } from "./plugins/rehypeAccessibleSuggestions"
import { rehypeSuggestionCards } from "./plugins/rehypeSuggestionCards"
import { remarkEscapeHtml } from "./plugins/remarkEscapeHtml"
import { rehypeExternalLinks } from "./plugins/rehypeExternalLinks"
import { rehypeUncontrolledInputs } from "./plugins/rehypeUncontrolledInputs"
import {
  rehypeDisguiseIslands,
  rehypeEscapeTrustGatedTags,
  rehypeNeutralizeIslands,
} from "./plugins/rehypeNeutralizeIslands"
import { rehypeUnwrapBlockCEs } from "./plugins/rehypeUnwrapBlockCEs"
import { rehypeAttachAsidesToPreviousParagraph } from "./plugins/rehypeAttachAsidesToPreviousParagraph"
import { rehypeGroupAsides } from "./plugins/rehypeGroupAsides"
import { rehypeGroundedAsides } from "./plugins/rehypeGroundedAsides"
import { rehypeMarkTrailingAsides } from "./plugins/markTrailingAsides"
import { rehypeLazyContinuation } from "./plugins/rehypeLazyContinuation"
import {
  rehypeRewriteAsideToTemplate,
  rehypeRewriteAsideFromTemplate,
} from "./plugins/rewriteAsideTemplate"
import { remarkNormalizeListItemAsides } from "./plugins/normalizeAsideMarkdown"

/**
 * Custom elements in untrusted content. Any valid custom element is allowed,
 * with any attribute (minus event handlers and `srcdoc`), so apps can teach
 * models their own elements. Framework elements are reserved by prefix, which
 * keeps the list current as shinychat, Shiny, and bslib add elements:
 * e.g. a forged `<shiny-markdown-stream content-trusted="true">` would
 * otherwise render attacker content as trusted. Reserved elements are
 * unwrapped (their text content is kept).
 */
export const reservedCustomElements = {
  prefixes: [
    "shiny-",
    // Redundant with "shiny-" today; keeps shinychat's own elements reserved
    // if "shiny-" is ever narrowed to admit Shiny extension elements.
    "shiny-chat-",
    "shinychat-",
    "bslib-",
  ],
  allow: ["shiny-aside"],
} as const

// Hyphenated names reserved by HTML, SVG, and MathML; never custom elements.
const nonCustomHyphenatedNames = new Set([
  "annotation-xml",
  "color-profile",
  "font-face",
  "font-face-format",
  "font-face-name",
  "font-face-src",
  "font-face-uri",
  "missing-glyph",
])

export function isAllowedCustomElement(tagName: string): boolean {
  if (!/^[a-z][a-z0-9._]*-[a-z0-9._-]*$/.test(tagName)) return false
  if (nonCustomHyphenatedNames.has(tagName)) return false
  if ((reservedCustomElements.allow as readonly string[]).includes(tagName)) {
    return true
  }
  return !reservedCustomElements.prefixes.some((p) => tagName.startsWith(p))
}

function isActiveAttribute(name: string): boolean {
  return /^on/i.test(name) || name.toLowerCase() === "srcdoc"
}

type AttributeDefinitions = NonNullable<SanitizeSchema["attributes"]>

// GitHub's schema restricts `class` per element (e.g. `code` to
// `language-*`). Those rules win over the `*` entry, so remove them.
function withoutClassRestrictions(
  attributes: AttributeDefinitions,
): AttributeDefinitions {
  return Object.fromEntries(
    Object.entries(attributes).map(([tag, definitions]) => [
      tag,
      definitions.filter((d) => (Array.isArray(d) ? d[0] : d) !== "className"),
    ]),
  )
}

/**
 * Allow-list for raw HTML in untrusted (model-authored) content: GitHub's
 * elements plus allowed custom elements (see `reservedCustomElements`). Any
 * `class`, `style`, and `data-*` attribute is kept so apps can teach models
 * markup conventions (suggestions are one). Excludes iframes/objects/embeds,
 * `<base>`/`<meta>`/`<link>`/`<style>`, forms, and every event-handler
 * attribute. Overlays built from classes or styles are confined by CSS
 * containment on untrusted content.
 */
export const untrustedSchema: SanitizeSchema = {
  ...defaultSchema,
  clobber: [],
  strip: [...(defaultSchema.strip ?? []), "style"],
  attributes: {
    ...withoutClassRestrictions(defaultSchema.attributes ?? {}),
    "*": [
      ...(defaultSchema.attributes?.["*"] ?? []),
      "className",
      "style",
      "data*",
    ],
  },
}

/**
 * Extend `untrustedSchema` with the allowed custom elements present in this
 * tree and the attributes they carry. hast-util-sanitize has no wildcard for
 * attribute names, so the schema is built per tree.
 */
function schemaForTree(tree: Root): SanitizeSchema {
  const customAttributes = new Map<string, Set<string>>()
  visit(tree, "element", (node: Element) => {
    if (!isAllowedCustomElement(node.tagName)) return
    const names = customAttributes.get(node.tagName) ?? new Set<string>()
    for (const name of Object.keys(node.properties ?? {})) {
      if (!isActiveAttribute(name)) names.add(name)
    }
    customAttributes.set(node.tagName, names)
  })
  if (customAttributes.size === 0) return untrustedSchema

  return {
    ...untrustedSchema,
    tagNames: [...(untrustedSchema.tagNames ?? []), ...customAttributes.keys()],
    attributes: {
      ...untrustedSchema.attributes,
      ...Object.fromEntries(
        [...customAttributes].map(([tag, names]) => [tag, [...names]]),
      ),
    },
  }
}

const rehypeSanitizeUntrusted: Plugin<[], Root> = () => (tree) =>
  rehypeSanitize(schemaForTree(tree))(tree)

// Runs after parse5 and the island/aside restores, before any plugin that
// adds shinychat's own (trusted) structure, classes, or styles.
const sanitizeUntrusted: PluggableList = [
  rehypeEscapeTrustGatedTags,
  rehypeSanitizeUntrusted,
]

function createMarkdownProcessor({ untrusted }: { untrusted: boolean }) {
  return unified()
    .use(remarkParse)
    .use(remarkGfm, remarkGfmOptions)
    .use(remarkNormalizeListItemAsides)
    .use(remarkRehype, {
      allowDangerousHtml: true,
    })
    .use(rehypeRewriteAsideToTemplate)
    .use(rehypeDisguiseIslands)
    .use(rehypeRaw)
    .use(rehypeNeutralizeIslands)
    .use(rehypeRewriteAsideFromTemplate)
    .use(untrusted ? sanitizeUntrusted : [])
    .use(rehypeLazyContinuation)
    .use(rehypeUnwrapBlockCEs)
    .use(rehypeAttachAsidesToPreviousParagraph)
    .use(rehypeGroundedAsides)
    .use(rehypeGroupAsides)
    .use(rehypeMarkTrailingAsides)
    .use(rehypeUncontrolledInputs)
    .use(rehypeAccessibleSuggestions)
    .use(rehypeSuggestionCards)
    .use(rehypeExternalLinks)
    .use(rehypeHighlight, { detect: false, ignoreMissing: true })
    .use(untrusted ? [rehypeStripActiveContent] : [])
    .freeze()
}

/**
 * Frozen processor for trusted (server-authored) markdown content.
 * Raw HTML passes through unsanitized. The disguise/neutralize pair around
 * rehypeRaw is a spoof guard that reduces forged island tags to inert text
 * (see rehypeNeutralizeIslands).
 */
export const markdownProcessor = createMarkdownProcessor({ untrusted: false })

/**
 * Frozen processor for untrusted (model-authored) markdown content.
 * React does not make raw HTML inert: `<iframe srcdoc>`, `<base>`, `<meta>`
 * and `on*` attributes on custom elements all take effect. Raw HTML is
 * therefore reduced to `untrustedSchema`, and a final guard strips active
 * content any later plugin might reintroduce.
 */
export const untrustedMarkdownProcessor = createMarkdownProcessor({
  untrusted: true,
})

function createHtmlProcessor({ untrusted }: { untrusted: boolean }) {
  return unified()
    .use(untrusted ? sanitizeUntrusted : [])
    .use(rehypeAttachAsidesToPreviousParagraph)
    .use(rehypeGroundedAsides)
    .use(rehypeGroupAsides)
    .use(rehypeMarkTrailingAsides)
    .use(rehypeUncontrolledInputs)
    .use(rehypeAccessibleSuggestions)
    .use(rehypeSuggestionCards)
    .use(rehypeExternalLinks)
    .use(untrusted ? [rehypeStripActiveContent] : [])
    .freeze()
}

/**
 * Frozen processor for raw HTML content.
 * Preserves HTML fragment structure while still normalizing uncontrolled form
 * inputs, external link attributes, and <shiny-aside> grouping.
 *
 * No rehypeLazyContinuation/rehypeUnwrapBlockCEs: those work around quirks of
 * markdown parsers wrapping inline HTML in <p> tags, which doesn't apply to a
 * parse5-parsed HTML fragment.
 */
export const htmlProcessor = createHtmlProcessor({ untrusted: false })

/**
 * Frozen processor for HTML re-serialized from untrusted content, such as
 * the body of a model-authored aside shown in its popover.
 */
export const untrustedHtmlProcessor = createHtmlProcessor({ untrusted: true })

/**
 * Frozen processor for user message markdown content.
 * HTML tags are escaped and displayed literally.
 * No syntax highlighting, no raw HTML passthrough.
 * Sanitization provides defense-in-depth (remarkEscapeHtml already escapes HTML).
 */
export const userMarkdownProcessor = unified()
  .use(remarkParse)
  .use(remarkGfm, remarkGfmOptions)
  .use(remarkEscapeHtml)
  .use(remarkRehype, { allowDangerousHtml: true })
  .use(rehypeRaw)
  .use(rehypeSanitize)
  .freeze()
