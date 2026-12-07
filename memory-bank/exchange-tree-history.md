# Exchange-tree history

This is the design reference for exchange-tree conversation history: the domain model, lifecycle, and rules that should remain consistent across Python and R. It explains the shape of the solution rather than every implementation mechanism. Use the [implementation map](#implementation-map) for source-level detail, [R divergences](#r-divergences) for where R intentionally differs from Python, and the [port contract](#port-contract) when extending the foundation to another language or client.

**Implementation status:** Python, R, and the shared JavaScript frontend implement this foundation. R's public history registration (`chat_server()` / `chat_enable_history()`) attaches the schema-2 exchange-tree owner: correlated (server-owned) admission, schema-2 capture and persistence, sibling Retry/Edit, restore and recovery, server bookmarks, the admission announcement for browser/url restore, and the v1 importer. Where R differs from Python by accepted decision, see [R divergences](#r-divergences); the rest of this document describes both. Record schema version is 2. Capture/restore callback roles are called `on_save`/`on_restore` here; language-specific API signatures belong in package documentation.

For rendering and HTML trust boundaries, see [Content Rendering](content-rendering.md). For Python upgrade procedures, see the [migration guide](../pkg-py/docs/migrating-to-0.8.0.qmd).

## Mental model

History preserves three independent facts about a conversation:

| Fact | Authority | Examples |
|---|---|---|
| Display content | Server-owned transcript and captured messages | Accepted input, UI-only appends, structured blocks, attachments |
| Model context | Attached model client, through an adapter | Turns, tool results, system prompt, compacted context |
| Application state | App capture/restore callbacks | Selected dataset, filter, tab, model selector |

These facts are correlated when recorded, not reconciled afterward. A tool loop can produce several turns; UI-only content can have no turn; context compaction need not change the displayed answer. Display/model disagreement is allowed by design. History must not reconstruct either representation by guessing from roles or message counts.

An **exchange** owns an optional submitted input and its captured content; staging the input does not accept it. A **position** is a node on a conversation path. A **checkpoint** is a position eligible as a coherent saved-state destination. Having content, having a checkpoint, and having successfully persisted it are different things.

```mermaid
flowchart TD
    root["Starting position: All"] --> west["West question and answer"]
    root --> east["Edited East question and answer"]
    west --> followup["Follow-up from West"]
```

Suppose a tool changes the region filter while answering West. The starting position records All and the pre-question model context; the completed West position records West and its answer's context. Editing the first question to East restores the starting position before replacement work. West and its follow-up remain stored. Browsing back restores the remembered West destination's values, not the live East filter. The selected position determines restoration; navigating must not capture stale outgoing UI state over another branch.

## Record shape and ownership

A partition `(chat_id, scope)` holds multiple conversations. Each conversation has metadata, a node map, and `active_leaf`; there is no global exchange tree.

Each node has parent/child links, remembered `selected_child`, optional input, captured messages, versioned state entries, response outcome, and checkpoint classification. The root is the unique parentless node, not a hard-coded identifier.

- **`active_leaf` selects a root-to-position path.** Other branches remain stored but are not displayed.
- **`selected_child` remembers a choice at each parent.** Switching branches preserves the other branch's remembered descendants.
- **Checkpoint selection stays inside a chosen subtree.** It follows eligible remembered children, falls back to the newest eligible child when needed, and returns a valid destination or none. Browsing also admits a known terminal incomplete outcome (a not-sent preparation, or an explicit `cancelled` + `invalid` exchange); this is a display destination, not a model checkpoint. An invalid flag alone never grants that capability.
- **Inputless positions are real.** Pre-input programmatic content and independent responses can occupy them. They can be ancestors/destinations, but direct edit/retry/regenerate targets require accepted input.

Ownership is divided by responsibility, independent of language-specific class boundaries:

| Owner | Responsibility |
|---|---|
| Transcript | Committed server display content and accepted-input identity |
| Recorder | Working tree, capture boundaries, stream association, ordered snapshot writes |
| Controller | Preflight, selection, restore/rewind, conversation management, metadata publication |
| Model adapter | Capture/apply actual compatible client context |
| Store | Persist detached records within a partition |
| Browser | Presentation, optimistic input, readiness and correlated transitions—not checkpoint validity |

Admitted transcript content is captured even when no model turn explains it. Captured messages retain source specifications—roles, segments/content types, icons, attachments—and replay through the normal rendering pipeline. Restore does not rerun provider display methods to reinterpret old answers. This is source-content fidelity, not identical pixels after CSS/rendering changes. Greetings are ambient presentation outside the transcript; the separate MarkdownStream output component is also outside history capture.

Display is captured from what the exchange emitted, independently of the model context, for every terminal outcome (`ok`, `error`, `cancelled`): buffered programmatic UI plus the reply the stream actually displayed, in commit order, with no empty assistant row when nothing was displayed. The accepted `input` is the sole owner of the user's row, and `messages` holds only the content displayed after it, so both languages replay `input` then `messages` and no outcome stores the input twice. No language may derive a stored reply from model turns, because a slash handler or a wrapped stream can display something the turns never contain. Because `input` and `messages` are one shape, the browser's visible-index rule is shared too: an input-bearing node occupies one row for `input` plus one per stored message, an inputless position only its messages, and Edit/Retry resolve a browser message index against that selected display path, not against model turns. Implementations: Python `iter_visible_inputs()` and `_replay_exchange_display()`; R `hist_v2_display_path()` and `hist_v2_display_messages()` (see the [R entry points](#r-entry-points)). There is no schema-version bump and no migration of records written by unreleased development builds.

Streams retain their opening exchange association for chunks and terminal events, never whichever node later becomes active. Independent responses must not reopen a completed exchange. Browser message indices resolve against the selected display path; they are not model-turn indices.

## Capture lifecycle

### Ordinary exchange

1. **Prepare input.** The browser can show an optimistic row; the server prepares detached input with exchange identity. Preparation is not acceptance.
2. **Capture and commit admission.** The first accepted input captures the starting model/app frame once, with one `on_save` call, before provider work. Capture it on the eligible starting position (root or inputless position) if it has no children, or on the new exchange if it already has children. For later input, capture model-only changes on the new exchange if the predecessor already has children. Otherwise Python captures them on the coherent predecessor at admission; R records them at response completion to preserve turn-rewrite snapshots. Validate unresolved predecessors without capturing their state. Later input captures app values on the new exchange in either case. Required model capture/validation precedes the shared transcript/tree commit. The new exchange is a child of the previous active position.
3. **Capture live content.** Application/provider work produces server messages and stream updates. They update transcript and working tree; chunks do not persist partial-response snapshots.
4. **Complete the response.** Terminal capture records actual client context and outcome. Required app capture follows reactive settlement, when response results and their reactive consequences are available. These two stages form one conceptual response-completion event.
5. **Persist and publish.** Detached snapshots record state and checkpoint classification; settled outcome metadata informs the live browser before fallible post-save hooks, without reload. Eligible failed/cancelled responses expose Retry, and successful replacement clears stale retry/error metadata. Capture, persistence, and publication can fail at different boundaries.

If model capture fails before admission commits, neither owner accepted the input. When the chat has a history owner, the browser holds a composer submission out of its message list, with the text and attachments still in a locked composer, until the server sends `input_received` (admitted: the row and loading placeholder appear and the composer clears together) or `input_rejected` (the held submission is discarded and the composer unlocks with its content intact). No optimistic row exists to remove, so rejection needs no positional metadata refresh. Programmatic submits take the same hold but never clear or overwrite the composer, and programmatic input updates wait out the lock. History ownership is declared in markup (`data-shinychat-history`, present because before the first `history_update` the server may be restoring a conversation) and attached once a `history_update` arrives with `enabled: true`; a server that never attaches a history owner is a legacy server, which sends no acknowledgement, so it appends the row and clears on submit as before. Until the first `history_update`, the markup declaration keeps the composer locked, so a page with the attribute but no history server (for example a hand-written `chat_ui()` loop that did not opt out) waits indefinitely. The browser's only response is a developer diagnostic: if the store is still uninitialized five seconds after it expects history, `HistoryStore` emits one warning per chat element through `ShinyTransport.showClientMessage()` (Shiny logs it and, in client dev mode, shows it in the Shiny Client Console). The first `history_update`, enabled or disabled, or element teardown cancels it. It never changes admission, `initialized`, or the composer lock, and its wording is conditional because a slow valid restore can also trigger it. Withdrawing history automatically when no owner exists is deliberately not part of this contract. Persistence failure after commit must not be treated as unaccepted input. For later input, an unresolved predecessor is validated, not promoted; superseded candidate positions on its path are invalidated.

First input captures the starting condition once, not an earlier startup configuration. The model/app pair is staged together; failed automatic app capture retains prior state or its absence, not only a new model half. When the first-input capture fails on a root with no previously saved frame, the root is finished but marked invalid rather than claiming a valid empty start. Explicit programmatic content can create a record before input; an actively streamed or otherwise ineligible root is not recaptured as a settled starting checkpoint.

### Outcome, reliability, and durability

| Question | Representation |
|---|---|
| What happened to the response? | `pending`, `ok`, `error`, or `cancelled` |
| Is the position a coherent destination? | `candidate`, `valid`, or `invalid` checkpoint |
| Did it reach storage? | Successful detached snapshot write |

Handled provider errors and ordinary cancellation can yield valid checkpoints. Successful answers can fail required capture. History captures the client's actual context, including representable failed/partial outcomes; it does not silently remove turns to invent a cleaner continuation. A complete non-streamed assistant append also captures context, not display alone. Python's built-in client treats a cooperative Stop as cancellation even when the provider iterator returns normally, and clears the cancellation flag for the next submission. A Stop observed before terminal settlement counts as cancellation even if the last visible chunk has arrived. R's Stop reaches the same checkpoint by a different route for ordinary ellmer responses: it first writes a display-only `cancelled` + `invalid` terminal, because the producer may still be pulling the client, and promotes it to a `cancelled` checkpoint at the stream's final drain, once ellmer has closed the partial assistant turn (see [R divergences](#r-divergences)). Slash handlers, arbitrary producers, no-pull Stops and capture or persistence failures stay `cancelled` + `invalid`. Python's live Stop captures a `cancelled` checkpoint directly; if that capture fails, the node it leaves (`cancelled`, `invalid`) is read the same way instead of as an unresolved producer. Readers in both languages classify an explicit `cancelled` + `invalid` input-bearing node as terminal incomplete, like a not-sent node; a legacy `cancelled` node with no explicit checkpoint derives `valid` and stays an ordinary checkpoint.

Older schema-2 records without explicit checkpoint classification derive terminal positions as valid and pending ones as candidates, with an empty-root exception. This is a legacy assumption, not retrospective detection of capture failures. New writes classify explicitly.

| Boundary | Capture/restore contract |
|---|---|
| First accepted input, eligible starting position | Capture paired model/app state on the starting position if it has no children; otherwise capture the frame on the new exchange |
| Later accepted input | If the predecessor already has children, capture model-only changes on the new exchange. Otherwise Python captures them on the coherent predecessor at admission; R records linear drift at response completion. Validate unresolved context without recapturing the predecessor; app values go on the new exchange |
| Stream chunks | Working content only; no checkpoint capture or partial-response write |
| Response completion | Terminal model capture, then required settled app capture; valid only when required capture succeeds. If the response finishes late at a position that now has children, record the outcome without writing state or establishing a new checkpoint |
| Explicit save | Strict capture at a coherent position without children. At a coherent position with children, keep the `on_save` callback lifecycle and persist the position as already recorded, without writing state or warning about the skip. Save does not settle an in-flight response |
| Leave/rewind/disconnect | Capture model-only changes on the coherent position being left only if it has no children. Otherwise skip outgoing state writes silently, including on navigation, switch, New chat, and disconnect. No new app values |
| Load/browse/replay | Apply saved state, never capture app values merely for selection |
| Rename/retitle/pointer update | Metadata-only, not state capture |

Automatic app-capture failure warns and retains prior state without certifying a new coherent response checkpoint. Explicit save raises capture errors. Disconnect flush precedes cleanup, publishes no client update, and cannot turn unfinished work into a completed checkpoint.

## State resolution

A state entry has `kind`, `version`, `mode`, and JSON `data`. Builtin entry version 1 is separate from record schema version 2.

The Python schema-2 reader preserves unknown fields on records, nodes, state entries, error entries, and captured messages, attachments, and structured blocks, so a read/modify/write by this version does not drop fields written by a newer writer. For optional fields, null and absent mean the same: records are written with `exclude_none`, so a top-level null is omitted, known or unknown. A state entry this version recaptures is replaced whole, because the old entry's unknown fields described the old data. A state-entry field can therefore be dropped whenever an older writer recaptures the entry; if it must survive, put it on the node or bump the entry's `version`. The persisted models declare `extra="allow"`, and client input is parsed with `model_validate(..., extra="ignore")`, which discards unknown keys recursively. That covers browser attachments at submission and edit, and bookmark-restored messages, which can come from a client-editable URL. Client-chosen keys therefore never enter saved records.

| Namespace | Capture and resolution |
|---|---|
| `shinychat:turns` | Exact-prefix deltas against the branch parent's effective saved context; full snapshots when no baseline is usable or the prefix comparison fails. Existing snapshot entries and compatible legacy deltas remain readable |
| `shinychat:system_prompt` | Sparse whole-value snapshots, resolved separately from turns |
| `shinychat:values` | Sparse whole-object snapshots, resolved for app restoration |

Sparse means inheritance, not object patching. Missing entries inherit the nearest effective ancestor. An empty values object clears an older object; no values entry resolves to `{}`. A null prompt inherits, an empty string records a clear, and no effective prompt leaves the live prompt unchanged. Adapters implement the clear using their client's semantics.

A node's recorded state entries are final once it has children. Keep a capture on its target if the target has no children. If it has children, capture on the new child of that target when the operation creates one; otherwise skip the state write. Missing entries still resolve through the recorded ancestor path. A new capture cannot change what an older branch inherits, so the write path no longer pins state onto existing children. Legacy records with pinned children still resolve those entries as ordinary snapshots or deltas, with no migration or schema bump.

Turn capture stores an exact-prefix delta when it can. The current provider-serialized, JSON-normalized turn list is compared against the effective saved context of the target node's parent on its branch — never an unrelated last-captured node or a mutable global cursor. An exact prefix stores only the added suffix; an unchanged context is not copied again. Without a usable baseline (the starting checkpoint) or when the comparison fails — compaction, truncation, or any rewritten earlier turn — capture stores a complete snapshot instead. "Changed drastically" means exact-prefix comparison failure, not a heuristic threshold; comparison is over serialized model state, never roles, display positions, or turn counts. Canonical JSON comparison distinguishes booleans from numbers and ignores object-key order. This keeps append-only histories linear in stored turn payloads instead of quadratic, and rewrites keep full snapshots so no rewritten-prefix reconciliation is ever inferred. The representation reuses the existing state-entry modes, so no schema revision is introduced and existing full-snapshot records stay readable. Remaining snapshot costs are accepted: starting checkpoints and rewritten contexts store full lists, and complete records keep repeating each exchange's UI message payloads, which this policy does not deduplicate.

Capture stages state on a detached working copy and commits state dictionaries only after required hooks succeed. JSON round-trip representation applies to memory/custom/file storage alike; unsupported objects and non-finite numbers reject capture. Native-value/key conversions belong to each serializer's documented contract, not a promise to restore original language objects.

**Preflight precedes destructive application.** Ordered capture, restore, and rewind registries have distinct roles. A plan gathers root-to-target entries for each namespace, validates them, and prepares compatible model context. Unknown namespaces are not silently ignored. Known turn kind/version or prompt-capability incompatibility can instead make context unavailable: full restore may show display read-only, while writable rewind rejects continuation.

Recorded prompt applies before turns. App values are validated/folded separately and passed detached to `on_restore`, not through model hooks. Rewind also considers the previous recorded path: an unchanged recorded prompt must not clobber a live app override. Full restore reapplies recorded prompt before the app can override it again. Replay suppresses capture so loading cannot manufacture exchanges or provider work.

## Selection and replacement

| Action | Destination/effect |
|---|---|
| Follow-up | New child of active position; other branches remain stored |
| Edit | Checkpointed parent of active-path input, then replacement input opens a sibling |
| Retry | Same parent; reuse input from pending/error/cancelled outcome |
| Regenerate | Same parent; reuse input from `ok` outcome |
| Sibling arrows | Remembered checkpoint destination within an eligible sibling subtree; no replacement submission |
| Load/switch | Saved conversation tree/path, not a rewind within the current tree |
| New chat | Explicit leave/reset with no saved restoration target |

Resubmission requires input on the active path and a checkpointed parent. The input is causal data; the parent is the rewind destination. A selected not-sent node offers Retry/Edit only when its saved parent model can be preflighted. Live Retry also respects read-only and in-flight guards.

A replacement follows this order:

1. Resolve the request to its active-path input; validate eligibility and preflight its valid parent before mutation.
2. Record the replacement as one ordinary sibling node before fallible preparation, including outgoing model-only capture. Send the matching server-owned projection so the browser displays that node pending under its staged identity without echoing its input back. Replacement projections use only this server-admission protocol; ordinary sends still come from the browser. R's owner sends the same projection, and its served assets carry the frontend that consumes it.
3. Capture outgoing model-only changes where appropriate, and only if the position being left has no children. Rewind the model and expose the parent's accepted transcript prefix before `on_restore`. The pending replacement is not accepted input. Preserve rich committed prefix entries and the original stored branch.
4. After `on_restore`, validate the restored model and capture it on the staged node, not the parent. A second Edit of the same parent starts from the parent's unchanged recorded state; any drift after the first Edit's rewind stays on that Edit's own branch. Admit the same staged node exactly once through the guarded Chat input path. Normal accepted-input signals trigger application/provider work.
5. If preparation fails before the shared transcript/tree commit, attach a sanitized not-sent outcome and explicitly invalidate that same node's checkpoint. Keep it selected and visible; do not dispatch accepted-input/provider events. An already committed input whose later persistence or delivery fails is not a not-sent input.

A known terminal incomplete node can be browsed, bookmarked, persisted and reloaded, but not used for ordinary continuation. It is either a failed preparation (`error`, `invalid`, `not_sent`) or an explicitly cancelled exchange without a checkpoint (`cancelled`, `invalid`: R's Stop of a slash handler, arbitrary producer or no-pull stream, or a Stop whose drain-time capture failed; Python's failed Stop capture). Explicit save and response settlement do not recapture state or promote a selected not-sent node. The `not_sent` field records that admission failed; a cancelled terminal has no such marker and no error entry, so it shows its input and partial display without a failure footer. A not-sent position is display-only for app state: it records no values of its own, and loading or browsing to it never invokes `on_restore`. The server transcript still includes its unsent input, so `chat.messages()` matches the display and a fresh load; the model never received that input. Successful nodes do not have this failure field.

Retry/Edit restores the valid parent and always creates a new sibling, including when preparation fails again. Recovery from this position does not close-capture its poisoned live model. A successful parent restore can resolve an earlier app/model restriction only after restoring available app values and validating the actual live model. Source-isolated, interrupted and active-producer protections are not cleared by that recovery.

Request matching and transition completion coordinate interaction, not checkpoint validity. Ordinary busy/admission gates still protect response work.

Full load/switch instead replays target display, applies recorded state, installs the record, then restores app values and publishes metadata. Sibling browsing restores values before replaying target display. All use the same restoration role; raw Shiny inputs require app updates. Mechanical selection never calls app capture just to leave a position. New chat has no saved target, so it does not call `on_restore`.

## Sessions and storage

Initialization resolves adapter, store, scope, and restore pointer before admitting transcript-producing work. Early appends are rejected/suppressed, not queued; browser submission also waits for readiness. Greetings resolve after the fresh/restore decision for a fresh chat. Delays are not a readiness API.

Scope is explicit configuration, otherwise authenticated identity or anonymous browser identity. Shared scope intentionally shares history visibility, not multi-writer coordination. Browser/URL restore points to a conversation's saved selection; server bookmarks can point to a specific `(conversation_id, node_id)` and take precedence when present. Malformed explicit pointers are reported rather than silently replaced. Conversation state and Shiny bookmark artifacts are separate; bookmark cleanup does not redefine tree ownership.

Stores receive detached whole-record snapshots. The v2 file policy is a single `record.json` published by temporary-file replacement; legacy v1 JSONL side files are not the new layout. The Python read gate imports v1 in memory; a successful later v2 save replaces the record before removing old side files. Write guards refuse v1-over-v2 downgrade. Upgrade backups and language-specific migrations belong in package guides.

**Terminal-only describes response durability, not all writes.** Accepted inputs and some inputless stream starts can persist unresolved markers, but writable snapshots exclude pending response fragments. An unfinished exchange can be lost in a hard crash; there is no partial-response resumption promise. Terminal error/cancellation can preserve partial content when required state is coherent.

The budget is per partition (Python default: 100 MB): evict oldest eligible conversations, protect the active record, and warn if it alone exceeds the budget. Whole-record file replacement and recorder ordering do not provide cross-session leases, compare-and-swap, or power-loss/fsync guarantees. Supported use serializes attached-client mutation and rejects competing foreground display streams rather than queuing them.

## Failures and capabilities

Viewing, continuing, and writing the source record are separate capabilities:

| Condition | Result |
|---|---|
| Compatible coherent checkpoint | Restore recorded path/state; writable under normal admission, but persistence can still fail |
| Malformed/unregistered state or state-hook execution failure | Reject during preflight where possible; restore cleanup attempts fresh-view recovery, with safe diagnostics |
| Known model context unavailable | View the incompatible position read-only without builtin model rewind or capture; a compatible checkpoint can recover after real model/app restoration and live validation; not automatically source-isolated |
| Ordinary app-restore failure | Stop callbacks and block continuation; load/browse retain the selected display, while failed resubmit preparation retains the new replacement as not sent |
| Known terminal incomplete preparation or cancelled terminal | Browse and persist display/app facts; no model-continuation checkpoint; explicit Retry/Edit restores a valid parent and creates a new version |
| Unresolved/invalid active source restored into another view | Project to coherent paths with needed structural ancestors; suppress untrusted pending fragments/invalid-only branches; isolate from source writes/deletion |

A model-unavailable or `app_restore_failed` restriction can clear after browsing to a compatible checkpoint: history reapplies the target model, restores its available app values, and validates the resulting live model context before allowing continuation. Display-only browsing, skipped unavailable app values and an invalid live model are not proof of recovery. Source-isolated, interrupted and active-producer protections remain absolute.

A selected not-sent node blocks ordinary continuation and state capture directly; it does not add a conversation-wide read-only reason. Failed resubmit preparation may leave the live model poisoned or at the parent while displaying the unaccepted replacement. Explicit Retry/Edit restores the valid parent, and browsing to a healthy checkpoint reapplies model and app state without close-capturing the poisoned outgoing position. A callback failure remains `app_restore_failed`, not a writable view. Cancellation/fatal errors take full cleanup rather than ordinary callback-failure handling.

Every sibling target is classified before selection, including after recovery makes the current view writable. An incompatible target remains viewable without builtin model rewind; if the position being left has no children, capture trustworthy outgoing model-only changes before the target makes the view read-only. If no compatible target can be restored, sending stays disabled but the conversation can still be browsed. A later compatible browse can recover under the model/app validation proof above; explicit Retry/Edit of a selected not-sent leaf can recover by restoring its valid compatible parent before admission. Saved message/model data is not migrated or repaired. Display replay and callback success alone never authorize continuation.

Source isolation prevents pointer, metadata, rename, save, shutdown, and delete paths from overwriting the producer's record. It belongs to the viewer, not a global fence. The original response task may survive reload and later save its checkpoint; the new view does not reconnect to it.

History/replayed-error explanations are safe regardless of general app error-sanitization settings; details go to developer diagnostics. Live input/response errors retain the app's live error policy.

When the chat has a history owner, submitting an edit keeps the same editor mounted and locked, including its attachment staging and Cancel control. Edit submission waits until any in-flight attachment or pasted-text conversion has committed to the draft. The browser does not replace the original message until a matching `history_edit_projection` accepts the edit. A matching `history_transition_rejected` carries a user-safe refusal reason and unlocks the editor with its draft intact; `history_transition_complete` also releases the lock when a request ends without a projection, including unexpected failures. Stale request IDs cannot release a newer hold. Refusals leave the conversation unchanged; unexpected exception details stay in developer diagnostics. Servers without a history owner retain their existing optimistic edit behavior. R's owner implements this handshake.

If preparation fails, the edited input stays at its recorded position and sibling arrows provide explicit access to the preserved original branch. The browser shows an italic “This message was not sent.” below the user bubble and its version controls, not inside the bubble. The durable safe outcome remains “Message not sent.” Successful storage is required for reload durability; a disconnected browser or failed write cannot be promised a saved position.

New chat is a narrow explicit exit, not a rollback engine. Outgoing model-capture failure warns and preserves saved history while allowing normal reset; storage/reset failures and fatal errors still propagate. Authors own valid fresh app state; reset cannot repair a permanently broken getter.

## Decision rules

**Invariants** are contracts to preserve. **Policies** are accepted mechanisms requiring deliberate redesign to change. **Requirements with gaps** are intended behavior, not shipped guarantees.

| Rule | Status | Consequence for future decisions |
|---|---|---|
| Independent display/model facts, correlated at recording | Invariant | Never repair role/count mismatch by regrouping turns or create a second acceptance ledger |
| Shared input commit; stream-opening attribution | Invariant | Stage admission first; late chunks cannot follow the newest node; store failure cannot undo accepted input |
| Preserve branches; replacement starts at parent | Invariant | Do not seed retry from superseded context or delete old descendants |
| Recorded state is immutable once a node has children | Invariant | Keep capture on a childless target; otherwise capture on a new child of the target or skip if none is created. Applies to `shinychat:turns`, `shinychat:system_prompt`, and `shinychat:values`, not checkpoint classification, selection, retitling, or other metadata |
| Selection restores recorded app values | Invariant | Do not save the live East filter over West while browsing; restoration is not optional branch-following |
| Detached JSON and staged state commit | Invariant | Backends cannot change semantics through aliasing or native objects; honor documented serializer conversions |
| Replay without capture; no fabricated continuation | Invariant | Do not create exchanges on load or reconstruct unavailable context from bubbles |
| Exact-prefix turn deltas with snapshot fallback, sparse prompt/values | Policy | Preserve exact context; full snapshots remain for starting contexts and rewrites |
| Terminal durability, coherent destinations | Policy | Correctness constrains latency optimization; pending markers or successful outcome alone do not authorize continuation |
| Serial client/display work; no multi-writer CAS | Scope policy | Local locks/file replacement are not a provider journal or global recovery protocol |
| Preserve outcomes; recovery is user-directed | Requirement with gaps | Separate faithful viewing from safe continuation; do not silently choose an earlier successful branch |

Remove unnecessary premises before adding guards, timers, retry ledgers, or compatibility machinery. Checkpoint coherence does not fence arbitrary client mutations between terminal capture and settled app capture.

The public screen-clear/history-record guard remains unfinished. Provider-specific state also precludes assuming cross-client or cross-language record loading from the shared outer schema.

## Port contract

The R port preserves the contracts above without duplicating Python's class structure or async machinery; a later port should do the same. A port's native adapter, reactive scheduling, callback API, and store implementation can differ while preserving:

- Independent display/model/app facts, rich display replay, and explicit exchange/stream attribution.
- First-input starting capture and paired state; terminal model capture followed by app capture after reactive consequences are available.
- Remembered coherent destinations, parent rewind, branch preservation, callback timing, and no provider kickoff after failed preparation.
- Preflight/compatibility classifications, read-only versus source-isolated capabilities, detached JSON state, and terminal durability.
- Shared fixture outcomes and structurally parallel errors: the same conditions and information, not byte-identical text.

Use matrices in `tests/shared/` as executable behavioral declarations; `make r-sync-fixtures` maintains their copies in `pkg-r/tests/testthat/fixtures/`. Add language-specific integration tests for the real model adapter, reactive settlement, store, and browser. Passing fixtures is necessary evidence, not proof of every lifecycle guarantee. Refresh served assets at a port boundary under the repository's asset workflow (`make r-update-dist` for R) and verify behavior in the port's language; shared frontend source alone is not parity.

The implementation map lists R's entry points beside Python's, and [R divergences](#r-divergences) records only meaningful differences. Keep one shared lifecycle and decision ledger; do not add a parallel R walkthrough. Put package usage, migration procedures, and detailed scheduler/store mechanics in their own reference surfaces.

## Implementation map

Python paths are relative to `pkg-py/`; R paths (second table) are relative to `pkg-r/`.

| Concern | Current entry points and behavioral anchors |
|---|---|
| Public hooks, bootstrap, scope/pointers | `src/shinychat/_history.py`: `ChatHistory`, `HistoryOptions`; `tests/test_chat_history.py` |
| Transcript/admission/replay | `src/shinychat/_chat_transcript.py`: `ChatTranscript`; `src/shinychat/_chat.py`: shared admission, destructive mutation, session cleanup; `tests/test_history_resubmit_transcript.py` |
| Capture and selection | `src/shinychat/_history_recorder.py`: `_ExchangeRecorder`; `src/shinychat/_history_controller.py`: `HistoryController`; `tests/test_history_controller.py`, `tests/test_history_app_restore_lifecycle.py` |
| Records, state plans, model adapter | `src/shinychat/_history_types.py`, `src/shinychat/_history_plan.py`, `src/shinychat/_history_client.py`; `tests/test_history_types.py`, `tests/test_history_values.py`, `tests/test_history_system_prompt.py` |
| Checkpoints, compaction, interrupted views | `tests/test_history_checkpoint_models.py`, `tests/test_history_checkpoint_validity.py`, `tests/test_history_turn_rewrite_matrix.py`, `tests/test_history_interrupted.py`, `tests/test_history_stream_persistence.py` |
| UI-only content (generic UI) | `Chat.append_message()` and `append_message_stream()` in `src/shinychat/_chat.py` commit through `ChatTranscript`, which notifies `_ExchangeRecorder.message_committed()`, `stream_started()`, `stream_updated()` and `stream_finished()`; all capture through `_commit_content()`. `_content_exchange()` attaches the message to a pending exchange, or `open_inputless_exchange()` (`_history_types.py`) adds an inputless child of the active leaf. A concluded exchange is never reopened. Assistant UI captures model state (`candidate` or `valid`); user-role UI is generic (`ok`/`valid`, no capture). A second stream raises `RuntimeError` in `_chat.py` | `tests/test_history_controller.py` (`test_v2_recorder_*inputless*`, `*user_append*`, `*user_stream*`), `tests/playwright/chat/history_out_of_band/` |
| Stores and conversion | `src/shinychat/_history_store.py`, `src/shinychat/_history_v1.py`; `tests/test_history_store.py`, `tests/test_history_import_matrix.py` |
| Explicit exits / metadata-only capture | `tests/test_history_new_chat_recovery.py`, `tests/test_history_retitle_checkpoints.py` |
| Shared browser transitions | `js/src/chat/historyStore.ts` (including the uninitialized-history diagnostic), `js/src/chat/ChatApp.tsx`; `js/tests/chat/historyStore.test.ts`, `js/tests/chat/historyNavigate.test.tsx`; history end-to-end tests in `pkg-py/tests/playwright/chat/` |

The shared matrices in `tests/shared/` cover tree behavior, values, checkpoint validity, rewritten turns, stores, and legacy import; the message-transcript matrix (`pkg-py/tests/fixtures/message-transcript-matrix.json`) is Python-only. Tests must distinguish captured state, persisted state, navigation eligibility, restored display, and live client context—a happy-path transcript is not proof of all five. Earlier design notes' delta-by-default capture against a global baseline, chunk-persistence writer, and separate public navigation hook have been superseded; they must not override this reference. The exact-prefix, branch-parent-baseline deltas described above are the current turn-storage policy, not a revival of the superseded global-baseline mechanism.

### R entry points

Paths are relative to `pkg-r/`. Symbols are in `R/chat_history_v2.R` (usually methods of `HistoryOwnerV2`) unless another file is named. Tests are in `tests/testthat/`.

| Concern | Producers and consumers | Behavioral anchors |
|---|---|---|
| Registration, scope, hooks | `R/chat_history_public.R`: `history_options()`, `chat_enable_history()`, `enable_history()`; `R/chat_app.R`: `chat_server()` supplies the response hooks and, with history and a greeting configured, the settled hook. `hist_v2_attach_owner()` takes the hooks at attachment; `resolve_history_owner()` finds the owner | `test-chat_history_public.R`, `test-chat_history_v2_scope.R`, `test-chat_history_v2_lifecycle.R` |
| Admission and owner phases | `admit_wire_input()` and `on_user_input()` stage and commit input, then acknowledge it with `input_received` or refuse it with `input_rejected`. Ingress is in `R/attachments.R` (typed input) and `R/chat_app.R` (slash dispatch, response starter, Stop). `phases` tracks overlapping operations (`in_phase()`, `idle()`); `still_attached()` guards callbacks and receipts against owner replacement, detachment, and session close | `test-chat_history_v2_owner.R`, `test-chat_history_v2_held_browser.R`, `test-chat_history_v2_browser.R` |
| Response attribution and completion | `bind_stream()` issues the ownership receipt; `R/chat.R` routes success through `chat_history_on_response()` to `on_response()`, and failures through `settle_failed_ownership()` to `on_response_error()`. Stop goes through `cancel_stream()` to `settle_cancelled()` and the `stopping` gate. `conclude_exchange()` supplies `captured_display()` (buffered pending UI, then the reply the receipt folded as emitted; the accepted `input` is not repeated in `messages`) and `capture_model()` to `conclude_position()`, the common terminal path for exchanges and inputless UI. `schedule_settlement()` queues `settle_response()` for app capture after the reactive flush | `test-chat_history_v2_owner.R`, `test-chat_history_v2_errors.R`, `test-chat_history_v2_errors_browser.R`, `test-chat_history_v2_cancelled.R`, `test-chat_history_v2_cancelled_continuation.R` (real ellmer with a mocked transport), `test-chat_history_v2_stopping.R`, `test-chat_history_v2_recovery_browser.R` |
| Complete appends and pending UI | With the display reservation free, `chat_append()` (`R/chat.R`) offers a complete append to `append_ui()`. `ui_append_kind()` classifies `slash`, `pending`, or `inputless`; no kind leaves the append to the ordinary stream path, which uses the same classifier for history. Before the reply opens its display, `buffer_pending_ui()` holds UI in `pending_ui` for the record and open node, outside stored snapshots. `captured_display()` includes this UI in commit order, ahead of the reply | `test-chat_history_v2_owner.R`, `test-chat_history_v2_html_deps.R`, `test-chat_history_v2_out_of_band_browser.R` |
| Slash appends | Complete slash appends go straight to `pending_ui`. `dispatch_slash()` concludes synchronous, unclaimed work using the accepted slash input and buffered UI, without inferring a reply from model turns. A native stream claimed inside the scope uses the same buffer, keeping both prior pending UI and slash appends. An unclaimed deferred return trims the handler's suffix from the buffer so a later claim sees only the prior pending UI. Unowned streams inside a slash scope are display-only | `test-chat_history_v2_owner.R`, `test-chat_history_v2_browser.R` |
| Inputless positions | `record_inputless_ui()` handles complete standalone messages. `open_inputless_position()` uses the fresh record's root or opens a child of the selected node and invalidates a finished candidate predecessor. `settle_inputless_position()` is shared by complete and streamed appends: assistant UI captures model state and, when needed, settled app values; user UI inherits state without running `on_save`. `on_user_input()` keys starting-frame capture to the first input, not the root ID | `test-chat_history_v2_inputless.R`, `test-chat_history_types.R`, `test-chat_history_v2_standalone_append_browser.R` |
| Standalone UI streams | `ui_stream_starter()` (`R/chat.R`) calls `begin_ui_stream()` only for an unowned stream. `phases$ui_streaming` holds the association separately from the response receipt and the display reservation. Chunks only update memory. `finish_ui_stream()` buffers a pending exchange's finished UI without concluding it, or settles an inputless position. An inputless child starts with a stored pending marker and no messages; a fresh root stays in memory until conclusion. Stale associations write nothing. A capture failure marks the checkpoint invalid; a failed write is reported separately. Both release the association | `test-chat_history_v2_ui_stream.R`, `test-chat_history_v2_ui_stream_browser.R` |
| State entries and values | `R/chat_history_v2_types.R`: `hist_v2_turns_entry_for()`, `hist_v2_resolve_values()`, `hist_v2_sparse_values_entry()`, `hist_v2_check_known_state_entries()`, `hist_v2_check_serializable()` (checks a capture without replacing the typed record); model adapter in `R/chat_history_client.R`; `capture_live_model()`, `capture_model()`, `capture_values()` | `test-chat_history_v2_persistence.R`, `test-chat_history_v2_turn_storage.R`, `test-chat_history_v2_values.R`, `test-chat_history_types.R` |
| Transitions and Retry/Edit | `hist_v2_attach_owner()` uses action tables for lifecycle and message observers; `hist_v2_run_history_transition()` wraps each request. `navigate()`, `edit()`, `resubmit()`, `stage_resubmit()`, `admit_staged()`, `fail_staged()` implement position changes. `hist_v2_display_path()` (`R/chat_history_v2_types.R`) gives `locate_input()` and `send_metadata()` the same display offsets. Ordinary Retry metadata is structural (error, valid parent, trustworthy view); the request still checks busy state and preflights. A selected not-sent position also preflights before advertising Retry/Edit | `test-chat_history_v2_edit.R`, `test-chat_history_v2_failed.R`, `test-chat_history_v2_failed_browser.R`, `test-chat_history_v2_branches_browser.R` |
| Restore, recovery, capabilities | `restore()`, `dispatch_restore()`, and `finish_recovery()` manage restore and recovery. `isolated` and `source_writable()` guard source writes independently of continuation restrictions. `live_model_trustworthy()` distinguishes a normal rewind from recovery in `prompt_to_apply()`: keep an unchanged live prompt override on rewind, apply the target's recorded prompt on recovery. `run_restore_callbacks()` gives each `on_restore` callback its own copy of the values | `test-chat_history_v2_recovery.R`, `test-chat_history_v2_recovery_browser.R`, `test-chat_history_v2_interrupted.R` |
| Record repository, v1 import, eviction | `get_record()` returns typed records from plain store lists, upgrading legacy records in memory via `hist_v2_import_v1_record()` (`R/chat_history_v1_import.R`). `put_record()` writes detached lists; `list_records()` reads metadata. `delete()` and `evict_if_needed()` share `delete_record()` for store deletion and bookmark cleanup. Backends: `FileConversationStore`, `InMemoryConversationStore` (`R/chat_history_store.R`) | `test-chat_history_store.R`, `test-chat_history_v2_store_breadth.R`, `test-chat_history_v2_import.R`, `test-chat_history_v1_import.R`, `test-chat_history_v2_eviction.R` |
| Bookmarks | `R/chat_history_v2_bookmark.R`: `hist_v2_parse_bookmark_pointer()`, `hist_v2_stamp_bookmark_pointer()`; `bookmark_pointer()`, `mint_bookmark()`, `settle_bookmark_state_id()`, `navigate_to_bookmark()`, `restore_pointer()` | `test-chat_history_v2_bookmark.R`, `test-chat_history_v2_bookmark_mode.R`, `test-chat_history_v2_bookmark_browser.R` |
| Announcement, titles | `send_navigation_update()`, `send_metadata()`, `send_navigate()`, `retitle()`, `rename()`; `R/chat_history_title.R`: `normalize_title()` | `test-chat_history_v2_owner.R`, `test-chat_history_v2_lifecycle.R`, `test-chat_history_title.R` |
| Shared fixtures | Vendored matrices in `tests/testthat/fixtures/` | `test-chat_history_behavior_matrix.R`, `test-chat_history_checkpoint_validity_matrix.R`, `test-chat_history_display_contract.R`, `test-chat_history_turn_rewrite_matrix.R`, `test-chat_history_v1_import.R`, `test-chat_history_store.R`, `test-chat_history_v2_values.R` |

`chat_append()` adds transcript content, not an ephemeral status notice. A synchronous slash conclusion and a native claim both retain the pending transcript content for that exchange. Non-transcript notices belong in a separate status UI component (shinychat#9dk0).

The R owner captures detached JSON values at first and later input admission and at response settlement. `hist_v2_sparse_values_entry()` omits snapshots that match the effective ancestor. Restore reads the result via `hist_v2_resolve_values()`. On explicit `save()` at a coherent position without children, the owner commits model and value captures together; outgoing capture at disconnect is model-only.

## R divergences

These notes record R-specific behavior and compatibility details. Unless noted here, R follows the shared contracts above.

**Restore and storage.**

- R uses the module-namespaced chat ID for the storage partition, so it can find conversations saved by the v1 controller. The wire and session helpers namespace the raw ID separately.
- R's `get_record()` imports v1 records from built-in or custom stores in memory, validates inactive branches as well as the active path, and warns about lossy steps once per conversation per owner. Reads do not migrate the source on disk; the next successful save writes v2.
- In browser/URL restore mode, R waits for the restore pointer input directly once scope is known; it does not need Python's extra browser-token wait when scope has already resolved.
- After a write, eviction failure in R warns without failing the completed save. Explicit deletion and eviction share bookmark cleanup; title-only writes do not trigger eviction.

**Errors and cancellation.**

- R has no `on_error = "unhandled"` mode. Live errors follow `shiny.sanitize.errors`; history/replayed-error explanations stay safe regardless (see `test-history-error-policy.R`).
- Cancellation is not an exception in R; it is expressed in record state. Stop calls `cancel_stream()`, which ends the open stream, settles the open exchange through `settle_cancelled()`, and revokes the producer's receipt, so a late success or failure writes nothing. That immediate write is a `cancelled` node with an explicit `invalid` checkpoint holding the accepted `input` and, as `messages`, only what R displayed for it: pending UI and the partial reply the receipt folded (`stream_partial()`, shared with failed streams), with HTML dependencies. It never reads, captures, or clears the shared client and runs no `on_save`, because the producer may still be mutating the client; entries written at admission remain. Stop before a stream binds settles the same way with no partial; Stop with no open exchange, or after the exchange concluded, writes nothing. The v1 importer still writes legacy `cancelled` checkpoints (`valid`).
- **Ordinary Stop continues; other producers do not.** The final-settlement `drained()` callback is the only capture point (`release_stopping()` then `capture_stopped()`). Eligibility is conservative: the stream opened and drained normally; the source is ordinary input bound to the shared ellmer controller; record, node, receipt and client identities still match and the node is still this receipt's childless cancelled terminal; and the client's tail is the accepted input followed by an assistant turn. Then `capture_model()` records the context (ellmer has finalized the partial `AssistantPartialTurn` before the drain), the node becomes `valid`, or `candidate` when `on_save` callbacks are registered so `settle_response()` captures app values after the reactive flush, and Retry and ordinary typed input are published only after that attempt. This restores the base and Python behavior; it is not an accepted divergence. The order is fixed: ellmer generator finalization, `drained()`, `ExtendedTask` resolution, pending client swap, so a swap cannot invalidate a captured checkpoint. Slash handlers, independent UI streams and arbitrary generators, stopped-before-run and no-pull Stops, refused reservations, rejected streams, a tail that does not match, and capture, serialization or write failures all keep the display-only `cancelled` + `invalid` terminal, with a failure reported through the usual notification (a tail mismatch is silent). Continuing from a producer R does not control is not certified. Both readers treat the display-only node as terminal incomplete (`hist_v2_node_not_sent()`, Python `node_is_terminal_incomplete()`): it reloads without source isolation, is a sibling-navigation destination, never calls `on_restore`, refuses ordinary continuation and explicit save, and offers Retry/Edit from a valid parent. A valid cancelled node also offers Retry, as Python does. Its stored `AssistantPartialTurn` replays on fresh-session restore: `ellmer_record_from_json()` restores the typed `NA` fields of partial turns as it does for ordinary assistant turns.
- A Stop that leaves a bound, undrained stream also enters `stopping` for that receipt (`enter_stopping()`); its final settlement calls the receipt's `drained()`, which releases only that entry (`release_stopping()`), after the capture attempt above when the Stop is continuable, and republishes metadata and navigation. Drain is a pull-protocol signal, not proof the producer is quiescent for non-ordinary producers. While stopping, New chat, select, delete, navigation, Edit, Retry (including the cancelled row's metadata and `active_can_resubmit`), typed input, `chat$new_chat()` and unqueued `set_client()` are refused; settling the cancelled record is not a client-rewriting transition and happens immediately. An ordinary response drains inside its `ExtendedTask`, which still counts as busy, so the owner republishes once the task is idle (`response_idle()`). A producer that never settles keeps those transitions refused until reload.
- With shiny 1.14.0, `write()` on a closed session returns early, so R needs no delivery-failure preservation at `fail_staged()`.
- During resubmit preparation, R treats an unsupported saved turn version encountered while capturing the outgoing model as an `unavailable` refusal, just as it does for unsupported parent context at preflight. Python reports the outgoing-capture failure through its generic error handling.

**Streams and display capture.**

- R provider/stream and slash-handler failures use notification-only reporting, like Python; they do not append inline error markdown. R closes the display with the stream-end chunk and also sends `remove_loading` on failure. Successful streams still end with the stream-end chunk, while `remove_loading` covers paths where no stream ran (`fail_staged()`, slash commands).
- R has no send-commit transcript fixture; the message-transcript matrix is Python-only and a full port of it is not planned. The shared `tests/shared/history-display-contract-matrix.json` is the executable declaration of the display/input contract in both languages: it has non-identity display versus model content and a negative control, and `make r-sync-fixtures` copies it. R's emitted-display capture is tested in `test-chat_history_v2_display_capture.R` (transforming streams and display-only slash handlers: live wire, stored node and fresh-session replay) and `test-chat_history_v2_owner.R`.
- Display follows the stream's emitted fold, not model turns. A displayed reply that is not an ordinary client turn (a slash handler's `chat$append(gen)`, a transformed stream) is stored as shown, and a reply that never displayed leaves no assistant row. The only turn-count check left in `conclude_exchange()` is the model-capture guard: a client that shrank below its admitted context fails capture without changing the stored display.
- Complete and streamed generic UI (`chat_append()`/`chat_append_stream()`) is captured in both languages, in the same homes: inside a pending exchange before its reply starts, or at an inputless position; the producers are in the implementation maps. Both languages allow one active stream and reject a complete append during it and a second stream before any display or history mutation. Python raises `RuntimeError`; R rejects with a `shinychat_stream_active` promise rejection.
- If a stream opens an assistant message and then fails before producing content, both languages leave that empty live message without a stored assistant counterpart. Subsequent history metadata can therefore target the wrong live index until reload; this is a shared protocol/JS issue, not an R/Python delta (shinychat#s8n1).
- A user-role UI stream that ends in error or cancel leaves the inputless node `error` with a `valid` checkpoint in R. Python leaves it `candidate`; R's `continuation_allowed` would turn that into a permanent input block.
- R refuses input at admission while a captured inputless stream holds a `candidate` leaf. Once an inputless position is `invalid`, typed input may continue without promoting it; the new node captures admission values and completion context as in Python. Standalone UI remains display-only at that invalid leaf (shinychat#30gc).
- With `chat_server()`, if an unowned assistant UI stream is still running when the response starts, both languages refuse the second stream. R concludes the exchange as an error and drops the UI stream's content when it finishes. Python leaves the exchange pending, allowing the UI stream to persist and conclude it `ok` even though the actual reply was refused. User-role UI content is lost on reload in both languages, with different node outcomes. The desired behavior is a joint design question with ephemeral/status streams, not something for R alone to copy (shinychat#mwyp, shinychat#r2ek).
- R stores a message's HTML dependencies in the same place as Python: `html_deps` on the first string segment, omitted when empty. `emit_chat_message()` supplies them for complete programmatic display and streamed chunks, and the receipt's emitted-display fold keeps them. `emit_complete_message()` and `ui_stream_message()` use `segments_with_html_deps()` to store them (adding an empty markdown segment for a blocks-only message if needed). `restore_history_message()` collects them with `segments_html_deps()` into the replay envelope. In both languages, a serialized dependency's `src$href` points to a server-registered resource path; after restart a custom path must be re-registered for the dependency to load. See `test-chat_history_v2_html_deps.R` and `test-chat_history_v2_browser.R`.

**Checkpoint derivation.** A node written without a checkpoint classification gets the same derived value in both languages. R materializes it in memory when the record is read and writes it on the next persist. Python derives it lazily until the recorder rewrites the record.

**Title normalization.** `normalize_title()` splits on the explicit `TITLE_WHITESPACE` Unicode class, approximating Python `str.split()` (including NBSP, excluding C0 separators U+001C–U+001F). It rejoins words with single spaces and cuts at `MAX_TITLE_LEN`. `rename()` uses the same normalizer, so a blank or whitespace-only rename is a no-op.

**Announcement and terminal sends.** `send_navigation_update()` and `send_metadata()` are best-effort: if building or sending an update fails, the helper warns with the original error as its parent and returns. A failed `store$list()` can leave the history drawer stale without aborting a restore or misreporting a successful save. In URL restore mode, `history_navigate` goes out before that read, so the address bar can advance before the next successful drawer update. Like Python, R announces a newly created conversation after its first admission write succeeds so a reload during the response can find it. `conclude_position()` sends outcome metadata before the terminal write, even if that write later fails, and announces the saved conversation only after the write succeeds. `retitle()` and `mint_bookmark()` retain their own failure handling. `fail_staged()` attempts both history updates and sends `remove_loading` on exit, so a publication failure does not strand the composer or replace the primary error.

**Unknown state entries.** R fails closed: `hist_v2_check_known_state_entries()` refuses to apply an entry outside `shinychat:turns`, `shinychat:system_prompt`, and `shinychat:values` on the checked path before restore, rewind, or navigation mutates the conversation. A selected not-sent node won't offer Retry/Edit if preflight rejects it; ordinary error metadata can still advertise Retry, but a request must pass preflight. Both languages preserve unknown entries in storage but refuse to apply them. Unexpected preflight failures, including malformed state, follow generic unexpected-error handling rather than being misreported as safe `unavailable` refusals (shinychat#379y, shinychat#v1vy).
