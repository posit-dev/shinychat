import type {
  ContentType,
  ReadOnlyReason,
  ChatAction,
  ConversationMeta,
  MessagePayload,
  GreetingOptions,
  SegmentPayload,
  SlashCommandDef,
  StructuredBlock,
  HtmlDep,
  HtmlBlock as HtmlBlockWire,
} from "../transport/types"
import type { AttachmentPayload } from "./attachments"
import { uuid } from "../utils/uuid"
import { codeRanges } from "./markdown-code-ranges"
import {
  appendToolLoopBlock,
  regroupToolLoop,
  structuredBlockToLoop,
  supersededRequestIds,
} from "./tool-model"
import type {
  RequestDefinition,
  ToolLoopBlock,
  ToolGrouping,
} from "./tool-model"
import {
  appendWebActivityBlock,
  asWebActivityWireBlock,
  isWebActivityWireBlock,
  isWhitespaceContentBlock,
} from "./web-activity-model"
import type {
  WebActivityBlock,
  WebActivityWireBlock,
} from "./web-activity-model"
import { asHtmlBlock, htmlBlockToRenderBlock } from "./html-block-model"
import type { HtmlBlock } from "./html-block-model"

export {
  deriveToolGroupIdentity,
  inheritRequestDefinition,
  requestDefinitions,
  structuredBlockToLoop,
  supersededRequestIds,
} from "./tool-model"
export type {
  RequestDefinition,
  ToolCallGroup,
  ToolCallItem,
  ToolCallSegment,
  ToolGroupIdentity,
  ToolGrouping,
  ToolLoopBlock,
} from "./tool-model"
export type { WebActivityBlock, WebActivityItem } from "./web-activity-model"
// Mirrors html-block-model.ts (shared with MarkdownStream).
export { asHtmlBlock, htmlBlockToRenderBlock } from "./html-block-model"
export type { HtmlBlock } from "./html-block-model"

export interface ContentBlock {
  type: "content"
  content: string
  contentType: ContentType
}

export interface ThinkingBlock {
  type: "thinking"
  content: string
  topic?: string | null
  topicBuffer?: string
  startedAt?: number
  durationMs?: number
  streaming: boolean
}
export type RenderBlock =
  | ContentBlock
  | ThinkingBlock
  | ToolLoopBlock
  | WebActivityBlock
  | HtmlBlock

export interface ChatMessageData {
  id: string
  role: "user" | "assistant"
  content: string
  streaming: boolean
  /** True for the empty placeholder message shown while waiting for the assistant to respond. */
  isPlaceholder?: boolean
  icon?: string
  /** Attachments sent with this message. */
  attachments?: AttachmentPayload[]
  /** Opaque serialized Shiny HTML dependencies received with this message; retained so the client can report them back for persistence/restore. */
  htmlDeps?: HtmlDep[]
  blocks: RenderBlock[]
  /** Tracks whether streaming content is inside an unclosed <thinking> tag */
  insideThinkingTag?: boolean
  /** Buffers partial tag text at chunk boundaries (e.g. "<thi" or "</thin") */
  tagBuffer?: string
  /** Tracks whether streaming content is inside a fenced code block */
  insideFence?: boolean
  /** The opening fence marker (e.g. "```" or "~~~") when insideFence is true */
  fenceMarker?: string
  /** True when the stream was cancelled by the user before it completed. */
  cancelled?: boolean
  /** Sibling navigation metadata (index within a set of edited variants, total variants). */
  siblings?: { index: number; total: number }
  /** Ephemeral v2 exchange state projected after restoring a stored path. */
  exchange?: {
    status: "pending" | "ok" | "error" | "cancelled"
    retryable: boolean
    /** Parent checkpoint validity; absent on older servers. */
    parent_editable?: boolean
    preparation_failed?: boolean
    /**
     * The selected leaf's saved model context is invalid, so typed follow-up
     * is denied even though its response may have completed. Recovery is
     * Retry/Edit through the valid parent. Distinct from `preparation_failed`
     * (a message that was never sent).
     */
    follow_up_denied?: boolean
    error_message?: string
  }
}

/**
 * True when a Retry/Edit through the valid parent is the way to continue
 * from this exchange: it was never sent (`preparation_failed`) or its
 * follow-up was denied (`follow_up_denied`).
 */
export function exchangeOffersRecovery(
  exchange: ChatMessageData["exchange"] | undefined,
): boolean {
  return !!(exchange?.preparation_failed || exchange?.follow_up_denied)
}

export interface GreetingData {
  content: string
  contentType: ContentType
  streaming: boolean
  /**
   * "held" means the greeting is withheld because a history restore may be
   * pending (the client found a stored conversation ID at load). The first
   * `history_update` from the server releases it: to "visible" when no
   * conversation was restored, or clears it when one was.
   */
  status: "visible" | "dismissing" | "dismissed" | "held"
  options: GreetingOptions
  blocks: ContentBlock[]
}

export interface PendingInput {
  id: string
  content: string
  attachments?: AttachmentPayload[]
  /** Show the loading placeholder and disable input once accepted. */
  awaitResponse: boolean
  /**
   * The content is still in the composer; clear it on acceptance: its text
   * only (slash commands leave staged attachments for the next message), or
   * text and attachments.
   */
  clearOnAccept: false | "text" | "all"
}

export interface ChatInputState {
  inputDisabled: boolean
  /**
   * A submission the server has not yet admitted or rejected. It is not in
   * `messages` yet: `input_received` appends it, `input_rejected` discards
   * it. While set, the composer is locked and (for composer submissions)
   * still holds the submitted content. Also cleared by `remove_loading` and
   * `clear`.
   */
  pendingInput: PendingInput | null
  inputPlaceholder: string
}

/**
 * Tool state shared with every message through context.
 *
 * `supersededRequests` is `supersededRequestIds`, derived from the
 * transcript. `requestDefinitions` carries definition identity (title, icon)
 * into results that omit it. See their source functions for the derivation
 * rules.
 */
export interface ChatToolState {
  supersededRequests: Set<string>
  requestDefinitions: ReadonlyMap<string, RequestDefinition>
}

