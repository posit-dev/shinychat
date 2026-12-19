import type { HtmlDep } from "rstudio-shiny/srcts/types/src/shiny/render"
import type { AttachmentPayload } from "../chat/attachments"

export type { HtmlDep } from "rstudio-shiny/srcts/types/src/shiny/render"

export type ContentType = "markdown" | "html" | "text" | "thinking"

export type ReadOnlyReason =
  | "model_unavailable"
  | "app_restore_failed"
  | "interrupted"

export interface ConversationMeta {
  id: string
  title: string
  // ISO 8601 strings — matches Python model serialization
  created_at: string
  updated_at: string
}

export interface GreetingOptions {
  persistent?: boolean
}

export type StringSegment = {
  content: string
  content_type: ContentType
}

/** Per-call grouping override. */
export type StructuredBlockGrouping = "none" | "tool" | "all"

/**
 * A tool call request from the server. HTML fields render through RawHTML;
 * text fields are escaped. The client shows a `running` call when a request
 * has no matching result.
 */
export type ToolRequestBlock = {
  type: "tool_request"
  version: 1
  /** Correlates with the result. Keys transcript-wide request suppression. */
  request_id: string
  tool_name: string
  /** HTML → RawHTML */
  title?: string
  /** HTML → RawHTML */
  icon?: string
  /** text → escaped */
  intent?: string
  /** JSON string, rendered as a markdown code block (escaped) */
  arguments?: string
  grouping?: StructuredBlockGrouping
}

/**
 * The result of a completed tool call. HTML fields (`value` with
 * `value_type: "html"`, `title`, `icon`, `footer`, `details` with
 * `details_type: "html"`) render through RawHTML; text fields are escaped.
 */
export type ToolResultBlock = {
  type: "tool_result"
  version: 1
  /** Correlates with the request. Keys transcript-wide request suppression. */
  request_id: string
  tool_name: string
  status: "success" | "error"
  value?: string
  value_type?: "html" | "markdown" | "text" | "code" | "content_extra"
  request_call?: string
  /** HTML → RawHTML */
  title?: string
  /** HTML → RawHTML */
  icon?: string
  /** text → escaped */
  intent?: string
  /** text → escaped */
  label?: string
  /** text → escaped */
  value_preview?: string
  grouping?: StructuredBlockGrouping
  show_request?: boolean
  /** Explicit author setting; unset lets the client's content policy decide */
  expanded?: boolean
  open_style?: "minimal" | "framed"
  full_screen?: boolean
  /** Internal-only: set by wrap_custom_tool_result, never author-facing. */
  custom_display?: boolean
  /** HTML → RawHTML */
  footer?: string
  /** Collapsible disclosure body above the result body; renderer per details_type */
  details?: string
  /** Renders `details` through RawHTML (default) or the markdown pipeline */
  details_type?: "html" | "markdown"
  /** text → escaped */
  details_summary?: string
  /** Explicit author setting; unset lets the client's content policy decide */
  details_open?: boolean
}

/** One source in a `web_search_results` block. */
export type WebSearchSource = {
  url: string
  title?: string
  domain?: string
}

/**
 * A web search query. Consecutive `web_*` blocks group into one
 * `web_activity` block on the client.
 */
export type WebSearchBlock = {
  type: "web_search"
  version: 1
  query: string
  /** Provider search id, when the provider supplies one. */
  id?: string
}

/** Results paired with a preceding `web_search`. */
export type WebSearchResultsBlock = {
  type: "web_search_results"
  version: 1
  sources: WebSearchSource[]
  /** `id` of the `web_search` these results answer, when known. */
  search_id?: string
}

/**
 * Citations for the most recent `web_search`. The client merges `sources`
 * into the search and renders nothing for the block itself. Citations appear
 * only while no provider results are attached.
 */
export type WebSearchCitationsBlock = {
  type: "web_search_citations"
  version: 1
  sources: WebSearchSource[]
}

/** A fetched URL from a web search session. */
export type WebFetchBlock = {
  type: "web_fetch"
  version: 1
  url: string
  status?: "success" | "error"
}

