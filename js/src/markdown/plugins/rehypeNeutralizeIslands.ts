import { toHtml } from "hast-util-to-html"
import type { Element, Root } from "hast"
import type { Plugin } from "unified"
import { SKIP, visit } from "unist-util-visit"
import { isElementContent, isRaw } from "./hastRaw"
import { rewriteTagsHtml } from "./rewriteEndTags"

// Spoof guard: island tags in markdown are forged (trusted HTML arrives as
// html_block envelopes). Disguise as <template> because rehypeRaw's parse5
// pass hoists block children out of unknown custom elements. Restore as
// literal text after parse5.
const islandTags = ["shiny-chat-raw-html", "shinychat-raw-html"]
const islandTagSet = new Set(islandTags)
const disguiseAttr = "data-reserved-island"
const disguiseProp = "dataReservedIsland"

export function disguiseIslandsHtml(value: string): string {
  return rewriteTagsHtml(
    value,
    Object.fromEntries(
      islandTags.map((tag) => [
        tag,
        {
          start: `<template ${disguiseAttr}="${tag}"`,
          end: "</template>",
          selfClosingEnd: "</template>",
        },
      ]),
    ),
  )
}

/** Disguise islands before parse5 can hoist their block children. */
export const rehypeDisguiseIslands: Plugin<[], Root> = () => (tree) => {
  visit(tree, (node) => {
    if (isRaw(node)) node.value = disguiseIslandsHtml(node.value)
  })
}

function neutralizeDisguisedIslands(tree: Root): void {
  visit(tree, "element", (node: Element, index, parent) => {
    if (node.tagName !== "template") return

    const marker = node.properties?.[disguiseProp]
    if (typeof marker !== "string" || !islandTagSet.has(marker)) {
      if (node.content) neutralizeDisguisedIslands(node.content)
      return
    }
    if (!parent || index === undefined) return

    const { [disguiseProp]: _marker, ...properties } = node.properties!
    const original: Element = {
      type: "element",
      tagName: marker,
      properties,
      children: (node.content?.children ?? []).filter(isElementContent),
    }
    parent.children.splice(index, 1, {
      type: "text",
      value: toHtml(original),
    })
    return [SKIP, index] as const
  })
}

/** Restore disguised islands as visible text after parse5. */
export const rehypeNeutralizeIslands: Plugin<[], Root> = () =>
  neutralizeDisguisedIslands

// Tags whose live components are reserved for server-constructed blocks.
// In untrusted content they must only ever appear as visible inert text.
export const trustGatedTagNames = [
  ...islandTags,
  "shiny-tool-request",
  "shiny-tool-result",
  "shiny-web-activity",
  "shiny-web-search",
  "shiny-web-search-results",
  "shiny-web-fetch",
] as const
const trustGatedTagSet = new Set<string>(trustGatedTagNames)

/**
 * Replace forged trust-gated elements with their markup as literal text, so
 * the sanitizer that follows cannot silently unwrap them (their visible text
 * is the signal that the model tried to emit a reserved element).
 */
export const rehypeEscapeTrustGatedTags: Plugin<[], Root> = () => (tree) => {
  visit(tree, "element", (node: Element, index, parent) => {
    if (!trustGatedTagSet.has(node.tagName)) return
    if (!parent || index === undefined) return
    parent.children.splice(index, 1, { type: "text", value: toHtml(node) })
    return [SKIP, index] as const
  })
}