export interface ChatHistoryState {
  enabled: boolean
  conversations: ConversationMeta[]
  activeId: string | null
  /**
   * True when the active conversation could not be fully restored:
   * the transcript is viewable but not continuable. Distinct from
   * `inputDisabled` (transient streaming/transition state) — streaming and
   * clear actions never touch it; only `history_update` sets it. This is
   * a deliberate server-metadata mirror, like enabled/activeId/conversations;
   * rendering and same-tick guards use HistoryStore's synchronous snapshot.
   */
  readOnly: boolean
  readOnlyReason?: ReadOnlyReason
}

export interface ChatDrawerState {
  /** Whether the server emitted a `<shiny-chat-drawer>` configuration. */
  enabled: boolean
  visible: boolean
  /** `null` represents a title explicitly cleared with `title: ""`. */
  title: string | null
  /** Raw HTML emitted by the server for the drawer body. */
  content: string
  /** Dependencies belonging to the current drawer content. */
  htmlDeps: HtmlDep[]
  /** Initial desktop width parsed from the server-owned drawer markup. */
  width: string
  resizable: boolean
}

export interface ChatState extends ChatInputState {
  messages: ChatMessageData[]
  streamingMessage: ChatMessageData | null
  greeting: GreetingData | null
  cancelRequested: boolean
  /** Whether the stop/cancel button is available during streaming. */
  enableCancel: boolean
  /**
   * Whether `enableCancel` was set explicitly via the `enable-cancel`
   * attribute. When true, server `update_cancel` messages are ignored so an
   * explicit user choice always wins over the `client=` auto-default.
   */
  enableCancelExplicit: boolean
  slashCommands: SlashCommandDef[]
  /** Whether the attachment affordance is enabled. */
  enableUpload: boolean
  /**
   * Whether `enableUpload` was set explicitly via the `allow-attachments`
   * attribute. When true, server `update_upload` messages are ignored so an
   * explicit user choice always wins over the `client=` auto-default.
   */
  enableUploadExplicit: boolean
  /** How tool calls are aggregated in the condensed view. Client-reflected. */
  toolGrouping: ToolGrouping
  history: ChatHistoryState
  drawer: ChatDrawerState
}

// Actions that originate from the UI (not from the server)
export type UIAction =
  | { type: "SET_TOOL_GROUPING"; grouping: ToolGrouping }
  | { type: "SET_DRAWER_WIDTH"; width: string }
  | {
      type: "INPUT_SENT"
      content: string
      id?: string
      role: "user"
      /** When false, append the user message only — no loading placeholder, no input disable. Defaults to true. */
      awaitResponse?: boolean
      /** Hold the submission out of the message list, with the composer locked, until the server sends `input_received` (append it) or `input_rejected` (discard it). */
      awaitAcceptance?: boolean
      /** The submitted content is still in the composer; clear it when the server sends `input_received`. A rejection leaves it there. Requires `awaitAcceptance`. */
      clearOnAccept?: "text" | "all"
      attachments?: AttachmentPayload[]
    }
  | { type: "TRUNCATE_MESSAGES"; index: number }
  | { type: "greeting_dismissed" }
  | { type: "greeting_settle"; restored: boolean }
  | { type: "history_withdrawn" }
  | { type: "CANCEL_REQUESTED" }

export type AnyAction = ChatAction | UIAction

export const initialState: ChatState = {
  messages: [],
  streamingMessage: null,
  greeting: null,
  inputDisabled: false,
  pendingInput: null,
  inputPlaceholder: "Enter a message...",
  cancelRequested: false,
  enableCancel: false,
  enableCancelExplicit: false,
  enableUpload: false,
  enableUploadExplicit: false,
  toolGrouping: "tool",
  slashCommands: [],
  history: {
    enabled: false,
    conversations: [],
    activeId: null,
    readOnly: false,
  },
  drawer: {
    enabled: false,
    visible: false,
    title: null,
    content: "",
    htmlDeps: [],
    width: "400px",
    resizable: true,
  },
}

/** Discriminator: structured blocks carry `type`. String segments do not. */
function isStructuredSegment(seg: SegmentPayload): seg is StructuredBlock {
  return "type" in seg
}

// Tool UI and web activity are assistant-only. html_block is valid in any role.
function blockAllowedForRole(
  role: "user" | "assistant",
  blockType: string,
): boolean {
  return role !== "user" || blockType === "html_block"
}

export function messagePayloadToData(
  msg: MessagePayload,
  grouping: ToolGrouping = "tool",
): ChatMessageData {
  let rawBlocks: RenderBlock[] = []
  let htmlDeps: HtmlDep[] | undefined
  for (const seg of msg.segments) {
    if (isStructuredSegment(seg)) {
      if (!blockAllowedForRole(msg.role, seg.type)) {
        console.warn(
          "Ignoring non-html_block structured block in a user-role message",
        )
        continue
      }
      if (isWebActivityWireBlock(seg)) {
        const webBlock = asWebActivityWireBlock(seg)
        if (webBlock)
          rawBlocks = appendWebActivityBlock(
            rawBlocks,
            webBlock,
            isWhitespaceContentBlock,
          )
        continue
      }
      if (seg.type === "html_block") {
        const htmlBlock = asHtmlBlock(seg)
        if (htmlBlock) {
          rawBlocks.push(htmlBlockToRenderBlock(htmlBlock))
          htmlDeps = mergeHtmlDeps(htmlDeps, htmlBlock.html_deps)
        }
        continue
      }
      const loop = structuredBlockToLoop(seg, grouping)
      if (loop) {
        rawBlocks = appendToolLoopBlock(rawBlocks, loop, grouping)
      }
      continue
    }
    rawBlocks.push(...splitThinkingBlocks(seg.content, seg.content_type))
  }
  const blocks = rawBlocks
  const attachments: AttachmentPayload[] = msg.attachments ?? []
  const contentOnly = contentFromBlocks(blocks)

  return {
    id: msg.id ?? uuid(),
    role: msg.role,
    content: contentOnly,
    streaming: false,
    icon: msg.icon,
    ...(attachments.length > 0 ? { attachments } : {}),
    ...(htmlDeps ? { htmlDeps } : {}),
    blocks,
    siblings: msg.siblings,
  }
}

function removeLoadingMessage(messages: ChatMessageData[]): ChatMessageData[] {
  return messages.filter((m) => !m.isPlaceholder)
}