/** Trusted HTML rendered through RawHTML. */
export type HtmlBlock = {
  type: "html_block"
  version: 1
  /** Trusted HTML → RawHTML */
  content: string
  /** Dependencies rendered before the island's HTML mounts. */
  html_deps?: HtmlDep[]
}

/** Structured blocks carried in segments or via block_insert. */
export type StructuredBlock =
  | ToolRequestBlock
  | ToolResultBlock
  | WebSearchBlock
  | WebSearchResultsBlock
  | WebSearchCitationsBlock
  | WebFetchBlock
  | HtmlBlock

/** One entry of `MessagePayload.segments`: a string segment or a structured block. */
export type SegmentPayload = StringSegment | StructuredBlock

export interface SlashCommandDef {
  name: string
  description: string
  /**
   * Whether invoking the command participates in the conversation: adds the
   * `/cmd args` user message and shows a pending/loading state. False means a
   * pure side effect (nothing added to the transcript, no loading).
   */
  echo: boolean
}

/** Detail payload of the cancelable `shiny:chat-slash-command` DOM event. */
export interface SlashCommandEventDetail {
  /** The chat id (use to target a specific chat instance). */
  readonly id: string
  /** The parsed command name (read-only). */
  readonly command: string
  /** The parsed user text after the command name (read-only). */
  readonly userText: string
  /**
   * Effective echo for this invocation. This is the one field a listener may
   * mutate (e.g. `e.detail.echo = true`) to change whether the command is shown
   * as a user message; `command`/`userText` are informational and not honored if mutated.
   */
  echo: boolean
}

export type MessagePayload = {
  id?: string
  role: "user" | "assistant"
  icon?: string
  segments: SegmentPayload[]
  attachments?: AttachmentPayload[]
  siblings?: { index: number; total: number }
}

/**
 * Fields shared by drawer content mutations. Omitted fields retain their
 * prior value; an empty string explicitly clears content or title.
 */
export type DrawerMutationPayload = {
  content?: string
  title?: string
  /** Dependencies accompanying replacement content. */
  html_deps?: HtmlDep[]
}

export type ChatAction =
  | { type: "message"; message: MessagePayload; html_deps?: HtmlDep[] }
  | { type: "chunk_start"; message: MessagePayload; html_deps?: HtmlDep[] }
  | {
      type: "chunk"
      content: string
      operation: "append" | "replace"
      content_type?: ContentType
      html_deps?: HtmlDep[]
    }
  | { type: "chunk_end" }
  | {
      /** Delivers one structured block mid-stream. The client appends it to the in-flight message's block list. */
      type: "block_insert"
      block: StructuredBlock
      html_deps?: HtmlDep[]
    }
  | { type: "clear"; greeting?: boolean }
  | {
      type: "update_input"
      value?: string
      placeholder?: string
      submit?: boolean
      focus?: boolean
      attachments?: AttachmentPayload[]
      attachment_mode?: "append" | "set"
    }
  | { type: "remove_loading" }
  | {
      /**
       * The server finished admitting the submission with this client message
       * ID without rejecting it. The browser then shows the held submission
       * in the message list, clears the composer content it retained, and
       * releases the lock taken by `INPUT_SENT` with `awaitAcceptance`.
       */
      type: "input_received"
      id: string
    }
  | {
      /**
       * The server rejected the submission with this client message ID
       * (it was not sent). The browser discards the held submission and
       * unlocks the composer, which still holds the text and attachments.
       */
      type: "input_rejected"
      id: string
    }
  | { type: "remove_message"; id: string }
  | { type: "update_cancel"; enable_cancel: boolean }
  | { type: "update_upload"; enable_upload: boolean }
  | {
      type: "greeting"
      content: string
      content_type: ContentType
      options: GreetingOptions
    }
  | {
      type: "greeting_start"
      content: string
      content_type: ContentType
      options: GreetingOptions
    }
  | {
      type: "greeting_chunk"
      content: string
      operation: "append" | "replace"
      content_type?: ContentType
    }
  | { type: "greeting_end" }
  | { type: "greeting_clear" }
  | { type: "update_slash_commands"; commands: SlashCommandDef[] }
  | ({ type: "drawer_show" } & DrawerMutationPayload)
  | { type: "drawer_hide" }
  | { type: "drawer_toggle" }
  | ({ type: "drawer_update" } & DrawerMutationPayload)
  | {
      type: "history_update"
      enabled: boolean
      conversations: ConversationMeta[]
      active_id: string | null
      /**
       * True when the active conversation was restored without a usable
       * model context: viewable but not continuable. Absent/false means
       * writable (older servers never send it).
       */
      active_read_only?: boolean
      active_read_only_reason?: ReadOnlyReason
      /** Explicit recovery is available from a known terminal incomplete node. */
      active_can_resubmit?: boolean
    }
  | {
      type: "history_navigate"
      /** Query string to push via history.replaceState, e.g. "?conv=<id>". Null clears the query. */
      url: string | null
      /** Conversation to record as current in localStorage (null on New chat). */
      active_id: string | null
      /** Used by bookmark-mode switches, where a soft URL update isn't sufficient. */
      reload?: boolean
    }
  | {
      type: "update_siblings"
      data: Record<number, { index: number; total: number }>
    }
  | {
      type: "update_exchange_metadata"
      data: Record<
        number,
        {
          status: "pending" | "ok" | "error" | "cancelled"
          retryable: boolean
          /** Parent checkpoint validity; absent on older servers. */
          parent_editable?: boolean
          preparation_failed?: boolean
          follow_up_denied?: boolean
          error_message?: string
        }
      >
    }
  | {
      type: "history_edit_projection"
      requestId: string
      index: number
      content: string
      attachments: AttachmentPayload[]
      /** Identity of the replacement already staged by the server. */
      exchange_id: string
    }
  | { type: "history_transition_complete"; requestId: string }
  | { type: "history_transition_rejected"; requestId: string; reason: string }

