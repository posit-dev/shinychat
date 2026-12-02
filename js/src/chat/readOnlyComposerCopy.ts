import type { ChatMessageData } from "./state"
import type { HistorySnapshot } from "./historyStore"

/**
 * Composer copy for a selected explicit cancelled exchange.
 *
 * A cancelled row whose saved model context is invalid is published as
 * `active_read_only` with no reason and `preparation_failed` exchange
 * metadata, which the generic read-only copy would describe as "not sent" or
 * as an unloadable model context. Neither is true of a cancelled response.
 *
 * The selected row is the last transcript row that carries exchange
 * metadata (the server publishes metadata for visible user rows only, and a
 * terminal incomplete row is always the leaf). Returns `null` for anything
 * else so the caller keeps its existing copy: not-sent errors, reasoned
 * read-only states, and non-terminal rows are deliberately out of scope.
 */
export function cancelledReadOnlyCopy(
  history: Pick<HistorySnapshot, "readOnly" | "readOnlyReason" | "canResubmit">,
  messages: readonly ChatMessageData[],
): string | null {
  if (!history.readOnly || history.readOnlyReason !== undefined) return null

  let selected: ChatMessageData["exchange"]
  for (let i = messages.length - 1; i >= 0; i--) {
    selected = messages[i]!.exchange
    if (selected) break
  }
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