function mergeHtmlDeps(
  existing: HtmlDep[] | undefined,
  incoming: HtmlDep[] | undefined,
): HtmlDep[] | undefined {
  return incoming ? [...(existing ?? []), ...incoming] : existing
}

function updateDrawer(
  drawer: ChatDrawerState,
  action: Extract<ChatAction, { type: "drawer_show" | "drawer_update" }>,
): ChatDrawerState {
  if (!drawer.enabled) return drawer

  const hasContent = "content" in action
  const hasTitle = "title" in action
  if (!hasContent && !hasTitle) return drawer

  return {
    ...drawer,
    ...(hasContent
      ? {
          content: action.content ?? "",
          // Content replacement owns the dependency set, even when empty.
          htmlDeps: action.html_deps ? [...action.html_deps] : [],
        }
      : {}),
    ...(hasTitle ? { title: action.title || null } : {}),
  }
}

function dismissGreeting(greeting: GreetingData | null): GreetingData | null {
  if (greeting?.options.persistent !== true && greeting?.status === "visible") {
    return { ...greeting, status: "dismissing" }
  }
  return greeting
}

function computeGreetingVisibility(
  prior: GreetingData | null,
  persistent: boolean,
  hasMessages: boolean,
): "visible" | "dismissing" | "dismissed" {
  if (prior?.status === "dismissed") return "dismissed"
  if (!persistent && hasMessages) return "dismissed"
  return "visible"
}

const THINKING_TAG_RE = /<thinking>\n?([\s\S]*?)\n?<\/thinking>\n*/g

export function splitThinkingBlocks(
  content: string,
  contentType: ContentType,
): RenderBlock[] {
  if (contentType === "thinking") {
    return [{ type: "thinking", content, streaming: false }]
  }

  // Skip splitting for non-markdown content types where <thinking> tags
  // are likely literal content rather than thinking markers
  if (contentType !== "markdown") {
    return [{ type: "content", content, contentType }]
  }

  const isInsideFence = codeRanges(content)

  const blocks: RenderBlock[] = []
  let lastIndex = 0

  for (const match of content.matchAll(THINKING_TAG_RE)) {
    if (isInsideFence(match.index)) continue

    const before = content.slice(lastIndex, match.index)
    if (before) {
      blocks.push({ type: "content", content: before, contentType })
    }
    const thinkingContent = match[1] ?? ""
    const { cleaned, topic } = extractTopicsComplete(thinkingContent)
    blocks.push({
      type: "thinking",
      content: cleaned,
      streaming: false,
      ...(topic !== null ? { topic } : {}),
    })
    lastIndex = match.index + match[0].length
  }

  const remaining = content.slice(lastIndex)
  if (remaining) {
    blocks.push({ type: "content", content: remaining, contentType })
  }

  return blocks
}

export function contentFromBlocks(blocks: RenderBlock[]): string {
  return blocks
    .filter((b): b is ContentBlock => b.type === "content")
    .map((b) => b.content)
    .join("")
}

function extractTopicsComplete(text: string): {
  cleaned: string
  topic: string | null
} {
  let topic: string | null = null
  const cleaned = text.replace(TOPIC_TAG_RE, (_match, captured: string) => {
    topic = captured
    return `\n\n<div class="shiny-chat-thinking-topic">${captured}</div>\n\n`
  })
  return { cleaned, topic }
}

interface ThinkingTagSegment {
  type: "thinking" | "content"
  text: string
}

interface ThinkingTagState {
  insideThinkingTag: boolean
  tagBuffer: string
  insideFence: boolean
  fenceMarker: string
}

const THINKING_OPEN = "<thinking>\n"
const THINKING_OPEN_NO_NL = "<thinking>"
const THINKING_CLOSE = "\n</thinking>"
const THINKING_CLOSE_NO_NL = "</thinking>"