export type ShinyChatEnvelope = {
  id: string
  action: ChatAction
  html_deps?: HtmlDep[]
}

/** Runtime check that an unknown value has the shape of a ShinyChatEnvelope. */
export function isValidEnvelope(x: unknown): x is ShinyChatEnvelope {
  if (!x || typeof x !== "object") return false
  const obj = x as Record<string, unknown>
  if (typeof obj.id !== "string") return false
  if (!obj.action || typeof obj.action !== "object") return false
  if (typeof (obj.action as Record<string, unknown>).type !== "string")
    return false
  return true
}

export type ShinyClientMessage = {
  message: string
  headline?: string
  status?: "error" | "info" | "warning"
}

/** The user's submission: text plus any attachments, sent as one input value. */
export type UserInputValue = {
  client_message_id?: string
  text: string
  attachments: AttachmentPayload[]
}

/** Core transport: message passing between client and server. */
export interface ChatTransport {
  /**
   * Send the user's submission as the type-tagged `shinychat.userInput` value
   * for the given input id (read server-side as `input$<id>`). The shape
   * includes the optimistic row ID for capture-rejection correlation. Legacy
   * callers may still send a bare string without correlation.
   */
  sendInput(id: string, value: string | UserInputValue): void
  sendCancel(id: string): void
  sendSlashCommand(
    id: string,
    command: string,
    userText: string,
    echo: boolean,
    client_message_id?: string,
  ): void
  onMessage(id: string, callback: (action: ChatAction) => void): () => void
  sendHistorySelect(id: string, convId: string): void
  sendHistoryNew(id: string, requestId?: string): void
  sendHistoryRename(id: string, convId: string, title: string): void
  sendHistoryDelete(id: string, convId: string, requestId?: string): void
  sendMessageEdit(
    id: string,
    index: number,
    content: string,
    attachments?: AttachmentPayload[],
    requestId?: string,
  ): void
  sendMessageNavigate(
    id: string,
    index: number,
    direction: "prev" | "next",
    requestId?: string,
  ): void
  sendMessageResubmit(
    id: string,
    index: number,
    kind: "retry" | "regenerate",
    requestId: string,
  ): void
}

/** Shiny-specific lifecycle: DOM binding, dependency rendering, error display. */
export interface ShinyLifecycle {
  renderDependencies(deps: HtmlDep[]): Promise<void>
  bindAll(el: HTMLElement): Promise<void>
  unbindAll(el: HTMLElement): void
  showClientMessage(msg: ShinyClientMessage): void
}
