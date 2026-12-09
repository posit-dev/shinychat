import type { ReadOnlyReason } from "../transport/types"
import type { ChatMessageData } from "./state"
import type { HistorySnapshot } from "./historyStore"

const READ_ONLY_COPY_BY_REASON: Record<ReadOnlyReason, string> = {
  app_restore_failed:
    "This conversation can be viewed but not continued. Its saved application state couldn't be restored.",
  interrupted:
    "This conversation was interrupted and can be viewed but not continued. Start a New chat to continue chatting.",
  model_unavailable:
    "This conversation can be viewed but not continued. Its saved model context couldn't be loaded.",
}

// Servers that predate `readOnlyReason` only ever made a conversation
// read-only because its model context was unavailable.
const LEGACY_READ_ONLY_COPY = READ_ONLY_COPY_BY_REASON.model_unavailable

const NOT_SENT_COPY =
  "This message was not sent. Retry or edit it after the application is ready, or start a New chat."

type ReadOnlyCopyHistory = Pick<
  HistorySnapshot,
  "readOnly" | "readOnlyReason" | "canResubmit"
>

/**
 * Explanation shown in the composer while the conversation is read-only.
 *
 * Precedence: a cancelled exchange, then a selected exchange whose follow-up
 * was denied, then a resubmittable (not-sent) state, then the
 * server-provided `readOnlyReason`.
 */
export function readOnlyComposerCopy(
  history: ReadOnlyCopyHistory,
  messages: readonly ChatMessageData[],
): string {
  return (
    cancelledExchangeCopy(history, messages) ??
    followUpDeniedCopy(history, messages) ??
    (history.canResubmit
      ? NOT_SENT_COPY
      : history.readOnlyReason
        ? READ_ONLY_COPY_BY_REASON[history.readOnlyReason]
        : LEGACY_READ_ONLY_COPY)
  )
}

/**
 * Composer copy for a selected exchange that the user cancelled.
 *
 * A cancelled exchange whose saved model context is invalid is published as
 * `active_read_only` with no reason and `preparation_failed` exchange
 * metadata. The generic copy would describe it as "not sent" or as an
 * unloadable model context; neither is true of a cancelled response.
 *
 * The selected exchange is the one on the last displayed message that
 * carries `exchange` metadata (the server publishes it for visible user
 * messages only, and a terminal incomplete exchange is always the leaf).
 * Returns `null` for anything else so the caller keeps its existing copy:
 * not-sent errors, reasoned read-only states, and non-terminal exchanges are
 * deliberately out of scope.
 */
function cancelledExchangeCopy(
  history: ReadOnlyCopyHistory,
  messages: readonly ChatMessageData[],
): string | null {
  if (!history.readOnly || history.readOnlyReason !== undefined) return null

  const selected = selectedExchange(messages)
  if (selected?.status !== "cancelled" || !selected.preparation_failed) {
    return null
  }

  if (history.canResubmit) {
    return "This response was cancelled. Retry or edit your message, or start a New chat."
  }
  // While the stopped producer drains, `active_can_resubmit` is false even
  // though Retry/Edit will follow. The client cannot tell that apart from a
  // parent that fails the server's stricter rewind preflight, so the copy
  // is conditional rather than a promise. A parent known to be invalid, or
  // an absent flag (older servers), cannot recover and takes the final copy.
  if (selected.parent_editable === true) {
    return "This response was cancelled and may still be stopping. If the conversation can be continued, Retry and Edit will appear when it finishes. Otherwise, start a New chat."
  }
  return "This response was cancelled and can be viewed but not continued. Start a New chat to continue chatting."
}

/**
 * Composer copy for a selected leaf whose exchange was sent but whose saved
 * model context is invalid, so typed follow-up is denied
 * (`follow_up_denied`). The response may well have completed, so this never
 * says the message was "not sent".
 */
function followUpDeniedCopy(
  history: ReadOnlyCopyHistory,
  messages: readonly ChatMessageData[],
): string | null {
  if (!history.readOnly || history.readOnlyReason !== undefined) return null
  if (!selectedExchange(messages)?.follow_up_denied) return null

  if (history.canResubmit) {
    return "This conversation can't be continued from this response because its saved context couldn't be verified. Retry or edit your message, or start a New chat."
  }
  return "This conversation can be viewed but not continued from this response because its saved context couldn't be verified. Start a New chat to continue chatting."
}

/** The exchange on the last displayed message that carries `exchange`. */
function selectedExchange(
  messages: readonly ChatMessageData[],
): ChatMessageData["exchange"] {
  for (let i = messages.length - 1; i >= 0; i--) {
    const exchange = messages[i]!.exchange
    if (exchange) return exchange
  }
  return undefined
}