// Matches a fenced code block opening at the start of a line (``` or ~~~, with optional info string)
const FENCE_OPEN_RE = /^(`{3,}|~{3,})[^\n]*(\n|$)/m

function buildFenceCloseRe(marker: string): RegExp {
  const ch = marker[0]
  return new RegExp(`^${ch}{${marker.length},}[ \\t]*(?:\\n|$)`, "m")
}

// Returns true if the last content block ends with a newline, or if blocks is empty / ends with
// a thinking block (both are structural boundaries equivalent to a newline).
function lastContentEndsWithNewline(blocks: RenderBlock[]): boolean {
  if (blocks.length === 0) return true
  const last = blocks[blocks.length - 1]!
  // thinking/web_activity/html_block blocks are structural boundaries,
  // equivalent to a trailing newline.
  if (
    last.type === "thinking" ||
    last.type === "web_activity" ||
    last.type === "html_block"
  )
    return true
  return last.content === "" || last.content.endsWith("\n")
}

function processThinkingTags(
  chunk: string,
  state: ThinkingTagState,
  prevContentEndsWithNewline: boolean,
): { segments: ThinkingTagSegment[]; state: ThinkingTagState } {
  let text = state.tagBuffer + chunk

  type Mode = "outside" | "thinking" | "fence"
  let mode: Mode = state.insideThinkingTag
    ? "thinking"
    : state.insideFence
      ? "fence"
      : "outside"
  let fenceMarker = state.fenceMarker

  // If a tagBuffer was set, the content before it was all whitespace (a newline boundary).
  let localPrevEndsWithNewline = state.tagBuffer
    ? true
    : prevContentEndsWithNewline

  const segments: ThinkingTagSegment[] = []
  let tagBuffer = ""

  while (text.length > 0) {
    if (mode === "outside") {
      const fenceMatch = FENCE_OPEN_RE.exec(text)
      // A fence match at index 0 is only a real line-start if the previous content ended with \n
      const fenceIsLineStart =
        fenceMatch !== null &&
        (fenceMatch.index > 0 || localPrevEndsWithNewline)

      const openIdx = text.indexOf(THINKING_OPEN)
      const openIdxNoNl =
        openIdx === -1 ? text.indexOf(THINKING_OPEN_NO_NL) : -1
      const thinkingIdx = openIdx !== -1 ? openIdx : openIdxNoNl
      const thinkingTag = openIdx !== -1 ? THINKING_OPEN : THINKING_OPEN_NO_NL

      const fenceBeforeThinking =
        fenceIsLineStart &&
        (thinkingIdx === -1 || fenceMatch!.index < thinkingIdx)

      if (fenceBeforeThinking) {
        // Emit content up to and including the fence opener line, enter fence mode
        const fenceOpenText = text.slice(
          0,
          fenceMatch!.index + fenceMatch![0].length,
        )
        if (fenceOpenText)
          segments.push({ type: "content", text: fenceOpenText })
        localPrevEndsWithNewline = fenceOpenText.endsWith("\n")
        fenceMarker = fenceMatch![1] ?? ""
        mode = "fence"
        text = text.slice(fenceMatch!.index + fenceMatch![0].length)
      } else if (thinkingIdx !== -1) {
        const before = text.slice(0, thinkingIdx)
        // <thinking> is only a real thinking tag when it starts at a line boundary:
        // no non-whitespace before it in the current text, and preceded by a newline
        // (either within `before` or carried over from the previous chunk).
        const isTopLevel =
          before.trim() === "" &&
          (before.includes("\n") || localPrevEndsWithNewline)

        if (!isTopLevel) {
          segments.push({ type: "content", text })
          localPrevEndsWithNewline = text.endsWith("\n")
          text = ""
        } else {
          if (before) {
            segments.push({ type: "content", text: before })
          }
          mode = "thinking"
          text = text.slice(thinkingIdx + thinkingTag.length)
        }
      } else {
        // No fence or thinking found — check for partial <thinking at end
        const partial = findPartialTag(text, THINKING_OPEN_NO_NL)
        const beforePartial = text.slice(0, text.length - partial)
        if (
          partial > 0 &&
          beforePartial.trim() === "" &&
          (beforePartial.includes("\n") || localPrevEndsWithNewline)
        ) {
          tagBuffer = text.slice(text.length - partial)
          if (beforePartial)
            segments.push({ type: "content", text: beforePartial })
          text = ""
        } else {
          segments.push({ type: "content", text })
          localPrevEndsWithNewline = text.endsWith("\n")
          text = ""
        }
      }
    } else if (mode === "fence") {
      // Inside a fenced code block — emit everything as content until the matching closer
      const closerRe = buildFenceCloseRe(fenceMarker)
      const closerMatch = closerRe.exec(text)

      if (closerMatch !== null) {
        const fenceContent = text.slice(
          0,
          closerMatch.index + closerMatch[0].length,
        )
        if (fenceContent) segments.push({ type: "content", text: fenceContent })
        localPrevEndsWithNewline = fenceContent.endsWith("\n")
        mode = "outside"
        fenceMarker = ""
        text = text.slice(closerMatch.index + closerMatch[0].length)
      } else {
        segments.push({ type: "content", text })
        localPrevEndsWithNewline = text.endsWith("\n")
        text = ""
      }
    } else {
      // mode === "thinking" — look for </thinking> close tag
      const closeIdx = text.indexOf(THINKING_CLOSE)
      const closeIdxNoNl =
        closeIdx === -1 ? text.indexOf(THINKING_CLOSE_NO_NL) : -1
      const idx = closeIdx !== -1 ? closeIdx : closeIdxNoNl
      const tag = closeIdx !== -1 ? THINKING_CLOSE : THINKING_CLOSE_NO_NL

      if (idx !== -1) {
        const thinkingText = text.slice(0, idx)
        if (thinkingText) {
          segments.push({ type: "thinking", text: thinkingText })
        }
        mode = "outside"
        localPrevEndsWithNewline = true
        text = text.slice(idx + tag.length)
        // Skip optional trailing newlines after </thinking>
        if (text.startsWith("\n")) text = text.slice(1)
        if (text.startsWith("\n")) text = text.slice(1)
      } else {
        // Check for partial </thinking at end
        const partial = findPartialTag(text, THINKING_CLOSE_NO_NL)
        if (partial > 0) {
          tagBuffer = text.slice(text.length - partial)
          const thinkingText = text.slice(0, text.length - partial)
          if (thinkingText) {
            segments.push({ type: "thinking", text: thinkingText })
          }
          text = ""
        } else {
          segments.push({ type: "thinking", text })
          text = ""
        }
      }
    }
  }

  return {
    segments,
    state: {
      insideThinkingTag: mode === "thinking",
      tagBuffer,
      insideFence: mode === "fence",
      fenceMarker,
    },
  }
}

function findPartialTag(text: string, tag: string): number {
  // Check if the end of text matches a prefix of the tag
  for (let len = Math.min(tag.length - 1, text.length); len > 0; len--) {
    if (text.endsWith(tag.slice(0, len))) {
      return len
    }
  }
  return 0
}

const TOPIC_TAG_RE = /<topic>(.*?)<\/topic>/g
const PARTIAL_OPEN_RE = /<(?:t(?:o(?:p(?:i(?:c(?:>[^<]*)?)?)?)?)?)?\s*$/
const PARTIAL_CLOSE_RE = /<(?:\/(?:t(?:o(?:p(?:i(?:c(?:>)?)?)?)?)?)?)?\s*$/

interface TopicResult {
  cleaned: string
  topic: string | null
  buffer: string
}

function extractTopics(text: string, buffer: string): TopicResult {
  let combined = buffer + text
  let topic: string | null = null

  // Replace complete <topic>...</topic> tags with bold markdown labels
  combined = combined.replace(TOPIC_TAG_RE, (_match, captured: string) => {
    topic = captured
    return `\n\n<div class="shiny-chat-thinking-topic">${captured}</div>\n\n`
  })

  // Check for partial opening or closing tag at the end
  let newBuffer = ""
  const partialOpen = PARTIAL_OPEN_RE.exec(combined)
  const partialClose = PARTIAL_CLOSE_RE.exec(combined)
  const partialMatch =
    partialOpen && partialClose
      ? partialOpen.index > partialClose.index
        ? partialOpen
        : partialClose
      : partialOpen || partialClose
  if (partialMatch && partialMatch[0]) {
    newBuffer = partialMatch[0]
    combined = combined.slice(0, partialMatch.index)
  }

  return { cleaned: combined, topic, buffer: newBuffer }
}

function appendSubmittedInput(
  state: ChatState,
  input: {
    id: string
    content: string
    attachments?: AttachmentPayload[]
    awaitResponse: boolean
  },
): ChatState {
  const userMsg: ChatMessageData = {
    id: input.id,
    role: "user",
    content: input.content,
    streaming: false,
    ...(input.attachments && input.attachments.length > 0
      ? { attachments: input.attachments }
      : {}),
    blocks: [
      { type: "content", content: input.content, contentType: "markdown" },
    ],
  }

  if (!input.awaitResponse) {
    return {
      ...state,
      messages: [...state.messages, userMsg],
      greeting: dismissGreeting(state.greeting),
    }
  }

  const loadingMsg: ChatMessageData = {
    id: uuid(),
    role: "assistant",
    content: "",
    streaming: false,
    isPlaceholder: true,
    blocks: [],
  }
  return {
    ...state,
    messages: [...state.messages, userMsg, loadingMsg],
    inputDisabled: true,
    greeting: dismissGreeting(state.greeting),
  }
}

export function chatReducer(state: ChatState, action: AnyAction): ChatState {
  switch (action.type) {
    case "TRUNCATE_MESSAGES":
      return {
        ...state,
        messages: state.messages.slice(0, action.index),
        streamingMessage: null,
      }

    case "INPUT_SENT": {
      const input = {
        id: action.id ?? uuid(),
        content: action.content,
        attachments: action.attachments,
        awaitResponse: action.awaitResponse !== false,
      }
      if (action.awaitAcceptance) {
        return {
          ...state,
          pendingInput: {
            ...input,
            clearOnAccept: action.clearOnAccept ?? false,
          },
          inputDisabled: input.awaitResponse ? true : state.inputDisabled,
        }
      }
      return appendSubmittedInput(state, input)
    }

    case "input_received": {
      const pending = state.pendingInput
      if (pending?.id !== action.id) return state
      return {
        ...appendSubmittedInput(state, pending),
        pendingInput: null,
      }
    }

    case "input_rejected": {
      const pending = state.pendingInput
      if (pending?.id !== action.id) return state
      return {
        ...state,
        pendingInput: null,
        inputDisabled: pending.awaitResponse ? false : state.inputDisabled,
      }
    }

    case "message": {
      const messages = removeLoadingMessage(state.messages)
      const data = messagePayloadToData(action.message, state.toolGrouping)
      if (action.html_deps)
        data.htmlDeps = mergeHtmlDeps(data.htmlDeps, action.html_deps)
      return {
        ...state,
        messages: [...messages, data],
        streamingMessage: null,
        inputDisabled: false,
        greeting: dismissGreeting(state.greeting),
      }
    }

    case "chunk_start": {
      const messages = removeLoadingMessage(state.messages)
      const newMsg = messagePayloadToData(action.message, state.toolGrouping)
      newMsg.streaming = true
      newMsg.blocks = newMsg.blocks.map((b, index, blocks) =>
        index === blocks.length - 1 && b.type === "thinking"
          ? { ...b, streaming: true, startedAt: Date.now() }
          : b,
      )
      if (action.html_deps)
        newMsg.htmlDeps = mergeHtmlDeps(newMsg.htmlDeps, action.html_deps)
      return {
        ...state,
        messages,
        streamingMessage: newMsg,
        inputDisabled: true,
        greeting: dismissGreeting(state.greeting),
      }
    }

    case "chunk": {
      const last = state.streamingMessage
      if (!last || !last.streaming) return state

      // Uniform replace. A replace chunk supersedes the whole in-flight message
      // (wipe all blocks, reset tag/fence state), then re-appends.
      if (action.operation === "replace") {
        const wipedState: ChatState = {
          ...state,
          streamingMessage: {
            ...last,
            content: "",
            blocks: [],
            insideThinkingTag: false,
            tagBuffer: "",
            insideFence: false,
            fenceMarker: "",
            htmlDeps: mergeHtmlDeps(last.htmlDeps, action.html_deps),
          },
        }
        if (!action.content) return wipedState
        return chatReducer(wipedState, {
          ...action,
          operation: "append",
          html_deps: undefined,
        })
      }

      const explicitType = action.content_type
      const lastBlock = last.blocks[last.blocks.length - 1]
      const defaultContentType =
        (lastBlock?.type === "content"
          ? (lastBlock as ContentBlock).contentType
          : undefined) ?? "markdown"

      // If server explicitly says "thinking", use the direct thinking path
      if (explicitType === "thinking") {
        const blocks = [...last.blocks]
        const tail =
          lastBlock?.type === "thinking" && lastBlock.streaming
            ? lastBlock
            : null
        if (tail) {
          const { cleaned, topic, buffer } = extractTopics(
            action.content,
            tail.topicBuffer ?? "",
          )
          blocks[blocks.length - 1] = {
            ...tail,
            content: tail.content + cleaned,
            topicBuffer: buffer,
            ...(topic !== null ? { topic } : {}),
          }
        } else {
          const { cleaned, topic, buffer } = extractTopics(action.content, "")
          blocks.push({
            type: "thinking",
            content: cleaned,
            topicBuffer: buffer,
            streaming: true,
            startedAt: Date.now(),
            ...(topic !== null ? { topic } : {}),
          })
        }
        return {
          ...state,
          streamingMessage: {
            ...last,
            blocks,
            htmlDeps: mergeHtmlDeps(last.htmlDeps, action.html_deps),
          },
        }
      }

      // No explicit content_type — detect <thinking> tags in content
      const chunkType = explicitType ?? defaultContentType

      // If we're inside a thinking/fence tag or the chunk might contain one,
      // process through the tag state machine
      if (
        last.insideThinkingTag ||
        last.tagBuffer ||
        last.insideFence ||
        action.content.includes("<") ||
        action.content.includes("```") ||
        action.content.includes("~~~")
      ) {
        const tagState: ThinkingTagState = {
          insideThinkingTag: last.insideThinkingTag ?? false,
          tagBuffer: last.tagBuffer ?? "",
          insideFence: last.insideFence ?? false,
          fenceMarker: last.fenceMarker ?? "",
        }
        const { segments, state: newTagState } = processThinkingTags(
          action.content,
          tagState,
          lastContentEndsWithNewline(last.blocks),
        )

        // If we were tracking tag state, found thinking segments, just entered a thinking tag,
        // or fence state changed (entering or exiting a fenced code block)
        const hadTagState = !!(
          last.insideThinkingTag ||
          last.tagBuffer ||
          last.insideFence
        )
        const hasThinking = segments.some((s) => s.type === "thinking")
        const enteredThinking = newTagState.insideThinkingTag
        const fenceStateChanged =
          newTagState.insideFence !== (last.insideFence ?? false)

        if (
          hadTagState ||
          hasThinking ||
          enteredThinking ||
          fenceStateChanged
        ) {
          const blocks = [...last.blocks]

          for (const seg of segments) {
            if (seg.type === "thinking") {
              const tail = blocks[blocks.length - 1]
              if (tail?.type === "thinking" && tail.streaming) {
                const { cleaned, topic, buffer } = extractTopics(
                  seg.text,
                  tail.topicBuffer ?? "",
                )
                blocks[blocks.length - 1] = {
                  ...tail,
                  content: tail.content + cleaned,
                  topicBuffer: buffer,
                  ...(topic !== null ? { topic } : {}),
                }
              } else {
                const { cleaned, topic, buffer } = extractTopics(seg.text, "")
                blocks.push({
                  type: "thinking",
                  content: cleaned,
                  topicBuffer: buffer,
                  streaming: true,
                  startedAt: Date.now(),
                  ...(topic !== null ? { topic } : {}),
                })
              }
            } else {
              // Content segment — finalize any trailing streaming thinking block
              const tail = blocks[blocks.length - 1]
              if (tail?.type === "thinking" && tail.streaming) {
                blocks[blocks.length - 1] = {
                  ...tail,
                  content: tail.content + (tail.topicBuffer ?? ""),
                  topicBuffer: "",
                  streaming: false,
                  durationMs: tail.startedAt
                    ? Date.now() - tail.startedAt
                    : undefined,
                }
              }
              // Append to existing content block or create new
              const lastContent = blocks[blocks.length - 1]
              if (
                lastContent?.type === "content" &&
                lastContent.contentType === chunkType
              ) {
                blocks[blocks.length - 1] = {
                  ...lastContent,
                  content: lastContent.content + seg.text,
                }
              } else if (seg.text) {
                blocks.push({
                  type: "content",
                  content: seg.text,
                  contentType: chunkType,
                })
              }
            }
          }

          const content = blocks
            .filter((b): b is ContentBlock => b.type === "content")
            .map((b) => b.content)
            .join("")

          return {
            ...state,
            streamingMessage: {
              ...last,
              content,
              blocks,
              insideThinkingTag: newTagState.insideThinkingTag,
              tagBuffer: newTagState.tagBuffer,
              insideFence: newTagState.insideFence,
              fenceMarker: newTagState.fenceMarker,
              htmlDeps: mergeHtmlDeps(last.htmlDeps, action.html_deps),
            },
          }
        }

        // Tag detection ran but found nothing — update tag buffer state if needed
        if (newTagState.tagBuffer) {
          return {
            ...state,
            streamingMessage: {
              ...last,
              insideThinkingTag: newTagState.insideThinkingTag,
              tagBuffer: newTagState.tagBuffer,
              insideFence: newTagState.insideFence,
              fenceMarker: newTagState.fenceMarker,
              htmlDeps: mergeHtmlDeps(last.htmlDeps, action.html_deps),
            },
          }
        }
      }

      // Standard non-thinking content path (append)
      const blocks = [...last.blocks]

      // Finalize any trailing thinking block
      if (lastBlock?.type === "thinking" && lastBlock.streaming) {
        blocks[blocks.length - 1] = {
          ...lastBlock,
          content: lastBlock.content + (lastBlock.topicBuffer ?? ""),
          topicBuffer: "",
          streaming: false,
          durationMs: lastBlock.startedAt
            ? Date.now() - lastBlock.startedAt
            : undefined,
        }
      }

      const tail = blocks[blocks.length - 1]
      if (tail?.type === "content" && tail.contentType === chunkType) {
        blocks[blocks.length - 1] = {
          ...tail,
          content: tail.content + action.content,
        }
      } else {
        blocks.push({
          type: "content",
          content: action.content,
          contentType: chunkType,
        })
      }

      const content = blocks
        .filter((b): b is ContentBlock => b.type === "content")
        .map((b) => b.content)
        .join("")

      return {
        ...state,
        streamingMessage: {
          ...last,
          content,
          blocks,
          insideThinkingTag: false,
          tagBuffer: "",
          htmlDeps: mergeHtmlDeps(last.htmlDeps, action.html_deps),
        },
      }
    }

    case "block_insert": {
      const last = state.streamingMessage
      if (!last || !last.streaming) {
        console.warn(
          "Ignoring block_insert action: no message stream is in flight",
        )
        return state
      }
      if (!blockAllowedForRole(last.role, action.block.type)) {
        console.warn(
          "Ignoring non-html_block block_insert for a user-role message",
        )
        return state
      }

      let webBlock: WebActivityWireBlock | null = null
      let loop: ToolLoopBlock | null = null
      let htmlBlock: HtmlBlockWire | null = null
      if (isWebActivityWireBlock(action.block)) {
        webBlock = asWebActivityWireBlock(action.block)
      } else if (action.block.type === "html_block") {
        htmlBlock = asHtmlBlock(action.block)
      } else {
        loop = structuredBlockToLoop(action.block, state.toolGrouping)
      }
      if (!webBlock && !loop && !htmlBlock) return state

      let blocks = [...last.blocks]

      // Finalize any trailing streaming thinking block (mirrors the "chunk" case).
      const lastBlock = blocks[blocks.length - 1]
      if (lastBlock?.type === "thinking" && lastBlock.streaming) {
        blocks[blocks.length - 1] = {
          ...lastBlock,
          content: lastBlock.content + (lastBlock.topicBuffer ?? ""),
          topicBuffer: "",
          streaming: false,
          durationMs: lastBlock.startedAt
            ? Date.now() - lastBlock.startedAt
            : undefined,
        }
      }

      if (webBlock) {
        blocks = appendWebActivityBlock(
          blocks,
          webBlock,
          isWhitespaceContentBlock,
        )
      } else if (htmlBlock) {
        blocks.push(htmlBlockToRenderBlock(htmlBlock))
      } else if (loop) {
        blocks = appendToolLoopBlock(blocks, loop, state.toolGrouping)
      }

      return {
        ...state,
        streamingMessage: {
          ...last,
          blocks,
          htmlDeps: mergeHtmlDeps(
            last.htmlDeps,
            mergeHtmlDeps(htmlBlock?.html_deps, action.html_deps),
          ),
        },
      }
    }

    case "chunk_end": {
      const last = state.streamingMessage
      if (!last || !last.streaming) {
        if (state.cancelRequested) {
          const messages = removeLoadingMessage(state.messages)
          const cancelledMsg: ChatMessageData = {
            id: uuid(),
            role: "assistant",
            content: "",
            streaming: false,
            cancelled: true,
            blocks: [],
          }
          return {
            ...state,
            messages: [...messages, cancelledMsg],
            streamingMessage: null,
            inputDisabled: false,
            cancelRequested: false,
          }
        }
        return state
      }

      const finalized = finalizeMessage(last, state.toolGrouping)
      const withCancel = state.cancelRequested
        ? { ...finalized, cancelled: true }
        : finalized

      return {
        ...state,
        messages: [...state.messages, withCancel],
        streamingMessage: null,
        inputDisabled: false,
        cancelRequested: false,
      }
    }

    case "CANCEL_REQUESTED": {
      return { ...state, cancelRequested: true }
    }

    case "update_cancel": {
      if (state.enableCancelExplicit) return state
      return { ...state, enableCancel: action.enable_cancel }
    }

    case "update_upload": {
      if (state.enableUploadExplicit) return state
      return { ...state, enableUpload: action.enable_upload }
    }

    case "SET_TOOL_GROUPING": {
      // The no-op guard is load-bearing. ChatApp dispatches once on mount,
      // and re-routing unchanged messages would drop every group's expand state.
      if (action.grouping === state.toolGrouping) return state
      return {
        ...state,
        toolGrouping: action.grouping,
        messages: state.messages.map((m) => rerouteMessage(m, action.grouping)),
        streamingMessage: state.streamingMessage
          ? rerouteMessage(state.streamingMessage, action.grouping)
          : null,
      }
    }

    case "SET_DRAWER_WIDTH":
      if (!state.drawer.enabled || state.drawer.width === action.width) {
        return state
      }
      return {
        ...state,
        drawer: { ...state.drawer, width: action.width },
      }

    case "clear": {
      // action.greeting=true means "also clear the greeting"; otherwise restore it as visible
      const greetingAfterClear = action.greeting
        ? null
        : state.greeting
          ? {
              ...state.greeting,
              // A "held" greeting stays held — the history_update that
              // follows every clear decides whether to release it.
              status: (state.greeting.status === "held"
                ? "held"
                : "visible") as "held" | "visible",
            }
          : null
      return {
        ...initialState,
        inputPlaceholder: state.inputPlaceholder,
        greeting: greetingAfterClear,
        enableCancel: state.enableCancel,
        enableCancelExplicit: state.enableCancelExplicit,
        slashCommands: state.slashCommands,
        enableUpload: state.enableUpload,
        enableUploadExplicit: state.enableUploadExplicit,
        toolGrouping: state.toolGrouping,
        history: state.history,
        drawer: state.drawer,
      }
    }

    case "update_input":
      return {
        ...state,
        inputPlaceholder: action.placeholder ?? state.inputPlaceholder,
      }

    case "remove_message": {
      return {
        ...state,
        messages: state.messages.filter((m) => m.id !== action.id),
      }
    }

    case "remove_loading": {
      const messages = removeLoadingMessage(state.messages)
      if (state.streamingMessage) {
        // The server may send remove_loading while a stream is still in
        // flight; an open stream means a response is still arriving, so
        // only clear the loading placeholder. Streams own their
        // finalization: chunk_end moves the message into the list and
        // re-enables the composer, and both server packages guarantee a
        // chunk_end for every opened stream, even on error. Finalizing
        // here would truncate the response — chunks are dropped once
        // streamingMessage is cleared.
        return { ...state, messages, pendingInput: null }
      }
      return {
        ...state,
        messages,
        inputDisabled: false,
        pendingInput: null,
        cancelRequested: false,
      }
    }

    case "greeting": {
      const persistent = action.options.persistent === true
      // If a greeting was already dismissed, accept the new content silently so
      // it surfaces the next time the message list is cleared. Otherwise apply
      // the standard auto-dismiss rule when initial messages exist.
      const status = computeGreetingVisibility(
        state.greeting,
        persistent,
        state.messages.length > 0,
      )
      return {
        ...state,
        greeting: {
          content: action.content,
          contentType: action.content_type,
          streaming: false,
          status,
          options: action.options,
          blocks: [
            {
              type: "content",
              content: action.content,
              contentType: action.content_type,
            },
          ],
        },
      }
    }

    case "greeting_start": {
      const persistent = action.options.persistent === true
      const status = computeGreetingVisibility(
        state.greeting,
        persistent,
        state.messages.length > 0,
      )
      return {
        ...state,
        greeting: {
          content: action.content,
          contentType: action.content_type,
          streaming: true,
          status,
          options: action.options,
          blocks: action.content
            ? [
                {
                  type: "content",
                  content: action.content,
                  contentType: action.content_type,
                },
              ]
            : [],
        },
      }
    }

    case "greeting_dismissed": {
      const greeting = state.greeting
      if (!greeting || greeting.status !== "dismissing") return state
      return { ...state, greeting: { ...greeting, status: "dismissed" } }
    }

    case "greeting_chunk": {
      const greeting = state.greeting
      if (!greeting || !greeting.streaming) return state

      const chunkType = action.content_type ?? greeting.contentType
      let blocks: ContentBlock[]

      if (action.operation === "replace") {
        blocks = [
          { type: "content", content: action.content, contentType: chunkType },
        ]
      } else {
        const existing = [...greeting.blocks]
        const last = existing[existing.length - 1]
        if (last && last.contentType === chunkType) {
          existing[existing.length - 1] = {
            ...last,
            content: last.content + action.content,
          }
          blocks = existing
        } else {
          blocks = [
            ...existing,
            {
              type: "content",
              content: action.content,
              contentType: chunkType,
            },
          ]
        }
      }

      const content = blocks.map((b) => b.content).join("")
      return {
        ...state,
        greeting: { ...greeting, content, contentType: chunkType, blocks },
      }
    }

    case "greeting_end": {
      const greeting = state.greeting
      if (!greeting?.streaming) return state
      if (!greeting.content) {
        return { ...state, greeting: null }
      }
      return { ...state, greeting: { ...greeting, streaming: false } }
    }

    case "greeting_clear":
      return { ...state, greeting: null }

    case "greeting_settle": {
      // The server's restore decision is in (dispatched from ChatApp's
      // history_update handling, or a safety timeout). Dropping the
      // greeting on restore mirrors the server, which clears it during
      // replay regardless of `persistent` ("a restored conversation is
      // never a new chat") and re-sends it server-side on new_chat().
      const held = state.greeting
      if (!held || held.status !== "held") return state
      if (action.restored || state.messages.length > 0) {
        return { ...state, greeting: null }
      }
      return { ...state, greeting: { ...held, status: "visible" } }
    }

    case "update_slash_commands":
      return { ...state, slashCommands: action.commands }

    case "drawer_show": {
      if (!state.drawer.enabled) return state
      return {
        ...state,
        drawer: { ...updateDrawer(state.drawer, action), visible: true },
      }
    }

    case "drawer_hide":
      if (!state.drawer.enabled) return state
      return {
        ...state,
        drawer: { ...state.drawer, visible: false },
      }

    case "drawer_toggle":
      if (!state.drawer.enabled) return state
      return {
        ...state,
        drawer: { ...state.drawer, visible: !state.drawer.visible },
      }

    case "drawer_update": {
      if (!state.drawer.enabled) return state
      return {
        ...state,
        drawer: updateDrawer(state.drawer, action),
      }
    }

    case "history_update": {
      return {
        ...state,
        history: {
          enabled: action.enabled,
          conversations: action.conversations,
          activeId: action.active_id,
          // Absent means writable, so messages from older servers (which
          // never send the flag) leave the conversation continuable.
          readOnly: action.active_read_only ?? false,
          readOnlyReason: action.active_read_only
            ? action.active_read_only_reason
            : undefined,
        },
      }
    }

    case "history_withdrawn": {
      // The server turned history off (`history_update` with enabled:
      // false) while the user is still looking at a transcript. Branch
      // navigation goes away with it, so a leftover "2 / 3" switcher would
      // point at branches nothing can switch to. `siblings` exists only to
      // drive that switcher, so clear it.
      //
      // Keep `exchange`: it records what happened to a message's content
      // (not sent, errored), which stays true and useful without history.
      // Edit/Retry are already hidden while history is disabled, so there
      // is nothing else to undo here. Read-only conversations keep history
      // enabled and never reach this case.
      if (!state.messages.some((msg) => msg.siblings)) return state
      return {
        ...state,
        messages: state.messages.map((msg) =>
          msg.siblings ? { ...msg, siblings: undefined } : msg,
        ),
      }
    }

    case "history_navigate": {
      // Side effect handled imperatively in ChatApp; no state change.
      return state
    }

    case "history_transition_complete":
    case "history_transition_rejected": {
      // HistoryStore owns the matching request marker.
      return state
    }

    case "history_edit_projection":
      // Matching is owned by ChatApp and HistoryStore, which synchronously
      // truncate and dispatch the normal INPUT_SENT action.
      return state

    case "update_siblings": {
      const updated = state.messages.map((msg, i) => {
        const siblingData = action.data[i]
        if (siblingData) {
          return { ...msg, siblings: siblingData }
        }
        if (msg.siblings) {
          return { ...msg, siblings: undefined }
        }
        return msg
      })
      return { ...state, messages: updated }
    }

    case "update_exchange_metadata": {
      const updated = state.messages.map((msg, i) => {
        const exchange = action.data[i]
        if (exchange) return { ...msg, exchange }
        if (msg.exchange) return { ...msg, exchange: undefined }
        return msg
      })
      const preparationFailed = Object.values(action.data).some(
        (exchange) => exchange.preparation_failed,
      )
      return {
        ...state,
        messages: preparationFailed ? removeLoadingMessage(updated) : updated,
        inputDisabled: preparationFailed ? false : state.inputDisabled,
      }
    }

    default: {
      const _exhaustive: never = action
      void _exhaustive
      return state
    }
  }
}

