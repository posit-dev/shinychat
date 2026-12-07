import type {
  ConversationMeta,
  ChatTransport,
  ReadOnlyReason,
} from "../transport/types"
import { getShinyTransport } from "../transport/shiny-transport"
import { uuid } from "../utils/uuid"

/**
 * How long an expected-history chat may wait for the server's first
 * `history_update` before the diagnostic warning fires. The warning is
 * purely informational: it never changes admission or unlocks the composer.
 */
const HISTORY_INIT_WARNING_MS = 5000

function historyInitWarningMessage(elementId: string): string {
  const chat = elementId ? `Chat "${elementId}"` : "This chat"
  return (
    `${chat} is still waiting for the server to initialize chat history ` +
    "(no history_update has arrived), so the message box stays locked. " +
    "The server may still be starting up or restoring a conversation. " +
    "If this app manages its own chat loop without chat_server(), " +
    "disable history in the UI: chat_ui(history = FALSE) in R or " +
    "chat_ui(history = False) in Python."
  )
}

export interface HistorySnapshot {
  initialized: boolean
  enabled: boolean
  conversations: readonly ConversationMeta[]
  activeId: string | null
  /**
   * True when the active conversation could not be fully restored:
   * viewable but not continuable. Kept separate from `busy` and
   * `historyTransitionPending`; stream start/end never clears it.
   */
  readOnly: boolean
  readOnlyReason?: ReadOnlyReason
  canResubmit: boolean
  busy: boolean
  connected: boolean
  /**
   * True while a server-side history owner takes each submission and
   * answers with acceptance or rejection: the composer holds the user's
   * input until the server responds. Seeded from the markup-time
   * `data-shinychat-history` attribute before the first `history_update`
   * (the server may be restoring a conversation, so `enabled` alone cannot
   * decide); derived from `enabled` afterwards. `enabled: false` withdraws
   * the signal and releases any pending hold.
   */
  holdsInputForServer: boolean
  historyTransitionPending: string | null
}

export interface HistoryActions {
  select(id: string): void
  create(): void
  rename(id: string, title: string): void
  delete(id: string): void
}

const initialSnapshot: HistorySnapshot = Object.freeze({
  initialized: false,
  enabled: false,
  conversations: Object.freeze([]),
  activeId: null,
  readOnly: false,
  canResubmit: false,
  busy: false,
  connected: false,
  holdsInputForServer: false,
  historyTransitionPending: null,
})

type Listener = () => void

export class HistoryStore {
  private snapshot: HistorySnapshot = initialSnapshot
  private listeners = new Set<Listener>()
  private transport: ChatTransport | null = null
  private editProjectionApplied = false
  private initWarningTimer: ReturnType<typeof setTimeout> | null = null

  constructor(readonly elementId: string) {}

  readonly actions: HistoryActions = {
    select: (conversationId) => {
      const transport = this.activeTransport()
      if (transport && !this.isMutationBlocked()) {
        transport.sendHistorySelect(this.elementId, conversationId)
      }
    },
    create: () => {
      const transport = this.activeTransport()
      if (!transport || this.isMutationBlocked()) return
      const requestId =
        this.snapshot.activeId === null || !this.hasHistoryOwner()
          ? undefined
          : this.beginTransition()
      if (requestId === undefined) {
        transport.sendHistoryNew(this.elementId)
      } else {
        transport.sendHistoryNew(this.elementId, requestId)
      }
    },
    rename: (conversationId, title) => {
      const transport = this.activeTransport()
      if (!transport || this.isMutationBlocked()) return
      transport.sendHistoryRename(this.elementId, conversationId, title)
    },
    delete: (conversationId) => {
      const transport = this.activeTransport()
      if (!transport || this.isMutationBlocked()) return
      const requestId =
        conversationId === this.snapshot.activeId && this.hasHistoryOwner()
          ? this.beginTransition()
          : undefined
      if (requestId === undefined) {
        transport.sendHistoryDelete(this.elementId, conversationId)
      } else {
        transport.sendHistoryDelete(this.elementId, conversationId, requestId)
      }
    },
  }

  getSnapshot = (): HistorySnapshot => this.snapshot

  subscribe = (listener: Listener): (() => void) => {
    retainRegistryEntry(this.elementId, this)
    this.listeners.add(listener)
    return () => {
      this.listeners.delete(listener)
      cleanupRegistryEntry(this.elementId, this)
    }
  }

  setTransport(transport: ChatTransport | null): void {
    this.transport = transport
    this.publish({ ...this.snapshot, connected: transport !== null })
  }

