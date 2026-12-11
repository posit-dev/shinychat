import type { ComponentType } from "react"
import { EscapedIsland } from "../markdown/EscapedIsland"
import { trustGatedTagNames } from "../markdown/plugins/rehypeNeutralizeIslands"

// Trust-gated tags that must never resolve to live components in untrusted
// (model-authored) content. They render as visible inert text instead.
export const trustGatedEscapes: Record<
  string,
  ComponentType<unknown>
> = Object.fromEntries(trustGatedTagNames.map((tag) => [tag, EscapedIsland]))