/**
 * Re-route one settled message at a new grouping mode.
 *
 * A `tool_loop` carries the raw content slice it was parsed from, so unwinding
 * it back into a content block recovers the router's own input — no reparse of
 * the message, no server round-trip. Thinking blocks pass straight through
 * unchanged — they render in place at every mode and break the run either way.
 */
function rerouteMessage(
  msg: ChatMessageData,
  grouping: ToolGrouping,
): ChatMessageData {
  if (!msg.blocks.some((b) => b.type === "tool_loop")) return msg
  const blocks = msg.blocks.map((b) =>
    b.type === "tool_loop" ? regroupToolLoop(b, grouping) : b,
  )
  return { ...msg, blocks, content: contentFromBlocks(blocks) }
}

function finalizeMessage(
  msg: ChatMessageData,
  grouping: ToolGrouping = "tool",
): ChatMessageData {
  const rebuilt: RenderBlock[] = []
  for (const block of msg.blocks) {
    if (block.type === "thinking" && block.streaming) {
      rebuilt.push({
        ...block,
        content: block.content + (block.topicBuffer ?? ""),
        topicBuffer: "",
        streaming: false,
        durationMs: block.startedAt ? Date.now() - block.startedAt : undefined,
      })
    } else if (
      block.type === "content" &&
      THINKING_TAG_RE.test(block.content)
    ) {
      THINKING_TAG_RE.lastIndex = 0
      rebuilt.push(...splitThinkingBlocks(block.content, block.contentType))
    } else {
      rebuilt.push(block)
    }
  }

  const content = contentFromBlocks(rebuilt)

  return { ...msg, content, streaming: false, blocks: rebuilt }
}