  /**
   * Seed the pre-initialization history-ownership signal from the
   * markup-time `data-shinychat-history` attribute. Before the first
   * `history_update` the store cannot know whether the server is
   * restoring a conversation, so the attribute is the only signal that
   * submissions must hold for the server's answer. The first
   * `history_update` replaces the seed with `enabled`.
   *
   * Seeding also arms a one-shot diagnostic warning: if the server never
   * sends `history_update` (for example a manual `chat_ui()` +
   * `chat_append()` loop with the new history default), the developer
   * should hear about it. The warning is cancelled by the first update and
   * by teardown, never mutates state, and fires at most once per element
   * lifecycle; a chat without the expectation attribute never arms it.
   */
  expectHistory(): void {
    if (this.snapshot.initialized || this.snapshot.holdsInputForServer) return
    this.publish({ ...this.snapshot, holdsInputForServer: true })
    this.armInitWarning()
  }

  /**
   * Stop the diagnostic warning without touching any history state. The
   * registry teardown calls this so a store removed with its chat element
   * cannot warn afterwards.
   */
  dispose(): void {
    if (this.initWarningTimer !== null) {
      clearTimeout(this.initWarningTimer)
      this.initWarningTimer = null
    }
  }

  updateHistory({
    enabled,
    conversations,
    activeId,
    readOnly = false,
    readOnlyReason,
    canResubmit = false,
  }: {
    enabled: boolean
    conversations: ConversationMeta[]
    activeId: string | null
    readOnly?: boolean
    readOnlyReason?: ReadOnlyReason
    canResubmit?: boolean
  }): void {
    // Any `history_update`, enabled or disabled, is the authoritative answer
    // to "is a history owner coming?"; the diagnostic warning is no longer
    // needed either way.
    this.dispose()

    const nextConversations = conversationsEqual(
      this.snapshot.conversations,
      conversations,
    )
      ? this.snapshot.conversations
      : Object.freeze(
          conversations.map((conversation) => ({ ...conversation })),
        )

    // After initialization, `enabled` decides ownership: `true` means a
    // history owner is attached. Losing it (`enabled: false`) withdraws the
    // hold and releases any pending transition, mirroring the old
    // protocol-change release; a legacy server that never sends
    // `history_update` keeps its seeded/absent signal.
    const holdsInputForServer = enabled
    const holdsChanged =
      holdsInputForServer !== this.snapshot.holdsInputForServer
    this.publish({
      initialized: true,
      enabled,
      conversations: nextConversations,
      activeId,
      readOnly,
      readOnlyReason: readOnly ? readOnlyReason : undefined,
      canResubmit,
      busy: this.snapshot.busy,
      connected: this.snapshot.connected,
      holdsInputForServer,
      historyTransitionPending: !holdsChanged
        ? this.snapshot.historyTransitionPending
        : null,
    })
  }

  setBusy(busy: boolean): void {
    this.publish({ ...this.snapshot, busy })
  }

  beginEditTransition(): string | null {
    if (!this.hasHistoryOwner() || this.isMutationBlocked()) return null
    return this.beginTransition()
  }

  beginNavigationTransition(): string | null {
    if (!this.hasHistoryOwner() || this.isMutationBlocked()) return null
    return this.beginTransition()
  }

  acceptEditProjection(requestId: string): boolean {
    if (
      this.snapshot.historyTransitionPending !== requestId ||
      this.editProjectionApplied
    )
      return false
    this.editProjectionApplied = true
    // Projection installs the ordinary input/loading state immediately after
    // this call. Mark history busy first so no mutation can slip between the
    // matching wire action and React's state commit.
    this.setBusy(true)
    return true
  }

  isMutationBlocked(): boolean {
    return this.snapshot.busy || this.hasPendingTransition()
  }

  completeHistoryTransition(requestId: string): boolean {
    if (this.snapshot.historyTransitionPending !== requestId) return false
    this.publish({ ...this.snapshot, historyTransitionPending: null })
    return true
  }

  get listenerCount(): number {
    return this.listeners.size
  }

  private activeTransport(): ChatTransport | null {
    return this.snapshot.connected ? this.transport : null
  }

  private hasPendingTransition(): boolean {
    return this.snapshot.historyTransitionPending !== null
  }

  private hasHistoryOwner(): boolean {
    return this.snapshot.holdsInputForServer
  }

  private armInitWarning(): void {
    if (this.snapshot.initialized) return
    this.dispose()
    this.initWarningTimer = setTimeout(() => {
      this.initWarningTimer = null
      // One-shot: the timer is not rearmed, and expectHistory() early-returns
      // while the seed stands, so a still-uninitialized chat warns at most
      // once per element lifecycle. Re-emitting would not help a developer
      // who has already seen the warning.
      if (this.snapshot.initialized) return
      getShinyTransport().showClientMessage({
        status: "warning",
        message: historyInitWarningMessage(this.elementId),
      })
    }, HISTORY_INIT_WARNING_MS)
  }

