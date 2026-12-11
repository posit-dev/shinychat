import { memo, useCallback, useState } from "react"
import { ChatMessage } from "./ChatMessage"
import { MessageErrorBoundary } from "./MessageErrorBoundary"
import { exchangeOffersRecovery, type ChatMessageData } from "./state"
import type { SubmitKey } from "./tiptap/submitShortcut"
import type { AttachmentPayload } from "./attachments"

export interface ChatMessagesProps {
  messages: ChatMessageData[]
  iconAssistant?: string
  onEdit?: (
    index: number,
    content: string,
    attachments: AttachmentPayload[],
  ) => boolean | "retained" | void
  editLocked?: boolean
  isEditLocked?: () => boolean
  onNavigate?: (index: number, direction: "prev" | "next") => void
  onRetry?: (index: number) => void
  siblingNavigationPending?: boolean
  disabled?: boolean
  /** Read-only conversation: hide edit/retry; sibling navigation stays usable. */
  readOnly?: boolean
  canResubmit?: boolean
  inputId: string
  submitKey?: SubmitKey
  uploadAccept?: string[]
  maxUploadSize?: number | null
  enableUpload?: boolean
  thinkingShowAfter?: number
}

export const ChatMessages = memo(function ChatMessages({
  messages,
  iconAssistant,
  onEdit,
  editLocked,
  isEditLocked,
  onNavigate,
  onRetry,
  siblingNavigationPending,
  disabled,
  readOnly,
  canResubmit = false,
  inputId,
  submitKey,
  uploadAccept,
  maxUploadSize,
  enableUpload,
  thinkingShowAfter,
}: ChatMessagesProps) {
  // Only one message can be edited at a time: opening edit on any message
  // overwrites this id, which implicitly closes whichever one was open. Keyed
  // by id (not list index) so it stays anchored to the right message if the
  // list reorders or shrinks while an edit is open.
  const [editingId, setEditingId] = useState<string | null>(null)

  // Stable across renders so ChatMessage's memo() can skip re-rendering
  // untouched messages (critical on long threads during streaming).
  const handleStartEdit = useCallback((id: string) => setEditingId(id), [])
  const handleCancelEdit = useCallback(() => setEditingId(null), [])

  return (
    <>
      {messages.map((msg, i) => (
        <MessageErrorBoundary key={msg.id}>
          <ChatMessage
            message={msg}
            index={i}
            iconAssistant={iconAssistant}
            onEdit={onEdit}
            editLocked={editLocked}
            isEditLocked={isEditLocked}
            onNavigate={onNavigate}
            onRetry={onRetry}
            siblingNavigationPending={siblingNavigationPending}
            disabled={disabled}
            readOnly={
              readOnly && !(canResubmit && exchangeOffersRecovery(msg.exchange))
            }
            inputId={inputId}
            submitKey={submitKey}
            uploadAccept={uploadAccept}
            maxUploadSize={maxUploadSize}
            enableUpload={enableUpload}
            thinkingShowAfter={thinkingShowAfter}
            isEditing={msg.id === editingId}
            onStartEdit={handleStartEdit}
            onCancelEdit={handleCancelEdit}
          />
        </MessageErrorBoundary>
      ))}
    </>
  )
})