  private beginTransition(): string {
    const requestId = uuid()
    this.editProjectionApplied = false
    this.publish({ ...this.snapshot, historyTransitionPending: requestId })
    return requestId
  }

  private publish(next: HistorySnapshot): void {
    if (snapshotsEqual(this.snapshot, next)) return
    this.snapshot = Object.freeze(next)
    for (const listener of this.listeners) {
      listener()
    }
  }
}

interface RegistryEntry {
  store: HistoryStore
  owners: Map<symbol, ChatTransport>
  cleanupGeneration: number
}

const registry = new Map<string, RegistryEntry>()

export interface HistoryStoreRegistration {
  store: HistoryStore
  release(): void
}

export function getHistoryStore(elementId: string): HistoryStore {
  let entry = registry.get(elementId)
  if (!entry) {
    entry = {
      store: new HistoryStore(elementId),
      owners: new Map(),
      cleanupGeneration: 0,
    }
    registry.set(elementId, entry)
  }
  return entry.store
}

/**
 * Claim a chat's shared history state for one mounted ChatApp.
 *
 * A second live owner may share the same transport, but a different transport
 * is rejected because its history actions would otherwise be routed
 * unpredictably. The store itself outlives a temporary lack of owners while
 * React subscribers remain mounted, allowing late consumers to replay state.
 */
export function acquireHistoryStore(
  elementId: string,
  transport: ChatTransport,
): HistoryStoreRegistration {
  const store = getHistoryStore(elementId)
  const entry = registry.get(elementId)!

  const existingTransport = entry.owners.values().next().value as
    | ChatTransport
    | undefined
  if (existingTransport && existingTransport !== transport) {
    throw new Error(
      `History store for "${elementId}" is already owned by a different ChatTransport.`,
    )
  }

  entry.cleanupGeneration += 1
  const owner = Symbol(elementId)
  entry.owners.set(owner, transport)
  entry.store.setTransport(transport)

  let released = false
  return {
    store,
    release() {
      if (released) return
      released = true
      const current = registry.get(elementId)
      if (!current || current.store !== entry.store) return

      current.owners.delete(owner)
      const nextTransport = current.owners.values().next().value as
        | ChatTransport
        | undefined
      current.store.setTransport(nextTransport ?? null)
      cleanupRegistryEntry(elementId, current.store)
    },
  }
}

function cleanupRegistryEntry(elementId: string, store: HistoryStore): void {
  const entry = registry.get(elementId)
  if (
    !entry ||
    entry.store !== store ||
    entry.owners.size !== 0 ||
    store.listenerCount !== 0
  )
    return

  const cleanupGeneration = ++entry.cleanupGeneration
  queueMicrotask(() => {
    const current = registry.get(elementId)
    if (
      current?.store === store &&
      current.cleanupGeneration === cleanupGeneration &&
      current.owners.size === 0 &&
      store.listenerCount === 0
    ) {
      store.dispose()
      registry.delete(elementId)
    }
  })
}

function retainRegistryEntry(elementId: string, store: HistoryStore): void {
  const entry = registry.get(elementId)
  if (entry?.store === store) {
    entry.cleanupGeneration += 1
  }
}

function conversationsEqual(
  a: readonly ConversationMeta[],
  b: readonly ConversationMeta[],
): boolean {
  return (
    a.length === b.length &&
    a.every(
      (conversation, index) =>
        conversation.id === b[index]?.id &&
        conversation.title === b[index]?.title &&
        conversation.created_at === b[index]?.created_at &&
        conversation.updated_at === b[index]?.updated_at,
    )
  )
}

function snapshotsEqual(a: HistorySnapshot, b: HistorySnapshot): boolean {
  return (
    a.initialized === b.initialized &&
    a.enabled === b.enabled &&
    a.conversations === b.conversations &&
    a.activeId === b.activeId &&
    a.readOnly === b.readOnly &&
    a.readOnlyReason === b.readOnlyReason &&
    a.canResubmit === b.canResubmit &&
    a.busy === b.busy &&
    a.connected === b.connected &&
    a.holdsInputForServer === b.holdsInputForServer &&
    a.historyTransitionPending === b.historyTransitionPending
  )
}

export function resetHistoryStoreRegistryForTests(): void {
  for (const entry of registry.values()) {
    entry.store.dispose()
  }
  registry.clear()
}

export function isHistorySubmissionBlocked(snapshot: HistorySnapshot): boolean {
  return (
    snapshot.historyTransitionPending !== null ||
    (snapshot.holdsInputForServer && !snapshot.initialized)
  )
}
